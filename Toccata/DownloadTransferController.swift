import Foundation
import Observation
import os
import ToccataCore
#if os(iOS)
import UIKit
#endif

/// App-level `@MainActor @Observable` coordinator for durable offline audio downloads,
/// persisted transfer queues, independent download quality, and offline-capable account lifecycle.
@MainActor @Observable
final class DownloadTransferController {
    // MARK: - Observable State

    private(set) var activeScope: AccountScope?
    var manifestRecoveryID: UUID? { lastAppliedSummary.manifestRecoveryID }
    var manifestUnavailable: Bool { manifestRecoveryID != nil }
    private(set) var hasAttachedSession = false
    private(set) var transfers: [DownloadTransferRecord] = []
    private(set) var downloads: [DownloadedTrackRecord] = []
    private(set) var availableItemIDs: Set<String> = []
    var availableSongIDs: Set<Song.ID> { lastAppliedSummary.availableSongIDs }
    private(set) var activeCount = 0
    private(set) var queuedCount = 0
    private(set) var waitingForConnectionCount = 0
    private(set) var pendingCount = 0
    private(set) var failedCount = 0
    private(set) var completedCount = 0
    private(set) var totalDownloadedBytes: Int64 = 0
    private(set) var totalPendingBytesReceived: Int64 = 0
    private(set) var totalPendingExpectedBytes: Int64?
    private(set) var overallPendingProgress: Double?
    private(set) var statusErrorMessage: String?

    /// Invoked on `@MainActor` whenever `availableItemIDs` (raw Jellyfin item IDs) changes.
    @ObservationIgnored var onDownloadedItemIDsChanged: ((Set<String>) -> Void)?

    /// Download quality ceiling stored independently of `StreamingQualityStore`.
    var downloadQuality: StreamingQuality {
        didSet { if oldValue != downloadQuality { saveQualitySettings() } }
    }

    var preferredTranscodeCodec: TranscodeAudioCodec {
        didSet { if oldValue != preferredTranscodeCodec { saveQualitySettings() } }
    }

    var allowMultichannelDirectPlay: Bool {
        didSet { if oldValue != allowMultichannelDirectPlay { saveQualitySettings() } }
    }

    private func saveQualitySettings() {
        // The transfer manager reads this same store when it enqueues a new request.
        // A second asynchronous write could undo a later picker change.
        qualityStore.save(DownloadQualitySettings(
            quality: downloadQuality,
            preferredTranscodeCodec: preferredTranscodeCodec,
            allowMultichannelDirectPlay: allowMultichannelDirectPlay
        ))
    }

    // MARK: - Derived Properties

    var pendingTransfers: [DownloadTransferRecord] {
        transfers.filter { $0.state.isPending }
    }

    var activeTransfers: [DownloadTransferRecord] {
        transfers.filter { $0.state.isActive }
    }

    var queuedTransfers: [DownloadTransferRecord] {
        transfers.filter { $0.state == .queued || $0.state == .waitingForConnection }
    }

    var failedTransfers: [DownloadTransferRecord] {
        transfers.filter { $0.state == .failed }
    }

    var hasPendingTransfers: Bool { pendingCount > 0 }
    var hasFailedTransfers: Bool { failedCount > 0 }
    var hasDownloadsOrTransfers: Bool { !downloads.isEmpty || !transfers.isEmpty }

    var formattedTotalDownloadedSize: String {
        Self.formatByteCount(totalDownloadedBytes)
    }

    var summarySubtitle: String {
        var parts: [String] = []
        if completedCount > 0 {
            parts.append("\(completedCount) downloaded (\(formattedTotalDownloadedSize))")
        }
        if pendingCount > 0 {
            if waitingForConnectionCount == pendingCount {
                parts.append("\(pendingCount) waiting for connection")
            } else if activeCount > 0 {
                parts.append("\(pendingCount) transferring")
            } else {
                parts.append("\(pendingCount) queued")
            }
        }
        if failedCount > 0 {
            parts.append("\(failedCount) failed")
        }
        return parts.isEmpty ? String(localized: "No offline downloads") : parts.joined(separator: " · ")
    }

    // MARK: - Dependencies

    @ObservationIgnored let client: JellyfinClient
    @ObservationIgnored let manager: DownloadTransferManager
    @ObservationIgnored let qualityStore: DownloadQualityStore
    private var lastAppliedSummary: DownloadTransferSummary = .empty
    @ObservationIgnored private let observerTaskBox = OSAllocatedUnfairLock<Task<Void, Never>?>(initialState: nil)

    // MARK: - Initialization

