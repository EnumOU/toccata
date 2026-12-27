import Foundation
import os

/// Options controlling what a user-initiated diagnostic export includes.
public struct DiagnosticExportOptions: Hashable, Sendable {
    public var includeEventLogs: Bool
    public var includeActiveSyncErrors: Bool

    public init(includeEventLogs: Bool = true, includeActiveSyncErrors: Bool = true) {
        self.includeEventLogs = includeEventLogs
        self.includeActiveSyncErrors = includeActiveSyncErrors
    }
}

/// Snapshot of diagnostic store state suitable for UI observation.
public struct DiagnosticStoreSnapshot: Hashable, Sendable {
    public let isLoggingEnabled: Bool
    public let activeSyncErrors: [SyncDiagnosticError]
    public let events: [DiagnosticEvent]

    public init(
        isLoggingEnabled: Bool,
        activeSyncErrors: [SyncDiagnosticError],
        events: [DiagnosticEvent]
    ) {
        self.isLoggingEnabled = isLoggingEnabled
        self.activeSyncErrors = activeSyncErrors
        self.events = events
    }
}

/// Sanitized, exportable diagnostic bundle generated on explicit user request.
public struct RedactedDiagnosticReport: Hashable, Sendable {
    public struct Payload: Codable, Hashable, Sendable {
        public let schemaVersion: Int
        public let generatedAt: String
        public let environment: DiagnosticEnvironmentContext
        public let loggingEnabled: Bool
        public let includedEventLogs: Bool
        public let activeSyncErrors: [SyncDiagnosticError]
        public let events: [DiagnosticEvent]
    }

    public let generatedAt: Date
    public let suggestedTextFilename: String
    public let suggestedJSONFilename: String
    public let plainText: String
    public let jsonString: String
    public let eventCount: Int
    public let syncErrorCount: Int

    public var plainTextData: Data { Data(plainText.utf8) }
    public var jsonData: Data { Data(jsonString.utf8) }
}

/// Thread-safe, bounded, allow-listed diagnostic store.
///
/// Design:
/// - Detailed event logging is opt-in (`isLoggingEnabled` defaults to `false`).
/// - Active sync errors are always tracked in memory so the UI can display sync failures and
///   corrective actions even when detailed event logging is disabled.
/// - `clearAccountActivity()` wipes all active sync errors and buffered events on sign-out so a
///   subsequent account cannot inspect prior user activity.
public final class DiagnosticLogStore: Sendable {
    private struct State: Sendable {
        var isLoggingEnabled: Bool
        var events: [DiagnosticEvent] = []
        var activeSyncErrors: [SyncDiagnosticError] = []
        var continuations: [UUID: AsyncStream<DiagnosticStoreSnapshot>.Continuation] = [:]
    }

    public let maxEntries: Int
    public let maxActiveSyncErrors: Int
    private let state: OSAllocatedUnfairLock<State>

    public init(
        isLoggingEnabled: Bool = false,
        maxEntries: Int = 500,
        maxActiveSyncErrors: Int = 25
    ) {
        self.maxEntries = max(1, maxEntries)
        self.maxActiveSyncErrors = max(1, maxActiveSyncErrors)
        self.state = OSAllocatedUnfairLock(initialState: State(isLoggingEnabled: isLoggingEnabled))
    }

    public var isLoggingEnabled: Bool {
        state.withLock { $0.isLoggingEnabled }
    }

    public func setLoggingEnabled(_ enabled: Bool, clearWhenDisabling: Bool = false) {
        state.withLock { state in
            state.isLoggingEnabled = enabled
            if !enabled && clearWhenDisabling {
                state.events.removeAll()
            }
            broadcast(state)
        }
    }

    public func snapshot() -> DiagnosticStoreSnapshot {
        state.withLock { makeSnapshot(from: $0) }
    }

    public func updates() -> AsyncStream<DiagnosticStoreSnapshot> {
        let id = UUID()
        return AsyncStream(bufferingPolicy: .bufferingNewest(1)) { continuation in
            continuation.onTermination = { [weak self] _ in
                self?.state.withLock { state in
                    _ = state.continuations.removeValue(forKey: id)
                }
            }
            state.withLock { state in
                state.continuations[id] = continuation
                continuation.yield(makeSnapshot(from: state))
            }
        }
    }

