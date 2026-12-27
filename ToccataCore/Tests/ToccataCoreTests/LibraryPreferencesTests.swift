import Foundation
import os
import Testing
@testable import ToccataCore

// MARK: - Mock HTTP Transport & Async Gate

private final class LibraryPreferencesMockTransport: HTTPTransport, @unchecked Sendable {
    typealias Handler = @Sendable (URLRequest) async throws -> (Data, HTTPURLResponse)

    private let lock = OSAllocatedUnfairLock(initialState: [URLRequest]())
    private let handler: Handler

    var requests: [URLRequest] {
        lock.withLock { $0 }
    }

    init(handler: @escaping Handler) {
        self.handler = handler
    }

    func data(for request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        lock.withLock { $0.append(request) }
        return try await handler(request)
    }

    func stream(for request: URLRequest) async throws -> HTTPResponseChunkStream {
        let url = request.url ?? URL(string: "https://example.invalid")!
        let response = HTTPURLResponse(url: url, statusCode: 404, httpVersion: nil, headerFields: nil)!
        return HTTPResponseChunkStream(response: response, chunks: AsyncThrowingStream { $0.finish() })
    }
}

private actor AsyncGate {
    private var enteredWaiters: [CheckedContinuation<Void, Never>] = []
    private var releaseWaiters: [CheckedContinuation<Void, Never>] = []
    private var entered = false
    private var released = false

    func arriveAndWait() async {
        entered = true
        for waiter in enteredWaiters {
            waiter.resume()
        }
        enteredWaiters.removeAll()
        if released { return }
        await withCheckedContinuation { continuation in
            releaseWaiters.append(continuation)
        }
    }

    func waitUntilArrived() async {
        if entered { return }
        await withCheckedContinuation { continuation in
            enteredWaiters.append(continuation)
        }
    }

    func release() {
        released = true
        for waiter in releaseWaiters {
            waiter.resume()
        }
        releaseWaiters.removeAll()
    }
}

// MARK: - Fixtures

private enum LibraryPreferencesFixtures {
    static func makeSession(
        baseURL: String = "https://music.example.test:8443/jellyfin",
        serverID: String = "srv-11112222333344445555666677778888",
        userID: String = "user-alice",
        token: String = "SECRET_TOKEN_ALPHA"
    ) throws -> JellyfinSession {
        JellyfinSession(
            serverAddress: try JellyfinServerAddress(rawString: baseURL),
            serverID: serverID,
            serverName: "Home Jellyfin",
            serverVersion: "10.10.3",
            userID: userID,
            userName: userID,
            accessToken: token,
            deviceID: "dev-1",
            deviceName: "Test Mac"
        )
    }

    static func jsonResponse(url: URL, statusCode: Int = 200, body: String = "", headers: [String: String]? = nil) -> (Data, HTTPURLResponse) {
        let response = HTTPURLResponse(
            url: url,
            statusCode: statusCode,
            httpVersion: nil,
            headerFields: headers
        )!
        return (Data(body.utf8), response)
    }

    /// Builds a rich multi-library catalog:
    /// - Library A ("Main Music"): Album 1 (Artist A: t1, t2), Compilation Album 3 (Various Artists: t5 by Guest Artist)
    /// - Library B ("Soundtracks"): Album 2 (Artist B: t3, t4)
    /// - Playlists:
    ///   - pl-mix: [t1, t3, t1] (contains intentional duplicate of t1 and track from Library B)
    ///   - pl-ost-only: [t3, t4] (becomes empty when Library B is disabled)
    ///   - pl-empty: [] (already empty on server)
    /// - Artists: Artist A (has album), Artist B (has album), Various Artists (has compilation),
    ///   Guest Artist (only featured track on compilation), Orphan Artist (0 albums)
    static func makeTwoLibraryCatalog() -> PlaybackCatalog {
        let t1 = SyncedTrack(
            track: JellyfinTrack(id: "t1", title: "Dawn", artist: "Artist A", albumID: "alb-1", albumTitle: "Horizon", discNumber: 1, trackNumber: 1, durationSeconds: 200),
            isFavorite: true,
            playCount: 5
        )
        let t2 = SyncedTrack(
            track: JellyfinTrack(id: "t2", title: "Dusk", artist: "Artist A", albumID: "alb-1", albumTitle: "Horizon", discNumber: 1, trackNumber: 2, durationSeconds: 210),
            isFavorite: false,
            playCount: 2
        )
        let t3 = SyncedTrack(
            track: JellyfinTrack(id: "t3", title: "Main Theme", artist: "Artist B", albumID: "alb-2", albumTitle: "Cinema OST", discNumber: 1, trackNumber: 1, durationSeconds: 180),
            isFavorite: true,
            playCount: 7
        )
        let t4 = SyncedTrack(
            track: JellyfinTrack(id: "t4", title: "End Credits", artist: "Artist B", albumID: "alb-2", albumTitle: "Cinema OST", discNumber: 2, trackNumber: 1, durationSeconds: 240),
            isFavorite: false,
            playCount: 1
        )
        let t5 = SyncedTrack(
            track: JellyfinTrack(id: "t5", title: "Guest Feature", artist: "Guest Artist", albumID: "alb-3", albumTitle: "Summer Compilation", discNumber: 1, trackNumber: 1, durationSeconds: 195),
            isFavorite: false,
            playCount: 3
        )

        let albums = [
            SyncedAlbum(id: "alb-1", title: "Horizon", artistID: "art-a", artistName: "Artist A", productionYear: 2022, isFavorite: false),
            SyncedAlbum(id: "alb-2", title: "Cinema OST", artistID: "art-b", artistName: "Artist B", productionYear: 2024, isFavorite: true),
            SyncedAlbum(id: "alb-3", title: "Summer Compilation", artistID: "art-va", artistName: "Various Artists", productionYear: 2023, isFavorite: false)
        ]

        let artists = [
            SyncedArtist(id: "art-a", name: "Artist A", isFavorite: false),
            SyncedArtist(id: "art-b", name: "Artist B", isFavorite: true),
            SyncedArtist(id: "art-va", name: "Various Artists", isFavorite: false),
            SyncedArtist(id: "art-guest", name: "Guest Artist", isFavorite: false),
            SyncedArtist(id: "art-orphan", name: "Orphan Artist", isFavorite: false)
        ]

        let playlists = [
            SyncedPlaylist(id: "pl-mix", title: "Mixed Favorites", isFavorite: false, itemCount: 3, trackIDs: ["t1", "t3", "t1"]),
            SyncedPlaylist(id: "pl-ost-only", title: "Soundtrack Queue", isFavorite: true, itemCount: 2, trackIDs: ["t3", "t4"]),
            SyncedPlaylist(id: "pl-empty", title: "Empty List", isFavorite: false, itemCount: 0, trackIDs: [])
        ]

        let collections = [
            SyncedAlbumCollection(id: "col-all", title: "All Highlights", albumIDs: ["alb-1", "alb-2"]),
            SyncedAlbumCollection(id: "col-ost", title: "Scores Only", albumIDs: ["alb-2"])
        ]

        return PlaybackCatalog(
            tracks: [t1, t2, t3, t4, t5],
            playlists: playlists,
            collections: collections,
            albums: albums,
            artists: artists
        )
    }

    static func makeTwoLibraryMembership() -> LibraryMembershipSnapshot {
        LibraryMembershipSnapshot(
            libraries: [
                JellyfinMusicLibrary(id: "lib-main", name: "Main Music", collectionType: "music", childCount: 2),
                JellyfinMusicLibrary(id: "lib-ost", name: "Soundtracks", collectionType: "music", childCount: 1)
            ],
            trackIDsByLibraryID: [
                "lib-main": ["t1", "t2", "t5"],
                "lib-ost": ["t3", "t4"]
            ],
            updatedAt: Date(timeIntervalSince1970: 1_700_000_000)
        )
    }
}

