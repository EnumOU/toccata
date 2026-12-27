import CryptoKit
import Foundation
#if canImport(ImageIO)
import ImageIO
#endif

/// Artwork category persisted for offline browsing and Now Playing presentation.
public enum OfflineArtworkKind: String, Codable, Hashable, Sendable {
    case album
    case artist
}

/// Persisted metadata for one cached artwork file on disk.
/// Intentionally stores no server URLs, hostnames, headers, or credentials.
public struct OfflineArtworkEntry: Identifiable, Codable, Hashable, Sendable {
    public let id: String
    public let itemID: String
    public let kind: OfflineArtworkKind
    public let imageTag: String?
    public let pixelSize: Int
    public let filename: String
    public let byteCount: Int64
    public let updatedAt: Date

    public init(
        id: String,
        itemID: String,
        kind: OfflineArtworkKind,
        imageTag: String?,
        pixelSize: Int,
        filename: String,
        byteCount: Int64,
        updatedAt: Date = Date()
    ) {
        self.id = id
        self.itemID = itemID
        self.kind = kind
        self.imageTag = imageTag
        self.pixelSize = pixelSize
        self.filename = filename
        self.byteCount = byteCount
        self.updatedAt = updatedAt
    }

    public static func makeID(itemID: String, pixelSize: Int) -> String {
        let material = "\(itemID)\u{0000}\(pixelSize)"
        let digest = SHA256.hash(data: Data(material.utf8))
        return digest.map { String(format: "%02x", $0) }.joined()
    }
}

/// Result of looking up persisted artwork on disk for an item and expected tag.
public enum OfflineArtworkLookupResult: Equatable, Sendable {
    case hit(data: Data, entry: OfflineArtworkEntry)
    case staleTag(previousData: Data, entry: OfflineArtworkEntry)
    case miss
}

/// Summary statistics for an account's durable offline artwork store.
public struct OfflineArtworkStats: Equatable, Hashable, Sendable {
    public let scope: AccountScope
    public let entryCount: Int
    public let uniqueItemCount: Int
    public let totalBytes: Int64

    public init(
        scope: AccountScope,
        entryCount: Int,
        uniqueItemCount: Int,
        totalBytes: Int64
    ) {
        self.scope = scope
        self.entryCount = entryCount
        self.uniqueItemCount = uniqueItemCount
        self.totalBytes = totalBytes
    }
}

/// Target describing an album or artist artwork asset to warm or refresh for offline use.
public struct OfflineArtworkTarget: Hashable, Sendable {
    public let kind: OfflineArtworkKind
    public let itemID: String
    public let imageTag: String?
    public let fallbackItemID: String?
    public let pixelSize: Int

    public init(
        kind: OfflineArtworkKind,
        itemID: String,
        imageTag: String? = nil,
        fallbackItemID: String? = nil,
        pixelSize: Int? = nil
    ) {
        self.kind = kind
        self.itemID = Self.stripJellyfinPrefix(itemID)
        let trimmedTag = imageTag?.trimmingCharacters(in: .whitespacesAndNewlines)
        self.imageTag = (trimmedTag?.isEmpty == false) ? trimmedTag : nil
        let trimmedFallback = fallbackItemID.map(Self.stripJellyfinPrefix)
        self.fallbackItemID = (trimmedFallback?.isEmpty == false && trimmedFallback != self.itemID) ? trimmedFallback : nil
        let defaultSize = (kind == .artist) ? 360 : 600
        self.pixelSize = Self.normalizedBucketSize(pixelSize ?? defaultSize)
    }

    public static func stripJellyfinPrefix(_ raw: String) -> String {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.hasPrefix("jf:") {
            return String(trimmed.dropFirst(3)).trimmingCharacters(in: .whitespacesAndNewlines)
        }
        return trimmed
    }

    public static func normalizedBucketSize(_ requested: Int) -> Int {
        requested <= 256 ? 240 : 600
    }

    @concurrent public static func downloadedTargets(
        _ ids: Set<Song.ID>, in library: Library, metadata: BrowseMetadataSnapshot
    ) async -> [OfflineArtworkTarget] {
        targets(forDownloadedSongIDs: ids, in: library, metadata: metadata)
    }

    /// Collects deduplicated album and artist artwork targets for all downloaded songs
    /// so album covers and artist portraits remain available offline.
    public static func targets(
        forDownloadedSongIDs downloadedSongIDs: Set<Song.ID>,
        in library: Library,
        metadata: BrowseMetadataSnapshot,
        albumPixelSize: Int = 600,
        artistPixelSize: Int = 600
    ) -> [OfflineArtworkTarget] {
        guard !downloadedSongIDs.isEmpty else { return [] }
        let offline = OfflineLibraryEngine.snapshot(
            from: library,
            downloadedSongIDs: downloadedSongIDs,
            metadata: metadata
        )
        return targets(
            for: offline.library,
            metadata: metadata,
            albumPixelSize: albumPixelSize,
            artistPixelSize: artistPixelSize
        )
    }

