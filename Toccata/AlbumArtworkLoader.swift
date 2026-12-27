import CoreGraphics
import Foundation
import ImageIO
import Observation
import SwiftUI
import ToccataCore
#if os(iOS)
import UIKit
typealias PlatformImage = UIImage
#elseif os(macOS)
import AppKit
typealias PlatformImage = NSImage
#endif

extension Image {
    init(platformImage: PlatformImage) {
        #if os(iOS)
        self.init(uiImage: platformImage)
        #elseif os(macOS)
        self.init(nsImage: platformImage)
        #endif
    }
}

/// Cover-derived dark-atmosphere palette used behind `NowPlayingView` so bundled
/// and authenticated Jellyfin covers both drive the Gallery player's colors.
struct AlbumArtworkColorPalette: Equatable, Sendable {
    struct RGBA: Equatable, Sendable {
        let red: Double
        let green: Double
        let blue: Double
    }

    let primary: RGBA
    let secondary: RGBA

    var primaryColor: Color {
        Color(red: primary.red, green: primary.green, blue: primary.blue)
    }

    var secondaryColor: Color {
        Color(red: secondary.red, green: secondary.green, blue: secondary.blue)
    }

    nonisolated static func extract(from cgImage: CGImage) -> AlbumArtworkColorPalette? {
        let sampleSize = 12
        let bytesPerPixel = 4
        let bytesPerRow = sampleSize * bytesPerPixel
        var pixels = [UInt8](repeating: 0, count: sampleSize * bytesPerRow)

        let drawn = pixels.withUnsafeMutableBytes { buffer -> Bool in
            guard let colorSpace = CGColorSpace(name: CGColorSpace.sRGB),
                  let context = CGContext(
                      data: buffer.baseAddress,
                      width: sampleSize,
                      height: sampleSize,
                      bitsPerComponent: 8,
                      bytesPerRow: bytesPerRow,
                      space: colorSpace,
                      bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
                  ) else { return false }
            context.interpolationQuality = .low
            context.draw(cgImage, in: CGRect(x: 0, y: 0, width: sampleSize, height: sampleSize))
            return true
        }
        guard drawn else { return nil }

        struct Candidate {
            let r: Double
            let g: Double
            let b: Double
            let score: Double
        }

        var sumR = 0.0
        var sumG = 0.0
        var sumB = 0.0
        var count = 0.0
        var candidates: [Candidate] = []

        for idx in stride(from: 0, to: pixels.count, by: bytesPerPixel) {
            let alpha = Double(pixels[idx + 3]) / 255.0
            guard alpha > 0.25 else { continue }
            let r = min(1.0, Double(pixels[idx]) / 255.0 / alpha)
            let g = min(1.0, Double(pixels[idx + 1]) / 255.0 / alpha)
            let b = min(1.0, Double(pixels[idx + 2]) / 255.0 / alpha)

            sumR += r
            sumG += g
            sumB += b
            count += 1

            let maxC = max(r, g, b)
            let minC = min(r, g, b)
            let saturation = maxC > 0 ? (maxC - minC) / maxC : 0
            let luminance = 0.2126 * r + 0.7152 * g + 0.0722 * b
            guard luminance > 0.08 && luminance < 0.92 else { continue }

            let midLuminanceWeight = 1.0 - abs(luminance - 0.45)
            let score = (saturation * 0.72 + 0.28) * max(0.15, midLuminanceWeight)
            candidates.append(Candidate(r: r, g: g, b: b, score: score))
        }

        guard count > 0 else { return nil }

        let avg = RGBA(red: sumR / count, green: sumG / count, blue: sumB / count)
        let sorted = candidates.sorted { $0.score > $1.score }
        let first = sorted.first.map { RGBA(red: $0.r, green: $0.g, blue: $0.b) } ?? avg

        let second = sorted.first(where: { candidate in
            let dr = candidate.r - first.red
            let dg = candidate.g - first.green
            let db = candidate.b - first.blue
            return (dr * dr + dg * dg + db * db) > 0.09
        }).map { RGBA(red: $0.r, green: $0.g, blue: $0.b) } ?? avg

        return AlbumArtworkColorPalette(
            primary: darkenedForAtmosphere(first, maxLuminance: 0.46),
            secondary: darkenedForAtmosphere(second, maxLuminance: 0.28)
        )
    }

