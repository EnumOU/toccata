import CryptoKit
import Foundation
import os

/// Canonical account identity scoped to `(serverID, userID)`.
///
/// Security:
/// - `storageKey` is a deterministic SHA-256 hex digest of `serverID` and `userID`, avoiding raw IDs
///   or path-traversal characters in local directory or preference names.
/// - `description` and `debugDescription` are always redacted.
public struct AccountScope: Hashable, Sendable, CustomStringConvertible, CustomDebugStringConvertible {
    public let serverID: String
    public let userID: String
    public let storageKey: String

    public init(serverID: String, userID: String) {
        let normalizedServer = serverID.trimmingCharacters(in: .whitespacesAndNewlines)
        let normalizedUser = userID.trimmingCharacters(in: .whitespacesAndNewlines)
        self.serverID = normalizedServer
        self.userID = normalizedUser
        let material = "\(normalizedServer)\u{0000}\(normalizedUser)"
        let digest = SHA256.hash(data: Data(material.utf8))
        self.storageKey = digest.map { String(format: "%02x", $0) }.joined()
    }

    public init(session: JellyfinSession) {
        self.init(serverID: session.serverID, userID: session.userID)
    }

    public var description: String { "AccountScope(<redacted>)" }
    public var debugDescription: String { "AccountScope(<redacted>)" }
}

/// Monotonic session token pairing an `AccountScope` with a strictly increasing local `epoch`.
///
/// Note: This is an in-process lifecycle guard, not an authentication credential.
public struct AccountSessionToken: Hashable, Sendable, CustomStringConvertible, CustomDebugStringConvertible {
    public let epoch: UInt64
    public let scope: AccountScope

    public init(epoch: UInt64, scope: AccountScope) {
        self.epoch = epoch
        self.scope = scope
    }

    public var description: String { "AccountSessionToken(epoch: \(epoch))" }
    public var debugDescription: String { description }
}

/// Classification of cancellable tasks bound to an active account session.
public enum ScopedTaskKind: String, Hashable, Sendable, CaseIterable {
    case sync
    case transfer
    case playback
    case search
    case other
}

/// Result of invalidating the active session epoch during sign-out or account switch.
public struct SessionInvalidationResult: Hashable, Sendable {
    public let previousEpoch: UInt64
    public let newEpoch: UInt64
    public let previousScope: AccountScope?
    public let cancelledTaskCount: Int

    public init(
        previousEpoch: UInt64,
        newEpoch: UInt64,
        previousScope: AccountScope?,
        cancelledTaskCount: Int
    ) {
        self.previousEpoch = previousEpoch
        self.newEpoch = newEpoch
        self.previousScope = previousScope
        self.cancelledTaskCount = cancelledTaskCount
    }
}

/// Thread-safe monotonic session epoch and scoped-task registry.
///
/// Guarantees:
/// - Every sign-in and every sign-out strictly advances `epoch`.
/// - Invalidating a session immediately cancels all registered sync, transfer, playback, and search tasks.
/// - Registering a task with an already-stale token immediately invokes its cancel handler and declines registration.
/// - Scoped store commits are serialized with sign-out and account switches.
public final class SessionEpochTracker: Sendable {
    private struct RegisteredTask: Sendable {
        let kind: ScopedTaskKind
        let cancel: @Sendable () -> Void
    }

    private struct State: Sendable {
        var epoch: UInt64 = 0
        var activeScope: AccountScope?
        var tasks: [UUID: RegisteredTask] = [:]
    }

    private let state = OSAllocatedUnfairLock(initialState: State())

    public init() {}

    public var currentEpoch: UInt64 {
        state.withLock { $0.epoch }
    }

    public var activeScope: AccountScope? {
        state.withLock { $0.activeScope }
    }

    public var activeToken: AccountSessionToken? {
        state.withLock { state in
            guard let scope = state.activeScope else { return nil }
            return AccountSessionToken(epoch: state.epoch, scope: scope)
        }
    }

    public var activeTaskCount: Int {
        state.withLock { $0.tasks.count }
    }