    /// Collects deduplicated album and artist artwork targets for a library snapshot.
    public static func targets(
        for library: Library,
        metadata: BrowseMetadataSnapshot,
        albumPixelSize: Int = 600,
        artistPixelSize: Int = 600
    ) -> [OfflineArtworkTarget] {
        var results: [OfflineArtworkTarget] = []
        var seenAlbumIDs = Set<String>()
        var seenArtistIDs = Set<String>()

        for album in library.albums {
            let albumItemID = stripJellyfinPrefix(album.id)
            if album.id.hasPrefix("jf:"), !albumItemID.isEmpty, seenAlbumIDs.insert(albumItemID).inserted {
                let syncedAlbum = metadata.syncedAlbum(for: album)
                let fallbackTrackID = album.tracks.first?.jellyfinID
                results.append(
                    OfflineArtworkTarget(
                        kind: .album,
                        itemID: albumItemID,
                        imageTag: syncedAlbum?.primaryImageTag,
                        fallbackItemID: fallbackTrackID,
                        pixelSize: albumPixelSize
                    )
                )
            }

            // Collect both album artist and individual track artists.
            var artistNames: [String] = [album.artist]
            for song in album.songs {
                artistNames.append(song.artist)
            }
            for artistName in artistNames {
                if let syncedArtist = metadata.syncedArtist(named: artistName),
                   !syncedArtist.id.isEmpty,
                   seenArtistIDs.insert(syncedArtist.id).inserted {
                    let leadAlbumItemID = album.id.hasPrefix("jf:") ? albumItemID : album.tracks.first?.jellyfinID
                    results.append(
                        OfflineArtworkTarget(
                            kind: .artist,
                            itemID: syncedArtist.id,
                            imageTag: syncedArtist.primaryImageTag,
                            fallbackItemID: leadAlbumItemID,
                            pixelSize: artistPixelSize
                        )
                    )
                }
            }
        }

        return results
    }
}

/// Summary returned by a batch artwork warm or tag-refresh pass.
public struct OfflineArtworkWarmReport: Equatable, Hashable, Sendable {
    public let fetched: Int
    public let refreshedChangedTags: Int
    public let skippedUpToDate: Int
    public let failed: Int
    public let updatedItemIDs: Set<String>

    public static let empty = OfflineArtworkWarmReport(
        fetched: 0,
        refreshedChangedTags: 0,
        skippedUpToDate: 0,
        failed: 0,
        updatedItemIDs: []
    )

    public init(
        fetched: Int,
        refreshedChangedTags: Int,
        skippedUpToDate: Int,
        failed: Int,
        updatedItemIDs: Set<String>
    ) {
        self.fetched = fetched
        self.refreshedChangedTags = refreshedChangedTags
        self.skippedUpToDate = skippedUpToDate
        self.failed = failed
        self.updatedItemIDs = updatedItemIDs
    }

    public var didUpdateAny: Bool { !updatedItemIDs.isEmpty }
}

/// Builds authenticated Jellyfin Primary image requests without placing tokens in query strings.
public enum OfflineArtworkRequestBuilder: Sendable {
    public static func makePrimaryImageRequest(
        itemID: String,
        session: JellyfinSession,
        client: JellyfinClient,
        maxPixelSize: Int = 600,
        imageTag: String? = nil
    ) throws -> URLRequest {
        let cleanedID = OfflineArtworkTarget.stripJellyfinPrefix(itemID)
        guard !cleanedID.isEmpty,
              !cleanedID.contains("/"),
              !cleanedID.contains("\\"),
              !cleanedID.contains("?"),
              !cleanedID.contains("#"),
              !cleanedID.contains(".."),
              cleanedID.rangeOfCharacter(from: .whitespacesAndNewlines) == nil,
              let encodedItemID = cleanedID.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed),
              !encodedItemID.isEmpty
        else {
            throw JellyfinClientError.invalidResponse("Invalid artwork item identifier.")
        }

        let clampedSize = min(max(maxPixelSize, 64), 1024)
        var queryItems: [URLQueryItem] = [
            URLQueryItem(name: "fillWidth", value: String(clampedSize)),
            URLQueryItem(name: "fillHeight", value: String(clampedSize)),
            URLQueryItem(name: "quality", value: "90")
        ]
        if let tag = imageTag?.trimmingCharacters(in: .whitespacesAndNewlines), !tag.isEmpty {
            queryItems.append(URLQueryItem(name: "tag", value: tag))
        }

        let url = try session.serverAddress.endpointURL(
            path: "/Items/\(encodedItemID)/Images/Primary",
            queryItems: queryItems
        )

        var request = URLRequest(url: url)
        request.httpMethod = "GET"
        request.cachePolicy = .reloadIgnoringLocalCacheData
        request.setValue("image/*", forHTTPHeaderField: "Accept")
        for (header, value) in client.authHeaders(for: session) {
            request.setValue(value, forHTTPHeaderField: header)
        }
        return request
    }
}

/// Validates image bytes before writing them durably to disk.
public protocol OfflineArtworkValidator: Sendable {
    func isValidImageData(_ data: Data) -> Bool
}

/// Default ImageIO-backed artwork validator rejecting empty, HTML, or corrupted payloads.
public struct ImageIOArtworkValidator: OfflineArtworkValidator, Sendable {
    public init() {}

    public func isValidImageData(_ data: Data) -> Bool {
        guard !data.isEmpty else { return false }
        #if canImport(ImageIO)
        guard let source = CGImageSourceCreateWithData(data as CFData, nil),
              CGImageSourceGetCount(source) > 0,
              CGImageSourceCreateImageAtIndex(source, 0, nil) != nil else {
            return false
        }
        return true
        #else
        return data.count >= 8
        #endif
    }
}

