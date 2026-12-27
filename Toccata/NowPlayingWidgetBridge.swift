import CoreGraphics
import Foundation
import ToccataCore
#if canImport(WidgetKit)
import WidgetKit
#endif
#if os(iOS)
import UIKit
#elseif os(macOS)
import AppKit
#endif

/// App-side publisher writing account-isolated Now Playing snapshots and downscaled artwork
/// to the shared App Group container and requesting WidgetKit timeline reloads when needed.
@MainActor
final class NowPlayingWidgetBridge {
    let store: NowPlayingWidgetSnapshotStore

    private var artworkEncodingTask: Task<Void, Never>?
    private var lastSubmittedArtworkKey: NowPlayingArtworkKey?
    private var lastSubmittedGuard: SystemMediaWriteGuard?
    private var cachedArtworkImageByKey: (key: NowPlayingArtworkKey, image: PlatformImage)?

    init(
        epochTracker: SessionEpochTracker,
        directoryURL: URL? = nil,
        bundle: Bundle = .main,
        onTimelineReloadNeeded: (@Sendable () -> Void)? = nil
    ) {
        let reloadHandler = onTimelineReloadNeeded ?? Self.defaultTimelineReloader
        if let directoryURL {
            self.store = NowPlayingWidgetSnapshotStore(
                directoryURL: directoryURL,
                epochTracker: epochTracker,
                onTimelineReloadNeeded: reloadHandler
            )
        } else {
            self.store = NowPlayingWidgetSnapshotStore.sharedFromBundle(
                bundle: bundle,
                epochTracker: epochTracker,
                onTimelineReloadNeeded: reloadHandler
            )
        }
    }

    init(store: NowPlayingWidgetSnapshotStore) {
        self.store = store
    }

    deinit {
        artworkEncodingTask?.cancel()
    }

    /// Publishes the latest `NowPlayingTrackState` to the shared widget store.
    @discardableResult
    func publish(
        state: NowPlayingTrackState,
        writeGuard: SystemMediaWriteGuard,
        now: Date = Date()
    ) -> Bool {
        if lastSubmittedArtworkKey != state.artworkKey || lastSubmittedGuard != writeGuard {
            artworkEncodingTask?.cancel()
            artworkEncodingTask = nil
            lastSubmittedArtworkKey = nil
            lastSubmittedGuard = nil
        }

        let snapshot = NowPlayingWidgetSnapshot(
            state: state,
            artworkFilename: nil,
            palette: nil,
            updatedAt: now
        )
        let published = store.publish(
            snapshot,
            artworkData: nil,
            writeGuard: writeGuard,
            preserveExistingArtworkIfSameKey: true
        )

        if published,
           let cached = cachedArtworkImageByKey,
           cached.key == state.artworkKey,
           (lastSubmittedArtworkKey != state.artworkKey || lastSubmittedGuard != writeGuard) {
            publishArtwork(cached.image, for: state.artworkKey, writeGuard: writeGuard)
        }
        return published
    }

    /// Encodes `image` off the main thread into bounded widget-safe JPEG bytes and attaches it
    /// to the active snapshot only if `writeGuard` and `artworkKey` remain current.
    func publishArtwork(
        _ image: PlatformImage,
        for artworkKey: NowPlayingArtworkKey,
        writeGuard: SystemMediaWriteGuard
    ) {
        guard store.snapshotFileURL != nil else { return }
        cachedArtworkImageByKey = (artworkKey, image)
        if lastSubmittedArtworkKey == artworkKey && lastSubmittedGuard == writeGuard {
            return
        }

        artworkEncodingTask?.cancel()
        lastSubmittedArtworkKey = artworkKey
        lastSubmittedGuard = writeGuard

        guard let cgImage = Self.extractCGImage(from: image) else { return }
        let store = self.store
        let digest = artworkKey.opaqueDigest

        artworkEncodingTask = Task.detached(priority: .utility) {
            _ = store.attachArtwork(cgImage, forArtworkKey: digest, writeGuard: writeGuard)
        }
    }

    /// Purges any on-disk widget artifacts from a previous account or stale epoch on account activation.
    func handleAccountActivated(scope: AccountScope?, epoch: UInt64) {
        artworkEncodingTask?.cancel()
        artworkEncodingTask = nil
        lastSubmittedArtworkKey = nil
        lastSubmittedGuard = nil
        cachedArtworkImageByKey = nil
        store.purgeStaleArtifacts(forActiveAccountStorageKey: scope?.storageKey, epoch: epoch)
    }

    /// Clears all persisted widget snapshots and artwork on sign-out and reloads WidgetKit timelines.
    func clearAll(advanceEpochFloorTo epochFloor: UInt64? = nil) {
        artworkEncodingTask?.cancel()
        artworkEncodingTask = nil
        lastSubmittedArtworkKey = nil
        lastSubmittedGuard = nil
        cachedArtworkImageByKey = nil
        store.clearAll(advanceEpochFloorTo: epochFloor, forceTimelineReload: true)
    }

    // MARK: - Helpers

    private static let defaultTimelineReloader: @Sendable () -> Void = {
        #if canImport(WidgetKit)
        WidgetCenter.shared.reloadTimelines(ofKind: NowPlayingWidgetKind.nowPlaying)
        #endif
    }

    private static func extractCGImage(from image: PlatformImage) -> CGImage? {
        #if os(iOS)
        if let cgImage = image.cgImage {
            return cgImage
        }
        guard image.size.width > 0, image.size.height > 0 else { return nil }
        let renderer = UIGraphicsImageRenderer(size: image.size)
        return renderer.image { _ in
            image.draw(at: .zero)
        }.cgImage
        #elseif os(macOS)
        return image.cgImage(forProposedRect: nil, context: nil, hints: nil)
        #else
        return nil
        #endif
    }
}
