import Foundation
import os

/// Persistence scope isolating stored playback queues by signed-in account or local preview mode.
///
/// Signed-in Jellyfin accounts are keyed by `AccountScope` (`(serverID, userID)` digest),
/// so alternate addresses for the same server share one persisted queue while different
/// accounts or signed-out preview mode remain strictly isolated.
public enum QueuePersistenceScope: Hashable, Sendable, CustomStringConvertible, CustomDebugStringConvertible {
    case account(AccountScope)
    case local

    public init(session: JellyfinSession) {
        self = .account(AccountScope(session: session))
    }

    public var storageKey: String {
        switch self {
        case let .account(scope):
            return "account-\(scope.storageKey)"
        case .local:
            return "local"
        }
    }

    public var description: String {
        switch self {
        case .account:
            return "QueuePersistenceScope(account: <redacted>)"
        case .local:
            return "QueuePersistenceScope(local)"
        }
    }

    public var debugDescription: String { description }
}

/// Injectable backing storage for serialized queue snapshots.
public protocol PlaybackQueueStorage: Sendable {
    func loadData(for scope: QueuePersistenceScope) throws -> Data?
    func saveData(_ data: Data, for scope: QueuePersistenceScope) throws
    func clear(for scope: QueuePersistenceScope) throws
    func clearAll() throws
}

/// Thread-safe in-memory queue snapshot storage for deterministic tests and ephemeral sessions.
public final class InMemoryPlaybackQueueStorage: PlaybackQueueStorage, Sendable {
    private let state = OSAllocatedUnfairLock(initialState: [QueuePersistenceScope: Data]())

    public init() {}

    public func loadData(for scope: QueuePersistenceScope) throws -> Data? {
        state.withLock { $0[scope] }
    }

    public func saveData(_ data: Data, for scope: QueuePersistenceScope) throws {
        state.withLock { $0[scope] = data }
    }

    public func clear(for scope: QueuePersistenceScope) throws {
        state.withLock { _ = $0.removeValue(forKey: scope) }
    }

    public func clearAll() throws {
        state.withLock { $0.removeAll() }
    }

    public var storedScopes: Set<QueuePersistenceScope> {
        state.withLock { Set($0.keys) }
    }

    public func rawData(for scope: QueuePersistenceScope) -> Data? {
        state.withLock { $0[scope] }
    }
}

/// A cursor belongs to one particular full snapshot. If a replacement is interrupted,
/// an older cursor must never change which occurrence is selected in the new queue.
private struct PlaybackCursor: Codable {
    let snapshotTime: Double
    let entryID: UUID
    let position: Double
    let finishedCurrentEntry: Bool?
}

/// Durable atomic file-backed queue snapshot storage scoped per `QueuePersistenceScope`.
public final class FilePlaybackQueueStorage: PlaybackQueueStorage, Sendable {
    public static let fileSuffix = ".queue.json"

    public let directory: URL
    private let lock = OSAllocatedUnfairLock()

    public init(directory: URL) {
        self.directory = directory
    }

    public static func defaultDirectory(fileManager: FileManager = .default) -> URL {
        let base = fileManager.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? fileManager.urls(for: .cachesDirectory, in: .userDomainMask).first
            ?? fileManager.temporaryDirectory
        return base
            .appendingPathComponent("Toccata", isDirectory: true)
            .appendingPathComponent("QueueSnapshots", isDirectory: true)
    }

    public func fileURL(for scope: QueuePersistenceScope) -> URL {
        directory.appendingPathComponent("\(scope.storageKey)\(Self.fileSuffix)", isDirectory: false)
    }

    public func loadData(for scope: QueuePersistenceScope) throws -> Data? {
        try lock.withLock {
            let url = fileURL(for: scope)
            guard FileManager.default.fileExists(atPath: url.path) else {
                return nil
            }
            return try Data(contentsOf: url)
        }
    }

    private func cursorURL(for scope: QueuePersistenceScope) -> URL {
        directory.appendingPathComponent("\(scope.storageKey).position\(Self.fileSuffix)")
    }