    /// Activates a new account session, cancelling any tasks left from a prior session
    /// and advancing the monotonic epoch.
    @discardableResult
    public func activate(scope: AccountScope) -> AccountSessionToken {
        let (token, staleCancellers) = state.withLock { state -> (AccountSessionToken, [@Sendable () -> Void]) in
            let cancellers = state.tasks.values.map(\.cancel)
            state.tasks.removeAll()
            state.epoch &+= 1
            state.activeScope = scope
            return (AccountSessionToken(epoch: state.epoch, scope: scope), cancellers)
        }
        for cancel in staleCancellers {
            cancel()
        }
        return token
    }

    /// Invalidates the current session, advances `epoch`, and cancels all registered tasks.
    @discardableResult
    public func invalidateCurrentSession() -> SessionInvalidationResult {
        let (result, cancellers) = state.withLock { state -> (SessionInvalidationResult, [@Sendable () -> Void]) in
            let previousEpoch = state.epoch
            let previousScope = state.activeScope
            let cancellers = state.tasks.values.map(\.cancel)
            state.tasks.removeAll()
            state.epoch &+= 1
            state.activeScope = nil
            let result = SessionInvalidationResult(
                previousEpoch: previousEpoch,
                newEpoch: state.epoch,
                previousScope: previousScope,
                cancelledTaskCount: cancellers.count
            )
            return (result, cancellers)
        }
        for cancel in cancellers {
            cancel()
        }
        return result
    }

    /// Returns `true` iff `token` matches both the current epoch and active account scope.
    public func isValid(_ token: AccountSessionToken) -> Bool {
        state.withLock { state in
            state.activeScope == token.scope && state.epoch == token.epoch
        }
    }

    /// Runs work after checking `token`. Use a scoped store for an atomic check and write.
    @discardableResult
    public func performIfValid<T>(
        _ token: AccountSessionToken,
        diagnostics: DiagnosticLogStore? = nil,
        _ work: () throws -> T
    ) rethrows -> T? {
        guard isValid(token) else {
            recordStaleCallback(token, diagnostics: diagnostics)
            return nil
        }
        return try work()
    }

    /// Commits synchronous work while `token` is active. The closure must not call back into this tracker.
    @discardableResult
    fileprivate func commitIfValid<T: Sendable>(
        _ token: AccountSessionToken,
        diagnostics: DiagnosticLogStore? = nil,
        _ work: @Sendable () throws -> T
    ) rethrows -> T? {
        let result = try state.withLock { state -> T? in
            guard state.activeScope == token.scope, state.epoch == token.epoch else { return nil }
            return try work()
        }
        if result == nil {
            recordStaleCallback(token, diagnostics: diagnostics)
        }
        return result
    }

    private func recordStaleCallback(_ token: AccountSessionToken, diagnostics: DiagnosticLogStore?) {
        diagnostics?.record(
            level: .info,
            category: .account,
            code: .staleCallbackDropped,
            fields: [.sessionEpoch(token.epoch)]
        )
    }

    /// Registers a cancellation closure tied to `token`.
    /// If `token` is already stale, invokes `cancel` immediately and returns `nil`.
    @discardableResult
    public func registerTask(
        _ token: AccountSessionToken,
        kind: ScopedTaskKind,
        cancel: @escaping @Sendable () -> Void
    ) -> UUID? {
        let registrationID = state.withLock { state -> UUID? in
            guard state.activeScope == token.scope, state.epoch == token.epoch else {
                return nil
            }
            let id = UUID()
            state.tasks[id] = RegisteredTask(kind: kind, cancel: cancel)
            return id
        }
        if registrationID == nil {
            cancel()
        }
        return registrationID
    }

    /// Convenience helper to register a Swift `Task` for automatic cancellation on session invalidation.
    @discardableResult
    public func registerSwiftTask<Success, Failure>(
        _ token: AccountSessionToken,
        kind: ScopedTaskKind,
        task: Task<Success, Failure>
    ) -> UUID? {
        registerTask(token, kind: kind) {
            task.cancel()
        }
    }

    /// Unregisters a completed task.
    public func unregisterTask(_ id: UUID?) {
        guard let id else { return }
        state.withLock { state in
            _ = state.tasks.removeValue(forKey: id)
        }
    }
}

// MARK: - Testable Key-Value Persistence

/// Minimal key-value store abstraction for account-scoped preferences, recent searches, and widget state.
public protocol AccountKeyValueStore: Sendable {
    func data(forKey key: String) -> Data?
    func set(_ data: Data?, forKey key: String)
    func allKeys(withPrefix prefix: String) -> [String]
    func removeAllKeys(withPrefix prefix: String)
}

