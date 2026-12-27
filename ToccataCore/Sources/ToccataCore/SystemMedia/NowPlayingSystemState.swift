import CryptoKit
import Foundation

/// High-level playback state surfaced to system media centers and widgets.
public enum SystemPlaybackState: String, Codable, Hashable, Sendable {
    case stopped
    case paused
    case playing
    case ended
}

/// Real favorite state and capability for the currently playing track.
public enum NowPlayingFavoriteState: Hashable, Sendable {
    /// Favorite toggling is not available (for example, signed-out or offline Jellyfin track).
    case unavailable
    /// Track can be toggled and is currently not favorited.
    case notFavorite
    /// Track can be toggled and is currently favorited.
    case favorite
    /// A favorite update is already in flight; preserves current visual state while disabling duplicate toggles.
    case pending(currentlyFavorite: Bool)
    /// The cached value remains visible while Jellyfin is offline.
    case readOnly(currentlyFavorite: Bool)

    public var isFavorite: Bool {
        switch self {
        case .favorite: true
        case let .pending(currentlyFavorite), let .readOnly(currentlyFavorite): currentlyFavorite
        case .notFavorite, .unavailable: false
        }
    }

    public var isToggleable: Bool {
        switch self {
        case .favorite, .notFavorite: true
        case .unavailable, .pending, .readOnly: false
        }
    }
}

/// Stable identity key for Now Playing artwork, scoped by account, album, image tag, and fallback track.
///
/// Keying on all four dimensions prevents cross-account artwork leakage and eliminates
/// Lock Screen artwork flicker when only playback state or elapsed time changes.
public struct NowPlayingArtworkKey: Hashable, Sendable {
    public let accountStorageKey: String?
    public let albumID: String
    public let imageTag: String?
    public let fallbackTrackID: String?

    public init(
        accountStorageKey: String?,
        albumID: String,
        imageTag: String? = nil,
        fallbackTrackID: String? = nil
    ) {
        self.accountStorageKey = accountStorageKey?.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty
        self.albumID = albumID.trimmingCharacters(in: .whitespacesAndNewlines)
        self.imageTag = imageTag?.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty
        self.fallbackTrackID = fallbackTrackID?.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty
    }

    /// Deterministic opaque hash suitable for filenames and change detection without exposing raw IDs.
    public var opaqueDigest: String {
        let material = [
            accountStorageKey ?? "local",
            albumID,
            imageTag ?? "",
            fallbackTrackID ?? ""
        ].joined(separator: "\u{0000}")
        let digest = SHA256.hash(data: Data(material.utf8))
        return digest.prefix(16).map { String(format: "%02x", $0) }.joined()
    }
}

/// Capabilities advertised to `MPRemoteCommandCenter`.
public struct NowPlayingCommandCapabilities: Equatable, Sendable {
    public let canPlay: Bool
    public let canPause: Bool
    public let canTogglePlayPause: Bool
    public let canNextTrack: Bool
    public let canPreviousTrack: Bool
    public let canSeek: Bool
    public let canReplayAtQueueEnd: Bool
    public let canFavorite: Bool
    public let isFavoriteActive: Bool
    public let canChangeRepeatMode: Bool
    public let canChangeShuffleMode: Bool
    public let canStop: Bool

    public static let disabled = NowPlayingCommandCapabilities(
        canPlay: false,
        canPause: false,
        canTogglePlayPause: false,
        canNextTrack: false,
        canPreviousTrack: false,
        canSeek: false,
        canReplayAtQueueEnd: false,
        canFavorite: false,
        isFavoriteActive: false,
        canChangeRepeatMode: false,
        canChangeShuffleMode: false,
        canStop: false
    )

    public init(
        canPlay: Bool,
        canPause: Bool,
        canTogglePlayPause: Bool,
        canNextTrack: Bool,
        canPreviousTrack: Bool,
        canSeek: Bool,
        canReplayAtQueueEnd: Bool,
        canFavorite: Bool,
        isFavoriteActive: Bool,
        canChangeRepeatMode: Bool,
        canChangeShuffleMode: Bool,
        canStop: Bool
    ) {
        self.canPlay = canPlay
        self.canPause = canPause
        self.canTogglePlayPause = canTogglePlayPause
        self.canNextTrack = canNextTrack
        self.canPreviousTrack = canPreviousTrack
        self.canSeek = canSeek
        self.canReplayAtQueueEnd = canReplayAtQueueEnd
        self.canFavorite = canFavorite
        self.isFavoriteActive = isFavoriteActive
        self.canChangeRepeatMode = canChangeRepeatMode
        self.canChangeShuffleMode = canChangeShuffleMode
        self.canStop = canStop
    }
}