    private func write(_ data: Data, to url: URL) throws {
        #if os(iOS)
        try data.write(to: url, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
        #else
        try data.write(to: url, options: .atomic)
        #endif
    }

    public func saveData(_ data: Data, for scope: QueuePersistenceScope) throws {
        try lock.withLock {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            try write(data, to: fileURL(for: scope))
            try? FileManager.default.removeItem(at: cursorURL(for: scope))
        }
    }

    fileprivate func saveCursor(_ cursor: PlaybackCursor, for scope: QueuePersistenceScope) throws {
        try lock.withLock {
            try write(JSONEncoder().encode(cursor), to: cursorURL(for: scope))
        }
    }

    fileprivate func applyingCursor(
        to snapshot: PersistedPlaybackQueueSnapshot, for scope: QueuePersistenceScope
    ) -> PersistedPlaybackQueueSnapshot {
        guard let data = try? lock.withLock({ try Data(contentsOf: cursorURL(for: scope)) }),
              let cursor = try? JSONDecoder().decode(PlaybackCursor.self, from: data),
              cursor.snapshotTime == snapshot.savedAt.timeIntervalSince1970,
              cursor.position.isFinite, cursor.position >= 0,
              snapshot.entries.contains(where: { $0.entryID == cursor.entryID })
        else { return snapshot }
        return PersistedPlaybackQueueSnapshot(
            schemaVersion: snapshot.schemaVersion, entries: snapshot.entries, playlistID: snapshot.playlistID,
            currentEntryID: cursor.entryID, positionSeconds: cursor.position,
            finishedCurrentEntry: cursor.finishedCurrentEntry ?? false,
            shuffleOriginalOrder: snapshot.shuffleOriginalOrder, preferences: snapshot.preferences,
            savedAt: snapshot.savedAt
        )
    }

    public func clear(for scope: QueuePersistenceScope) throws {
        try lock.withLock {
            for url in [fileURL(for: scope), cursorURL(for: scope)] {
                do {
                    try FileManager.default.removeItem(at: url)
                } catch let error as NSError
                    where error.domain == NSCocoaErrorDomain && error.code == NSFileNoSuchFileError {
                    continue
                }
            }
        }
    }

    public func clearAll() throws {
        try lock.withLock {
            guard FileManager.default.fileExists(atPath: directory.path) else { return }
            let contents = try FileManager.default.contentsOfDirectory(
                at: directory,
                includingPropertiesForKeys: nil
            )
            for item in contents where item.lastPathComponent.hasSuffix(Self.fileSuffix) {
                try FileManager.default.removeItem(at: item)
            }
        }
    }
}

/// Adapter allowing queue snapshots to be stored in an existing ``AccountKeyValueStore``.
public final class KeyValuePlaybackQueueStorage: PlaybackQueueStorage, Sendable {
    public static let defaultKeyPrefix = "toccata.playbackQueue."

    private let store: any AccountKeyValueStore
    private let keyPrefix: String

    public init(store: any AccountKeyValueStore, keyPrefix: String = KeyValuePlaybackQueueStorage.defaultKeyPrefix) {
        self.store = store
        self.keyPrefix = keyPrefix
    }

    private func storageKey(for scope: QueuePersistenceScope) -> String {
        "\(keyPrefix)\(scope.storageKey)"
    }

    public func loadData(for scope: QueuePersistenceScope) throws -> Data? {
        store.data(forKey: storageKey(for: scope))
    }

    public func saveData(_ data: Data, for scope: QueuePersistenceScope) throws {
        store.set(data, forKey: storageKey(for: scope))
    }

    public func clear(for scope: QueuePersistenceScope) throws {
        store.set(nil, forKey: storageKey(for: scope))
    }

    public func clearAll() throws {
        store.removeAllKeys(withPrefix: keyPrefix)
    }
}

/// Outcome of persisting a ``PlaybackQueue``.
public enum QueueSaveOutcome: Equatable, Sendable {
    case saved(PersistedPlaybackQueueSnapshot, skippedCount: Int)
    case notPersistable(skippedCount: Int)
    case droppedStaleSession
}

/// Outcome of loading and validating a raw snapshot before media resolution.
public enum QueueSnapshotLoadResult: Equatable, Sendable {
    case loaded(PersistedPlaybackQueueSnapshot)
    case empty
    case corrupt(QueueSnapshotValidationError)
}

/// High-level account-scoped persistence store for ``PlaybackQueue``.
///
/// Guarantees:
/// - Versioned compact JSON snapshots containing only opaque media IDs, entry UUIDs,
///   exact fractional position, shuffle original order, and queue preferences.
/// - Restored queues are always paused (`isPlaying == false`).
/// - Stale session tokens cannot write or resurrect state after sign-out or account switch.
/// - Corrupt payloads are validated and can be purged safely without wedging launch.
public final class PlaybackQueueStore: Sendable {
    public let storage: any PlaybackQueueStorage
    public let epochTracker: SessionEpochTracker?
    private let clock: @Sendable () -> Date