/// Thread-safe in-memory key-value store for unit tests and ephemeral contexts.
public final class InMemoryAccountKeyValueStore: AccountKeyValueStore, Sendable {
    private let storage = OSAllocatedUnfairLock(initialState: [String: Data]())

    public init() {}

    public func data(forKey key: String) -> Data? {
        storage.withLock { $0[key] }
    }

    public func set(_ data: Data?, forKey key: String) {
        storage.withLock { dict in
            if let data {
                dict[key] = data
            } else {
                dict.removeValue(forKey: key)
            }
        }
    }

    public func allKeys(withPrefix prefix: String) -> [String] {
        storage.withLock { dict in
            dict.keys.filter { $0.hasPrefix(prefix) }.sorted()
        }
    }

    public func removeAllKeys(withPrefix prefix: String) {
        storage.withLock { dict in
            let matching = dict.keys.filter { $0.hasPrefix(prefix) }
            for key in matching {
                dict.removeValue(forKey: key)
            }
        }
    }
}

/// `UserDefaults`-backed key-value store using an explicit suite or standard defaults.
public final class UserDefaultsAccountKeyValueStore: AccountKeyValueStore, @unchecked Sendable {
    private let defaults: UserDefaults

    public init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
    }

    public init?(suiteName: String) {
        guard let suite = UserDefaults(suiteName: suiteName) else { return nil }
        self.defaults = suite
    }

    public func data(forKey key: String) -> Data? {
        defaults.data(forKey: key)
    }

    public func set(_ data: Data?, forKey key: String) {
        if let data {
            defaults.set(data, forKey: key)
        } else {
            defaults.removeObject(forKey: key)
        }
    }

    public func allKeys(withPrefix prefix: String) -> [String] {
        defaults.dictionaryRepresentation().keys.filter { $0.hasPrefix(prefix) }.sorted()
    }

    public func removeAllKeys(withPrefix prefix: String) {
        for key in allKeys(withPrefix: prefix) {
            defaults.removeObject(forKey: key)
        }
    }
}

// MARK: - Account Storage Isolation

public enum AccountStorageError: Error, Equatable, Sendable {
    case invalidFilename
    case staleSession
}

/// Isolates persisted files and key-value entries per `AccountScope` and purges them on sign-out.
public final class AccountStorageIsolator: Sendable {
    public static let keyNamespacePrefix = "toccata.account."

    public let rootDirectory: URL
    public let keyValueStore: any AccountKeyValueStore
    public let epochTracker: SessionEpochTracker

    public init(
        rootDirectory: URL,
        keyValueStore: any AccountKeyValueStore,
        epochTracker: SessionEpochTracker
    ) {
        self.rootDirectory = rootDirectory
        self.keyValueStore = keyValueStore
        self.epochTracker = epochTracker
    }

    public func keyPrefix(for scope: AccountScope) -> String {
        "\(Self.keyNamespacePrefix)\(scope.storageKey)."
    }

    public func scopedKey(_ key: String, for scope: AccountScope) -> String {
        "\(keyPrefix(for: scope))\(key)"
    }

    public func directoryURL(for scope: AccountScope, creatingIfNeeded: Bool = false) throws -> URL {
        let dir = rootDirectory
            .appendingPathComponent("accounts", isDirectory: true)
            .appendingPathComponent(scope.storageKey, isDirectory: true)
        if creatingIfNeeded {
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        }
        return dir
    }

    public func fileURL(
        for scope: AccountScope,
        filename: String,
        creatingDirectory: Bool = false
    ) throws -> URL {
        guard !filename.isEmpty,
              !filename.contains("/"),
              !filename.contains("\\"),
              !filename.contains(".."),
              filename != "." else {
            throw AccountStorageError.invalidFilename
        }
        let dir = try directoryURL(for: scope, creatingIfNeeded: creatingDirectory)
        return dir.appendingPathComponent(filename, isDirectory: false)
    }

    /// Writes an account-scoped value only if `token` is still active.
    @discardableResult
    public func saveValue<T: Encodable>(
        _ value: T,
        forKey key: String,
        token: AccountSessionToken
    ) throws -> Bool {
        guard epochTracker.isValid(token) else { return false }
        let data = try JSONEncoder().encode(value)
        return epochTracker.commitIfValid(token) {
            keyValueStore.set(data, forKey: scopedKey(key, for: token.scope))
            return true
        } ?? false
    }