/// Complete, real-state snapshot describing what system media surfaces should display and enable.
public struct NowPlayingTrackState: Equatable, Sendable {
    public let trackID: String
    public let queueEntryID: PlaybackQueue.Entry.ID?
    public let title: String
    public let artist: String
    public let albumTitle: String
    public let albumArtist: String
    public let trackNumber: Int
    public let trackCount: Int
    public let queueIndex: Int
    public let queueCount: Int
    public let duration: Double
    public private(set) var elapsed: Double

    /// A position-only engine tick needs no new system metadata when the published
    /// playback rate already predicts the same position. Compare every other field
    /// through synthesized equality, including command eligibility and account epoch.
    public func isProjectedProgress(from previous: Self, after interval: TimeInterval) -> Bool {
        guard interval >= 0 else { return false }
        var normalized = self
        normalized.elapsed = previous.elapsed
        guard normalized == previous else { return false }
        guard effectivePlaybackRate > 0 else { return elapsed == previous.elapsed }
        let expected = min(duration, previous.elapsed + interval * effectivePlaybackRate)
        return abs(expected - elapsed) < 0.5
    }

    public let playbackState: SystemPlaybackState
    /// Effective clock progression rate (`1.0` when actively playing audio, `0.0` when buffering, paused, or ended).
    public let effectivePlaybackRate: Double
    public let isBuffering: Bool
    public let isAtQueueEnd: Bool
    public let repeatMode: PlaybackQueue.RepeatMode
    public let isShuffled: Bool
    public let favoriteState: NowPlayingFavoriteState
    public let canAdvanceNext: Bool
    public let canGoPrevious: Bool
    public let isSeekable: Bool
    public let artworkKey: NowPlayingArtworkKey
    public let accountStorageKey: String?
    public let sessionEpoch: UInt64

    public init(
        trackID: String,
        title: String,
        artist: String,
        albumTitle: String,
        albumArtist: String,
        trackNumber: Int,
        trackCount: Int,
        queueIndex: Int,
        queueCount: Int,
        duration: Double,
        elapsed: Double,
        playbackState: SystemPlaybackState,
        effectivePlaybackRate: Double,
        isBuffering: Bool = false,
        isAtQueueEnd: Bool = false,
        repeatMode: PlaybackQueue.RepeatMode = .off,
        isShuffled: Bool = false,
        favoriteState: NowPlayingFavoriteState = .unavailable,
        canAdvanceNext: Bool = false,
        canGoPrevious: Bool = false,
        isSeekable: Bool = true,
        artworkKey: NowPlayingArtworkKey,
        accountStorageKey: String? = nil,
        sessionEpoch: UInt64 = 0,
        queueEntryID: PlaybackQueue.Entry.ID? = nil
    ) {
        let safeDuration = duration.isFinite ? max(0, duration) : 0
        let safeElapsed = elapsed.isFinite ? min(max(0, elapsed), safeDuration) : 0

        self.trackID = trackID
        self.queueEntryID = queueEntryID
        self.title = title
        self.artist = artist
        self.albumTitle = albumTitle
        self.albumArtist = albumArtist
        self.trackNumber = max(0, trackNumber)
        self.trackCount = max(0, trackCount)
        self.queueIndex = max(0, queueIndex)
        self.queueCount = max(1, queueCount)
        self.duration = safeDuration
        self.elapsed = safeElapsed
        self.playbackState = playbackState
        self.effectivePlaybackRate = effectivePlaybackRate
        self.isBuffering = isBuffering
        self.isAtQueueEnd = isAtQueueEnd
        self.repeatMode = repeatMode
        self.isShuffled = isShuffled
        self.favoriteState = favoriteState
        self.canAdvanceNext = canAdvanceNext
        self.canGoPrevious = canGoPrevious
        self.isSeekable = isSeekable && safeDuration > 0
        self.artworkKey = artworkKey
        self.accountStorageKey = accountStorageKey
        self.sessionEpoch = sessionEpoch
    }

