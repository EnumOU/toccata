import Foundation
import MediaPlayer
import os
import ToccataCore
#if os(iOS)
import UIKit
#elseif os(macOS)
import AppKit
#endif

/// Synchronizes `MPNowPlayingInfoCenter` and `MPRemoteCommandCenter` across iPhone, iPad, and Mac
/// so Lock Screen, Control Center, and media keys stay in sync with `MusicModel.shared.queue`.
@MainActor
final class NowPlayingController {
    struct Handlers {
        let play: @MainActor () -> Void
        let pause: @MainActor () -> Void
        let togglePlayPause: @MainActor () -> Void
        let nextTrack: @MainActor () -> Void
        let previousTrack: @MainActor () -> Void
        let seek: @MainActor (Double) -> Void
        let replayQueue: (@MainActor () -> Void)?
        let setFavorite: (@MainActor (Bool) -> Void)?
        let setRepeatMode: (@MainActor (PlaybackQueue.RepeatMode) -> Void)?
        let setShuffle: (@MainActor (Bool) -> Void)?
        let stop: (@MainActor () -> Void)?

        init(
            play: @escaping @MainActor () -> Void,
            pause: @escaping @MainActor () -> Void,
            togglePlayPause: @escaping @MainActor () -> Void,
            nextTrack: @escaping @MainActor () -> Void,
            previousTrack: @escaping @MainActor () -> Void,
            seek: @escaping @MainActor (Double) -> Void,
            replayQueue: (@MainActor () -> Void)? = nil,
            setFavorite: (@MainActor (Bool) -> Void)? = nil,
            setRepeatMode: (@MainActor (PlaybackQueue.RepeatMode) -> Void)? = nil,
            setShuffle: (@MainActor (Bool) -> Void)? = nil,
            stop: (@MainActor () -> Void)? = nil
        ) {
            self.play = play
            self.pause = pause
            self.togglePlayPause = togglePlayPause
            self.nextTrack = nextTrack
            self.previousTrack = previousTrack
            self.seek = seek
            self.replayQueue = replayQueue
            self.setFavorite = setFavorite
            self.setRepeatMode = setRepeatMode
            self.setShuffle = setShuffle
            self.stop = stop
        }
    }

    struct ArtworkRequest: Hashable, Sendable {
        let key: NowPlayingArtworkKey
        let albumID: String
        let imageTag: String?
        let fallbackTrackID: String?
    }

    private struct SharedCommandState: Sendable {
        var activeState: NowPlayingTrackState?
        var capabilities: NowPlayingCommandCapabilities = .disabled
        var isInvalidated = false
    }

    private final class CommandRegistrations: @unchecked Sendable {
        private let lock = NSLock()
        private var entries: [(MPRemoteCommand, Any)] = []

        func record(command: MPRemoteCommand, token: Any) {
            lock.lock()
            entries.append((command, token))
            lock.unlock()
        }

        func removeAll() {
            lock.lock()
            let current = entries
            entries.removeAll()
            lock.unlock()
            for (command, token) in current {
                command.removeTarget(token)
                command.isEnabled = false
            }
        }
    }

    private let handlers: Handlers
    private let sharedCommandState = OSAllocatedUnfairLock(initialState: SharedCommandState())
    private let registrations = CommandRegistrations()

    private var activeState: NowPlayingTrackState?
    private var positionPublishedAt: Date?
    private var lastArtworkKey: NowPlayingArtworkKey?
    private var cachedArtwork: MPMediaItemArtwork?
    private var artworkTask: Task<Void, Never>?
    private var artworkEpoch: UInt64 = 0

    /// Scoped artwork loader receiving album ID, image tag, and fallback track ID.
    var loadArtworkForRequest: (@MainActor (ArtworkRequest) async -> PlatformImage?)?
    /// Notified whenever a fresh artwork image is resolved for the currently active track.
    var onArtworkLoaded: (@MainActor (NowPlayingArtworkKey, PlatformImage) -> Void)?

    init(handlers: Handlers) {
        self.handlers = handlers
        registerCommands()
        applyCapabilities(.disabled, state: nil)
    }

    deinit {
        artworkTask?.cancel()
        sharedCommandState.withLock {
            $0.activeState = nil
            $0.capabilities = .disabled
            $0.isInvalidated = true
        }
        registrations.removeAll()
    }