@MainActor
private final class ProjectedCarPlayLibrary: CarPlayPlaybackBackend {
    let preferences: LibraryPreferencesCoordinator
    let catalog: PlaybackCatalog
    var queue: PlaybackQueue

    init(preferences: LibraryPreferencesCoordinator, catalog: PlaybackCatalog) {
        self.preferences = preferences
        self.catalog = catalog
        queue = PlaybackQueue(songs: catalog.library.songs)
    }

    var library: Library { preferences.project(catalog: catalog).library }
    var recentlyPlayed: [Album] { [] }
    var favoriteSongs: [Song] { [] }
    var downloadedAlbums: [Album] { [] }
    var browseMetadata: BrowseMetadataSnapshot { preferences.project(catalog: catalog).browseMetadata }
    var carPlayLibraryRevision: UUID? { preferences.revision }
}

// MARK: - Test Suite

@Suite("Library Preferences, Favorites Sync & Multi-Library Filtering")
struct LibraryPreferencesTests {
    @Test @MainActor
    func offlinePreferencesRestoreWithoutAuthorizingFavoriteWrites() async throws {
        let session = try LibraryPreferencesFixtures.makeSession()
        let scope = AccountScope(session: session)
        let store = InMemoryLibraryPreferencesStore()
        let catalog = LibraryPreferencesFixtures.makeTwoLibraryCatalog()
        let song = try #require(catalog.songsByItemID["t1"])
        let target = try #require(LibraryFavoriteTarget.song(song))
        let controller = LibraryPreferencesCoordinator(client: JellyfinClient(), store: store)
        try store.saveMembership(LibraryPreferencesFixtures.makeTwoLibraryMembership(), for: scope)
        controller.activateOfflineScope(scope)
        controller.setLibrary("lib-ost", enabled: false)
        controller.ignoreTrack(song)
        let reopened = LibraryPreferencesCoordinator(client: JellyfinClient(), store: store)
        reopened.activateOfflineScope(scope)
        #expect(reopened.activeSession == nil)
        #expect(!reopened.isLibraryEnabled("lib-ost"))
        #expect(reopened.isSongIgnored(song))
        let offline = reopened.project(catalog: catalog)
        #expect(!offline.eligibleSongIDs.contains(song.id))
        #expect(!offline.excludedLibrarySongIDs.isEmpty)
        let success = await reopened.setFavorite(true, for: target)
        #expect(!success)
        await reopened.handleSessionRestored(session, refreshLibraries: false)
        #expect(reopened.project(catalog: catalog).eligibleSongIDs == offline.eligibleSongIDs)
        await reopened.handleSignOut()
        #expect(store.loadPreferences(for: scope) == .default)
    }


    // MARK: - 1. Favorites Sync API & Optimistic Coordinator Behavior

    @Test("Favorite and unfavorite syncs songs, albums, artists, and playlists via Authorization header only")
    @MainActor
    func favoriteSyncAllEntityKinds() async throws {
        let session = try LibraryPreferencesFixtures.makeSession()
        let transport = LibraryPreferencesMockTransport { request in
            let url = try #require(request.url)
            let isFavorite = request.httpMethod == "POST"
            if url.path.hasSuffix("/pl-mix") {
                // Verify 204 No Content empty body handling as well as 200 JSON body.
                return LibraryPreferencesFixtures.jsonResponse(url: url, statusCode: 204, body: "")
            }
            return LibraryPreferencesFixtures.jsonResponse(
                url: url,
                statusCode: 200,
                body: #"{"IsFavorite": \#(isFavorite ? "true" : "false")}"#
            )
        }
        let client = JellyfinClient(transport: transport)
        let store = InMemoryLibraryPreferencesStore()
        let coordinator = LibraryPreferencesCoordinator(
            client: client, store: store, now: { Date(timeIntervalSince1970: 1_700_000_000) }
        )
        await coordinator.handleSessionActivated(session, refreshLibraries: false)

        let catalog = LibraryPreferencesFixtures.makeTwoLibraryCatalog()
        let song = try #require(catalog.songsByItemID["t2"])
        let album = try #require(catalog.library.albums.first { $0.id == "jf:alb-1" })
        let artist = try #require(catalog.browseMetadata.syncedArtist(named: "Artist A"))
        let playlist = try #require(catalog.library.playlists.first { $0.id == "pl-mix" })

        #expect(await coordinator.toggleFavorite(song, currentlyFavorite: false))
        #expect(await coordinator.toggleFavorite(album, currentlyFavorite: false))
        #expect(await coordinator.toggleFavorite(artist: artist, currentlyFavorite: false))
        #expect(await coordinator.toggleFavorite(playlist, currentlyFavorite: false))

        let projected = coordinator.project(catalog: catalog)
        let favs = BrowseEngine.favorites(in: projected.library, metadata: projected.browseMetadata)
        #expect(favs.songs.map(\.id).contains(song.id))
        #expect(favs.albums.map(\.id).contains(album.id))
        #expect(favs.artists.map(\.name).contains("Artist A"))
        #expect(favs.playlists.map(\.id).contains(playlist.id))

        let refreshStartedAt = Date(timeIntervalSince1970: 1_800_000_000)
        coordinator.reconcileWithFreshCatalog(catalog)
        coordinator.reconcileWithFreshCatalog(
            catalog,
            refreshStartedAt: .distantPast,
            refreshedTypes: Set(LibrarySyncItemType.allCases)
        )
        #expect(coordinator.isFavorite(song, metadata: catalog.browseMetadata))
        #expect(coordinator.isFavorite(album, metadata: catalog.browseMetadata))
        #expect(coordinator.isFavorite(artist: artist))
        #expect(coordinator.isFavorite(playlist, metadata: catalog.browseMetadata))

        coordinator.reconcileWithFreshCatalog(catalog, refreshStartedAt: refreshStartedAt, refreshedTypes: [.tracks])
        #expect(!coordinator.isFavorite(song, metadata: catalog.browseMetadata))
        #expect(coordinator.isFavorite(album, metadata: catalog.browseMetadata))
        #expect(coordinator.isFavorite(artist: artist))
        #expect(coordinator.isFavorite(playlist, metadata: catalog.browseMetadata))

        #expect(await coordinator.toggleFavorite(song, currentlyFavorite: true))
        #expect(await coordinator.toggleFavorite(album, currentlyFavorite: true))
        #expect(await coordinator.toggleFavorite(artist: artist, currentlyFavorite: true))
        #expect(await coordinator.toggleFavorite(playlist, currentlyFavorite: true))
        let afterUnfavorite = coordinator.project(catalog: catalog)
        let remaining = BrowseEngine.favorites(in: afterUnfavorite.library, metadata: afterUnfavorite.browseMetadata)
        #expect(!remaining.songs.contains { $0.id == song.id })
        #expect(!remaining.albums.contains { $0.id == album.id })
        #expect(!remaining.artists.contains { $0.name == artist.name })
        #expect(!remaining.playlists.contains { $0.id == playlist.id })

        let reqs = transport.requests
        let paths = ["t2", "alb-1", "art-a", "pl-mix"].map { "/jellyfin/Users/user-alice/FavoriteItems/" + $0 }
        let expectedPairs = paths.map { ("POST", $0) } + paths.map { ("DELETE", $0) }
        #expect(reqs.count == expectedPairs.count)
        for (req, expected) in zip(reqs, expectedPairs) {
            let url = try #require(req.url)
            let components = try #require(URLComponents(url: url, resolvingAgainstBaseURL: false))
            #expect(req.httpMethod == expected.0)
            #expect(components.path == expected.1)
            #expect(components.queryItems == nil)
            #expect(!url.absoluteString.contains("SECRET_TOKEN_ALPHA"))
            let auth = try #require(req.value(forHTTPHeaderField: "Authorization"))
            #expect(auth.hasPrefix("MediaBrowser "))
            #expect(auth.contains("Token=\"SECRET_TOKEN_ALPHA\""))
        }

        coordinator.reconcileWithFreshCatalog(
            catalog,
            refreshStartedAt: refreshStartedAt,
            refreshedTypes: Set(LibrarySyncItemType.allCases)
        )
        #expect(coordinator.favoritesOverlay.isEmpty)
    }