    /// Reads an account-scoped value only if `scope` matches the currently active session.
    public func loadActiveValue<T: Decodable>(_ type: T.Type, forKey key: String) -> T? {
        guard let activeScope = epochTracker.activeScope else { return nil }
        return loadValue(type, forKey: key, scope: activeScope)
    }

    /// Reads a value stored under `scope`'s isolated namespace.
    public func loadValue<T: Decodable>(_ type: T.Type, forKey key: String, scope: AccountScope) -> T? {
        guard let data = keyValueStore.data(forKey: scopedKey(key, for: scope)) else { return nil }
        return try? JSONDecoder().decode(type, from: data)
    }

    /// Writes raw data into an account-isolated file only if `token` is still active.
    @discardableResult
    public func writeFile(
        _ data: Data,
        filename: String,
        token: AccountSessionToken
    ) throws -> Bool {
        guard epochTracker.isValid(token) else { return false }
        return try epochTracker.commitIfValid(token) {
            let url = try fileURL(for: token.scope, filename: filename, creatingDirectory: true)
            try data.write(to: url, options: [.atomic])
            return true
        } ?? false
    }

    /// Reads raw data from an account-isolated file for the currently active account only.
    public func readActiveFile(filename: String) throws -> Data? {
        guard let activeScope = epochTracker.activeScope else { return nil }
        let url = try fileURL(for: activeScope, filename: filename, creatingDirectory: false)
        guard FileManager.default.fileExists(atPath: url.path) else { return nil }
        return try Data(contentsOf: url)
    }

    /// Removes all persisted files and keys belonging to `scope`.
    public func purge(scope: AccountScope) throws {
        keyValueStore.removeAllKeys(withPrefix: keyPrefix(for: scope))
        let dir = try directoryURL(for: scope, creatingIfNeeded: false)
        if FileManager.default.fileExists(atPath: dir.path) {
            try FileManager.default.removeItem(at: dir)
        }
    }

    /// Removes all persisted files and keys across all accounts under this isolator.
    public func purgeAllAccounts() throws {
        keyValueStore.removeAllKeys(withPrefix: Self.keyNamespacePrefix)
        let accountsRoot = rootDirectory.appendingPathComponent("accounts", isDirectory: true)
        if FileManager.default.fileExists(atPath: accountsRoot.path) {
            try FileManager.default.removeItem(at: accountsRoot)
        }
    }
}

// MARK: - Account-Scoped Search State

/// Lightweight search hit entry stored in `AccountScopedSearchStore`.
public struct AccountSearchResultItem: Identifiable, Hashable, Sendable, Codable {
    public enum Kind: String, Hashable, Sendable, Codable {
        case song
        case album
        case artist
        case playlist
    }

    public let id: String
    public let kind: Kind
    public let title: String
    public let subtitle: String

    public init(id: String, kind: Kind, title: String, subtitle: String) {
        self.id = id
        self.kind = kind
        self.title = title
        self.subtitle = subtitle
    }
}

/// Snapshot of account-scoped search state.
public struct AccountSearchSnapshot: Hashable, Sendable {
    public let query: String
    public let results: [AccountSearchResultItem]
    public let recentQueries: [String]

    public static let empty = AccountSearchSnapshot(query: "", results: [], recentQueries: [])

    public init(query: String, results: [AccountSearchResultItem], recentQueries: [String]) {
        self.query = query
        self.results = results
        self.recentQueries = recentQueries
    }
}

/// Epoch-guarded, account-isolated store for search results and recent searches.
///
/// Guarantees:
/// - Stale search responses arriving after sign-out or account switch are dropped.
/// - Signing out clears both active search results and persisted recent searches for the account.
/// - Switching to a second user never exposes the first user's query, results, or history.
public final class AccountScopedSearchStore: Sendable {
    private static let recentQueriesKey = "search.recentQueries"

    private struct State: Sendable {
        var activeScope: AccountScope?
        var query: String = ""
        var results: [AccountSearchResultItem] = []
        var recentQueries: [String] = []
    }

    private let epochTracker: SessionEpochTracker
    private let storageIsolator: AccountStorageIsolator?
    private let diagnostics: DiagnosticLogStore?
    private let maxRecentQueries: Int
    private let state = OSAllocatedUnfairLock(initialState: State())

