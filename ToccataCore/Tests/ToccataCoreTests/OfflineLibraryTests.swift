import Foundation
import Testing
@testable import ToccataCore

private struct OfflineDeterministicRNG: RandomNumberGenerator {
    private var state: UInt64

    init(seed: UInt64) {
        self.state = seed == 0 ? 0x9E37_79B9_7F4A_7C15 : seed
    }

    mutating func next() -> UInt64 {
        state &+= 0x9E37_79B9_7F4A_7C15
        var z = state
        z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
        z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
        return z ^ (z >> 31)
    }
}

@Suite("Offline Browsing, Exact Partial Membership & Intentional Duplicates")
struct OfflineLibraryTests {

    private struct Fixture {
        let library: Library
        let metadata: BrowseMetadataSnapshot
        let albumPartial: Album
        let albumComplete: Album
        let albumCloudOnly: Album
        let playlistWithDuplicates: Playlist
        let playlistCloudOnly: Playlist
    }

    private func makeFixture() -> Fixture {
        // Album 1: 4 tracks; tests will download only t1 and t3 (partial, including guest artist).
        let albumPartial = Album(
            id: "jf:alb-partial",
            artist: "Clara Vance",
            title: "Northern Light",
            year: "2024",
            tracks: [
                Album.Track(number: 1, title: "Aurora", duration: 210, jellyfinID: "t1", artist: "Clara Vance"),
                Album.Track(number: 2, title: "Cloud Only Interlude", duration: 150, jellyfinID: "t2", artist: "Clara Vance"),
                Album.Track(number: 3, title: "Winter Guest", duration: 240, jellyfinID: "t3", artist: "Bram Sol"),
                Album.Track(number: 4, title: "Undownloaded Finale", duration: 300, jellyfinID: "t4", artist: "Clara Vance")
            ]
        )

        // Album 2: 2 tracks; tests will download both (complete).
        let albumComplete = Album(
            id: "jf:alb-complete",
            artist: "Alden Reid",
            title: "Amber Glass",
            year: "2021",
            tracks: [
                Album.Track(number: 1, title: "Dawn", duration: 180, jellyfinID: "t5", artist: "Alden Reid"),
                Album.Track(number: 2, title: "Zenith", duration: 195, jellyfinID: "t6", artist: "Alden Reid")
            ]
        )

        // Album 3: 0 tracks downloaded.
        let albumCloudOnly = Album(
            id: "jf:alb-cloud",
            artist: "Zora Cloud",
            title: "Remote Horizon",
            year: "2023",
            tracks: [
                Album.Track(number: 1, title: "Streamed Only", duration: 200, jellyfinID: "t7", artist: "Zora Cloud")
            ]
        )

        let songsByID = Dictionary(
            uniqueKeysWithValues: (albumPartial.songs + albumComplete.songs + albumCloudOnly.songs).map { ($0.id, $0) }
        )

        // Intentional duplicates: t1 appears 3 times; t2 and t7 are undownloaded.
        let playlistWithDuplicates = Playlist(
            id: "pl-roadtrip",
            title: "Road Trip",
            songs: [
                songsByID["jf:t1"]!,
                songsByID["jf:t2"]!,
                songsByID["jf:t1"]!,
                songsByID["jf:t5"]!,
                songsByID["jf:t7"]!,
                songsByID["jf:t1"]!
            ]
        )

        let playlistCloudOnly = Playlist(
            id: "pl-cloud",
            title: "Cloud Only Mix",
            songs: [songsByID["jf:t2"]!, songsByID["jf:t7"]!]
        )

        let library = Library(
            albums: [albumPartial, albumComplete, albumCloudOnly],
            playlists: [playlistWithDuplicates, playlistCloudOnly]
        )

        let syncedTracks: [String: SyncedTrack] = [
            "t1": SyncedTrack(track: JellyfinTrack(id: "t1", title: "Aurora", artist: "Clara Vance", albumID: "alb-partial", albumTitle: "Northern Light", productionYear: 2024, trackNumber: 1, durationSeconds: 210), playCount: 12),
            "t3": SyncedTrack(track: JellyfinTrack(id: "t3", title: "Winter Guest", artist: "Bram Sol", albumID: "alb-partial", albumTitle: "Northern Light", productionYear: 2024, trackNumber: 3, durationSeconds: 240), playCount: 4),
            "t5": SyncedTrack(track: JellyfinTrack(id: "t5", title: "Dawn", artist: "Alden Reid", albumID: "alb-complete", albumTitle: "Amber Glass", productionYear: 2021, trackNumber: 1, durationSeconds: 180), playCount: 25),
            "t6": SyncedTrack(track: JellyfinTrack(id: "t6", title: "Zenith", artist: "Alden Reid", albumID: "alb-complete", albumTitle: "Amber Glass", productionYear: 2021, trackNumber: 2, durationSeconds: 195), playCount: 7)
        ]

        let metadata = BrowseMetadataSnapshot(
            syncedTracksByItemID: syncedTracks,
            cachedAlbums: [
                SyncedAlbum(id: "alb-partial", title: "Northern Light", artistName: "Clara Vance", productionYear: 2024),
                SyncedAlbum(id: "alb-complete", title: "Amber Glass", artistName: "Alden Reid", productionYear: 2021)
            ],
            cachedArtists: [
                SyncedArtist(id: "art-clara", name: "Clara Vance"),
                SyncedArtist(id: "art-bram", name: "Bram Sol"),
                SyncedArtist(id: "art-alden", name: "Alden Reid")
            ],
            cachedPlaylists: [
                SyncedPlaylist(id: "pl-roadtrip", title: "Road Trip", trackIDs: ["t1", "t2", "t1", "t5", "t7", "t1"]),
                SyncedPlaylist(id: "pl-cloud", title: "Cloud Only Mix", trackIDs: ["t2", "t7"])
            ]
        )

        return Fixture(
            library: library,
            metadata: metadata,
            albumPartial: albumPartial,
            albumComplete: albumComplete,
            albumCloudOnly: albumCloudOnly,
            playlistWithDuplicates: playlistWithDuplicates,
            playlistCloudOnly: playlistCloudOnly
        )
    }

