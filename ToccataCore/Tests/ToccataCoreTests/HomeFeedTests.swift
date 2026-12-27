import Foundation
import Testing
@testable import ToccataCore

private struct SeededRNG: RandomNumberGenerator {
    private var state: UInt64

    init(seed: UInt64) {
        self.state = seed == 0 ? 1 : seed
    }

    mutating func next() -> UInt64 {
        state = state &* 6364136223846793005 &+ 1442695040888963407
        return state
    }
}

private struct HomeActivityTransport: HTTPTransport {
    let secondAlbumWasPlayed: Bool
    var explicitUnplayed = false

    func data(for request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        let url = try #require(request.url)
        let query = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems
        #expect(query?.contains(URLQueryItem(name: "IncludeItemTypes", value: "Audio")) == true)
        let secondUserData = secondAlbumWasPlayed
            ? #"{ "PlayCount": 1, "LastPlayedDate": "2026-12-11T09:00:00Z", "IsFavorite": true }"#
            : (explicitUnplayed ? #"{ "PlayCount": 0, "Played": false }"# : "{}")
        let payload = """
        {"Items":[
          {"Id":"t1","Name":"One","AlbumId":"alb1","Album":"First","Genres":["Jazz"],
           "UserData":{"PlayCount":1,"LastPlayedDate":"2026-12-10T09:00:00Z","IsFavorite":true}},
          {"Id":"t2","Name":"Two","AlbumId":"alb2","Album":"Second","Genres":["Rock"],
           "UserData":\(secondUserData)}
        ],"StartIndex":0,"TotalRecordCount":2}
        """
        let response = try #require(HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil))
        return (Data(payload.utf8), response)
    }

    func stream(for request: URLRequest) async throws -> HTTPResponseChunkStream {
        throw URLError(.unsupportedURL)
    }
}

@Suite("Home Feed Builder & Shelves")
struct HomeFeedTests {
    @Test func cancelledWorkerReturnsNoFeed() async {
        let library = SampleLibrary.library
        let input = HomeFeedInput(library: library, eligibleSongIDs: Set(library.songs.map(\.id)))
        let worker = Task.detached {
            withUnsafeCurrentTask { $0?.cancel() }
            return try HomeFeedBuilder.buildCancellable(from: input)
        }
        await #expect(throws: CancellationError.self) { try await worker.value }
    }

    @Test func cancellationInterruptsLibraryTraversalAndRetryBuildsCompleteFeed() throws {
        let library = SampleLibrary.library
        let input = HomeFeedInput(library: library, eligibleSongIDs: Set(library.songs.map(\.id)))
        var checks = 0
        #expect(throws: CancellationError.self) {
            try HomeFeedBuilder.build(from: input) {
                checks += 1
                if checks == 5 { throw CancellationError() }
            }
        }
        #expect(checks == 5)
        let now = Date()
        let retry = try HomeFeedBuilder.buildCancellable(from: input, now: now)
        #expect(!retry.eligibleSongs.isEmpty)
        #expect(retry == HomeFeedBuilder.build(from: input, now: now))
    }

    private func makeSyncedTrack(
        id: String,
        title: String,
        artist: String = "Artist",
        albumID: String,
        albumTitle: String,
        number: Int = 1,
        genres: [String] = [],
        isFavorite: Bool = false,
        playCount: Int = 0,
        hasExplicitUnplayedHistory: Bool = false,
        dateCreated: String? = nil,
        lastPlayedDate: String? = nil
    ) -> SyncedTrack {
        SyncedTrack(
            track: JellyfinTrack(
                id: id,
                title: title,
                artist: artist,
                albumID: albumID,
                albumTitle: albumTitle,
                trackNumber: number,
                durationSeconds: 180
            ),
            genres: genres,
            isFavorite: isFavorite,
            playCount: playCount,
            hasExplicitUnplayedHistory: hasExplicitUnplayedHistory,
            lastPlayedDate: lastPlayedDate,
            dateCreated: dateCreated
        )
    }

    @Test func recentArtistsMatchTrackAndAlbumWithoutDuplicates() {
        let album = Album(id: "jf:mix", artist: "Group", title: "Mix", year: "2020", tracks: [
            .init(number: 1, title: "A", duration: 60, jellyfinID: "a", artist: " GROUP "),
            .init(number: 2, title: "B", duration: 60, jellyfinID: "b", artist: "Guest")
        ])
        let feed = HomeFeedBuilder.build(from: HomeFeedInput(
            library: Library(albums: [album], playlists: []), eligibleSongIDs: ["jf:a", "jf:b"],
            recentSources: [.artist(" group "), .artist("GUEST"), .artist("guest")]
        ))
        #expect(feed.recentlyPlayedSources.map { $0.playableSongs.map(\.id) } == [["jf:a", "jf:b"], ["jf:b"]])
        #expect(feed.resolveRandomAlbum(currentID: album.id) == album)
        #expect(feed.discoveryCandidate(for: album.id, in: .surpriseMe)?.album == album)
        #expect(feed.discoveryCandidate(for: album.id, in: .favorites) == nil)
    }

