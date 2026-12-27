import Foundation

/// Classified audio output route kind across iOS, iPadOS, and macOS.
public enum AudioRouteKind: String, Equatable, Hashable, Sendable {
    case builtInSpeaker
    case wiredHeadphones
    case bluetooth
    case airPlay
    case carAudio
    case usb
    case hdmi
    case other

    /// Returns `true` for removable or personal routes whose disconnection should pause playback
    /// rather than unexpectedly continuing through built-in speakers.
    public var isExternalRemovableOutput: Bool {
        switch self {
        case .wiredHeadphones, .bluetooth, .airPlay, .carAudio, .usb, .hdmi:
            return true
        case .builtInSpeaker, .other:
            return false
        }
    }
}

/// Sanitized audio output route change event delivered by `AudioSessionController`.
public struct AudioRouteChangeEvent: Equatable, Sendable {
    public let routeName: String
    public let routeKind: AudioRouteKind
    public let oldDeviceUnavailable: Bool
    public let previousRouteKind: AudioRouteKind?

    public init(
        routeName: String,
        routeKind: AudioRouteKind,
        oldDeviceUnavailable: Bool,
        previousRouteKind: AudioRouteKind? = nil
    ) {
        self.routeName = routeName
        self.routeKind = routeKind
        self.oldDeviceUnavailable = oldDeviceUnavailable
        self.previousRouteKind = previousRouteKind
    }
}

/// Reason why the audio session policy requested a playback pause.
public enum AudioPauseReason: String, Equatable, Sendable {
    case interruption
    case routeUnavailable
    case mediaServicesLost
}

/// Action returned by `AudioInterruptionState` for the playback coordinator to execute.
/// None of these actions start a second playback reporting session.
public enum AudioSessionAction: Equatable, Sendable {
    case none
    case pausePlayback(reason: AudioPauseReason)
    case resumePlayback
    case reloadAfterMediaServicesReset(autoplay: Bool)
}

/// Deterministic, platform-independent policy state machine for audio interruptions,
/// Bluetooth/AirPlay route changes, and media services resets.
///
/// Guarantees:
/// - Resumes after an interruption only when playback was active before the interruption,
///   the system indicates `.shouldResume`, the user did not manually override playback,
///   and the output route did not disconnect during the interruption.
/// - Preserves resume eligibility across nested interruptions (e.g., Siri followed by a phone call).
/// - Clears stale resume intent whenever an interruption ends without `.shouldResume`,
///   on explicit user playback interaction, or on sign-out.
/// - Connecting Bluetooth or AirPlay continues playback seamlessly without restarting the session.
public struct AudioInterruptionState: Equatable, Sendable {
    public private(set) var isInterrupted: Bool = false
    public private(set) var shouldResumeAfterInterruption: Bool = false
    public private(set) var didDisconnectOutputDuringInterruption: Bool = false
    public private(set) var wasPlayingBeforeMediaServicesReset: Bool = false

    public init() {}

    /// Handles `AVAudioSession.InterruptionType.began`.
    /// - Parameters:
    ///   - isCurrentlyPlaying: Whether playback is currently active.
    ///   - wasAppSuspended: `true` when iOS delivered a suspension notification rather than a live interruption.
    public mutating func handleInterruptionBegan(
        isCurrentlyPlaying: Bool,
        wasAppSuspended: Bool = false
    ) -> AudioSessionAction {
        guard !wasAppSuspended else {
            return .none
        }
        if isInterrupted {
            // Repeated notifications keep the first interruption's resume decision.
            return isCurrentlyPlaying ? .pausePlayback(reason: .interruption) : .none
        }

        isInterrupted = true
        didDisconnectOutputDuringInterruption = false
        shouldResumeAfterInterruption = isCurrentlyPlaying
        return isCurrentlyPlaying ? .pausePlayback(reason: .interruption) : .none
    }

    /// Handles `AVAudioSession.InterruptionType.ended`.
    public mutating func handleInterruptionEnded(
        systemSuggestsResume: Bool,
        isCurrentlyPlaying: Bool
    ) -> AudioSessionAction {
        let shouldResume = isInterrupted
            && shouldResumeAfterInterruption
            && systemSuggestsResume
            && !didDisconnectOutputDuringInterruption
            && !isCurrentlyPlaying

        isInterrupted = false
        shouldResumeAfterInterruption = false
        didDisconnectOutputDuringInterruption = false

        return shouldResume ? .resumePlayback : .none
    }

    /// Handles an audio output route change (Bluetooth, AirPlay, headphones, CarAudio, etc.).
    public mutating func handleRouteChange(
        _ event: AudioRouteChangeEvent,
        isCurrentlyPlaying: Bool
    ) -> AudioSessionAction {
        guard event.oldDeviceUnavailable else {
            // New route connected (e.g. AirPlay or Bluetooth) or route reconfigured:
            // continue playback seamlessly in the existing session.
            return .none
        }

        wasPlayingBeforeMediaServicesReset = false
        if isInterrupted {
            // An output disconnected during an active interruption (e.g., AirPods removed during a call).
            // Do not auto-resume over the device speaker when the interruption finishes.
            didDisconnectOutputDuringInterruption = true
            shouldResumeAfterInterruption = false
        }

        return isCurrentlyPlaying ? .pausePlayback(reason: .routeUnavailable) : .none
    }

    /// Call whenever the user explicitly interacts with playback (play, pause, skip, jump, track switch)
    /// so an ending interruption never overrides explicit user intent.
    /// A manual start supersedes an interruption even if the system never sent its end.
    public mutating func noteUserPlaybackInteraction(startsPlayback: Bool = false) {
        if startsPlayback {
            isInterrupted = false
        }
        shouldResumeAfterInterruption = false
        didDisconnectOutputDuringInterruption = false
        wasPlayingBeforeMediaServicesReset = false
    }

    /// Handles `AVAudioSession.mediaServicesWereLostNotification`.
    public mutating func handleMediaServicesLost(isCurrentlyPlaying: Bool) -> AudioSessionAction {
        wasPlayingBeforeMediaServicesReset = isCurrentlyPlaying && !isInterrupted
        isInterrupted = false
        shouldResumeAfterInterruption = false
        didDisconnectOutputDuringInterruption = false
        return isCurrentlyPlaying ? .pausePlayback(reason: .mediaServicesLost) : .none
    }

    /// Handles `AVAudioSession.mediaServicesWereResetNotification`.
    public mutating func handleMediaServicesReset(isCurrentlyPlaying: Bool) -> AudioSessionAction {
        let shouldAutoplay = !isInterrupted && (isCurrentlyPlaying || wasPlayingBeforeMediaServicesReset)
        reset()
        return .reloadAfterMediaServicesReset(autoplay: shouldAutoplay)
    }

    /// Clears all transient interruption state (e.g., on sign-out or full stop).
    public mutating func reset() {
        isInterrupted = false
        shouldResumeAfterInterruption = false
        didDisconnectOutputDuringInterruption = false
        wasPlayingBeforeMediaServicesReset = false
    }
}
