import Testing
import ToccataCore

@Suite struct PlaybackCatalogTests {
    private func song(_ id: String, number: Int, plays: Int = 0, artist: String = "Piano") -> SyncedTrack {
        SyncedTrack(track: JellyfinTrack(id: id, title: id, artist: artist, albumID: "suite", albumTitle: "Suite",
                                       trackNumber: number, durationSeconds: 198.375, normalizationGainDB: -6),
                    isFavorite: id == "second", playCount: plays)
    }

    @Test func movingATrackDoesNotChangeItsIdentityOrPlayTheWrongSong() throws {
        let original = PlaybackCatalog(tracks: [song("first", number: 1), song("second", number: 2)], playlists: [])
        let edited = PlaybackCatalog(tracks: [song("second", number: 2), song("first", number: 3)], playlists: [])
        let queued = try #require(original.library.songs.first)
        #expect(queued.id == edited.library.songs.last?.id)
        #expect(edited.tracksBySongID[queued.id]?.id == "first")
        #expect(edited.tracksBySongID[queued.id]?.normalizationGainDB == -6)
        #expect(queued.duration == 198.375)
        #expect(edited.favorites == [edited.library.songs[0].id])
    }

    @Test func orderedPlaylistAndTopSongsHavePlayableSources() {
        let tracks = [song("first", number: 1), song("second", number: 2, plays: 4),
                      song("third", number: 3, plays: 8, artist: "Cello")]
        let list = SyncedPlaylist(id: "list", title: "Favorites", trackIDs: ["second", "first", "missing", "second"])
        let catalog = PlaybackCatalog(tracks: tracks, playlists: [list])
        #expect(catalog.library.playlists.first?.songs.map(\.title) == ["second", "first", "second"])
        #expect(catalog.topSongs(by: "piano").map(\.title) == ["second", "first"])
        #expect(catalog.topSongs(by: "Piano", limit: 1).first?.title == "second")
        #expect(catalog.topSongs(by: "Other").isEmpty)
        #expect(catalog.library.songs.allSatisfy { catalog.tracksBySongID[$0.id] != nil })
        #expect(PlaybackCatalog.fixtureAlbum.songs.map(\.duration) == AudioFixtures.tracks.map(\.duration))
    }

    @Test func albumQueueAndDisplayedRowsUseTheSameDiscAndTrackOrder() throws {
        let tracks: [SyncedTrack] = [
            ("disc2", "Finale", 2, 1),
            ("bonus10", "Bonus 10", 0, 0),
            ("same-b", "Bonus 2", -1, 0),
            ("same-a", "Bonus 2", 1, -1),
            ("very-late", "Last numbered track", 1, Int.max),
            ("opening", "Opening", 1, 1),
        ].map { (id: String, title: String, disc: Int, number: Int) in
            SyncedTrack(track: JellyfinTrack(id: id, title: title, artist: "Piano", albumID: "suite",
                                            albumTitle: "Suite", discNumber: disc, trackNumber: number,
                                            durationSeconds: 30))
        }
        let expected = ["opening", "very-late", "same-a", "same-b", "bonus10", "disc2"]
        for input in [tracks, Array(tracks.reversed())] {
            let catalog = PlaybackCatalog(tracks: input, playlists: [])
            let album = try #require(catalog.library.albums.first)
            let detail = AlbumPresentationBuilder.build(album: album, tracksBySongID: catalog.tracksBySongID)
            #expect(detail.discSections.map(\.discNumber) == [1, 2])
            #expect(catalog.groups.first?.tracks.map(\.id) == expected)
            #expect(album.songs.compactMap(\.track.jellyfinID) == expected)
            #expect(detail.orderedSongs == album.songs)
            let row = try #require(detail.discSections.last?.items.first)
            var queue = PlaybackQueue(songs: album.songs)
            queue.play(album.songs, from: row.playbackIndex)
            #expect(queue.current == row.song)
            #expect(row.song.track.jellyfinID == "disc2")
        }
    }
}
