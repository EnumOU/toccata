import Foundation
import os

/// Separate, bounded, account-scoped on-disk cache for streamed audio tracks.
///
/// Guarantees:
/// - Lives under its own caches directory (never inside explicit downloads or durable artwork).
/// - Strictly isolated per `AccountScope` using SHA-256 `storageKey` directories.
/// - Complete-only atomic publish: partial, cancelled, errored, truncated, or invalid files are
///   discarded from `staging/` and never published to `files/` or `index.json`.
/// - Clearing the stream cache removes only cached streams and never touches explicit downloads
///   or persisted artwork.
/// - Quality-aware lookup prevents downgrading a higher-quality request to a lower-quality
///   transcoded cache entry while reusing eligible direct or matching streams.
/// - Zero URLs, hostnames, headers, or credentials are persisted on disk.
public actor StreamCacheStore {
    private struct ScopeIndex: Codable, Sendable {
        var version: Int = 1
        var entries: [String: StreamCacheEntry] = [:]
    }

    public struct StagingTicket: Sendable {
        let scope: AccountScope
        let generation: UInt64
        let stagingURL: URL
        let fileExtension: String
        let maxEntryBytes: Int64
    }

    private var directories = OfflineCacheDirectories()

    private func cacheKey(_ scope: AccountScope) -> String {
        directories.key(for: scope, root: rootDirectory)
    }

    public let rootDirectory: URL
    private let validator: any StreamCacheFileValidator
    private var configuration: StreamCacheConfiguration
    private var loadedIndices: [String: ScopeIndex] = [:]
    // A tee can abort synchronously, including in deinit, outside this actor.
    private let activeStaging = OSAllocatedUnfairLock(initialState: Set<String>())
    private var scopeGenerations: [String: UInt64] = [:]

    public static func defaultRootDirectory() -> URL {
        let base = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first
            ?? FileManager.default.temporaryDirectory
        return base.appendingPathComponent("ToccataStreamCache", isDirectory: true)
    }

    public init(
        rootDirectory: URL = StreamCacheStore.defaultRootDirectory(),
        configuration: StreamCacheConfiguration = .default,
        validator: any StreamCacheFileValidator = AudioFileStreamCacheValidator()
    ) {
        self.rootDirectory = rootDirectory
        self.configuration = configuration
        self.validator = validator
    }

    // MARK: - Configuration & Statistics

    public func currentConfiguration() -> StreamCacheConfiguration {
        configuration
    }

    public func maxBytes() -> Int64 {
        configuration.maxBytes
    }

    /// Updates the cache size limit and immediately enforces LRU eviction for the given scopes
    /// (plus any scopes currently loaded in memory).
    public func setMaxBytes(_ maxBytes: Int64, enforcingIn scopes: [AccountScope] = []) throws {
        let previous = configuration
        do {
            configuration = StreamCacheConfiguration(maxBytes: maxBytes)
            var targetKeys = Set(loadedIndices.keys)
            for scope in scopes {
                targetKeys.insert(cacheKey(scope))
            }
            for storageKey in targetKeys {
                var index = loadIndex(forStorageKey: storageKey)
                pruneMissingFiles(in: &index, storageKey: storageKey)
                evictIfNeeded(in: &index, storageKey: storageKey)
                try persistIndex(index, forStorageKey: storageKey)
            }
        } catch {
            // Evicted streams are reproducible. Keep the active budget in sync with
            // the saved preference even if a scope's index could not be written.
            configuration = previous
            throw error
        }
    }

    public func stats(for scope: AccountScope) -> StreamCacheStats {
        let storageKey = cacheKey(scope)
        var index = loadIndex(forStorageKey: storageKey)
        if pruneMissingFiles(in: &index, storageKey: storageKey) {
            try? persistIndex(index, forStorageKey: storageKey)
        }
        let total = index.entries.values.reduce(Int64(0)) { $0 + $1.byteCount }
        return StreamCacheStats(
            scope: scope,
            entryCount: index.entries.count,
            totalBytes: total,
            maxBytes: configuration.maxBytes
        )
    }

    public func entries(for scope: AccountScope) -> [StreamCacheEntry] {
        let storageKey = cacheKey(scope)
        var index = loadIndex(forStorageKey: storageKey)
        if pruneMissingFiles(in: &index, storageKey: storageKey) {
            try? persistIndex(index, forStorageKey: storageKey)
        }
        return index.entries.values.sorted { $0.lastAccessedAt > $1.lastAccessedAt }
    }

    public func cachedTrackIDs(for scope: AccountScope) -> Set<String> {
        Set(entries(for: scope).map(\.trackID))
    }

    // MARK: - Lookup & Quality-Aware Resolution

    /// Resolves a playable cached file URL for a track using a `StreamSelectionPlan`.
    public func cachedFileURL(
        for track: JellyfinTrack,
        scope: AccountScope,
        plan: StreamSelectionPlan,
        policy: StreamCacheReusePolicy = .qualityAware
    ) -> URL? {
        let variant = StreamCacheVariant.from(plan: plan, track: track)
        return cachedFileURL(
            forTrackID: track.id,
            mediaSourceID: track.mediaSourceID,
            scope: scope,
            variant: variant,
            directPlayEligibleAtMaximum: plan.directPlayEligibleAtMaximum,
            policy: policy
        )
    }

    /// Resolves a playable cached file URL for a track and prepared `AudioStreamRequest`.
    public func cachedFileURL(
        for request: AudioStreamRequest,
        track: JellyfinTrack,
        scope: AccountScope,
        policy: StreamCacheReusePolicy = .qualityAware
    ) -> URL? {
        let variant = StreamCacheVariant.from(request: request)
        return cachedFileURL(
            forTrackID: track.id,
            mediaSourceID: track.mediaSourceID,
            scope: scope,
            variant: variant,
            directPlayEligibleAtMaximum: request.directPlayEligibleAtMaximum || variant.delivery == .directStream,
            policy: policy
        )
    }

    /// Resolves a playable cached file URL for explicit track/variant criteria and updates LRU access time.
    public func cachedFileURL(
        forTrackID trackID: String,
        mediaSourceID: String? = nil,
        scope: AccountScope,
        variant: StreamCacheVariant,
        directPlayEligibleAtMaximum: Bool = true,
        policy: StreamCacheReusePolicy = .qualityAware
    ) -> URL? {
        guard let entry = cachedEntry(
            forTrackID: trackID,
            mediaSourceID: mediaSourceID,
            scope: scope,
            variant: variant,
            directPlayEligibleAtMaximum: directPlayEligibleAtMaximum,
            policy: policy
        ) else {
            return nil
        }
        return fileURL(forFilename: entry.filename, storageKey: cacheKey(scope))
    }

    /// Resolves the best eligible cached entry for a track and touches its LRU timestamp.
    public func cachedEntry(
        forTrackID trackID: String,
        mediaSourceID: String? = nil,
        scope: AccountScope,
        variant: StreamCacheVariant,
        directPlayEligibleAtMaximum: Bool = true,
        policy: StreamCacheReusePolicy = .qualityAware
    ) -> StreamCacheEntry? {
        let normalizedTrack = trackID.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !normalizedTrack.isEmpty else { return nil }
        let normalizedSource = mediaSourceID?.trimmingCharacters(in: .whitespacesAndNewlines)

        let storageKey = cacheKey(scope)
        var index = loadIndex(forStorageKey: storageKey)
        var indexModified = pruneMissingFiles(in: &index, storageKey: storageKey)

        let candidates = index.entries.values.filter { entry in
            guard entry.trackID == normalizedTrack else { return false }
            if let normalizedSource, !normalizedSource.isEmpty,
               let entrySource = entry.mediaSourceID, !entrySource.isEmpty {
                return entrySource == normalizedSource
            }
            return true
        }

        let selected = selectBestMatch(
            from: candidates,
            requested: variant,
            directPlayEligibleAtMaximum: directPlayEligibleAtMaximum,
            policy: policy
        )

        guard var matched = selected else {
            if indexModified {
                try? persistIndex(index, forStorageKey: storageKey)
            }
            return nil
        }

        // Verify file still exists on disk with expected byte count.
        let path = fileURL(forFilename: matched.filename, storageKey: storageKey)
        guard let size = fileByteSize(at: path), size == matched.byteCount, size > 0 else {
            index.entries.removeValue(forKey: matched.id)
            try? FileManager.default.removeItem(at: path)
            try? persistIndex(index, forStorageKey: storageKey)
            return nil
        }

        matched.lastAccessedAt = Date()
        index.entries[matched.id] = matched
        indexModified = true
        if indexModified {
            try? persistIndex(index, forStorageKey: storageKey)
        }
        return matched
    }

    // MARK: - Clear, Purge & Reconciliation

    /// Clears only this account's stream cache without deleting explicit downloads or artwork.
    public func clear(scope: AccountScope) throws {
        try clearStorageKey(cacheKey(scope))
    }

    /// Sign-out purge removing all stream cache files and invalidating in-flight tees for `scope`.
    public func purge(scope: AccountScope) throws {
        try clearStorageKey(cacheKey(scope))
    }

    /// Removes all cached streams across every account scope under `rootDirectory`.
    public func clearAll() throws {
        for key in scopeGenerations.keys {
            scopeGenerations[key, default: 0] &+= 1
        }
        for key in loadedIndices.keys {
            scopeGenerations[key, default: 0] &+= 1
        }
        loadedIndices.removeAll()
        let accountsDir = rootDirectory.appendingPathComponent("accounts", isDirectory: true)
        if FileManager.default.fileExists(atPath: accountsDir.path) {
            try FileManager.default.removeItem(at: accountsDir)
        }
    }

    public func removeEntry(id: String, scope: AccountScope) throws {
        let storageKey = cacheKey(scope)
        var index = loadIndex(forStorageKey: storageKey)
        if let removed = index.entries.removeValue(forKey: id) {
            let url = fileURL(forFilename: removed.filename, storageKey: storageKey)
            if FileManager.default.fileExists(atPath: url.path) {
                try? FileManager.default.removeItem(at: url)
            }
            try persistIndex(index, forStorageKey: storageKey)
        }
    }

    /// Deletes any orphaned staging `.part` files left behind by interrupted runs or crashes.
    public func reconcileStagingFiles() {
        let accountsDir = rootDirectory.appendingPathComponent("accounts", isDirectory: true)
        guard let scopeDirs = try? FileManager.default.contentsOfDirectory(
            at: accountsDir,
            includingPropertiesForKeys: nil
        ) else {
            return
        }
        for scopeDir in scopeDirs {
            let stagingDir = scopeDir.appendingPathComponent("staging", isDirectory: true)
            guard let items = try? FileManager.default.contentsOfDirectory(
                at: stagingDir,
                includingPropertiesForKeys: nil
            ) else {
                continue
            }
            for item in items where !activeStaging.withLock({ $0.contains(item.lastPathComponent) }) {
                try? FileManager.default.removeItem(at: item)
            }
        }
    }

    // MARK: - Internal Staging & Atomic Publish (Used by StreamCachingHTTPTransport)

    func currentGeneration(for scope: AccountScope) -> UInt64 {
        // A default subscript read alone would leave first-time scopes invisible to clearAll.
        let key = cacheKey(scope)
        if scopeGenerations[key] == nil { scopeGenerations[key] = 0 }
        return scopeGenerations[key, default: 0]
    }

    func beginStaging(
        for descriptor: StreamCacheRequestDescriptor,
        contentType: String?,
        responseURL: URL?,
        expectedGeneration: UInt64? = nil
    ) throws -> StagingTicket? {
        guard configuration.maxBytes > 0, configuration.maxEntryBytes > 0 else {
            return nil
        }

        let storageKey = cacheKey(descriptor.scope)
        let generation = currentGeneration(for: descriptor.scope)
        if let expectedGeneration, generation != expectedGeneration { return nil }
        let stagingDir = stagingDirectory(forStorageKey: storageKey)
        try FileManager.default.createDirectory(at: stagingDir, withIntermediateDirectories: true)

        let ext = StreamCacheFileExtension.resolve(
            contentType: contentType,
            container: descriptor.preferredFileExtension ?? descriptor.variant.container,
            codec: descriptor.variant.codec,
            url: responseURL
        )
        let stagingURL = stagingDir.appendingPathComponent("\(UUID().uuidString).\(ext)", isDirectory: false)
        guard FileManager.default.createFile(atPath: stagingURL.path, contents: nil) else {
            return nil
        }

        activeStaging.withLock { _ = $0.insert(stagingURL.lastPathComponent) }
        return StagingTicket(
            scope: descriptor.scope,
            generation: generation,
            stagingURL: stagingURL,
            fileExtension: ext,
            maxEntryBytes: configuration.maxEntryBytes
        )
    }

    @concurrent
    private static func validate(_ context: StreamCacheValidationContext, using validator: any StreamCacheFileValidator) async -> Bool {
        validator.validate(context)
    }

    @discardableResult
    func commitStaging(
        ticket: StagingTicket,
        descriptor: StreamCacheRequestDescriptor,
        bytesWritten: Int64,
        httpContentLength: Int64?
    ) async -> StreamCacheEntry? {
        defer { discardStaging(ticket: ticket) }

        let storageKey = cacheKey(ticket.scope)
        // Refuse to publish if the scope was cleared or purged while streaming.
        guard scopeGenerations[storageKey, default: 0] == ticket.generation else {
            return nil
        }
        guard bytesWritten > 0,
              bytesWritten <= configuration.maxEntryBytes,
              bytesWritten <= configuration.maxBytes else {
            return nil
        }
        guard let onDiskSize = fileByteSize(at: ticket.stagingURL), onDiskSize == bytesWritten else {
            return nil
        }

        let validationContext = StreamCacheValidationContext(
            descriptor: descriptor,
            stagingURL: ticket.stagingURL,
            bytesWritten: bytesWritten,
            httpContentLength: httpContentLength
        )
        guard await Self.validate(validationContext, using: validator),
              !Task.isCancelled,
              scopeGenerations[storageKey, default: 0] == ticket.generation,
              bytesWritten <= configuration.maxEntryBytes,
              bytesWritten <= configuration.maxBytes else { return nil }

        // Reconcile before publishing, so this new file cannot be mistaken for an orphan.
        var index = loadIndex(forStorageKey: storageKey)
        guard loadedIndices[storageKey] != nil else { return nil }
        let filesDir = filesDirectory(forStorageKey: storageKey)
        do {
            try FileManager.default.createDirectory(at: filesDir, withIntermediateDirectories: true)
        } catch {
            return nil
        }

        let entryID = descriptor.entryID
        let filename = "\(entryID).\(ticket.fileExtension)"
        let destinationURL = filesDir.appendingPathComponent(filename, isDirectory: false)

        do {
            if FileManager.default.fileExists(atPath: destinationURL.path) {
                _ = try FileManager.default.replaceItemAt(destinationURL, withItemAt: ticket.stagingURL)
            } else {
                try FileManager.default.moveItem(at: ticket.stagingURL, to: destinationURL)
            }
        } catch {
            return nil
        }

        // If a previous entry with the same ID had a different extension, remove the old file.
        if let previous = index.entries[entryID], previous.filename != filename {
            let previousURL = fileURL(forFilename: previous.filename, storageKey: storageKey)
            try? FileManager.default.removeItem(at: previousURL)
        }

        let now = Date()
        let entry = StreamCacheEntry(
            id: entryID,
            trackID: descriptor.trackID,
            mediaSourceID: descriptor.mediaSourceID,
            variant: descriptor.variant,
            filename: filename,
            byteCount: bytesWritten,
            expectedContentLength: httpContentLength ?? descriptor.expectedContentLength,
            expectedDuration: descriptor.expectedDuration,
            createdAt: now,
            lastAccessedAt: now
        )
        index.entries[entryID] = entry
        pruneMissingFiles(in: &index, storageKey: storageKey)
        evictIfNeeded(in: &index, storageKey: storageKey, protectingID: entryID)
        do {
            try persistIndex(index, forStorageKey: storageKey)
            return entry
        } catch {
            try? FileManager.default.removeItem(at: destinationURL)
            loadedIndices.removeValue(forKey: storageKey)
            return nil
        }
    }

    nonisolated func discardStaging(ticket: StagingTicket) {
        activeStaging.withLock { _ = $0.remove(ticket.stagingURL.lastPathComponent) }
        if FileManager.default.fileExists(atPath: ticket.stagingURL.path) {
            try? FileManager.default.removeItem(at: ticket.stagingURL)
        }
    }

    /// Direct file import helper useful for deterministic unit tests and pre-validated fixtures.
    @discardableResult
    public func storeValidatedFile(
        from sourceURL: URL,
        descriptor: StreamCacheRequestDescriptor,
        httpContentLength: Int64? = nil
    ) async throws -> StreamCacheEntry? {
        guard let size = fileByteSize(at: sourceURL), size > 0 else { return nil }
        guard let ticket = try beginStaging(
            for: descriptor,
            contentType: nil,
            responseURL: sourceURL
        ) else {
            return nil
        }
        do {
            try FileManager.default.removeItem(at: ticket.stagingURL)
            try FileManager.default.copyItem(at: sourceURL, to: ticket.stagingURL)
        } catch {
            discardStaging(ticket: ticket)
            throw error
        }
        return await commitStaging(
            ticket: ticket,
            descriptor: descriptor,
            bytesWritten: size,
            httpContentLength: httpContentLength
        )
    }

    // MARK: - Private Matching & Persistence

    private func selectBestMatch(
        from candidates: [StreamCacheEntry],
        requested: StreamCacheVariant,
        directPlayEligibleAtMaximum: Bool,
        policy: StreamCacheReusePolicy
    ) -> StreamCacheEntry? {
        guard !candidates.isEmpty else { return nil }

        // 1. Exact canonical variant match always wins.
        if let exact = candidates.first(where: { $0.variant.canonicalKey == requested.canonicalKey }) {
            return exact
        }

        if policy == .exactVariant {
            return nil
        }

        let requiredChannels = requested.channels ?? 2

        // 2. Quality-aware reuse.
        switch requested.delivery {
        case .directStream:
            // Only another direct stream satisfies a direct-play request online.
            if let direct = candidates
                .filter({ $0.variant.delivery == .directStream && channelsCompatible(cached: $0.variant.channels, required: requiredChannels) })
                .sorted(by: { $0.lastAccessedAt > $1.lastAccessedAt })
                .first {
                return direct
            }

        case .transcoded:
            // If direct original is already cached on disk and eligible for direct play on this device,
            // reusing it costs zero network data and provides lossless/original quality.
            if directPlayEligibleAtMaximum,
               let direct = candidates
                .filter({ $0.variant.delivery == .directStream && channelsCompatible(cached: $0.variant.channels, required: requiredChannels) })
                .sorted(by: { $0.lastAccessedAt > $1.lastAccessedAt })
                .first {
                return direct
            }

            // Otherwise, reuse a cached transcode that meets or exceeds the requested bitrate
            // with compatible channel count (never downgrade quality).
            let requestedBitrate = requested.maxBitrate ?? requested.quality?.targetTranscodeBitrate ?? 0
            let qualifyingTranscodes = candidates.filter { entry in
                // Only substitute between the app's supported transcode codecs.
                guard entry.variant.delivery == .transcoded,
                      let codec = entry.variant.codec, TranscodeAudioCodec(rawValue: codec) != nil,
                      let requestedCodec = requested.codec, TranscodeAudioCodec(rawValue: requestedCodec) != nil
                else { return false }
                guard channelsCompatible(cached: entry.variant.channels, required: requiredChannels) else {
                    return false
                }
                let cachedBitrate = entry.variant.maxBitrate ?? entry.variant.quality?.targetTranscodeBitrate ?? 0
                return cachedBitrate >= requestedBitrate && cachedBitrate > 0
            }
            if let bestTranscode = qualifyingTranscodes.sorted(by: { lhs, rhs in
                if lhs.variant.qualityRank != rhs.variant.qualityRank {
                    return lhs.variant.qualityRank > rhs.variant.qualityRank
                }
                return lhs.lastAccessedAt > rhs.lastAccessedAt
            }).first {
                return bestTranscode
            }
        }

        // 3. Offline fallback: return the highest-quality cached copy available for this track.
        if policy == .offlineBestAvailable {
            return candidates.sorted { lhs, rhs in
                if lhs.variant.qualityRank != rhs.variant.qualityRank {
                    return lhs.variant.qualityRank > rhs.variant.qualityRank
                }
                return lhs.lastAccessedAt > rhs.lastAccessedAt
            }.first
        }

        return nil
    }

    private func channelsCompatible(cached: Int?, required: Int) -> Bool {
        guard required > 2 else { return true }
        guard let cached else { return true }
        return cached >= required
    }

    private func clearStorageKey(_ storageKey: String) throws {
        scopeGenerations[storageKey, default: 0] &+= 1
        loadedIndices.removeValue(forKey: storageKey)
        try directories.purge(storageKey, root: rootDirectory)
    }

    private func scopeDirectory(forStorageKey storageKey: String) -> URL {
        rootDirectory
            .appendingPathComponent("accounts", isDirectory: true)
            .appendingPathComponent(storageKey, isDirectory: true)
    }

    private func filesDirectory(forStorageKey storageKey: String) -> URL {
        scopeDirectory(forStorageKey: storageKey).appendingPathComponent("files", isDirectory: true)
    }

    private func stagingDirectory(forStorageKey storageKey: String) -> URL {
        scopeDirectory(forStorageKey: storageKey).appendingPathComponent("staging", isDirectory: true)
    }

    private func indexFileURL(forStorageKey storageKey: String) -> URL {
        scopeDirectory(forStorageKey: storageKey).appendingPathComponent("index.json", isDirectory: false)
    }

    private func fileURL(forFilename filename: String, storageKey: String) -> URL {
        filesDirectory(forStorageKey: storageKey).appendingPathComponent(filename, isDirectory: false)
    }

    private func loadIndex(forStorageKey storageKey: String) -> ScopeIndex {
        if let cached = loadedIndices[storageKey] {
            return cached
        }
        let url = indexFileURL(forStorageKey: storageKey)
        let index: ScopeIndex
        do {
            let data = try Data(contentsOf: url)
            // These are reproducible streams, isolated from explicit downloads.
            index = (try? JSONDecoder().decode(ScopeIndex.self, from: data)) ?? ScopeIndex()
        } catch CocoaError.fileReadNoSuchFile {
            index = ScopeIndex()
        } catch {
            // A locked or temporarily inaccessible index must never authorize cleanup.
            return ScopeIndex()
        }
        let retained = Set(index.entries.values.map(\.filename))
        let files = filesDirectory(forStorageKey: storageKey)
        if let urls = try? FileManager.default.contentsOfDirectory(at: files, includingPropertiesForKeys: [.isRegularFileKey]) {
            for file in urls where !retained.contains(file.lastPathComponent) {
                guard (try? file.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true else { continue }
                try? FileManager.default.removeItem(at: file)
            }
        }
        loadedIndices[storageKey] = index
        return index
    }

    private func persistIndex(_ index: ScopeIndex, forStorageKey storageKey: String) throws {
        guard loadedIndices[storageKey] != nil else { throw CocoaError(.fileReadUnknown) }
        let dir = scopeDirectory(forStorageKey: storageKey)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        let data = try encoder.encode(index)
        try data.write(to: indexFileURL(forStorageKey: storageKey), options: [.atomic])
        loadedIndices[storageKey] = index
    }

    @discardableResult
    private func pruneMissingFiles(in index: inout ScopeIndex, storageKey: String) -> Bool {
        var changed = false
        for (id, entry) in index.entries {
            let path = fileURL(forFilename: entry.filename, storageKey: storageKey)
            guard let size = fileByteSize(at: path), size == entry.byteCount, size > 0 else {
                index.entries.removeValue(forKey: id)
                try? FileManager.default.removeItem(at: path)
                changed = true
                continue
            }
        }
        return changed
    }

    private func evictIfNeeded(
        in index: inout ScopeIndex,
        storageKey: String,
        protectingID: String? = nil
    ) {
        var total = index.entries.values.reduce(Int64(0)) { $0 + $1.byteCount }
        guard total > configuration.maxBytes else { return }

        let ordered = index.entries.values.sorted { lhs, rhs in
            if lhs.lastAccessedAt != rhs.lastAccessedAt {
                return lhs.lastAccessedAt < rhs.lastAccessedAt
            }
            if lhs.createdAt != rhs.createdAt {
                return lhs.createdAt < rhs.createdAt
            }
            return lhs.id < rhs.id
        }

        for entry in ordered where total > configuration.maxBytes {
            if entry.id == protectingID { continue }
            index.entries.removeValue(forKey: entry.id)
            let url = fileURL(forFilename: entry.filename, storageKey: storageKey)
            try? FileManager.default.removeItem(at: url)
            total -= entry.byteCount
        }
    }

    private func fileByteSize(at url: URL) -> Int64? {
        guard let values = try? url.resourceValues(forKeys: [.fileSizeKey, .isRegularFileKey]),
              values.isRegularFile == true,
              let size = values.fileSize else {
            return nil
        }
        return Int64(size)
    }
}
