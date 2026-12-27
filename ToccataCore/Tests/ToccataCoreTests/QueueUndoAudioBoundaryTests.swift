import Foundation
import Testing
@testable import ToccataCore

struct QueueUndoAudioBoundaryTests {
    @Test(arguments: [95.5, 105.5])
    func undoClearUsesLiveDecodedBoundaryForDuplicate(duration: Double) throws {
        let song = Album(id: "fixture", artist: "Artist", title: "Album", year: "2026", tracks: [
            .init(number: 1, title: "Track", duration: 100)
        ]).songs[0]
        var queue = PlaybackQueue(songs: [song, song], position: 90)
        queue.resume()
        let first = try #require(queue.currentEntry)
        let second = try #require(queue.upcoming.first)
        let generation = UUID()
        let now = ContinuousClock.now
        let offer = try #require(PlaybackQueueUndo(
            action: .clearUpcoming, queue: queue, accountGeneration: generation, now: now
        ) { $0.id })
        queue.clearUpcoming()
        queue.updatePlayback(position: duration - 1.5, duration: duration)

        var restored = try #require(offer.restore(
            into: queue, accountGeneration: generation, now: now.advanced(by: .seconds(1))
        ) { id in id == song.id ? song : nil })
        #expect(restored.playbackDuration == duration)
        restored.tick()
        #expect(restored.currentEntry == first)
        #expect(restored.position == duration - 0.5)
        restored.tick()
        #expect(restored.currentEntry == second)
        #expect(restored.position == 0)
        #expect(restored.playbackDuration == song.duration)
    }
}