    @Test("Matching confirmations update only favorite metadata once and preserve every song sort")
    @MainActor
    func favoriteChangesPreserveBrowseOrder() async throws {
        let session = try LibraryPreferencesFixtures.makeSession()
        let transport = LibraryPreferencesMockTransport { request in
            let url = try #require(request.url)
            return LibraryPreferencesFixtures.jsonResponse(url: url, statusCode: 204, body: "")
        }
        let coordinator = LibraryPreferencesCoordinator(
            client: JellyfinClient(transport: transport), store: InMemoryLibraryPreferencesStore()
        )
        await coordinator.handleSessionActivated(session, refreshLibraries: false)
        let catalog = LibraryPreferencesFixtures.makeTwoLibraryCatalog()
        let visible = coordinator.project(catalog: catalog)
        var metadata = visible.browseMetadata
        var changes = [LibraryPreferencesSnapshot.FavoriteChange]()
        var visibilityChanges = 0
        coordinator.onChange = { snapshot in
            guard let change = snapshot.favoriteChange else {
                visibilityChanges += 1
                return
            }
            changes.append(change)
            metadata.applyFavoriteChange(change, overlay: snapshot.favoritesOverlay, baseline: catalog.browseMetadata)
        }
        let items: [(LibraryFavoriteTargetKind, String)] = [
            (.song, "t2"), (.album, "alb-1"), (.artist, "art-a"), (.playlist, "pl-mix")
        ]
        for (kind, id) in items {
            let target = try #require(LibraryFavoriteTarget(kind: kind, itemID: id))
            #expect(await coordinator.setFavorite(true, for: target))
            #expect(changes.last == .server(LibraryFavoriteKey(target: target)))
        }
        #expect(changes.count == items.count)
        #expect(visibilityChanges == 0)
        #expect(metadata.includeUnattachedArtists == visible.browseMetadata.includeUnattachedArtists)
        let expected = coordinator.project(catalog: catalog)
        #expect(BrowseEngine.favorites(in: visible.library, metadata: metadata)
                == BrowseEngine.favorites(in: expected.library, metadata: expected.browseMetadata))
        for sort in BrowseSongSort.allCases {
            let before = BrowseEngine.indexedSongs(visible.library.songs, by: sort, metadata: visible.browseMetadata)
            let after = BrowseEngine.indexedSongs(visible.library.songs, by: sort, metadata: metadata)
            #expect(before.items.map(\.id) == after.items.map(\.id))
        }
        coordinator.hideEmptyPlaylists.toggle()
        #expect(visibilityChanges == 1)
    }

    @Test("Favorite sync rolls back optimistic state on HTTP failure and never leaks credentials or URLs")
    @MainActor
    func favoriteSyncFailureRollbackAndSanitizedError() async throws {
        let session = try LibraryPreferencesFixtures.makeSession(
            baseURL: "https://private-jelly.internal.example:8443/secret-base",
            token: "SUPER_SECRET_TOKEN_999"
        )
        let transport = LibraryPreferencesMockTransport { request in
            let url = try #require(request.url)
            return LibraryPreferencesFixtures.jsonResponse(url: url, statusCode: 500, body: "Internal error")
        }
        let coordinator = LibraryPreferencesCoordinator(
            client: JellyfinClient(transport: transport),
            store: InMemoryLibraryPreferencesStore()
        )
        await coordinator.handleSessionActivated(session, refreshLibraries: false)

        let catalog = LibraryPreferencesFixtures.makeTwoLibraryCatalog()
        let song = try #require(catalog.songsByItemID["t2"])
        #expect(!coordinator.isFavorite(song, metadata: catalog.browseMetadata))

        var metadata = catalog.browseMetadata
        var states: [Bool] = []
        coordinator.onChange = { snapshot in
            guard let change = snapshot.favoriteChange else {
                Issue.record("Favorite rollback invalidated visibility")
                return
            }
            metadata.applyFavoriteChange(change, overlay: snapshot.favoritesOverlay, baseline: catalog.browseMetadata)
            states.append(metadata.isFavoriteSong(song))
        }
        let succeeded = await coordinator.toggleFavorite(song, currentlyFavorite: false)
        #expect(states == [true, false])
        #expect(!succeeded)
        #expect(!coordinator.isFavorite(song, metadata: catalog.browseMetadata))
        #expect(coordinator.favoritesOverlay.songFavoritesByItemID["t2"] == nil)
        #expect(coordinator.pendingFavoriteKeys.isEmpty)

        let errorText = try #require(coordinator.lastErrorMessage)
        #expect(errorText.contains("500"))
        #expect(!errorText.contains("private-jelly.internal.example"))
        #expect(!errorText.contains("secret-base"))
        #expect(!errorText.contains("SUPER_SECRET_TOKEN_999"))
    }

    @Test("A pending favorite cannot be overtaken by a second write for the same item")
    @MainActor
    func favoriteWriteStaysPendingUntilTheServerResponds() async throws {
        let session = try LibraryPreferencesFixtures.makeSession()
        let firstGate = AsyncGate()
        let transport = LibraryPreferencesMockTransport { request in
            let url = try #require(request.url)
            if request.httpMethod == "POST" {
                await firstGate.arriveAndWait()
                return LibraryPreferencesFixtures.jsonResponse(url: url, body: #"{"IsFavorite":true}"#)
            }
            return LibraryPreferencesFixtures.jsonResponse(url: url, statusCode: 500)
        }
        let coordinator = LibraryPreferencesCoordinator(
            client: JellyfinClient(transport: transport),
            store: InMemoryLibraryPreferencesStore()
        )
        await coordinator.handleSessionActivated(session, refreshLibraries: false)

        let target = try #require(LibraryFavoriteTarget.song(itemID: "t2"))
        let firstTask = Task { await coordinator.setFavorite(true, for: target) }
        await firstGate.waitUntilArrived()
        #expect(coordinator.isPendingFavorite(target))
        #expect(coordinator.favoritesOverlay.songFavoritesByItemID["t2"] == true)
        #expect(await coordinator.setFavorite(false, for: target) == false)
        #expect(transport.requests.count == 1)

        await firstGate.release()
        #expect(await firstTask.value)
        #expect(await coordinator.setFavorite(false, for: target) == false)
        #expect(transport.requests.count == 2)
        #expect(coordinator.favoritesOverlay.songFavoritesByItemID["t2"] == true)
        #expect(coordinator.lastErrorMessage == LibraryPreferencesError.httpStatus(500).errorDescription)
        #expect(coordinator.pendingFavoriteKeys.isEmpty)
    }

    @Test("Favorite writes return the acknowledged state for all item kinds", arguments: LibraryFavoriteTargetKind.allCases)
    @MainActor
    func favoriteUsesServerConfirmedValue(kind: LibraryFavoriteTargetKind) async throws {
        let session = try LibraryPreferencesFixtures.makeSession()
        let target = try #require(LibraryFavoriteTarget(kind: kind, itemID: "item"))
        let coordinator = LibraryPreferencesCoordinator(client: JellyfinClient(transport: LibraryPreferencesMockTransport { request in
            let url = try #require(request.url)
            if request.httpMethod == "POST" {
                return LibraryPreferencesFixtures.jsonResponse(url: url, body: #"{"IsFavorite":false}"#)
            }
            return LibraryPreferencesFixtures.jsonResponse(url: url, statusCode: 503)
        }), store: InMemoryLibraryPreferencesStore())
        await coordinator.handleSessionActivated(session, refreshLibraries: false)

        let key = LibraryFavoriteKey(target: target)
        var notifications: [Bool?] = []
        coordinator.onChange = { snapshot in
            #expect(snapshot.favoriteChange == .server(key))
            notifications.append(snapshot.favoritesOverlay.overrideValue(for: key))
        }
        let result = try #require(await coordinator.setFavoriteAndConfirm(true, for: target))
        #expect(notifications == [true, false])
        #expect(!result.isFavorite)
        #expect(result.target == target)
        #expect(await coordinator.setFavoriteAndConfirm(false, for: target) == nil)
        #expect(coordinator.favoritesOverlay.overrideValue(for: LibraryFavoriteKey(target: target)) == false)
        #expect(coordinator.lastErrorMessage == LibraryPreferencesError.httpStatus(503).errorDescription)
    }

    @Test("Favorite API rejects unsafe item identifiers and blocks cross-origin 3xx redirects")
    func favoriteAPISecurityValidation() async throws {
        let session = try LibraryPreferencesFixtures.makeSession()
        let transport = LibraryPreferencesMockTransport { request in
            let url = try #require(request.url)
            return LibraryPreferencesFixtures.jsonResponse(
                url: url,
                statusCode: 302,
                headers: ["Location": "https://evil.attacker.invalid/steal"]
            )
        }
        let client = JellyfinClient(transport: transport)

        await #expect(throws: LibraryPreferencesError.invalidItemIdentifier) {
            _ = try await client.setFavorite(session: session, itemID: "../admin", isFavorite: true)
        }
        #expect(transport.requests.isEmpty)

        await #expect(throws: LibraryPreferencesError.crossOriginRedirectBlocked) {
            _ = try await client.setFavorite(session: session, itemID: "valid-item", isFavorite: true)
        }
    }

    @Test("Non-Jellyfin local song favorite toggles locally without server calls")
    @MainActor
    func localSongFavoriteToggle() async {
        let transport = LibraryPreferencesMockTransport { request in
            Issue.record("No HTTP request should be sent for local fixture tracks")
            return LibraryPreferencesFixtures.jsonResponse(url: request.url!, statusCode: 500)
        }
        let coordinator = LibraryPreferencesCoordinator(
            client: JellyfinClient(transport: transport),
            store: InMemoryLibraryPreferencesStore()
        )
        let localSong = PlaybackCatalog.fixtureAlbum.songs[0]
        #expect(await coordinator.toggleFavorite(localSong, currentlyFavorite: false))
        #expect(coordinator.isFavorite(localSong, metadata: .empty))
        #expect(transport.requests.isEmpty)
    }

    // MARK: - 2. Two Libraries Discovery, Paginated Membership & Filtering

    @Test("Discovers two Jellyfin music libraries, ignores non-music views, and paginates membership safely")
    @MainActor
    func twoLibrariesPaginatedMembershipAndToggling() async throws {
        let session = try LibraryPreferencesFixtures.makeSession()
        let transport = LibraryPreferencesMockTransport { request in
            let url = try #require(request.url)
            let components = try #require(URLComponents(url: url, resolvingAgainstBaseURL: false))
            let query = Dictionary(uniqueKeysWithValues: (components.queryItems ?? []).map { ($0.name, $0.value ?? "") })

            if components.path == "/jellyfin/Users/user-alice/Views" {
                let json = """
                {
                  "Items": [
                    { "Id": "lib-movies", "Name": "Movies", "CollectionType": "movies", "ChildCount": 50 },
                    { "Id": "lib-main", "Name": "Main Music", "CollectionType": "music", "ChildCount": 2 },
                    { "Id": "lib-ost", "Name": "Soundtracks", "CollectionType": "MUSIC", "ChildCount": 1 },
                    { "Id": "lib-playlists", "Name": "Playlists", "CollectionType": "playlists", "ChildCount": 3 }
                  ]
                }
                """
                return LibraryPreferencesFixtures.jsonResponse(url: url, body: json)
            }

            if components.path == "/jellyfin/Users/user-alice/Items" {
                let parentID = query["ParentId"]
                let start = Int(query["StartIndex"] ?? "0") ?? 0
                #expect(query["EnableImages"] == "false")
                #expect(query["EnableUserData"] == "false")
                #expect(query["IncludeItemTypes"] == "Audio")
                #expect(query["Recursive"] == "true")

                if parentID == "lib-main" {
                    // Paginate 3 tracks across 2 pages (pageSize = 2).
                    if start == 0 {
                        return LibraryPreferencesFixtures.jsonResponse(
                            url: url,
                            body: #"{"Items":[{"Id":"t1"},{"Id":"t2"}],"StartIndex":0,"TotalRecordCount":3}"#
                        )
                    } else if start == 2 {
                        return LibraryPreferencesFixtures.jsonResponse(
                            url: url,
                            body: #"{"Items":[{"Id":"t5"}],"StartIndex":2,"TotalRecordCount":3}"#
                        )
                    }
                } else if parentID == "lib-ost" {
                    if start == 0 {
                        return LibraryPreferencesFixtures.jsonResponse(
                            url: url,
                            body: #"{"Items":[{"Id":"t3"},{"Id":"t4"}],"StartIndex":0,"TotalRecordCount":2}"#
                        )
                    }
                }
            }

            return LibraryPreferencesFixtures.jsonResponse(url: url, statusCode: 404)
        }

        let store = InMemoryLibraryPreferencesStore()
        let coordinator = LibraryPreferencesCoordinator(
            client: JellyfinClient(transport: transport),
            store: store,
            membershipPageSize: 2
        )

        await coordinator.handleSessionActivated(session, refreshLibraries: true)

        #expect(coordinator.libraries.map(\.id) == ["lib-main", "lib-ost"])
        #expect(coordinator.membership.trackCount(for: "lib-main") == 3)
        #expect(coordinator.membership.trackCount(for: "lib-ost") == 2)
        #expect(coordinator.lastLibraryRefreshError == nil)

        let revision = coordinator.revision
        #expect(await coordinator.refreshMusicLibraries())
        #expect(coordinator.revision == revision)

        // Disable Soundtracks ("lib-ost") and verify projection across Browse, Home, Instant Mix & CarPlay.
        let catalog = LibraryPreferencesFixtures.makeTwoLibraryCatalog()
        coordinator.setLibrary("lib-ost", enabled: false)

        let projection = coordinator.project(catalog: catalog)
        #expect(projection.excludedLibrarySongIDs == ["jf:t3", "jf:t4"])
        #expect(projection.eligibleSongIDs == ["jf:t1", "jf:t2", "jf:t5"])
        #expect(projection.library.albums.map(\.id) == ["jf:alb-1", "jf:alb-3"])
        #expect(projection.albumCollections.map(\.id) == ["col-all"])
        #expect(projection.albumCollections[0].albums.map(\.id) == ["jf:alb-1"])

        // Mixed playlist removes t3 while preserving exact order and both duplicates of t1.
        let mixedPlaylist = try #require(projection.library.playlists.first { $0.id == "pl-mix" })
        #expect(mixedPlaylist.songs.map(\.id) == ["jf:t1", "jf:t1"])

        // Home Quick Shuffle and Instant Mix both exclude Soundtracks tracks.
        let home = HomeFeedBuilder.build(
            from: HomeFeedInput(
                library: catalog.library,
                eligibleSongIDs: projection.eligibleSongIDs,
                syncedTracksByItemID: catalog.syncedTracksByItemID,
                syncedAlbums: Array(catalog.browseMetadata.syncedAlbumsByID.values),
                syncedArtists: Array(catalog.browseMetadata.syncedArtistsByKey.values),
                syncedPlaylists: Array(catalog.browseMetadata.syncedPlaylistsByID.values),
                favoriteSongIDs: projection.allFavoriteSongIDs
            )
        )
        #expect(Set(home.quickShuffleAll.songs.map(\.id)) == ["jf:t1", "jf:t2", "jf:t5"])
        #expect(home.quickShuffleFavorites.songs.map(\.id) == ["jf:t1"])

        let mix = InstantMixResolver.resolve(
            response: InstantMixResponse(seed: .song(id: "t1", title: "Dawn"), itemIDs: ["t1", "t3", "t2", "t4"]),
            songsByItemID: catalog.songsByItemID,
            eligibleSongIDs: projection.eligibleSongIDs
        )
        #expect(mix.songs.map(\.id) == ["jf:t1", "jf:t2"])
        #expect(mix.filteredOutCount == 2)

        // Re-enable Soundtracks and confirm everything returns.
        coordinator.setLibrary("lib-ost", enabled: true)
        let restored = coordinator.project(catalog: catalog)
        #expect(restored.excludedLibrarySongIDs.isEmpty)
        #expect(restored.eligibleSongIDs.count == 5)
    }

    @Test("Shared track present in both an enabled library and a disabled library stays visible")
    func overlappingLibrariesEnabledWins() {
        let membership = LibraryMembershipSnapshot(
            libraries: [
                JellyfinMusicLibrary(id: "lib-a", name: "Library A"),
                JellyfinMusicLibrary(id: "lib-b", name: "Library B")
            ],
            trackIDsByLibraryID: [
                "lib-a": ["t1", "t-shared"],
                "lib-b": ["t2", "t-shared"]
            ]
        )
        let excluded = membership.excludedItemIDs(disabledLibraryIDs: ["lib-b"])
        #expect(excluded == ["t2"])

        let excludedBoth = membership.excludedItemIDs(disabledLibraryIDs: ["lib-a", "lib-b"])
        #expect(excludedBoth == ["t1", "t2", "t-shared"])
    }

    @Test("A sync during a membership scan requests fresh data before returning")
    @MainActor
    func overlappingMembershipRefresh() async throws {
        let session = try LibraryPreferencesFixtures.makeSession()
        let gate = AsyncGate()
        let transport = LibraryPreferencesMockTransport { request in
            let url = try #require(request.url)
            await gate.arriveAndWait()
            return LibraryPreferencesFixtures.jsonResponse(url: url, body: #"{"Items":[]}"#)
        }
        let coordinator = LibraryPreferencesCoordinator(
            client: JellyfinClient(transport: transport), store: InMemoryLibraryPreferencesStore()
        )
        await coordinator.handleSessionActivated(session, refreshLibraries: false)
        let first = Task { await coordinator.refreshMusicLibraries() }
        await gate.waitUntilArrived()
        Task { await gate.release() }
        #expect(await coordinator.refreshMusicLibraries())
        #expect(await first.value)
        #expect(transport.requests.count == 2)
    }

    @Test("A canceled membership response leaves its replacement refresh active")
    @MainActor
    func canceledMembershipRefreshCannotReplaceItsSuccessor() async throws {
        let session = try LibraryPreferencesFixtures.makeSession()
        let alternate = try LibraryPreferencesFixtures.makeSession(baseURL: "https://alternate.example.test")
        let oldRequest = AsyncGate()
        let newRequest = AsyncGate()
        let transport = LibraryPreferencesMockTransport { request in
            let url = try #require(request.url)
            if url.host == "alternate.example.test" {
                await newRequest.arriveAndWait()
            } else {
                await oldRequest.arriveAndWait()
            }
            return LibraryPreferencesFixtures.jsonResponse(url: url, body: #"{"Items":[]}"#)
        }
        let coordinator = LibraryPreferencesCoordinator(
            client: JellyfinClient(transport: transport),
            store: InMemoryLibraryPreferencesStore()
        )
        await coordinator.handleSessionActivated(session, refreshLibraries: false)
        let abandoned = Task { await coordinator.refreshMusicLibraries() }
        await oldRequest.waitUntilArrived()
        coordinator.cancelLibraryRefresh()
        coordinator.updateSessionAddress(alternate)
        let replacement = Task { await coordinator.refreshMusicLibraries() }
        await newRequest.waitUntilArrived()

        await oldRequest.release()
        #expect(await abandoned.value == false)
        #expect(coordinator.isLoadingLibraries)
        #expect(coordinator.lastLibraryRefreshError == nil)

        await newRequest.release()
        #expect(await replacement.value)
        #expect(!coordinator.isLoadingLibraries)
        #expect(transport.requests.count == 2)
    }

    @Test("Home and an open CarPlay Shuffle All action use the same current exclusions")
    @MainActor
    func homeAndCarPlayShareExclusionsAndRestoration() async throws {
        let session = try LibraryPreferencesFixtures.makeSession()
        let store = InMemoryLibraryPreferencesStore()
        let scope = AccountScope(session: session)
        try store.saveMembership(LibraryPreferencesFixtures.makeTwoLibraryMembership(), for: scope)
        let coordinator = LibraryPreferencesCoordinator(client: JellyfinClient(), store: store)
        coordinator.activateOfflineScope(scope)
        let catalog = LibraryPreferencesFixtures.makeTwoLibraryCatalog()
        let phone = ProjectedCarPlayLibrary(preferences: coordinator, catalog: catalog)
        let carPlay = CarPlayController(backend: phone, limits: .standard)
        let homePage = carPlay.page(for: .tab(.home))
        let shuffleAll = try #require(homePage.sections.first?.rows.first?.action)
        let ignored = try #require(catalog.songsByItemID["t1"])

        for expected: Set<Song.ID> in [["jf:t2", "jf:t5"], ["jf:t1", "jf:t2", "jf:t3", "jf:t4", "jf:t5"]] {
            if expected.contains(ignored.id) {
                #expect(coordinator.restoreTrack(ignored.id))
                coordinator.setLibrary("lib-ost", enabled: true)
            } else {
                coordinator.setLibrary("lib-ost", enabled: false)
                coordinator.ignoreTrack(ignored)
            }
            let projection = coordinator.project(catalog: catalog)
            let home = HomeFeedBuilder.build(from: HomeFeedInput(
                library: catalog.library,
                eligibleSongIDs: projection.eligibleSongIDs
            ))
            #expect(Set(home.quickShuffleAll.songs.map(\.id)) == expected)
            carPlay.perform(shuffleAll)
            #expect(Set(phone.queue.entries.map(\.song.id)) == expected)
        }
    }

    @Test("Paginated membership failures preserve previous cached membership without data loss")
    @MainActor
    func paginatedMembershipFailuresPreserveCachedSnapshot() async throws {
        let session = try LibraryPreferencesFixtures.makeSession()
        let scope = AccountScope(session: session)
        let store = InMemoryLibraryPreferencesStore()
        let existingMembership = LibraryPreferencesFixtures.makeTwoLibraryMembership()
        try store.saveMembership(existingMembership, for: scope)

        // Failure mode A: TotalRecordCount changes mid-pagination on lib-main.
        let inconsistentTransport = LibraryPreferencesMockTransport { request in
            let url = try #require(request.url)
            let components = try #require(URLComponents(url: url, resolvingAgainstBaseURL: false))
            let query = Dictionary(uniqueKeysWithValues: (components.queryItems ?? []).map { ($0.name, $0.value ?? "") })
            if components.path.hasSuffix("/Views") {
                return LibraryPreferencesFixtures.jsonResponse(
                    url: url,
                    body: #"{"Items":[{"Id":"lib-main","Name":"Main Music","CollectionType":"music"}]}"#
                )
            }
            if query["StartIndex"] == "0" {
                return LibraryPreferencesFixtures.jsonResponse(
                    url: url,
                    body: #"{"Items":[{"Id":"t1"}],"StartIndex":0,"TotalRecordCount":3}"#
                )
            }
            return LibraryPreferencesFixtures.jsonResponse(
                url: url,
                body: #"{"Items":[{"Id":"t2"}],"StartIndex":1,"TotalRecordCount":4}"#
            )
        }

        let coordinatorA = LibraryPreferencesCoordinator(
            client: JellyfinClient(transport: inconsistentTransport),
            store: store,
            membershipPageSize: 1
        )
        await coordinatorA.handleSessionActivated(session, refreshLibraries: true)
        #expect(inconsistentTransport.requests.filter { $0.url?.path.hasSuffix("/Views") == true }.count == 2)
        #expect(coordinatorA.membership == existingMembership)
        #expect(coordinatorA.lastLibraryRefreshError == LibraryPreferencesError.inconsistentPagination.errorDescription)

        // Failure mode B: HTTP 500 on second library preserves both libraries in store and memory.
        let partialHTTPFailureTransport = LibraryPreferencesMockTransport { request in
            let url = try #require(request.url)
            let components = try #require(URLComponents(url: url, resolvingAgainstBaseURL: false))
            let query = Dictionary(uniqueKeysWithValues: (components.queryItems ?? []).map { ($0.name, $0.value ?? "") })
            if components.path.hasSuffix("/Views") {
                return LibraryPreferencesFixtures.jsonResponse(
                    url: url,
                    body: #"{"Items":[{"Id":"lib-main","Name":"Main Music","CollectionType":"music"},{"Id":"lib-ost","Name":"Soundtracks","CollectionType":"music"}]}"#
                )
            }
            if query["ParentId"] == "lib-main" {
                return LibraryPreferencesFixtures.jsonResponse(
                    url: url,
                    body: #"{"Items":[{"Id":"t1"}],"StartIndex":0,"TotalRecordCount":1}"#
                )
            }
            return LibraryPreferencesFixtures.jsonResponse(url: url, statusCode: 500, body: "Server failed")
        }

        let coordinatorB = LibraryPreferencesCoordinator(
            client: JellyfinClient(transport: partialHTTPFailureTransport),
            store: store,
            membershipPageSize: 10
        )
        await coordinatorB.handleSessionActivated(session, refreshLibraries: true)
        #expect(coordinatorB.membership == existingMembership)
        #expect(store.loadMembership(for: scope) == existingMembership)
        #expect(coordinatorB.lastLibraryRefreshError == LibraryPreferencesError.httpStatus(500).errorDescription)

        // Failure mode C: Premature empty page and duplicate ID across pages are rejected cleanly.
        let prematureEmptyClient = JellyfinClient(transport: LibraryPreferencesMockTransport { req in
            LibraryPreferencesFixtures.jsonResponse(
                url: req.url!,
                body: #"{"Items":[],"StartIndex":0,"TotalRecordCount":2}"#
            )
        })
        await #expect(throws: LibraryPreferencesError.inconsistentPagination) {
            _ = try await prematureEmptyClient.fetchMusicLibraryTrackIDs(session: session, libraryID: "lib-main", pageSize: 2)
        }

        let duplicateIDClient = JellyfinClient(transport: LibraryPreferencesMockTransport { req in
            let components = URLComponents(url: req.url!, resolvingAgainstBaseURL: false)!
            let start = components.queryItems?.first(where: { $0.name == "StartIndex" })?.value ?? "0"
            if start == "0" {
                return LibraryPreferencesFixtures.jsonResponse(
                    url: req.url!,
                    body: #"{"Items":[{"Id":"t1"}],"StartIndex":0,"TotalRecordCount":2}"#
                )
            }
            return LibraryPreferencesFixtures.jsonResponse(
                url: req.url!,
                body: #"{"Items":[{"Id":"t1"}],"StartIndex":1,"TotalRecordCount":2}"#
            )
        })
        await #expect(throws: LibraryPreferencesError.inconsistentPagination) {
            _ = try await duplicateIDClient.fetchMusicLibraryTrackIDs(session: session, libraryID: "lib-main", pageSize: 1)
        }
    }

    // MARK: - 3. Hide Empty Playlists, Hide Artists Without Albums & Ignore / Restore Tracks

    @Test("Hides empty playlists (including playlists emptied by exclusions) and artists without albums")
    func hideEmptyPlaylistsAndArtistsWithoutAlbums() {
        let catalog = LibraryPreferencesFixtures.makeTwoLibraryCatalog()
        let membership = LibraryPreferencesFixtures.makeTwoLibraryMembership()

        // Default: empty playlists and artists without albums remain visible.
        let defaultFilter = LibraryVisibilityFilter(
            preferences: LibraryPreferences(
                hideEmptyPlaylists: false,
                hideArtistsWithoutAlbums: false,
                disabledLibraryIDs: ["lib-ost"]
            ),
            membership: membership
        )
        let defaultProjection = defaultFilter.project(catalog: catalog)
        #expect(defaultProjection.library.playlists.map(\.id) == ["pl-mix", "pl-ost-only", "pl-empty"])
        #expect(defaultProjection.library.playlists.first(where: { $0.id == "pl-ost-only" })?.songs.isEmpty == true)

        let defaultNames = Set(BrowseEngine.artists(
            in: defaultProjection.library, metadata: defaultProjection.browseMetadata
        ).map(\.name))
        #expect(defaultNames == ["Artist A", "Various Artists", "Guest Artist", "Orphan Artist"])

        // Enable both hide toggles.
        let strictFilter = LibraryVisibilityFilter(
            preferences: LibraryPreferences(
                hideEmptyPlaylists: true,
                hideArtistsWithoutAlbums: true,
                disabledLibraryIDs: ["lib-ost"]
            ),
            membership: membership
        )
        let strictProjection = strictFilter.project(catalog: catalog)
        // Both pl-empty (server-empty) and pl-ost-only (emptied by disabling lib-ost) are hidden!
        #expect(strictProjection.library.playlists.map(\.id) == ["pl-mix"])

        let strictNames = Set(BrowseEngine.artists(
            in: strictProjection.library, metadata: strictProjection.browseMetadata
        ).map(\.name))
        #expect(strictNames == ["Artist A", "Various Artists"])
    }

    @Test("Ignoring and restoring tracks updates visibility, duplicate playlists, and preserves favorites")
    @MainActor
    func ignoreAndRestoreTracks() async throws {
        let session = try LibraryPreferencesFixtures.makeSession()
        let store = InMemoryLibraryPreferencesStore()
        let coordinator = LibraryPreferencesCoordinator(
            client: JellyfinClient(transport: LibraryPreferencesMockTransport { req in
                LibraryPreferencesFixtures.jsonResponse(url: req.url!, statusCode: 200)
            }),
            store: store
        )
        await coordinator.handleSessionActivated(session, refreshLibraries: false)

        let catalog = LibraryPreferencesFixtures.makeTwoLibraryCatalog()
        let t1 = try #require(catalog.songsByItemID["t1"]) // favorite track, appears twice in pl-mix
        let t3 = try #require(catalog.songsByItemID["t3"])

        coordinator.ignoreTrack(t1)
        #expect(coordinator.isSongIgnored(t1))
        #expect(coordinator.ignoredTracks.count == 1)
        #expect(coordinator.ignoredTracks[0].title == "Dawn")

        let afterIgnore = coordinator.project(catalog: catalog)
        #expect(afterIgnore.ignoredSongIDs == ["jf:t1"])
        #expect(!afterIgnore.eligibleSongIDs.contains("jf:t1"))
        // Favorites projection omits ignored track while allFavoriteSongIDs retains it for restore.
        #expect(!afterIgnore.favoriteSongIDs.contains("jf:t1"))
        #expect(afterIgnore.allFavoriteSongIDs.contains("jf:t1"))
        // Both duplicate occurrences of t1 in pl-mix are removed; t3 remains.
        let mixedAfterIgnore = try #require(afterIgnore.library.playlists.first { $0.id == "pl-mix" })
        #expect(mixedAfterIgnore.songs.map(\.id) == ["jf:t3"])

        // Ignore a second track, then restore t1 individually.
        coordinator.ignoreTrack(t3)
        #expect(coordinator.ignoredTracks.count == 2)
        #expect(coordinator.restoreTrack(t1.id))
        #expect(!coordinator.isSongIgnored(t1))
        #expect(coordinator.isSongIgnored(t3))

        let afterRestoreOne = coordinator.project(catalog: catalog)
        #expect(afterRestoreOne.eligibleSongIDs.contains("jf:t1"))
        #expect(afterRestoreOne.favoriteSongIDs.contains("jf:t1"))
        let mixedAfterRestoreOne = try #require(afterRestoreOne.library.playlists.first { $0.id == "pl-mix" })
        #expect(mixedAfterRestoreOne.songs.map(\.id) == ["jf:t1", "jf:t1"])

        // Restore all remaining ignored tracks.
        #expect(coordinator.restoreAllIgnoredTracks() == 1)
        #expect(coordinator.ignoredTracks.isEmpty)
        #expect(coordinator.project(catalog: catalog).eligibleSongIDs.count == 5)
    }

    // MARK: - 4. Persistence, Account Isolation, Alternate Hostnames & Stale Callbacks

    @Test("Unreadable preferences and membership survive edits and refreshes")
    @MainActor
    func unreadablePreferencesArePreserved() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let scope = AccountScope(serverID: "server", userID: "user")
        let folder = root.appendingPathComponent(scope.storageKey)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let preferencesURL = folder.appendingPathComponent("preferences.json")
        let membershipURL = folder.appendingPathComponent("membership.json")
        let bytes = Data("invalid".utf8)
        try bytes.write(to: preferencesURL)
        try bytes.write(to: membershipURL)
        let backing = InMemoryAccountKeyValueStore()
        let prefix = AccountKeyValueLibraryPreferencesStore.keyNamespacePrefix + scope.storageKey + "."
        backing.set(bytes, forKey: prefix + "preferences")
        backing.set(bytes, forKey: prefix + "membership")

        let stores: [any LibraryPreferencesStoring] = [
            FileLibraryPreferencesStore(rootDirectory: root),
            AccountKeyValueLibraryPreferencesStore(keyValueStore: backing)
        ]
        for store in stores {
            let coordinator = LibraryPreferencesCoordinator(client: JellyfinClient(), store: store)
            coordinator.activateOfflineScope(scope)
            #expect(coordinator.lastErrorMessage != nil)
            coordinator.hideEmptyPlaylists.toggle()
            #expect(throws: LibraryPreferencesError.persistenceFailed) {
                try store.saveMembership(.empty, for: scope)
            }
        }
        #expect(try Data(contentsOf: preferencesURL) == bytes)
        #expect(try Data(contentsOf: membershipURL) == bytes)
        #expect(backing.data(forKey: prefix + "preferences") == bytes)
        #expect(backing.data(forKey: prefix + "membership") == bytes)
    }

    @Test("Legacy settings migrate on save and future versions remain untouched until reloaded")
    func preferencesSchemaCompatibility() throws {
        let scope = AccountScope(serverID: "server", userID: "user")
        let prefix = AccountKeyValueLibraryPreferencesStore.keyNamespacePrefix + scope.storageKey + "."
        let backing = InMemoryAccountKeyValueStore()
        let store = AccountKeyValueLibraryPreferencesStore(keyValueStore: backing)
        let preferences = LibraryPreferences(disabledLibraryIDs: ["disabled"])
        let membership = LibraryPreferencesFixtures.makeTwoLibraryMembership()
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        backing.set(try encoder.encode(preferences), forKey: prefix + "preferences")
        backing.set(try encoder.encode(membership), forKey: prefix + "membership")
        #expect(try store.loadPreferences(for: scope) == preferences)
        #expect(try store.loadMembership(for: scope) == membership)

        try store.savePreferences(preferences, for: scope)
        let current = try #require(backing.data(forKey: prefix + "preferences"))
        var document = try #require(JSONSerialization.jsonObject(with: current) as? [String: Any])
        #expect(document["schemaVersion"] as? Int == 1)
        document["schemaVersion"] = 2
        let future = try JSONSerialization.data(withJSONObject: document)
        backing.set(future, forKey: prefix + "preferences")
        #expect(throws: (any Error).self) { try store.loadPreferences(for: scope) }
        #expect(throws: LibraryPreferencesError.persistenceFailed) {
            try store.savePreferences(.default, for: scope)
        }
        try store.saveMembership(.empty, for: scope)
        #expect(backing.data(forKey: prefix + "preferences") == future)

        // If a file becomes readable again, edits based on defaults must still wait for a reload.
        backing.set(current, forKey: prefix + "preferences")
        #expect(throws: LibraryPreferencesError.persistenceFailed) {
            try store.savePreferences(.default, for: scope)
        }
        #expect(try store.loadPreferences(for: scope) == preferences)
        try store.savePreferences(.default, for: scope)
    }

    @Test("FileLibraryPreferencesStore persists device-only per-account settings without leaking raw IDs")
    func fileStorePersistenceAndDeviceOnlyExclusion() throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("toccata-libprefs-test-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let store = FileLibraryPreferencesStore(rootDirectory: tempDir)
        let scopeA = AccountScope(serverID: "srv-secret-host-id", userID: "alice-private-id")
        let scopeB = AccountScope(serverID: "srv-secret-host-id", userID: "bob-private-id")

        var prefsA = LibraryPreferences(
            hideEmptyPlaylists: true,
            hideArtistsWithoutAlbums: true,
            disabledLibraryIDs: ["lib-ost"]
        )
        prefsA.ignore(IgnoredTrackRecord(
            songID: "jf:t1",
            jellyfinItemID: "t1",
            title: "Dawn",
            artist: "Artist A",
            albumTitle: "Horizon",
            ignoredAt: Date(timeIntervalSince1970: 1_700_000_000)
        ))
        let membershipA = LibraryPreferencesFixtures.makeTwoLibraryMembership()

        try store.savePreferences(prefsA, for: scopeA)
        try store.saveMembership(membershipA, for: scopeA)

        // Reload from fresh store instance (simulated app relaunch).
        let reloadedStore = FileLibraryPreferencesStore(rootDirectory: tempDir)
        #expect(try reloadedStore.loadPreferences(for: scopeA) == prefsA)
        #expect(try reloadedStore.loadMembership(for: scopeA) == membershipA)
        #expect(try reloadedStore.loadPreferences(for: scopeB) == .default)
        #expect(try reloadedStore.loadMembership(for: scopeB) == .empty)

        // Verify directory names use hashed storageKey (not raw IDs) and are excluded from backup.
        let contents = try FileManager.default.contentsOfDirectory(atPath: tempDir.path)
        #expect(contents == [scopeA.storageKey])
        #expect(!contents.contains { $0.contains("alice-private-id") || $0.contains("srv-secret-host-id") })
        let scopeDir = tempDir.appendingPathComponent(scopeA.storageKey, isDirectory: true)
        let values = try scopeDir.resourceValues(forKeys: [.isExcludedFromBackupKey])
        #expect(values.isExcludedFromBackup == true)

        // AccountKeyValueLibraryPreferencesStore isolates scopes cleanly as well.
        let kvBacking = InMemoryAccountKeyValueStore()
        let kvStore = AccountKeyValueLibraryPreferencesStore(keyValueStore: kvBacking)
        try kvStore.savePreferences(prefsA, for: scopeA)
        try kvStore.saveMembership(membershipA, for: scopeA)
        #expect(try kvStore.loadPreferences(for: scopeA) == prefsA)
        #expect(try kvStore.loadPreferences(for: scopeB) == .default)
        let allKVKeys = kvBacking.allKeys(withPrefix: AccountKeyValueLibraryPreferencesStore.keyNamespacePrefix)
        #expect(allKVKeys.allSatisfy { !$0.contains("alice-private-id") && !$0.contains("srv-secret-host-id") })
    }

    @Test("Account switch, alternate address switch, and sign-out maintain strict isolation")
    @MainActor
    func accountSwitchAlternateAddressAndSignOutIsolation() async throws {
        let sessionA1 = try LibraryPreferencesFixtures.makeSession(
            baseURL: "https://remote.example.test/jellyfin",
            serverID: "srv-1",
            userID: "user-alice",
            token: "TOKEN_A"
        )
        let sessionA2AltAddress = try LibraryPreferencesFixtures.makeSession(
            baseURL: "http://192.168.1.50:8096",
            serverID: "srv-1",
            userID: "user-alice",
            token: "TOKEN_A"
        )
        let sessionB = try LibraryPreferencesFixtures.makeSession(
            baseURL: "https://remote.example.test/jellyfin",
            serverID: "srv-1",
            userID: "user-bob",
            token: "TOKEN_B"
        )

        let store = InMemoryLibraryPreferencesStore()
        let coordinator = LibraryPreferencesCoordinator(
            client: JellyfinClient(transport: LibraryPreferencesMockTransport { req in
                LibraryPreferencesFixtures.jsonResponse(url: req.url!, statusCode: 200)
            }),
            store: store
        )

        // Configure Account A.
        await coordinator.handleSessionActivated(sessionA1, refreshLibraries: false)
        coordinator.hideEmptyPlaylists = true
        coordinator.hideArtistsWithoutAlbums = true
        coordinator.setLibrary("lib-ost", enabled: false)
        let catalog = LibraryPreferencesFixtures.makeTwoLibraryCatalog()
        coordinator.ignoreTrack(try #require(catalog.songsByItemID["t1"]))

        // Alternate address switch for Account A preserves all preferences.
        coordinator.updateSessionAddress(sessionA2AltAddress)
        #expect(coordinator.activeSession?.serverAddress == sessionA2AltAddress.serverAddress)
        #expect(coordinator.hideEmptyPlaylists)
        #expect(coordinator.disabledLibraryIDs == ["lib-ost"])
        #expect(coordinator.ignoredSongIDs == ["jf:t1"])

        // Switch to Account B: zero leak from Account A.
        await coordinator.handleSessionActivated(sessionB, refreshLibraries: false)
        #expect(!coordinator.hideEmptyPlaylists)
        #expect(!coordinator.hideArtistsWithoutAlbums)
        #expect(coordinator.disabledLibraryIDs.isEmpty)
        #expect(coordinator.ignoredTracks.isEmpty)
        coordinator.setLibrary("lib-bob-only", enabled: false)

        // Switch back to Account A: Account A's preferences are restored.
        await coordinator.handleSessionActivated(sessionA1, refreshLibraries: false)
        #expect(coordinator.hideEmptyPlaylists)
        #expect(coordinator.disabledLibraryIDs == ["lib-ost"])
        #expect(coordinator.ignoredSongIDs == ["jf:t1"])

        // Sign out Account A with clearPersistedData: true -> Account A purged, Account B untouched!
        await coordinator.handleSignOut(clearPersistedData: true)
        #expect(!coordinator.hasActiveSession)
        #expect(coordinator.preferences == .default)
        #expect(coordinator.membership == .empty)
        #expect(store.loadPreferences(for: AccountScope(session: sessionA1)) == .default)
        #expect(store.loadPreferences(for: AccountScope(session: sessionB)).disabledLibraryIDs == ["lib-bob-only"])
    }

    @Test("Stale library refresh and favorite callbacks from previous session are dropped on switch and sign-out")
    @MainActor
    func staleCallbacksDroppedOnAccountSwitchAndSignOut() async throws {
        let sessionA = try LibraryPreferencesFixtures.makeSession(userID: "user-alice", token: "TOKEN_A")
        let sessionB = try LibraryPreferencesFixtures.makeSession(userID: "user-bob", token: "TOKEN_B")

        let viewsGate = AsyncGate()
        let favoriteGate = AsyncGate()

        let transport = LibraryPreferencesMockTransport { request in
            let url = try #require(request.url)
            if url.path.contains("/user-alice/Views") {
                await viewsGate.arriveAndWait()
                return LibraryPreferencesFixtures.jsonResponse(
                    url: url,
                    body: #"{"Items":[{"Id":"lib-alice","Name":"Alice Music","CollectionType":"music"}]}"#
                )
            }
            if url.path.contains("/user-alice/Items") {
                return LibraryPreferencesFixtures.jsonResponse(
                    url: url,
                    body: #"{"Items":[{"Id":"t-alice"}],"StartIndex":0,"TotalRecordCount":1}"#
                )
            }
            if url.path.contains("/user-alice/FavoriteItems/t1") {
                await favoriteGate.arriveAndWait()
                return LibraryPreferencesFixtures.jsonResponse(url: url, statusCode: 500, body: "Late failure")
            }
            return LibraryPreferencesFixtures.jsonResponse(url: url, statusCode: 200, body: #"{"Items":[]}"#)
        }

        let store = InMemoryLibraryPreferencesStore()
        let coordinator = LibraryPreferencesCoordinator(
            client: JellyfinClient(transport: transport),
            store: store
        )

        await coordinator.handleSessionActivated(sessionA, refreshLibraries: false)

        let refreshTask = Task { @MainActor in
            await coordinator.refreshMusicLibraries()
        }
        let target = try #require(LibraryFavoriteTarget.song(itemID: "t1"))
        let favoriteTask = Task { @MainActor in
            await coordinator.setFavorite(true, for: target)
        }

        await viewsGate.waitUntilArrived()
        await favoriteGate.waitUntilArrived()

        // Switch to Account B while both Account A requests are still in flight.
        await coordinator.handleSessionActivated(sessionB, refreshLibraries: false)

        // Release Account A's late responses.
        await viewsGate.release()
        await favoriteGate.release()
        #expect(await refreshTask.value == false)
        #expect(await favoriteTask.value == false)

        // Account B must have zero libraries, zero favorite overrides, and zero errors from Account A!
        #expect(coordinator.activeScope == AccountScope(session: sessionB))
        #expect(coordinator.libraries.isEmpty)
        #expect(coordinator.favoritesOverlay.isEmpty)
        #expect(coordinator.lastErrorMessage == nil)
        #expect(coordinator.lastLibraryRefreshError == nil)
        #expect(store.loadMembership(for: AccountScope(session: sessionA)).isEmpty)
        #expect(store.loadMembership(for: AccountScope(session: sessionB)).isEmpty)

        // Also verify sign-out drops late callbacks cleanly.
        await coordinator.handleSignOut(clearPersistedData: true)
        #expect(coordinator.activeScope == nil)
        #expect(coordinator.libraries.isEmpty)
        #expect(coordinator.lastErrorMessage == nil)
    }
}