    public init(
        storage: any PlaybackQueueStorage = FilePlaybackQueueStorage(
            directory: FilePlaybackQueueStorage.defaultDirectory()
        ),
        epochTracker: SessionEpochTracker? = nil,
        clock: @escaping @Sendable () -> Date = Date.init
    ) {
        self.storage = storage
        self.epochTracker = epochTracker
        self.clock = clock
    }

    // MARK: - Save

    @discardableResult
    public func save(
        _ queue: PlaybackQueue,
        for scope: QueuePersistenceScope,
        token: AccountSessionToken? = nil,
        clearIfNotPersistable: Bool = false,
        mediaIDForSong: (Song) -> String?
    ) throws -> QueueSaveOutcome {
        guard isSessionAllowed(scope: scope, token: token) else {
            return .droppedStaleSession
        }

        switch PersistedPlaybackQueueSnapshot.capture(
            from: queue,
            savedAt: clock(),
            mediaIDForSong: mediaIDForSong
        ) {
        case let .notPersistable(skippedCount):
            if clearIfNotPersistable {
                guard isSessionAllowed(scope: scope, token: token) else {
                    return .droppedStaleSession
                }
                try storage.clear(for: scope)
            }
            return .notPersistable(skippedCount: skippedCount)

        case let .captured(snapshot, skippedCount):
            let data = try QueueSnapshotValidator.encode(snapshot)
            // Re-check immediately before committing to close any race with sign-out.
            guard isSessionAllowed(scope: scope, token: token) else {
                return .droppedStaleSession
            }
            try storage.saveData(data, for: scope)
            return .saved(snapshot, skippedCount: skippedCount)
        }
    }

    @discardableResult
    public func save(
        _ queue: PlaybackQueue,
        for account: AccountScope,
        token: AccountSessionToken? = nil,
        clearIfNotPersistable: Bool = false,
        mediaIDForSong: (Song) -> String?
    ) throws -> QueueSaveOutcome {
        try save(
            queue,
            for: .account(account),
            token: token,
            clearIfNotPersistable: clearIfNotPersistable,
            mediaIDForSong: mediaIDForSong
        )
    }

    // MARK: - Load & Restore

    public func loadSnapshot(
        for scope: QueuePersistenceScope,
        purgeCorruptData: Bool = true
    ) -> QueueSnapshotLoadResult {
        let data: Data?
        do {
            data = try storage.loadData(for: scope)
        } catch {
            return .corrupt(.unreadableJSON)
        }

        guard let data else {
            return .empty
        }

        do {
            let snapshot = try QueueSnapshotValidator.decode(from: data)
            return .loaded((storage as? FilePlaybackQueueStorage)?.applyingCursor(to: snapshot, for: scope) ?? snapshot)
        } catch let error as QueueSnapshotValidationError {
            if purgeCorruptData {
                try? storage.clear(for: scope)
            }
            return .corrupt(error)
        } catch {
            if purgeCorruptData {
                try? storage.clear(for: scope)
            }
            return .corrupt(.unreadableJSON)
        }
    }

    public func loadSnapshot(
        for account: AccountScope,
        purgeCorruptData: Bool = true
    ) -> QueueSnapshotLoadResult {
        loadSnapshot(for: .account(account), purgeCorruptData: purgeCorruptData)
    }

    /// Synchronously restores a paused queue for `scope`.
    public func restore(
        for scope: QueuePersistenceScope,
        token: AccountSessionToken? = nil,
        purgeCorruptData: Bool = true,
        resolveSong: (String) -> Song?
    ) -> QueueRestorationResult {
        guard isSessionAllowed(scope: scope, token: token) else {
            return .droppedStaleSession
        }

        switch loadSnapshot(for: scope, purgeCorruptData: purgeCorruptData) {
        case .empty:
            return .empty
        case let .corrupt(error):
            return .corrupt(error)
        case let .loaded(snapshot):
            let result = snapshot.restoreQueue(resolveSong: resolveSong)
            guard isSessionAllowed(scope: scope, token: token) else {
                return .droppedStaleSession
            }
            return result
        }
    }