    convenience init(client: JellyfinClient) {
        self.init(
            client: client,
            rootDirectory: DownloadTransferStorage.defaultRootDirectory(),
            qualityStore: DownloadQualityStore(),
            configuration: .default,
            onDownloadedItemIDsChanged: nil
        )
    }

    init(
        client: JellyfinClient,
        rootDirectory: URL = DownloadTransferStorage.defaultRootDirectory(),
        qualityStore: DownloadQualityStore = DownloadQualityStore(),
        configuration: DownloadTransferConfiguration = .default,
        onDownloadedItemIDsChanged: ((Set<String>) -> Void)? = nil
    ) {
        self.client = client
        self.qualityStore = qualityStore
        let initialQuality = qualityStore.settings
        self.downloadQuality = initialQuality.quality
        self.preferredTranscodeCodec = initialQuality.preferredTranscodeCodec
        self.allowMultichannelDirectPlay = initialQuality.allowMultichannelDirectPlay
        self.onDownloadedItemIDsChanged = onDownloadedItemIDsChanged

        let manager = DownloadTransferManager(
            client: client,
            rootDirectory: rootDirectory,
            qualityStore: qualityStore,
            configuration: configuration
        )
        self.manager = manager

        let task = Task { [weak self, manager] in
            let stream = manager.makeSummaryStream()
            for await _ in stream {
                guard !Task.isCancelled else { break }
                self?.applySummary(manager.currentSummary())
            }
        }
        observerTaskBox.withLock { $0 = task }
    }

    isolated deinit {
        #if os(iOS)
        if backgroundTask != .invalid { UIApplication.shared.endBackgroundTask(backgroundTask) }
        #endif
        observerTaskBox.withLock { task in
            task?.cancel()
            task = nil
        }
    }

    // MARK: - Synchronous Lookups

    /// Synchronously resolves the validated local file URL for a raw Jellyfin item ID, or `nil` if unavailable/invalid.
    func downloadedFileURL(forItemID itemID: String) -> URL? {
        manager.downloadedFileURL(forItemID: itemID)
    }

    func isDownloaded(itemID: String) -> Bool {
        availableItemIDs.contains(itemID) && manager.downloadedFileURL(forItemID: itemID) != nil
    }

    func transfer(forItemID itemID: String) -> DownloadTransferRecord? {
        lastAppliedSummary.transfer(forItemID: itemID)
    }

    func downloadedRecord(forItemID itemID: String) -> DownloadedTrackRecord? {
        lastAppliedSummary.downloadedRecord(forItemID: itemID)
    }

    func status(for tracks: [JellyfinTrack]) -> DownloadCollectionStatus {
        status(forItemIDs: tracks.map(\.id))
    }

    func status(forItemIDs itemIDs: [String]) -> DownloadCollectionStatus {
        lastAppliedSummary.status(forItemIDs: itemIDs)
    }

    // MARK: - Lifecycle (Offline Launch, Verified Session Reattach, Address Switch, Sign-Out)

    /// Loads durable downloads and persisted transfer queue for a saved `AccountScope` without requiring an authenticated session.
    func activateScope(_ scope: AccountScope) async {
        statusErrorMessage = nil
        await manager.activateScope(scope)
        applySummary(manager.currentSummary())
    }

    /// Loads durable downloads and persisted transfer queue for a saved `LibraryScope` without requiring an authenticated session.
    func activateScope(_ scope: LibraryScope) async {
        statusErrorMessage = nil
        await manager.activateScope(scope)
        applySummary(manager.currentSummary())
    }

    /// Loads durable downloads and persisted transfer queue for a saved `JellyfinAccountScope` without requiring an authenticated session.
    func activateScope(_ scope: JellyfinAccountScope) async {
        statusErrorMessage = nil
        await manager.activateScope(scope)
        applySummary(manager.currentSummary())
    }

    /// Attaches a verified `JellyfinSession` and resumes pending transfers for that account.
    func attachSession(_ session: JellyfinSession, resumePending: Bool = true) async {
        statusErrorMessage = nil
        await manager.attachSession(session, resumePending: resumePending)
        applySummary(manager.currentSummary())
    }

    /// Convenience alias mirroring `LibrarySyncController.handleSessionActivated`.
    func handleSessionActivated(_ session: JellyfinSession, resumePending: Bool = true) async {
        await attachSession(session, resumePending: resumePending)
    }

    /// Updates the session after a verified alternate address switch while preserving all downloads and transfers.
    func updateSessionAddress(_ session: JellyfinSession) async {
        await manager.updateSessionAddress(session)
        applySummary(manager.currentSummary())
    }

