import Foundation
import os

/// Internal error used during streaming ingestion to signal retryable premature truncation or range resets.
private enum DownloadIngestionError: Error, Sendable {
    case truncated(expected: Int64?, actual: Int64)
    case oversized(expected: Int64, actual: Int64)
    case rangeResetRequired
    case noSessionAvailable
    case cancelled
}

/// Thread-safe, actor-isolated coordinator for durable offline audio downloads and persisted transfer queues.
///
/// Key guarantees:
/// - Scoped strictly to canonical `(serverID, userID)` independent of server URL/hostname.
/// - Supports offline launch with a saved `AccountScope` or `LibraryScope` without an authenticated session,
///   exposing validated completed files synchronously and resuming persisted transfers once a verified session attaches.
/// - Concurrent bounded streaming directly to disk via `JellyfinClient.preparePlayback` + `HTTPTransport.stream`.
/// - Validates byte completion and CoreAudio decodability (`DownloadMediaValidator`) prior to atomic publish.
/// - Deduplicates overlapping track/album/playlist requests by raw Jellyfin item ID.
/// - Stores zero credentials, tokens, or server URLs on disk.
public actor DownloadTransferManager {
    private struct PublishedSnapshot: Sendable {
        var summary: DownloadTransferSummary
        var fileEntries: [String: (url: URL, expectedSizeBytes: Int64)]

        static let empty = PublishedSnapshot(summary: .empty, fileEntries: [:])
    }

    private struct CallbackBox: Sendable {
        var onDownloadedItemIDsChanged: (@Sendable (Set<String>) -> Void)?
        var lastNotifiedIDs: Set<String> = []
    }

    // MARK: - Dependencies

    nonisolated public let client: JellyfinClient
    nonisolated public let storage: DownloadTransferStorage
    nonisolated public let qualityStore: DownloadQualityStore
    nonisolated public let configuration: DownloadTransferConfiguration

    // MARK: - Lock-Protected Synchronous Snapshot & Streams

    private let publishedSnapshot = OSAllocatedUnfairLock<PublishedSnapshot>(initialState: .empty)
    private let callbackBox: OSAllocatedUnfairLock<CallbackBox>
    private let streamContinuations = OSAllocatedUnfairLock<[UUID: AsyncStream<DownloadTransferSummary>.Continuation]>(initialState: [:])

    // MARK: - Actor-Isolated State

    private var isChangingScope = false
    private var resumeAfterScopeChanges = false
    private var scopeWaiters: [CheckedContinuation<Void, Never>] = []
    private var scopeEpoch: UInt64 = 0
    private var activeAccountKey: DownloadAccountKey?
    // Keep an unreadable scope available for explicit sign-out, but never for writes.
    private var unavailableAccountKey: DownloadAccountKey?
    private var manifestRecoveryID: UUID?
    private var attachedSession: JellyfinSession?
    private var transferOrder: [String] = []
    private var transfersByID: [String: DownloadTransferRecord] = [:]
    private var downloadsByID: [String: DownloadedTrackRecord] = [:]
    private var backgroundExecutionExpired = false
    private var activeTasks: [String: Task<Void, Never>] = [:]

    // MARK: - Initialization

    public init(
        client: JellyfinClient,
        rootDirectory: URL = DownloadTransferStorage.defaultRootDirectory(),
        qualityStore: DownloadQualityStore = DownloadQualityStore(),
        configuration: DownloadTransferConfiguration = .default,
        onDownloadedItemIDsChanged: (@Sendable (Set<String>) -> Void)? = nil
    ) {
        self.client = client
        self.storage = DownloadTransferStorage(rootDirectory: rootDirectory)
        self.qualityStore = qualityStore
        self.configuration = configuration
        self.callbackBox = OSAllocatedUnfairLock(
            initialState: CallbackBox(onDownloadedItemIDsChanged: onDownloadedItemIDsChanged)
        )
    }

    // MARK: - Synchronous Fast-Path Lookups (Nonisolated)

    /// Raw Jellyfin item IDs with validated durable files available for offline playback.
    nonisolated public var availableItemIDs: Set<String> {
        publishedSnapshot.withLock { $0.summary.availableItemIDs }
    }

    /// Synchronous lookup returning the durable local file URL for `itemID` iff the file is published
    /// for the active account and passes existence/size verification on disk.
    nonisolated public func downloadedFileURL(forItemID itemID: String) -> URL? {
        let normalized = itemID.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !normalized.isEmpty else { return nil }
        guard let entry = publishedSnapshot.withLock({ $0.fileEntries[normalized] }) else {
            return nil
        }
        guard DownloadMediaValidator.isPublishedFileValid(
            at: entry.url,
            expectedSizeBytes: entry.expectedSizeBytes
        ) else {
            return nil
        }
        return entry.url
    }

    /// Returns the latest immutable snapshot of transfers, downloads, counts, and sizes.
    nonisolated public func currentSummary() -> DownloadTransferSummary {
        publishedSnapshot.withLock { $0.summary }
    }

    /// Computes aggregate download status for any single track, album, or playlist given raw item IDs.
    nonisolated public func status(forItemIDs itemIDs: [String]) -> DownloadCollectionStatus {
        currentSummary().status(forItemIDs: itemIDs)
    }

    /// Current download quality settings (independent of streaming quality).
    nonisolated public var qualitySettings: DownloadQualitySettings {
        qualityStore.settings
    }

    /// Registers or replaces the callback invoked whenever `availableItemIDs` changes.
    nonisolated public func setOnDownloadedItemIDsChanged(_ handler: (@Sendable (Set<String>) -> Void)?) {
        callbackBox.withLock { $0.onDownloadedItemIDsChanged = handler }
    }

    /// Creates a multicast observation stream emitting the current summary immediately and every subsequent update.
    nonisolated public func makeSummaryStream() -> AsyncStream<DownloadTransferSummary> {
        let id = UUID()
        return AsyncStream(bufferingPolicy: .bufferingNewest(1)) { continuation in
            streamContinuations.withLock {
                $0[id] = continuation
                continuation.yield(currentSummary())
            }
            continuation.onTermination = { [weak self] _ in
                self?.streamContinuations.withLock { _ = $0.removeValue(forKey: id) }
            }
        }
    }

    // MARK: - Download Quality Settings

    public func setDownloadQuality(_ quality: StreamingQuality) {
        qualityStore.update { $0.quality = quality }
    }

    public func updateDownloadQualitySettings(_ settings: DownloadQualitySettings) {
        qualityStore.save(settings)
    }

    // MARK: - Lifecycle: Offline Scope Activation, Session Attach & Address Switch

    /// Activates an account scope without requiring an authenticated `JellyfinSession` (offline launch).
    /// Immediately loads validated completed downloads for synchronous playback and recovers unfinished transfers.
    public func activateScope(_ scope: AccountScope) async {
        guard let key = DownloadAccountKey(scope: scope) else { return }
        await activateAccountKey(key, session: nil, resumePending: false)
    }

    /// Activates a `LibraryScope` without requiring an authenticated `JellyfinSession`.
    public func activateScope(_ scope: LibraryScope) async {
        guard let key = DownloadAccountKey(scope: scope) else { return }
        await activateAccountKey(key, session: nil, resumePending: false)
    }

    /// Activates a `JellyfinAccountScope` without requiring an authenticated `JellyfinSession`.
    public func activateScope(_ scope: JellyfinAccountScope) async {
        guard let key = DownloadAccountKey(scope: scope) else { return }
        await activateAccountKey(key, session: nil, resumePending: false)
    }

    /// Attaches a verified `JellyfinSession`.
    /// - If the canonical `(serverID, userID)` matches the currently active scope (reattachment after offline launch
    ///   or server address switch), preserves all loaded downloads & transfers and resumes pending transfers.
    /// - If the account changed, cancels active tasks for the previous scope without deleting its durable files,
    ///   switches to the new account's isolated storage, and optionally resumes its pending transfers.
    public func attachSession(_ session: JellyfinSession, resumePending: Bool = true) async {
        guard let key = DownloadAccountKey(session: session) else { return }
        await activateAccountKey(key, session: session, resumePending: resumePending)
    }

    /// Alias for `attachSession(_:resumePending:)` mirroring `LibrarySyncController`.
    public func handleSessionActivated(_ session: JellyfinSession, resumePending: Bool = true) async {
        await attachSession(session, resumePending: resumePending)
    }

    /// Updates the attached session after a verified alternate server address switch for the same account.
    /// Preserves all durable files and queued transfers; future negotiations and retries use the new address.
    public func updateSessionAddress(_ session: JellyfinSession) async {
        await beginScopeChange()
        defer { endScopeChange(resumePending: true) }
        guard !Task.isCancelled, let key = DownloadAccountKey(session: session),
              (activeAccountKey ?? unavailableAccountKey) == key else { return }
        attachedSession = session
        requeueWaitingTransfers()
        publishCurrentSummary()
    }

    /// Detaches the authenticated session (e.g., going offline or session expiration without signing out).
    /// Cancels in-flight network requests, preserves valid partial staging files and durable completed files,
    /// and transitions active/queued transfers to `.waitingForConnection`.
    public func detachSession() async {
        await beginScopeChange()
        defer { endScopeChange() }
        attachedSession = nil
        guard activeAccountKey != nil else { return }
        await parkWorkers(as: .waitingForConnection)
    }

    /// The iOS execution budget belongs to the process. A change of account must
    /// not start another worker after expiration or revive an old session.
    public func setBackgroundExecutionExpired(_ expired: Bool) async {
        await beginScopeChange()
        defer { endScopeChange(resumePending: !expired) }
        guard backgroundExecutionExpired != expired else { return }
        backgroundExecutionExpired = expired
        if expired, !activeTasks.isEmpty {
            await parkWorkers(as: .queued)
        }
    }

    private func parkWorkers(as pendingState: DownloadTransferState) async {
        scopeEpoch &+= 1
        await cancelActiveTasksAndWait()

        if let key = activeAccountKey {
            var didChange = false
            for id in transferOrder {
                guard var record = transfersByID[id] else { continue }
                if record.state == .downloading || record.state == .validating || record.state == .queued {
                    if let stagingName = record.stagingFileName,
                       record.supportsByteRangeResume,
                       let expected = record.expectedBytes,
                       let stagingURL = try? storage.stagingFileURL(relativeFileName: stagingName, for: key),
                       let diskSize = storage.fileSize(at: stagingURL),
                       diskSize > 0, diskSize <= expected {
                        record.bytesReceived = diskSize
                    } else if record.stagingFileName != nil {
                        storage.removeStagingFile(record.stagingFileName, for: key)
                        record.stagingFileName = nil
                        record.bytesReceived = 0
                        record.supportsByteRangeResume = false
                    }
                    record.state = pendingState
                    record.updatedAt = Date()
                    transfersByID[id] = record
                    didChange = true
                }
            }
            if didChange {
                persistManifestIfActive()
            }
        }
        publishCurrentSummary()
    }

    /// Cancels all active transfers, invalidates in-flight callbacks, resets in-memory state,
    /// and purges durable files, staging files, and manifests for the active and/or specified account scope.
    public func handleSignOut(purgeScope: AccountScope? = nil) async throws {
        let extraKey = purgeScope.flatMap { DownloadAccountKey(scope: $0) }
        try await performSignOut(extraPurgeKey: extraKey)
    }

    public func handleSignOut(purgeScope: LibraryScope) async throws {
        try await performSignOut(extraPurgeKey: DownloadAccountKey(scope: purgeScope))
    }

    public func handleSignOut(purgeScope: JellyfinAccountScope) async throws {
        try await performSignOut(extraPurgeKey: DownloadAccountKey(scope: purgeScope))
    }

    /// Account replacement can finish after a new account has attached.
    /// Never detach or purge the replacement's transfers.
    public func purgeAccount(_ scope: JellyfinAccountScope) async throws {
        guard let key = DownloadAccountKey(scope: scope) else { return }
        await beginScopeChange()
        defer { endScopeChange(resumePending: true) }
        if (activeAccountKey ?? unavailableAccountKey) == key {
            try await signOutDuringScopeChange(extraPurgeKey: key)
        } else {
            try storage.purge(for: key)
        }
    }

    private func performSignOut(extraPurgeKey: DownloadAccountKey?) async throws {
        await beginScopeChange()
        defer { endScopeChange() }
        try await signOutDuringScopeChange(extraPurgeKey: extraPurgeKey)
    }

    private func signOutDuringScopeChange(extraPurgeKey: DownloadAccountKey?) async throws {
        let outgoingKey = activeAccountKey ?? unavailableAccountKey
        unavailableAccountKey = nil
        manifestRecoveryID = nil
        scopeEpoch &+= 1
        attachedSession = nil
        activeAccountKey = nil
        transferOrder.removeAll()
        transfersByID.removeAll()
        downloadsByID.removeAll()
        publishCurrentSummary()

        await cancelActiveTasksAndWait()

        var keysToPurge: [DownloadAccountKey] = []
        if let outgoingKey {
            keysToPurge.append(outgoingKey)
        }
        if let extraPurgeKey, !keysToPurge.contains(extraPurgeKey) {
            keysToPurge.append(extraPurgeKey)
        }

        var firstError: Error?
        for key in keysToPurge {
            do {
                try storage.purge(for: key)
            } catch {
                if firstError == nil { firstError = error }
            }
        }
        if let firstError {
            throw firstError
        }
    }

    private func activateAccountKey(
        _ key: DownloadAccountKey,
        session: JellyfinSession?,
        resumePending: Bool
    ) async {
        await beginScopeChange()
        defer { endScopeChange(resumePending: resumePending) }
        guard !Task.isCancelled else { return }
        // Same canonical account scope already active: reattach/update session without losing state.
        if activeAccountKey == key {
            if let session {
                attachedSession = session
                requeueWaitingTransfers()
            }
            publishCurrentSummary()
            return
        }

        resumeAfterScopeChanges = false
        // Switching to a different account scope: invalidate old epoch & cancel active tasks without purging old disk state.
        attachedSession = nil
        scopeEpoch &+= 1
        await cancelActiveTasksAndWait()

        guard let reconciled = try? storage.reconcileOnLoad(for: key, hasSession: session != nil) else {
            // Leave the original manifest untouched so the next activation can retry.
            activeAccountKey = nil
            unavailableAccountKey = key
            manifestRecoveryID = UUID()
            attachedSession = session
            transferOrder.removeAll()
            transfersByID.removeAll()
            downloadsByID.removeAll()
            publishCurrentSummary()
            return
        }
        attachedSession = session
        install(reconciled, for: key)
    }

    /// Retry first, even after confirmation. A temporarily inaccessible index may be readable again.
    public func recoverManifest(_ id: UUID, discardConfirmed: Bool = false) async throws {
        await beginScopeChange()
        defer { endScopeChange(resumePending: true) }
        try Task.checkCancellation()
        guard let key = unavailableAccountKey, id == manifestRecoveryID else {
            throw DownloadTransferError.invalidScope
        }
        if discardConfirmed, (try? storage.loadManifest(for: key)) == nil {
            try storage.purge(for: key)
            try storage.saveManifest(.empty, for: key)
        }
        let reconciled = try storage.reconcileOnLoad(for: key, hasSession: attachedSession != nil)
        install(reconciled, for: key)
    }

    private func install(_ reconciled: DownloadStorageReconciliationResult, for key: DownloadAccountKey) {
        manifestRecoveryID = nil
        unavailableAccountKey = nil
        activeAccountKey = key
        transferOrder = reconciled.transfers.map(\.id)
        transfersByID = Dictionary(reconciled.transfers.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        downloadsByID = Dictionary(reconciled.downloads.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })

        publishCurrentSummary()
    }

    // MARK: - Enqueueing (Tracks, Albums, Playlists — Deduplicated by Raw Item ID)

    /// Enqueues a single `JellyfinTrack` using the current independent download quality setting (or an explicit override).
    @discardableResult
    public func enqueue(
        _ track: JellyfinTrack,
        quality: StreamingQuality? = nil
    ) async -> DownloadEnqueueResult {
        await enqueue([track], quality: quality)
    }

    /// Enqueues one or more `JellyfinTrack` values (single track, album, or playlist).
    /// Overlapping requests and duplicate playlist entries share a single transfer and durable file by raw Jellyfin item ID.
    @discardableResult
    public func enqueue(
        _ tracks: [JellyfinTrack],
        quality: StreamingQuality? = nil
    ) async -> DownloadEnqueueResult {
        guard !isChangingScope, let key = activeAccountKey else { return .empty }
        return enqueueTracks(tracks, quality: quality, for: key)
    }

    /// A UI request can wait for a worker drain only when its originating account is known.
    public func enqueue(_ tracks: [JellyfinTrack], quality: StreamingQuality? = nil,
                        for scope: AccountScope) async -> DownloadEnqueueResult {
        await beginScopeChange()
        var resume = false
        defer { endScopeChange(resumePending: resume) }
        guard !Task.isCancelled, let key = activeAccountKey, key == DownloadAccountKey(scope: scope) else {
            return .empty
        }
        let result = enqueueTracks(tracks, quality: quality, for: key)
        resume = !result.enqueuedItemIDs.isEmpty
        return result
    }

    private func enqueueTracks(_ tracks: [JellyfinTrack], quality: StreamingQuality?,
                               for key: DownloadAccountKey) -> DownloadEnqueueResult {
        let currentSettings = qualityStore.settings
        let effectiveQuality = quality ?? currentSettings.quality
        let initialState: DownloadTransferState = (attachedSession != nil) ? .queued : .waitingForConnection

        var seenInRequest = Set<String>()
        var enqueuedIDs: [String] = []
        var alreadyQueuedIDs: [String] = []
        var alreadyDownloadedIDs: [String] = []
        var didMutate = false

        for track in tracks {
            let itemID = track.id.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !itemID.isEmpty else { continue }
            guard seenInRequest.insert(itemID).inserted else { continue }

            // Check if a validated durable file already exists on disk.
            if let existingDownload = downloadsByID[itemID] {
                if let url = try? storage.publishedFileURL(relativeFileName: existingDownload.relativeFileName, for: key),
                   DownloadMediaValidator.isPublishedFileValid(at: url, expectedSizeBytes: existingDownload.fileSizeBytes) {
                    alreadyDownloadedIDs.append(itemID)
                    continue
                } else {
                    // File vanished externally: remove broken catalog record and re-queue cleanly.
                    downloadsByID.removeValue(forKey: itemID)
                    didMutate = true
                }
            }

            // Check if an overlapping transfer already exists for this raw item ID.
            if var existingTransfer = transfersByID[itemID] {
                if existingTransfer.state == .failed {
                    // Re-queueing a failed item retries it in place without creating a duplicate.
                    storage.removeStagingFile(existingTransfer.stagingFileName, for: key)
                    existingTransfer.stagingFileName = nil
                    existingTransfer.bytesReceived = 0
                    existingTransfer.expectedBytes = effectiveQuality == .maximum ? track.sizeBytes : nil
                    existingTransfer.supportsByteRangeResume = false
                    existingTransfer.resumeContainer = nil
                    existingTransfer.negotiatedDeliveryMethod = nil
                    existingTransfer.track = DownloadTrackSnapshot(track: track)
                    existingTransfer.requestedQuality = effectiveQuality
                    existingTransfer.preferredTranscodeCodec = currentSettings.preferredTranscodeCodec
                    existingTransfer.allowMultichannelDirectPlay = currentSettings.allowMultichannelDirectPlay
                    existingTransfer.state = initialState
                    existingTransfer.attemptCount = 0
                    existingTransfer.failure = nil
                    existingTransfer.updatedAt = Date()
                    transfersByID[itemID] = existingTransfer
                    enqueuedIDs.append(itemID)
                    didMutate = true
                } else {
                    alreadyQueuedIDs.append(itemID)
                }
                continue
            }

            let record = DownloadTransferRecord(
                track: DownloadTrackSnapshot(track: track),
                requestedQuality: effectiveQuality,
                preferredTranscodeCodec: currentSettings.preferredTranscodeCodec,
                allowMultichannelDirectPlay: currentSettings.allowMultichannelDirectPlay,
                state: initialState,
                bytesReceived: 0,
                expectedBytes: effectiveQuality == .maximum ? track.sizeBytes : nil
            )
            transferOrder.append(itemID)
            transfersByID[itemID] = record
            enqueuedIDs.append(itemID)
            didMutate = true
        }

        if didMutate {
            persistManifestIfActive()
            publishCurrentSummary()
            pumpQueueIfPossible()
        }

        return DownloadEnqueueResult(
            enqueuedItemIDs: enqueuedIDs,
            alreadyQueuedItemIDs: alreadyQueuedIDs,
            alreadyDownloadedItemIDs: alreadyDownloadedIDs
        )
    }

    // MARK: - Cancellation & Retry

    /// Cancels a single queued, waiting, active, or failed transfer and cleans up its staging file.
    public func cancelTransfer(itemID: String) async {
        await cancelTransfers(itemIDs: [itemID])
    }

    /// Cancels multiple transfers by raw item ID.
    public func cancelTransfers(itemIDs: [String]) async {
        let ids = Set(itemIDs.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) })
        let tasks = removeTransfers(itemIDs: ids)
        persistManifestIfActive()
        publishCurrentSummary()
        pumpQueueIfPossible()
        for task in tasks { await task.value }
    }

    /// Cancels all pending and failed transfers in the queue, leaving already-completed downloads intact.
    public func cancelAllTransfers() async {
        await cancelTransfers(itemIDs: transferOrder)
    }

    private func removeTransfers(itemIDs: Set<String>) -> [Task<Void, Never>] {
        guard let key = activeAccountKey else { return [] }
        var tasks: [Task<Void, Never>] = []
        for id in itemIDs {
            if let record = transfersByID.removeValue(forKey: id) {
                if let task = activeTasks[id] {
                    task.cancel()
                    tasks.append(task)
                }
                storage.removeStagingFile(record.stagingFileName, for: key)
            }
        }
        transferOrder.removeAll { itemIDs.contains($0) }
        return tasks
    }

    /// Retries a single failed (or waiting) transfer.
    public func retryTransfer(itemID: String) async {
        let normalized = itemID.trimmingCharacters(in: .whitespacesAndNewlines)
        guard var record = transfersByID[normalized],
              record.state == .failed || record.state == .waitingForConnection else {
            return
        }
        record.state = (attachedSession != nil) ? .queued : .waitingForConnection
        record.failure = nil
        record.attemptCount = 0
        record.updatedAt = Date()
        transfersByID[normalized] = record
        persistManifestIfActive()
        publishCurrentSummary()
        pumpQueueIfPossible()
    }

    /// Retries all failed transfers in the queue.
    public func retryAllFailed() async {
        var mutated = false
        let targetState: DownloadTransferState = (attachedSession != nil) ? .queued : .waitingForConnection
        for id in transferOrder {
            if var record = transfersByID[id], record.state == .failed {
                record.state = targetState
                record.failure = nil
                record.attemptCount = 0
                record.updatedAt = Date()
                transfersByID[id] = record
                mutated = true
            }
        }
        if mutated {
            persistManifestIfActive()
            publishCurrentSummary()
            pumpQueueIfPossible()
        }
    }

    /// Resumes any `.waitingForConnection` transfers when an authenticated session is attached.
    public func resumePendingTransfers() async {
        guard attachedSession != nil else { return }
        requeueWaitingTransfers()
        pumpQueueIfPossible()
    }

    private func requeueWaitingTransfers() {
        for id in transferOrder {
            if var record = transfersByID[id], record.state == .waitingForConnection {
                record.state = .queued
                record.failure = nil
                record.updatedAt = Date()
                transfersByID[id] = record
            }
        }
        persistManifestIfActive()
    }

    // MARK: - Removal (Individual & Confirmation-Gated Delete All)

    /// Removes a single downloaded track from durable storage.
    public func removeDownload(itemID: String) async throws {
        guard let key = activeAccountKey else { throw DownloadTransferError.noActiveScope }
        let normalized = itemID.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let removed = downloadsByID.removeValue(forKey: normalized) else { return }
        storage.removePublishedFile(removed.relativeFileName, for: key)
        defer { publishCurrentSummary() }
        try persistManifestOrThrow(for: key)
    }

    /// Removes multiple downloaded tracks (for example, an album or playlist) and optionally cancels pending transfers for them.
    public func removeDownloads(itemIDs: [String], cancelPending: Bool = true) async throws {
        guard let key = activeAccountKey else { throw DownloadTransferError.noActiveScope }
        let normalizedIDs = Set(itemIDs.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty })
        guard !normalizedIDs.isEmpty else { return }

        let tasks = cancelPending ? removeTransfers(itemIDs: normalizedIDs) : []
        for id in normalizedIDs {
            if let removed = downloadsByID.removeValue(forKey: id) {
                storage.removePublishedFile(removed.relativeFileName, for: key)
            }
        }
        do {
            try persistManifestOrThrow(for: key)
        } catch {
            publishCurrentSummary()
            throw error
        }
        publishCurrentSummary()
        pumpQueueIfPossible()
        for task in tasks { await task.value }
    }

    /// Deletes all completed downloads and cancels all pending transfers for the active account.
    /// Requires `confirmed == true`; throws `DownloadTransferError.confirmationRequired` otherwise.
    public func removeAllDownloads(confirmed: Bool) async throws {
        guard confirmed else {
            throw DownloadTransferError.confirmationRequired
        }
        try await removeDownloads(itemIDs: transferOrder + Array(downloadsByID.keys))
    }

    /// Awaits completion of all currently active download worker tasks (primarily useful for deterministic tests).
    public func waitUntilIdle() async {
        while !activeTasks.isEmpty {
            let current = Array(activeTasks.values)
            for task in current {
                await task.value
            }
        }
    }

    // MARK: - Concurrent Transfer Scheduler

    private func pumpQueueIfPossible() {
        guard !backgroundExecutionExpired, !isChangingScope, let key = activeAccountKey,
              attachedSession != nil else {
            return
        }

        let maxConcurrent = configuration.maxConcurrentDownloads
        while activeTasks.count < maxConcurrent {
            guard let nextID = transferOrder.first(where: { id in
                guard let record = transfersByID[id] else { return false }
                return record.state == .queued && activeTasks[id] == nil
            }) else {
                break
            }

            guard var record = transfersByID[nextID] else { continue }
            record.state = .downloading
            record.failure = nil
            record.updatedAt = Date()
            transfersByID[nextID] = record

            let epoch = scopeEpoch
            let snapshotRecord = record
            let worker = Task.detached(priority: .utility) { [weak self] in
                guard let self else { return }
                await self.runTransferWorker(
                    itemID: nextID,
                    initialRecord: snapshotRecord,
                    accountKey: key,
                    epoch: epoch
                )
            }
            activeTasks[nextID] = worker
        }

        persistManifestIfActive()
        publishCurrentSummary()
    }

    // Scope changes drain old workers before reusing an account's staging files.
    private func beginScopeChange() async {
        if isChangingScope {
            await withCheckedContinuation { scopeWaiters.append($0) }
        } else {
            isChangingScope = true
        }
    }

    private func endScopeChange(resumePending: Bool = false) {
        resumeAfterScopeChanges = resumeAfterScopeChanges || resumePending
        if scopeWaiters.isEmpty {
            isChangingScope = false
            defer { resumeAfterScopeChanges = false }
            if resumeAfterScopeChanges { pumpQueueIfPossible() }
        } else {
            scopeWaiters.removeFirst().resume()
        }
    }

    private func cancelActiveTasksAndWait() async {
        let tasks = Array(activeTasks.values)
        activeTasks.removeAll()
        for task in tasks {
            task.cancel()
        }
        for task in tasks {
            await task.value
        }
    }

    // MARK: - Transfer Worker Execution (Bounded Streaming -> Validation -> Atomic Publish)

    private func currentSessionIfValid(epoch: UInt64, itemID: String) -> JellyfinSession? {
        guard !Task.isCancelled, scopeEpoch == epoch, transfersByID[itemID] != nil else { return nil }
        return attachedSession
    }

    private func updateTransferStagingMetadata(
        itemID: String,
        epoch: UInt64,
        stagingFileName: String,
        expectedBytes: Int64?,
        supportsByteRangeResume: Bool,
        resumeContainer: String,
        negotiatedMethod: DeliveryMethod,
        bytesReceived: Int64
    ) {
        guard !Task.isCancelled, scopeEpoch == epoch, var record = transfersByID[itemID] else { return }
        record.stagingFileName = stagingFileName
        record.expectedBytes = expectedBytes
        record.supportsByteRangeResume = supportsByteRangeResume
        record.resumeContainer = resumeContainer
        record.negotiatedDeliveryMethod = negotiatedMethod == .directStream ? "directStream" : "transcoded"
        record.bytesReceived = max(0, bytesReceived)
        record.updatedAt = Date()
        transfersByID[itemID] = record
        persistManifestIfActive()
        publishCurrentSummary()
    }

    private func reportTransferProgress(itemID: String, epoch: UInt64, bytesReceived: Int64) {
        guard !Task.isCancelled, scopeEpoch == epoch, var record = transfersByID[itemID] else { return }
        record.bytesReceived = bytesReceived
        record.updatedAt = Date()
        transfersByID[itemID] = record

        // Staging file length is authoritative on recovery. Keep progress in memory
        // and reuse the published download index until a transfer changes state.
        let summary = publishedSnapshot.withLock { [record] snapshot in
            snapshot.summary.updateProgress(for: record)
            return snapshot.summary
        }
        yieldSummary(summary)
    }

    private func markTransferValidating(itemID: String, epoch: UInt64, bytesReceived: Int64) {
        guard !Task.isCancelled, scopeEpoch == epoch, var record = transfersByID[itemID] else { return }
        record.state = .validating
        record.bytesReceived = max(record.bytesReceived, bytesReceived)
        record.updatedAt = Date()
        transfersByID[itemID] = record
        publishCurrentSummary()
    }

    private func recordRetryAttempt(itemID: String, epoch: UInt64, attempt: Int) {
        guard !Task.isCancelled, scopeEpoch == epoch, var record = transfersByID[itemID] else { return }
        record.attemptCount = attempt
        record.updatedAt = Date()
        transfersByID[itemID] = record
        publishCurrentSummary()
    }

    private func completeWorkerPublication(
        itemID: String,
        epoch: UInt64,
        accountKey: DownloadAccountKey,
        stagingFileName: String,
        containerExtension: String,
        deliveredCodec: String?,
        negotiatedMethod: DeliveryMethod,
        validation: DownloadMediaValidationResult
    ) {
        if Task.isCancelled || scopeEpoch != epoch {
            completeWorkerCancelled(
                itemID: itemID,
                epoch: epoch,
                accountKey: accountKey,
                stagingFileName: stagingFileName,
                keepStagingForResume: true
            )
            return
        }
        activeTasks.removeValue(forKey: itemID)

        guard let transfer = transfersByID[itemID] else {
            storage.removeStagingFile(stagingFileName, for: accountKey)
            return
        }

        let targetFileName = storage.publishedFileName(forItemID: itemID, fileExtension: containerExtension)
        do {
            _ = try storage.atomicallyPublish(
                stagingFileName: stagingFileName,
                toPublishedFileName: targetFileName,
                for: accountKey
            )
            let downloaded = DownloadedTrackRecord(
                track: transfer.track,
                relativeFileName: targetFileName,
                fileSizeBytes: validation.fileSizeBytes,
                deliveredContainer: containerExtension,
                deliveredCodec: deliveredCodec ?? validation.formatID,
                sampleRate: validation.sampleRate,
                channelCount: validation.channelCount,
                decodedDurationSeconds: validation.decodedDurationSeconds,
                requestedQuality: transfer.requestedQuality,
                deliveryMethod: negotiatedMethod == .directStream ? "directStream" : "transcoded",
                downloadedAt: Date()
            )
            downloadsByID[itemID] = downloaded
            transfersByID.removeValue(forKey: itemID)
            do {
                try persistManifestOrThrow(for: accountKey)
            } catch {
                downloadsByID.removeValue(forKey: itemID)
                transfersByID[itemID] = transfer
                storage.removePublishedFile(targetFileName, for: accountKey)
                throw error
            }
            transferOrder.removeAll { $0 == itemID }
            publishCurrentSummary()
        } catch {
            storage.removeStagingFile(stagingFileName, for: accountKey)
            var failedTransfer = transfer
            failedTransfer.stagingFileName = nil
            failedTransfer.bytesReceived = 0
            failedTransfer.supportsByteRangeResume = false
            transfersByID[itemID] = failedTransfer
            let failure = DownloadTransferFailure(
                kind: .storageError,
                message: String(localized: "Could not save the validated audio file to offline storage."),
                recoverySuggestion: String(localized: "Check available device storage and retry the download."),
                isRetryable: true
            )
            if Self.isDiskFull(error) { parkQueuedTransfers(failure, waitingForConnection: false) }
            markTransferFailedLocked(itemID: itemID, failure: failure)
        }

        pumpQueueIfPossible()
    }

    private func parkQueuedTransfers(_ failure: DownloadTransferFailure, waitingForConnection: Bool) {
        for id in transferOrder {
            guard var pending = transfersByID[id], pending.state == .queued else { continue }
            pending.state = waitingForConnection ? .waitingForConnection : .failed
            pending.failure = failure
            pending.updatedAt = Date()
            transfersByID[id] = pending
        }
    }

    private func completeWorkerFailure(
        itemID: String,
        epoch: UInt64,
        accountKey: DownloadAccountKey,
        stagingFileNameToRemove: String?,
        failure: DownloadTransferFailure
    ) {
        if Task.isCancelled || scopeEpoch != epoch {
            completeWorkerCancelled(
                itemID: itemID,
                epoch: epoch,
                accountKey: accountKey,
                stagingFileName: stagingFileNameToRemove,
                keepStagingForResume: false
            )
            return
        }
        activeTasks.removeValue(forKey: itemID)

        if let stagingFileNameToRemove {
            storage.removeStagingFile(stagingFileNameToRemove, for: accountKey)
        }

        guard var record = transfersByID[itemID] else { return }
        if stagingFileNameToRemove != nil {
            record.stagingFileName = nil
            record.bytesReceived = 0
            record.supportsByteRangeResume = false
        } else if let name = record.stagingFileName,
                  let url = try? storage.stagingFileURL(relativeFileName: name, for: accountKey),
                  let size = storage.fileSize(at: url) {
            record.bytesReceived = size
        }

        // Let already active workers finish, but avoid repeating the same
        // account, connectivity or storage failure for every queued song.
        let disconnected = failure.kind == .networkInterrupted && failure.isRetryable
        if disconnected || failure.httpStatusCode == 401 || failure.kind == .storageError {
            parkQueuedTransfers(failure, waitingForConnection: disconnected)
        }
        if disconnected {
            record.state = .waitingForConnection
            record.failure = DownloadTransferFailure(
                kind: .networkInterrupted,
                message: String(localized: "The connection to Jellyfin was interrupted."),
                isRetryable: true
            )
            record.updatedAt = Date()
            transfersByID[itemID] = record
            persistManifestIfActive()
            publishCurrentSummary()
        } else {
            transfersByID[itemID] = record
            markTransferFailedLocked(itemID: itemID, failure: failure)
        }
        pumpQueueIfPossible()
    }

    private func completeWorkerCancelled(
        itemID: String,
        epoch: UInt64,
        accountKey: DownloadAccountKey,
        stagingFileName: String?,
        keepStagingForResume: Bool
    ) {
        if scopeEpoch != epoch {
            // Scope transitions wait for old workers. Their staging files are reconciled on disk.
            if !keepStagingForResume { storage.removeStagingFile(stagingFileName, for: accountKey) }
            return
        }

        activeTasks.removeValue(forKey: itemID)
        storage.removeStagingFile(stagingFileName, for: accountKey)
        if !Task.isCancelled, var record = transfersByID[itemID] {
            record.stagingFileName = nil
            record.bytesReceived = 0
            record.supportsByteRangeResume = false
            transfersByID[itemID] = record
            markTransferFailedLocked(
                itemID: itemID,
                failure: Self.mapToFailure(DownloadIngestionError.cancelled)
            )
        }
        pumpQueueIfPossible()
    }

    private func markTransferFailedLocked(itemID: String, failure: DownloadTransferFailure) {
        guard var record = transfersByID[itemID] else { return }
        record.state = .failed
        record.failure = failure
        record.updatedAt = Date()
        transfersByID[itemID] = record
        persistManifestIfActive()
        publishCurrentSummary()
    }

    /// Executes outside the actor's executor so HTTP streaming, file writes, and CoreAudio validation never block actor isolation.
    private nonisolated func runTransferWorker(
        itemID: String,
        initialRecord: DownloadTransferRecord,
        accountKey: DownloadAccountKey,
        epoch: UInt64
    ) async {
        let policy = configuration.recoveryPolicy
        var attemptsUsed = 0
        var didPerformRangeReset = false

        var stagingFileName = initialRecord.stagingFileName
        var supportsRangeResume = initialRecord.supportsByteRangeResume
        var expectedBytes = initialRecord.expectedBytes

        while true {
            if Task.isCancelled {
                let keepPartial = supportsRangeResume && stagingFileName != nil
                await completeWorkerCancelled(
                    itemID: itemID,
                    epoch: epoch,
                    accountKey: accountKey,
                    stagingFileName: stagingFileName,
                    keepStagingForResume: keepPartial
                )
                return
            }

            guard let session = await currentSessionIfValid(epoch: epoch, itemID: itemID) else {
                await completeWorkerCancelled(
                    itemID: itemID,
                    epoch: epoch,
                    accountKey: accountKey,
                    stagingFileName: stagingFileName,
                    keepStagingForResume: false
                )
                return
            }

            do {
                try storage.ensureDirectoriesExist(for: accountKey)

                // Step 1: Dynamically negotiate stream URL via JellyfinClient.preparePlayback (never persisted).
                let streamRequest = try await client.preparePlayback(
                    session: session,
                    track: initialRecord.track.jellyfinTrack,
                    quality: initialRecord.requestedQuality,
                    route: .stereo(routeName: "Offline Download"),
                    preferredTranscodeCodec: initialRecord.preferredTranscodeCodec,
                    allowMultichannelDirectPlay: initialRecord.allowMultichannelDirectPlay
                )

                if Task.isCancelled { throw CancellationError() }

                let initialExt = DownloadMediaValidator.normalizedFileExtension(
                    container: streamRequest.negotiatedMethod == .transcoded
                        ? (streamRequest.negotiatedTranscodeContainer ?? initialRecord.preferredTranscodeCodec.container)
                        : (streamRequest.sourceContainer ?? initialRecord.track.container),
                    contentType: nil,
                    codec: streamRequest.negotiatedMethod == .transcoded
                        ? (streamRequest.negotiatedTranscodeCodec ?? initialRecord.preferredTranscodeCodec.rawValue)
                        : (streamRequest.sourceCodec ?? initialRecord.track.codec)
                )

                // Step 2: Determine whether an existing partial staging file is eligible for HTTP Range resume.
                var resumeOffset: Int64 = 0
                if streamRequest.negotiatedMethod == .directStream,
                   supportsRangeResume,
                   let existingStaging = stagingFileName,
                   let existingURL = try? storage.stagingFileURL(relativeFileName: existingStaging, for: accountKey),
                   let diskSize = storage.fileSize(at: existingURL),
                   diskSize > 0 {
                    let knownTotal = expectedBytes ?? streamRequest.expectedContentLength
                    let negotiatedTotal = streamRequest.expectedContentLength ?? knownTotal
                    // A scope transition may interrupt validation after the final byte.
                    // Revalidate complete direct audio only after fresh negotiation.
                    if let knownTotal, diskSize == knownTotal, negotiatedTotal == knownTotal,
                       initialRecord.resumeContainer == initialExt,
                       let validation = try? DownloadMediaValidator.validateDownloadedFile(
                           at: existingURL, expectedByteCount: knownTotal, expectedContainer: initialExt
                       ) {
                        try Task.checkCancellation()
                        await completeWorkerPublication(
                            itemID: itemID, epoch: epoch, accountKey: accountKey,
                            stagingFileName: existingStaging, containerExtension: initialExt,
                            deliveredCodec: streamRequest.sourceCodec, negotiatedMethod: .directStream,
                            validation: validation
                        )
                        return
                    }
                    if let knownTotal, diskSize < knownTotal, negotiatedTotal == knownTotal {
                        resumeOffset = diskSize
                        expectedBytes = knownTotal
                    } else {
                        storage.removeStagingFile(existingStaging, for: accountKey)
                        stagingFileName = nil
                        supportsRangeResume = false
                    }
                } else if let existingStaging = stagingFileName {
                    storage.removeStagingFile(existingStaging, for: accountKey)
                    stagingFileName = nil
                    supportsRangeResume = false
                }

                let activeStagingName: String
                if let existing = stagingFileName, resumeOffset > 0 {
                    activeStagingName = existing
                } else {
                    let fresh = storage.newStagingFileName(forItemID: itemID, fileExtension: initialExt)
                    stagingFileName = fresh
                    activeStagingName = fresh
                }

                // Step 3: Open streaming HTTP response via injectable HTTPTransport.
                var urlRequest = streamRequest.makeURLRequest()
                if resumeOffset > 0 {
                    urlRequest.setValue("bytes=\(resumeOffset)-", forHTTPHeaderField: "Range")
                }

                let chunkStream = try await client.transport.stream(for: urlRequest)
                if Task.isCancelled { throw CancellationError() }

                let statusCode = chunkStream.response.statusCode
                let contentType = chunkStream.response.value(forHTTPHeaderField: "Content-Type")
                let responseExt = DownloadMediaValidator.normalizedFileExtension(
                    container: streamRequest.negotiatedMethod == .transcoded
                        ? (streamRequest.negotiatedTranscodeContainer ?? initialRecord.preferredTranscodeCodec.container)
                        : (streamRequest.sourceContainer ?? initialRecord.track.container),
                    contentType: contentType,
                    codec: streamRequest.negotiatedMethod == .transcoded
                        ? (streamRequest.negotiatedTranscodeCodec ?? initialRecord.preferredTranscodeCodec.rawValue)
                        : (streamRequest.sourceCodec ?? initialRecord.track.codec)
                )

                var finalStagingName = activeStagingName
                var finalStagingURL = try storage.stagingFileURL(relativeFileName: finalStagingName, for: accountKey)

                var responseExpectedTotal: Int64?
                var writingOffset: Int64 = 0

                if resumeOffset > 0 {
                    switch statusCode {
                    case 206:
                        guard let total = Self.completeRangeTotal(
                            response: chunkStream.response,
                            offset: resumeOffset,
                            knownTotal: expectedBytes
                        ) else {
                            storage.removeStagingFile(finalStagingName, for: accountKey)
                            stagingFileName = nil
                            supportsRangeResume = false
                            throw DownloadIngestionError.rangeResetRequired
                        }
                        responseExpectedTotal = total
                        writingOffset = resumeOffset

                    case 200:
                        // A full response starts a new representation. Drop staged bytes before recording its metadata.
                        storage.removeStagingFile(finalStagingName, for: accountKey)
                        writingOffset = 0
                        responseExpectedTotal = Self.parseContentLength(from: chunkStream.response)
                            ?? (streamRequest.negotiatedMethod == .directStream ? streamRequest.expectedContentLength : nil)

                    case 416:
                        storage.removeStagingFile(finalStagingName, for: accountKey)
                        stagingFileName = nil
                        supportsRangeResume = false
                        throw DownloadIngestionError.rangeResetRequired

                    default:
                        throw HTTPTransportError.httpStatus(statusCode, nil)
                    }
                } else {
                    guard statusCode == 200 || statusCode == 206 else {
                        throw HTTPTransportError.httpStatus(statusCode, nil)
                    }
                    if statusCode == 206 {
                        let knownTotal = streamRequest.negotiatedMethod == .directStream
                            ? streamRequest.expectedContentLength : nil
                        guard let total = Self.completeRangeTotal(
                            response: chunkStream.response, offset: 0, knownTotal: knownTotal
                        ) else {
                            throw StreamingPlaybackError.invalidRangeResponse(expectedOffset: 0, statusCode: statusCode)
                        }
                        responseExpectedTotal = total
                    } else {
                        responseExpectedTotal = Self.parseContentLength(from: chunkStream.response)
                    }
                    writingOffset = 0
                }

                // Align staging file extension with detected Content-Type if it differed before writing.
                if finalStagingURL.pathExtension.lowercased() != responseExt.lowercased() {
                    let renamedName = storage.newStagingFileName(forItemID: itemID, fileExtension: responseExt)
                    if writingOffset > 0 && FileManager.default.fileExists(atPath: finalStagingURL.path) {
                        finalStagingURL = try storage.renameStagingFile(from: finalStagingName, to: renamedName, for: accountKey)
                    } else {
                        storage.removeStagingFile(finalStagingName, for: accountKey)
                        finalStagingURL = try storage.stagingFileURL(relativeFileName: renamedName, for: accountKey)
                    }
                    finalStagingName = renamedName
                    stagingFileName = renamedName
                }

                let acceptRanges = (chunkStream.response.value(forHTTPHeaderField: "Accept-Ranges") ?? "").lowercased()
                let canResumeRanges = (acceptRanges.contains("bytes") || statusCode == 206)
                    && streamRequest.negotiatedMethod == .directStream
                    && (responseExpectedTotal ?? streamRequest.expectedContentLength) != nil
                supportsRangeResume = canResumeRanges

                let strictExpectedLength: Int64? = {
                    if let responseExpectedTotal, responseExpectedTotal > 0 {
                        return responseExpectedTotal
                    }
                    if streamRequest.negotiatedMethod == .directStream,
                       let metaLength = streamRequest.expectedContentLength, metaLength > 0 {
                        return metaLength
                    }
                    return nil
                }()
                expectedBytes = strictExpectedLength

                await updateTransferStagingMetadata(
                    itemID: itemID,
                    epoch: epoch,
                    stagingFileName: finalStagingName,
                    expectedBytes: strictExpectedLength,
                    supportsByteRangeResume: canResumeRanges,
                    resumeContainer: responseExt,
                    negotiatedMethod: streamRequest.negotiatedMethod,
                    bytesReceived: writingOffset
                )

                // Step 4: Bounded streaming directly to disk via FileHandle (never buffering whole file in memory).
                try Task.checkCancellation()
                let fileHandle = try Self.openStagingFileHandle(at: finalStagingURL, offset: writingOffset)
                var bytesWritten = writingOffset
                let reportInterval = Duration.seconds(configuration.progressReportIntervalSeconds)
                var nextReport = ContinuousClock.now

                do {
                    for try await chunk in chunkStream.chunks {
                        if Task.isCancelled {
                            try? fileHandle.synchronize()
                            try? fileHandle.close()
                            throw CancellationError()
                        }
                        guard !chunk.isEmpty else { continue }
                        let nextByteCount = bytesWritten + Int64(chunk.count)
                        if let strictExpectedLength, nextByteCount > strictExpectedLength {
                            throw DownloadIngestionError.oversized(expected: strictExpectedLength, actual: nextByteCount)
                        }
                        try fileHandle.write(contentsOf: chunk)
                        bytesWritten = nextByteCount

                        let now = ContinuousClock.now
                        if now >= nextReport {
                            nextReport = now.advanced(by: reportInterval)
                            await reportTransferProgress(itemID: itemID, epoch: epoch, bytesReceived: bytesWritten)
                        }
                    }
                    try fileHandle.synchronize()
                    try fileHandle.close()
                } catch {
                    try? fileHandle.synchronize()
                    try? fileHandle.close()
                    throw error
                }

                if Task.isCancelled { throw CancellationError() }

                // Step 5: Completion checks prior to media validation.
                guard bytesWritten > 0 else {
                    throw DownloadIngestionError.truncated(expected: strictExpectedLength, actual: 0)
                }
                if let strictExpectedLength {
                    if bytesWritten < strictExpectedLength {
                        throw DownloadIngestionError.truncated(expected: strictExpectedLength, actual: bytesWritten)
                    }
                }

                // Step 6: Media validation via CoreAudio (`AVAudioFile`) prior to atomic publish.
                await markTransferValidating(itemID: itemID, epoch: epoch, bytesReceived: bytesWritten)
                let validation = try DownloadMediaValidator.validateDownloadedFile(
                    at: finalStagingURL,
                    expectedByteCount: strictExpectedLength,
                    expectedContainer: responseExt,
                    expectedDuration: streamRequest.negotiatedMethod == .transcoded ? streamRequest.expectedDuration : nil
                )

                if Task.isCancelled { throw CancellationError() }

                // Step 7: Atomic publish into durable storage.
                let deliveredCodec = streamRequest.negotiatedMethod == .transcoded
                    ? streamRequest.negotiatedTranscodeCodec
                    : streamRequest.sourceCodec
                await completeWorkerPublication(
                    itemID: itemID,
                    epoch: epoch,
                    accountKey: accountKey,
                    stagingFileName: finalStagingName,
                    containerExtension: responseExt,
                    deliveredCodec: deliveredCodec,
                    negotiatedMethod: streamRequest.negotiatedMethod,
                    validation: validation
                )
                return

            } catch is CancellationError {
                let keepPartial = supportsRangeResume && stagingFileName != nil
                await completeWorkerCancelled(
                    itemID: itemID,
                    epoch: epoch,
                    accountKey: accountKey,
                    stagingFileName: stagingFileName,
                    keepStagingForResume: keepPartial
                )
                return

            } catch HTTPTransportError.cancelled {
                let keepPartial = supportsRangeResume && stagingFileName != nil
                await completeWorkerCancelled(
                    itemID: itemID,
                    epoch: epoch,
                    accountKey: accountKey,
                    stagingFileName: stagingFileName,
                    keepStagingForResume: keepPartial
                )
                return

            } catch DownloadIngestionError.rangeResetRequired where !didPerformRangeReset {
                didPerformRangeReset = true
                continue

            } catch {
                let retryable = Self.isRetryableError(error)
                if retryable && attemptsUsed < policy.maxAttempts {
                    attemptsUsed += 1
                    await recordRetryAttempt(itemID: itemID, epoch: epoch, attempt: attemptsUsed)
                    let delay = policy.delaySeconds(forAttempt: attemptsUsed)
                    if delay > 0 {
                        do {
                            try await Task.sleep(for: .nanoseconds(UInt64(delay * 1_000_000_000)))
                        } catch {
                            let keepPartial = supportsRangeResume && stagingFileName != nil
                            await completeWorkerCancelled(
                                itemID: itemID,
                                epoch: epoch,
                                accountKey: accountKey,
                                stagingFileName: stagingFileName,
                                keepStagingForResume: keepPartial
                            )
                            return
                        }
                    }
                    continue
                }

                let failure = Self.mapToFailure(error)
                let shouldDiscardStaging = !supportsRangeResume
                    || error is DownloadMediaValidationError
                    || Self.isOversized(error)
                    || failure.kind == .corruptMedia
                    || failure.kind == .transcodingDenied
                    || failure.kind == .crossOriginRedirect
                await completeWorkerFailure(
                    itemID: itemID,
                    epoch: epoch,
                    accountKey: accountKey,
                    stagingFileNameToRemove: shouldDiscardStaging ? stagingFileName : nil,
                    failure: failure
                )
                return
            }
        }
    }

    // MARK: - Summary Publication & Persistence Helpers

    private func orderedTransfers() -> [DownloadTransferRecord] {
        let records = transferOrder.compactMap { transfersByID[$0] }
        let active = records.filter { $0.state.isActive }
        let queued = records.filter { $0.state == .queued || $0.state == .waitingForConnection }
        let failed = records.filter { $0.state == .failed }
        return active + queued + failed
    }

    private func orderedDownloads() -> [DownloadedTrackRecord] {
        downloadsByID.values.sorted { lhs, rhs in
            if lhs.downloadedAt != rhs.downloadedAt {
                return lhs.downloadedAt > rhs.downloadedAt
            }
            return lhs.id < rhs.id
        }
    }

    private func persistManifestIfActive() {
        guard let key = activeAccountKey else { return }
        let manifest = DownloadAccountManifest(
            schemaVersion: DownloadAccountManifest.currentSchemaVersion,
            transfers: transferOrder.compactMap { transfersByID[$0] },
            downloads: orderedDownloads()
        )
        try? storage.saveManifest(manifest, for: key)
    }

    private func persistManifestOrThrow(for key: DownloadAccountKey) throws {
        let manifest = DownloadAccountManifest(
            schemaVersion: DownloadAccountManifest.currentSchemaVersion,
            transfers: transferOrder.compactMap { transfersByID[$0] },
            downloads: orderedDownloads()
        )
        try storage.saveManifest(manifest, for: key)
    }

    private func publishCurrentSummary() {
        let transfers = orderedTransfers()
        let downloads = orderedDownloads()

        var fileEntries: [String: (url: URL, expectedSizeBytes: Int64)] = [:]
        var availableIDs = Set<String>()

        if let key = activeAccountKey {
            for record in downloads {
                if let url = try? storage.publishedFileURL(relativeFileName: record.relativeFileName, for: key) {
                    fileEntries[record.id] = (url: url, expectedSizeBytes: record.fileSizeBytes)
                    availableIDs.insert(record.id)
                }
            }
        }

        let immutableFileEntries = fileEntries
        let immutableAvailableIDs = availableIDs

        let summary = DownloadTransferSummary(
            scope: activeAccountKey?.accountScope,
            hasAttachedSession: activeAccountKey != nil && attachedSession != nil,
            transfers: transfers,
            downloads: downloads,
            availableItemIDs: immutableAvailableIDs,
            manifestRecoveryID: manifestRecoveryID
        )

        publishedSnapshot.withLock {
            $0 = PublishedSnapshot(summary: summary, fileEntries: immutableFileEntries)
        }

        let callbackToFire: (@Sendable (Set<String>) -> Void)? = callbackBox.withLock { box in
            guard box.lastNotifiedIDs != immutableAvailableIDs else { return nil }
            box.lastNotifiedIDs = immutableAvailableIDs
            return box.onDownloadedItemIDsChanged
        }
        callbackToFire?(immutableAvailableIDs)
        yieldSummary(summary)
    }

    private func yieldSummary(_ summary: DownloadTransferSummary) {
        let continuations = streamContinuations.withLock { Array($0.values) }
        for continuation in continuations {
            continuation.yield(summary)
        }
    }

    // MARK: - Static Utilities (File I/O, Headers, Error Mapping)

    private static func openStagingFileHandle(at url: URL, offset: Int64) throws -> FileHandle {
        let fm = FileManager.default
        if offset == 0 {
            if fm.fileExists(atPath: url.path) {
                try? fm.removeItem(at: url)
            }
            guard fm.createFile(atPath: url.path, contents: nil) else {
                throw DownloadTransferError.storageFailure("Could not create staging file for download.")
            }
            let handle = try FileHandle(forWritingTo: url)
            return handle
        } else {
            guard fm.fileExists(atPath: url.path) else {
                throw DownloadIngestionError.rangeResetRequired
            }
            let handle = try FileHandle(forUpdating: url)
            try handle.truncate(atOffset: UInt64(offset))
            try handle.seek(toOffset: UInt64(offset))
            return handle
        }
    }

    private static func completeRangeTotal(
        response: HTTPURLResponse,
        offset: Int64,
        knownTotal: Int64?
    ) -> Int64? {
        guard let range = ParsedContentRange.parse(response.value(forHTTPHeaderField: "Content-Range")),
              range.start == offset,
              let total = range.total ?? knownTotal,
              knownTotal == nil || knownTotal == total,
              range.end == total - 1 else { return nil }
        if let contentLength = response.value(forHTTPHeaderField: "Content-Length"),
           Int64(contentLength.trimmingCharacters(in: .whitespacesAndNewlines)) != range.length {
            return nil
        }
        return total
    }

    private static func parseContentLength(from response: HTTPURLResponse) -> Int64? {
        if let raw = response.value(forHTTPHeaderField: "Content-Length"),
           let parsed = Int64(raw.trimmingCharacters(in: .whitespacesAndNewlines)),
           parsed > 0 {
            return parsed
        }
        if response.expectedContentLength > 0 {
            return response.expectedContentLength
        }
        return nil
    }

    private static func isOversized(_ error: Error) -> Bool {
        guard let error = error as? DownloadIngestionError else { return false }
        if case .oversized = error { return true }
        return false
    }

    private static func isDiskFull(_ error: Error) -> Bool {
        let ns = error as NSError
        if ns.domain == NSCocoaErrorDomain && ns.code == CocoaError.fileWriteOutOfSpace.rawValue { return true }
        if ns.domain == NSPOSIXErrorDomain && ns.code == Int(POSIXErrorCode.ENOSPC.rawValue) { return true }
        if let underlying = ns.userInfo[NSUnderlyingErrorKey] as? NSError {
            return underlying.domain == NSPOSIXErrorDomain && underlying.code == Int(POSIXErrorCode.ENOSPC.rawValue)
        }
        return false
    }

    private static func isRetryableError(_ error: Error) -> Bool {
        if isDiskFull(error) { return false }
        if let ingestionError = error as? DownloadIngestionError {
            switch ingestionError {
            case .truncated, .rangeResetRequired:
                return true
            case .oversized, .noSessionAvailable, .cancelled:
                return false
            }
        }
        if error is DownloadMediaValidationError {
            return false
        }
        if error is DownloadTransferError {
            return false
        }
        return StreamRecoveryPolicy.isRetryable(error: error)
    }

    private static func mapToFailure(_ error: Error) -> DownloadTransferFailure {
        if isDiskFull(error) {
            return DownloadTransferFailure(
                kind: .storageError,
                message: String(localized: "There isn’t enough space to save downloads."),
                recoverySuggestion: String(localized: "Free up device storage and retry the downloads."),
                isRetryable: true
            )
        }
        if let ingestionError = error as? DownloadIngestionError {
            switch ingestionError {
            case let .truncated(expected, actual):
                if let expected {
                    return DownloadTransferFailure(
                        kind: .incompleteTransfer,
                        message: "Download ended early (\(actual) of \(expected) bytes received).",
                        recoverySuggestion: String(localized: "Retry the download when your connection is stable."),
                        isRetryable: true
                    )
                }
                return DownloadTransferFailure(
                    kind: .incompleteTransfer,
                    message: String(localized: "Download ended before receiving complete audio data."),
                    recoverySuggestion: String(localized: "Retry the download when your connection is stable."),
                    isRetryable: true
                )
            case .oversized:
                return DownloadTransferFailure(
                    kind: .incompleteTransfer,
                    message: String(localized: "Received more bytes than expected for this audio file."),
                    recoverySuggestion: String(localized: "Retry the download to fetch a clean copy."),
                    isRetryable: true
                )
            case .rangeResetRequired:
                return DownloadTransferFailure(
                    kind: .incompleteTransfer,
                    message: String(localized: "The server could not resume the partial download range."),
                    recoverySuggestion: String(localized: "Retry the download from the beginning."),
                    isRetryable: true
                )
            case .noSessionAvailable:
                return DownloadTransferFailure(
                    kind: .sessionRequired,
                    message: String(localized: "Sign in to your Jellyfin server to continue downloading."),
                    isRetryable: true
                )
            case .cancelled:
                return DownloadTransferFailure(
                    kind: .unknown,
                    message: String(localized: "Download was cancelled."),
                    isRetryable: true
                )
            }
        }

        if let validationError = error as? DownloadMediaValidationError {
            switch validationError {
            case .byteCountMismatch, .truncatedAudioData:
                return DownloadTransferFailure(
                    kind: .incompleteTransfer,
                    message: validationError.localizedDescription,
                    recoverySuggestion: String(localized: "Retry the download to fetch a complete audio file."),
                    isRetryable: true
                )
            case .fileMissing, .emptyFile, .unreadableAudioFile, .invalidAudioFormat, .noDecodableFrames:
                return DownloadTransferFailure(
                    kind: .corruptMedia,
                    message: validationError.localizedDescription,
                    recoverySuggestion: String(localized: "Verify the track format on your Jellyfin server or try another download quality."),
                    isRetryable: true
                )
            }
        }

        if let transferError = error as? DownloadTransferError {
            return DownloadTransferFailure(
                kind: .storageError,
                message: transferError.localizedDescription,
                recoverySuggestion: String(localized: "Check available storage space and retry."),
                isRetryable: true
            )
        }

        if let transportError = error as? HTTPTransportError, transportError == .crossOriginRedirectBlocked {
            return DownloadTransferFailure(
                kind: .crossOriginRedirect,
                message: String(localized: "Blocked an unsafe cross-origin redirect while downloading audio."),
                recoverySuggestion: String(localized: "Verify your Jellyfin server address and reverse proxy configuration."),
                isRetryable: false
            )
        }

        if let jfError = error as? JellyfinClientError, jfError == .crossOriginRedirectBlocked {
            return DownloadTransferFailure(
                kind: .crossOriginRedirect,
                message: String(localized: "Blocked an unsafe cross-origin redirect while negotiating the download."),
                recoverySuggestion: String(localized: "Verify your Jellyfin server address and reverse proxy configuration."),
                isRetryable: false
            )
        }

        let mapped = PlaybackErrorMapper.map(error: error)
        let kind: DownloadTransferFailure.Kind
        switch mapped.kind {
        case .transcodingDenied, .directPlayUnavailable:
            kind = .transcodingDenied
        case .networkInterrupted:
            kind = .networkInterrupted
        case .httpError:
            kind = .httpError
        case .decodeError:
            kind = .corruptMedia
        case .engineError, .unknown:
            kind = .unknown
        }

        return DownloadTransferFailure(
            kind: kind,
            message: mapped.message,
            recoverySuggestion: mapped.recoverySuggestion,
            httpStatusCode: mapped.httpStatusCode,
            isRetryable: mapped.isRetryable,
            canSwitchToMaximumForDirectPlay: mapped.canSwitchToMaximumForDirectPlay
        )
    }
}