    nonisolated private static func darkenedForAtmosphere(_ color: RGBA, maxLuminance: Double) -> RGBA {
        let luminance = 0.2126 * color.red + 0.7152 * color.green + 0.0722 * color.blue
        guard luminance > maxLuminance, luminance > 0 else { return color }
        let factor = maxLuminance / luminance
        return RGBA(red: color.red * factor, green: color.green * factor, blue: color.blue * factor)
    }
}

/// Builds authenticated Jellyfin Primary artwork requests without ever embedding
/// tokens or credentials in URL query strings.
enum AlbumArtworkRequestBuilder {
    static let jellyfinPrefix = "jf:"

    static func jellyfinItemID(from albumID: String) -> String? {
        guard albumID.hasPrefix(jellyfinPrefix) else { return nil }
        let raw = String(albumID.dropFirst(jellyfinPrefix.count))
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard !raw.isEmpty else { return nil }
        guard !raw.contains("/"),
              !raw.contains("\\"),
              !raw.contains("?"),
              !raw.contains("#"),
              !raw.contains(".."),
              raw.rangeOfCharacter(from: .whitespacesAndNewlines) == nil
        else {
            return nil
        }
        return raw
    }

    static func makePrimaryImageRequest(
        itemID: String,
        session: JellyfinSession,
        client: JellyfinClient,
        maxPixelSize: Int = 512,
        imageTag: String? = nil
    ) throws -> URLRequest {
        try OfflineArtworkRequestBuilder.makePrimaryImageRequest(
            itemID: itemID,
            session: session,
            client: client,
            maxPixelSize: maxPixelSize,
            imageTag: imageTag
        )
    }
}

/// Account-scoped, durably persisted album and artist artwork loader and cover-color cache.
///
/// Guarantees:
/// - Sends session credentials exclusively in `Authorization: MediaBrowser ...` headers.
/// - Relies on `JellyfinClient.transport` (`HTTPRedirectPolicy` blocks cross-origin redirects).
/// - Persists validated album and artist artwork durably on disk via `OfflineArtworkStore`,
///   separate from `StreamCacheStore` so clearing the stream cache preserves artwork.
/// - Supports offline lookup even when `session == nil` via `setOfflineScope(_:generation:)` or
///   an explicit `scope:` parameter.
/// - Detects changed `primaryImageTag` values when online, atomically replaces old artwork on disk,
///   and evicts stale in-memory images and color palettes.
/// - Purges all in-memory and persisted artwork for an account scope on sign-out via `purge(scope:)`.
@MainActor @Observable
final class AlbumArtworkStore {
    static let shared = AlbumArtworkStore()

    private struct CacheKey: Hashable {
        let scope: AccountScope
        let itemID: String
        let tag: String
        let pixelSize: Int

        var nsString: NSString {
            "\(scope.storageKey)|\(itemID)|\(tag)|\(pixelSize)" as NSString
        }
    }

    private struct ScopedItem: Hashable {
        let scope: AccountScope
        let itemID: String
    }

    private struct MissKey: Hashable {
        let scope: AccountScope
        let libraryRevision: UUID
        let itemID: String
        let tag: String
    }

    private(set) var cacheRevision = UUID()
    private(set) var offlineScope: AccountScope?

    @ObservationIgnored let diskStore: OfflineArtworkStore
    @ObservationIgnored private let imageCache: NSCache<NSString, PlatformImage>
    @ObservationIgnored private var activeScope: AccountScope?
    @ObservationIgnored private var activeGeneration: UUID?
    private let loads = ArtworkLoadQueue<CacheKey, PlatformImage>()
    private let networkLoads = ArtworkLoadQueue<UUID, PlatformImage>()
    @ObservationIgnored private var missRevision: UUID?
    @ObservationIgnored private var missingImages: Set<MissKey> = []
    @ObservationIgnored private var missingBundledImageIDs: Set<String> = []
    // A disk hit after an artwork refresh may replace the image without a
    // network fetch. Match the actual decoded cover without retaining it.
    private struct CachedPalette {
        weak var image: PlatformImage?
        let colors: AlbumArtworkColorPalette
    }
    @ObservationIgnored private var palettes: [String: CachedPalette] = [:]
    @ObservationIgnored private var cachedKeysByItem: [ScopedItem: Set<NSString>] = [:]
    @ObservationIgnored private var lastLoadedTagByItem: [ScopedItem: String] = [:]

