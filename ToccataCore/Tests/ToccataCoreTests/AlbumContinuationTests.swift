import Foundation
import Testing
@testable import ToccataCore

struct AlbumContinuationTests {
    private let catalog = PlaybackCatalog(tracks: [
        ("five", "album", 2, 2),
        ("two", "album", 1, 2),
        ("four", "album", 2, 1),
        ("one", "album", 1, 1),
        ("three", "album", 1, 3),
        ("mix", "other", 1, 1)
    ].map { id, album, disc, number in
        SyncedTrack(track: JellyfinTrack(
            id: id, title: id, artist: "Fixture", albumID: album, albumTitle: album,
            discNumber: disc, trackNumber: number, durationSeconds: 30
        ))
    }, playlists: [])

    @Test func insertsAfterTheCurrentOccurrenceAndResumesTheShuffledMix() throws {
        let songs = try ["mix", "three", "one", "four", "mix"].map { id in
            try #require(catalog.songsByItemID[id])
        }
        let entries = songs.map(PlaybackQueue.Entry.init(song:))
        let originalOrder = [entries[3].id, entries[1].id, entries[0].id, entries[4].id, entries[2].id]
        var queue = try #require(PlaybackQueue(
            restoredEntries: entries, currentIndex: 1, position: 13,
            repeatMode: .all, shuffleOriginalOrder: originalOrder
        ))
        queue.sourceContext = PlaybackSourceContext(source: .playlist("mix"), queue: queue, originalIndices: Array(entries.indices))
        queue.togglePlayback()
        let before = queue

        let inserted = queue.playNext(remaining(in: queue))
        try #require(inserted.count == 2)
        #expect(queue.currentEntry == before.currentEntry)
        #expect(queue.history.elementsEqual(before.history))
        #expect(queue.position == 13)
        #expect(queue.isPlaying)
        #expect(queue.repeatMode == .all)
        #expect(queue.sourceContext == before.sourceContext)
        #expect(queue.isShuffled)
        #expect(queue.upcoming.map(\.song.id) == ["jf:four", "jf:five", "jf:one", "jf:four", "jf:mix"])
        #expect(queue.upcoming.dropFirst(2).elementsEqual(before.upcoming))
        #expect(queue.shuffleOriginalOrder == inserted + originalOrder)
        #expect(remaining(in: queue).isEmpty)

        var edited = queue
        edited.remove(inserted[0])
        #expect(edited.upcoming.map(\.id) == [inserted[1]] + before.upcoming.map(\.id))

        var unshuffled = queue
        unshuffled.toggleShuffle()
        #expect(unshuffled.upcoming.map(\.id) == inserted + [entries[3].id, entries[4].id, entries[2].id])

        queue.next()
        #expect(queue.currentEntry?.id == inserted[0])
        #expect(remaining(in: queue).isEmpty)
        queue.next()
        #expect(queue.currentEntry?.id == inserted[1])
        queue.next()
        #expect(queue.currentEntry == before.upcoming.first)
    }

    @Test func filtersVisibilityAndDownloadsAfterLocatingTheCurrentTrack() throws {
        let three = try #require(catalog.songsByItemID["three"])
        let four = try #require(catalog.songsByItemID["four"])
        let five = try #require(catalog.songsByItemID["five"])
        let filter = LibraryVisibilityFilter(
            preferences: LibraryPreferences(
                disabledLibraryIDs: ["hidden"], ignoredTracks: [IgnoredTrackRecord(song: four)]
            ),
            membership: LibraryMembershipSnapshot(
                libraries: [JellyfinMusicLibrary(id: "hidden", name: "Hidden")],
                trackIDsByLibraryID: ["hidden": ["three"]]
            )
        )
        let eligible = filter.project(catalog: catalog).eligibleSongIDs
        #expect(!eligible.contains(three.id))

        // The current occurrence can carry a partial album from Downloads.
        let partial = try #require(three.album.selectingSongs(in: [three.id, five.id]))
        let queue = PlaybackQueue(songs: partial.songs, position: 9)
        let currentOnly = PlaybackQueue(songs: [try #require(queue.current)], position: 9)
        #expect(remaining(in: currentOnly, eligible: eligible, downloaded: [three.id, four.id, five.id]) == [five])
        #expect(remaining(in: currentOnly, eligible: eligible, downloaded: [three.id, four.id]).isEmpty)
        #expect(remaining(in: currentOnly, downloaded: [three.id, five.id]) == [five])
        #expect(remaining(in: queue, eligible: eligible, downloaded: [three.id, five.id]).isEmpty)
    }

    @Test func availabilityRequiresAnAnchorAndTheEntireRemainderToBeNext() throws {
        let three = try #require(catalog.songsByItemID["three"])
        let four = try #require(catalog.songsByItemID["four"])
        let five = try #require(catalog.songsByItemID["five"])
        #expect(remaining(in: PlaybackQueue()).isEmpty)
        #expect(remaining(in: PlaybackQueue(songs: [five])).isEmpty)
        let missing = Album.Track(number: 3, title: "Unknown", duration: 30, jellyfinID: "unknown")
        #expect(remaining(in: PlaybackQueue(songs: [Song(album: three.album, track: missing)])).isEmpty)
        #expect(remaining(in: PlaybackQueue(songs: [three, four, five, four])).isEmpty)
        #expect(remaining(in: PlaybackQueue(songs: [three, four, four, five])) == [four, five])
        #expect(remaining(in: PlaybackQueue(songs: [three, five, four])) == [four, five])
    }

    @Test func endOfAlbumTimerFollowsInsertedTracksAndPausesBeforeOriginalMix() throws {
        let three = try #require(catalog.songsByItemID["three"])
        let mix = try #require(catalog.songsByItemID["mix"])
        var queue = PlaybackQueue(songs: [three, mix])
        let originalNext = try #require(queue.upcoming.first)
        let timer = PlaybackSleepTimerChoice.endOfAlbum
        #expect(timer.boundaryEntry(in: queue) == queue.currentEntry)
        let inserted = queue.playNext(remaining(in: queue))
        try #require(inserted.count == 2)
        #expect(timer.boundaryEntry(in: queue)?.id == inserted.last)
        for id in inserted {
            #expect(PlaybackSleepTimerChoice.successor(in: queue, choice: timer)?.id == id)
            queue.next()
        }
        #expect(PlaybackSleepTimerChoice.successor(in: queue, choice: timer) == nil)
        queue.pauseAtSleepBoundary()
        #expect(queue.currentEntry == originalNext)
        #expect(!queue.isPlaying)
    }

    @Test func undoClearRestoresAlbumBoundaryWithoutRewindingPlayback() throws {
        let three = try #require(catalog.songsByItemID["three"])
        let mix = try #require(catalog.songsByItemID["mix"])
        var queue = PlaybackQueue(songs: [three, mix])
        queue.resume()
        queue.repeatMode = .one
        let original = queue
        let inserted = queue.playNext(remaining(in: queue))
        try #require(inserted.count == 2)
        #expect(PlaybackQueueUndo.isQueueEdit(from: original, to: queue))
        let account = UUID()
        let undo = PlaybackQueueUndo(action: .clearUpcoming, queue: queue, accountGeneration: account) { $0.id }
        let offer = try #require(undo)
        let songs = queue.entries.map(\.song)
        queue.clearUpcoming()
        queue.seek(to: 7.5)
        #expect(PlaybackSleepTimerChoice.successor(in: queue, choice: .endOfAlbum) == nil)
        let restored = try #require(offer.restore(into: queue, accountGeneration: account) { id in
            songs.first { $0.id == id }
        })
        #expect(restored.isPlaying)
        #expect(restored.position == 7.5)
        #expect(PlaybackSleepTimerChoice.successor(in: restored, choice: .endOfAlbum)?.id == inserted.first)
        #expect(PlaybackSleepTimerChoice.endOfAlbum.boundaryEntry(in: restored)?.id == inserted.last)
        #expect(restored.upcoming.last == original.upcoming.first)
    }

    private func remaining(
        in queue: PlaybackQueue, eligible: Set<Song.ID>? = nil, downloaded: Set<Song.ID>? = nil
    ) -> [Song] {
        catalog.albumContinuation(
            for: queue, eligibleSongIDs: eligible ?? Set(catalog.library.songs.map(\.id)),
            downloadedSongIDs: downloaded
        )
    }
}
