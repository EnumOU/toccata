import Testing
@testable import ToccataCore

@Test func noSelectionUntilMusicIsChosen() {
    var queue = PlaybackQueue()
    queue.togglePlayback()
    queue.resume()
    queue.next()
    queue.previous()
    queue.toggleShuffle()
    queue.cycleRepeat()
    queue.seek(to: 12)
    queue.replay()
    queue.tick()
    queue.clearUpcoming()
    #expect(queue == PlaybackQueue())
    #expect(queue.current == nil)
    #expect(queue.history.isEmpty && queue.upcoming.isEmpty)
    #expect(!queue.isAtEnd)
    #expect(NowPlayingTrackState.from(queue: queue, engineState: .idle) == nil)
    let snapshot = PersistedPlaybackQueueSnapshot.capture(from: queue) { $0.id }
    #expect(snapshot == .notPersistable(skippedCount: 0))

    queue.play(SampleLibrary.queue, from: 1)
    #expect(queue.current == SampleLibrary.queue[1])
    #expect(queue.isPlaying)
}

@Test(arguments: PlaybackQueue.EnqueuePlacement.allCases)
func firstEnqueueSelectsWithoutAutoplay(_ placement: PlaybackQueue.EnqueuePlacement) {
    var queue = PlaybackQueue()
    let songs = Array(SampleLibrary.queue.prefix(2))
    let ids = queue.enqueue(songs, placement: placement)
    #expect(queue.currentEntry?.id == ids.first)
    #expect(queue.current == songs.first)
    #expect(queue.upcoming.map(\.song) == Array(songs.dropFirst()))
    #expect(!queue.isPlaying)
    queue.resume()
    #expect(queue.isPlaying)
    #expect(queue.currentEntry?.id == ids.first)
}

@Test func legacyQueueKeepsRealEntriesAndSkipsRemovedFixtures() {
    let songs = SampleLibrary.queue
    let queue = PlaybackQueue(songs: [songs[0], songs[1], songs[0]], index: 1, position: 2)
    let capture = PersistedPlaybackQueueSnapshot.capture(from: queue) {
        $0.id == songs[1].id ? "fixture:continuous-part-1" : "jf:kept"
    }
    guard case .captured(let snapshot, _) = capture,
          case .restored(let saved) = snapshot.restoreQueue(resolvedSongsByMediaID: ["jf:kept": songs[0]]) else {
        Issue.record("Expected to restore both occurrences of the surviving track")
        return
    }
    #expect(saved.queue.entries == [queue.entries[0], queue.entries[2]])
    #expect(saved.queue.currentEntry == queue.entries[2])
    #expect(saved.queue.position == 0)
    #expect(!saved.queue.isPlaying)
    #expect(saved.missingTrackCount == 1)
}

@Test func galleryFixtures() {
    let library = SampleLibrary.library
    #expect(Set(library.albums.map(\.id)).count == 12)
    #expect(Set(library.songs.map(\.id)).count == 134)
    #expect(library.songs.allSatisfy { $0.duration > 0 })
    #expect(SampleLibrary.queue.first?.title == "Rosewood")
    #expect(SampleLibrary.featured.title == "Migration")
    #expect(SampleLibrary.recentlyPlayed.first?.title == "Awake")
    #expect(SampleLibrary.favorites.isSubset(of: Set(library.songs.map(\.id))))
}

@Test func librarySearch() {
    let library = SampleLibrary.library
    #expect(library.search(" boNOBO ").albums.count == 2)
    #expect(library.search("como me").songs.first?.artist == "Khruangbin")
    #expect(library.search("road").playlists.first?.title == "On the road")
    #expect(library.search("Rosewood").songs.map(\.id) == ["fragments/3"])
}

@Test func duplicateQueueEntries() throws {
    var queue = PlaybackQueue(songs: SampleLibrary.queue, position: 84)
    let song = try #require(queue.current)
    queue.enqueue([song, song], next: true)
    let first = try #require(queue.upcoming.first)
    queue.remove(first.id)
    let second = try #require(queue.upcoming.first)
    #expect(first.id != second.id)
    #expect(first.song == second.song)
    #expect(queue.position == 84)
    queue.jump(to: second.id)
    #expect(queue.index == 1)
    #expect(queue.position == 0)
    #expect(queue.isPlaying)
}

@Test func shufflePreservesHistoryAndEdits() throws {
    var queue = PlaybackQueue(songs: SampleLibrary.queue, index: 2, position: 40)
    let original = queue.entries
    queue.toggleShuffle()
    #expect(queue.entries.prefix(3) == original.prefix(3))
    let removed = try #require(queue.upcoming.first)
    queue.remove(removed.id)
    let current = try #require(queue.current)
    queue.enqueue([current], next: true)
    queue.enqueue([current], next: false)
    queue.toggleShuffle()
    #expect(queue.position == 40)
    #expect(queue.upcoming.dropFirst().dropLast().map(\.id) == original.dropFirst(3).filter { $0.id != removed.id }.map(\.id))
    queue.clearUpcoming()
    #expect(queue.upcoming.isEmpty)
    #expect(queue.entries == Array(original.prefix(3)))
}

@Test func endRepeatAndReplay() throws {
    var queue = PlaybackQueue(songs: Array(SampleLibrary.queue.prefix(2)))
    queue.togglePlayback()
    queue.seek(to: try #require(queue.current).duration - 1)
    queue.tick()
    #expect(queue.index == 1)
    queue.repeatMode = .one
    queue.seek(to: try #require(queue.current).duration - 1)
    queue.tick()
    #expect(queue.position == 0 && queue.index == 1)
    queue.repeatMode = .all
    queue.next()
    #expect(queue.index == 0 && queue.isPlaying)
    queue.repeatMode = .off
    queue.next()
    queue.next()
    #expect(!queue.isPlaying)
    queue.togglePlayback()
    #expect(queue.index == 0 && queue.isPlaying && queue.position == 0)
}