    init(
        countLimit: Int = 120,
        totalCostLimit: Int = 48 * 1024 * 1024,
        diskStore: OfflineArtworkStore = OfflineArtworkStore()
    ) {
        let cache = NSCache<NSString, PlatformImage>()
        cache.countLimit = countLimit
        cache.totalCostLimit = totalCostLimit
        self.imageCache = cache
        self.diskStore = diskStore
    }

    // MARK: - Account & Offline Scope Lifecycle

    /// Configures an explicit offline account scope so persisted album and artist artwork
    /// remains readable even when `JellyfinSession` is `nil` (for example after an offline launch).
    func setOfflineScope(_ scope: AccountScope?, generation: UUID? = nil) {
        let previous = offlineScope
        offlineScope = scope
        if let scope {
            if activeScope != scope {
                clearRemoteCache()
                activeScope = scope
            }
            if let generation {
                activeGeneration = generation
            }
        } else if previous != nil, activeScope == previous {
            clearRemoteCache()
            activeScope = nil
            activeGeneration = generation
        }
    }

    /// Convenience overload accepting `LibraryScope`.
    func setOfflineScope(_ scope: LibraryScope?, generation: UUID? = nil) {
        let accountScope = scope.map { AccountScope(serverID: $0.serverID, userID: $0.userID) }
        setOfflineScope(accountScope, generation: generation)
    }

    func synchronizeAccount(
        session: JellyfinSession?,
        generation: UUID,
        offlineScope explicitOfflineScope: AccountScope? = nil
    ) {
        if let explicitOfflineScope {
            self.offlineScope = explicitOfflineScope
        }
        let nextScope = session.map(AccountScope.init(session:)) ?? self.offlineScope
        if let session {
            self.offlineScope = AccountScope(session: session)
        }
        if activeScope != nextScope || activeGeneration != generation {
            let scopeChanged = activeScope != nextScope
            if scopeChanged {
                clearRemoteCache()
                activeScope = nextScope
            } else {
                // Same account scope (e.g., offline -> online reconnect or generation bump):
                // clear miss markers and in-flight tasks without discarding decoded images.
                loads.invalidate()
                missingImages.removeAll()
            }
            activeGeneration = generation
        }
    }

    /// Clears in-memory artwork, palettes, in-flight requests, and active scope references.
    /// Durable on-disk artwork is retained until `purge(scope:)` is called on sign-out.
    func clearAll() {
        clearRemoteCache()
        palettes.removeAll()
        activeScope = nil
        offlineScope = nil
        activeGeneration = nil
    }

    /// Purges both in-memory and durable on-disk artwork for `scope` (called on sign-out).
    @discardableResult
    func purge(scope: AccountScope) async -> Bool {
        if activeScope == scope || offlineScope == scope {
            clearAll()
        } else {
            evictMemoryEntries(for: scope)
        }
        do {
            try await diskStore.purge(scope: scope)
            return true
        } catch {
            return false
        }
    }

    /// Convenience overload accepting `LibraryScope`.
    func purge(scope: LibraryScope) async {
        await purge(scope: AccountScope(serverID: scope.serverID, userID: scope.userID))
    }

    func diskStats(for scope: AccountScope) async -> OfflineArtworkStats {
        await diskStore.stats(for: scope)
    }

    // MARK: - Synchronous Memory Lookup

    func bundledImage(for albumID: String) -> PlatformImage? {
        guard !albumID.isEmpty,
              !albumID.hasPrefix(AlbumArtworkRequestBuilder.jellyfinPrefix),
              !albumID.hasPrefix("local-import:"),
              !missingBundledImageIDs.contains(albumID) else {
            return nil
        }
        #if os(iOS)
        let image = UIImage(named: albumID)
        #elseif os(macOS)
        let image = NSImage(named: albumID)
        #else
        let image: PlatformImage? = nil
        #endif
        if image == nil {
            missingBundledImageIDs.insert(albumID)
        }
        return image
    }

    func cachedImage(
        for albumID: String,
        session: JellyfinSession?,
        imageTag: String?,
        pixelSize: Int,
        scope explicitScope: AccountScope? = nil
    ) -> PlatformImage? {
        if let bundled = bundledImage(for: albumID) {
            return bundled
        }
        guard let scope = resolvedScope(session: session, explicitScope: explicitScope),
              let itemID = AlbumArtworkRequestBuilder.jellyfinItemID(from: albumID)
        else {
            return nil
        }
        if explicitScope == nil, let activeScope, activeScope != scope {
            return nil
        }
        return lookupMemoryImage(
            scope: scope,
            itemID: itemID,
            imageTag: imageTag,
            pixelSize: pixelSize,
            allowUpscale: true
        )
    }