    public init(
        epochTracker: SessionEpochTracker,
        storageIsolator: AccountStorageIsolator? = nil,
        diagnostics: DiagnosticLogStore? = nil,
        maxRecentQueries: Int = 20
    ) {
        self.epochTracker = epochTracker
        self.storageIsolator = storageIsolator
        self.diagnostics = diagnostics
        self.maxRecentQueries = max(1, maxRecentQueries)
    }

    /// Returns the current search snapshot only when an account is active and matches stored scope.
    public func snapshot() -> AccountSearchSnapshot {
        guard let activeScope = epochTracker.activeScope else {
            return .empty
        }
        return state.withLock { state in
            guard state.activeScope == activeScope else {
                let persisted = storageIsolator?.loadValue([String].self, forKey: Self.recentQueriesKey, scope: activeScope) ?? []
                return AccountSearchSnapshot(query: "", results: [], recentQueries: persisted)
            }
            return AccountSearchSnapshot(
                query: state.query,
                results: state.results,
                recentQueries: state.recentQueries
            )
        }
    }

    /// Loads isolated persisted recent searches for a newly activated session without leaking any prior account's state.
    public func activate(token: AccountSessionToken) {
        guard epochTracker.isValid(token) else { return }
        let persisted = storageIsolator?.loadValue([String].self, forKey: Self.recentQueriesKey, scope: token.scope) ?? []
        epochTracker.commitIfValid(token) {
            state.withLock { state in
                state.activeScope = token.scope
                state.query = ""
                state.results = []
                state.recentQueries = persisted
            }
        }
    }

    /// Updates query and search results only if `token` is still valid.
    @discardableResult
    public func storeResults(
        query: String,
        results: [AccountSearchResultItem],
        recordRecent: Bool = true,
        token: AccountSessionToken
    ) -> Bool {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        let persistedQueries: [String]? = epochTracker.commitIfValid(token, diagnostics: diagnostics) {
            state.withLock { state -> [String]? in
                if state.activeScope != token.scope {
                    state.activeScope = token.scope
                    state.recentQueries = storageIsolator?.loadValue([String].self, forKey: Self.recentQueriesKey, scope: token.scope) ?? []
                }
                state.query = trimmed
                state.results = results
                if recordRecent && !trimmed.isEmpty {
                    state.recentQueries.removeAll { $0.caseInsensitiveCompare(trimmed) == .orderedSame }
                    state.recentQueries.insert(trimmed, at: 0)
                    if state.recentQueries.count > maxRecentQueries {
                        state.recentQueries.removeLast(state.recentQueries.count - maxRecentQueries)
                    }
                    return state.recentQueries
                }
                return nil
            }
        } ?? nil

        guard epochTracker.isValid(token) else {
            return false
        }
        if let persistedQueries {
            _ = try? storageIsolator?.saveValue(persistedQueries, forKey: Self.recentQueriesKey, token: token)
        }
        return true
    }

    /// Clears in-memory search state and removes persisted recent searches for `scope` (if provided).
    public func clear(for scope: AccountScope?) {
        state.withLock { state in
            state.activeScope = nil
            state.query = ""
            state.results = []
            state.recentQueries = []
        }
        if let scope, let storageIsolator {
            let key = storageIsolator.scopedKey(Self.recentQueriesKey, for: scope)
            storageIsolator.keyValueStore.set(nil, forKey: key)
        }
    }
}

// MARK: - Account-Scoped Widget State

/// Serializable Now Playing snapshot persisted for system widgets.
/// Uses opaque `accountStorageKey` rather than raw usernames or server identifiers.
public struct WidgetNowPlayingSnapshot: Hashable, Sendable, Codable {
    public let accountStorageKey: String
    public let trackTitle: String
    public let artistName: String
    public let albumTitle: String
    public let isPlaying: Bool
    public let updatedAt: Date

    public init(
        accountStorageKey: String,
        trackTitle: String,
        artistName: String,
        albumTitle: String,
        isPlaying: Bool,
        updatedAt: Date = Date()
    ) {
        self.accountStorageKey = accountStorageKey
        self.trackTitle = trackTitle
        self.artistName = artistName
        self.albumTitle = albumTitle
        self.isPlaying = isPlaying
        self.updatedAt = updatedAt
    }
}