    @Test func recentFavoritesAndDownloadsResolveCurrentMembership() throws {
        let library = SampleLibrary.library
        let a = library.songs[0], b = library.songs[1], excluded = library.songs[2]
        let sources = [HomeQuickShuffleKind.favorites, .downloads, .favorites].compactMap(\.playbackSource)
        let saved = try JSONEncoder().encode(sources)
        let restored = try JSONDecoder().decode([RecentPlaybackSource].self, from: saved)
        let feed = HomeFeedBuilder.build(from: HomeFeedInput(
            library: library, eligibleSongIDs: [a.id, b.id], recentSources: restored,
            favoriteSongIDs: [a.id, excluded.id], downloadedSongIDs: [b.id, excluded.id]
        ))
        let recent = feed.recentlyPlayedSources
        #expect(recent.map(\.source) == [.favorites, .downloads])
        #expect(recent.map { $0.playableSongs.map(\.id) } == [[a.id], [b.id]])
        #expect(recent.allSatisfy { $0.instantMixSeed == nil })
        let cleared = HomeFeedBuilder.build(from: HomeFeedInput(
            library: library, eligibleSongIDs: [a.id, b.id], recentSources: restored
        ))
        #expect(cleared.recentlyPlayedSources.isEmpty)
    }

    @Test func downloadsNeverExpandIntoUnsavedOrExcludedSongs() throws {
        let library = SampleLibrary.library
        let album = try #require(library.albums.first { $0.songs.count >= 3 })
        let saved = album.songs[1]
        let excluded = album.songs[2]
        let snapshot = HomeFeedBuilder.build(from: HomeFeedInput(
            library: library, eligibleSongIDs: [album.songs[0].id, saved.id],
            downloadedSongIDs: [saved.id, excluded.id]
        ))
        let partial = try #require(snapshot.downloadedAlbums.first)
        #expect(partial.tracks == [saved.track])
        #expect(snapshot.eligibleSongs(for: partial).map(\.id) == [saved.id])
        #expect(snapshot.quickShuffleDownloads.songs.map(\.id) == [saved.id])
    }

    @Test("Jellyfin ISO-8601 dates parse 7-digit fractional seconds, offsets, and reject blanks")
    func dateParsing() throws {
        let sevenDigit = try #require(JellyfinDateParser.parse("2026-12-14T18:45:12.1234567Z"))
        let earlier = try #require(JellyfinDateParser.parse("2026-12-14T18:45:12.1230000Z"))
        let wholeSecond = try #require(JellyfinDateParser.parse("2026-12-14T18:45:11Z"))
        let withOffset = try #require(JellyfinDateParser.parse("2026-12-14T20:45:13.5000000+02:00"))

        #expect(sevenDigit > earlier)
        #expect(earlier > wholeSecond)
        #expect(withOffset > sevenDigit)
        #expect(JellyfinDateParser.parse(nil) == nil)
        #expect(JellyfinDateParser.parse("   ") == nil)
        #expect(JellyfinDateParser.parse("not-a-date") == nil)
    }