    /// Updates `MPNowPlayingInfoCenter` and `MPRemoteCommandCenter` from real playback, favorite, and queue state.
    func update(_ state: NowPlayingTrackState, now: Date = Date()) {
        guard !sharedCommandState.withLock({ $0.isInvalidated }) else { return }

        activeState = state
        positionPublishedAt = now
        let capabilities = state.capabilities(
            hasFavoriteHandler: handlers.setFavorite != nil,
            hasRepeatHandler: handlers.setRepeatMode != nil,
            hasShuffleHandler: handlers.setShuffle != nil,
            hasStopHandler: handlers.stop != nil
        )
        let commandsChanged = sharedCommandState.withLock { shared in
            let changed = shared.capabilities != capabilities
                || shared.activeState?.repeatMode != state.repeatMode
                || shared.activeState?.isShuffled != state.isShuffled
            shared.activeState = state
            shared.capabilities = capabilities
            return changed
        }

        let descriptor = NowPlayingInfoDescriptor(state: state)
        var info = buildNowPlayingInfo(from: descriptor)

        requestArtworkIfNeeded(for: state.artworkKey)
        if let artwork = cachedArtwork {
            info[MPMediaItemPropertyArtwork] = artwork
        }

        let center = MPNowPlayingInfoCenter.default()
        center.nowPlayingInfo = info
        #if os(macOS)
        center.playbackState = mapCenterPlaybackState(descriptor.centerPlaybackState)
        #endif
        if commandsChanged { applyCapabilities(capabilities, state: state) }
    }

    /// Clears Now Playing metadata, cancels pending artwork work, and disables system remote commands.
    func clear() {
        artworkTask?.cancel()
        artworkTask = nil
        artworkEpoch &+= 1
        activeState = nil
        positionPublishedAt = nil
        lastArtworkKey = nil
        cachedArtwork = nil

        sharedCommandState.withLock {
            $0.activeState = nil
            $0.capabilities = .disabled
        }

        let center = MPNowPlayingInfoCenter.default()
        center.nowPlayingInfo = nil
        #if os(macOS)
        center.playbackState = .stopped
        #endif
        applyCapabilities(.disabled, state: nil)
    }

    /// Tears down all `MPRemoteCommandCenter` target registrations and clears system media state.
    func invalidate() {
        clear()
        sharedCommandState.withLock { $0.isInvalidated = true }
        registrations.removeAll()
    }

    // MARK: - Command Registration & Dispatch

    private func registerCommands() {
        let commandCenter = MPRemoteCommandCenter.shared()

        let playToken = commandCenter.playCommand.addTarget { @Sendable [weak self] _ in
            self?.handleCommand(.play) ?? .noActionableNowPlayingItem
        }
        registrations.record(command: commandCenter.playCommand, token: playToken)

        let pauseToken = commandCenter.pauseCommand.addTarget { @Sendable [weak self] _ in
            self?.handleCommand(.pause) ?? .noActionableNowPlayingItem
        }
        registrations.record(command: commandCenter.pauseCommand, token: pauseToken)

        let toggleToken = commandCenter.togglePlayPauseCommand.addTarget { @Sendable [weak self] _ in
            self?.handleCommand(.togglePlayPause) ?? .noActionableNowPlayingItem
        }
        registrations.record(command: commandCenter.togglePlayPauseCommand, token: toggleToken)

        let nextToken = commandCenter.nextTrackCommand.addTarget { @Sendable [weak self] _ in
            self?.handleCommand(.nextTrack) ?? .noActionableNowPlayingItem
        }
        registrations.record(command: commandCenter.nextTrackCommand, token: nextToken)

        let previousToken = commandCenter.previousTrackCommand.addTarget { @Sendable [weak self] _ in
            self?.handleCommand(.previousTrack) ?? .noActionableNowPlayingItem
        }
        registrations.record(command: commandCenter.previousTrackCommand, token: previousToken)

        let seekToken = commandCenter.changePlaybackPositionCommand.addTarget { @Sendable [weak self] event in
            guard let positionEvent = event as? MPChangePlaybackPositionCommandEvent else {
                return .commandFailed
            }
            return self?.handleCommand(.seek(positionEvent.positionTime)) ?? .noActionableNowPlayingItem
        }
        registrations.record(command: commandCenter.changePlaybackPositionCommand, token: seekToken)

        let favoriteTitle = String(localized: "Favorite")
        commandCenter.likeCommand.localizedTitle = favoriteTitle
        commandCenter.likeCommand.localizedShortTitle = favoriteTitle
        let likeToken = commandCenter.likeCommand.addTarget { @Sendable [weak self] event in
            guard let feedbackEvent = event as? MPFeedbackCommandEvent else {
                return .commandFailed
            }
            return self?.handleCommand(.like(isNegative: feedbackEvent.isNegative)) ?? .noActionableNowPlayingItem
        }
        registrations.record(command: commandCenter.likeCommand, token: likeToken)

        let repeatToken = commandCenter.changeRepeatModeCommand.addTarget { @Sendable [weak self] event in
            guard let repeatEvent = event as? MPChangeRepeatModeCommandEvent else {
                return .commandFailed
            }
            let mode: PlaybackQueue.RepeatMode = switch repeatEvent.repeatType {
            case .off: .off
            case .one: .one
            case .all: .all
            @unknown default: .off
            }
            return self?.handleCommand(.changeRepeatMode(mode)) ?? .noActionableNowPlayingItem
        }
        registrations.record(command: commandCenter.changeRepeatModeCommand, token: repeatToken)

        let shuffleToken = commandCenter.changeShuffleModeCommand.addTarget { @Sendable [weak self] event in
            guard let shuffleEvent = event as? MPChangeShuffleModeCommandEvent else {
                return .commandFailed
            }
            let shuffled = shuffleEvent.shuffleType != .off
            return self?.handleCommand(.changeShuffleMode(shuffled)) ?? .noActionableNowPlayingItem
        }
        registrations.record(command: commandCenter.changeShuffleModeCommand, token: shuffleToken)

        let stopToken = commandCenter.stopCommand.addTarget { @Sendable [weak self] _ in
            self?.handleCommand(.stop) ?? .noActionableNowPlayingItem
        }
        registrations.record(command: commandCenter.stopCommand, token: stopToken)
    }