    /// Builds a real-state `NowPlayingTrackState` directly from `PlaybackQueue` and `PlaybackEngineSnapshot.State`.
    public static func from(
        queue: PlaybackQueue,
        engineState: PlaybackEngineSnapshot.State,
        overrideDuration: Double? = nil,
        favoriteState: NowPlayingFavoriteState = .unavailable,
        imageTag: String? = nil,
        accountScope: AccountScope? = nil,
        sessionEpoch: UInt64 = 0
    ) -> NowPlayingTrackState? {
        guard let entry = queue.currentEntry else { return nil }
        let song = entry.song
        let rawDuration = overrideDuration ?? 0
        let effectiveDuration = max(rawDuration.isFinite ? rawDuration : 0, queue.playbackDuration)

        let queueAtEnd = queue.isAtEnd
            || (!queue.isPlaying && engineState == .ended && queue.upcoming.isEmpty && queue.repeatMode == .off)

        let playbackState: SystemPlaybackState
        let effectiveRate: Double
        let buffering: Bool

        if queueAtEnd {
            playbackState = .ended
            effectiveRate = 0.0
            buffering = false
        } else if queue.isPlaying {
            switch engineState {
            case .idle, .loading, .paused, .ended:
                // Report playing state with 0.0 rate while buffering so the Lock Screen scrubber does not drift.
                playbackState = .playing
                effectiveRate = 0.0
                buffering = true
            case .failed:
                playbackState = .paused
                effectiveRate = 0.0
                buffering = false
            case .playing:
                playbackState = .playing
                effectiveRate = 1.0
                buffering = false
            }
        } else {
            playbackState = .paused
            effectiveRate = 0.0
            buffering = false
        }

        let elapsed = queueAtEnd ? effectiveDuration : min(max(0, queue.position), effectiveDuration)
        let canNext = !queue.upcoming.isEmpty || queue.repeatMode == .all
        let canPrevious = queue.index > 0 || elapsed > 0 || queueAtEnd
        // Use the same album cover fallback as NowPlayingView, including for partial albums.
        let fallbackTrackID = song.album.tracks.first?.jellyfinID ?? song.track.jellyfinID
        let artworkKey = NowPlayingArtworkKey(
            accountStorageKey: accountScope?.storageKey,
            albumID: song.album.id,
            imageTag: imageTag,
            fallbackTrackID: fallbackTrackID
        )

        return NowPlayingTrackState(
            trackID: song.id,
            title: song.title,
            artist: song.artist,
            albumTitle: song.album.title,
            albumArtist: song.album.artist,
            trackNumber: song.track.number,
            trackCount: song.album.tracks.count,
            queueIndex: queue.index,
            queueCount: queue.entries.count,
            duration: effectiveDuration,
            elapsed: elapsed,
            playbackState: playbackState,
            effectivePlaybackRate: effectiveRate,
            isBuffering: buffering,
            isAtQueueEnd: queueAtEnd,
            repeatMode: queue.repeatMode,
            isShuffled: queue.isShuffled,
            favoriteState: favoriteState,
            canAdvanceNext: canNext,
            canGoPrevious: canPrevious,
            isSeekable: effectiveDuration > 0,
            artworkKey: artworkKey,
            accountStorageKey: accountScope?.storageKey,
            sessionEpoch: sessionEpoch,
            queueEntryID: entry.id
        )
    }

    /// Computes command enablement advertised to `MPRemoteCommandCenter`.
    public func capabilities(
        hasFavoriteHandler: Bool,
        hasRepeatHandler: Bool = false,
        hasShuffleHandler: Bool = false,
        hasStopHandler: Bool = false
    ) -> NowPlayingCommandCapabilities {
        NowPlayingCommandCapabilities(
            canPlay: true,
            canPause: true,
            canTogglePlayPause: true,
            canNextTrack: canAdvanceNext,
            canPreviousTrack: canGoPrevious,
            canSeek: isSeekable,
            canReplayAtQueueEnd: isAtQueueEnd,
            canFavorite: hasFavoriteHandler && favoriteState.isToggleable,
            isFavoriteActive: favoriteState.isFavorite,
            canChangeRepeatMode: hasRepeatHandler,
            canChangeShuffleMode: hasShuffleHandler,
            canStop: hasStopHandler
        )
    }
}

/// Platform-independent representation of `MPNowPlayingInfoCenter` metadata and playback state.
public struct NowPlayingInfoDescriptor: Equatable, Sendable {
    public enum CenterPlaybackState: String, Equatable, Sendable {
        case stopped
        case paused
        case playing
    }

    public let title: String
    public let artist: String
    public let albumTitle: String
    public let albumArtist: String
    public let trackNumber: Int
    public let trackCount: Int
    public let queueIndex: Int
    public let queueCount: Int
    public let duration: Double
    public let elapsedTime: Double
    public let playbackRate: Double
    public let defaultPlaybackRate: Double
    public let isLiveStream: Bool
    public let externalContentIdentifier: String
    public let centerPlaybackState: CenterPlaybackState

