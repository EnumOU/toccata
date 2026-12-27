import Testing
@testable import ToccataCore

struct PlaybackQueueProgressTests {
    private let song = Song(album: SampleLibrary.queue[0].album,
                            track: .init(number: 1, title: "Unknown runtime", duration: 1))

    @Test func transitionAfterRemovalDoesNotSelectAnotherOccurrence() {
        var queue = PlaybackQueue()
        queue.play([song, song, song, song], from: 0)
        queue.seek(to: 0.75)
        let removed = queue.entries[1].id
        queue.removeUpcoming(id: removed)
        let before = queue
        let accepted = queue.adoptEngineTransition(to: removed)
        #expect(!accepted)
        #expect(queue == before)

        let repeated = queue.adoptEngineTransition(to: queue.entries[0].id)
        #expect(repeated && queue.position == 0 && queue.isPlaying)
        let adjacent = queue.adoptEngineTransition(to: queue.entries[1].id)
        #expect(adjacent && queue.index == 1 && queue.isPlaying)
        queue.pause()
        let reordered = queue.adoptEngineTransition(to: queue.entries[0].id)
        #expect(reordered && queue.index == 0 && !queue.isPlaying)
    }

    @Test func publishOnlyUnexpectedProgressOrChangedMetadata() throws {
        var queue = PlaybackQueue()
        queue.play([song, song], from: 0)
        queue.updatePlayback(position: 1, duration: 100)
        let start = try #require(NowPlayingTrackState.from(queue: queue, engineState: .playing))
        for tick in 1...100 {
            let time = Double(tick) / 5
            queue.updatePlayback(position: 1 + time, duration: 100)
            let next = try #require(NowPlayingTrackState.from(queue: queue, engineState: .playing))
            #expect(next.isProjectedProgress(from: start, after: time))
        }
        let current = try #require(NowPlayingTrackState.from(queue: queue, engineState: .playing))
        #expect(!current.isProjectedProgress(from: start, after: 19))
        let favorite = try #require(NowPlayingTrackState.from(queue: queue, engineState: .playing, favoriteState: .favorite))
        #expect(!favorite.isProjectedProgress(from: start, after: 20))
        let changed = try #require(NowPlayingTrackState.from(queue: queue, engineState: .playing, sessionEpoch: 1))
        #expect(!changed.isProjectedProgress(from: start, after: 20))
        queue.pause()
        let paused = try #require(NowPlayingTrackState.from(queue: queue, engineState: .paused))
        #expect(!paused.isProjectedProgress(from: start, after: 20))
        #expect(paused.isProjectedProgress(from: paused, after: 1))
        queue.seek(to: 21.1)
        let seek = try #require(NowPlayingTrackState.from(queue: queue, engineState: .paused))
        #expect(!seek.isProjectedProgress(from: paused, after: 1))
    }

    @Test(arguments: [0, 1])
    func pausePastCatalogDuration(index: Int) throws {
        var queue = PlaybackQueue()
        queue.play([song, song], from: index)
        let entry = queue.currentEntry
        queue.updatePlayback(position: 17.25, duration: 0)
        queue.pause()
        #expect(!queue.isAtEnd)
        let paused = try #require(NowPlayingTrackState.from(queue: queue, engineState: .paused))
        #expect(paused.elapsed == 17.25)
        #expect(queue.position == 17.25)
        queue.resume()
        #expect(queue.currentEntry == entry && queue.position == 17.25)
        var restored = try #require(PlaybackQueue(restoredEntries: queue.entries, currentIndex: index,
                                                  position: queue.position))
        restored.togglePlayback()
        #expect(restored.currentEntry == entry && restored.position == 17.25)
    }

    @Test func completionRequiresTrackFinish() {
        var queue = PlaybackQueue()
        queue.play([song, song], from: 1)
        queue.updatePlayback(position: 32.5, duration: 32.5)
        queue.pause()
        #expect(!queue.isAtEnd)
        queue.togglePlayback()
        #expect(queue.index == 1 && queue.position == 32.5)
        queue.next()
        #expect(queue.isAtEnd && queue.position == 32.5)
        queue.updatePlayback(position: 32.5, duration: 32.5)
        #expect(queue.isAtEnd)
        var scrubbed = queue
        scrubbed.seek(to: 12)
        scrubbed.resume()
        #expect(scrubbed.index == 1 && scrubbed.position == 12)
        queue.resume()
        #expect(queue.index == 0 && queue.position == 0 && queue.isPlaying)
        #expect(queue.playbackDuration == 1)
    }
}