    public func restore(
        for account: AccountScope,
        token: AccountSessionToken? = nil,
        purgeCorruptData: Bool = true,
        resolveSong: (String) -> Song?
    ) -> QueueRestorationResult {
        restore(
            for: .account(account),
            token: token,
            purgeCorruptData: purgeCorruptData,
            resolveSong: resolveSong
        )
    }

    /// Asynchronously restores a paused queue for `scope` by resolving each unique media ID once.
    public func restore(
        for scope: QueuePersistenceScope,
        token: AccountSessionToken? = nil,
        purgeCorruptData: Bool = true,
        resolveSong: (String) async -> Song?
    ) async -> QueueRestorationResult {
        guard isSessionAllowed(scope: scope, token: token) else {
            return .droppedStaleSession
        }

        let snapshot: PersistedPlaybackQueueSnapshot
        switch loadSnapshot(for: scope, purgeCorruptData: purgeCorruptData) {
        case .empty:
            return .empty
        case let .corrupt(error):
            return .corrupt(error)
        case let .loaded(loaded):
            snapshot = loaded
        }

        var resolvedByMediaID: [String: Song] = [:]
        resolvedByMediaID.reserveCapacity(snapshot.uniqueMediaIDs.count)

        for mediaID in snapshot.uniqueMediaIDs {
            if Task.isCancelled || !isSessionAllowed(scope: scope, token: token) {
                return .droppedStaleSession
            }
            if let song = await resolveSong(mediaID) {
                resolvedByMediaID[mediaID] = song
            }
        }

        guard !Task.isCancelled, isSessionAllowed(scope: scope, token: token) else {
            return .droppedStaleSession
        }

        return snapshot.restoreQueue(resolvedSongsByMediaID: resolvedByMediaID)
    }

    public func restore(
        for account: AccountScope,
        token: AccountSessionToken? = nil,
        purgeCorruptData: Bool = true,
        resolveSong: (String) async -> Song?
    ) async -> QueueRestorationResult {
        await restore(
            for: .account(account),
            token: token,
            purgeCorruptData: purgeCorruptData,
            resolveSong: resolveSong
        )
    }

    /// Asynchronously restores a paused queue for `scope` using a single batch lookup of all unique media IDs.
    public func restore(
        for scope: QueuePersistenceScope,
        token: AccountSessionToken? = nil,
        purgeCorruptData: Bool = true,
        resolveBatch: (Set<String>) async throws -> [String: Song]
    ) async -> QueueRestorationResult {
        guard isSessionAllowed(scope: scope, token: token) else {
            return .droppedStaleSession
        }

        let snapshot: PersistedPlaybackQueueSnapshot
        switch loadSnapshot(for: scope, purgeCorruptData: purgeCorruptData) {
        case .empty:
            return .empty
        case let .corrupt(error):
            return .corrupt(error)
        case let .loaded(loaded):
            snapshot = loaded
        }

        let resolved: [String: Song]
        do {
            resolved = try await resolveBatch(snapshot.uniqueMediaIDs)
        } catch {
            if Task.isCancelled || !isSessionAllowed(scope: scope, token: token) {
                return .droppedStaleSession
            }
            return .noResolvableTracks(missingCount: snapshot.entries.count)
        }

        guard !Task.isCancelled, isSessionAllowed(scope: scope, token: token) else {
            return .droppedStaleSession
        }

        return snapshot.restoreQueue(resolvedSongsByMediaID: resolved)
    }

    public func restore(
        for account: AccountScope,
        token: AccountSessionToken? = nil,
        purgeCorruptData: Bool = true,
        resolveBatch: (Set<String>) async throws -> [String: Song]
    ) async -> QueueRestorationResult {
        await restore(
            for: .account(account),
            token: token,
            purgeCorruptData: purgeCorruptData,
            resolveBatch: resolveBatch
        )
    }

    // MARK: - Clear

    public func clear(for scope: QueuePersistenceScope) throws {
        try storage.clear(for: scope)
    }

