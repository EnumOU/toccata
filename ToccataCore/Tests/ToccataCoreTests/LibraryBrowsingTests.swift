import Foundation
import Testing
@testable import ToccataCore

private struct DeterministicPRNG: RandomNumberGenerator {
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

@Suite struct LibraryBrowsingTests {

    // MARK: - Fixtures

    private struct Fixture {
        let library: Library
        let metadata: BrowseMetadataSnapshot
        let collections: [LibraryAlbumCollection]
        let songsByID: [String: Song]
        let albumsByID: [String: Album]
        let playlistsByID: [String: Playlist]
    }

    private func makeFixture() -> Fixture {
        let albumA = Album(
            id: "jf:alb-1",
            artist: "Élan",
            title: "Shared Title",
            year: "2020",
            tracks: [
                Album.Track(number: 1, title: "Intro", duration: 120, jellyfinID: "t1", artist: "Élan"),
                Album.Track(number: 2, title: "Café Nights", duration: 240, jellyfinID: "t2", artist: "Élan")
            ]
        )
        let albumB = Album(
            id: "jf:alb-2",
            artist: "Bonobo",
            title: "Shared Title",
            year: "2020",
            tracks: [
                Album.Track(number: 1, title: "Intro", duration: 120, jellyfinID: "t3", artist: "Bonobo"),
                Album.Track(number: 2, title: "Migration", duration: 300, jellyfinID: "t4", artist: "Bonobo"),
                Album.Track(number: 3, title: "1999 Dawn", duration: 180, jellyfinID: "t5", artist: "Bonobo")
            ]
        )
        let albumC = Album(
            id: "jf:alb-3",
            artist: "22 Pilots",
            title: "Untitled",
            year: "",
            tracks: [
                Album.Track(number: 1, title: "Zeta", duration: 210, jellyfinID: "t6", artist: "22 Pilots")
            ]
        )
        let albumD = Album(
            id: "jf:alb-4",
            artist: "Bonobo",
            title: "Fragments",
            year: "2022",
            tracks: [
                Album.Track(number: 1, title: "Rosewood", duration: 245, jellyfinID: "t7", artist: "Bonobo")
            ]
        )

        let albums = [albumA, albumB, albumC, albumD]
        let allSongs = albums.flatMap(\.songs)
        let songsByID = Dictionary(uniqueKeysWithValues: allSongs.map { ($0.id, $0) })

        // Playlist with intentional duplicate occurrences: t4 appears at indices 0 and 2, t1 at index 1 and 3.
        let duplicatePlaylist = Playlist(
            id: "pl-dup",
            title: "Late Night Loop",
            songs: [
                songsByID["jf:t4"]!,
                songsByID["jf:t1"]!,
                songsByID["jf:t4"]!,
                songsByID["jf:t1"]!
            ]
        )
        let shortPlaylist = Playlist(
            id: "pl-short",
            title: "Morning Focus",
            songs: [songsByID["jf:t2"]!, songsByID["jf:t7"]!]
        )

        let library = Library(albums: albums, playlists: [duplicatePlaylist, shortPlaylist])

        func syncedTrack(
            _ id: String,
            song: Song,
            sortName: String? = nil,
            genres: [String] = [],
            isFavorite: Bool = false,
            playCount: Int = 0,
            lastPlayedDate: String? = nil,
            releaseDate: String? = nil,
            dateCreated: String? = nil
        ) -> SyncedTrack {
            SyncedTrack(
                track: JellyfinTrack(
                    id: id,
                    title: song.title,
                    artist: song.artist,
                    albumID: String(song.album.id.dropFirst(3)),
                    albumTitle: song.album.title,
                    productionYear: Int(song.album.year),
                    discNumber: 1,
                    trackNumber: song.track.number,
                    durationSeconds: song.duration
                ),
                sortName: sortName,
                genres: genres,
                isFavorite: isFavorite,
                playCount: playCount,
                lastPlayedDate: lastPlayedDate,
                releaseDate: releaseDate,
                dateCreated: dateCreated
            )
        }

        let syncedTracks: [SyncedTrack] = [
            syncedTrack("t1", song: songsByID["jf:t1"]!, genres: ["Electronic"], isFavorite: true,
                        playCount: 5, lastPlayedDate: "2026-12-01T10:00:00Z",
                        releaseDate: "2020-03-10T00:00:00.0000000Z", dateCreated: "2026-01-01T00:00:00Z"),
            syncedTrack("t2", song: songsByID["jf:t2"]!, genres: ["electronic", "Ambient"], isFavorite: false,
                        playCount: 12, lastPlayedDate: "2026-12-10T18:30:00+02:00",
                        releaseDate: "2020-03-10T00:00:00Z", dateCreated: "2026-01-02T00:00:00Z"),
            syncedTrack("t3", song: songsByID["jf:t3"]!, genres: ["Downtempo"], isFavorite: false,
                        playCount: 5, lastPlayedDate: "2026-12-05T08:00:00Z",
                        releaseDate: "2020-11-15T00:00:00Z", dateCreated: "2026-02-01T00:00:00Z"),
            syncedTrack("t4", song: songsByID["jf:t4"]!, genres: ["Electronic", "Downtempo"], isFavorite: true,
                        playCount: 20, lastPlayedDate: "2026-12-12T20:00:00Z",
                        releaseDate: "2020-11-15T00:00:00Z", dateCreated: "2026-02-02T00:00:00Z"),
            syncedTrack("t5", song: songsByID["jf:t5"]!, genres: ["Ambient"], isFavorite: false,
                        playCount: 5, lastPlayedDate: nil,
                        releaseDate: "2020-11-15T00:00:00Z", dateCreated: "2026-02-03T00:00:00Z"),
            syncedTrack("t6", song: songsByID["jf:t6"]!, genres: ["Rock"], isFavorite: false,
                        playCount: 0, lastPlayedDate: nil,
                        releaseDate: nil, dateCreated: "2026-03-01T00:00:00Z"),
            syncedTrack("t7", song: songsByID["jf:t7"]!, genres: ["Electronic"], isFavorite: true,
                        playCount: 20, lastPlayedDate: "2026-12-11T09:00:00Z",
                        releaseDate: "2022-01-14T00:00:00Z", dateCreated: "2026-04-01T00:00:00Z")
        ]

        let cachedAlbums: [SyncedAlbum] = [
            SyncedAlbum(id: "alb-1", title: "Shared Title", sortName: "Shared Title", artistName: "Élan",
                        productionYear: 2020, genres: ["Electronic"], isFavorite: true, durationSeconds: 360,
                        dateCreated: "2026-01-01T00:00:00Z"),
            SyncedAlbum(id: "alb-2", title: "Shared Title", sortName: "Shared Title", artistName: "Bonobo",
                        productionYear: 2020, genres: ["Downtempo"], isFavorite: false, durationSeconds: 600,
                        dateCreated: "2026-02-01T00:00:00Z"),
            SyncedAlbum(id: "alb-3", title: "Untitled", sortName: "Untitled", artistName: "22 Pilots",
                        productionYear: nil, genres: ["Rock"], isFavorite: false, durationSeconds: 210,
                        dateCreated: "2026-03-01T00:00:00Z"),
            SyncedAlbum(id: "alb-4", title: "Fragments", sortName: "Fragments", artistName: "Bonobo",
                        productionYear: 2022, genres: ["Electronic"], isFavorite: true, durationSeconds: 245,
                        dateCreated: "2026-04-01T00:00:00Z")
        ]

        let cachedArtists: [SyncedArtist] = [
            SyncedArtist(id: "art-1", name: "Élan", sortName: "Élan", genres: ["Electronic"],
                         isFavorite: true, dateCreated: "2026-01-01T00:00:00Z"),
            SyncedArtist(id: "art-2", name: "Bonobo", sortName: "Bonobo", genres: ["Downtempo"],
                         isFavorite: true, dateCreated: "2026-02-01T00:00:00Z"),
            SyncedArtist(id: "art-3", name: "22 Pilots", sortName: "22 Pilots", genres: ["Rock"],
                         isFavorite: false, dateCreated: "2026-03-01T00:00:00Z")
        ]

        let cachedPlaylists: [SyncedPlaylist] = [
            SyncedPlaylist(id: "pl-dup", title: "Late Night Loop", isFavorite: true,
                           itemCount: 4, durationSeconds: 840, dateCreated: "2026-05-01T00:00:00Z",
                           trackIDs: ["t4", "t1", "t4", "t1"]),
            SyncedPlaylist(id: "pl-short", title: "Morning Focus", isFavorite: false,
                           itemCount: 2, durationSeconds: 485, dateCreated: "2026-06-01T00:00:00Z",
                           trackIDs: ["t2", "t7"])
        ]

        let metadata = BrowseMetadataSnapshot(
            syncedTracksByItemID: Dictionary(uniqueKeysWithValues: syncedTracks.map { ($0.id, $0) }),
            cachedAlbums: cachedAlbums,
            cachedArtists: cachedArtists,
            cachedPlaylists: cachedPlaylists,
            favoriteSongIDs: ["jf:t1", "jf:t4", "jf:t7"]
        )

        let collections = [
            LibraryAlbumCollection(id: "col-night", title: "Night Drives", albums: [albumD, albumB]),
            LibraryAlbumCollection(id: "col-chill", title: "Chill Essentials", albums: [albumA])
        ]

        return Fixture(
            library: library,
            metadata: metadata,
            collections: collections,
            songsByID: songsByID,
            albumsByID: Dictionary(uniqueKeysWithValues: albums.map { ($0.id, $0) }),
            playlistsByID: Dictionary(uniqueKeysWithValues: library.playlists.map { ($0.id, $0) })
        )
    }