/// Durable, account-scoped on-disk store for album and artist artwork.
///
/// Guarantees:
/// - Persists under Application Support (`OfflineArtwork`), separate from `StreamCacheStore`,
///   so clearing the stream cache never deletes album or artist artwork.
/// - Survives app restarts and serves cached images when `session == nil` using an explicit `AccountScope`.
/// - Tracks Jellyfin `primaryImageTag` values: changed tags trigger refresh when online and
///   atomically replace + delete outdated files on disk.
/// - Purging an account scope on sign-out removes all persisted images and invalidates in-flight writes.
/// - Never persists URLs, hostnames, headers, tokens, or raw server/user IDs on disk.
public actor OfflineArtworkStore {
    private struct ScopeIndex: Codable, Sendable {
        var version: Int = 1
        var revision: UUID?
        var entries: [String: OfflineArtworkEntry] = [:]

        func buckets(for itemID: String) -> [OfflineArtworkEntry] {
            [240, 600].compactMap { entries[OfflineArtworkEntry.makeID(itemID: itemID, pixelSize: $0)] }
        }
    }

    public struct TaggedRequest: Sendable {
        fileprivate let itemID: String
        fileprivate let tag: String
        fileprivate let id: UUID
    }

    private var taggedRequests: [String: [String: TaggedRequest]] = [:]

    /// Registers the latest requested tag per item, shared across image sizes.
    public func beginTaggedRequest(itemID: String, imageTag: String?, scope: AccountScope) -> TaggedRequest? {
        guard !Task.isCancelled,
              let tag = imageTag?.trimmingCharacters(in: .whitespacesAndNewlines),
              !tag.isEmpty else { return nil }
        let itemID = OfflineArtworkTarget.stripJellyfinPrefix(itemID)
        let key = cacheKey(scope)
        if let existing = taggedRequests[key]?[itemID], existing.tag == tag { return existing }
        let request = TaggedRequest(itemID: itemID, tag: tag, id: UUID())
        taggedRequests[key, default: [:]][itemID] = request
        return request
    }

    private var directories = OfflineCacheDirectories()

    private func cacheKey(_ scope: AccountScope) -> String {
        directories.key(for: scope, root: rootDirectory)
    }

    public let rootDirectory: URL
    private let validator: any OfflineArtworkValidator
    private var loadedIndices: [String: ScopeIndex] = [:]
    private var recentEntries: [String: ScopeIndex] = [:]
    private var missingUntil: [String: [OfflineArtworkTarget: Date]] = [:]
    private var downloadedIDs: [String: Set<String>] = [:]
    private var browsedBytes: [String: Int64] = [:]
    private var excludedFromBackup = false
    private let browseLimit: Int64
    private var scopeGenerations: [String: UInt64] = [:]

    public static func defaultRootDirectory() -> URL {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? FileManager.default.temporaryDirectory
        return base
            .appendingPathComponent("Toccata", isDirectory: true)
            .appendingPathComponent("OfflineArtwork", isDirectory: true)
    }

    public init(
        rootDirectory: URL = OfflineArtworkStore.defaultRootDirectory(),
        validator: any OfflineArtworkValidator = ImageIOArtworkValidator(),
        browseLimit: Int64 = 512 * 1024 * 1024
    ) {
        let reads = DispatchQueue(label: "Toccata.OfflineArtworkStore.reads", qos: .userInitiated)
        self.init(rootDirectory: rootDirectory, validator: validator, browseLimit: browseLimit) { url in
            await withCheckedContinuation { continuation in
                reads.async {
                    continuation.resume(returning: try? Data(contentsOf: url))
                }
            }
        }
    }

    private let readImage: @Sendable (URL) async -> Data?

    init(
        rootDirectory: URL,
        validator: any OfflineArtworkValidator,
        browseLimit: Int64,
        readImage: @escaping @Sendable (URL) async -> Data?
    ) {
        self.readImage = readImage
        self.rootDirectory = rootDirectory
        self.validator = validator
        self.browseLimit = max(0, browseLimit)
    }

    // MARK: - Lookup (Works Online and Offline with session == nil)

    /// Looks up cached artwork bytes on disk for `itemID` under `scope`.
    ///
    /// - Parameters:
    ///   - itemID: Raw Jellyfin item ID (or `"jf:<id>"`, normalized automatically).
    ///   - scope: Account scope identifying the isolated store directory.
    ///   - expectedTag: Current Jellyfin `primaryImageTag` if known; `nil` matches any cached tag.
    ///   - preferredPixelSize: Desired size bucket; larger cached sizes satisfy smaller requests offline.
    ///   - allowStaleTag: When `true` (for example when offline with `session == nil`), returns
    ///     `.staleTag` if only an older-tag copy exists on disk so the UI can still display artwork.
    public func lookup(
        itemID: String,
        scope: AccountScope,
        expectedTag: String? = nil,
        preferredPixelSize: Int = 600,
        allowStaleTag: Bool = false
    ) async -> OfflineArtworkLookupResult {
        let normalizedID = OfflineArtworkTarget.stripJellyfinPrefix(itemID)
        guard !normalizedID.isEmpty else { return .miss }

        let normalizedExpectedTag: String? = {
            guard let trimmed = expectedTag?.trimmingCharacters(in: .whitespacesAndNewlines),
                  !trimmed.isEmpty else {
                return nil
            }
            return trimmed
        }()

        let storageKey = cacheKey(scope)
        let generation = currentGeneration(for: scope)
        var candidates = loadIndex(forStorageKey: storageKey).buckets(for: normalizedID)
        while !candidates.isEmpty {
            let matching = candidates.filter { normalizedExpectedTag == nil || $0.imageTag == normalizedExpectedTag }
            guard !Task.isCancelled,
                  let best = selectBestSize(from: matching.isEmpty ? candidates : matching,
                                            preferredPixelSize: preferredPixelSize) else { return .miss }
            candidates.removeAll { $0.id == best.id }

            let url = imageFileURL(forFilename: best.filename, storageKey: storageKey)
            let data = await readImage(url)
            // Sign-out, eviction or a replacement may have occurred while reading.
            // Never write a pre-read snapshot back over unrelated new entries.
            guard !Task.isCancelled, scopeGenerations[storageKey] == generation,
                  var current = loadedIndices[storageKey], current.entries[best.id] == best else { return .miss }
            guard let data, !data.isEmpty else {
                current.entries.removeValue(forKey: best.id)
                try? persistIndex(current, forStorageKey: storageKey)
                continue
            }
            if matching.isEmpty, allowStaleTag || normalizedExpectedTag != nil {
                return .staleTag(previousData: data, entry: best)
            }
            return .hit(data: data, entry: best)
        }

        return .miss
    }

    /// Convenience helper returning raw image data directly for offline rendering when `session == nil`.
    public func cachedImageDataOffline(
        itemID: String,
        fallbackItemID: String? = nil,
        scope: AccountScope,
        expectedTag: String? = nil,
        preferredPixelSize: Int = 600
    ) async -> Data? {
        switch await lookup(
            itemID: itemID,
            scope: scope,
            expectedTag: expectedTag,
            preferredPixelSize: preferredPixelSize,
            allowStaleTag: true
        ) {
        case let .hit(data, _), let .staleTag(data, _):
            return data
        case .miss:
            break
        }

        if let fallbackItemID {
            switch await lookup(
                itemID: fallbackItemID,
                scope: scope,
                expectedTag: nil,
                preferredPixelSize: preferredPixelSize,
                allowStaleTag: true
            ) {
            case let .hit(data, _), let .staleTag(data, _):
                return data
            case .miss:
                break
            }
        }

        return nil
    }

    // MARK: - Persistence & Tag Replacement

    /// Atomically persists validated image data for `(itemID, pixelSize)` under `scope`.
    /// When `imageTag` differs from previously stored entries for `itemID`, all older-tag
    /// files and index entries for `itemID` are deleted so stale covers never linger.
    @discardableResult
    public func store(
        imageData: Data,
        itemID: String,
        kind: OfflineArtworkKind,
        imageTag: String?,
        pixelSize: Int,
        scope: AccountScope,
        expectedGeneration: UInt64? = nil,
        taggedRequest: TaggedRequest? = nil
    ) throws -> OfflineArtworkEntry? {
        let storageKey = cacheKey(scope)
        if let expectedGeneration, scopeGenerations[storageKey, default: 0] != expectedGeneration {
            return nil
        }
        guard !Task.isCancelled else { return nil }
        if let taggedRequest, taggedRequests[storageKey]?[taggedRequest.itemID]?.id != taggedRequest.id {
            return nil
        }
        let normalizedID = OfflineArtworkTarget.stripJellyfinPrefix(itemID)
        guard !normalizedID.isEmpty else { return nil }
        guard validator.isValidImageData(imageData) else { return nil }

        let normalizedTag: String? = {
            guard let trimmed = imageTag?.trimmingCharacters(in: .whitespacesAndNewlines),
                  !trimmed.isEmpty else {
                return nil
            }
            return trimmed
        }()

        let bucketSize = OfflineArtworkTarget.normalizedBucketSize(pixelSize)
        let entryID = OfflineArtworkEntry.makeID(itemID: normalizedID, pixelSize: bucketSize)
        var index = loadIndex(forStorageKey: storageKey)
        // A fallback for another item must preserve an authoritative tagged image.
        if normalizedTag == nil {
            let taggedEntries = index.buckets(for: normalizedID).filter { $0.imageTag != nil }
            if let existing = selectBestSize(from: taggedEntries, preferredPixelSize: bucketSize),
               fileExists(existing, storageKey: storageKey) {
                return existing
            }
        }

        let imagesDir = imagesDirectory(forStorageKey: storageKey)
        try FileManager.default.createDirectory(at: imagesDir, withIntermediateDirectories: true)
        if !excludedFromBackup {
            var directory = rootDirectory
            var values = URLResourceValues()
            values.isExcludedFromBackup = true
            do {
                try directory.setResourceValues(values)
                excludedFromBackup = true
            } catch {
                // Some volumes lack this attribute. Retry on the next write.
            }
        }
        let filename = "\(entryID).img"
        let destination = imagesDir.appendingPathComponent(filename, isDirectory: false)
        try imageData.write(to: destination, options: [.atomic])

        // Remove any entries for this itemID whose tag differs from the newly stored tag
        // (including other size buckets) so changed covers refresh across every UI surface.
        var removed = false
        if let effectiveTag = normalizedTag {
            for existingEntry in index.buckets(for: normalizedID) {
                let existingID = existingEntry.id
                if existingEntry.imageTag != effectiveTag && existingID != entryID {
                    removed = true
                    index.entries.removeValue(forKey: existingID)
                    let oldURL = imageFileURL(forFilename: existingEntry.filename, storageKey: storageKey)
                    try? FileManager.default.removeItem(at: oldURL)
                }
            }
        }

        let entry = OfflineArtworkEntry(
            id: entryID,
            itemID: normalizedID,
            kind: kind,
            imageTag: normalizedTag,
            pixelSize: bucketSize,
            filename: filename,
            byteCount: Int64(imageData.count),
            updatedAt: Date()
        )
        let previous = index.entries.updateValue(entry, forKey: entryID)
        if downloadedIDs[storageKey]?.contains(normalizedID) != true {
            browsedBytes[storageKey, default: 0] += entry.byteCount - (previous?.byteCount ?? 0)
        }
        if removed || browsedBytes[storageKey, default: 0] > browseLimit {
            try persistIndex(index, forStorageKey: storageKey)
        } else {
            try persistEntry(entry, in: index, forStorageKey: storageKey)
        }
        return entry
    }

    /// Removes all persisted artwork for a single item ID in `scope`.
    public func removeArtwork(itemID: String, scope: AccountScope) throws {
        let normalizedID = OfflineArtworkTarget.stripJellyfinPrefix(itemID)
        guard !normalizedID.isEmpty else { return }
        let storageKey = cacheKey(scope)
        var index = loadIndex(forStorageKey: storageKey)
        var removed = false
        for (id, entry) in index.entries where entry.itemID == normalizedID {
            index.entries.removeValue(forKey: id)
            let url = imageFileURL(forFilename: entry.filename, storageKey: storageKey)
            try? FileManager.default.removeItem(at: url)
            removed = true
        }
        if removed {
            try persistIndex(index, forStorageKey: storageKey)
        }
    }

    // MARK: - Warming & Refresh on Reconnect

    /// Warms and/or refreshes a batch of album and artist artwork targets with bounded concurrency.
    ///
    /// - Skips items already cached on disk with a matching `imageTag` and sufficient pixel size.
    /// - Re-fetches and atomically replaces items whose `imageTag` changed.
    /// - Uses `fallbackItemID` if the primary item returns 404.
    /// - Safe against concurrent sign-out (`purge(scope:)` invalidates the scope generation).
    public func warm(
        targets: [OfflineArtworkTarget],
        session: JellyfinSession,
        client: JellyfinClient,
        maxConcurrent: Int = 4
    ) async -> OfflineArtworkWarmReport {
        guard !targets.isEmpty else { return .empty }
        let scope = AccountScope(session: session)
        let generation = currentGeneration(for: scope)

        // Deduplicate targets by (itemID, pixelSize), preferring non-nil imageTag.
        var deduplicated: [String: OfflineArtworkTarget] = [:]
        var orderedKeys: [String] = []
        for target in targets where !target.itemID.isEmpty {
            let key = "\(target.itemID)|\(target.pixelSize)"
            if let existing = deduplicated[key] {
                if existing.imageTag == nil && target.imageTag != nil {
                    deduplicated[key] = target
                }
            } else {
                orderedKeys.append(key)
                deduplicated[key] = target
            }
        }
        let uniqueTargets = orderedKeys.compactMap { deduplicated[$0] }

        // Partition into already-up-to-date vs needing fetch/refresh.
        var workItems: [(target: OfflineArtworkTarget, isTagRefresh: Bool, request: TaggedRequest?)] = []
        var skippedUpToDate = 0

        let storageKey = cacheKey(scope)
        let now = Date()
        missingUntil[storageKey] = missingUntil[storageKey]?.filter { $0.value > now }
        let index = loadIndex(forStorageKey: storageKey)
        for target in uniqueTargets {
            guard !Task.isCancelled else { return .empty }
            let request = beginTaggedRequest(itemID: target.itemID, imageTag: target.imageTag, scope: scope)
            let entries = index.buckets(for: target.itemID)
            let current = entries.filter { target.imageTag == nil || $0.imageTag == target.imageTag }
            if current.contains(where: { $0.pixelSize >= target.pixelSize && fileExists($0, storageKey: storageKey) })
                || missingUntil[storageKey]?[target] != nil {
                skippedUpToDate += 1
                continue
            }
            workItems.append((target, !entries.isEmpty && current.isEmpty, request))
        }

        guard !workItems.isEmpty else {
            return OfflineArtworkWarmReport(
                fetched: 0,
                refreshedChangedTags: 0,
                skippedUpToDate: skippedUpToDate,
                failed: 0,
                updatedItemIDs: []
            )
        }

        let concurrency = max(1, min(maxConcurrent, 8))
        let transport = client.transport
        var fetched = 0
        var refreshedChangedTags = 0
        var failed = 0
        var updatedItemIDs = Set<String>()

        struct FetchOutcome: Sendable {
            let target: OfflineArtworkTarget
            let isTagRefresh: Bool
            let request: TaggedRequest?
            let persistedItemID: String?
            let imageTag: String?
            let imageData: Data?
            var missing = false
        }

        // Execute bounded-concurrency fetches off-actor, then persist validated results on-actor.
        var nextIndex = 0
        await withTaskGroup(of: FetchOutcome.self) { group in
            func enqueue(_ item: (target: OfflineArtworkTarget, isTagRefresh: Bool, request: TaggedRequest?)) {
                group.addTask {
                    guard !Task.isCancelled else {
                        return FetchOutcome(target: item.target, isTagRefresh: item.isTagRefresh, request: item.request, persistedItemID: nil, imageTag: nil, imageData: nil)
                    }
                    let primaryReq = try? OfflineArtworkRequestBuilder.makePrimaryImageRequest(
                        itemID: item.target.itemID,
                        session: session,
                        client: client,
                        maxPixelSize: item.target.pixelSize,
                        imageTag: item.target.imageTag
                    )
                    if let primaryReq,
                       let (data, response) = try? await ArtworkResponse.read(primaryReq, using: transport) {
                        if (200...299).contains(response.statusCode), !data.isEmpty {
                            return FetchOutcome(
                                target: item.target,
                                isTagRefresh: item.isTagRefresh,
                                request: item.request,
                                persistedItemID: item.target.itemID,
                                imageTag: item.target.imageTag,
                                imageData: data
                            )
                        }
                        if response.statusCode == 404,
                           await self.fallbackAlreadyResolved(for: item.target, storageKey: storageKey) {
                            return FetchOutcome(target: item.target, isTagRefresh: item.isTagRefresh, request: item.request,
                                                persistedItemID: nil, imageTag: nil, imageData: nil, missing: true)
                        }
                        if response.statusCode == 404,
                           let fallbackID = item.target.fallbackItemID,
                           let fallbackReq = try? OfflineArtworkRequestBuilder.makePrimaryImageRequest(
                               itemID: fallbackID,
                               session: session,
                               client: client,
                               maxPixelSize: item.target.pixelSize,
                               imageTag: nil
                           ),
                           let (fallbackData, fallbackResp) = try? await ArtworkResponse.read(fallbackReq, using: transport) {
                            guard (200...299).contains(fallbackResp.statusCode), !fallbackData.isEmpty else {
                                return FetchOutcome(target: item.target, isTagRefresh: item.isTagRefresh, request: item.request,
                                                    persistedItemID: nil, imageTag: nil, imageData: nil, missing: fallbackResp.statusCode == 404)
                            }
                            return FetchOutcome(
                                target: item.target,
                                isTagRefresh: item.isTagRefresh,
                                request: item.request,
                                persistedItemID: fallbackID,
                                imageTag: nil,
                                imageData: fallbackData
                            )
                        }
                    }
                    return FetchOutcome(target: item.target, isTagRefresh: item.isTagRefresh, request: item.request, persistedItemID: nil, imageTag: nil, imageData: nil)
                }
            }

            let initialCount = min(concurrency, workItems.count)
            for _ in 0..<initialCount {
                enqueue(workItems[nextIndex])
                nextIndex += 1
            }

            while let outcome = await group.next() {
                if !Task.isCancelled, nextIndex < workItems.count {
                    enqueue(workItems[nextIndex])
                    nextIndex += 1
                }

                guard !Task.isCancelled,
                      currentGeneration(for: scope) == generation else {
                    continue
                }

                let fallback = outcome.persistedItemID != nil && outcome.persistedItemID != outcome.target.itemID
                if outcome.missing || (fallback && fallbackAlreadyResolved(for: outcome.target, storageKey: storageKey)) {
                    missingUntil[storageKey, default: [:]][outcome.target] = Date().addingTimeInterval(3600)
                    skippedUpToDate += 1
                    continue
                }
                if let persistedItemID = outcome.persistedItemID,
                   let data = outcome.imageData,
                   let stored = try? store(
                       imageData: data,
                       itemID: persistedItemID,
                       kind: outcome.target.kind,
                       imageTag: outcome.imageTag,
                       pixelSize: outcome.target.pixelSize,
                       scope: scope,
                       expectedGeneration: generation,
                       taggedRequest: outcome.request
                   ) {
                    if fallback {
                        missingUntil[storageKey, default: [:]][outcome.target] = Date().addingTimeInterval(3600)
                    }
                    fetched += 1
                    if outcome.isTagRefresh {
                        refreshedChangedTags += 1
                    }
                    updatedItemIDs.insert(stored.itemID)
                    updatedItemIDs.insert(outcome.target.itemID)
                } else {
                    failed += 1
                }
            }
        }

        return OfflineArtworkWarmReport(
            fetched: fetched,
            refreshedChangedTags: refreshedChangedTags,
            skippedUpToDate: skippedUpToDate,
            failed: failed,
            updatedItemIDs: updatedItemIDs
        )
    }

    /// Scans all currently cached artwork for `session`'s account against freshly synced
    /// `SyncedAlbum` and `SyncedArtist` tags, refreshes any changed covers, and also warms
    /// any additional `downloadedTargets` (for example, downloaded songs' albums & artists).
    public func refreshChangedArtwork(
        albums: [SyncedAlbum],
        artists: [SyncedArtist],
        downloadedTargets: [OfflineArtworkTarget] = [],
        session: JellyfinSession,
        client: JellyfinClient,
        maxConcurrent: Int = 4
    ) async -> OfflineArtworkWarmReport {
        let scope = AccountScope(session: session)
        let storageKey = cacheKey(scope)
        var index = loadIndex(forStorageKey: storageKey)
        let pins = Set(downloadedTargets.flatMap { [$0.itemID, $0.fallbackItemID].compactMap { $0 } })
        downloadedIDs[storageKey] = pins
        if trimBrowsedImages(in: &index, storageKey: storageKey) {
            try? persistIndex(index, forStorageKey: storageKey)
        }

        let albumsByID = Dictionary(albums.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        let artistsByID = Dictionary(artists.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })

        var targets: [OfflineArtworkTarget] = []

        // Include every already-cached album or artist whose primaryImageTag changed on the server.
        // Check both album and artist tables regardless of stored kind so images loaded via
        // generic item-ID helpers still refresh when their server tag changes.
        for entry in index.entries.values {
            let latestAlbum = albumsByID[entry.itemID]
            let latestArtist = artistsByID[entry.itemID]

            let resolved: (kind: OfflineArtworkKind, id: String, tag: String?)? = {
                switch entry.kind {
                case .album:
                    if let latestAlbum { return (.album, latestAlbum.id, latestAlbum.primaryImageTag) }
                    if let latestArtist { return (.artist, latestArtist.id, latestArtist.primaryImageTag) }
                    return nil
                case .artist:
                    if let latestArtist { return (.artist, latestArtist.id, latestArtist.primaryImageTag) }
                    if let latestAlbum { return (.album, latestAlbum.id, latestAlbum.primaryImageTag) }
                    return nil
                }
            }()

            if let resolved,
               let latestTag = resolved.tag?.trimmingCharacters(in: .whitespacesAndNewlines),
               !latestTag.isEmpty,
               latestTag != entry.imageTag {
                targets.append(
                    OfflineArtworkTarget(
                        kind: resolved.kind,
                        itemID: resolved.id,
                        imageTag: latestTag,
                        pixelSize: entry.pixelSize
                    )
                )
            }
        }

        let currentDownloadedTargets = downloadedTargets.map { target in
            let currentTag = switch target.kind {
            case .album: albumsByID[target.itemID]?.primaryImageTag
            case .artist: artistsByID[target.itemID]?.primaryImageTag
            }
            return OfflineArtworkTarget(
                kind: target.kind,
                itemID: target.itemID,
                imageTag: currentTag ?? target.imageTag,
                fallbackItemID: target.fallbackItemID,
                pixelSize: target.pixelSize
            )
        }

        return await warm(
            targets: currentDownloadedTargets + targets,
            session: session,
            client: client,
            maxConcurrent: maxConcurrent
        )
    }

    // MARK: - Stats & Sign-Out Purge

    public func stats(for scope: AccountScope) -> OfflineArtworkStats {
        let storageKey = cacheKey(scope)
        var index = loadIndex(forStorageKey: storageKey)
        if pruneMissingFiles(in: &index, storageKey: storageKey) {
            try? persistIndex(index, forStorageKey: storageKey)
        }
        let totalBytes = index.entries.values.reduce(Int64(0)) { $0 + $1.byteCount }
        let uniqueItems = Set(index.entries.values.map(\.itemID)).count
        return OfflineArtworkStats(
            scope: scope,
            entryCount: index.entries.count,
            uniqueItemCount: uniqueItems,
            totalBytes: totalBytes
        )
    }

    public func currentGeneration(for scope: AccountScope) -> UInt64 {
        let key = cacheKey(scope)
        if scopeGenerations[key] == nil { scopeGenerations[key] = 0 }
        return scopeGenerations[key, default: 0]
    }

    /// Removes all persisted artwork for `scope` (called on sign-out).
    public func purge(scope: AccountScope) throws {
        let storageKey = cacheKey(scope)
        scopeGenerations[storageKey, default: 0] &+= 1
        missingUntil.removeValue(forKey: storageKey)
        downloadedIDs.removeValue(forKey: storageKey)
        browsedBytes.removeValue(forKey: storageKey)
        recentEntries.removeValue(forKey: storageKey)
        taggedRequests.removeValue(forKey: storageKey)
        loadedIndices.removeValue(forKey: storageKey)
        try directories.purge(storageKey, root: rootDirectory)
    }

    /// Removes all persisted artwork across all accounts.
    public func purgeAll() throws {
        for key in scopeGenerations.keys {
            scopeGenerations[key, default: 0] &+= 1
        }
        for key in loadedIndices.keys {
            scopeGenerations[key, default: 0] &+= 1
        }
        excludedFromBackup = false
        missingUntil.removeAll()
        downloadedIDs.removeAll()
        browsedBytes.removeAll()
        recentEntries.removeAll()
        taggedRequests.removeAll()
        loadedIndices.removeAll()
        let accountsDir = rootDirectory.appendingPathComponent("accounts", isDirectory: true)
        if FileManager.default.fileExists(atPath: accountsDir.path) {
            try FileManager.default.removeItem(at: accountsDir)
        }
    }

    // MARK: - Private Helpers

    private func selectBestSize(
        from entries: [OfflineArtworkEntry],
        preferredPixelSize: Int
    ) -> OfflineArtworkEntry? {
        guard !entries.isEmpty else { return nil }
        let bucket = OfflineArtworkTarget.normalizedBucketSize(preferredPixelSize)
        if let exact = entries.first(where: { $0.pixelSize == bucket }) {
            return exact
        }
        // Prefer the smallest cached size that is >= requested size (downscaling preserves quality).
        if let larger = entries
            .filter({ $0.pixelSize >= bucket })
            .sorted(by: { $0.pixelSize < $1.pixelSize })
            .first {
            return larger
        }
        // Otherwise use the largest available cached size.
        return entries.sorted(by: { $0.pixelSize > $1.pixelSize }).first
    }

    private func fileExists(_ entry: OfflineArtworkEntry, storageKey: String) -> Bool {
        FileManager.default.fileExists(atPath: imageFileURL(forFilename: entry.filename, storageKey: storageKey).path)
    }

    private func fallbackAlreadyResolved(for target: OfflineArtworkTarget, storageKey: String) -> Bool {
        guard let id = target.fallbackItemID else { return true }
        return loadIndex(forStorageKey: storageKey).buckets(for: id).contains {
            ($0.imageTag != nil || $0.pixelSize >= target.pixelSize) && fileExists($0, storageKey: storageKey)
        }
    }

    private func scopeDirectory(forStorageKey storageKey: String) -> URL {
        rootDirectory
            .appendingPathComponent("accounts", isDirectory: true)
            .appendingPathComponent(storageKey, isDirectory: true)
    }

    private func imagesDirectory(forStorageKey storageKey: String) -> URL {
        scopeDirectory(forStorageKey: storageKey).appendingPathComponent("images", isDirectory: true)
    }

    private func indexFileURL(forStorageKey storageKey: String) -> URL {
        scopeDirectory(forStorageKey: storageKey).appendingPathComponent("index.json", isDirectory: false)
    }

    private func imageFileURL(forFilename filename: String, storageKey: String) -> URL {
        imagesDirectory(forStorageKey: storageKey).appendingPathComponent(filename, isDirectory: false)
    }

    private func loadIndex(forStorageKey storageKey: String) -> ScopeIndex {
        if let cached = loadedIndices[storageKey] {
            return cached
        }
        let url = indexFileURL(forStorageKey: storageKey)
        var index = readIndex(at: url) ?? ScopeIndex()
        if let recent = readIndex(at: recentURL(storageKey)), recent.revision == index.revision {
            index.entries.merge(recent.entries) { _, latest in latest }
            recentEntries[storageKey] = recent
        }
        loadedIndices[storageKey] = index
        return index
    }

    private func readIndex(at url: URL) -> ScopeIndex? {
        guard let data = try? Data(contentsOf: url) else { return nil }
        return try? JSONDecoder().decode(ScopeIndex.self, from: data)
    }

    private func recentURL(_ key: String) -> URL {
        scopeDirectory(forStorageKey: key).appendingPathComponent("recent.json")
    }

    // Small atomic batches keep new images readable immediately after restart.
    // A compaction changes revision before dropping the previous batch.
    private func persistEntry(_ entry: OfflineArtworkEntry, in index: ScopeIndex, forStorageKey key: String) throws {
        var recent = recentEntries[key] ?? ScopeIndex(revision: index.revision)
        recent.entries[entry.id] = entry
        if recent.entries.count >= 128 {
            try persistIndex(index, forStorageKey: key)
            return
        }
        try JSONEncoder().encode(recent).write(to: recentURL(key), options: .atomic)
        recentEntries[key] = recent
        loadedIndices[key] = index
    }

    private func persistIndex(_ value: ScopeIndex, forStorageKey storageKey: String) throws {
        var index = value
        _ = trimBrowsedImages(in: &index, storageKey: storageKey)
        index.revision = UUID()
        let dir = scopeDirectory(forStorageKey: storageKey)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        try JSONEncoder().encode(index).write(to: indexFileURL(forStorageKey: storageKey), options: .atomic)
        loadedIndices[storageKey] = index
        recentEntries.removeValue(forKey: storageKey)
        try? FileManager.default.removeItem(at: recentURL(storageKey))
    }

    /// Wait for a complete download target list before evicting any artwork.
    private func trimBrowsedImages(in index: inout ScopeIndex, storageKey key: String) -> Bool {
        guard let pinned = downloadedIDs[key] else { return false }
        let candidates = index.entries.values.filter { !pinned.contains($0.itemID) }
        var bytes = candidates.reduce(Int64(0)) { $0 + $1.byteCount }
        defer { browsedBytes[key] = bytes }
        guard bytes > browseLimit else { return false }
        for entry in candidates.sorted(by: { $0.updatedAt < $1.updatedAt }) {
            let url = imageFileURL(forFilename: entry.filename, storageKey: key)
            if FileManager.default.fileExists(atPath: url.path) {
                do { try FileManager.default.removeItem(at: url) }
                catch { continue }
            }
            index.entries.removeValue(forKey: entry.id)
            bytes -= entry.byteCount
            if bytes <= browseLimit - browseLimit / 10 { break }
        }
        return true
    }

    @discardableResult
    private func pruneMissingFiles(in index: inout ScopeIndex, storageKey: String) -> Bool {
        var changed = false
        for (id, entry) in index.entries {
            let url = imageFileURL(forFilename: entry.filename, storageKey: storageKey)
            if !FileManager.default.fileExists(atPath: url.path) {
                index.entries.removeValue(forKey: id)
                changed = true
            }
        }
        return changed
    }
}