    @Test("Recent albums, playlists, genres, and recently played sources follow deterministic recency ordering")
    func ordering() {
        let tracks = [
            makeSyncedTrack(
                id: "t1", title: "Old Track", artist: "Alpha", albumID: "alb-old", albumTitle: "Old Album",
                genres: ["Ambient"], playCount: 2,
                dateCreated: "2025-01-01T10:00:00Z", lastPlayedDate: "2026-12-10T10:00:00.1234567Z"
            ),
            makeSyncedTrack(
                id: "t2", title: "Mid Track", artist: "Beta", albumID: "alb-mid", albumTitle: "Mid Album",
                genres: ["Electronic"], playCount: 5,
                dateCreated: "2026-06-01T10:00:00Z", lastPlayedDate: "2026-12-14T09:00:00.9999999Z"
            ),
            makeSyncedTrack(
                id: "t3", title: "New Track", artist: "Gamma", albumID: "alb-new", albumTitle: "New Album",
                genres: ["Jazz"], playCount: 1,
                dateCreated: "2026-12-01T10:00:00Z", lastPlayedDate: nil
            ),
            makeSyncedTrack(
                id: "t4", title: "Undated Track", artist: "Delta", albumID: "alb-undated", albumTitle: "Undated Album",
                genres: ["Classical"], playCount: 0,
                dateCreated: nil, lastPlayedDate: nil
            )
        ]

        let syncedAlbums = [
            SyncedAlbum(id: "alb-old", title: "Old Album", artistName: "Alpha", genres: ["Ambient"], dateCreated: "2025-01-01T10:00:00Z"),
            SyncedAlbum(id: "alb-mid", title: "Mid Album", artistName: "Beta", genres: ["Electronic"], dateCreated: "2026-06-01T10:00:00Z"),
            SyncedAlbum(id: "alb-new", title: "New Album", artistName: "Gamma", genres: ["Jazz"], dateCreated: "2026-12-01T10:00:00.5000000Z")
        ]

        let syncedPlaylists = [
            SyncedPlaylist(id: "pl-older", title: "Older Mix", dateCreated: "2026-02-01T00:00:00Z", trackIDs: ["t1"]),
            SyncedPlaylist(id: "pl-newest", title: "Newest Mix", dateCreated: "2026-12-12T00:00:00Z", trackIDs: ["t2", "t3"]),
            SyncedPlaylist(id: "pl-fallback", title: "Track Date Fallback", dateCreated: nil, trackIDs: ["t3"])
        ]

        let catalog = PlaybackCatalog(tracks: tracks, playlists: syncedPlaylists)
        let eligible = Set(catalog.library.songs.map(\.id))

        let snapshot = HomeFeedBuilder.build(from: HomeFeedInput(
            library: catalog.library,
            eligibleSongIDs: eligible,
            syncedTracksByItemID: catalog.syncedTracksByItemID,
            syncedAlbums: syncedAlbums,
            syncedArtists: [SyncedArtist(id: "art-beta", name: "Beta")],
            syncedPlaylists: syncedPlaylists,
            recentSources: [
                .playlist("pl-older"),
                .genre("Jazz"),
                .artist("Beta")
            ],
            recentlyPlayedAlbums: [],
            favoriteSongIDs: ["jf:t2"],
            downloadedAlbumIDs: ["jf:alb-old", "jf:alb-new"]
        ))

        // Recent albums: newest dateCreated first, undated last.
        #expect(snapshot.recentAlbums.map(\.id) == ["jf:alb-new", "jf:alb-mid", "jf:alb-old", "jf:alb-undated"])

        // Recent playlists: pl-newest (Dec 12) -> pl-fallback (track Dec 1) -> pl-older (Feb 1).
        #expect(snapshot.recentPlaylists.map(\.id) == ["pl-newest", "pl-fallback", "pl-older"])

        // Recent genres: Jazz (in recentSources) -> Electronic (played Dec 14) -> Ambient (played Dec 10) -> Classical (undated).
        #expect(snapshot.recentGenres.map(\.name) == ["Jazz", "Electronic", "Ambient", "Classical"])

        // Recently played sources: local recentSources first, then server lastPlayedDate albums (Mid Dec 14, Old Dec 10).
        #expect(snapshot.recentlyPlayedSources.map(\.source) == [
            .playlist("pl-older"),
            .genre("Jazz"),
            .artist("Beta"),
            .album("jf:alb-mid"),
            .album("jf:alb-old")
        ])

        // Downloads preserve recent album order.
        #expect(snapshot.downloadedAlbums.map(\.id) == ["jf:alb-new", "jf:alb-old"])
    }

    @Test("Exclusions and ignored tracks filter every Home shelf, random album, and quick shuffle queue")
    func eligibilityEnforcement() {
        let tracks = [
            makeSyncedTrack(id: "t1", title: "Allowed 1", artist: "Artist A", albumID: "alb-1", albumTitle: "Mixed Album", number: 1, genres: ["Ambient"], isFavorite: true, lastPlayedDate: "2026-12-14T12:00:00Z"),
            makeSyncedTrack(id: "t2", title: "Ignored 2", artist: "Artist A", albumID: "alb-1", albumTitle: "Mixed Album", number: 2, genres: ["Ambient", "IgnoredOnlyGenre"], isFavorite: true, lastPlayedDate: "2026-12-14T13:00:00Z"),
            makeSyncedTrack(id: "t3", title: "Excluded Lib", artist: "Excluded Artist", albumID: "alb-excluded", albumTitle: "Excluded Album", number: 1, genres: ["Secret"], isFavorite: true, lastPlayedDate: "2026-12-14T14:00:00Z")
        ]

        let playlists = [
            SyncedPlaylist(id: "pl-mixed", title: "Mixed", trackIDs: ["t1", "t2", "t3"]),
            SyncedPlaylist(id: "pl-hidden", title: "All Excluded", trackIDs: ["t2", "t3"])
        ]

        let catalog = PlaybackCatalog(tracks: tracks, playlists: playlists)
        // Only jf:t1 is eligible; t2 is ignored, t3 is in an excluded library.
        let eligible: Set<Song.ID> = ["jf:t1"]

        let snapshot = HomeFeedBuilder.build(from: HomeFeedInput(
            library: catalog.library,
            eligibleSongIDs: eligible,
            syncedTracksByItemID: catalog.syncedTracksByItemID,
            syncedAlbums: [],
            syncedArtists: [],
            syncedPlaylists: playlists,
            recentSources: [
                .album("jf:alb-excluded"),
                .playlist("pl-hidden"),
                .playlist("pl-mixed"),
                .genre("IgnoredOnlyGenre"),
                .artist("Excluded Artist")
            ],
            recentlyPlayedAlbums: catalog.library.albums,
            favoriteSongIDs: ["jf:t1", "jf:t2", "jf:t3"],
            downloadedAlbumIDs: ["jf:alb-1", "jf:alb-excluded"]
        ))

        // Only alb-1 remains, and its eligible songs contain only t1.
        #expect(snapshot.eligibleAlbums.map(\.id) == ["jf:alb-1"])
        #expect(snapshot.recentAlbums.map(\.id) == ["jf:alb-1"])
        #expect(snapshot.recentAlbums.flatMap(\.songs).map(\.id) == ["jf:t1"])
        #expect(snapshot.eligibleSongs(for: snapshot.eligibleAlbums[0]).map(\.id) == ["jf:t1"])

        // Playlists: pl-hidden omitted, pl-mixed contains only t1.
        #expect(snapshot.recentPlaylists.map(\.id) == ["pl-mixed"])
        #expect(snapshot.recentPlaylists[0].songs.map(\.id) == ["jf:t1"])

        // Genres: IgnoredOnlyGenre and Secret omitted; Ambient has only t1.
        #expect(snapshot.recentGenres.map(\.name) == ["Ambient"])
        #expect(snapshot.recentGenres[0].songs.map(\.id) == ["jf:t1"])

        // Recently played: excluded album/playlist/genre/artist pruned; pl-mixed and alb-1 remain.
        #expect(snapshot.recentlyPlayedSources.map(\.source) == [
            .playlist("pl-mixed"),
            .album("jf:alb-1")
        ])

        // Downloads, Favorites, and all three Quick Shuffle plans strictly contain only jf:t1.
        #expect(snapshot.downloadedAlbums.map(\.id) == ["jf:alb-1"])
        #expect(snapshot.favoriteSongs.map(\.id) == ["jf:t1"])
        #expect(snapshot.quickShuffleAll.songs.map(\.id) == ["jf:t1"])
        #expect(snapshot.quickShuffleFavorites.songs.map(\.id) == ["jf:t1"])
        #expect(snapshot.quickShuffleDownloads.songs.map(\.id) == ["jf:t1"])

        // Random album never returns an excluded album.
        #expect(snapshot.resolveRandomAlbum(currentID: "jf:alb-excluded")?.id == "jf:alb-1")
    }

    @Test("Duplicate IDs deduplicate albums, playlists, recent sources, and genres while preserving intentional playlist song duplicates")
    func duplicateIDsAndPlaylistDuplicates() {
        let t1 = makeSyncedTrack(
            id: "t1", title: "One", artist: "Artist", albumID: "alb-1", albumTitle: "Album One",
            number: 1, genres: ["ambient", " ambient ", "AMBIENT"], dateCreated: "2026-12-01T00:00:00Z",
            lastPlayedDate: "2026-12-10T00:00:00Z"
        )
        let t2 = makeSyncedTrack(
            id: "t2", title: "Two", artist: "Artist", albumID: "alb-1", albumTitle: "Album One",
            number: 2, genres: ["Ambient"], dateCreated: "2026-12-02T00:00:00Z",
            lastPlayedDate: "2026-12-09T00:00:00Z"
        )

        let catalog = PlaybackCatalog(tracks: [t1, t2], playlists: [])
        let album = catalog.library.albums[0]
        let s1 = album.songs[0]
        let s2 = album.songs[1]

        // Library with duplicate album ID, duplicate playlist ID, and intentional duplicate song inside playlist.
        let playlistWithRepeats = Playlist(id: "pl-1", title: "Repeat Set", songs: [s1, s2, s1])
        let duplicatePlaylist = Playlist(id: "pl-1", title: "Duplicate Copy", songs: [s2])
        let library = Library(albums: [album, album], playlists: [playlistWithRepeats, duplicatePlaylist])

        let snapshot = HomeFeedBuilder.build(from: HomeFeedInput(
            library: library,
            eligibleSongIDs: [s1.id, s2.id],
            syncedTracksByItemID: catalog.syncedTracksByItemID,
            syncedAlbums: [
                SyncedAlbum(id: "alb-1", title: "Album One", artistName: "Artist", genres: ["Ambient"], dateCreated: "2026-11-01T00:00:00Z"),
                SyncedAlbum(id: "alb-1", title: "Album One", artistName: "Artist", genres: ["Ambient"], dateCreated: "2026-12-05T00:00:00Z")
            ],
            syncedArtists: [
                SyncedArtist(id: "art-1", name: "Artist"),
                SyncedArtist(id: "art-2", name: "artist")
            ],
            syncedPlaylists: [
                SyncedPlaylist(id: "pl-1", title: "Repeat Set", dateCreated: "2026-12-01T00:00:00Z"),
                SyncedPlaylist(id: "pl-1", title: "Repeat Set", dateCreated: "2026-12-04T00:00:00Z")
            ],
            recentSources: [
                .album("alb-1"),
                .album("jf:alb-1"),
                .genre("ambient"),
                .genre("Ambient"),
                .playlist("pl-1"),
                .playlist("jf:pl-1"),
                .artist("Artist"),
                .artist("artist")
            ],
            recentlyPlayedAlbums: [album],
            favoriteSongIDs: [s1.id],
            downloadedAlbumIDs: [album.id, "alb-1"]
        ))

        #expect(snapshot.eligibleAlbums.count == 1)
        #expect(snapshot.recentAlbums.count == 1)
        #expect(snapshot.downloadedAlbums.count == 1)
        #expect(snapshot.recentPlaylists.count == 1)
        // Intentional song duplicate inside playlist is preserved in exact order!
        #expect(snapshot.recentPlaylists[0].songs.map(\.id) == ["jf:t1", "jf:t2", "jf:t1"])
        // Genre variants merged into one bucket without duplicating songs.
        #expect(snapshot.recentGenres.count == 1)
        #expect(snapshot.recentGenres[0].name == "Ambient")
        #expect(snapshot.recentGenres[0].songs.map(\.id) == ["jf:t1", "jf:t2"])
        #expect(snapshot.recentGenres[0].albums.map(\.id) == [album.id])
        #expect(snapshot.recentGenres[0].lastPlayedDate == JellyfinDateParser.parse(t1.lastPlayedDate))
        #expect(snapshot.recentGenres[0].latestDateCreated == JellyfinDateParser.parse(t2.dateCreated))
        // Recent sources deduplicated across jf:/raw ID and case variants, keeping earliest occurrence.
        #expect(snapshot.recentlyPlayedSources.map(\.source) == [
            .album("jf:alb-1"),
            .genre("Ambient"),
            .playlist("pl-1"),
            .artist("Artist")
        ])
    }

    @Test("Source membership reflects exact songs for playlists, genres, favorites, downloads, and albums")
    func exactSourceMembership() {
        let tracks = [
            makeSyncedTrack(id: "a1", title: "A1", artist: "Solo", albumID: "alb-a", albumTitle: "Album A", number: 1, genres: ["Jazz"]),
            makeSyncedTrack(id: "a2", title: "A2", artist: "Solo", albumID: "alb-a", albumTitle: "Album A", number: 2, genres: ["Rock"]),
            makeSyncedTrack(id: "b1", title: "B1", artist: "Duo", albumID: "alb-b", albumTitle: "Album B", number: 1, genres: ["Jazz"]),
            makeSyncedTrack(id: "c1", title: "C1", artist: "Trio", albumID: "alb-c", albumTitle: "Album C", number: 1, genres: ["Classical"])
        ]
        let playlists = [
            SyncedPlaylist(id: "pl-jazz", title: "Late Jazz", trackIDs: ["b1", "a1", "b1"])
        ]
        let catalog = PlaybackCatalog(tracks: tracks, playlists: playlists)
        let eligible = Set(catalog.library.songs.map(\.id))

        let snapshot = HomeFeedBuilder.build(from: HomeFeedInput(
            library: catalog.library,
            eligibleSongIDs: eligible,
            syncedTracksByItemID: catalog.syncedTracksByItemID,
            syncedPlaylists: playlists,
            recentSources: [.playlist("pl-jazz"), .genre("Jazz"), .artist("Solo")],
            favoriteSongIDs: ["jf:a2", "jf:c1"],
            downloadedAlbumIDs: ["jf:alb-b"]
        ))

        let playlistSource = snapshot.recentlyPlayedSources.first { $0.source == .playlist("pl-jazz") }
        let genreSource = snapshot.recentlyPlayedSources.first { $0.source == .genre("Jazz") }
        let artistSource = snapshot.recentlyPlayedSources.first { $0.source == .artist("Solo") }

        #expect(playlistSource?.playableSongs.map(\.id) == ["jf:b1", "jf:a1", "jf:b1"])
        #expect(Set(genreSource?.playableSongs.map(\.id) ?? []) == ["jf:a1", "jf:b1"])
        #expect(artistSource?.playableSongs.map(\.id) == ["jf:a1", "jf:a2"])
        #expect(snapshot.quickShuffleFavorites.songs.map(\.id) == ["jf:a2", "jf:c1"])
        #expect(snapshot.quickShuffleDownloads.songs.map(\.id) == ["jf:b1"])
        #expect(Set(snapshot.quickShuffleAll.songs.map(\.id)) == ["jf:a1", "jf:a2", "jf:b1", "jf:c1"])
    }

    @Test("A Home sync refreshes server activity with unchanged album and song counts")
    func serverActivityRefresh() async throws {
        let session = JellyfinSession(
            serverAddress: try JellyfinServerAddress(rawString: "https://music.example.test"),
            serverID: "test-server", serverName: "Test", serverVersion: "12.4.0",
            userID: "test-user", userName: "Listener", accessToken: "mock-token",
            deviceID: "test-device", deviceName: "Test Mac"
        )
        let store = try LocalLibraryStore.inMemory()
        let scope = LibraryScope(session: session)

        func refresh(secondAlbumWasPlayed: Bool, explicitUnplayed: Bool = false) async throws -> HomeFeedSnapshot {
            let client = JellyfinClient(transport: HomeActivityTransport(
                secondAlbumWasPlayed: secondAlbumWasPlayed, explicitUnplayed: explicitUnplayed
            ))
            let engine = LibrarySyncEngine(client: client, store: store)
            let report = await engine.sync(session: session, trigger: .manualHome, itemTypes: [.tracks])
            #expect(report.outcome == .succeeded)
            let tracks = try await store.fetchSyncedTracks(scope: scope)
            let catalog = PlaybackCatalog(tracks: tracks, playlists: [])
            return HomeFeedBuilder.build(from: HomeFeedInput(
                library: catalog.library,
                eligibleSongIDs: Set(catalog.library.songs.map(\.id)),
                syncedTracksByItemID: catalog.syncedTracksByItemID,
                favoriteSongIDs: Set(tracks.filter(\.isFavorite).map { "jf:" + $0.id })
            ))
        }

        let before = try await refresh(secondAlbumWasPlayed: false)
        let unplayed = try await refresh(secondAlbumWasPlayed: false, explicitUnplayed: true)
        let after = try await refresh(secondAlbumWasPlayed: true)
        #expect(before.albumDiscovery[.neverPlayed] == nil)
        #expect(unplayed.albumDiscovery[.neverPlayed]?.map(\.album.id) == ["jf:alb2"])
        #expect(after.albumDiscovery[.neverPlayed] == nil)
        #expect(before.recentAlbums == after.recentAlbums)
        #expect(before.eligibleSongs == after.eligibleSongs)
        #expect(before.recentlyPlayedSources.map(\.source) == [.album("jf:alb1")])
        #expect(after.recentlyPlayedSources.map(\.source) == [.album("jf:alb2"), .album("jf:alb1")])
        #expect(before.recentGenres.map(\.name) == ["Jazz", "Rock"])
        #expect(after.recentGenres.map(\.name) == ["Rock", "Jazz"])
        #expect(before.favoriteSongs.map(\.id) == ["jf:t1"])
        #expect(after.favoriteSongs.map(\.id) == ["jf:t1", "jf:t2"])
    }

    @Test func discoveryUsesSyncedHistoryAndCurrentEligibility() throws {
        let tracks = [
            makeSyncedTrack(id: "old", title: "Old", albumID: "old", albumTitle: "Old",
                            playCount: 1, lastPlayedDate: "2024-03-03T00:00:00Z"),
            makeSyncedTrack(id: "new", title: "New", albumID: "new", albumTitle: "New",
                            hasExplicitUnplayedHistory: true, dateCreated: "2026-03-03T00:00:00Z"),
            makeSyncedTrack(id: "missing", title: "Missing", albumID: "missing", albumTitle: "Missing"),
            makeSyncedTrack(id: "mixed", title: "Mixed", albumID: "mixed", albumTitle: "Mixed",
                            hasExplicitUnplayedHistory: true, dateCreated: "2026-03-04T00:00:00Z"),
            makeSyncedTrack(id: "ignored", title: "Ignored", albumID: "mixed", albumTitle: "Mixed",
                            playCount: 1, dateCreated: "2026-03-05T00:00:00Z",
                            lastPlayedDate: "2026-03-05T00:00:00Z"),
            makeSyncedTrack(id: "hidden", title: "Hidden", albumID: "hidden", albumTitle: "Hidden",
                            hasExplicitUnplayedHistory: true)
        ]
        let catalog = PlaybackCatalog(tracks: tracks, playlists: [])
        let visible = Set(["jf:old", "jf:new", "jf:missing", "jf:mixed"])
        let albums = [
            SyncedAlbum(id: "old", title: "Old", artistName: "Artist", isFavorite: true),
            SyncedAlbum(id: "new", title: "New", artistName: "Artist", dateCreated: "2026-03-06T00:00:00Z"),
            SyncedAlbum(id: "hidden", title: "Hidden", artistName: "Artist", isFavorite: true)
        ]
        let now = try #require(JellyfinDateParser.parse("2026-03-07T00:00:00Z"))
        func build(eligible: Set<Song.ID>, recent: [RecentPlaybackSource] = []) -> HomeFeedSnapshot {
            HomeFeedBuilder.build(from: HomeFeedInput(
                library: catalog.library, eligibleSongIDs: eligible,
                syncedTracksByItemID: catalog.syncedTracksByItemID,
                syncedAlbums: albums, recentSources: recent, favoriteSongIDs: ["jf:missing"]
            ), now: now)
        }

        let online = build(eligible: visible)
        #expect(Set(online.albumDiscovery[.surpriseMe, default: []].map(\.album.id)) == visible)
        #expect(online.albumDiscovery[.rediscover]?.map(\.album.id) == ["jf:old"])
        #expect(online.albumDiscovery[.rediscover]?.first?.date == JellyfinDateParser.parse("2024-03-03T00:00:00Z"))
        #expect(online.albumDiscovery[.neverPlayed]?.map(\.album.id) == ["jf:new"])
        #expect(online.albumDiscovery[.recentlyAdded]?.map(\.album.id) == ["jf:new", "jf:mixed"])
        #expect(online.albumDiscovery[.recentlyAdded]?.last?.date == JellyfinDateParser.parse("2026-03-04T00:00:00Z"))
        #expect(online.albumDiscovery[.favorites]?.map(\.album.id) == ["jf:old"])

        let offline = build(eligible: visible.intersection(["jf:new", "jf:mixed", "jf:hidden"]))
        #expect(offline.albumDiscovery[.surpriseMe]?.map(\.album.id) == ["jf:new", "jf:mixed"])
        #expect(offline.albumDiscovery[.neverPlayed]?.map(\.album.id) == ["jf:new"])
        #expect(offline.albumDiscovery[.rediscover] == nil)
        #expect(offline.albumDiscovery[.favorites] == nil)
        #expect(offline.eligibleSongs.map(\.id).sorted() == ["jf:mixed", "jf:new"])
        #expect(build(eligible: visible, recent: [.album("new")]).albumDiscovery[.neverPlayed] == nil)
    }

    @Test func discoveryRollsThroughOverlappingPoolsAndHandlesEmptyPools() throws {
        let library = SampleLibrary.library
        let home = HomeFeedBuilder.build(from: HomeFeedInput(
            library: library, eligibleSongIDs: Set(library.songs.map(\.id))
        ))
        let candidates = try #require(home.albumDiscovery[.surpriseMe])
        #expect(candidates.count > 2)
        var history = HomeAlbumDiscoveryHistory()
        var rng = SeededRNG(seed: 29)
        #expect(history.pick(from: [], using: &rng) == nil)

        let singletonPick = try #require(history.pick(from: [candidates[0]], using: &rng))
        #expect(history.pick(from: [candidates[0]], using: &rng) == singletonPick)
        let remaining = (1..<candidates.count).compactMap { _ in history.pick(from: candidates, using: &rng) }
        #expect(Set(remaining.map(\.album.id)) == Set(candidates.dropFirst().map(\.album.id)))
        #expect(history.pick(from: candidates, using: &rng) == singletonPick)
    }

    @Test("Same-size catalog and membership refresh updates activity and every shuffle source")
    func sameCountRefresh() {
        let initialTracks = [
            makeSyncedTrack(id: "a1", title: "A1", albumID: "alb-a", albumTitle: "Album A",
                            number: 1, genres: ["Jazz"], lastPlayedDate: "2026-12-10T09:00:00Z"),
            makeSyncedTrack(id: "a2", title: "A2", albumID: "alb-a", albumTitle: "Album A",
                            number: 2, genres: ["Jazz"]),
            makeSyncedTrack(id: "b1", title: "B1", albumID: "alb-b", albumTitle: "Album B",
                            genres: ["Rock"]),
            makeSyncedTrack(id: "old", title: "Removed", albumID: "alb-b", albumTitle: "Album B")
        ]
        let replacement = makeSyncedTrack(id: "b2", title: "B2", albumID: "alb-b", albumTitle: "Album B",
                                          genres: ["Rock"], lastPlayedDate: "2026-12-11T09:00:00Z")
        func build(_ tracks: [SyncedTrack], playlist: [String], eligible: Set<Song.ID>,
                   favorites: Set<Song.ID>, downloads: Set<Song.ID>) -> HomeFeedSnapshot {
            let playlists = [SyncedPlaylist(id: "p", title: "Mix", trackIDs: playlist)]
            let catalog = PlaybackCatalog(tracks: tracks, playlists: playlists)
            return HomeFeedBuilder.build(from: HomeFeedInput(
                library: catalog.library,
                eligibleSongIDs: eligible,
                syncedTracksByItemID: catalog.syncedTracksByItemID,
                syncedPlaylists: playlists,
                recentSources: [.playlist("p")],
                favoriteSongIDs: favorites,
                downloadedSongIDs: downloads
            ))
        }

        let before = build(initialTracks, playlist: ["a2", "a1", "a2"],
                           eligible: ["jf:a1", "jf:a2", "jf:b1"], favorites: ["jf:a1"], downloads: ["jf:a2"])
        let after = build(Array(initialTracks.dropLast()) + [replacement], playlist: ["b2", "a2", "b2"],
                          eligible: ["jf:a2", "jf:b1", "jf:b2"], favorites: ["jf:b2"], downloads: ["jf:b2"])

        #expect(before.recentlyPlayedSources.map(\.source) == [.playlist("p"), .album("jf:alb-a")])
        #expect(after.recentlyPlayedSources.map(\.source) == [.playlist("p"), .album("jf:alb-b")])
        #expect(before.recentlyPlayedSources.first?.playableSongs.map(\.id) == ["jf:a2", "jf:a1", "jf:a2"])
        #expect(after.recentlyPlayedSources.first?.playableSongs.map(\.id) == ["jf:b2", "jf:a2", "jf:b2"])
        #expect(after.recentPlaylists.first?.songs.map(\.id) == ["jf:b2", "jf:a2", "jf:b2"])
        #expect(before.recentGenres.map(\.name) == ["Jazz", "Rock"])
        #expect(after.recentGenres.map(\.name) == ["Rock", "Jazz"])
        #expect(after.quickShuffleAll.songs.map(\.id) == ["jf:a2", "jf:b1", "jf:b2"])
        #expect(after.favoriteSongs.map(\.id) == ["jf:b2"])
        #expect(after.quickShuffleFavorites.songs.map(\.id) == ["jf:b2"])
        #expect(after.downloadedAlbums.flatMap(\.songs).map(\.id) == ["jf:b2"])
        #expect(after.quickShuffleDownloads.songs.map(\.id) == ["jf:b2"])
    }

    @Test("Invalid album creation dates fall back to the newest eligible track date")
    func invalidAlbumDateFallback() {
        let tracks = [
            makeSyncedTrack(id: "a1", title: "A1", albumID: "a", albumTitle: "Album A",
                            number: 1, dateCreated: "2026-01-01T10:00:00Z"),
            makeSyncedTrack(id: "a2", title: "A2", albumID: "a", albumTitle: "Album A",
                            number: 2, dateCreated: "2026-12-01T10:00:00Z"),
            makeSyncedTrack(id: "b1", title: "B1", albumID: "b", albumTitle: "Album B",
                            dateCreated: "2026-06-01T10:00:00Z")
        ]
        let albums = [SyncedAlbum(id: "a", title: "Album A", artistName: "Artist", dateCreated: "invalid")]
        let catalog = PlaybackCatalog(tracks: tracks, playlists: [], albums: albums)
        let feed = HomeFeedBuilder.build(from: HomeFeedInput(
            library: catalog.library,
            eligibleSongIDs: ["jf:a1", "jf:a2", "jf:b1"],
            syncedTracksByItemID: catalog.syncedTracksByItemID,
            syncedAlbums: albums
        ))
        #expect(feed.recentAlbums.map(\.id) == ["jf:a", "jf:b"])
    }

    @Test("Stale recent sources and empty eligibility prune cleanly without crashing")
    func staleSourcesAndEmptyState() {
        let t1 = makeSyncedTrack(id: "t1", title: "Song", artist: "Artist", albumID: "alb-1", albumTitle: "Album")
        let catalog = PlaybackCatalog(tracks: [t1], playlists: [])

        let withStale = HomeFeedBuilder.build(from: HomeFeedInput(
            library: catalog.library,
            eligibleSongIDs: ["jf:t1"],
            syncedTracksByItemID: catalog.syncedTracksByItemID,
            recentSources: [
                .album("jf:deleted-album"),
                .playlist("deleted-playlist"),
                .genre("Deleted Genre"),
                .artist("Deleted Artist"),
                .album("jf:alb-1")
            ]
        ))
        #expect(withStale.recentlyPlayedSources.map(\.source) == [.album("jf:alb-1")])

        let emptyEligible = HomeFeedBuilder.build(from: HomeFeedInput(
            library: catalog.library,
            eligibleSongIDs: [],
            syncedTracksByItemID: catalog.syncedTracksByItemID,
            recentSources: [.album("jf:alb-1")],
            favoriteSongIDs: ["jf:t1"],
            downloadedAlbumIDs: ["jf:alb-1"]
        ))
        #expect(emptyEligible.isEmpty)
        #expect(emptyEligible.resolveRandomAlbum(currentID: "jf:alb-1") == nil)
        #expect(!emptyEligible.quickShuffleAll.isAvailable)
        #expect(!emptyEligible.quickShuffleFavorites.isAvailable)
        #expect(!emptyEligible.quickShuffleDownloads.isAvailable)
    }

    @Test("Random album picker is deterministic, avoids repeating current when alternatives exist, and respects eligibility")
    func randomAlbumPicker() {
        let tracks = [
            makeSyncedTrack(id: "t1", title: "1", albumID: "a1", albumTitle: "A1"),
            makeSyncedTrack(id: "t2", title: "2", albumID: "a2", albumTitle: "A2"),
            makeSyncedTrack(id: "t3", title: "3", albumID: "a3", albumTitle: "A3")
        ]
        let catalog = PlaybackCatalog(tracks: tracks, playlists: [])
        let snapshot = HomeFeedBuilder.build(from: HomeFeedInput(
            library: catalog.library,
            eligibleSongIDs: ["jf:t1", "jf:t2"] // a3 excluded
        ))

        var rng = SeededRNG(seed: 42)
        let first = snapshot.pickNextRandomAlbum(excluding: "jf:a1", using: &rng)
        #expect(first?.id == "jf:a2")
        let second = snapshot.pickNextRandomAlbum(excluding: "jf:a2", using: &rng)
        #expect(second?.id == "jf:a1")

        // Single eligible album returns itself when rolling.
        let singleSnapshot = HomeFeedBuilder.build(from: HomeFeedInput(
            library: catalog.library,
            eligibleSongIDs: ["jf:t2"]
        ))
        #expect(singleSnapshot.pickNextRandomAlbum(excluding: "jf:a2", using: &rng)?.id == "jf:a2")
    }
}