    func cachedPalette(
        for albumID: String,
        session: JellyfinSession?,
        scope explicitScope: AccountScope? = nil
    ) -> AlbumArtworkColorPalette? {
        palettes[paletteKey(albumID: albumID, session: session, explicitScope: explicitScope)]?.colors
    }

    // MARK: - Asynchronous Load (Memory -> Durable Disk -> Network)

    func loadImage(
        for albumID: String,
        session: JellyfinSession?,
        client: JellyfinClient,
        generation: UUID,
        libraryRevision: UUID,
        imageTag: String?,
        fallbackItemID: String? = nil,
        pixelSize: Int = 512,
        kind: OfflineArtworkKind = .album,
        scope explicitScope: AccountScope? = nil
    ) async -> PlatformImage? {
        if let bundled = bundledImage(for: albumID) {
            return bundled
        }

        guard !Task.isCancelled else { return nil }
        if let explicitScope, let session, AccountScope(session: session) != explicitScope {
            return nil
        }
        if explicitScope == nil {
            synchronizeAccount(session: session, generation: generation)
        }

        guard let scope = resolvedScope(session: session, explicitScope: explicitScope),
              let itemID = AlbumArtworkRequestBuilder.jellyfinItemID(from: albumID)
        else {
            return nil
        }

        let normalizedTag = Self.normalizeTag(imageTag)
        let bucketSize = normalizedSize(pixelSize)
        let key = CacheKey(scope: scope, itemID: itemID, tag: normalizedTag, pixelSize: bucketSize)

        if let cached = lookupMemoryImage(
            scope: scope,
            itemID: itemID,
            imageTag: imageTag,
            pixelSize: bucketSize,
            allowUpscale: session == nil
        ) {
            return cached
        }

        if missRevision != libraryRevision {
            missRevision = libraryRevision
            missingImages.removeAll()
        }

        let cleanFallbackID: String? = {
            guard let fallback = fallbackItemID?.trimmingCharacters(in: .whitespacesAndNewlines),
                  !fallback.isEmpty,
                  fallback != itemID else {
                return nil
            }
            return OfflineArtworkTarget.stripJellyfinPrefix(fallback)
        }()

        let expectedScope = scope
        let enforceGeneration = (explicitScope == nil)
        let diskStore = self.diskStore
        let missKey = MissKey(scope: scope, libraryRevision: libraryRevision, itemID: itemID, tag: normalizedTag)
        let alreadyMissingOnline = missingImages.contains(missKey)

        let primaryRequest: URLRequest?
        let fallbackRequest: URLRequest?
        if let session, !alreadyMissingOnline {
            primaryRequest = try? AlbumArtworkRequestBuilder.makePrimaryImageRequest(
                itemID: itemID,
                session: session,
                client: client,
                maxPixelSize: bucketSize,
                imageTag: imageTag
            )
            if let cleanFallbackID {
                fallbackRequest = try? AlbumArtworkRequestBuilder.makePrimaryImageRequest(
                    itemID: cleanFallbackID,
                    session: session,
                    client: client,
                    maxPixelSize: bucketSize,
                    imageTag: nil
                )
            } else {
                fallbackRequest = nil
            }
        } else {
            primaryRequest = nil
            fallbackRequest = nil
        }

        let transport = client.transport
        let isOffline = (session == nil)

        return await loads.load(key) { [weak self, networkLoads] releaseDiskSlot in
            let diskGeneration = await diskStore.currentGeneration(for: expectedScope)
            let taggedRequest = if primaryRequest != nil {
                await diskStore.beginTaggedRequest(itemID: itemID, imageTag: imageTag, scope: expectedScope)
            } else {
                nil as OfflineArtworkStore.TaggedRequest?
            }

            // 1. Check durable disk store first (serves both online hits and offline session == nil).
            let diskResult = await diskStore.lookup(
                itemID: itemID,
                scope: expectedScope,
                expectedTag: normalizedTag.isEmpty ? nil : normalizedTag,
                preferredPixelSize: bucketSize,
                allowStaleTag: isOffline
            )

            var staleFallbackData: Data?
            switch diskResult {
            case let .hit(data, entry):
                if let cgImage = await Task.detached(priority: .userInitiated, operation: {
                    ArtworkResponse.thumbnail(data, pixelSize: bucketSize)
                }).value {
                    guard !Task.isCancelled else { return nil }
                    return await MainActor.run { [weak self] () -> PlatformImage? in
                        guard let self, self.isStillCurrent(scope: expectedScope, generation: generation, enforceGeneration: enforceGeneration) else {
                            return nil
                        }
                        let image = Self.platformImage(from: cgImage)
                        self.storeMemoryImage(
                            image,
                            scope: expectedScope,
                            itemID: itemID,
                            tag: entry.imageTag ?? normalizedTag,
                            pixelSize: bucketSize,
                            cost: cgImage.bytesPerRow * cgImage.height
                        )
                        return image
                    }
                }

            case let .staleTag(previousData, entry):
                if isOffline {
                    if let cgImage = await Task.detached(priority: .userInitiated, operation: {
                        ArtworkResponse.thumbnail(previousData, pixelSize: bucketSize)
                    }).value {
                        guard !Task.isCancelled else { return nil }
                        return await MainActor.run { [weak self] () -> PlatformImage? in
                            guard let self, self.isStillCurrent(scope: expectedScope, generation: generation, enforceGeneration: enforceGeneration) else {
                                return nil
                            }
                            let image = Self.platformImage(from: cgImage)
                            self.storeMemoryImage(
                                image,
                                scope: expectedScope,
                                itemID: itemID,
                                tag: entry.imageTag ?? normalizedTag,
                                pixelSize: bucketSize,
                                cost: cgImage.bytesPerRow * cgImage.height
                            )
                            return image
                        }
                    }
                } else {
                    // Online with changed tag: keep previous cover only if network fails transiently.
                    staleFallbackData = previousData
                }

            case .miss:
                break
            }

            // 2. When offline (session == nil), also check fallbackItemID on disk (for example,
            //    an artist falling back to its lead album or an album falling back to track artwork).
            if isOffline {
                if let cleanFallbackID,
                   let fallbackData = await diskStore.cachedImageDataOffline(
                       itemID: cleanFallbackID,
                       scope: expectedScope,
                       expectedTag: nil,
                       preferredPixelSize: bucketSize
                   ),
                   let cgImage = await Task.detached(priority: .userInitiated, operation: {
                       ArtworkResponse.thumbnail(fallbackData, pixelSize: bucketSize)
                   }).value {
                    guard !Task.isCancelled else { return nil }
                    return await MainActor.run { [weak self] () -> PlatformImage? in
                        guard let self, self.isStillCurrent(scope: expectedScope, generation: generation, enforceGeneration: enforceGeneration) else {
                            return nil
                        }
                        let image = Self.platformImage(from: cgImage)
                        self.storeMemoryImage(
                            image,
                            scope: expectedScope,
                            itemID: itemID,
                            tag: normalizedTag,
                            pixelSize: bucketSize,
                            cost: cgImage.bytesPerRow * cgImage.height
                        )
                        return image
                    }
                }
                return nil
            }

            // 3. Online fetch for missing or changed-tag artwork.
            guard let primaryRequest else {
                return await self?.decodeFallbackIfPresent(
                    staleFallbackData, bucketSize: bucketSize,
                    scope: expectedScope,
                    generation: generation,
                    enforceGeneration: enforceGeneration
                )
            }

            releaseDiskSlot()
            return await networkLoads.load(UUID()) { [weak self, staleFallbackData] in
                do {
                    let firstResult = try await Self.fetchAndDecodeImage(request: primaryRequest, transport: transport, bucketSize: bucketSize)
                    try Task.checkCancellation()

                    var persistedItemID = itemID
                    var persistedTag: String? = normalizedTag.isEmpty ? nil : normalizedTag
                    let finalResult: (cgImage: CGImage, data: Data, notFound: Bool)

                    if let cgImage = firstResult.cgImage, let data = firstResult.data {
                        finalResult = (cgImage, data, false)
                    } else if firstResult.notFound, let fallbackRequest, let cleanFallbackID {
                        let secondResult = try await Self.fetchAndDecodeImage(request: fallbackRequest, transport: transport, bucketSize: bucketSize)
                        try Task.checkCancellation()
                        if let cgImage = secondResult.cgImage, let data = secondResult.data {
                            persistedItemID = cleanFallbackID
                            persistedTag = nil
                            finalResult = (cgImage, data, false)
                        } else {
                            if secondResult.notFound {
                                await MainActor.run { [weak self] in
                                    guard let self, self.isStillCurrent(scope: expectedScope, generation: generation, enforceGeneration: enforceGeneration) else { return }
                                    self.recordMiss(missKey)
                                }
                            }
                            return nil
                        }
                    } else {
                        if firstResult.notFound {
                            await MainActor.run { [weak self] in
                                guard let self, self.isStillCurrent(scope: expectedScope, generation: generation, enforceGeneration: enforceGeneration) else { return }
                                self.recordMiss(missKey)
                            }
                            return nil
                        }
                        // Transient non-404 HTTP error: fall back to stale cover if available.
                        return await self?.decodeFallbackIfPresent(
                            staleFallbackData, bucketSize: bucketSize,
                            scope: expectedScope,
                            generation: generation,
                            enforceGeneration: enforceGeneration
                        )
                    }

                    // Persist durably on disk, replacing any outdated-tag files for this item.
                    do {
                        let stored = try await diskStore.store(
                            imageData: finalResult.data,
                            itemID: persistedItemID,
                            kind: kind,
                            imageTag: persistedTag,
                            pixelSize: bucketSize,
                            scope: expectedScope,
                            expectedGeneration: diskGeneration,
                            taggedRequest: taggedRequest
                        )
                        guard stored != nil else { return nil }
                    } catch {
                        // A storage error can still leave the decoded image usable for this view.
                    }

                    return await MainActor.run { [weak self] () -> PlatformImage? in
                        guard let self, self.isStillCurrent(scope: expectedScope, generation: generation, enforceGeneration: enforceGeneration) else {
                            return nil
                        }
                        guard !Task.isCancelled else { return nil }
                        if persistedItemID != itemID {
                            return Self.platformImage(from: finalResult.cgImage)
                        }
                        if staleFallbackData != nil {
                            self.evictItemMemoryCache(scope: expectedScope, itemID: itemID)
                        }
                        let image = Self.platformImage(from: finalResult.cgImage)
                        self.storeMemoryImage(
                            image,
                            scope: expectedScope,
                            itemID: itemID,
                            tag: normalizedTag,
                            pixelSize: bucketSize,
                            cost: finalResult.cgImage.bytesPerRow * finalResult.cgImage.height
                        )
                        return image
                    }
                } catch {
                    // Transient network failure while offline/reconnecting: keep previous cover visible.
                    return await self?.decodeFallbackIfPresent(
                        staleFallbackData, bucketSize: bucketSize,
                        scope: expectedScope,
                        generation: generation,
                        enforceGeneration: enforceGeneration
                    )
                }
            }
        }
    }

