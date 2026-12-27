#if canImport(CoreSpotlight)
import CoreSpotlight
#endif
import Foundation
import ImageIO
import Observation
import ToccataCore
import UniformTypeIdentifiers
#if os(iOS)
import UIKit
#elseif os(macOS)
import AppKit
#endif

/// Real CoreSpotlight indexer for Toccata's active account library across iOS, iPadOS, and macOS.
///
/// Guarantees:
/// - Indexes only eligible (non-excluded) albums, artists, playlists, and songs from the active account.
/// - Scopes every item and domain to `AccountScope.storageKey` (never exposing hostnames, tokens,
///   or raw server/user identifiers).
/// - Incrementally deletes newly ignored tracks or disabled libraries on preference changes.
/// - Purges the departing account's Spotlight domain on account switch and deletes all indexed
///   Toccata items on sign-out.
@MainActor
final class SpotlightIndexer {
    static let shared = SpotlightIndexer()

    private nonisolated static let stateURL = URL.cachesDirectory
        .appending(path: "Toccata/Spotlight/index-state.json")
    private var checkpoint: SpotlightCheckpoint?

    private var debounceTask: Task<Void, Never>?
    private var activeOperationTask: Task<Bool, Never>?
    private var operationGeneration: UInt64 = 0
    private var isObservingMusic = false
    // MARK: - Index lifecycle

    /// Begins observing `MusicModel` library revisions, account switches, and sign-out state
    /// to keep CoreSpotlight synchronized automatically. Safe to call multiple times.
    func startObserving(_ music: MusicModel = .shared) {
        guard !isObservingMusic else { return }
        isObservingMusic = true
        observeLoop(music)
    }