    /// Detaches the active session (e.g., offline transition) without removing durable downloads.
    func detachSession() async {
        await manager.detachSession()
        applySummary(manager.currentSummary())
    }

    func purgeAccount(_ scope: JellyfinAccountScope) async -> Bool {
        defer { applySummary(manager.currentSummary()) }
        do {
            try await manager.purgeAccount(scope)
            statusErrorMessage = nil
            return true
        } catch {
            statusErrorMessage = error.localizedDescription
            return false
        }
    }

    /// Cancels active transfers and purges all durable downloads and queue records for the signed-out account.
    func handleSignOut(purgeScope: AccountScope? = nil) async {
        do {
            try await manager.handleSignOut(purgeScope: purgeScope)
            statusErrorMessage = nil
        } catch {
            statusErrorMessage = error.localizedDescription
        }
        applySummary(manager.currentSummary())
    }

    func handleSignOut(purgeScope: LibraryScope) async {
        await handleSignOut(purgeScope: AccountScope(serverID: purgeScope.serverID, userID: purgeScope.userID))
    }

    func handleSignOut(purgeScope: JellyfinAccountScope) async {
        await handleSignOut(purgeScope: AccountScope(serverID: purgeScope.serverID, userID: purgeScope.userID))
    }

    func recoverManifest(_ id: UUID, discardConfirmed: Bool = false) async {
        guard manifestRecoveryID == id else { return }
        statusErrorMessage = nil
        do {
            try await manager.recoverManifest(id, discardConfirmed: discardConfirmed)
        } catch {
            if manager.currentSummary().manifestRecoveryID == id {
                statusErrorMessage = String(localized: "Could not restore downloads. Unlock the device and try again.")
            }
        }
        applySummary(manager.currentSummary())
    }

    // MARK: - Enqueue, Cancel, Retry & Removal Actions

    @discardableResult
    func enqueue(_ track: JellyfinTrack, quality: StreamingQuality? = nil) async -> DownloadEnqueueResult {
        await enqueue([track], quality: quality)
    }

    @discardableResult
    func enqueue(_ tracks: [JellyfinTrack], quality: StreamingQuality? = nil) async -> DownloadEnqueueResult {
        statusErrorMessage = nil
        guard let scope = activeScope else {
            statusErrorMessage = DownloadTransferError.noActiveScope.localizedDescription
            return .empty
        }
        let result = await manager.enqueue(tracks, quality: quality, for: scope)
        applySummary(manager.currentSummary())
        if result == .empty, !tracks.isEmpty, activeScope == scope {
            statusErrorMessage = String(localized: "Could not queue the download. Please try again.")
        }
        return result
    }

    /// Fire-and-forget convenience helper for SwiftUI button actions.
    func enqueueTracks(_ tracks: [JellyfinTrack], quality: StreamingQuality? = nil) {
        Task { [weak self, activeScope] in
            guard let self, self.activeScope == activeScope else { return }
            _ = await self.enqueue(tracks, quality: quality)
        }
    }

    func enqueueTrack(_ track: JellyfinTrack, quality: StreamingQuality? = nil) {
        enqueueTracks([track], quality: quality)
    }

    func cancelTransfer(itemID: String) async {
        await manager.cancelTransfer(itemID: itemID)
        applySummary(manager.currentSummary())
    }

    func cancelTransfers(itemIDs: [String]) async {
        await manager.cancelTransfers(itemIDs: itemIDs)
        applySummary(manager.currentSummary())
    }

    func cancelAllTransfers() async {
        await manager.cancelAllTransfers()
        applySummary(manager.currentSummary())
    }

    func retryTransfer(itemID: String) async {
        statusErrorMessage = nil
        await manager.retryTransfer(itemID: itemID)
        applySummary(manager.currentSummary())
    }

    func retryAllFailed() async {
        statusErrorMessage = nil
        await manager.retryAllFailed()
        applySummary(manager.currentSummary())
    }

    func resumePendingTransfers() async {
        statusErrorMessage = nil
        await manager.resumePendingTransfers()
        applySummary(manager.currentSummary())
    }

    func removeDownload(itemID: String) async {
        do {
            try await manager.removeDownload(itemID: itemID)
            statusErrorMessage = nil
        } catch {
            statusErrorMessage = error.localizedDescription
        }
        applySummary(manager.currentSummary())
    }

    func removeDownloads(itemIDs: [String], cancelPending: Bool = true) async {
        do {
            try await manager.removeDownloads(itemIDs: itemIDs, cancelPending: cancelPending)
            statusErrorMessage = nil
        } catch {
            statusErrorMessage = error.localizedDescription
        }
        applySummary(manager.currentSummary())
    }