    /// Appends a structured diagnostic event if optional logging is currently enabled.
    public func record(_ event: DiagnosticEvent) {
        state.withLock { state in
            guard state.isLoggingEnabled else { return }
            appendEvent(event, to: &state)
            broadcast(state)
        }
    }

    /// Convenience helper for recording an event directly from structured codes and fields.
    public func record(
        level: DiagnosticLevel,
        category: DiagnosticCategory,
        code: DiagnosticEventCode,
        fields: [DiagnosticField] = [],
        timestamp: Date = Date()
    ) {
        record(
            DiagnosticEvent(
                timestamp: timestamp,
                level: level,
                category: category,
                code: code,
                fields: fields
            )
        )
    }

    /// Records a structured sync error for UI display & recovery and, when logging is enabled,
    /// appends a matching allow-listed diagnostic event.
    @discardableResult
    public func recordSyncError(
        _ syncError: SyncDiagnosticError,
        extraFields: [DiagnosticField] = []
    ) -> SyncDiagnosticError {
        state.withLock { state in
            // Replace an older active error for the same itemType + kind so repeated failures don't flood the UI.
            state.activeSyncErrors.removeAll { existing in
                existing.itemType == syncError.itemType && existing.kind == syncError.kind
            }
            state.activeSyncErrors.insert(syncError, at: 0)
            if state.activeSyncErrors.count > maxActiveSyncErrors {
                state.activeSyncErrors.removeLast(state.activeSyncErrors.count - maxActiveSyncErrors)
            }

            if state.isLoggingEnabled {
                let code: DiagnosticEventCode = syncError.itemType != nil ? .syncItemTypeFailed : .syncFailed
                let event = DiagnosticEvent(
                    timestamp: syncError.timestamp,
                    level: syncError.kind == .cancelled ? .warning : .error,
                    category: .sync,
                    code: code,
                    fields: syncError.diagnosticFields() + extraFields
                )
                appendEvent(event, to: &state)
            }
            broadcast(state)
        }
        return syncError
    }

    /// Classifies an arbitrary `Error` via `DiagnosticRedactor` (discarding raw error strings)
    /// and records the resulting structured `SyncDiagnosticError`.
    @discardableResult
    public func recordSyncFailure(
        _ error: any Error,
        itemType: SyncDiagnosticItemType? = nil,
        pageIndex: Int? = nil,
        timestamp: Date = Date()
    ) -> SyncDiagnosticError {
        let classified = DiagnosticRedactor.classifyError(
            error,
            itemType: itemType,
            pageIndex: pageIndex,
            timestamp: timestamp
        )
        return recordSyncError(classified.syncError, extraFields: classified.extraFields)
    }

    /// Clears resolved sync errors (for a specific item type or all item types).
    public func clearSyncErrors(for itemType: SyncDiagnosticItemType? = nil) {
        state.withLock { state in
            if let itemType {
                state.activeSyncErrors.removeAll { $0.itemType == itemType }
            } else {
                state.activeSyncErrors.removeAll()
            }
            broadcast(state)
        }
    }

    /// Clears buffered diagnostic events while preserving current logging toggle state.
    public func clearLogs() {
        state.withLock { state in
            state.events.removeAll()
            broadcast(state)
        }
    }

    /// Clears all active sync errors and buffered events on sign-out so a subsequent account
    /// cannot view any previous account's sync failures or event history.
    public func clearAccountActivity() {
        state.withLock { state in
            state.activeSyncErrors.removeAll()
            state.events.removeAll()
            broadcast(state)
        }
    }

