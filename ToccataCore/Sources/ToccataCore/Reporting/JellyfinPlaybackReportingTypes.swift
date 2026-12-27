import Foundation

/// Converts playback positions between seconds and Jellyfin 100-nanosecond ticks.
public enum JellyfinTicks: Sendable {
    public static let ticksPerSecond: Int64 = 10_000_000

    /// Converts seconds to non-negative Jellyfin ticks, clamping non-finite or negative inputs to `0`
    /// and optionally capping at a positive track duration.
    public static func fromSeconds(_ seconds: Double, maxDurationSeconds: Double? = nil) -> Int64 {
        guard seconds.isFinite, seconds > 0 else { return 0 }
        var clamped = seconds
        if let maxDurationSeconds, maxDurationSeconds.isFinite, maxDurationSeconds > 0 {
            clamped = min(clamped, maxDurationSeconds)
        }
        let scaled = (clamped * Double(ticksPerSecond)).rounded()
        guard scaled.isFinite, scaled > 0 else { return 0 }
        if scaled >= Double(Int64.max) {
            return Int64.max
        }
        return Int64(scaled)
    }

    public static func toSeconds(_ ticks: Int64) -> Double {
        guard ticks > 0 else { return 0 }
        return Double(ticks) / Double(ticksPerSecond)
    }
}

/// Jellyfin OpenAPI `PlayMethod` values for playback reporting.
public enum JellyfinPlayMethod: String, Codable, Hashable, Sendable {
    case directPlay = "DirectPlay"
    case directStream = "DirectStream"
    case transcode = "Transcode"

    public init(deliveryMethod: DeliveryMethod?) {
        switch deliveryMethod {
        case .transcoded:
            self = .transcode
        case .directStream:
            self = .directStream
        case .localFile, .unknown, nil:
            self = .directPlay
        }
    }
}

/// Jellyfin OpenAPI `RepeatMode` values for playback reporting.
public enum JellyfinRepeatMode: String, Codable, Hashable, Sendable {
    case repeatNone = "RepeatNone"
    case repeatAll = "RepeatAll"
    case repeatOne = "RepeatOne"

    public init(queueRepeatMode: PlaybackQueue.RepeatMode) {
        switch queueRepeatMode {
        case .off:
            self = .repeatNone
        case .all:
            self = .repeatAll
        case .one:
            self = .repeatOne
        }
    }
}

/// Jellyfin OpenAPI `PlaybackOrder` values for playback reporting.
public enum JellyfinPlaybackOrder: String, Codable, Hashable, Sendable {
    case `default` = "Default"
    case shuffle = "Shuffle"

    public init(isShuffled: Bool) {
        self = isShuffled ? .shuffle : .default
    }
}

/// Jellyfin OpenAPI `ProgressEvent` values for `POST /Sessions/Playing/Progress`.
public enum JellyfinProgressEventName: String, Codable, Hashable, Sendable {
    case timeUpdate = "timeupdate"
    case pause = "pause"
    case unpause = "unpause"
    case volumeChange = "volumechange"
    case repeatModeChange = "repeatmodechange"
    case shuffleChange = "shufflechange"
    case stateChange = "statechange"
}

/// Wire payload for `POST /Sessions/Playing` (`PlaybackStartInfo`).
public struct JellyfinPlaybackStartPayload: Codable, Equatable, Sendable {
    public let itemID: String
    public let mediaSourceID: String?
    public let playSessionID: String
    public let positionTicks: Int64
    public let isPaused: Bool
    public let isMuted: Bool
    public let volumeLevel: Int
    public let canSeek: Bool
    public let playMethod: JellyfinPlayMethod
    public let repeatMode: JellyfinRepeatMode
    public let playbackOrder: JellyfinPlaybackOrder

    public init(
        itemID: String,
        mediaSourceID: String? = nil,
        playSessionID: String,
        positionTicks: Int64,
        isPaused: Bool = false,
        isMuted: Bool = false,
        volumeLevel: Int = 100,
        canSeek: Bool = true,
        playMethod: JellyfinPlayMethod = .directStream,
        repeatMode: JellyfinRepeatMode = .repeatNone,
        playbackOrder: JellyfinPlaybackOrder = .default
    ) {
        self.itemID = itemID
        self.mediaSourceID = mediaSourceID
        self.playSessionID = playSessionID
        self.positionTicks = max(0, positionTicks)
        self.isPaused = isPaused
        self.isMuted = isMuted
        self.volumeLevel = min(max(volumeLevel, 0), 100)
        self.canSeek = canSeek
        self.playMethod = playMethod
        self.repeatMode = repeatMode
        self.playbackOrder = playbackOrder
    }