    func removeDownloads(for tracks: [JellyfinTrack], cancelPending: Bool = true) async {
        await removeDownloads(itemIDs: tracks.map(\.id), cancelPending: cancelPending)
    }

    func removeAllDownloads(confirmed: Bool) async {
        do {
            try await manager.removeAllDownloads(confirmed: confirmed)
            statusErrorMessage = nil
        } catch {
            statusErrorMessage = error.localizedDescription
        }
        applySummary(manager.currentSummary())
    }

    func waitUntilIdle() async {
        await manager.waitUntilIdle()
        applySummary(manager.currentSummary())
    }

    // MARK: - Formatting & Internal Sync

    static func formatByteCount(_ bytes: Int64) -> String {
        ByteCountFormatter.string(fromByteCount: max(0, bytes), countStyle: .file)
    }

    // Keep the text after the received count stationary at whole MB and GB values.
    private static let progressFormatter: ByteCountFormatter = {
        let formatter = ByteCountFormatter()
        formatter.countStyle = .file
        formatter.zeroPadsFractionDigits = true
        formatter.allowsNonnumericFormatting = false
        return formatter
    }()

    static func formatProgressBytes(_ bytes: Int64) -> String {
        progressFormatter.string(fromByteCount: max(0, bytes))
    }

    #if os(iOS)
    @ObservationIgnored private var foreground = true
    @ObservationIgnored private var backgroundPolicy = DownloadBackgroundPolicy()
    @ObservationIgnored private var backgroundTask: UIBackgroundTaskIdentifier = .invalid
    @ObservationIgnored private var executionTransition: Task<Void, Never>?

    @ObservationIgnored private var audioPlaying = false

    func setAudioPlaying(_ playing: Bool) {
        guard playing != audioPlaying else { return }
        audioPlaying = playing
        updateExecutionWindow()
    }

    func setForeground(_ active: Bool) {
        foreground = active
        updateExecutionWindow()
    }

    private func updateExecutionWindow() {
        let scope = hasAttachedSession && activeCount > 0 ? activeScope : nil
        let actions = backgroundPolicy.update(isForeground: foreground, activeScope: scope, audioPlaying: audioPlaying)
        applyExecutionActions(actions)
    }

    private func applyExecutionActions(_ actions: [DownloadBackgroundPolicy.Action]) {
        for action in actions {
            switch action {
            case let .begin(id):
                backgroundTask = UIApplication.shared.beginBackgroundTask(withName: "Finish music downloads") { [weak self] in
                    self?.expireExecutionWindow(id)
                }
                if backgroundTask == .invalid { expireExecutionWindow(id) }
            case .end:
                if backgroundTask != .invalid {
                    UIApplication.shared.endBackgroundTask(backgroundTask)
                    backgroundTask = .invalid
                }
            case .pause, .resume:
                // End UIKit time synchronously. If iOS suspends us during the drain,
                // the foreground transition must still wait for the staging files.
                let previous = executionTransition
                executionTransition = Task { [manager] in
                    await previous?.value
                    await manager.setBackgroundExecutionExpired(action == .pause)
                }
            }
        }
    }

    private func expireExecutionWindow(_ id: UUID) {
        let actions = backgroundPolicy.expire(id)
        applyExecutionActions(actions)
    }
    #endif

    private func applySummary(_ summary: DownloadTransferSummary) {
        guard summary != lastAppliedSummary else { return }
        let previousAvailable = availableItemIDs
        lastAppliedSummary = summary

        activeScope = summary.scope
        hasAttachedSession = summary.hasAttachedSession
        transfers = summary.transfers
        downloads = summary.downloads
        availableItemIDs = summary.availableItemIDs
        activeCount = summary.activeCount
        queuedCount = summary.queuedCount
        waitingForConnectionCount = summary.waitingForConnectionCount
        pendingCount = summary.pendingCount
        failedCount = summary.failedCount
        completedCount = summary.completedCount
        totalDownloadedBytes = summary.totalDownloadedBytes
        totalPendingBytesReceived = summary.totalPendingBytesReceived
        totalPendingExpectedBytes = summary.totalPendingExpectedBytes
        overallPendingProgress = summary.overallPendingProgress

        #if os(iOS)
        updateExecutionWindow()
        #endif
        if previousAvailable != summary.availableItemIDs {
            onDownloadedItemIDsChanged?(summary.availableItemIDs)
        }
    }
}