    // MARK: - Prefetch & Tag-Refresh Warming APIs (Called by Parent on Download & Refresh)

    /// Warms album and artist artwork durably on disk for a set of downloaded songs.
    /// Call this when downloads finish so covers and artist portraits are ready offline.
    @discardableResult
    func warmArtwork(
        forDownloadedSongIDs downloadedSongIDs: Set<Song.ID>,
        in library: Library,
        metadata: BrowseMetadataSnapshot,
        session: JellyfinSession,
        client: JellyfinClient,
        maxConcurrent: Int = 4
    ) async -> OfflineArtworkWarmReport {
        let targets = OfflineArtworkTarget.targets(
            forDownloadedSongIDs: downloadedSongIDs,
            in: library,
            metadata: metadata
        )
        return await warmArtwork(
            targets: targets,
            session: session,
            client: client,
            maxConcurrent: maxConcurrent
        )
    }

    /// Refreshes any already-cached album or artist artwork whose `primaryImageTag` changed
    /// after a Jellyfin sync, and warms any missing artwork for downloaded songs.
    @discardableResult
    func warmArtworkOnRefresh(
        albums: [SyncedAlbum],
        artists: [SyncedArtist],
        downloadedSongIDs: Set<Song.ID>,
        in library: Library,
        metadata: BrowseMetadataSnapshot,
        session: JellyfinSession,
        client: JellyfinClient,
        maxConcurrent: Int = 4
    ) async -> OfflineArtworkWarmReport {
        let downloadedTargets = await OfflineArtworkTarget.downloadedTargets(
            downloadedSongIDs, in: library, metadata: metadata
        )
        guard !Task.isCancelled else { return .empty }
        let scope = AccountScope(session: session)
        let report = await diskStore.refreshChangedArtwork(
            albums: albums,
            artists: artists,
            downloadedTargets: downloadedTargets,
            session: session,
            client: client,
            maxConcurrent: maxConcurrent
        )
        applyWarmReport(report, scope: scope)
        return report
    }