    public init(state: NowPlayingTrackState) {
        self.title = state.title
        self.artist = state.artist
        self.albumTitle = state.albumTitle
        self.albumArtist = state.albumArtist
        self.trackNumber = state.trackNumber
        self.trackCount = state.trackCount
        self.queueIndex = state.queueIndex
        self.queueCount = state.queueCount
        self.duration = state.duration
        self.elapsedTime = state.elapsed
        self.playbackRate = state.effectivePlaybackRate
        self.defaultPlaybackRate = 1.0
        self.isLiveStream = false
        self.externalContentIdentifier = Self.makeOpaqueIdentifier(
            accountStorageKey: state.accountStorageKey,
            trackID: state.trackID
        )

        // When at queue end, report `.paused` (not `.stopped`) so Lock Screen and macOS Control Center
        // keep the Now Playing surface active for one-tap queue-end replay.
        switch state.playbackState {
        case .playing:
            self.centerPlaybackState = .playing
        case .paused, .ended:
            self.centerPlaybackState = .paused
        case .stopped:
            self.centerPlaybackState = .stopped
        }
    }

    private static func makeOpaqueIdentifier(accountStorageKey: String?, trackID: String) -> String {
        let material = "\(accountStorageKey ?? "local")\u{0000}\(trackID)"
        let digest = SHA256.hash(data: Data(material.utf8))
        return "toccata:" + digest.prefix(12).map { String(format: "%02x", $0) }.joined()
    }
}

/// Incoming remote command events translated from `MPRemoteCommandCenter`.
public enum SystemRemoteCommandInput: Equatable, Sendable {
    case play
    case pause
    case togglePlayPause
    case nextTrack
    case previousTrack
    case seek(Double)
    case like(isNegative: Bool)
    case changeRepeatMode(PlaybackQueue.RepeatMode)
    case changeShuffleMode(Bool)
    case stop
}

/// Concrete player action produced by resolving an incoming remote command against the current state.
public enum SystemRemoteCommandAction: Equatable, Sendable {
    case play
    case pause
    case togglePlayPause
    case replayQueue
    case nextTrack
    case previousTrack
    case seek(Double)
    case setFavorite(Bool)
    case setRepeatMode(PlaybackQueue.RepeatMode)
    case setShuffle(Bool)
    case stop
}

/// Synchronous result returned to `MPRemoteCommandCenter`.
public enum SystemRemoteCommandResolution: Equatable, Sendable {
    case execute(SystemRemoteCommandAction)
    case noActionableNowPlayingItem
    case commandFailed
}

/// Pure resolver deciding how incoming remote commands map to player actions and return statuses.
public enum SystemRemoteCommandResolver {
    public static func resolve(
        _ input: SystemRemoteCommandInput,
        state: NowPlayingTrackState?,
        capabilities: NowPlayingCommandCapabilities
    ) -> SystemRemoteCommandResolution {
        guard let state else {
            return .noActionableNowPlayingItem
        }

        switch input {
        case .play:
            guard capabilities.canPlay else { return .commandFailed }
            return state.isAtQueueEnd ? .execute(.replayQueue) : .execute(.play)

        case .pause:
            guard capabilities.canPause else { return .commandFailed }
            return .execute(.pause)

        case .togglePlayPause:
            guard capabilities.canTogglePlayPause else { return .commandFailed }
            return state.isAtQueueEnd ? .execute(.replayQueue) : .execute(.togglePlayPause)

        case .nextTrack:
            guard capabilities.canNextTrack else { return .commandFailed }
            return .execute(.nextTrack)

        case .previousTrack:
            guard capabilities.canPreviousTrack else { return .commandFailed }
            return .execute(.previousTrack)

        case let .seek(seconds):
            guard capabilities.canSeek, seconds.isFinite else { return .commandFailed }
            let clamped = min(max(0, seconds), state.duration)
            return .execute(.seek(clamped))

        case let .like(isNegative):
            guard capabilities.canFavorite else { return .commandFailed }
            return .execute(.setFavorite(!isNegative))

        case let .changeRepeatMode(mode):
            guard capabilities.canChangeRepeatMode else { return .commandFailed }
            return .execute(.setRepeatMode(mode))

        case let .changeShuffleMode(isShuffled):
            guard capabilities.canChangeShuffleMode else { return .commandFailed }
            return .execute(.setShuffle(isShuffled))

        case .stop:
            guard capabilities.canStop else { return .commandFailed }
            return .execute(.stop)
        }
    }
}

private extension String {
    var nilIfEmpty: String? {
        isEmpty ? nil : self
    }
}
