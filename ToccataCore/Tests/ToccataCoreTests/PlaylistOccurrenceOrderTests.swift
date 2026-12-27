import Testing
@testable import ToccataCore

struct PlaylistOccurrenceOrderTests {
    private func identify(_ ids: [String]) -> [ServerPlaylistEntry] {
        PlaylistOccurrenceOrder.identify(ids.enumerated().map {
            ServerPlaylistEntry(playlistItemID: $0.element, trackID: $0.element, position: $0.offset)
        })
    }

    @Test func sortedAndShuffledPlaybackTracksExactlyOneDuplicate() throws {
        let songs = SampleLibrary.library.songs
        let playlist = Playlist(id: "list", title: "List", songs: [songs[0], songs[1], songs[0]])
        let rows = BrowseEngine.sortPlaylistTracks(playlist, by: .playlistOrder, direction: .descending)
        let source = RecentPlaybackSource.playlist(playlist.id)
        var queue = PlaybackQueue(songs: songs)
        for shuffled in [false, true] {
            let request = try #require(BrowseEngine.playRequest(for: rows, shuffled: shuffled, source: source))
            request.apply(to: &queue)
            let positions = try #require(request.playlistIndices)
            let context = PlaybackSourceContext(source: source, queue: queue, originalIndices: positions)
            let ids = queue.shuffleOriginalOrder ?? queue.entries.map(\.id)
            for (id, index) in zip(ids, [2, 1, 0]) {
                queue.jump(to: id)
                let entry = try #require(queue.currentEntry)
                #expect(context.playlistIndex(for: entry, in: playlist) == index)
                #expect(context.source(for: entry) == source)
            }
            queue.enqueue([songs[0]], next: true)
            queue.next()
            let added = try #require(queue.currentEntry)
            #expect(context.source(for: added) == nil)
        }
    }

    @Test func changedDownloadsKeepTheSelectedDuplicateAndSourcePositions() throws {
        let songs = SampleLibrary.library.songs
        let playlist = Playlist(id: "offline", title: "Offline", songs: [songs[0], songs[1], songs[0], songs[2]])
        let source = RecentPlaybackSource.playlist(playlist.id)
        let sorted = BrowseEngine.sortPlaylistTracks(playlist, by: .playlistOrder, direction: .descending)
        let request = try #require(BrowseEngine.playRequest(for: sorted, startingAt: 3, source: source))
        let remaining = try #require(request.retainingSongs { $0.id == songs[0].id })
        #expect(remaining.songs.map(\.id) == [songs[0].id, songs[0].id])
        #expect(remaining.startIndex == 1)
        #expect(remaining.playlistIndices == [2, 0])
        #expect(remaining.source == source)
        #expect(request.retainingSongs { $0.id != songs[0].id } == nil)

        let natural = BrowsePlayRequest(songs: playlist.songs, startIndex: 2, shuffled: true, source: source)
        let shuffled = try #require(natural.retainingSongs { $0.id == songs[0].id })
        #expect(shuffled.shuffled)
        #expect(shuffled.playlistIndices == [0, 2])
        #expect(shuffled.startIndex == 1)
        #expect(shuffled.retainingSongs { _ in false } == nil)
    }

    @Test func duplicatedServerIDsRequireTheSameCompleteOrder() throws {
        let ids = ["one", "two", "one", "three"]
        let rows = identify(ids)
        #expect(Set(rows.map(\.id)).count == ids.count)
        #expect(rows[1].id == "two")
        let chosen = rows[2].id
        let moved = try PlaylistOccurrenceOrder.changing(chosen, to: 0, in: rows, inventory: ids)
        #expect(moved == ["one", "one", "two", "three"])
        #expect(try PlaylistOccurrenceOrder.changing(chosen, to: nil, in: rows, inventory: ids) == ["one", "two", "three"])
        #expect(throws: LibraryEditingError.entryNotFound) {
            try PlaylistOccurrenceOrder.changing(chosen, to: nil, in: identify(moved), inventory: moved)
        }
        for incomplete in [nil, ids + ["hidden"], Array(ids.reversed())] {
            #expect(throws: LibraryEditingError.uncertainOutcomeUnresolved) {
                try PlaylistOccurrenceOrder.changing(chosen, to: 1, in: rows, inventory: incomplete)
            }
        }
    }

    @Test func uncertainAddOnlyCountsNewCopies() {
        let original = identify(["one", "two"])
        let current = identify(["one", "two", "one"])
        let result = LibraryEditingReconciler.reconcilePlaylistAdd(
            baseline: original, after: current, requestedTrackIDs: ["one", "one"]
        )
        #expect(result == .partiallyApplied(addedEntryIDs: [current[2].id], remainingTrackIDs: ["one"]))
    }

    @Test func nativeOccurrenceIDsStayUntouched() {
        let rows = ["a", "b"].enumerated().map {
            ServerPlaylistEntry(playlistItemID: $0.element, trackID: "one", position: $0.offset)
        }
        #expect(PlaylistOccurrenceOrder.identify(rows) == rows)
    }
}