    // MARK: - Date Parsing

    @Test func dateParserHandlesISO8601FractionsTimezonesAndPartialYears() {
        let dotNetDate = BrowseDateParser.parseTimestamp("2024-03-15T12:30:45.1234567Z")
        let plainUTC = BrowseDateParser.parseTimestamp("2024-03-15T12:30:45Z")
        let plusTwo = BrowseDateParser.parseTimestamp("2024-03-15T14:30:45+02:00")
        #expect(dotNetDate != nil)
        #expect(plainUTC != nil)
        #expect(plusTwo == plainUTC)
        #expect((dotNetDate ?? 0) > (plainUTC ?? 0))

        let march = BrowseDateParser.parseTimestamp("2020-03-10")
        let nov = BrowseDateParser.parseTimestamp("2020-11-15")
        let yearOnly = BrowseDateParser.parseTimestamp("2020")
        #expect(march != nil && nov != nil && yearOnly != nil)
        #expect(yearOnly! < march! && march! < nov!)

        #expect(BrowseDateParser.parseYear("2022-01-14T00:00:00Z") == 2022)
        #expect(BrowseDateParser.parseYear("1999") == 1999)
        #expect(BrowseDateParser.parseYear("") == nil)
        #expect(BrowseDateParser.parseYear("not-a-year") == nil)
        #expect(BrowseDateParser.parseTimestamp("2020-13-40") == nil)
    }

    // MARK: - Deterministic Sorts (Overlapping Names, Years, Counts)

    @Test func songSortsResolveOverlappingNamesYearsAndPlayCountsDeterministically() {
        let f = makeFixture()

        // Title ascending: A-Z before #, overlapping "Intro" broken by artist (Bonobo < Élan).
        let byTitle = BrowseEngine.sortSongs(f.library.songs, by: .title, direction: .ascending, metadata: f.metadata)
        #expect(byTitle.map(\.song.id) == [
            "jf:t2", // Café Nights (C)
            "jf:t3", // Intro - Bonobo (I)
            "jf:t1", // Intro - Élan (I)
            "jf:t4", // Migration (M)
            "jf:t7", // Rosewood (R)
            "jf:t6", // Zeta (Z)
            "jf:t5"  // 1999 Dawn (#)
        ])
        #expect(byTitle.map(\.displayedIndex) == Array(0..<byTitle.count))

        // Release date descending: 2022 > 2020-11-15 > 2020-03-10 > missing release date (nil-last).
        let byReleaseDesc = BrowseEngine.sortSongs(f.library.songs, by: .releaseDate, direction: .descending, metadata: f.metadata)
        #expect(byReleaseDesc.first?.song.id == "jf:t7") // 2022
        #expect(byReleaseDesc.last?.song.id == "jf:t6")  // nil release date always last
        // Within 2020-11-15 (t5, t3, t4), tie-break by sortName: 1999 Dawn < Intro < Migration
        let nov2020 = Array(byReleaseDesc[1...3]).map(\.song.id)
        #expect(nov2020 == ["jf:t5", "jf:t3", "jf:t4"])

        // Release date ascending: missing date STILL sorts last (nil-last).
        let byReleaseAsc = BrowseEngine.sortSongs(f.library.songs, by: .releaseDate, direction: .ascending, metadata: f.metadata)
        #expect(byReleaseAsc.last?.song.id == "jf:t6")
        #expect(byReleaseAsc.first?.song.id == "jf:t2") // 2020-03-10 Café Nights < Intro

