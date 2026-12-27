import Foundation
import Synchronization
import Testing
@testable import ToccataCore

struct PlaybackSleepTimerTests {
    private final class ControlledClock: Clock {
        private let origin = ContinuousClock.now
        private let elapsed = Mutex(Duration.zero)
        var now: ContinuousClock.Instant { origin.advanced(by: elapsed.withLock { $0 }) }
        var minimumResolution: Duration { .milliseconds(1) }

        func advance(by duration: Duration) {
            elapsed.withLock { $0 += duration }
        }

        func sleep(until deadline: ContinuousClock.Instant, tolerance: Duration?) async throws {
            while now < deadline {
                try await Task.sleep(for: .milliseconds(1))
            }
        }
    }

    @MainActor
    @Test(arguments: [15, 30, 45, 60])
    func durationUsesElapsedTimeAndFiresOnce(minutes: Int) async throws {
        let clock = ControlledClock()
        let timer = PlaybackSleepTimer(clock: clock)
        var pauses = 0

        timer.set(.minutes(minutes)) { pauses += 1 }
        clock.advance(by: .seconds(60 * minutes - 1))
        #expect(timer.remaining == .seconds(1))
        #expect(pauses == 0)

        clock.advance(by: .seconds(5))
        for _ in 0..<200 where pauses == 0 {
            try await Task.sleep(for: .milliseconds(5))
        }
        #expect(pauses == 1)
        #expect(timer.choice == nil)
        #expect(timer.remaining == nil)
        clock.advance(by: .seconds(3600))
        await Task.yield()
        #expect(pauses == 1)
    }

    @MainActor
    @Test func replacingAndCancellingDisablesOldDeadlines() async throws {
        let clock = ControlledClock()
        let timer = PlaybackSleepTimer(clock: clock)
        var pauses = 0

        timer.set(.minutes(15)) { pauses += 1 }
        await Task.yield()
        timer.set(.minutes(60)) { pauses += 1 }
        clock.advance(by: .seconds(900))
        #expect(timer.remaining == .seconds(2700))
        timer.set(.endOfAlbum) { pauses += 1 }
        clock.advance(by: .seconds(3600))
        try await Task.sleep(for: .milliseconds(20))
        #expect(pauses == 0)
        #expect(timer.choice == .endOfAlbum)

        timer.set(.minutes(15)) { pauses += 1 }
        clock.advance(by: .seconds(900))
        timer.cancel()
        try await Task.sleep(for: .milliseconds(20))
        #expect(pauses == 0)
        #expect(timer.choice == nil)
    }

    private func song(albumID: String, number: Int) -> Song {
        let track = Album.Track(number: number, title: "Track \(number)", duration: 4)
        return Song(album: Album(id: albumID, artist: "Artist", title: "Album", year: "", tracks: [track]),
                    track: track)
    }

    @Test(arguments: PlaybackQueue.RepeatMode.allCases)
    func boundaryUsesQueueOccurrencesAndOverridesRepeat(repeatMode: PlaybackQueue.RepeatMode) {
        let first = song(albumID: "a", number: 1)
        let songs = [first, first, song(albumID: "b", number: 1), song(albumID: "a", number: 2)]
        var queue = PlaybackQueue()
        queue.play(songs)
        queue.repeatMode = repeatMode
        let entries = queue.entries

        #expect(PlaybackSleepTimerChoice.endOfTrack.boundaryEntry(in: queue)?.id == entries[0].id)
        #expect(PlaybackSleepTimerChoice.endOfAlbum.boundaryEntry(in: queue)?.id == entries[1].id)
        #expect(PlaybackSleepTimerChoice.endOfQueue.boundaryEntry(in: queue)?.id == entries[3].id)
        #expect(PlaybackSleepTimerChoice.successor(in: queue, choice: .endOfTrack) == nil)
        #expect(PlaybackSleepTimerChoice.successor(in: queue, choice: .endOfAlbum) == entries[1])
        #expect(PlaybackSleepTimerChoice.successor(in: queue, choice: .endOfQueue) == entries[1])

        queue.next()
        #expect(PlaybackSleepTimerChoice.successor(in: queue, choice: .endOfAlbum) == nil)
        queue.pauseAtSleepBoundary()
        #expect(!queue.isPlaying)
        #expect(queue.currentEntry == entries[2])
        #expect(queue.position == 0)
        #expect(queue.entries == entries && queue.repeatMode == repeatMode)
        queue.resume()
        #expect(queue.isPlaying && queue.currentEntry == entries[2])

        queue.next()
        #expect(PlaybackSleepTimerChoice.successor(in: queue, choice: .endOfQueue) == nil)
        queue.pauseAtSleepBoundary()
        #expect(queue.isAtEnd && queue.currentEntry == entries[3])
        #expect(queue.entries == entries && queue.repeatMode == repeatMode)
    }
}