    enum CodingKeys: String, CodingKey {
        case itemID = "ItemId"
        case mediaSourceID = "MediaSourceId"
        case playSessionID = "PlaySessionId"
        case positionTicks = "PositionTicks"
        case isPaused = "IsPaused"
        case isMuted = "IsMuted"
        case volumeLevel = "VolumeLevel"
        case canSeek = "CanSeek"
        case playMethod = "PlayMethod"
        case repeatMode = "RepeatMode"
        case playbackOrder = "PlaybackOrder"
    }
}

/// Wire payload for `POST /Sessions/Playing/Progress` (`PlaybackProgressInfo`).
public struct JellyfinPlaybackProgressPayload: Codable, Equatable, Sendable {
    public let itemID: String
    public let mediaSourceID: String?
    public let playSessionID: String
    public let positionTicks: Int64
    public let isPaused: Bool
    public let isMuted: Bool
    public let volumeLevel: Int
    public let canSeek: Bool
    public let playMethod: JellyfinPlayMethod
    public let repeatMode: JellyfinRepeatMode
    public let playbackOrder: JellyfinPlaybackOrder
    public let eventName: JellyfinProgressEventName

    public init(
        itemID: String,
        mediaSourceID: String? = nil,
        playSessionID: String,
        positionTicks: Int64,
        isPaused: Bool,
        isMuted: Bool = false,
        volumeLevel: Int = 100,
        canSeek: Bool = true,
        playMethod: JellyfinPlayMethod = .directStream,
        repeatMode: JellyfinRepeatMode = .repeatNone,
        playbackOrder: JellyfinPlaybackOrder = .default,
        eventName: JellyfinProgressEventName
    ) {
        self.itemID = itemID
        self.mediaSourceID = mediaSourceID
        self.playSessionID = playSessionID
        self.positionTicks = max(0, positionTicks)
        self.isPaused = isPaused
        self.isMuted = isMuted
        self.volumeLevel = min(max(volumeLevel, 0), 100)
        self.canSeek = canSeek
        self.playMethod = playMethod
        self.repeatMode = repeatMode
        self.playbackOrder = playbackOrder
        self.eventName = eventName
    }

    enum CodingKeys: String, CodingKey {
        case itemID = "ItemId"
        case mediaSourceID = "MediaSourceId"
        case playSessionID = "PlaySessionId"
        case positionTicks = "PositionTicks"
        case isPaused = "IsPaused"
        case isMuted = "IsMuted"
        case volumeLevel = "VolumeLevel"
        case canSeek = "CanSeek"
        case playMethod = "PlayMethod"
        case repeatMode = "RepeatMode"
        case playbackOrder = "PlaybackOrder"
        case eventName = "EventName"
    }
}

/// Wire payload for `POST /Sessions/Playing/Stopped` (`PlaybackStopInfo`).
public struct JellyfinPlaybackStopPayload: Codable, Equatable, Sendable {
    public let itemID: String
    public let mediaSourceID: String?
    public let playSessionID: String
    public let positionTicks: Int64
    public let failed: Bool

    public init(
        itemID: String,
        mediaSourceID: String? = nil,
        playSessionID: String,
        positionTicks: Int64,
        failed: Bool = false
    ) {
        self.itemID = itemID
        self.mediaSourceID = mediaSourceID
        self.playSessionID = playSessionID
        self.positionTicks = max(0, positionTicks)
        self.failed = failed
    }

    enum CodingKeys: String, CodingKey {
        case itemID = "ItemId"
        case mediaSourceID = "MediaSourceId"
        case playSessionID = "PlaySessionId"
        case positionTicks = "PositionTicks"
        case failed = "Failed"
    }
}

