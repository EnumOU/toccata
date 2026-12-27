import Foundation
import Observation

public enum PlaybackSleepTimerChoice: Hashable, Sendable {
    case minutes(Int)
    case endOfTrack
    case endOfAlbum
    case endOfQueue

    /// A boundary timer plays forward in queue order, suspending automatic repeat.
    public func boundaryEntry(in queue: PlaybackQueue) -> PlaybackQueue.Entry? {
        guard let current = queue.currentEntry else { return nil }
        switch self {
        case .minutes: return nil
        case .endOfTrack: return current
        case .endOfAlbum:
            return queue.upcoming.prefix { $0.song.album.id == current.song.album.id }.last ?? current
        case .endOfQueue: return queue.upcoming.last ?? current
        }
    }

    public static func successor(in queue: PlaybackQueue, choice: Self?) -> PlaybackQueue.Entry? {
        if let boundary = choice?.boundaryEntry(in: queue) {
            return queue.currentEntry?.id == boundary.id ? nil : queue.upcoming.first
        }
        switch queue.repeatMode {
        case .one: return queue.currentEntry
        case .off: return queue.upcoming.first
        case .all: return queue.upcoming.first ?? queue.entries.first
        }
    }
}

extension PlaybackQueue {
    /// Keep all occurrences and select the next one paused, ready for Play.
    public mutating func pauseAtSleepBoundary() {
        if upcoming.isEmpty {
            finishCurrentEntry()
        } else {
            next()
        }
        pause()
    }
}

/// Owned by playback, so the countdown doesn't depend on a window or view.
@MainActor @Observable
public final class PlaybackSleepTimer<Time: Clock> where Time.Duration == Duration {
    public private(set) var choice: PlaybackSleepTimerChoice?
    private var deadline: Time.Instant?
    private let clock: Time
    @ObservationIgnored private var expiration: Task<Void, Never>?

    public init(clock: Time) {
        self.clock = clock
    }

    deinit { expiration?.cancel() }

    public var remaining: Duration? {
        deadline.map { max(.zero, clock.now.duration(to: $0)) }
    }

    public func set(_ choice: PlaybackSleepTimerChoice, onExpire: @escaping @MainActor () -> Void) {
        cancel()
        self.choice = choice
        guard case let .minutes(minutes) = choice else { return }
        let deadline = clock.now.advanced(by: .seconds(60 * minutes))
        self.deadline = deadline
        expiration = Task { [weak self, clock] in
            do {
                try await clock.sleep(until: deadline, tolerance: .zero)
                try Task.checkCancellation()
            } catch {
                return
            }
            guard let self else { return }
            self.cancel()
            onExpire()
        }
    }

    public func cancel() {
        expiration?.cancel()
        expiration = nil
        choice = nil
        deadline = nil
    }
}