    // MARK: - 1. Exact Partial Membership

    @Test func albumRemovalIncludesPendingTracksWithoutAddingThemToPlayback() throws {
        let snapshot = OfflineLibraryEngine.snapshot(
            from: makeFixture().library,
            downloadedSongIDs: ["jf:t1", "jf:t3", "jf:t5"]
        )
        let item = try #require(snapshot.albumItemsByID["jf:alb-partial"])
        #expect(item.album.songs.map(\.id) == ["jf:t1", "jf:t3"])
        #expect(item.removalItemIDs == ["t1", "t2", "t3", "t4"])
    }

    @Test func enforcesExactPartialMembershipAcrossAlbumsArtistsSongsAndPlaylists() {
        let fixture = makeFixture()
        var metadata = fixture.metadata
        metadata.includeUnattachedArtists = true
        let downloaded: Set<Song.ID> = ["jf:t1", "jf:t3", "jf:t5", "jf:t6", "jf:deleted-on-server"]

        let snapshot = OfflineLibraryEngine.snapshot(
            from: fixture.library,
            downloadedSongIDs: downloaded,
            metadata: metadata
        )

        #expect(!snapshot.isEmpty)
        #expect(snapshot.albumCount == 2)
        #expect(snapshot.songCount == 4)
        #expect(snapshot.playlistCount == 1)
        #expect(snapshot.artistCount == 3) // Alden Reid, Bram Sol, Clara Vance (Zora Cloud excluded!)

        // Every song in offline library is strictly downloaded.
        let offlineSongIDs = Set(snapshot.library.songs.map(\.id))
        #expect(offlineSongIDs == ["jf:t1", "jf:t3", "jf:t5", "jf:t6"])

        // Partial album has only t1 and t3 and reports partial counts accurately.
        let partialItem = snapshot.albumItemsByID["jf:alb-partial"]
        #expect(partialItem != nil)
        #expect(partialItem?.isPartial == true)
        #expect(partialItem?.isComplete == false)
        #expect(partialItem?.downloadedTrackCount == 2)
        #expect(partialItem?.totalTrackCount == 4)
        #expect(partialItem?.album.songs.map(\.id) == ["jf:t1", "jf:t3"])

        // Complete album reports isComplete == true.
        let completeItem = snapshot.albumItemsByID["jf:alb-complete"]
        #expect(completeItem?.isComplete == true)
        #expect(completeItem?.isPartial == false)
        #expect(completeItem?.album.songs.map(\.id) == ["jf:t5", "jf:t6"])

        // Cloud-only album and artist are completely absent.
        #expect(snapshot.albumItemsByID["jf:alb-cloud"] == nil)
        let artists = OfflineLibraryEngine.artists(in: snapshot, metadata: metadata)
        #expect(!artists.contains { $0.name == "Zora Cloud" })
        let bram = artists.first { $0.name == "Bram Sol" }
        #expect(bram?.songs.map(\.id) == ["jf:t3"])
        let clara = artists.first { $0.name == "Clara Vance" }
        #expect(Set(clara?.songs.map(\.id) ?? []) == ["jf:t1", "jf:t3"])
    }