/// Sanitized error surface for playback reporting requests.
/// Never includes raw server URLs, hostnames, credentials, or response bodies.
public enum PlaybackReportingError: Error, LocalizedError, Equatable, Sendable {
    case invalidItemID
    case invalidRequest
    case unauthorized
    case endpointNotFound
    case httpStatus(Int)
    case networkUnavailable
    case deliveryUnconfirmed
    case crossOriginRedirectBlocked
    case cancelled

    public var errorDescription: String? {
        switch self {
        case .invalidItemID:
            return "Playback reporting skipped an invalid Jellyfin item identifier."
        case .invalidRequest:
            return "Could not construct a valid Jellyfin playback reporting request."
        case .unauthorized:
            return "Jellyfin rejected the playback report because the session is no longer authorized."
        case .endpointNotFound:
            return "Jellyfin playback reporting endpoint was not found."
        case let .httpStatus(code):
            return "Jellyfin playback reporting returned HTTP \(code)."
        case .networkUnavailable:
            return "Jellyfin server could not be reached for playback reporting."
        case .deliveryUnconfirmed:
            return "Jellyfin did not confirm the playback report."
        case .crossOriginRedirectBlocked:
            return "Blocked an unsafe cross-origin redirect during playback reporting."
        case .cancelled:
            return "Playback reporting request was cancelled."
        }
    }

}

/// Identifies a Jellyfin audio track occurrence being played in the queue.
public struct PlaybackReportingItem: Equatable, Sendable {
    public let queueEntryID: UUID
    public let itemID: String
    public let mediaSourceID: String?
    public let durationSeconds: Double
    public let playMethod: JellyfinPlayMethod
    public let canSeek: Bool

    public init(
        queueEntryID: UUID,
        itemID: String,
        mediaSourceID: String? = nil,
        durationSeconds: Double,
        playMethod: JellyfinPlayMethod = .directStream,
        canSeek: Bool = true
    ) {
        self.queueEntryID = queueEntryID
        self.itemID = itemID
        self.mediaSourceID = mediaSourceID
        self.durationSeconds = durationSeconds.isFinite ? max(0, durationSeconds) : 0
        self.playMethod = playMethod
        self.canSeek = canSeek
    }

    public init(
        queueEntryID: UUID,
        track: JellyfinTrack,
        deliveryReport: PlaybackDeliveryReport? = nil,
        overrideDuration: Double? = nil,
        canSeek: Bool = true
    ) {
        let resolvedDuration: Double
        if let overrideDuration, overrideDuration.isFinite, overrideDuration > 0 {
            resolvedDuration = overrideDuration
        } else if track.durationSeconds.isFinite, track.durationSeconds > 0 {
            resolvedDuration = track.durationSeconds
        } else {
            resolvedDuration = 0
        }
        self.init(
            queueEntryID: queueEntryID,
            itemID: track.id,
            mediaSourceID: track.mediaSourceID ?? track.id,
            durationSeconds: resolvedDuration,
            playMethod: JellyfinPlayMethod(deliveryMethod: deliveryReport?.actualMethod ?? deliveryReport?.negotiatedMethod),
            canSeek: canSeek
        )
    }
}

/// Playback control metadata accompanying a reporting update.
public struct PlaybackReportingControls: Equatable, Sendable {
    public let repeatMode: JellyfinRepeatMode
    public let playbackOrder: JellyfinPlaybackOrder
    public let volumeLevel: Int
    public let isMuted: Bool

    public static let `default` = PlaybackReportingControls()

    public init(
        repeatMode: JellyfinRepeatMode = .repeatNone,
        playbackOrder: JellyfinPlaybackOrder = .default,
        volume: Double = 1.0,
        isMuted: Bool? = nil
    ) {
        self.repeatMode = repeatMode
        self.playbackOrder = playbackOrder
        let clamped = volume.isFinite ? min(max(volume, 0), 1) : 1.0
        self.volumeLevel = Int((clamped * 100).rounded())
        self.isMuted = isMuted ?? (clamped <= 0.0001)
    }

    public init(queue: PlaybackQueue, volume: Double) {
        self.init(
            repeatMode: JellyfinRepeatMode(queueRepeatMode: queue.repeatMode),
            playbackOrder: JellyfinPlaybackOrder(isShuffled: queue.isShuffled),
            volume: volume
        )
    }
}