    /// Warms an explicit list of album and/or artist artwork targets durably on disk.
    @discardableResult
    func warmArtwork(
        targets: [OfflineArtworkTarget],
        session: JellyfinSession,
        client: JellyfinClient,
        maxConcurrent: Int = 4
    ) async -> OfflineArtworkWarmReport {
        let scope = AccountScope(session: session)
        let report = await diskStore.warm(
            targets: targets,
            session: session,
            client: client,
            maxConcurrent: maxConcurrent
        )
        applyWarmReport(report, scope: scope)
        return report
    }

    // MARK: - Palette Extraction

    func loadPalette(
        for albumID: String,
        image: PlatformImage?,
        session: JellyfinSession?,
        scope explicitScope: AccountScope? = nil
    ) async -> AlbumArtworkColorPalette? {
        let key = paletteKey(albumID: albumID, session: session, explicitScope: explicitScope)
        if let cached = palettes[key], image == nil || cached.image === image {
            return cached.colors
        }
        let generation = activeGeneration
        let revision = cacheRevision
        guard let image, let cgImage = Self.cgImage(from: image) else {
            return nil
        }
        let extracted = await Task.detached(priority: .utility) {
            AlbumArtworkColorPalette.extract(from: cgImage)
        }.value
        guard !Task.isCancelled, generation == activeGeneration,
              revision == cacheRevision, let extracted else { return nil }
        palettes[key] = CachedPalette(image: image, colors: extracted)
        return extracted
    }

