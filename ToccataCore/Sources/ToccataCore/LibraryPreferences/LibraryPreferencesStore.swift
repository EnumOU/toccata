import Foundation
import os

/// Persistence interface for device-only, account-scoped library preferences and
/// cached Jellyfin music library membership.
public protocol LibraryPreferencesStoring: Sendable {
    func loadPreferences(for scope: AccountScope) throws -> LibraryPreferences
    func savePreferences(_ preferences: LibraryPreferences, for scope: AccountScope) throws
    func loadMembership(for scope: AccountScope) throws -> LibraryMembershipSnapshot
    func saveMembership(_ membership: LibraryMembershipSnapshot, for scope: AccountScope) throws
    func clear(for scope: AccountScope) throws
}

/// Thread-safe in-memory store for isolated unit tests and SwiftUI previews.
public final class InMemoryLibraryPreferencesStore: LibraryPreferencesStoring, Sendable {
    private struct State: Sendable {
        var preferencesByScope: [String: LibraryPreferences] = [:]
        var membershipByScope: [String: LibraryMembershipSnapshot] = [:]
        var failNextSave = false
    }

    private let state = OSAllocatedUnfairLock(initialState: State())

    public init() {}

    public func setFailNextSave(_ shouldFail: Bool) {
        state.withLock { $0.failNextSave = shouldFail }
    }

    public func loadPreferences(for scope: AccountScope) -> LibraryPreferences {
        state.withLock { $0.preferencesByScope[scope.storageKey] ?? .default }
    }

    public func savePreferences(_ preferences: LibraryPreferences, for scope: AccountScope) throws {
        try state.withLock { state in
            if state.failNextSave {
                state.failNextSave = false
                throw LibraryPreferencesError.persistenceFailed
            }
            state.preferencesByScope[scope.storageKey] = preferences
        }
    }

    public func loadMembership(for scope: AccountScope) -> LibraryMembershipSnapshot {
        state.withLock { $0.membershipByScope[scope.storageKey] ?? .empty }
    }

    public func saveMembership(_ membership: LibraryMembershipSnapshot, for scope: AccountScope) throws {
        try state.withLock { state in
            if state.failNextSave {
                state.failNextSave = false
                throw LibraryPreferencesError.persistenceFailed
            }
            state.membershipByScope[scope.storageKey] = membership
        }
    }

    public func clear(for scope: AccountScope) throws {
        state.withLock { state in
            state.preferencesByScope.removeValue(forKey: scope.storageKey)
            state.membershipByScope.removeValue(forKey: scope.storageKey)
        }
    }
}

/// Keep the original in place until an explicit reload succeeds or the account is cleared.
/// Track each document independently so a bad membership cache cannot freeze user edits.
private struct LibraryDocuments: Sendable {
    private enum Status { case readable, blocked }
    private let status = OSAllocatedUnfairLock(initialState: [String: Status]())

    private struct Document<Value: Codable>: Codable {
        let schemaVersion: Int
        let value: Value

        init(_ value: Value) {
            schemaVersion = 1
            self.value = value
        }

        init(from decoder: Decoder) throws {
            let container = try decoder.container(keyedBy: CodingKeys.self)
            schemaVersion = 1
            if container.contains(.schemaVersion) {
                guard try container.decode(Int.self, forKey: .schemaVersion) == schemaVersion else {
                    throw LibraryPreferencesError.persistenceFailed
                }
                value = try container.decode(Value.self, forKey: .value)
            } else {
                // Older releases stored the bare value.
                value = try Value(from: decoder)
            }
        }
    }

    private func decode<T: Codable & Sendable>(_ data: Data?, as type: T.Type) throws -> T? {
        guard let data else { return nil }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return try decoder.decode(Document<T>.self, from: data).value
    }

    func load<T: Codable & Sendable>(_ key: String, fallback: T, read: @Sendable () throws -> Data?) throws -> T {
        try status.withLock { state in
            state[key] = .blocked
            let value = try decode(read(), as: T.self) ?? fallback
            state[key] = .readable
            return value
        }
    }

    func save<T: Codable & Sendable>(_ value: T, key: String, read: @Sendable () throws -> Data?, write: @Sendable (Data) throws -> Void) throws {
        try status.withLock { state in
            do {
                // A caller can save before its first load. Verify existing data once.
                if state[key] == nil {
                    state[key] = .blocked
                    _ = try decode(read(), as: T.self)
                    state[key] = .readable
                }
                guard state[key] == .readable else { throw LibraryPreferencesError.persistenceFailed }
                let encoder = JSONEncoder()
                encoder.dateEncodingStrategy = .iso8601
                try write(encoder.encode(Document(value)))
            } catch {
                throw LibraryPreferencesError.persistenceFailed
            }
        }
    }

    func clear(keys: [String], remove: @Sendable () throws -> Void) throws {
        try status.withLock { state in
            try remove()
            for key in keys { state[key] = nil }
        }
    }
}

/// Account-scoped key-value store backed by any `AccountKeyValueStore`
/// (for example `UserDefaultsAccountKeyValueStore` or `InMemoryAccountKeyValueStore`).
///
/// Security:
/// - Keys use `AccountScope.storageKey` (SHA-256 digest), never raw server IDs, user IDs, URLs, or tokens.
public final class AccountKeyValueLibraryPreferencesStore: LibraryPreferencesStoring, Sendable {
    public static let keyNamespacePrefix = "toccata.libraryPreferences.v1."