/// Why an active playback reporting occurrence ended.
public enum PlaybackStopReason: String, Equatable, Sendable {
    /// Track played to its end or transitioned naturally to the next occurrence.
    case finished
    /// User skipped, jumped, or replaced the current track.
    case skipped
    /// Playback stopped or switched to a non-Jellyfin local source.
    case stopped
    /// Audio engine or network stream failed fatally.
    case failed
    /// User signed out or switched accounts.
    case signedOut
}

/// Configuration for `PlaybackReportingCoordinator`.
public struct PlaybackReportingConfiguration: Equatable, Sendable {
    /// Fraction of track duration that must be continuously listened to before marking the track played.
    /// Defaults to `0.5` (50%).
    public let playedThresholdFraction: Double
    /// Minimum interval between periodic `timeupdate` progress reports while playing.
    public let progressIntervalSeconds: TimeInterval
    /// Maximum number of pending outgoing reporting operations kept in memory.
    public let maxQueuedReports: Int
    /// Maximum extra forward slack (beyond elapsed wall time) accepted as continuous listening rather than a seek.
    public let maxContinuousStepToleranceSeconds: TimeInterval

    public static let `default` = PlaybackReportingConfiguration()

    public init(
        playedThresholdFraction: Double = 0.5,
        progressIntervalSeconds: TimeInterval = 10.0,
        maxQueuedReports: Int = 64,
        maxContinuousStepToleranceSeconds: TimeInterval = 2.0
    ) {
        self.playedThresholdFraction = min(max(playedThresholdFraction, 0.01), 1.0)
        self.progressIntervalSeconds = max(0.5, progressIntervalSeconds)
        self.maxQueuedReports = max(4, maxQueuedReports)
        self.maxContinuousStepToleranceSeconds = max(0.25, maxContinuousStepToleranceSeconds)
    }
}

/// Sanitized, observable status snapshot of `PlaybackReportingCoordinator`.
public struct PlaybackReportingStatus: Equatable, Sendable, CustomStringConvertible, CustomDebugStringConvertible {
    public let activeQueueEntryID: UUID?
    public let activeItemID: String?
    public let playSessionID: String?
    public let isPaused: Bool
    public let positionSeconds: Double
    public let durationSeconds: Double
    public let listenedSeconds: Double
    public let hasDeliveredStart: Bool
    public let hasReachedPlayedThreshold: Bool
    public let hasMarkedPlayed: Bool
    public let pendingReportCount: Int
    public let droppedProgressCount: Int
    public let lastError: PlaybackReportingError?

    public static let idle = PlaybackReportingStatus(
        activeQueueEntryID: nil,
        activeItemID: nil,
        playSessionID: nil,
        isPaused: false,
        positionSeconds: 0,
        durationSeconds: 0,
        listenedSeconds: 0,
        hasDeliveredStart: false,
        hasReachedPlayedThreshold: false,
        hasMarkedPlayed: false,
        pendingReportCount: 0,
        droppedProgressCount: 0,
        lastError: nil
    )

    public init(
        activeQueueEntryID: UUID?,
        activeItemID: String?,
        playSessionID: String?,
        isPaused: Bool,
        positionSeconds: Double,
        durationSeconds: Double,
        listenedSeconds: Double,
        hasDeliveredStart: Bool,
        hasReachedPlayedThreshold: Bool,
        hasMarkedPlayed: Bool,
        pendingReportCount: Int,
        droppedProgressCount: Int,
        lastError: PlaybackReportingError?
    ) {
        self.activeQueueEntryID = activeQueueEntryID
        self.activeItemID = activeItemID
        self.playSessionID = playSessionID
        self.isPaused = isPaused
        self.positionSeconds = positionSeconds
        self.durationSeconds = durationSeconds
        self.listenedSeconds = listenedSeconds
        self.hasDeliveredStart = hasDeliveredStart
        self.hasReachedPlayedThreshold = hasReachedPlayedThreshold
        self.hasMarkedPlayed = hasMarkedPlayed
        self.pendingReportCount = pendingReportCount
        self.droppedProgressCount = droppedProgressCount
        self.lastError = lastError
    }

    public var description: String {
        "PlaybackReportingStatus(active: \(activeItemID != nil), paused: \(isPaused), threshold: \(hasReachedPlayedThreshold), marked: \(hasMarkedPlayed), pending: \(pendingReportCount))"
    }

    public var debugDescription: String { description }
}