    // MARK: - Private Helpers

    private func recordMiss(_ key: MissKey) {
        guard !Task.isCancelled, key.libraryRevision == missRevision else { return }
        if missingImages.count >= 4096 { missingImages.removeFirst() }
        missingImages.insert(key)
    }

    private func applyWarmReport(_ report: OfflineArtworkWarmReport, scope: AccountScope) {
        guard report.didUpdateAny else { return }
        loads.invalidate(reload: true) { $0.scope == scope && report.updatedItemIDs.contains($0.itemID) }
        for itemID in report.updatedItemIDs {
            evictItemMemoryCache(scope: scope, itemID: itemID)
            missingImages = missingImages.filter { !($0.scope == scope && $0.itemID == itemID) }
        }
        cacheRevision = UUID()
    }

    private func resolvedScope(
        session: JellyfinSession?,
        explicitScope: AccountScope?
    ) -> AccountScope? {
        if let explicitScope { return explicitScope }
        if let session { return AccountScope(session: session) }
        return offlineScope ?? activeScope
    }

    private func isStillCurrent(
        scope: AccountScope,
        generation: UUID,
        enforceGeneration: Bool
    ) -> Bool {
        guard !enforceGeneration else {
            return (activeScope == scope || offlineScope == scope) && activeGeneration == generation
        }
        return true
    }

    private func lookupMemoryImage(
        scope: AccountScope,
        itemID: String,
        imageTag: String?,
        pixelSize: Int,
        allowUpscale: Bool
    ) -> PlatformImage? {
        let bucket = normalizedSize(pixelSize)
        let explicitTag = Self.normalizeTag(imageTag)
        let tagCandidates: [String]
        if !explicitTag.isEmpty {
            tagCandidates = [explicitTag]
        } else if let last = lastLoadedTagByItem[ScopedItem(scope: scope, itemID: itemID)], !last.isEmpty {
            tagCandidates = ["", last]
        } else {
            tagCandidates = [""]
        }

        let sizeCandidates: [Int]
        if bucket == 240 {
            sizeCandidates = [240, 600]
        } else if allowUpscale {
            sizeCandidates = [600, 240]
        } else {
            sizeCandidates = [600]
        }
        for tag in tagCandidates {
            for candidateSize in sizeCandidates {
                let key = CacheKey(scope: scope, itemID: itemID, tag: tag, pixelSize: candidateSize)
                if let image = imageCache.object(forKey: key.nsString) {
                    return image
                }
            }
        }
        return nil
    }

    private func storeMemoryImage(
        _ image: PlatformImage,
        scope: AccountScope,
        itemID: String,
        tag: String,
        pixelSize: Int,
        cost: Int
    ) {
        let key = CacheKey(scope: scope, itemID: itemID, tag: tag, pixelSize: pixelSize)
        imageCache.setObject(image, forKey: key.nsString, cost: cost)
        let scopedItem = ScopedItem(scope: scope, itemID: itemID)
        cachedKeysByItem[scopedItem, default: []].insert(key.nsString)
        lastLoadedTagByItem[scopedItem] = tag
    }