    private nonisolated func handleCommand(_ input: SystemRemoteCommandInput) -> MPRemoteCommandHandlerStatus {
        let snapshot = sharedCommandState.withLock { $0 }
        guard !snapshot.isInvalidated else {
            return .noActionableNowPlayingItem
        }

        let resolution = SystemRemoteCommandResolver.resolve(
            input,
            state: snapshot.activeState,
            capabilities: snapshot.capabilities
        )

        switch resolution {
        case .noActionableNowPlayingItem:
            return .noActionableNowPlayingItem
        case .commandFailed:
            return .commandFailed
        case let .execute(action):
            Task { @MainActor [weak self] in
                guard let self, let original = snapshot.activeState else { return }
                let latest = self.sharedCommandState.withLock { $0 }
                guard !latest.isInvalidated, let current = latest.activeState,
                      current.sessionEpoch == original.sessionEpoch,
                      current.accountStorageKey == original.accountStorageKey else { return }
                switch action {
                case .setFavorite, .seek, .replayQueue:
                    guard current.trackID == original.trackID,
                          current.queueEntryID == original.queueEntryID else { return }
                default: break
                }
                guard case let .execute(currentAction) = SystemRemoteCommandResolver.resolve(
                    input, state: current, capabilities: latest.capabilities
                ) else { return }
                // A second queued play/pause event must not pause a replay that already started.
                if action == .replayQueue, currentAction != action { return }
                self.executeResolvedAction(currentAction)
            }
            return .success
        }
    }

    private func executeResolvedAction(_ action: SystemRemoteCommandAction) {
        guard !sharedCommandState.withLock({ $0.isInvalidated }), activeState != nil else { return }
        switch action {
        case .play:
            handlers.play()
        case .pause:
            handlers.pause()
        case .togglePlayPause:
            handlers.togglePlayPause()
        case .replayQueue:
            if let replayQueue = handlers.replayQueue {
                replayQueue()
            } else {
                handlers.play()
            }
        case .nextTrack:
            handlers.nextTrack()
        case .previousTrack:
            handlers.previousTrack()
        case let .seek(seconds):
            handlers.seek(seconds)
        case let .setFavorite(isFavorite):
            handlers.setFavorite?(isFavorite)
        case let .setRepeatMode(mode):
            handlers.setRepeatMode?(mode)
        case let .setShuffle(isShuffled):
            handlers.setShuffle?(isShuffled)
        case .stop:
            if let stop = handlers.stop {
                stop()
            } else {
                handlers.pause()
            }
        }
    }

    private func applyCapabilities(
        _ capabilities: NowPlayingCommandCapabilities,
        state: NowPlayingTrackState?
    ) {
        let commandCenter = MPRemoteCommandCenter.shared()
        commandCenter.playCommand.isEnabled = capabilities.canPlay
        commandCenter.pauseCommand.isEnabled = capabilities.canPause
        commandCenter.togglePlayPauseCommand.isEnabled = capabilities.canTogglePlayPause
        commandCenter.nextTrackCommand.isEnabled = capabilities.canNextTrack
        commandCenter.previousTrackCommand.isEnabled = capabilities.canPreviousTrack
        commandCenter.changePlaybackPositionCommand.isEnabled = capabilities.canSeek

        commandCenter.likeCommand.isEnabled = capabilities.canFavorite
        commandCenter.likeCommand.isActive = capabilities.isFavoriteActive

        commandCenter.changeRepeatModeCommand.isEnabled = capabilities.canChangeRepeatMode
        commandCenter.changeRepeatModeCommand.currentRepeatType = switch state?.repeatMode ?? .off {
        case .off: .off
        case .one: .one
        case .all: .all
        }

        commandCenter.changeShuffleModeCommand.isEnabled = capabilities.canChangeShuffleMode
        commandCenter.changeShuffleModeCommand.currentShuffleType = (state?.isShuffled ?? false) ? .items : .off

        commandCenter.stopCommand.isEnabled = capabilities.canStop
    }