    public func clear(for account: AccountScope) throws {
        try storage.clear(for: .account(account))
    }

    public func clearAll() throws {
        try storage.clearAll()
    }

    // MARK: - Session Epoch Validation

    fileprivate func isSessionAllowed(scope: QueuePersistenceScope, token: AccountSessionToken?) -> Bool {
        if let token {
            guard scope == .account(token.scope) else { return false }
            if let epochTracker {
                return epochTracker.isValid(token)
            }
            return true
        }
        if case let .account(accountScope) = scope, let epochTracker {
            return epochTracker.activeScope == accountScope
        }
        return true
    }
}

/// Classification of a ``PlaybackQueue`` state transition for persistence scheduling.
public enum PlaybackQueueChangeKind: Equatable, Hashable, Sendable {
    case none
    case positionProgress
    case positionJump
    case playbackState
    case structural
}

/// Coordinates launch restoration, mutation-driven saves (with throttling for continuous
/// playback ticks), scene background flushes, and sign-out cleanup for ``MusicModel``.
public final class PlaybackQueuePersistenceCoordinator: Sendable {
    private struct SavedStructure: Sendable {
        let queue: PlaybackQueue
        let scope: QueuePersistenceScope
        let token: AccountSessionToken?
        let sourceRevision: UInt64
        let savedAt: Date
    }

    private let writer = DispatchQueue(label: "Toccata.playbackQueue.writer", qos: .utility)
    private struct ThrottleState: Sendable {
        var savedStructure: SavedStructure?

        var lastAttemptOrRestoreByScope: [QueuePersistenceScope: Date] = [:]
    }

    public let store: PlaybackQueueStore
    public let positionSaveInterval: TimeInterval
    public let seekJumpThreshold: TimeInterval
    private let clock: @Sendable () -> Date
    private let state = OSAllocatedUnfairLock(initialState: ThrottleState())

    public init(
        store: PlaybackQueueStore,
        positionSaveInterval: TimeInterval = 5,
        seekJumpThreshold: TimeInterval = 1.5,
        clock: @escaping @Sendable () -> Date = Date.init
    ) {
        self.store = store
        self.positionSaveInterval = max(0, positionSaveInterval)
        self.seekJumpThreshold = max(0.1, seekJumpThreshold)
        self.clock = clock
    }

    /// Classifies how `oldValue` changed to `newValue` so callers save immediately on edits,
    /// track transitions, pause/resume, and seeks while throttling routine playback ticks.
    public func classifyChange(from oldValue: PlaybackQueue, to newValue: PlaybackQueue) -> PlaybackQueueChangeKind {
        if oldValue.index != newValue.index
            || oldValue.repeatMode != newValue.repeatMode
            || oldValue.isShuffled != newValue.isShuffled
            || !Self.arraysShareStorageOrEqual(oldValue.entries, newValue.entries)
            || !Self.optionalArraysShareStorageOrEqual(oldValue.shuffleOriginalOrder, newValue.shuffleOriginalOrder)
        {
            return .structural
        }
        if oldValue.isPlaying != newValue.isPlaying || oldValue.finishedCurrentEntry != newValue.finishedCurrentEntry {
            return .playbackState
        }
        if oldValue.position != newValue.position {
            let delta = newValue.position - oldValue.position
            if !newValue.isPlaying || delta < 0 || abs(delta) >= seekJumpThreshold {
                return .positionJump
            }
            return .positionProgress
        }
        return .none
    }

    private static func arraysShareStorageOrEqual<T: Equatable>(_ lhs: [T], _ rhs: [T]) -> Bool {
        guard lhs.count == rhs.count else { return false }
        let sameBuffer = lhs.withUnsafeBufferPointer { left in
            rhs.withUnsafeBufferPointer { right in
                left.baseAddress == right.baseAddress
            }
        }
        return sameBuffer || lhs == rhs
    }

    private static func optionalArraysShareStorageOrEqual<T: Equatable>(_ lhs: [T]?, _ rhs: [T]?) -> Bool {
        switch (lhs, rhs) {
        case (.none, .none):
            return true
        case let (.some(l), .some(r)):
            return arraysShareStorageOrEqual(l, r)
        default:
            return false
        }
    }