    /// Produces a user-exportable redacted diagnostic report in both plain-text and JSON forms.
    public func exportReport(
        context: DiagnosticEnvironmentContext,
        options: DiagnosticExportOptions = DiagnosticExportOptions(),
        now: Date = Date()
    ) -> RedactedDiagnosticReport {
        let snap = snapshot()
        let exportedErrors = options.includeActiveSyncErrors ? snap.activeSyncErrors : []
        let exportedEvents = options.includeEventLogs ? snap.events : []

        let generatedAtISO = DiagnosticTimestampFormatter.string(from: now)
        let stamp = DiagnosticTimestampFormatter.filenameStamp(from: now)

        let payload = RedactedDiagnosticReport.Payload(
            schemaVersion: 1,
            generatedAt: generatedAtISO,
            environment: context,
            loggingEnabled: snap.isLoggingEnabled,
            includedEventLogs: options.includeEventLogs,
            activeSyncErrors: exportedErrors,
            events: exportedEvents
        )

        let rawJSON = encodePayloadJSON(payload)
        let safeJSON = DiagnosticRedactor.redactFreeTextForSafety(rawJSON)

        let rawText = formatPlainText(payload: payload)
        let safeText = DiagnosticRedactor.redactFreeTextForSafety(rawText)

        return RedactedDiagnosticReport(
            generatedAt: now,
            suggestedTextFilename: "toccata-diagnostics-\(stamp).txt",
            suggestedJSONFilename: "toccata-diagnostics-\(stamp).json",
            plainText: safeText,
            jsonString: safeJSON,
            eventCount: exportedEvents.count,
            syncErrorCount: exportedErrors.count
        )
    }

    // MARK: - Private Helpers

    private func appendEvent(_ event: DiagnosticEvent, to state: inout State) {
        state.events.append(event)
        if state.events.count > maxEntries {
            state.events.removeFirst(state.events.count - maxEntries)
        }
    }

    private func makeSnapshot(from state: State) -> DiagnosticStoreSnapshot {
        DiagnosticStoreSnapshot(
            isLoggingEnabled: state.isLoggingEnabled,
            activeSyncErrors: state.activeSyncErrors,
            events: state.events
        )
    }

    // Yield is nonblocking. Publish under the mutation lock to preserve snapshot order.
    private func broadcast(_ state: State) {
        guard !state.continuations.isEmpty else { return }
        let snapshot = makeSnapshot(from: state)
        for continuation in state.continuations.values {
            continuation.yield(snapshot)
        }
    }

    private func encodePayloadJSON(_ payload: RedactedDiagnosticReport.Payload) -> String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        encoder.dateEncodingStrategy = .iso8601
        guard let data = try? encoder.encode(payload),
              let string = String(data: data, encoding: .utf8) else {
            return "{}"
        }
        return string
    }

    private func formatPlainText(payload: RedactedDiagnosticReport.Payload) -> String {
        var lines: [String] = [
            "Toccata Redacted Diagnostics Report",
            "Schema: \(payload.schemaVersion)",
            "Generated: \(payload.generatedAt)",
            "App: \(payload.environment.appName) \(payload.environment.appVersion.value) (\(payload.environment.buildNumber.value))",
            "Platform: \(payload.environment.platform.rawValue) \(payload.environment.osVersion.value)",
            "Optional Logging Enabled: \(payload.loggingEnabled ? "yes" : "no")",
            "Redaction Policy: Credentials, tokens, server addresses, private URLs, usernames, IDs, and signing material excluded.",
            ""
        ]

        lines.append("Active Sync Errors (\(payload.activeSyncErrors.count)):")
        if payload.activeSyncErrors.isEmpty {
            lines.append("  none")
        } else {
            for error in payload.activeSyncErrors {
                let ts = DiagnosticTimestampFormatter.string(from: error.timestamp)
                let fields = error.diagnosticFields().map { "\($0.key)=\($0.renderedValue)" }.joined(separator: " ")
                let actions = error.correctiveActions.map(\.rawValue).joined(separator: ",")
                lines.append("  - [\(ts)] \(fields) actions=\(actions)")
            }
        }

        lines.append("")
        if payload.includedEventLogs {
            lines.append("Events (\(payload.events.count)):")
            if payload.events.isEmpty {
                lines.append("  none")
            } else {
                for event in payload.events {
                    lines.append("  \(event.description)")
                }
            }
        } else {
            lines.append("Events: omitted by user choice")
        }

        return lines.joined(separator: "\n") + "\n"
    }
}
