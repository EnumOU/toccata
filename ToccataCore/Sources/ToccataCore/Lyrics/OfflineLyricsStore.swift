import CryptoKit
import Foundation

/// Durable, account-scoped on-disk cache for Jellyfin plain, timed, and missing lyrics.
///
/// Guarantees:
/// - Persists under Application Support (`Toccata/OfflineLyrics`), separate from `StreamCacheStore`,
///   so clearing the stream cache preserves cached lyrics.
/// - Excludes cached directories from backups.
/// - Keyed by `AccountScope.storageKey` (SHA-256 of server + user ID) and SHA-256 of normalized `itemID`.
/// - Never persists URLs, hostnames, headers, tokens, or raw server/user IDs on disk.
/// - Tracks monotonic per-scope generations so in-flight fetches completing after `purge(scope:)`
///   cannot resurrect deleted account files.
public actor OfflineLyricsStore {
    public let rootDirectory: URL
    private var scopeGenerations: [String: UInt64] = [:]
    private struct CacheKey: Hashable {
        let scope: String
        let itemID: String
    }

    private let memoryCapacity: Int
    private var memoryCache: [CacheKey: CachedLyricsRecord] = [:]
    private var recency: [CacheKey] = []

    private func remember(_ record: CachedLyricsRecord, for key: CacheKey) {
        guard memoryCapacity > 0 else { return }
        if memoryCache.updateValue(record, forKey: key) != nil {
            recency.removeAll { $0 == key }
        }
        recency.append(key)
        if recency.count > memoryCapacity {
            memoryCache.removeValue(forKey: recency.removeFirst())
        }
    }

    public static func defaultRootDirectory() -> URL {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? FileManager.default.temporaryDirectory
        return base
            .appendingPathComponent("Toccata", isDirectory: true)
            .appendingPathComponent("OfflineLyrics", isDirectory: true)
    }

    public init(rootDirectory: URL = OfflineLyricsStore.defaultRootDirectory(), memoryCapacity: Int = 64) {
        self.memoryCapacity = max(0, memoryCapacity)
        self.rootDirectory = rootDirectory
    }

    // MARK: - Generation Tracking

    /// Returns the current monotonic generation for `scope`. Pass this to `store(...)`
    /// as `expectedGeneration` so writes racing with `purge(scope:)` are safely dropped.
    public func generation(for scope: AccountScope) -> UInt64 {
        scopeGenerations[scope.storageKey] ?? 0
    }

    // MARK: - Lookup

    /// Looks up cached lyrics for `itemID` under `scope` (works offline when `session == nil`).
    public func lookup(itemID: String, scope: AccountScope) -> CachedLyricsRecord? {
        let normalizedID = LyricsItemIDValidator.stripJellyfinPrefix(itemID)
        guard !normalizedID.isEmpty else { return nil }

        let key = scope.storageKey
        let cacheKey = CacheKey(scope: key, itemID: normalizedID)
        if let inMemory = memoryCache[cacheKey] {
            remember(inMemory, for: cacheKey)
            return inMemory
        }

        let fileURL = entryFileURL(itemID: normalizedID, storageKey: key)
        guard FileManager.default.fileExists(atPath: fileURL.path) else {
            return nil
        }

        do {
            let data = try Data(contentsOf: fileURL)
            let decoder = JSONDecoder()
            decoder.dateDecodingStrategy = .iso8601
            let record = try decoder.decode(CachedLyricsRecord.self, from: data)
            guard record.schemaVersion == CachedLyricsRecord.currentSchemaVersion else {
                try? FileManager.default.removeItem(at: fileURL)
                return nil
            }
            remember(record, for: cacheKey)
            return record
        } catch {
            // Corrupt cache entry: remove and treat as miss.
            try? FileManager.default.removeItem(at: fileURL)
            return nil
        }
    }

    func lookupWithGeneration(itemID: String, scope: AccountScope) -> (CachedLyricsRecord?, UInt64) {
        (lookup(itemID: itemID, scope: scope), generation(for: scope))
    }

    // MARK: - Persistence

    func storePrefetched(
        _ record: CachedLyricsRecord,
        scope: AccountScope,
        generation: UInt64,
        replacing previous: CachedLyricsRecord?
    ) throws -> Bool {
        guard generation == self.generation(for: scope) else { throw CancellationError() }
        try Task.checkCancellation()
        // A foreground request may have refreshed the record during the fetch.
        guard lookup(itemID: record.itemID, scope: scope) == previous else { return false }
        return try store(record, scope: scope, expectedGeneration: generation)
    }


    /// Atomically persists `record` under `scope`.
    /// Returns `false` and skips writing if `expectedGeneration` does not match the current scope generation.
    @discardableResult
    public func store(
        _ record: CachedLyricsRecord,
        scope: AccountScope,
        expectedGeneration: UInt64? = nil
    ) throws -> Bool {
        try Task.checkCancellation()
        let key = scope.storageKey
        if let expectedGeneration, (scopeGenerations[key] ?? 0) != expectedGeneration {
            return false
        }

        let normalizedID = try LyricsItemIDValidator.validatedItemID(record.itemID)
        let scopeDir = scopeDirectoryURL(storageKey: key)
        try ensureDirectoryExists(scopeDir)

        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.sortedKeys]
        let payload = try encoder.encode(record)

        let fileURL = entryFileURL(itemID: normalizedID, storageKey: key)
        try payload.write(to: fileURL, options: [.atomic])

        remember(record, for: CacheKey(scope: key, itemID: normalizedID))
        return true
    }

    /// Removes a single cached track's lyrics under `scope`.
    public func remove(itemID: String, scope: AccountScope) throws {
        let normalizedID = LyricsItemIDValidator.stripJellyfinPrefix(itemID)
        guard !normalizedID.isEmpty else { return }

        let key = scope.storageKey
        let cacheKey = CacheKey(scope: key, itemID: normalizedID)
        memoryCache.removeValue(forKey: cacheKey)
        recency.removeAll { $0 == cacheKey }

        let fileURL = entryFileURL(itemID: normalizedID, storageKey: key)
        if FileManager.default.fileExists(atPath: fileURL.path) {
            try FileManager.default.removeItem(at: fileURL)
        }
    }

    // MARK: - Account Purge (Sign-Out)

    /// Purges all in-memory and on-disk cached lyrics for `scope`, advancing its generation
    /// so concurrent fetches cannot write stale data back to disk.
    public func purge(scope: AccountScope) throws {
        let key = scope.storageKey
        scopeGenerations[key] = (scopeGenerations[key] ?? 0) &+ 1
        recency.removeAll { $0.scope == key }
        memoryCache = memoryCache.filter { $0.key.scope != key }

        let scopeDir = scopeDirectoryURL(storageKey: key)
        if FileManager.default.fileExists(atPath: scopeDir.path) {
            try FileManager.default.removeItem(at: scopeDir)
        }
    }

    /// Convenience overload accepting `LibraryScope`.
    public func purge(scope: LibraryScope) throws {
        try purge(scope: AccountScope(serverID: scope.serverID, userID: scope.userID))
    }

    /// Clears only the in-memory lookup cache without deleting durable files on disk.
    public func clearMemoryCache() {
        memoryCache.removeAll()
        recency.removeAll()
    }

    // MARK: - Stats

    public func stats(for scope: AccountScope) -> OfflineLyricsStats {
        let key = scope.storageKey
        let scopeDir = scopeDirectoryURL(storageKey: key)
        guard let urls = try? FileManager.default.contentsOfDirectory(
            at: scopeDir,
            includingPropertiesForKeys: [.fileSizeKey],
            options: [.skipsHiddenFiles]
        ) else {
            return OfflineLyricsStats(scope: scope, entryCount: 0, availableCount: 0, missingCount: 0, totalBytes: 0)
        }

        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601

        var entryCount = 0
        var availableCount = 0
        var missingCount = 0
        var totalBytes: Int64 = 0

        for url in urls where url.pathExtension == "json" {
            let size = (try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize).map(Int64.init) ?? 0
            totalBytes += size
            if let data = try? Data(contentsOf: url),
               let record = try? decoder.decode(CachedLyricsRecord.self, from: data) {
                entryCount += 1
                switch record.status {
                case .available: availableCount += 1
                case .missing: missingCount += 1
                }
            }
        }

        return OfflineLyricsStats(
            scope: scope,
            entryCount: entryCount,
            availableCount: availableCount,
            missingCount: missingCount,
            totalBytes: totalBytes
        )
    }

    // MARK: - Paths

    private func scopeDirectoryURL(storageKey: String) -> URL {
        rootDirectory.appendingPathComponent(storageKey, isDirectory: true)
    }

    private func entryFileURL(itemID: String, storageKey: String) -> URL {
        scopeDirectoryURL(storageKey: storageKey)
            .appendingPathComponent("\(Self.itemDigest(itemID)).json", isDirectory: false)
    }

    private func ensureDirectoryExists(_ directory: URL) throws {
        var dir = directory
        if !FileManager.default.fileExists(atPath: dir.path) {
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        }
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        try? dir.setResourceValues(values)
    }

    public static func itemDigest(_ itemID: String) -> String {
        let normalized = LyricsItemIDValidator.stripJellyfinPrefix(itemID)
        let digest = SHA256.hash(data: Data(normalized.utf8))
        return digest.map { String(format: "%02x", $0) }.joined()
    }
}