    // MARK: - Now Playing Info & Artwork

    private func buildNowPlayingInfo(from descriptor: NowPlayingInfoDescriptor) -> [String: Any] {
        var info: [String: Any] = [
            MPMediaItemPropertyTitle: descriptor.title,
            MPMediaItemPropertyArtist: descriptor.artist,
            MPMediaItemPropertyAlbumTitle: descriptor.albumTitle,
            MPMediaItemPropertyPlaybackDuration: descriptor.duration,
            MPNowPlayingInfoPropertyElapsedPlaybackTime: descriptor.elapsedTime,
            MPNowPlayingInfoPropertyPlaybackRate: descriptor.playbackRate,
            MPNowPlayingInfoPropertyDefaultPlaybackRate: descriptor.defaultPlaybackRate,
            MPNowPlayingInfoPropertyPlaybackQueueIndex: descriptor.queueIndex,
            MPNowPlayingInfoPropertyPlaybackQueueCount: descriptor.queueCount,
            MPNowPlayingInfoPropertyMediaType: MPNowPlayingInfoMediaType.audio.rawValue,
            MPNowPlayingInfoPropertyIsLiveStream: descriptor.isLiveStream,
            MPNowPlayingInfoPropertyExternalContentIdentifier: descriptor.externalContentIdentifier
        ]

        if !descriptor.albumArtist.isEmpty {
            info[MPMediaItemPropertyAlbumArtist] = descriptor.albumArtist
        }
        if descriptor.trackNumber > 0 {
            info[MPMediaItemPropertyAlbumTrackNumber] = descriptor.trackNumber
        }
        if descriptor.trackCount > 0 {
            info[MPMediaItemPropertyAlbumTrackCount] = descriptor.trackCount
        }

        return info
    }

    private func mapCenterPlaybackState(
        _ state: NowPlayingInfoDescriptor.CenterPlaybackState
    ) -> MPNowPlayingPlaybackState {
        switch state {
        case .playing: .playing
        case .paused: .paused
        case .stopped: .stopped
        }
    }

    private func requestArtworkIfNeeded(for key: NowPlayingArtworkKey) {
        guard lastArtworkKey != key else { return }

        artworkTask?.cancel()
        artworkEpoch &+= 1
        let epoch = artworkEpoch
        lastArtworkKey = key
        cachedArtwork = nil

        let request = ArtworkRequest(
            key: key,
            albumID: key.albumID,
            imageTag: key.imageTag,
            fallbackTrackID: key.fallbackTrackID
        )
        let scopedLoader = loadArtworkForRequest

        artworkTask = Task { [weak self] in
            let image = await scopedLoader?(request)

            guard !Task.isCancelled,
                  let self,
                  self.artworkEpoch == epoch,
                  self.lastArtworkKey == key,
                  let state = self.activeState,
                  let image else {
                return
            }

            guard let artwork = Self.makeMediaItemArtwork(from: image) else { return }
            self.cachedArtwork = artwork

            let center = MPNowPlayingInfoCenter.default()
            if var currentInfo = center.nowPlayingInfo {
                if let positionPublishedAt = self.positionPublishedAt, state.effectivePlaybackRate > 0 {
                    let elapsedSincePublish = max(0, Date().timeIntervalSince(positionPublishedAt))
                    currentInfo[MPNowPlayingInfoPropertyElapsedPlaybackTime] = min(
                        state.duration, state.elapsed + elapsedSincePublish * state.effectivePlaybackRate
                    )
                }
                currentInfo[MPMediaItemPropertyArtwork] = artwork
                center.nowPlayingInfo = currentInfo
            }

            self.onArtworkLoaded?(key, image)
        }
    }

    private static func makeMediaItemArtwork(from image: PlatformImage) -> MPMediaItemArtwork? {
        // MediaPlayer may invoke the request handler off the main thread.
        #if os(iOS)
        return MPMediaItemArtwork(boundsSize: image.size) { @Sendable _ in image }
        #elseif os(macOS)
        guard let pixels = image.cgImage(forProposedRect: nil, context: nil, hints: nil) else {
            return nil
        }
        let size = image.size
        return MPMediaItemArtwork(boundsSize: size) { @Sendable _ in
            NSImage(cgImage: pixels, size: size)
        }
        #else
        return nil
        #endif
    }
}
