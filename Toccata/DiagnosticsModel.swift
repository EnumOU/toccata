import Foundation
import os
import SwiftUI
import ToccataCore
#if os(iOS)
import UIKit
#elseif os(macOS)
import AppKit
#endif

/// Main-actor observable diagnostics & sign-out presentation model for SwiftUI integration.
///
/// Parent integration (`MusicModel` / `SettingsView` / `HomeView`) injects callbacks for
/// sync retry, corrective actions, and sign-out execution (`SignOutCoordinator`).
@MainActor @Observable
final class DiagnosticsModel {
    private static let loggingEnabledDefaultsKey = "toccata.diagnostics.loggingEnabled"

    @ObservationIgnored let logStore: DiagnosticLogStore
    @ObservationIgnored private let defaults: UserDefaults
    @ObservationIgnored private let observationTaskLock = OSAllocatedUnfairLock<Task<Void, Never>?>(initialState: nil)

    var configuration: DiagnosticsConfiguration
    var environmentContext: DiagnosticEnvironmentContext

    /// Opt-in toggle for recording structured, allow-listed diagnostic events.
    var isLoggingEnabled: Bool {
        didSet {
            guard isLoggingEnabled != oldValue else { return }
            defaults.set(isLoggingEnabled, forKey: Self.loggingEnabledDefaultsKey)
            logStore.setLoggingEnabled(isLoggingEnabled)
        }
    }

    /// Opt-in toggle controlling whether redacted diagnostic logs are attached to support email drafts.
    var includeLogsInSupportEmail: Bool = false

    private(set) var activeSyncErrors: [SyncDiagnosticError] = []
    private(set) var events: [DiagnosticEvent] = []
    private(set) var isRetryingSync = false
    private(set) var isSigningOut = false
    private(set) var lastSignOutReport: SignOutReport?
    private(set) var accountActivityGeneration = UUID()
    var statusNotice: String?
    var reviewAccount: SyncCorrectiveAction?

    /// Invoked when the user triggers a sync retry (nil = full sync; non-nil = retry specific item type).
    @ObservationIgnored var onRetrySync: (@MainActor (_ itemType: SyncDiagnosticItemType?) async -> Void)?

    /// Invoked for non-retry executable corrective actions (such as `.signInAgain`, `.switchServerAddress`, `.openServerSettings`).
    @ObservationIgnored var onCorrectiveAction: (@MainActor (_ action: SyncCorrectiveAction, _ error: SyncDiagnosticError) async -> Void)?

    /// Invoked when the user confirms sign-out; typically delegates to `SignOutCoordinator.signOut()`.
    @ObservationIgnored var onSignOut: (@MainActor () async -> SignOutReport)?

    init(
        logStore: DiagnosticLogStore? = nil,
        configuration: DiagnosticsConfiguration = .fromBundle(),
        environmentContext: DiagnosticEnvironmentContext? = nil,
        defaults: UserDefaults = .standard,
        onRetrySync: (@MainActor (_ itemType: SyncDiagnosticItemType?) async -> Void)? = nil,
        onCorrectiveAction: (@MainActor (_ action: SyncCorrectiveAction, _ error: SyncDiagnosticError) async -> Void)? = nil,
        onSignOut: (@MainActor () async -> SignOutReport)? = nil
    ) {
        self.defaults = defaults
        let persistedLogging = defaults.bool(forKey: Self.loggingEnabledDefaultsKey)
        let store = logStore ?? DiagnosticLogStore(isLoggingEnabled: persistedLogging)
        if logStore != nil {
            self.isLoggingEnabled = store.isLoggingEnabled
        } else {
            self.isLoggingEnabled = persistedLogging
        }
        self.logStore = store
        self.configuration = configuration
        self.environmentContext = environmentContext ?? Self.currentEnvironmentContext()
        self.onRetrySync = onRetrySync
        self.onCorrectiveAction = onCorrectiveAction
        self.onSignOut = onSignOut

        let initial = store.snapshot()
        self.activeSyncErrors = initial.activeSyncErrors
        self.events = initial.events

        startObservingStore()
    }

    deinit {
        observationTaskLock.withLock { task in
            task?.cancel()
            task = nil
        }
    }

    // MARK: - Recording Structured Diagnostics

    /// Classifies an arbitrary sync error via `DiagnosticRedactor` (discarding raw error strings)
    /// and updates `activeSyncErrors` (and logs a structured event if logging is enabled).
    @discardableResult
    func recordSyncFailure(
        _ error: any Error,
        itemType: SyncDiagnosticItemType? = nil,
        pageIndex: Int? = nil
    ) -> SyncDiagnosticError {
        let recorded = logStore.recordSyncFailure(error, itemType: itemType, pageIndex: pageIndex)
        refreshFromStore()
        return recorded
    }

    /// Records a pre-classified structured sync error.
    @discardableResult
    func recordSyncError(_ syncError: SyncDiagnosticError, extraFields: [DiagnosticField] = []) -> SyncDiagnosticError {
        let recorded = logStore.recordSyncError(syncError, extraFields: extraFields)
        refreshFromStore()
        return recorded
    }

    /// Records an allow-listed structured diagnostic event (no-op when `isLoggingEnabled == false`).
    func recordEvent(_ event: DiagnosticEvent) {
        logStore.record(event)
        refreshFromStore()
    }