    /// Schedules a debounced differential Spotlight sync against `music`'s active visible library.
    /// Call after library sync completion, visibility preference updates, or account activation.
    func synchronize(with music: MusicModel = .shared, debounce: Duration = .milliseconds(400)) {
        debounceTask?.cancel()
        if music.signingOut || music.libraryScope == nil {
            debounceTask = Task { @MainActor [weak self] in
                guard !Task.isCancelled else { return }
                await self?.clearAllIndexedItems()
            }
            return
        }
        debounceTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: debounce)
            guard !Task.isCancelled else { return }
            await self?.synchronizeNow(with: music)
        }
    }

    /// Immediately runs a differential CoreSpotlight sync against `music`'s active visible library.
    func synchronizeNow(with music: MusicModel = .shared) async {
        debounceTask?.cancel()
        debounceTask = nil

        if music.signingOut || music.libraryScope == nil {
            await clearAllIndexedItems()
            return
        }

        // A restored identity can precede its cached catalog. Do not index the
        // demonstration library or drop existing results while it is loading.
        guard let revision = music.catalog?.revision, music.libraryScope == music.librarySync.activeScope else { return }
        let snapshot = SystemActionsCoordinator(music: music).makeLibrarySnapshot()
        let inputs = SpotlightCheckpoint.Inputs(
            account: music.accountGeneration, revision: revision,
            preferences: music.libraryPreferences.preferences, membership: music.libraryPreferences.membership
        )
        let generation = nextGeneration()
        let priorTask = activeOperationTask
        let task = Task { @MainActor [weak self] in
            _ = await priorTask?.value
            guard let self, self.operationGeneration == generation else { return false }
            let cached = self.checkpoint
            let plan = await Task.detached(priority: .utility) {
                SpotlightCheckpoint.plan(previous: cached ?? SpotlightCheckpoint.load(at: Self.stateURL),
                                         snapshot: snapshot, inputs: inputs)
            }.value
            guard self.operationGeneration == generation, !Task.isCancelled, !music.signingOut,
                  music.libraryScope.map({ AccountScope(libraryScope: $0) }) == snapshot.accountScope else { return false }
            guard plan.needsWrite else {
                self.checkpoint = plan.next
                return true
            }

            let images = self.captureCachedThumbnails(
                for: [plan.catalogDiff?.upsertRecords ?? [], plan.playlistDiff.upsertRecords].joined(), music: music
            )
            let thumbnails = await Task.detached(priority: .utility) {
                images.compactMapValues { Self.encodeThumbnailJPEG($0, maxDimension: 180) }
            }.value
            guard self.operationGeneration == generation, !Task.isCancelled, !music.signingOut,
                  music.libraryScope.map({ AccountScope(libraryScope: $0) }) == snapshot.accountScope else { return false }
            // Subsequent operations await this task, including its on-disk checkpoint.
            // If a write is interrupted, the next sync rebuilds from the current library.
            let success = await Self.applyDiffToSystemIndex(plan, thumbnailsByAlbumID: thumbnails)
            self.checkpoint = success ? plan.next : nil
            return success
        }
        activeOperationTask = task
        _ = await task.value
    }

    /// Erase this app's searchable items before completing sign-out.
    func clearAllIndexedItems() async {
        debounceTask?.cancel()
        debounceTask = nil
        _ = nextGeneration()
        let priorTask = activeOperationTask
        priorTask?.cancel()
        let task = Task { @MainActor [weak self] in
            _ = await priorTask?.value
            self?.checkpoint = nil
            try? SpotlightCheckpoint.invalidate(at: Self.stateURL)
            try? FileManager.default.removeItem(at: Self.stateURL)
            #if canImport(CoreSpotlight)
            try? await CSSearchableIndex.default().deleteAllSearchableItems()
            #endif
            return true
        }
        activeOperationTask = task
        _ = await task.value
    }

    func deleteStaleDomain(scopeStorageKey: String, music: MusicModel) async -> Bool {
        #if canImport(CoreSpotlight)
        let priorTask = activeOperationTask
        let task = Task { @MainActor in
            _ = await priorTask?.value
            guard !Task.isCancelled,
                  music.libraryScope.map({ AccountScope(libraryScope: $0).storageKey }) != scopeStorageKey else { return false }
            let domain = SpotlightItemIdentifier.domainIdentifier(forScopeStorageKey: scopeStorageKey)
            do {
                // A stale link can arrive before the new account has indexed.
                // Never reuse a checkpoint for a domain we are about to delete.
                let cached = self.checkpoint
                let matches = await Task.detached(priority: .utility) {
                    (cached?.scopeStorageKey ?? SpotlightCheckpoint.savedScope(at: Self.stateURL)) == scopeStorageKey
                }.value
                guard !Task.isCancelled,
                      music.libraryScope.map({ AccountScope(libraryScope: $0).storageKey }) != scopeStorageKey else { return false }
                if matches {
                    self.checkpoint = nil
                    try SpotlightCheckpoint.invalidate(at: Self.stateURL)
                }
                try await CSSearchableIndex.default().deleteSearchableItems(withDomainIdentifiers: [domain])
                return true
            } catch {
                return false
            }
        }
        activeOperationTask = task
        return await task.value
        #else
        return false
        #endif
    }

    // MARK: - Observation Loop

    private func observeLoop(_ music: MusicModel) {
        synchronize(with: music)
        withObservationTracking {
            _ = music.accountGeneration
            // The uncapped index does not rank by favorites. Observe the actual catalog
            // and visibility inputs so a local heart toggle need not rebuild every record.
            _ = music.catalog?.revision
            _ = music.libraryPreferences.preferences
            _ = music.libraryPreferences.membership
            _ = music.libraryEditing.activeScope
            _ = music.signingOut
            _ = music.libraryScope
            _ = music.librarySync.activeScope
            _ = music.libraryEditing.playlistSnapshots
            _ = music.libraryEditing.serverPlaylists
            _ = music.libraryEditing.deletedPlaylistIDs
        } onChange: { [weak self, weak music] in
            Task { @MainActor [weak self, weak music] in
                guard let self, let music, self.isObservingMusic else { return }
                self.observeLoop(music)
            }
        }
    }

    // MARK: - Cached Thumbnail Lookup (No Network Fetches)

    private func captureCachedThumbnails(
        for records: some Sequence<SpotlightIndexRecord>,
        music: MusicModel
    ) -> [String: CGImage] {
        var albumIDs = Set<String>()
        // Thumbnails are optional. Bound UIKit/AppKit work on the main actor during full imports.
        for record in records {
            if albumIDs.count >= 64 { break }
            if let albumID = record.artworkAlbumID {
                albumIDs.insert(albumID)
            }
        }
        guard !albumIDs.isEmpty else { return [:] }

        var thumbnails: [String: CGImage] = [:]
        for albumID in albumIDs {
            let image: PlatformImage? = AlbumArtworkStore.shared.bundledImage(for: albumID)
                ?? AlbumArtworkStore.shared.cachedImage(
                    for: albumID,
                    session: music.jellyfinSession,
                    imageTag: music.primaryImageTag(for: albumID),
                    pixelSize: 240
                )
            if let image {
                thumbnails[albumID] = Self.cgImage(image)
            }
        }
        return thumbnails
    }

    private static func cgImage(_ image: PlatformImage) -> CGImage? {
        #if os(iOS)
        guard let cgImage = image.cgImage else { return nil }
        #elseif os(macOS)
        var rect = CGRect(origin: .zero, size: image.size)
        guard let cgImage = image.cgImage(forProposedRect: &rect, context: nil, hints: nil) else { return nil }
        #endif

        return cgImage
    }

    private nonisolated static func encodeThumbnailJPEG(_ cgImage: CGImage, maxDimension: Int) -> Data? {
        let data = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(
            data as CFMutableData,
            UTType.jpeg.identifier as CFString,
            1,
            nil
        ) else {
            return nil
        }
        let options: [CFString: Any] = [
            kCGImageDestinationLossyCompressionQuality: 0.72,
            kCGImageDestinationImageMaxPixelSize: maxDimension
        ]
        CGImageDestinationAddImage(destination, cgImage, options as CFDictionary)
        guard CGImageDestinationFinalize(destination) else { return nil }
        return data as Data
    }

    // MARK: - CoreSpotlight Bridge

    private nonisolated static func applyDiffToSystemIndex(
        _ plan: SpotlightCheckpoint.Plan,
        thumbnailsByAlbumID: [String: Data]
    ) async -> Bool {
        #if canImport(CoreSpotlight)
        guard CSSearchableIndex.isIndexingAvailable() else { return false }
        let index = CSSearchableIndex.default()

        do {
            try SpotlightCheckpoint.invalidate(at: stateURL)
            if plan.rebuild || plan.playlistDiff.deleteAllItems {
                try await index.deleteAllSearchableItems()
            } else if !plan.playlistDiff.deleteDomainIdentifiers.isEmpty {
                try await index.deleteSearchableItems(withDomainIdentifiers: plan.playlistDiff.deleteDomainIdentifiers)
            }
            for diff in [plan.catalogDiff, plan.playlistDiff].compactMap({ $0 }) {
                if !diff.deleteUniqueIdentifiers.isEmpty {
                    try await index.deleteSearchableItems(withIdentifiers: diff.deleteUniqueIdentifiers)
                }
                let batchSize = 250
                var start = 0
                while start < diff.upsertRecords.count {
                    try Task.checkCancellation()
                    let end = min(start + batchSize, diff.upsertRecords.count)
                    let batch = diff.upsertRecords[start..<end].map { record in
                        makeSearchableItem(from: record, thumbnailData: record.artworkAlbumID.flatMap { thumbnailsByAlbumID[$0] })
                    }
                    try await index.indexSearchableItems(batch)
                    start = end
                }
            }
            try Task.checkCancellation()
            try plan.save(at: stateURL)
            return true
        } catch {
            return false
        }
        #else
        return false
        #endif
    }

    #if canImport(CoreSpotlight)
    private nonisolated static func makeSearchableItem(
        from record: SpotlightIndexRecord,
        thumbnailData: Data?
    ) -> CSSearchableItem {
        let contentType: UTType = switch record.kind {
        case .song, .album: .audio
        case .artist, .playlist: .content
        }
        let attributes = CSSearchableItemAttributeSet(contentType: contentType)
        attributes.title = record.title
        attributes.displayName = record.title
        attributes.contentDescription = record.subtitle
        attributes.artist = record.artistName
        attributes.album = record.albumTitle
        attributes.musicalGenre = record.genres.first
        attributes.keywords = record.keywords
        if let duration = record.durationSeconds, duration > 0 {
            attributes.duration = NSNumber(value: duration)
        }
        if let thumbnailData {
            attributes.thumbnailData = thumbnailData
        }
        // Open through the scoped continuation identifier rather than a public app link.
        attributes.relatedUniqueIdentifier = record.uniqueIdentifier

        let item = CSSearchableItem(
            uniqueIdentifier: record.uniqueIdentifier,
            domainIdentifier: record.domainIdentifier,
            attributeSet: attributes
        )
        // Re-indexed on sync; keep items valid for 30 days between refreshes.
        item.expirationDate = Date().addingTimeInterval(60 * 60 * 24 * 30)
        return item
    }
    #endif

    // MARK: - Persistence Helpers

    private func nextGeneration() -> UInt64 {
        operationGeneration &+= 1
        return operationGeneration
    }
}
