#if DEBUG
import ToccataCore
import Foundation

/// Evidence for the on-device lock and output checks. Only the generated long
/// fixture is sampled. Queue IDs and the identity checks stay in memory.
public struct PlaybackContinuityCheck: Sendable {
    public struct Sample: Codable, Equatable, Sendable {
        public let seconds: Double
        public let queue: Double
        public let engine: Double
        public let nowPlaying: Double
        public let output: String
        public let locked: Bool
    }

    public struct Window: Codable, Equatable, Sendable {
        public let start: Sample
        public let end: Sample
    }

    public struct Results: Codable, Equatable, Sendable {
        public fileprivate(set) var lockedPlayback: Window?
        public fileprivate(set) var outputChange: Window?
        public var complete: Bool { lockedPlayback != nil && outputChange != nil }
    }

    public private(set) var results = Results()
    private var previous: Sample?
    private var startOfLock: Sample?
    private var beforeSwitch: Sample?
    private var afterSwitch: Sample?

    public init() {}

    /// The caller pins a single queue occurrence and supplies seconds since
    /// the start of the check from a monotonic clock.
    public mutating func observe(
        seconds: Double, queue: Double, engine: Double, nowPlaying: Double?,
        output: AudioRouteKind, locked: Bool, playingAndMatched: Bool
    ) {
        guard playingAndMatched, let nowPlaying, output != .other,
              seconds.isFinite, queue >= 0, engine >= 0, nowPlaying >= 0,
              abs(engine - queue) <= 0.5, abs(engine - nowPlaying) <= 0.5 else {
            resetWindow()
            return
        }
        let current = Sample(seconds: seconds, queue: queue, engine: engine,
                             nowPlaying: nowPlaying, output: output.rawValue, locked: locked)
        if let previous {
            let elapsed = seconds - previous.seconds
            let played = engine - previous.engine
            // A seek, missing samples or a stalled clock cannot prove continuity.
            if elapsed <= 0 || elapsed > 3 || played <= 0 || abs(played - elapsed) > 0.5 {
                resetWindow()
            }
        }
        if locked {
            if startOfLock == nil { startOfLock = current }
            if results.lockedPlayback == nil, let startOfLock, engine - startOfLock.engine >= 3 {
                results.lockedPlayback = Window(start: startOfLock, end: current)
            }
        } else {
            startOfLock = nil
        }
        if let previous, previous.output != current.output {
            beforeSwitch = previous
            afterSwitch = current
        }
        if results.outputChange == nil, let beforeSwitch, let afterSwitch,
           engine - afterSwitch.engine >= 3 {
            results.outputChange = Window(start: beforeSwitch, end: current)
        }
        previous = current
    }

    private mutating func resetWindow() {
        previous = nil
        startOfLock = nil
        beforeSwitch = nil
        afterSwitch = nil
    }
}
#endif
