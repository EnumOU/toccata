import Observation

/// Keep the full snapshot available for persistence and playback commands,
/// while allowing views to subscribe to elapsed time independently.
@MainActor @Observable
public final class ObservablePlaybackQueue {
    @ObservationIgnored private var snapshot = PlaybackQueue()
    public private(set) var position = 0.0
    public private(set) var duration = 0.0
    public private(set) var hasEntries = false
    public private(set) var isPlaying = false

    public init() {}

    public var queue: PlaybackQueue {
        get {
            access(keyPath: \.queue)
            return snapshot
        }
        set {
            if newValue.differsOutsideProgress(from: snapshot) {
                withMutation(keyPath: \.queue) { snapshot = newValue }
            } else {
                snapshot = newValue
            }
            position = newValue.position
            duration = newValue.playbackDuration
            hasEntries = !newValue.entries.isEmpty
            isPlaying = newValue.isPlaying
        }
    }
}