    private let keyValueStore: any AccountKeyValueStore

    public init(keyValueStore: any AccountKeyValueStore = UserDefaultsAccountKeyValueStore()) {
        self.keyValueStore = keyValueStore
    }

    private let documents = LibraryDocuments()

    public func loadPreferences(for scope: AccountScope) throws -> LibraryPreferences {
        let key = preferencesKey(for: scope)
        return try documents.load(key, fallback: .default) { keyValueStore.data(forKey: key) }
    }

    public func savePreferences(_ preferences: LibraryPreferences, for scope: AccountScope) throws {
        try save(preferences, key: preferencesKey(for: scope))
    }

    public func loadMembership(for scope: AccountScope) throws -> LibraryMembershipSnapshot {
        let key = membershipKey(for: scope)
        return try documents.load(key, fallback: .empty) { keyValueStore.data(forKey: key) }
    }

    public func saveMembership(_ membership: LibraryMembershipSnapshot, for scope: AccountScope) throws {
        try save(membership, key: membershipKey(for: scope))
    }

    private func save<T: Codable & Sendable>(_ value: T, key: String) throws {
        try documents.save(value, key: key, read: { keyValueStore.data(forKey: key) }) {
            keyValueStore.set($0, forKey: key)
        }
    }

    public func clear(for scope: AccountScope) throws {
        try documents.clear(keys: [preferencesKey(for: scope), membershipKey(for: scope)]) {
            keyValueStore.removeAllKeys(withPrefix: scopePrefix(for: scope))
        }
    }

    private func scopePrefix(for scope: AccountScope) -> String {
        "\(Self.keyNamespacePrefix)\(scope.storageKey)."
    }

    private func preferencesKey(for scope: AccountScope) -> String {
        "\(scopePrefix(for: scope))preferences"
    }

    private func membershipKey(for scope: AccountScope) -> String {
        "\(scopePrefix(for: scope))membership"
    }
}

/// Device-only, atomic file-backed store isolated per `AccountScope.storageKey`.
///
/// Properties:
/// - Marks the storage directory `isExcludedFromBackup = true` so preferences and library
///   membership stay device-only and do not leak into iCloud backups.
/// - Uses atomic writes so an interrupted write never corrupts existing settings or membership.
/// - Uses opaque SHA-256 `AccountScope.storageKey` directory names rather than raw server or user IDs.
public final class FileLibraryPreferencesStore: LibraryPreferencesStoring, Sendable {
    private static let preferencesFilename = "preferences.json"
    private static let membershipFilename = "membership.json"

    public let rootDirectory: URL
    private let documents = LibraryDocuments()

    public init(rootDirectory: URL = FileLibraryPreferencesStore.defaultDirectory()) {
        self.rootDirectory = rootDirectory
    }

    public static func defaultDirectory() -> URL {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? FileManager.default.temporaryDirectory
        return base
            .appendingPathComponent("Toccata", isDirectory: true)
            .appendingPathComponent("LibraryPreferences", isDirectory: true)
    }

    public func loadPreferences(for scope: AccountScope) throws -> LibraryPreferences {
        let url = scopeDirectory(for: scope).appendingPathComponent(Self.preferencesFilename)
        return try documents.load(url.path, fallback: .default) { try read(url) }
    }

    public func savePreferences(_ preferences: LibraryPreferences, for scope: AccountScope) throws {
        try writeAtomically(preferences, filename: Self.preferencesFilename, for: scope)
    }

    public func loadMembership(for scope: AccountScope) throws -> LibraryMembershipSnapshot {
        let url = scopeDirectory(for: scope).appendingPathComponent(Self.membershipFilename)
        return try documents.load(url.path, fallback: .empty) { try read(url) }
    }

    public func saveMembership(_ membership: LibraryMembershipSnapshot, for scope: AccountScope) throws {
        try writeAtomically(membership, filename: Self.membershipFilename, for: scope)
    }

    private func read(_ url: URL) throws -> Data? {
        do {
            return try Data(contentsOf: url)
        } catch CocoaError.fileReadNoSuchFile {
            return nil
        }
    }

    public func clear(for scope: AccountScope) throws {
        let dir = scopeDirectory(for: scope)
        let keys = [Self.preferencesFilename, Self.membershipFilename].map { dir.appendingPathComponent($0).path }
        try documents.clear(keys: keys) {
            guard FileManager.default.fileExists(atPath: dir.path) else { return }
            do {
                try FileManager.default.removeItem(at: dir)
            } catch {
                throw LibraryPreferencesError.persistenceFailed
            }
        }
    }

    // MARK: - Private Helpers

    private func scopeDirectory(for scope: AccountScope) -> URL {
        rootDirectory.appendingPathComponent(scope.storageKey, isDirectory: true)
    }

    private func writeAtomically<T: Codable & Sendable>(_ value: T, filename: String, for scope: AccountScope) throws {
        let dir = scopeDirectory(for: scope)
        let url = dir.appendingPathComponent(filename)
        try documents.save(value, key: url.path, read: { try read(url) }) { data in
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            var excluded = URLResourceValues()
            excluded.isExcludedFromBackup = true
            var mutableRoot = rootDirectory
            try? mutableRoot.setResourceValues(excluded)
            var mutableDir = dir
            try? mutableDir.setResourceValues(excluded)
            try data.write(to: url, options: [.atomic])
        }
    }
}