    private func evictItemMemoryCache(scope: AccountScope, itemID: String) {
        let scopedItem = ScopedItem(scope: scope, itemID: itemID)
        if let keys = cachedKeysByItem.removeValue(forKey: scopedItem) {
            for key in keys {
                imageCache.removeObject(forKey: key)
            }
        }
        lastLoadedTagByItem.removeValue(forKey: scopedItem)
        let prefix = "\(scope.storageKey)|jf:\(itemID)"
        palettes.removeValue(forKey: prefix)
    }

    private func evictMemoryEntries(for scope: AccountScope) {
        loads.invalidate { $0.scope == scope }
        for (scopedItem, keys) in cachedKeysByItem where scopedItem.scope == scope {
            for key in keys {
                imageCache.removeObject(forKey: key)
            }
        }
        cachedKeysByItem = cachedKeysByItem.filter { $0.key.scope != scope }
        lastLoadedTagByItem = lastLoadedTagByItem.filter { $0.key.scope != scope }
        missingImages = missingImages.filter { $0.scope != scope }
        let prefix = "\(scope.storageKey)|"
        palettes = palettes.filter { !$0.key.hasPrefix(prefix) }
    }

    private func decodeFallbackIfPresent(
        _ data: Data?, bucketSize: Int,
        scope: AccountScope,
        generation: UUID,
        enforceGeneration: Bool
    ) async -> PlatformImage? {
        guard let data, !Task.isCancelled else { return nil }
        guard let cgImage = await Task.detached(priority: .userInitiated, operation: {
            ArtworkResponse.thumbnail(data, pixelSize: bucketSize)
        }).value else {
            return nil
        }
        guard !Task.isCancelled,
              isStillCurrent(scope: scope, generation: generation, enforceGeneration: enforceGeneration) else {
            return nil
        }
        return Self.platformImage(from: cgImage)
    }

    nonisolated private static func fetchAndDecodeImage(
        request: URLRequest,
        transport: any HTTPTransport,
        bucketSize: Int
    ) async throws -> (cgImage: CGImage?, data: Data?, notFound: Bool) {
        let (data, response) = try await ArtworkResponse.read(request, using: transport)
        try Task.checkCancellation()
        guard (200...299).contains(response.statusCode), !data.isEmpty else {
            return (nil, nil, response.statusCode == 404)
        }
        let cgImage = await Task.detached(priority: .userInitiated) {
            ArtworkResponse.thumbnail(data, pixelSize: bucketSize)
        }.value
        guard let cgImage else {
            return (nil, nil, true)
        }
        return (cgImage, data, false)
    }

    private func clearRemoteCache() {
        loads.invalidate()
        imageCache.removeAllObjects()
        cachedKeysByItem.removeAll()
        lastLoadedTagByItem.removeAll()
        missingImages.removeAll()
        palettes = palettes.filter { $0.key.hasPrefix("bundled|") }
        cacheRevision = UUID()
    }

    private func normalizedSize(_ requested: Int) -> Int {
        OfflineArtworkTarget.normalizedBucketSize(requested)
    }

    private static func normalizeTag(_ raw: String?) -> String {
        raw?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
    }

    private func paletteKey(
        albumID: String,
        session: JellyfinSession?,
        explicitScope: AccountScope? = nil
    ) -> String {
        if bundledImage(for: albumID) != nil {
            return "bundled|\(albumID)"
        }
        if let scope = resolvedScope(session: session, explicitScope: explicitScope) {
            return "\(scope.storageKey)|\(albumID)"
        }
        return "local|\(albumID)"
    }

    private static func platformImage(from cgImage: CGImage) -> PlatformImage {
        #if os(iOS)
        UIImage(cgImage: cgImage)
        #elseif os(macOS)
        NSImage(cgImage: cgImage, size: NSSize(width: cgImage.width, height: cgImage.height))
        #endif
    }

    private static func cgImage(from image: PlatformImage) -> CGImage? {
        #if os(iOS)
        image.cgImage
        #elseif os(macOS)
        var rect = CGRect(origin: .zero, size: image.size)
        return image.cgImage(forProposedRect: &rect, context: nil, hints: nil)
        #else
        nil
        #endif
    }
}
