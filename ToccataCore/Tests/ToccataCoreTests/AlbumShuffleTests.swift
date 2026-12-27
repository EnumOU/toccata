import Testing
@testable import ToccataCore

struct AlbumShuffleTests {
    @Test func filtersToSourceAndVisibleSongsAndCompletedDownloads() throws {
        let catalog = fixture()
        let albums = catalog.library.albums
        let first = try #require(albums.first { $0.title == "Discs" })
        let ignored = try #require(first.songs.first { $0.id == "jf:disc1-b" })
        let filter = LibraryVisibilityFilter(
            preferences: LibraryPreferences(
                disabledLibraryIDs: ["excluded"], ignoredTracks: [IgnoredTrackRecord(song: ignored)]
            ),
            membership: LibraryMembershipSnapshot(
                libraries: [JellyfinMusicLibrary(id: "excluded", name: "Excluded")],
                trackIDsByLibraryID: ["excluded": ["disc2-b", "excluded-a"]]
            )
        )
        let eligible = filter.project(catalog: catalog).eligibleSongIDs
        let source = albums.filter { $0.title != "Outside Source" }
        var rng = SeededGenerator(state: 3)
        let online = AlbumShuffle(eligibleSongIDs: eligible)
        let onlineRequest = try #require(online.playRequest(for: source, using: &rng))
        #expect(Set(onlineRequest.songs.map(\.id)) == [
            "jf:disc1-a", "jf:disc2-a", "jf:live-a", "jf:live-b", "jf:other-a", "jf:other-b"
        ])

        let offline = AlbumShuffle(
            eligibleSongIDs: eligible,
            downloadedSongIDs: ["jf:disc1-b", "jf:disc2-a", "jf:disc2-b", "jf:outside-a", "jf:other-b"]
        )
        let offlineRequest = try #require(offline.playRequest(for: source, using: &rng))
        #expect(offline.isAvailable(in: source))
        #expect(Set(offlineRequest.songs.map(\.id)) == ["jf:disc2-a", "jf:other-b"])
        let unavailable = source.filter { $0.id != first.id && !$0.songs.contains { $0.id == "jf:other-b" } }
        #expect(!offline.isAvailable(in: unavailable))
        #expect(offline.playRequest(for: unavailable, using: &rng) == nil)
    }

    @Test func shufflesDistinctReleasesInCanonicalBlocksAndRestoresTheirOrder() throws {
        let catalog = fixture()
        // Present the multidisc source out of order and repeat its ID in the source.
        let albums = catalog.library.albums.filter { ["Discs", "Live"].contains($0.title) }.map {
            Album(id: $0.id, artist: $0.artist, title: $0.title, year: $0.year, tracks: $0.tracks.reversed())
        }
        let firstAlbum = try #require(albums.first)
        let eligible = Set(albums.flatMap(\.songs).map(\.id))
        let shuffle = AlbumShuffle(eligibleSongIDs: eligible)
        let expectedByAlbum = Dictionary(uniqueKeysWithValues: albums.map { album in
            (album.id, AlbumPresentationBuilder.build(
                album: album, syncedTracksByItemID: catalog.syncedTracksByItemID
            ).orderedSongs.map(\.id))
        })
        var observedOrders = Set<[Album.ID]>()
        for seed in 0..<12 {
            var rng = SeededGenerator(state: UInt64(seed))
            let request = try #require(shuffle.playRequest(
                for: albums + [firstAlbum],
                syncedTracksByItemID: catalog.syncedTracksByItemID,
                source: .genre("Live music"),
                using: &rng
            ))
            let order = request.songs.map { $0.album.id }.reduce(into: [Album.ID]()) { runs, id in
                if runs.last != id { runs.append(id) }
            }
            #expect(order.count == 3)
            #expect(Set(order) == Set(albums.map(\.id)))
            #expect(request.songs.map(\.id) == order.flatMap { expectedByAlbum[$0] ?? [] })
            observedOrders.insert(order)
        }
        #expect(observedOrders.count > 1)
        let discs = try #require(albums.first { $0.title == "Discs" })
        #expect(expectedByAlbum[discs.id] == ["jf:disc1-a", "jf:disc1-b", "jf:disc2-a", "jf:disc2-b"])

        var rng = SeededGenerator(state: 27)
        let request = try #require(shuffle.playRequest(
            for: albums, tracksBySongID: catalog.tracksBySongID, source: .artist("Fixture"), using: &rng
        ))
        var queue = PlaybackQueue()
        BrowsePlayRequest(songs: albums.flatMap(\.songs), shuffled: true).apply(to: &queue, using: &rng)
        #expect(queue.isShuffled)
        request.apply(to: &queue, using: &rng)
        #expect(!queue.isShuffled)
        #expect(queue.current?.id == request.songs.first?.id)
        #expect(queue.upcoming.map(\.song.id) == request.songs.dropFirst().map(\.id))
        queue.next()
        queue.seek(to: 2)

        let store = PlaybackQueueStore(storage: InMemoryPlaybackQueueStorage())
        _ = try store.save(queue, for: .local, mediaIDForSong: { $0.id })
        let songsByID = Dictionary(uniqueKeysWithValues: request.songs.map { ($0.id, $0) })
        guard case let .restored(result) = store.restore(for: .local, resolveSong: { songsByID[$0] }) else {
            Issue.record("Expected album shuffle queue to restore")
            return
        }
        let restored = result.queue
        #expect(restored.entries.map(\.id) == queue.entries.map(\.id))
        #expect(restored.currentEntry?.id == queue.currentEntry?.id)
        #expect(restored.upcoming.map(\.song.id) == queue.upcoming.map(\.song.id))
        #expect(restored.position == 2)
        #expect(!restored.isShuffled)
        #expect(!restored.isPlaying)
    }

    private func fixture() -> PlaybackCatalog {
        let entries: [(id: String, album: String, title: String, disc: Int, number: Int)] = [
            ("disc2-b", "discs", "Discs", 2, 2),
            ("disc1-b", "discs", "Discs", 1, 2),
            ("disc2-a", "discs", "Discs", 2, 1),
            ("disc1-a", "discs", "Discs", 1, 1),
            ("live-a", "first-live", "Live", 1, 1),
            ("live-b", "first-live", "Live", 1, 2),
            ("other-a", "second-live", "Live", 1, 1),
            ("other-b", "second-live", "Live", 1, 2),
            ("outside-a", "outside", "Outside Source", 1, 1),
            ("excluded-a", "excluded", "Excluded", 1, 1)
        ]
        return PlaybackCatalog(tracks: entries.map {
            SyncedTrack(track: JellyfinTrack(
                id: $0.id, title: $0.id, artist: "Fixture", albumID: $0.album, albumTitle: $0.title,
                discNumber: $0.disc, trackNumber: $0.number, durationSeconds: 30
            ))
        }, playlists: [])
    }

    private struct SeededGenerator: RandomNumberGenerator {
        var state: UInt64

        mutating func next() -> UInt64 {
            state = state &* 6_364_136_223_846_793_005 &+ 1
            return state
        }
    }
}
