import Foundation
import ToccataCore

/// Unified app-side coordinator connecting `MusicModel` to `MPNowPlayingInfoCenter`,
/// `MPRemoteCommandCenter`, and the shared App Group `NowPlayingWidget` store.
///
/// `MusicModel` owns playback, lifecycle, and account transitions and calls into
/// this coordinator on playback updates, favorite changes, account switches, and sign-out.
@MainActor
final class SystemMediaCoordinator {
    let nowPlaying: NowPlayingController
    let widgetBridge: NowPlayingWidgetBridge

    private var publication: (state: NowPlayingTrackState, date: Date)?
    private var activeWriteGuard: SystemMediaWriteGuard?
    private var activeArtworkKey: NowPlayingArtworkKey?

    var loadArtwork: (@MainActor (NowPlayingController.ArtworkRequest) async -> PlatformImage?)? {
        didSet {
            nowPlaying.loadArtworkForRequest = loadArtwork
        }
    }

    init(
        handlers: NowPlayingController.Handlers,
        epochTracker: SessionEpochTracker,
        widgetDirectoryURL: URL? = nil,
        bundle: Bundle = .main,
        onWidgetTimelineReload: (@Sendable () -> Void)? = nil
    ) {
        self.nowPlaying = NowPlayingController(handlers: handlers)
        self.widgetBridge = NowPlayingWidgetBridge(
            epochTracker: epochTracker,
            directoryURL: widgetDirectoryURL,
            bundle: bundle,
            onTimelineReloadNeeded: onWidgetTimelineReload
        )

        nowPlaying.onArtworkLoaded = { [weak self] key, image in
            guard let self,
                  self.activeArtworkKey == key,
                  let writeGuard = self.activeWriteGuard else {
                return
            }
            self.widgetBridge.publishArtwork(image, for: key, writeGuard: writeGuard)
        }
    }

    /// Synchronizes Lock Screen, Control Center, Mac media controls, and the Now Playing widget
    /// from the shared player's real queue, engine, favorite, and session state.
    func sync(
        queue: PlaybackQueue,
        engineState: PlaybackEngineSnapshot.State,
        overrideDuration: Double? = nil,
        favoriteState: NowPlayingFavoriteState,
        imageTag: String?,
        accountScope: AccountScope?,
        writeGuard: SystemMediaWriteGuard,
        engineTick: Bool = false,
        now: Date = Date()
    ) {
        guard let state = NowPlayingTrackState.from(
            queue: queue,
            engineState: engineState,
            overrideDuration: overrideDuration,
            favoriteState: favoriteState,
            imageTag: imageTag,
            accountScope: accountScope,
            sessionEpoch: writeGuard.epoch
        ) else {
            clearForSignOut()
            return
        }

        // Explicit queue actions (including short seeks) always publish immediately.
        if engineTick, activeWriteGuard == writeGuard, let publication,
           state.isProjectedProgress(from: publication.state, after: now.timeIntervalSince(publication.date)) {
            return
        }
        publication = (state, now)
        activeWriteGuard = writeGuard
        activeArtworkKey = state.artworkKey

        nowPlaying.update(state, now: now)
        widgetBridge.publish(state: state, writeGuard: writeGuard, now: now)
    }

    /// Derives the real favorite state for a song in `MusicModel`.
    ///
    /// - Jellyfin tracks require an active online session to toggle favorites remotely; when offline
    ///   the cached favorite remains visible and the toggle is disabled.
    /// - Local tracks support toggling local favorite state.
    static func favoriteState(
        for song: Song,
        favorites: Set<Song.ID>,
        hasOnlineSession: Bool,
        isPendingRemoteFavorite: Bool
    ) -> NowPlayingFavoriteState {
        let isFav = favorites.contains(song.id)
        if song.track.jellyfinID != nil {
            guard hasOnlineSession else {
                return .readOnly(currentlyFavorite: isFav)
            }
            if isPendingRemoteFavorite {
                return .pending(currentlyFavorite: isFav)
            }
            return isFav ? .favorite : .notFavorite
        }
        return isFav ? .favorite : .notFavorite
    }

    /// Purges stale disk snapshots belonging to a prior account when a new session activates.
    func handleAccountActivated(scope: AccountScope?, epoch: UInt64) {
        publication = nil
        activeWriteGuard = nil
        activeArtworkKey = nil
        nowPlaying.clear()
        widgetBridge.handleAccountActivated(scope: scope, epoch: epoch)
    }

    /// Clears system Now Playing metadata, disables remote commands, and purges shared widget storage.
    func clearForSignOut(advanceEpochFloorTo epochFloor: UInt64? = nil) {
        publication = nil
        activeWriteGuard = nil
        activeArtworkKey = nil
        nowPlaying.clear()
        widgetBridge.clearAll(advanceEpochFloorTo: epochFloor)
    }

    /// Tears down all remote command registrations and cancels in-flight artwork tasks.
    func invalidate() {
        publication = nil
        activeWriteGuard = nil
        activeArtworkKey = nil
        nowPlaying.invalidate()
    }
}