    /// Evaluates a queue mutation and persists immediately for structural edits, pause/play transitions,
    /// and seeks, or on the configured `positionSaveInterval` for continuous playback progress.
    ///
    /// Returns `nil` when the mutation is throttled or represents no persisted change.
    @discardableResult
    public func handleQueueMutation(
        oldValue: PlaybackQueue,
        newValue: PlaybackQueue,
        scope: QueuePersistenceScope,
        token: AccountSessionToken? = nil,
        clearIfNotPersistable: Bool = false,
        mediaIDForSong: (Song) -> String?
    ) throws -> QueueSaveOutcome? {
        guard shouldSave(from: oldValue, to: newValue, scope: scope) else { return nil }
        return try flush(newValue, for: scope, token: token, clearIfNotPersistable: clearIfNotPersistable,
                         mediaIDForSong: mediaIDForSong)
    }

    private func shouldSave(from oldValue: PlaybackQueue, to newValue: PlaybackQueue,
                            scope: QueuePersistenceScope) -> Bool {
        switch classifyChange(from: oldValue, to: newValue) {
        case .none: return false
        case .structural, .playbackState, .positionJump: return true
        case .positionProgress:
            let now = clock()
            return state.withLock { state in
                guard let last = state.lastAttemptOrRestoreByScope[scope] else { return true }
                return now.timeIntervalSince(last) >= positionSaveInterval
            }
        }
    }

    /// Submit immutable queue and media lookup values in playback order. Only engine
    /// observations are throttled, so even short manual seeks are saved immediately.
    /// Increment sourceRevision whenever the media lookup changes. Completion runs on
    /// the writer only for attempted saves. Do not block it waiting for pending writes.
    public func enqueue(
        _ queue: PlaybackQueue, previousEngineValue: PlaybackQueue? = nil,
        for scope: QueuePersistenceScope, token: AccountSessionToken? = nil,
        sourceRevision: UInt64 = 0, mediaIDForSong: @escaping @Sendable (Song) -> String?,
        completion: @escaping @Sendable (Bool) -> Void = { _ in }
    ) {
        writer.async { [self] in
            if let previousEngineValue, !shouldSave(from: previousEngineValue, to: queue, scope: scope) { return }
            guard store.isSessionAllowed(scope: scope, token: token) else { return }
            do {
                if let files = store.storage as? FilePlaybackQueueStorage,
                   let saved = state.withLock({ $0.savedStructure }),
                   saved.scope == scope, saved.token == token, saved.sourceRevision == sourceRevision,
                   saved.queue.repeatMode == queue.repeatMode,
                   Self.arraysShareStorageOrEqual(saved.queue.entries, queue.entries),
                   Self.optionalArraysShareStorageOrEqual(saved.queue.shuffleOriginalOrder, queue.shuffleOriginalOrder),
                   saved.queue.sourceContext == queue.sourceContext, let entry = queue.currentEntry {
                    let cursor = PlaybackCursor(snapshotTime: saved.savedAt.timeIntervalSince1970, entryID: entry.id,
                                                position: queue.position.isFinite ? max(0, queue.position) : 0,
                                                finishedCurrentEntry: queue.finishedCurrentEntry)
                    guard store.isSessionAllowed(scope: scope, token: token) else { return }
                    defer {
                        let now = clock()
                        state.withLock { $0.lastAttemptOrRestoreByScope[scope] = now }
                    }
                    try files.saveCursor(cursor, for: scope)
                } else {
                    let result = try writeSnapshot(queue, for: scope, token: token, clearIfNotPersistable: true,
                                                   mediaIDForSong: mediaIDForSong)
                    guard result != .droppedStaleSession else { return }
                    // A filtered queue may need a different fallback occurrence on each skip.
                    if case let .saved(snapshot, 0) = result, store.storage is FilePlaybackQueueStorage {
                        state.withLock {
                            $0.savedStructure = SavedStructure(queue: queue, scope: scope, token: token,
                                                               sourceRevision: sourceRevision, savedAt: snapshot.savedAt)
                        }
                    }
                }
                completion(true)
            } catch {
                completion(false)
            }
        }
    }

    /// For lifecycle boundaries that must finish pending saves before returning.
    public func waitForPendingWrites() {
        writer.sync {}
    }