    // MARK: - 2. Intentional Duplicates in Offline Playlists

    @Test func preservesIntentionalDuplicatesAndExactOccurrencePlaybackInOfflinePlaylists() throws {
        let fixture = makeFixture()
        let downloaded: Set<Song.ID> = ["jf:t1", "jf:t5"]

        let snapshot = OfflineLibraryEngine.snapshot(
            from: fixture.library,
            downloadedSongIDs: downloaded,
            metadata: fixture.metadata
        )

        let playlists = OfflineLibraryEngine.playlists(in: snapshot, metadata: fixture.metadata)
        #expect(playlists.count == 1)
        let roadTrip = playlists[0]
        #expect(roadTrip.id == "pl-roadtrip")
        #expect(roadTrip.isPartial == true)
        #expect(roadTrip.downloadedOccurrenceCount == 4)
        #expect(roadTrip.totalOccurrenceCount == 6)

        // Exact order with all 3 copies of t1 preserved and undownloaded t2/t7 removed.
        #expect(roadTrip.playlist.songs.map(\.id) == ["jf:t1", "jf:t1", "jf:t5", "jf:t1"])

        // Playlist-order BrowseSongItems have distinct IDs per occurrence.
        let orderedItems = OfflineLibraryEngine.playlistTracks(
            for: roadTrip,
            sort: .playlistOrder,
            direction: .ascending,
            metadata: fixture.metadata
        )
        #expect(orderedItems.count == 4)
        #expect(Set(orderedItems.map(\.id)).count == 4)
        #expect(orderedItems.map(\.originalIndex) == [0, 2, 3, 5])

        // Tapping the 2nd copy of t1 (displayedIndex == 1) queues all 4 occurrences starting at index 1.
        let playReq = OfflineLibraryEngine.playPlaylistRequest(
            items: orderedItems,
            playlistID: roadTrip.id,
            startingAt: 1,
            shuffled: false
        )
        #expect(playReq != nil)
        #expect(playReq?.startIndex == 1)
        #expect(playReq?.playlistIndices == [0, 2, 3, 5])
        #expect(playReq?.songs.map(\.id) == ["jf:t1", "jf:t1", "jf:t5", "jf:t1"])

        var queue = PlaybackQueue(songs: fixture.albumComplete.songs)
        playReq?.apply(to: &queue)
        #expect(queue.index == 1)
        #expect(queue.entries.map(\.song.id) == ["jf:t1", "jf:t1", "jf:t5", "jf:t1"])
        let context = try #require(queue.sourceContext)
        let current = context.playlistIndex(for: try #require(queue.currentEntry), in: fixture.playlistWithDuplicates)
        #expect(current == 2)
        #expect(orderedItems.filter { $0.originalIndex == current }.map(\.displayedIndex) == [1])

        // Sorting by title preserves all 3 duplicates of "Aurora" (t1) before "Dawn" (t5).
        let titleSorted = OfflineLibraryEngine.playlistTracks(
            for: roadTrip,
            sort: .title,
            direction: .ascending,
            metadata: fixture.metadata
        )
        #expect(titleSorted.map(\.song.id) == ["jf:t1", "jf:t1", "jf:t1", "jf:t5"])
        #expect(titleSorted.map(\.originalIndex) == [0, 2, 5, 3])
    }

    @Test func restartKeepsTheSelectedPlaylistCopyThroughShuffleAndMissingDownloads() throws {
        let fixture = makeFixture()
        let original = fixture.playlistWithDuplicates
        let snapshot = OfflineLibraryEngine.snapshot(
            from: fixture.library, downloadedSongIDs: ["jf:t1", "jf:t5"], metadata: fixture.metadata
        )
        let item = try #require(OfflineLibraryEngine.playlists(in: snapshot, metadata: fixture.metadata).first)
        let rows = OfflineLibraryEngine.playlistTracks(for: item, sort: .title, metadata: fixture.metadata)
        let request = try #require(OfflineLibraryEngine.playPlaylistRequest(
            items: rows, playlistID: item.id, startingAt: 2
        ))
        var queue = PlaybackQueue(songs: original.songs)
        request.apply(to: &queue)
        let selected = try #require(queue.currentEntry)
        queue.toggleShuffle()
        queue.enqueue([selected.song], next: true)
        let appended = try #require(queue.upcoming.first)
        queue.seek(to: 18.5)
        guard case let .captured(record, _) = PersistedPlaybackQueueSnapshot.capture(from: queue, mediaIDForSong: { $0.id })
        else { Issue.record("Expected a restorable playlist"); return }
        let bytes = try QueueSnapshotValidator.encode(record)
        let decoded = try QueueSnapshotValidator.decode(from: bytes)
        guard case let .restored(saved) = decoded.restoreQueue(resolvedSongsByMediaID: [selected.song.id: selected.song])
        else { Issue.record("Expected a paused queue after restart"); return }
        #expect(saved.missingTrackCount == 1)
        #expect(saved.queue.isPlaying == false)
        #expect(saved.queue.isShuffled)
        #expect(saved.queue.position == 18.5)
        #expect(saved.queue.currentEntry?.id == selected.id)
        let source = try #require(saved.queue.sourceContext)
        let restored = try #require(saved.queue.currentEntry)
        #expect(source.playlistIndex(for: restored, in: original) == 5)
        #expect(source.source(for: appended) == nil)
        var replacement = saved.queue
        replacement.play([selected.song])
        #expect(replacement.sourceContext == nil)
    }

    // MARK: - 3. Sorting, A-Z Letter Indexing, Play & Shuffle

    @Test func supportsSortingIndexingPlayAndDeterministicShuffleAcrossAllViews() {
        let fixture = makeFixture()
        let downloaded: Set<Song.ID> = ["jf:t1", "jf:t3", "jf:t5", "jf:t6"]

        let snapshot = OfflineLibraryEngine.snapshot(
            from: fixture.library,
            downloadedSongIDs: downloaded,
            metadata: fixture.metadata
        )

        // Albums sort: title asc vs releaseYear desc vs playCount desc.
        let albumsByTitle = OfflineLibraryEngine.albums(in: snapshot, sort: .title, direction: .ascending, metadata: fixture.metadata)
        #expect(albumsByTitle.map(\.album.title) == ["Amber Glass", "Northern Light"])

        let indexedAlbums = OfflineLibraryEngine.indexedAlbums(in: snapshot, metadata: fixture.metadata)
        #expect(indexedAlbums.indexTitles == ["A", "N"])
        #expect(indexedAlbums.firstItemIndex(for: "N") == 1)
        #expect(indexedAlbums.sections.last?.items.first?.isPartial == true)
        #expect(indexedAlbums.items.flatMap(\.album.songs).map(\.id) == ["jf:t5", "jf:t6", "jf:t1", "jf:t3"])
        let byArtist = OfflineLibraryEngine.indexedAlbums(
            in: snapshot, sort: .artist, direction: .descending, metadata: fixture.metadata
        )
        #expect(byArtist.indexTitles == ["C", "A"])
        #expect(byArtist.items == Array(albumsByTitle.reversed()))

        let albumsByYearDesc = OfflineLibraryEngine.albums(in: snapshot, sort: .releaseYear, direction: .descending, metadata: fixture.metadata)
        #expect(albumsByYearDesc.map(\.album.title) == ["Northern Light", "Amber Glass"])

        let albumsByPlaysDesc = OfflineLibraryEngine.albums(in: snapshot, sort: .playCount, direction: .descending, metadata: fixture.metadata)
        #expect(albumsByPlaysDesc.map(\.album.title) == ["Amber Glass", "Northern Light"])

        // Artists sort & A-Z index.
        let indexedArtists = OfflineLibraryEngine.indexedArtists(in: snapshot, sort: .name, direction: .ascending, metadata: fixture.metadata)
        #expect(indexedArtists.items.map(\.name) == ["Alden Reid", "Bram Sol", "Clara Vance"])
        #expect(indexedArtists.populatedLetters == Set(["A", "B", "C"]))
        #expect(indexedArtists.indexTitles == ["A", "B", "C"])

        // Songs sort & A-Z index.
        let indexedSongs = OfflineLibraryEngine.indexedSongs(in: snapshot, sort: .title, direction: .ascending, metadata: fixture.metadata)
        #expect(indexedSongs.items.map(\.song.title) == ["Aurora", "Dawn", "Winter Guest", "Zenith"])
        #expect(indexedSongs.populatedLetters == Set(["A", "D", "W", "Z"]))
        #expect(indexedSongs.indexTitles == ["A", "D", "W", "Z"])

        let songsByPlays = OfflineLibraryEngine.songs(in: snapshot, sort: .playCount, direction: .descending, metadata: fixture.metadata)
        #expect(songsByPlays.map(\.song.id) == ["jf:t5", "jf:t1", "jf:t6", "jf:t3"])

        // Deterministic shuffle of all downloaded music contains ONLY downloaded tracks.
        let shuffleReq = OfflineLibraryEngine.playAllRequest(in: snapshot, shuffled: true)
        #expect(shuffleReq?.source == .downloads)
        #expect(OfflineLibraryEngine.playSongsRequest(items: songsByPlays)?.source == .downloads)
        var queue = PlaybackQueue(songs: fixture.albumCloudOnly.songs)
        var rng = OfflineDeterministicRNG(seed: 42)
        shuffleReq?.apply(to: &queue, using: &rng)

        #expect(queue.isShuffled)
        #expect(Set(queue.entries.map(\.song.id)) == downloaded)
        #expect(!queue.entries.contains { $0.song.id == "jf:t2" || $0.song.id == "jf:t4" || $0.song.id == "jf:t7" })
    }

    // MARK: - 4. Empty Downloads State

    @Test func emptyDownloadsReturnsEmptySnapshotAndNilPlayRequests() {
        let fixture = makeFixture()
        let snapshot = OfflineLibraryEngine.snapshot(
            from: fixture.library,
            downloadedSongIDs: [],
            metadata: fixture.metadata
        )

        #expect(snapshot.isEmpty)
        #expect(snapshot.songCount == 0)
        #expect(snapshot.albumCount == 0)
        #expect(snapshot.artistCount == 0)
        #expect(snapshot.playlistCount == 0)
        #expect(OfflineLibraryEngine.playAllRequest(in: snapshot, shuffled: false) == nil)
        #expect(OfflineLibraryEngine.playAllRequest(in: snapshot, shuffled: true) == nil)
    }
}