        // Play count descending: 20 (t4 Migration, t7 Rosewood) > 12 (t2) > 5 (t5, t3, t1) > 0 (t6).
        let byPlays = BrowseEngine.sortSongs(f.library.songs, by: .playCount, direction: .descending, metadata: f.metadata)
        #expect(byPlays.map(\.song.id) == [
            "jf:t4", // 20 plays, Migration
            "jf:t7", // 20 plays, Rosewood
            "jf:t2", // 12 plays
            "jf:t5", // 5 plays, 1999 Dawn
            "jf:t3", // 5 plays, Intro (Bonobo)
            "jf:t1", // 5 plays, Intro (Élan)
            "jf:t6"  // 0 plays
        ])
    }

    @Test func albumSortsResolveOverlappingTitlesYearsAndCountsDeterministically() {
        let f = makeFixture()

        // Title ascending: Fragments < Shared Title (Bonobo) < Shared Title (Élan) < Untitled
        let byTitle = BrowseEngine.sortAlbums(f.library.albums, by: .title, direction: .ascending, metadata: f.metadata)
        #expect(byTitle.map(\.id) == ["jf:alb-4", "jf:alb-2", "jf:alb-1", "jf:alb-3"])

        // Release date descending: Fragments (2022) > alb-2 (2020-11-15) > alb-1 (2020-03-10) > alb-3 (nil)
        let byRelease = BrowseEngine.sortAlbums(f.library.albums, by: .releaseYear, direction: .descending, metadata: f.metadata)
        #expect(byRelease.map(\.id) == ["jf:alb-4", "jf:alb-2", "jf:alb-1", "jf:alb-3"])

        // Play count descending: alb-2 (30) > alb-4 (20) > alb-1 (17) > alb-3 (0)
        let byPlays = BrowseEngine.sortAlbums(f.library.albums, by: .playCount, direction: .descending, metadata: f.metadata)
        #expect(byPlays.map(\.id) == ["jf:alb-2", "jf:alb-4", "jf:alb-1", "jf:alb-3"])
    }

    @Test func groupedArtistRankingMatchesIndependentSelection() {
        let f = makeFixture()
        let album = Album(
            id: "jf:guest", artist: " Bonobo ", title: "Compilation", year: "2025",
            tracks: [
                Album.Track(number: 1, title: "Guest", duration: 120, jellyfinID: "guest", artist: "ÉLAN"),
                Album.Track(number: 2, title: "Solo", duration: 120, jellyfinID: "solo", artist: "bonobo")
            ]
        )
        let library = Library(albums: f.library.albums + [album], playlists: [])
        let songs = library.albums.flatMap(\.songs)
        for limit in [0, 2, 20] {
            let artists = BrowseEngine.artists(in: library, metadata: f.metadata, topTrackLimit: limit)
            for item in artists {
                let ranked = BrowseEngine.topTracks(
                    forArtist: item.name, in: songs, metadata: f.metadata, limit: limit
                )
                #expect(item.topSongs == ranked)
            }
        }
    }

    @Test func artistsGenresPlaylistsCollectionsAndFavoritesAreDeterministic() {
        let f = makeFixture()

        // Artists sorted by name ascending: A-Z before # -> Bonobo, Élan, 22 Pilots
        let artistsByName = BrowseEngine.artists(in: f.library, metadata: f.metadata, sort: .name, direction: .ascending)
        #expect(artistsByName.map(\.name) == ["Bonobo", "Élan", "22 Pilots"])

        // Artist top tracks for Bonobo: t4 (20 plays, played Dec 12) > t7 (20 plays, Dec 11) > t3 (5 plays, Dec 5) > t5 (5 plays, nil)
        let bonobo = try! #require(artistsByName.first(where: { $0.name == "Bonobo" }))
        #expect(bonobo.topSongs.map(\.id) == ["jf:t4", "jf:t7", "jf:t3", "jf:t5"])

        // Artists sorted by play count descending: Bonobo (50) > Élan (17) > 22 Pilots (0)
        let artistsByPlays = BrowseEngine.artists(in: f.library, metadata: f.metadata, sort: .playCount, direction: .descending)
        #expect(artistsByPlays.map(\.name) == ["Bonobo", "Élan", "22 Pilots"])

        // Genres merged case-insensitively ("Electronic" + "electronic" -> 1 genre with 4 songs: t1, t2, t4, t7)
        let genresBySongs = BrowseEngine.genres(in: f.library, metadata: f.metadata, sort: .songCount, direction: .descending)
        let electronic = try! #require(genresBySongs.first(where: { $0.id == "electronic" }))
        #expect(electronic.name == "Electronic")
        #expect(electronic.songs.count == 4)
        #expect(electronic.albums.count == 3)
        #expect(electronic.artistCount == 2)

        // Playlists sorted by song count descending: Late Night Loop (4) > Morning Focus (2)
        let playlists = BrowseEngine.playlists(in: f.library, metadata: f.metadata, sort: .songCount, direction: .descending)
        #expect(playlists.map(\.id) == ["pl-dup", "pl-short"])

        // Collections sorted by album count descending: Night Drives (2) > Chill Essentials (1)
        let collections = BrowseEngine.collections(f.collections, metadata: f.metadata, sort: .albumCount, direction: .descending)
        #expect(collections.map(\.id) == ["col-night", "col-chill"])
        // Preserve member album order inside Night Drives (alb-4 then alb-2)
        #expect(collections[0].collection.albums.map(\.id) == ["jf:alb-4", "jf:alb-2"])

        // Favorites across songs, albums, artists, playlists
        let favs = BrowseEngine.favorites(in: f.library, metadata: f.metadata)
        #expect(Set(favs.songs.map(\.id)) == ["jf:t1", "jf:t4", "jf:t7"])
        #expect(Set(favs.albums.map(\.id)) == ["jf:alb-1", "jf:alb-4"])
        #expect(Set(favs.artists.map(\.name)) == ["Bonobo", "Élan"])
        #expect(favs.playlists.map(\.id) == ["pl-dup"])
    }

    @Test func removingSyncedFavoritesAlsoUpdatesSearchAndBrowse() {
        let f = makeFixture()
        var edited = BrowseMetadataSnapshot(syncedTracksByItemID: f.metadata.syncedTracksByItemID)
        #expect(edited.favoriteSongIDs == f.metadata.favoriteSongIDs)
        edited.favoriteSongIDs = []
        #expect(BrowseEngine.favorites(in: f.library, metadata: edited).songs.isEmpty)
        let songs = BrowseEngine.sortSongs(f.library.songs, by: .title, metadata: edited)
        #expect(songs.allSatisfy { !$0.isFavorite })
        let search = BrowseSearchEngine.search("Bonobo", library: f.library, metadata: edited, collections: [])
        #expect(!search.songs.isEmpty)
        #expect(search.songs.allSatisfy { !$0.isFavorite })
    }

    // MARK: - Index Jumps

    @Test(arguments: BrowseSortDirection.allCases)
    func albumsAndSongsUseTheSameAlbumSortNamesAndJumpTargets(direction: BrowseSortDirection) throws {
        let f = makeFixture()
        let metadata = BrowseMetadataSnapshot(
            cachedAlbums: [
                SyncedAlbum(id: "alb-3", title: "Untitled", sortName: " 99 ", artistName: "22 Pilots"),
                SyncedAlbum(id: "alb-4", title: "Fragments", sortName: " Échos ", artistName: "Bonobo")
            ],
            cachedArtists: [SyncedArtist(id: "art-2", name: "Bonobo", sortName: "Tides")]
        )
        let albums = BrowseEngine.indexedAlbums(f.library.albums, by: .title, direction: direction, metadata: metadata)
        let songs = BrowseEngine.indexedSongs(f.library.songs, by: .album, direction: direction, metadata: metadata)
        #expect(albums.indexTitles == (direction == .ascending ? ["E", "S", "#"] : ["#", "S", "E"]))
        #expect(songs.indexTitles == albums.indexTitles)
        #expect(albums.items.flatMap(\.songs) == songs.items.map(\.song))
        #expect(songs.items.map(\.displayedIndex) == Array(songs.items.indices))
        for letter in albums.indexTitles {
            let albumIndex = try #require(albums.firstItemIndex(for: letter))
            let songIndex = try #require(songs.firstItemIndex(for: letter))
            let request = try #require(BrowseEngine.playRequest(for: songs.items, startingAt: songIndex))
            #expect(request.songs[request.startIndex] == albums.items[albumIndex].songs.first)
        }

        let artists = BrowseEngine.indexedAlbums(f.library.albums, by: .artist, direction: direction, metadata: metadata)
        #expect(artists.indexTitles == (direction == .ascending ? ["E", "T", "#"] : ["#", "T", "E"]))
        let group = try #require(artists.sections.first { $0.letter == "T" })
        #expect(group.items.map(\.artist) == ["Bonobo", "Bonobo"])
        #expect(artists.items[group.startIndex] == group.items.first)
    }

    @Test func nonAlphabeticalSortsPreserveOrderWithoutJumpTargets() {
        let f = makeFixture()
        let original = BrowseEngine.indexedAlbums(f.library.albums, by: .original, direction: .descending)
        #expect(original.items == Array(f.library.albums.reversed()))
        #expect(original.indexTitles.isEmpty)
        let albums = BrowseEngine.indexedAlbums(f.library.albums, by: .playCount, metadata: f.metadata)
        #expect(albums.items.map(\.id) == ["jf:alb-2", "jf:alb-4", "jf:alb-1", "jf:alb-3"])
        #expect(albums.sections.isEmpty)
        let songs = BrowseEngine.indexedSongs(f.library.songs, by: .duration)
        #expect(songs.items == BrowseEngine.sortSongs(f.library.songs, by: .duration))
        #expect(songs.firstItemIndex(for: "I") == nil)
    }

    @Test func letterIndexFoldsDiacriticsBucketsSymbolsAndJumpsPredictably() {
        let f = makeFixture()

        #expect(BrowseLetterIndex.letter(for: "  Ａlbum") == "A")
        let indexed = BrowseIndexedList.build(from: ["A", "B"], direction: .ascending) { $0 }
        let stale = BrowseIndexedList(items: ["A"], sections: indexed.sections, indexTitles: indexed.indexTitles)
        #expect(stale.map { $0.lowercased() }.items == ["a"])
        #expect(stale.sections.isEmpty)

        // Artists indexed A-Z + #: B (Bonobo), E (Élan), # (22 Pilots)
        let indexedArtists = BrowseEngine.indexedArtists(in: f.library, metadata: f.metadata, sort: .name, direction: .ascending)
        #expect(indexedArtists.sections.map(\.letter) == ["B", "E", "#"])
        #expect(indexedArtists.indexTitles == ["B", "E", "#"])
        #expect(indexedArtists.items.map(\.name) == ["Bonobo", "Élan", "22 Pilots"])
        #expect(indexedArtists.targetSectionID(for: "E") == "E")
        #expect(indexedArtists.firstItemIndex(for: "E") == 1)
        // Missing letter "A" jumps forward to next populated letter "B".
        #expect(indexedArtists.targetSectionID(for: "A") == "B")
        #expect(indexedArtists.firstItemIndex(for: "A") == 0)
        // Missing letter "C" jumps forward to "E".
        #expect(indexedArtists.targetSectionID(for: "C") == "E")
        // Missing letter "M" jumps forward to "#".
        #expect(indexedArtists.targetSectionID(for: "M") == "#")
        #expect(indexedArtists.firstItemIndex(for: "M") == 2)

        // Descending artists: # (22 Pilots), E (Élan), B (Bonobo)
        let descArtists = BrowseEngine.indexedArtists(in: f.library, metadata: f.metadata, sort: .name, direction: .descending)
        #expect(descArtists.sections.map(\.letter) == ["#", "E", "B"])
        #expect(descArtists.indexTitles == ["#", "E", "B"])
        #expect(descArtists.targetSectionID(for: "A") == "B") // Past last populated -> nearest preceding

        // Songs indexed by title ascending: C, I, M, R, Z, #
        let indexedSongs = BrowseEngine.indexedSongs(f.library.songs, by: .title, direction: .ascending, metadata: f.metadata)
        #expect(indexedSongs.sections.map(\.letter) == ["C", "I", "M", "R", "Z", "#"])
        #expect(indexedSongs.indexTitles == indexedSongs.sections.map(\.id))
        #expect(indexedSongs.items.map(\.displayedIndex) == Array(0..<indexedSongs.items.count))
        #expect(indexedSongs.firstItemIndex(for: "I") == 1)
        #expect(indexedSongs.firstItemIndex(for: "Q") == 4) // Q -> R at index 4
        #expect(indexedSongs.firstItemIndex(for: "#") == 6)
        #expect(BrowseEngine.indexedSongs([], by: .title).indexTitles.isEmpty)
    }

    @Test(arguments: BrowseSortDirection.allCases)
    func jellyfinTrackSortNamePrefixesDoNotBreakSongSortingOrLetterIndex(direction: BrowseSortDirection) {
        let album = Album(
            id: "jf:alb-jf",
            artist: "Tech Itch",
            title: "Ascension",
            year: "2004",
            tracks: [
                Album.Track(number: 1, title: "A New", duration: 200, jellyfinID: "s1", artist: "Little Dragon"),
                Album.Track(number: 2, title: "Café Nights", duration: 240, jellyfinID: "s2", artist: "Élan"),
                Album.Track(number: 0, title: "Distort", duration: 385, jellyfinID: "s3", artist: "Tech Itch"),
                Album.Track(number: 3, title: "1999 - Live", duration: 180, jellyfinID: "s4", artist: "Bonobo"),
                Album.Track(number: 1, title: "0001 - Prelude", duration: 90, jellyfinID: "s5", artist: "Bonobo"),
                Album.Track(number: 0, title: "1999 - Acoustic", duration: 150, jellyfinID: "s6", artist: "Bonobo"),
                Album.Track(number: 5, title: "The Future", duration: 310, jellyfinID: "s7", artist: "Unknown Artist"),
                Album.Track(number: 4, title: "Zeta", duration: 210, jellyfinID: "s8", artist: "22 Pilots")
            ]
        )
        let songsByID = Dictionary(uniqueKeysWithValues: album.songs.map { ($0.id, $0) })
        func makeSynced(_ id: String, disc: Int = 1, trackNumber: Int, sortName: String) -> SyncedTrack {
            let song = songsByID["jf:\(id)"]!
            return SyncedTrack(
                track: JellyfinTrack(
                    id: id,
                    title: song.title,
                    artist: song.artist,
                    albumID: "alb-jf",
                    albumTitle: album.title,
                    discNumber: disc,
                    trackNumber: trackNumber,
                    durationSeconds: song.duration
                ),
                sortName: sortName
            )
        }

        let synced: [SyncedTrack] = [
            makeSynced("s1", disc: 1, trackNumber: 1, sortName: "0001 - 0001 - A New"),
            makeSynced("s2", disc: 1, trackNumber: 2, sortName: "0000000001 - 0000000002 - cafe nights"),
            makeSynced("s3", disc: 1, trackNumber: 0, sortName: "Distort"),
            makeSynced("s4", disc: 1, trackNumber: 3, sortName: "0001 - 0003 - 1999 - Live"),
            makeSynced("s5", disc: 1, trackNumber: 1, sortName: "0001 - 0001 - Prelude"),
            makeSynced("s6", disc: 1, trackNumber: 0, sortName: "1999 - Acoustic"),
            makeSynced("s7", disc: 1, trackNumber: 5, sortName: "Future"), // Custom ForcedSortName
            makeSynced("s8", disc: 1, trackNumber: 4, sortName: "0004 - Zeta") // Track-only prefix
        ]
        let metadata = BrowseMetadataSnapshot(
            syncedTracksByItemID: Dictionary(uniqueKeysWithValues: synced.map { ($0.id, $0) })
        )

        let indexed = BrowseEngine.indexedSongs(album.songs, by: .title, direction: direction, metadata: metadata)
        let expectedLetters = direction == .ascending
            ? ["A", "C", "D", "F", "Z", "#"]
            : ["#", "Z", "F", "D", "C", "A"]
        #expect(indexed.sections.map(\.letter) == expectedLetters)
        #expect(indexed.indexTitles == expectedLetters)
        #expect(indexed.items.map(\.displayedIndex) == Array(indexed.items.indices))

        let expectedIDs = direction == .ascending
            ? ["jf:s1", "jf:s2", "jf:s3", "jf:s7", "jf:s8", "jf:s5", "jf:s6", "jf:s4"]
            : ["jf:s4", "jf:s6", "jf:s5", "jf:s8", "jf:s7", "jf:s3", "jf:s2", "jf:s1"]
        #expect(indexed.items.map(\.song.id) == expectedIDs)

        // Jellyfin index prefixes must not create false search matches on "0001".
        let library = Library(albums: [album], playlists: [])
        let search = BrowseSearchEngine.search("0001", library: library, metadata: metadata)
        #expect(search.songs.map(\.song.id) == ["jf:s5"])
        let filtered = GalleryTrackSearchFilter.filter(indexed.items, query: "0001")
        #expect(filtered.map(\.song.id) == ["jf:s5"])
    }

    // MARK: - Duplicate Order & Matching Play Actions

    @Test func duplicatePlaylistOccurrencesPreserveExactOrderAndStartIndexOnPlay() throws {
        let f = makeFixture()
        let playlist = try #require(f.playlistsByID["pl-dup"])

        // Playlist Order: [t4 (orig 0), t1 (orig 1), t4 (orig 2), t1 (orig 3)]
        let ordered = BrowseEngine.sortPlaylistTracks(playlist, by: .playlistOrder, direction: .ascending, metadata: f.metadata)
        #expect(ordered.map(\.song.id) == ["jf:t4", "jf:t1", "jf:t4", "jf:t1"])
        #expect(Set(ordered.map(\.id)).count == 4) // All 4 rows have unique occurrence IDs
        #expect(ordered.map(\.displayedIndex) == [0, 1, 2, 3])

        // Tapping the SECOND occurrence of t4 (index 2) creates a play request starting at index 2.
        let request = try #require(
            BrowseEngine.playRequest(for: ordered, startingAt: 2, shuffled: false, source: .playlist(playlist.id))
        )
        #expect(request.startIndex == 2)
        #expect(request.source == .playlist("pl-dup"))
        #expect(request.songs.map(\.id) == ["jf:t4", "jf:t1", "jf:t4", "jf:t1"])

        var queue = PlaybackQueue(songs: f.library.songs)
        request.apply(to: &queue)
        #expect(queue.isPlaying)
        #expect(queue.index == 2)
        #expect(queue.current?.id == "jf:t4")
        #expect(queue.entries.map(\.song.id) == ["jf:t4", "jf:t1", "jf:t4", "jf:t1"])
        // Duplicate occurrences have distinct PlaybackQueue.Entry IDs
        #expect(queue.entries[0].id != queue.entries[2].id)
        #expect(queue.entries[1].id != queue.entries[3].id)

        // Sorting the same playlist by Title keeps ALL 4 duplicate occurrences stably ordered by originalIndex!
        let byTitle = BrowseEngine.sortPlaylistTracks(playlist, by: .title, direction: .ascending, metadata: f.metadata)
        #expect(byTitle.map(\.song.id) == ["jf:t1", "jf:t1", "jf:t4", "jf:t4"])
        #expect(byTitle.map(\.originalIndex) == [1, 3, 0, 2])
        #expect(byTitle.map(\.displayedIndex) == [0, 1, 2, 3])

        // Tapping the second "Intro" (displayedIndex 1) preserves sorted duplicate order & starts at index 1.
        let sortedRequest = try #require(
            BrowseEngine.playRequest(for: byTitle, startingAt: 1, shuffled: false, source: .playlist(playlist.id))
        )
        sortedRequest.apply(to: &queue)
        #expect(queue.index == 1)
        #expect(queue.entries.map(\.song.id) == ["jf:t1", "jf:t1", "jf:t4", "jf:t4"])

        // Shuffling preserves all 4 duplicate occurrences too.
        let shuffleRequest = try #require(
            BrowseEngine.playRequest(for: byTitle, startingAt: 0, shuffled: true, source: .playlist(playlist.id))
        )
        var rng = DeterministicPRNG(seed: 42)
        shuffleRequest.apply(to: &queue, using: &rng)
        #expect(queue.isShuffled)
        #expect(queue.entries.count == 4)
        #expect(queue.entries.filter { $0.song.id == "jf:t1" }.count == 2)
        #expect(queue.entries.filter { $0.song.id == "jf:t4" }.count == 2)
    }

    // MARK: - Offline Local Search

    @Test func preparedSearchReusesCatalogAcrossQueriesAndKeepsFavoritesScoped() async throws {
        let f = makeFixture()
        let index = try await BrowseSearchEngine.Index.prepare(
            library: f.library, metadata: f.metadata, collections: f.collections
        )
        for query in ["cafe", "electronic", "night", "intro", "bonobo 2022"] {
            let result = try await BrowseSearchEngine.search(query, in: index)
            let expected = BrowseSearchEngine.search(
                query, library: f.library, metadata: f.metadata, collections: f.collections
            )
            #expect(result == expected)
        }

        var edited = f.metadata
        edited.favoriteSongIDs = []
        let updated = try await BrowseSearchEngine.Index.prepare(
            library: f.library, metadata: edited, collections: []
        )
        let before = try await BrowseSearchEngine.search("bonobo", in: index)
        let after = try await BrowseSearchEngine.search("bonobo", in: updated)
        #expect(before.songs.contains { $0.isFavorite })
        #expect(after.songs.allSatisfy { !$0.isFavorite })
        #expect(after.collections.isEmpty)
    }

    @Test func cancelledSearchAndTrackFilterThrowInsteadOfReturningPartialResults() async throws {
        let f = makeFixture()
        let index = try await BrowseSearchEngine.Index.prepare(
            library: f.library, metadata: f.metadata, collections: f.collections
        )
        let sorted = BrowseEngine.indexedSongs(f.library.songs, by: .title, metadata: f.metadata)
        let matches = try await GalleryTrackSearchFilter.matches(in: sorted.items, query: "intro")
        #expect(matches == GalleryTrackSearchFilter.filter(sorted.items, query: "intro"))
        #expect(matches.map(\.displayedIndex) == Array(matches.indices))

        let task = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            await #expect(throws: CancellationError.self) {
                try await BrowseSearchEngine.search("intro", in: index)
            }
            await #expect(throws: CancellationError.self) {
                try await GalleryTrackSearchFilter.matches(in: sorted.items, query: "intro")
            }
        }
        await task.value
    }

    @Test func offlineSearchMatchesAllSurfacesCaseAndDiacriticInsensitivelyWithRelevanceRanking() throws {
        let f = makeFixture()

        // Diacritic-insensitive search: "cafe" matches "Café Nights" without network.
        let cafe = BrowseSearchEngine.search("  cafe  ", library: f.library, metadata: f.metadata, collections: f.collections)
        #expect(cafe.songs.map(\.song.id) == ["jf:t2"])
        #expect(cafe.albums.isEmpty)
        let wide = BrowseSearchEngine.search("ｃａｆｅ", library: f.library, metadata: f.metadata, collections: f.collections)
        #expect(wide.songs.map(\.song.id) == ["jf:t2"])

        // Diacritic-insensitive artist search: "elan" matches "Élan", its albums, songs, and collection.
        let elan = BrowseSearchEngine.search("elan", library: f.library, metadata: f.metadata, collections: f.collections)
        #expect(elan.artists.map(\.name) == ["Élan"])
        #expect(elan.albums.map(\.id) == ["jf:alb-1"])
        #expect(elan.collections.map(\.id) == ["col-chill"])
        #expect(elan.songs.map(\.song.id) == ["jf:t2", "jf:t1"])

        // Multi-token cross-field query: "bonobo 2022" matches Fragments & Rosewood only.
        let multi = BrowseSearchEngine.search("bonobo 2022", library: f.library, metadata: f.metadata, collections: f.collections)
        #expect(multi.albums.map(\.id) == ["jf:alb-4"])
        #expect(multi.songs.map(\.song.id) == ["jf:t7"])

        // Genre & collection search
        let electronic = BrowseSearchEngine.search("electronic", library: f.library, metadata: f.metadata, collections: f.collections)
        #expect(electronic.genres.map(\.name) == ["Electronic"])
        #expect(electronic.songs.count == 4)

        let drives = BrowseSearchEngine.search("night", library: f.library, metadata: f.metadata, collections: f.collections)
        #expect(drives.collections.map(\.id) == ["col-night"])
        #expect(drives.playlists.map(\.id) == ["pl-dup"])

        // Empty/whitespace query returns empty result
        #expect(BrowseSearchEngine.search("   ", library: f.library, metadata: f.metadata, collections: f.collections).isEmpty)

        // Playing a selected search result preserves exact displayed search order & index
        let intro = BrowseSearchEngine.search("intro", library: f.library, metadata: f.metadata, collections: f.collections)
        #expect(intro.songs.map(\.song.id) == ["jf:t3", "jf:t1"])
        let playSecond = try #require(BrowseEngine.playRequest(for: intro.songs, startingAt: 1))
        var queue = PlaybackQueue(songs: f.library.songs)
        playSecond.apply(to: &queue)
        #expect(queue.index == 1)
        #expect(queue.entries.map(\.song.id) == ["jf:t3", "jf:t1"])
        #expect(queue.current?.id == "jf:t1")
    }

    @Test(arguments: [BrowseSortDirection.ascending, .descending])
    func indexedArtistSortKeepsSectionRowsAlignedWithQueue(direction: BrowseSortDirection) throws {
        let f = makeFixture()
        let elan = try #require(f.songsByID["jf:t1"])
        let bonobo = try #require(f.songsByID["jf:t3"])
        let metadata = BrowseMetadataSnapshot(cachedArtists: [
            SyncedArtist(id: "art-1", name: "Élan", sortName: ""),
            SyncedArtist(id: "art-2", name: "Bonobo", sortName: "  ")
        ])
        let indexed = BrowseEngine.indexedSongs(
            [elan, bonobo, elan], by: .artist, direction: direction, metadata: metadata
        )
        #expect(indexed.sections.map(\.letter) == (direction == .ascending ? ["B", "E"] : ["E", "B"]))
        #expect(indexed.indexTitles == indexed.sections.map(\.id))
        #expect(indexed.items.map(\.displayedIndex) == [0, 1, 2])
        let section = try #require(indexed.sections.first(where: { $0.letter == "E" }))
        #expect(indexed.firstItemIndex(for: "E") == section.startIndex)
        let secondCopy = try #require(section.items.last)
        #expect(secondCopy.originalIndex == 2)
        let request = try #require(BrowseEngine.playRequest(for: indexed.items, startingAt: secondCopy.displayedIndex))
        #expect(request.startIndex == section.startIndex + 1)
        #expect(request.songs[request.startIndex] == elan)
    }

    @Test func indexedSearchHitsRespectExclusionsAndKeepVisibleAlbumMembership() throws {
        let f = makeFixture()
        let preferences = LibraryPreferences(
            disabledLibraryIDs: ["disabled"],
            ignoredTracks: [IgnoredTrackRecord(song: try #require(f.songsByID["jf:t2"]))]
        )
        let membership = LibraryMembershipSnapshot(libraries: [], trackIDsByLibraryID: ["disabled": ["t4", "t5", "t7"]])
        let filter = LibraryVisibilityFilter(preferences: preferences, membership: membership)
        let visible = filter.filterLibrary(f.library)
        let hits = ["t3", "t2", "t1", "t4", "t7", "unmapped"]
        let result = BrowseSearchEngine.search("intro elan", library: visible, metadata: f.metadata, indexedTrackIDs: hits)
        #expect(result.songs.map(\.song.id) == ["jf:t1", "jf:t3"])
        #expect(result.songs.map(\.displayedIndex) == [0, 1])
        #expect(result.songs.flatMap { $0.song.album.songs.map(\.id) } == ["jf:t1", "jf:t3"])

        let indexOnly = BrowseSearchEngine.search("cached-only", library: visible, metadata: f.metadata, indexedTrackIDs: hits)
        #expect(indexOnly.songs.map(\.song.id) == ["jf:t3", "jf:t1"])

        let playlists = BrowseEngine.playlists(in: visible, metadata: f.metadata, sort: .playCount)
        let playlist = try #require(playlists.first)
        #expect(playlist.playCount == 10)
        #expect(playlist.playlist.songs.map(\.id) == ["jf:t1", "jf:t1"])
        let collections = BrowseEngine.collections(filter.filterCollections(f.collections), metadata: f.metadata, sort: .playCount)
        #expect(collections.allSatisfy { $0.songs.allSatisfy(filter.isSongEligible) })
    }

    @Test func recentQueriesCanBeReopenedAfterReloadAndCleared() throws {
        let root = try FileManager.default.url(
            for: .itemReplacementDirectory,
            in: .userDomainMask,
            appropriateFor: FileManager.default.temporaryDirectory,
            create: true
        )
        defer { try? FileManager.default.removeItem(at: root) }
        let epoch = SessionEpochTracker()
        let storage = AccountStorageIsolator(rootDirectory: root, keyValueStore: InMemoryAccountKeyValueStore(), epochTracker: epoch)
        let scope = AccountScope(serverID: "browse-test", userID: "listener")
        let token = epoch.activate(scope: scope)
        let store = AccountScopedSearchStore(epochTracker: epoch, storageIsolator: storage, maxRecentQueries: 2)
        for query in ["unused", "night", " intro ", "NIGHT"] {
            #expect(store.storeResults(query: query, results: [], token: token))
        }

        let restored = AccountScopedSearchStore(epochTracker: epoch, storageIsolator: storage)
        restored.activate(token: token)
        #expect(restored.snapshot().recentQueries == ["NIGHT", "intro"])
        let query = try #require(restored.snapshot().recentQueries.first)
        let f = makeFixture()
        let result = BrowseSearchEngine.search(query, library: f.library, metadata: f.metadata, collections: f.collections)
        #expect(result.songs.map(\.song.id) == ["jf:t2"])
        #expect(result.playlists.map(\.id) == ["pl-dup"])
        restored.clear(for: scope)
        store.activate(token: token)
        #expect(store.snapshot().recentQueries.isEmpty)
    }

    @Test func songAlbumSortKeepsSameNamedAlbumsTogether() throws {
        let f = makeFixture()
        let sorted = BrowseEngine.sortSongs(f.library.songs, by: .album, metadata: f.metadata)
        #expect(sorted.map(\.song.id) == ["jf:t7", "jf:t3", "jf:t4", "jf:t5", "jf:t1", "jf:t2", "jf:t6"])
        let request = try #require(BrowseEngine.playRequest(for: sorted, startingAt: 4))
        #expect(request.songs[request.startIndex].id == "jf:t1")
    }

    @Test(arguments: BrowseSortDirection.allCases)
    func songAndPlaylistSortsFeedPlayAndShuffle(direction: BrowseSortDirection) throws {
        let f = makeFixture()
        let playlist = try #require(f.playlistsByID["pl-dup"])
        let orders = BrowseSongSort.allCases.map {
            BrowseEngine.sortSongs(f.library.songs, by: $0, direction: direction, metadata: f.metadata)
        } + BrowsePlaylistTrackSort.allCases.map {
            BrowseEngine.sortPlaylistTracks(playlist, by: $0, direction: direction, metadata: f.metadata)
        }
        var queue = PlaybackQueue(songs: f.library.songs)
        var rng = DeterministicPRNG(seed: 42)
        for items in orders {
            let item = try #require(items.last)
            let play = try #require(BrowseEngine.playRequest(for: items, startingAt: item.displayedIndex))
            play.apply(to: &queue)
            #expect(queue.current == item.song)
            #expect(queue.entries.map(\.song) == items.map(\.song))

            let shuffle = try #require(BrowseEngine.playRequest(for: items, shuffled: true))
            shuffle.apply(to: &queue, using: &rng)
            #expect(queue.isShuffled)
            #expect(queue.entries.map(\.song.id).sorted() == items.map(\.song.id).sorted())
        }
    }

    @Test func browseGroupQueuesUseDisplayedMembership() throws {
        let f = makeFixture()
        let artist = try #require(BrowseEngine.artists(in: f.library, metadata: f.metadata).first)
        let genre = try #require(BrowseEngine.genres(in: f.library, metadata: f.metadata).first)
        let favorites = BrowseEngine.favorites(in: f.library, metadata: f.metadata)
        let collection = try #require(BrowseEngine.collections(f.collections, metadata: f.metadata).first)
        let sortedAlbums = BrowseEngine.sortAlbums(f.library.albums, by: .releaseYear, metadata: f.metadata)
        let sources: [(songs: [Song], source: RecentPlaybackSource?)] = [
            (sortedAlbums.flatMap(\.songs), nil),
            (artist.songs, .artist(artist.name)),
            (artist.topSongs, .artist(artist.name)),
            (BrowseEngine.sortSongs(genre.songs, by: .playCount, metadata: f.metadata).map(\.song), .genre(genre.name)),
            (favorites.songs, nil),
            (collection.songs, nil)
        ]

        var queue = PlaybackQueue(songs: f.library.songs)
        var rng = DeterministicPRNG(seed: 42)
        for (songs, source) in sources {
            let play = try #require(BrowseEngine.playRequest(for: songs, source: source))
            play.apply(to: &queue)
            #expect(play.source == source)
            #expect(queue.entries.map(\.song) == songs)
            let shuffle = try #require(BrowseEngine.playRequest(for: songs, shuffled: true, source: source))
            shuffle.apply(to: &queue, using: &rng)
            #expect(queue.entries.map(\.song.id).sorted() == songs.map(\.id).sorted())
        }
    }

    // MARK: - Large Library Performance Sanity

    @Test func largeLibrarySortIndexAndSearchRemainFast() {
        var albums: [Album] = []
        albums.reserveCapacity(200)
        for a in 0..<200 {
            let tracks = (1...10).map { t in
                Album.Track(
                    number: t,
                    title: "Track \(a)-\(t)",
                    duration: 180 + t,
                    jellyfinID: "bulk-\(a)-\(t)",
                    artist: "Artist \(a % 40)"
                )
            }
            albums.append(Album(
                id: "jf:bulk-alb-\(a)",
                artist: "Artist \(a % 40)",
                title: "Album \(a)",
                year: String(1990 + (a % 36)),
                tracks: tracks
            ))
        }
        let library = Library(albums: albums, playlists: [])
        #expect(library.songs.count == 2000)

        let indexed = BrowseEngine.indexedSongs(library.songs, by: .title, direction: .ascending)
        #expect(indexed.items.count == 2000)
        #expect(indexed.sections.map(\.letter) == ["T"])

        let search = BrowseSearchEngine.search("Artist 7 Track 167", library: library)
        #expect(search.songs.count == 10)
    }
}

extension LibraryBrowsingTests {
    @Test("Playlist detail keeps duplicate display identities and routes edits by server occurrence")
    func playlistDetailPresentation() throws {
        let fixture = makeFixture()
        let playlist = try #require(fixture.playlistsByID["pl-dup"])
        let entries = playlist.songs.enumerated().map { index, song in
            ServerPlaylistEntry(playlistItemID: "entry-\(index)", trackID: song.track.jellyfinID!, position: index)
        }
        let lookup = Dictionary(uniqueKeysWithValues: fixture.library.songs.map { ($0.track.jellyfinID!, $0) })
        func prepare(_ rows: [ServerPlaylistEntry]?, editable: Bool = true,
                     sort: BrowsePlaylistTrackSort = .playlistOrder) -> BrowsePlaylistPresentation {
            let metadata = ServerPlaylistMetadata(id: playlist.id, name: "Live", canEdit: editable)
            return BrowsePlaylistPresentation(
                base: playlist, snapshot: rows.map { ServerPlaylistSnapshot(metadata: metadata, entries: $0) },
                songsByItemID: lookup, eligibleSongIDs: Set(fixture.songsByID.keys),
                metadata: fixture.metadata, sort: sort, direction: .ascending
            )
        }
        let provisional = prepare(nil)
        let live = prepare(entries)
        #expect(!provisional.canReorder)
        #expect(live.canReorder)
        #expect(live.rows.map(\.id) == provisional.rows.map(\.id))
        #expect(Set(live.rows.map(\.id)).count == entries.count)
        #expect(live.duration == playlist.songs.reduce(0) { $0 + $1.duration })
        let sorted = prepare(entries, sort: .title)
        for row in sorted.rows {
            #expect(row.entry == entries[row.browseItem.originalIndex])
            #expect(row.id == live.rows[row.browseItem.originalIndex].id)
        }
        var queue = PlaybackQueue(songs: playlist.songs, index: 2)
        #expect(sorted.playingIndex(in: queue) == 0)
        queue.sourceContext = PlaybackSourceContext(source: .playlist(playlist.id), queue: queue, originalIndices: [0, 1, 2, 3])
        #expect(sorted.playingIndex(in: queue) == 2)
        #expect(!prepare(entries, editable: false).canReorder)
        #expect(!prepare([entries[0]]).canReorder)
        #expect(!prepare([entries[0], entries[0]]).canEdit)
        #expect(!prepare([.init(playlistItemID: "", trackID: "t4", position: 0), entries[1]]).canEdit)
    }

    @Test("Browse merges preserve order, synced fallbacks, hidden items and repeated occurrences")
    func browseEditingInputs() throws {
        let fixture = makeFixture()
        let playlist = try #require(fixture.playlistsByID["pl-dup"])
        let meta = ServerPlaylistMetadata(id: playlist.id, name: "Latest")
        let entries = ["t1", "gone", "t4", "t1"].enumerated().map { index, id in
            ServerPlaylistEntry(playlistItemID: "entry-\(index)", trackID: id, position: index)
        }
        let input = PlaylistBrowseInput(snapshots: [playlist.id: .init(metadata: meta, entries: entries)],
                                        server: [meta, .init(id: "new", name: "New")], deleted: ["PLSHORT"])
        let merged = input.mergedPlaylists(syncedPlaylists: fixture.library.playlists, songsByItemID: [:])
        #expect(merged.map(\.title) == ["Latest", "New"])
        #expect(merged.first?.songs.map(\.id) == ["jf:t1", "jf:t4", "jf:t1"])
        let items = BrowseEngine.playlists(merged, metadata: fixture.metadata)
        #expect(items.first { $0.id == playlist.id }?.songIDs == ["jf:t1", "jf:t4"])
        #expect(items == BrowseEngine.playlists(in: Library(albums: [], playlists: merged), metadata: fixture.metadata))

        let collection = ServerCollectionMetadata(id: "set", name: "Selection")
        let snapshot = ServerCollectionSnapshot(metadata: collection, albums: [
            .init(albumID: "ALB2", title: "Two"), .init(albumID: "missing", title: "Removed")
        ])
        let collections = CollectionBrowseInput(snapshots: ["set": snapshot], server: [collection], deleted: [])
        let resolved = collections.mergedCollections(syncedCollections: [], libraryAlbums: fixture.library.albums)
        #expect(resolved.first?.albums.map(\.id) == ["jf:alb-2"])
    }

    @Test("Letter sections and transformed rows share the final item buffer")
    func indexedSlices() {
        let indexed = BrowseIndexedList<String>.build(from: ["Zulu", "Beta", "Alpha", "Able"], direction: .ascending) {
            BrowseLetterIndex.letter(for: $0)
        }
        let mapped = indexed.map { $0.lowercased() }
        for list in [indexed, mapped] {
            #expect(list.firstItemIndex(for: "Z") == 3)
            for section in list.sections {
                #expect(section.items.startIndex == section.startIndex)
                let shared = list.items.withUnsafeBufferPointer { all in
                    section.items.withUnsafeBufferPointer { $0.baseAddress == all.baseAddress?.advanced(by: section.startIndex) }
                }
                #expect(shared)
            }
        }
    }
}