    /// Immediately persists `queue` for `scope` (for scene backgrounding, interruptions, or termination).
    @discardableResult
    public func flush(
        _ queue: PlaybackQueue,
        for scope: QueuePersistenceScope,
        token: AccountSessionToken? = nil,
        clearIfNotPersistable: Bool = false,
        mediaIDForSong: (Song) -> String?
    ) throws -> QueueSaveOutcome {
        try writer.sync {
            try writeSnapshot(queue, for: scope, token: token, clearIfNotPersistable: clearIfNotPersistable,
                              mediaIDForSong: mediaIDForSong)
        }
    }

    private func writeSnapshot(
        _ queue: PlaybackQueue, for scope: QueuePersistenceScope, token: AccountSessionToken?,
        clearIfNotPersistable: Bool, mediaIDForSong: (Song) -> String?
    ) throws -> QueueSaveOutcome {
        state.withLock { $0.savedStructure = nil }
        // A failed write must also throttle progress ticks. Explicit flushes still retry immediately.
        var staleSession = false
        defer {
            if !staleSession {
                let now = clock()
                state.withLock { $0.lastAttemptOrRestoreByScope[scope] = now }
            }
        }
        let outcome = try store.save(
            queue,
            for: scope,
            token: token,
            clearIfNotPersistable: clearIfNotPersistable,
            mediaIDForSong: mediaIDForSong
        )
        staleSession = outcome == .droppedStaleSession
        return outcome
    }

    @discardableResult
    public func flush(
        _ queue: PlaybackQueue,
        for account: AccountScope,
        token: AccountSessionToken? = nil,
        clearIfNotPersistable: Bool = false,
        mediaIDForSong: (Song) -> String?
    ) throws -> QueueSaveOutcome {
        try flush(
            queue,
            for: .account(account),
            token: token,
            clearIfNotPersistable: clearIfNotPersistable,
            mediaIDForSong: mediaIDForSong
        )
    }

    /// Restores the persisted queue for `scope` in paused state and records a fresh save timestamp
    /// so routine post-restore observations do not trigger redundant writes.
    public func restore(
        for scope: QueuePersistenceScope,
        token: AccountSessionToken? = nil,
        purgeCorruptData: Bool = true,
        resolveSong: (String) -> Song?
    ) -> QueueRestorationResult {
        waitForPendingWrites()
        let result = store.restore(
            for: scope,
            token: token,
            purgeCorruptData: purgeCorruptData,
            resolveSong: resolveSong
        )
        if case .restored = result {
            let now = clock()
            state.withLock { $0.lastAttemptOrRestoreByScope[scope] = now }
        }
        return result
    }

    public func restore(
        for scope: QueuePersistenceScope,
        token: AccountSessionToken? = nil,
        purgeCorruptData: Bool = true,
        resolveSong: (String) async -> Song?
    ) async -> QueueRestorationResult {
        waitForPendingWrites()
        let result = await store.restore(
            for: scope,
            token: token,
            purgeCorruptData: purgeCorruptData,
            resolveSong: resolveSong
        )
        if case .restored = result {
            let now = clock()
            state.withLock { $0.lastAttemptOrRestoreByScope[scope] = now }
        }
        return result
    }

    public func restore(
        for scope: QueuePersistenceScope,
        token: AccountSessionToken? = nil,
        purgeCorruptData: Bool = true,
        resolveBatch: (Set<String>) async throws -> [String: Song]
    ) async -> QueueRestorationResult {
        waitForPendingWrites()
        let result = await store.restore(
            for: scope,
            token: token,
            purgeCorruptData: purgeCorruptData,
            resolveBatch: resolveBatch
        )
        if case .restored = result {
            let now = clock()
            state.withLock { $0.lastAttemptOrRestoreByScope[scope] = now }
        }
        return result
    }

    /// Removes the persisted queue for `scope` (for example during sign-out) and resets throttle state.
    public func clear(for scope: QueuePersistenceScope) throws {
        try writer.sync {
            state.withLock {
                $0.lastAttemptOrRestoreByScope.removeValue(forKey: scope)
                if $0.savedStructure?.scope == scope { $0.savedStructure = nil }
            }
            try store.clear(for: scope)
        }
    }

    public func clear(for account: AccountScope) throws {
        try clear(for: .account(account))
    }
}