    /// Clears resolved sync errors after a successful full sync (`itemType == nil`) or item-type retry.
    func markSyncSucceeded(itemType: SyncDiagnosticItemType? = nil) {
        logStore.clearSyncErrors(for: itemType)
        refreshFromStore()
    }

    // MARK: - User Actions

    func retrySync(for itemType: SyncDiagnosticItemType? = nil) async {
        guard !isRetryingSync else { return }
        isRetryingSync = true
        statusNotice = nil
        defer { isRetryingSync = false }

        var fields: [DiagnosticField] = []
        if let itemType {
            fields.append(.itemType(itemType))
        }
        logStore.record(level: .info, category: .sync, code: .syncRetried, fields: fields)

        if let onRetrySync {
            await onRetrySync(itemType)
        }
        refreshFromStore()
    }

    func performCorrectiveAction(_ action: SyncCorrectiveAction, for error: SyncDiagnosticError) async {
        switch action {
        case .retrySync:
            await retrySync(for: nil)
        case .retryFailedItemTypes:
            await retrySync(for: error.itemType)
        case .signInAgain, .switchServerAddress, .openServerSettings, .exportDiagnostics:
            if let onCorrectiveAction {
                await onCorrectiveAction(action, error)
            } else {
                reviewAccount = action
            }
        case .verifyServerAddressAndBasePath, .verifyServerTLSAndAddress,
             .checkNetworkConnection, .checkServerStatus, .checkServerVersion, .freeDeviceStorage:
            break
        }
    }

    func makeExportReport(includeEventLogs: Bool? = nil) -> RedactedDiagnosticReport {
        let includeLogs = includeEventLogs ?? (isLoggingEnabled || !events.isEmpty)
        let options = DiagnosticExportOptions(
            includeEventLogs: includeLogs,
            includeActiveSyncErrors: true
        )
        let report = logStore.exportReport(context: environmentContext, options: options)
        logStore.record(
            level: .info,
            category: .diagnostics,
            code: .logExported,
            fields: [.redactedExportIncludeLogs(includeLogs)]
        )
        refreshFromStore()
        return report
    }

    func makeSupportEmailDraft() -> SupportEmailDraft {
        let report: RedactedDiagnosticReport?
        if includeLogsInSupportEmail {
            report = logStore.exportReport(
                context: environmentContext,
                options: DiagnosticExportOptions(includeEventLogs: true, includeActiveSyncErrors: true)
            )
        } else {
            report = nil
        }

        let draft = SupportEmailDraftBuilder.makeDraft(
            configuration: configuration,
            environment: environmentContext,
            includeRedactedLogs: includeLogsInSupportEmail,
            report: report
        )
        logStore.record(
            level: .info,
            category: .diagnostics,
            code: .supportDraftPrepared,
            fields: [.redactedExportIncludeLogs(draft.includesRedactedLogs)]
        )
        refreshFromStore()
        return draft
    }

    func clearLogs() {
        logStore.clearLogs()
        statusNotice = String(localized: "Cleared diagnostic logs.")
        refreshFromStore()
    }

    /// Clears account-scoped sync errors and buffered diagnostic events on sign-out.
    func resetForSignOut() {
        logStore.clearAccountActivity()
        accountActivityGeneration = UUID()
        statusNotice = nil
        reviewAccount = nil
        lastSignOutReport = nil
        includeLogsInSupportEmail = false
        refreshFromStore()
    }

    @discardableResult
    func performSignOut() async -> SignOutReport? {
        guard !isSigningOut, let onSignOut else { return nil }
        isSigningOut = true
        statusNotice = nil
        defer { isSigningOut = false }

        let report = await onSignOut()
        lastSignOutReport = report
        refreshFromStore()
        if !report.isLocalCleanupComplete {
            statusNotice = String(localized: "Signed out, but some local cleanup steps could not complete.")
        }
        return report
    }

    func copyToPasteboard(_ text: String, notice: String) {
        let safeText = DiagnosticRedactor.redactFreeTextForSafety(text)
        #if os(iOS)
        UIPasteboard.general.string = safeText
        #elseif os(macOS)
        let pasteboard = NSPasteboard.general
        pasteboard.clearContents()
        pasteboard.setString(safeText, forType: .string)
        #endif
        statusNotice = notice
    }

    func refreshFromStore() {
        let snap = logStore.snapshot()
        activeSyncErrors = snap.activeSyncErrors
        events = snap.events
        if isLoggingEnabled != snap.isLoggingEnabled {
            isLoggingEnabled = snap.isLoggingEnabled
        }
    }

    // MARK: - Private Helpers

    private func startObservingStore() {
        let stream = logStore.updates()
        let task = Task { [weak self] in
            for await _ in stream {
                guard let self else { return }
                // A notification can be buffered while sign-out clears the store.
                self.refreshFromStore()
            }
        }
        observationTaskLock.withLock { slot in
            slot?.cancel()
            slot = task
        }
    }

    private static func currentEnvironmentContext() -> DiagnosticEnvironmentContext {
        #if os(iOS)
        let platform: SanitizedPlatform = UIDevice.current.userInterfaceIdiom == .pad ? .iPadOS : .iOS
        #elseif os(macOS)
        let platform: SanitizedPlatform = .macOS
        #else
        let platform: SanitizedPlatform = .unknown
        #endif
        return DiagnosticEnvironmentContext.current(bundle: .main, platform: platform)
    }
}
