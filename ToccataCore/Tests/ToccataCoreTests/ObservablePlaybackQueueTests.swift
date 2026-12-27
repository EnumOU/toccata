import Observation
import Synchronization
import Testing
@testable import ToccataCore

@MainActor
struct ObservablePlaybackQueueTests {
    private let playback = ObservablePlaybackQueue()
    private let song = SampleLibrary.queue[0]

    private func observe(_ read: () -> Void) -> () -> Bool {
        let changed = Mutex(false)
        withObservationTracking(read) {
            changed.withLock { $0 = true }
        }
        return { changed.withLock { $0 } }
    }

    @Test func snapshotsAndSeeksOnlyNotifyProgressReaders() {
        playback.queue.play([song])
        let entry = observe { _ = playback.queue.current }
        let structure = observe { _ = playback.queue.entries }
        let state = observe { _ = playback.queue.isPlaying }
        let playing = observe { _ = playback.isPlaying }
        let presence = observe { _ = playback.hasEntries }
        let elapsed = observe { _ = playback.position }
        let duration = observe { _ = playback.duration }
        playback.queue.updatePlayback(position: 2, duration: song.duration + 1)
        #expect(elapsed() && duration())
        #expect(playback.position == 2 && playback.duration == song.duration + 1)

        let repeated = observe { _ = playback.position }
        playback.queue.updatePlayback(position: 2, duration: song.duration + 2)
        #expect(!repeated())
        playback.queue.seek(to: 3)
        #expect(repeated())
        #expect(playback.queue.position == 3 && playback.position == 3)
        #expect(!entry() && !structure() && !state())
        #expect(!playing() && !presence())
    }

    @Test func editsTransportAndReplacementNotifyReaders() {
        let presence = observe { _ = playback.hasEntries }
        playback.queue.play([song])
        #expect(presence() && playback.hasEntries)
        let structure = observe { _ = playback.queue.entries }
        playback.queue.enqueue([song], next: false)
        #expect(structure())
        playback.queue.seek(to: 5)
        let elapsed = observe { _ = playback.position }
        let entry = observe { _ = playback.queue.currentEntry }
        playback.queue.next()
        #expect(entry() && elapsed() && playback.position == 0)
        let state = observe { _ = playback.queue.isPlaying }
        let playing = observe { _ = playback.isPlaying }
        playback.queue.pause()
        #expect(state() && playing() && !playback.isPlaying)
        let mode = observe { _ = playback.queue.repeatMode }
        playback.queue.cycleRepeat()
        #expect(mode())
        let replaced = observe { _ = playback.queue.current }
        playback.queue = PlaybackQueue()
        #expect(replaced() && !playback.hasEntries && playback.duration == 0)
    }
}