/// Epoch-guarded store for widget state that clears persisted snapshots on sign-out
/// and prevents stale playback callbacks from resurrecting a signed-out user's widget.
public final class WidgetStateStore: Sendable {
    public static let defaultStorageKey = "toccata.widget.nowPlayingSnapshot"

    private let epochTracker: SessionEpochTracker
    private let keyValueStore: any AccountKeyValueStore
    private let storageKey: String
    private let snapshotFileURL: URL?
    private let diagnostics: DiagnosticLogStore?
    private let onTimelineReloadNeeded: (@Sendable () -> Void)?
    private let cachedSnapshot = OSAllocatedUnfairLock<WidgetNowPlayingSnapshot?>(initialState: nil)

    public init(
        epochTracker: SessionEpochTracker,
        keyValueStore: any AccountKeyValueStore,
        storageKey: String = WidgetStateStore.defaultStorageKey,
        snapshotFileURL: URL? = nil,
        diagnostics: DiagnosticLogStore? = nil,
        onTimelineReloadNeeded: (@Sendable () -> Void)? = nil
    ) {
        self.epochTracker = epochTracker
        self.keyValueStore = keyValueStore
        self.storageKey = storageKey
        self.snapshotFileURL = snapshotFileURL
        self.diagnostics = diagnostics
        self.onTimelineReloadNeeded = onTimelineReloadNeeded
    }

    /// Publishes an updated widget snapshot only if `token` is still active.
    @discardableResult
    public func publish(
        trackTitle: String,
        artistName: String,
        albumTitle: String,
        isPlaying: Bool,
        token: AccountSessionToken,
        updatedAt: Date = Date()
    ) -> Bool {
        let published: Bool = epochTracker.commitIfValid(token, diagnostics: diagnostics) {
            let snapshot = WidgetNowPlayingSnapshot(
                accountStorageKey: token.scope.storageKey,
                trackTitle: trackTitle,
                artistName: artistName,
                albumTitle: albumTitle,
                isPlaying: isPlaying,
                updatedAt: updatedAt
            )
            guard let encoded = try? JSONEncoder().encode(snapshot) else { return false }

            cachedSnapshot.withLock { $0 = snapshot }
            keyValueStore.set(encoded, forKey: storageKey)
            if let snapshotFileURL {
                try? FileManager.default.createDirectory(
                    at: snapshotFileURL.deletingLastPathComponent(),
                    withIntermediateDirectories: true
                )
                try? encoded.write(to: snapshotFileURL, options: [.atomic])
            }
            return true
        } ?? false

        if published {
            onTimelineReloadNeeded?()
        }
        return published
    }

    /// Returns the widget snapshot only if an account is active and the snapshot belongs to that account.
    public func currentSnapshot() -> WidgetNowPlayingSnapshot? {
        guard let activeScope = epochTracker.activeScope else { return nil }

        if let cached = cachedSnapshot.withLock({ $0 }) {
            return cached.accountStorageKey == activeScope.storageKey ? cached : nil
        }

        if let data = keyValueStore.data(forKey: storageKey),
           let decoded = try? JSONDecoder().decode(WidgetNowPlayingSnapshot.self, from: data),
           decoded.accountStorageKey == activeScope.storageKey {
            cachedSnapshot.withLock { $0 = decoded }
            return decoded
        }

        if let snapshotFileURL,
           let data = try? Data(contentsOf: snapshotFileURL),
           let decoded = try? JSONDecoder().decode(WidgetNowPlayingSnapshot.self, from: data),
           decoded.accountStorageKey == activeScope.storageKey {
            cachedSnapshot.withLock { $0 = decoded }
            return decoded
        }

        return nil
    }

    /// Returns whether any persisted widget payload exists on disk or in the key-value store (for verification/tests).
    public func hasPersistedSnapshot() -> Bool {
        if keyValueStore.data(forKey: storageKey) != nil {
            return true
        }
        if let snapshotFileURL, FileManager.default.fileExists(atPath: snapshotFileURL.path) {
            return true
        }
        return false
    }

    /// Clears all in-memory and persisted widget state and requests a widget timeline reload.
    public func clearAll() {
        cachedSnapshot.withLock { $0 = nil }
        keyValueStore.set(nil, forKey: storageKey)
        if let snapshotFileURL, FileManager.default.fileExists(atPath: snapshotFileURL.path) {
            try? FileManager.default.removeItem(at: snapshotFileURL)
        }
        onTimelineReloadNeeded?()
    }
}
