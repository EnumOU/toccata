import Foundation
import SQLite3
import Testing
@testable import ToccataCore

// MARK: - Deterministic Mock Jellyfin Sync Server

private final class MockSyncHTTPTransport: HTTPTransport, @unchecked Sendable {
    struct TrackSeed: Sendable {
        var id: String
        var title: String
        var artist: String
        var artistID: String
        var albumID: String
        var albumTitle: String
        var productionYear: Int?
        var discNumber: Int
        var trackNumber: Int
        var durationSeconds: Double
        var mediaSourceID: String
        var container: String
        var codec: String
        var bitrate: Int
        var sampleRate: Int
        var channels: Int
        var sizeBytes: Int64
        var normalizationGainDB: Double?
        var genres: [String]
        var isFavorite: Bool
    }

    struct AlbumSeed: Sendable {
        var id: String
        var title: String
        var artistID: String
        var artistName: String
        var productionYear: Int?
        var genres: [String]
        var childCount: Int
    }

    struct ArtistSeed: Sendable {
        var id: String
        var name: String
        var genres: [String]
    }

    struct PlaylistSeed: Sendable {
        var id: String
        var title: String
        var overview: String?
        var trackIDs: [String]
    }

    enum Fault: Sendable {
        case httpStatus(Int)
        case networkFailure
        case malformedJSON
        case changeTotalOnPage(newTotal: Int)
        case prematureEmptyPage
        case emptySuccess
        case nullName
        case mismatchedStartIndex(Int)
        case duplicatePreviousItem
        case duplicatePlaylistEntryID(String)
        case gate(AsyncStream<Void>, onReached: @Sendable () -> Void)
    }

    private let lock = NSLock()
    private var _artists: [ArtistSeed] = []
    private var _albums: [AlbumSeed] = []
    private var _tracks: [TrackSeed] = []
    private var _playlists: [PlaylistSeed] = []
    private var _faults: [String: [Fault]] = [:] // key: "<type>:<startIndex>" or "<type>:any" or "playlistItems:<id>:<startIndex>"
    private var _requestURLs: [URL] = []

    func setCatalog(
        artists: [ArtistSeed],
        albums: [AlbumSeed],
        tracks: [TrackSeed],
        playlists: [PlaylistSeed]
    ) {
        lock.withLock {
            _artists = artists
            _albums = albums
            _tracks = tracks
            _playlists = playlists
        }
    }

    func mutateCatalog(_ body: (inout [ArtistSeed], inout [AlbumSeed], inout [TrackSeed], inout [PlaylistSeed]) -> Void) {
        lock.withLock {
            body(&_artists, &_albums, &_tracks, &_playlists)
        }
    }

    func enqueueFault(_ fault: Fault, key: String) {
        lock.withLock {
            _faults[key, default: []].append(fault)
        }
    }

    func clearFaults() {
        lock.withLock { _faults.removeAll() }
    }

    var recordedRequestURLs: [URL] {
        lock.withLock { _requestURLs }
    }

    func data(for request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        let url = try #require(request.url)
        // Security check: token must never appear in query parameters.
        #expect(!(url.query ?? "").lowercased().contains("token="))
        #expect(!(url.query ?? "").lowercased().contains("api_key="))
        let authHeader = request.value(forHTTPHeaderField: "Authorization") ?? ""
        #expect(authHeader.hasPrefix("MediaBrowser "))
        #expect(authHeader.contains("Token="))

        lock.withLock { _requestURLs.append(url) }

        let components = URLComponents(url: url, resolvingAgainstBaseURL: false)
        let query = Dictionary(
            uniqueKeysWithValues: (components?.queryItems ?? []).compactMap { item in
                item.value.map { (item.name, $0) }
            }
        )
        let startIndex = Int(query["StartIndex"] ?? "0") ?? 0
        let limit = Int(query["Limit"] ?? "250") ?? 250

        // Playlist items endpoint: /.../Playlists/{id}/Items
        if let playlistID = extractPlaylistID(fromPath: url.path) {
            let trackIDs = lock.withLock {
                _playlists.first(where: { $0.id == playlistID })?.trackIDs ?? []
            }
            let total = trackIDs.count
            let sliceStart = min(startIndex, total)
            let sliceEnd = min(sliceStart + limit, total)
            let items: [[String: Any]] = (sliceStart..<sliceEnd).map { idx in
                [
                    "Id": trackIDs[idx],
                    "Name": "Track \(trackIDs[idx])",
                    "PlaylistItemId": "pli-\(playlistID)-\(idx)"
                ]
            }
            if let fault = popFault(keys: ["playlistItems:\(playlistID):\(startIndex)", "playlistItems:\(playlistID):any"]) {
                return try await handleFault(fault, url: url, startIndex: startIndex, rawItems: items, totalCount: total)
            }
            let payload: [String: Any] = [
                "Items": items,
                "TotalRecordCount": total,
                "StartIndex": startIndex
            ]
            let data = try JSONSerialization.data(withJSONObject: payload)
            return (data, HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil)!)
        }

        // Standard /Users/{userId}/Items endpoint
        let includeType = query["IncludeItemTypes"] ?? ""
        let faultKeyPrefix = includeType
        let (allItems, total): ([[String: Any]], Int) = lock.withLock {
            switch includeType {
            case "MusicArtist":
                let sorted = _artists.sorted { ($0.name.lowercased(), $0.id) < ($1.name.lowercased(), $1.id) }
                let mapped: [[String: Any]] = sorted.map { a in
                    [
                        "Id": a.id,
                        "Name": a.name,
                        "SortName": a.name,
                        "Genres": a.genres
                    ]
                }
                return (mapped, mapped.count)
            case "MusicAlbum":
                let sorted = _albums.sorted { ($0.title.lowercased(), $0.id) < ($1.title.lowercased(), $1.id) }
                let mapped: [[String: Any]] = sorted.map { al in
                    var dict: [String: Any] = [
                        "Id": al.id,
                        "Name": al.title,
                        "SortName": al.title,
                        "AlbumArtist": al.artistName,
                        "AlbumArtists": [["Id": al.artistID, "Name": al.artistName]],
                        "Genres": al.genres,
                        "ChildCount": al.childCount
                    ]
                    if let year = al.productionYear { dict["ProductionYear"] = year }
                    return dict
                }
                return (mapped, mapped.count)
            case "Playlist":
                let sorted = _playlists.sorted { ($0.title.lowercased(), $0.id) < ($1.title.lowercased(), $1.id) }
                let mapped: [[String: Any]] = sorted.map { pl in
                    var dict: [String: Any] = [
                        "Id": pl.id,
                        "Name": pl.title,
                        "SortName": pl.title,
                        "ChildCount": pl.trackIDs.count
                    ]
                    if let overview = pl.overview { dict["Overview"] = overview }
                    return dict
                }
                return (mapped, mapped.count)
            case "Audio":
                let sorted = _tracks.sorted { ($0.title.lowercased(), $0.id) < ($1.title.lowercased(), $1.id) }
                let mapped: [[String: Any]] = sorted.map { t in
                    let mediaStream: [String: Any] = [
                        "Type": "Audio",
                        "Codec": t.codec,
                        "BitRate": t.bitrate,
                        "SampleRate": t.sampleRate,
                        "Channels": t.channels
                    ]
                    var dict: [String: Any] = [
                        "Id": t.id,
                        "Name": t.title,
                        "SortName": t.title,
                        "Album": t.albumTitle,
                        "AlbumId": t.albumID,
                        "AlbumArtist": t.artist,
                        "AlbumArtists": [["Id": t.artistID, "Name": t.artist]],
                        "ParentIndexNumber": t.discNumber,
                        "IndexNumber": t.trackNumber,
                        "RunTimeTicks": Int64(t.durationSeconds * 10_000_000.0),
                        "Container": t.container,
                        "Genres": t.genres,
                        "UserData": ["IsFavorite": t.isFavorite, "PlayCount": 3],
                        "MediaSources": [
                            [
                                "Id": t.mediaSourceID,
                                "Container": t.container,
                                "Bitrate": t.bitrate,
                                "Size": t.sizeBytes,
                                "MediaStreams": [mediaStream]
                            ]
                        ]
                    ]
                    if let year = t.productionYear { dict["ProductionYear"] = year }
                    if let gain = t.normalizationGainDB { dict["NormalizationGain"] = gain }
                    return dict
                }
                return (mapped, mapped.count)
            default:
                return ([], 0)
            }
        }

        let sliceStart = min(startIndex, total)
        let sliceEnd = min(sliceStart + limit, total)
        let pageItems = sliceStart < sliceEnd ? Array(allItems[sliceStart..<sliceEnd]) : []

        if let fault = popFault(keys: ["\(faultKeyPrefix):\(startIndex)", "\(faultKeyPrefix):any"]) {
            return try await handleFault(
                fault,
                url: url,
                startIndex: startIndex,
                rawItems: pageItems,
                totalCount: total,
                allItems: allItems
            )
        }

        let payload: [String: Any] = [
            "Items": pageItems,
            "TotalRecordCount": total,
            "StartIndex": startIndex
        ]
        let data = try JSONSerialization.data(withJSONObject: payload)
        return (data, HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil)!)
    }

    func stream(for request: URLRequest) async throws -> HTTPResponseChunkStream {
        let url = request.url ?? URL(string: "https://example.invalid")!
        let resp = HTTPURLResponse(url: url, statusCode: 404, httpVersion: nil, headerFields: nil)!
        return HTTPResponseChunkStream(response: resp, chunks: AsyncThrowingStream { $0.finish() })
    }

    private func popFault(keys: [String]) -> Fault? {
        lock.withLock {
            for key in keys {
                if var list = _faults[key], !list.isEmpty {
                    let next = list.removeFirst()
                    _faults[key] = list.isEmpty ? nil : list
                    return next
                }
            }
            return nil
        }
    }

    private func handleFault(
        _ fault: Fault,
        url: URL,
        startIndex: Int,
        rawItems: [[String: Any]],
        totalCount: Int,
        allItems: [[String: Any]] = []
    ) async throws -> (Data, HTTPURLResponse) {
        switch fault {
        case let .httpStatus(code):
            return (Data(), HTTPURLResponse(url: url, statusCode: code, httpVersion: nil, headerFields: nil)!)
        case .networkFailure:
            throw URLError(.notConnectedToInternet)
        case .malformedJSON:
            return (Data("{not valid json".utf8), HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil)!)
        case let .changeTotalOnPage(newTotal):
            let payload: [String: Any] = [
                "Items": rawItems,
                "TotalRecordCount": newTotal,
                "StartIndex": startIndex
            ]
            let data = try JSONSerialization.data(withJSONObject: payload)
            return (data, HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil)!)
        case .emptySuccess, .nullName:
            var items = rawItems
            if case .emptySuccess = fault {
                items.removeAll()
            } else {
                items[0]["Name"] = NSNull()
            }
            let payload: [String: Any] = ["Items": items, "TotalRecordCount": items.count, "StartIndex": startIndex]
            let data = try JSONSerialization.data(withJSONObject: payload)
            return (data, HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil)!)
        case .prematureEmptyPage:
            let payload: [String: Any] = [
                "Items": [],
                "TotalRecordCount": totalCount,
                "StartIndex": startIndex
            ]
            let data = try JSONSerialization.data(withJSONObject: payload)
            return (data, HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil)!)
        case let .mismatchedStartIndex(wrongStart):
            let payload: [String: Any] = [
                "Items": rawItems,
                "TotalRecordCount": totalCount,
                "StartIndex": wrongStart
            ]
            let data = try JSONSerialization.data(withJSONObject: payload)
            return (data, HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil)!)
        case .duplicatePreviousItem:
            var mutated = rawItems
            if let firstEver = allItems.first, !mutated.isEmpty {
                mutated[0] = firstEver
            }
            let payload: [String: Any] = [
                "Items": mutated,
                "TotalRecordCount": totalCount,
                "StartIndex": startIndex
            ]
            let data = try JSONSerialization.data(withJSONObject: payload)
            return (data, HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil)!)
        case let .duplicatePlaylistEntryID(id):
            var items = rawItems
            for index in items.indices where index == 0 || items[index]["Id"] as? String == id {
                items[index]["PlaylistItemId"] = id
            }
            let payload: [String: Any] = [
                "Items": items,
                "TotalRecordCount": totalCount,
                "StartIndex": startIndex
            ]
            let data = try JSONSerialization.data(withJSONObject: payload)
            return (data, HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil)!)
        case let .gate(stream, onReached):
            onReached()
            var iterator = stream.makeAsyncIterator()
            _ = await iterator.next()
            try Task.checkCancellation()
            let payload: [String: Any] = [
                "Items": rawItems,
                "TotalRecordCount": totalCount,
                "StartIndex": startIndex
            ]
            let data = try JSONSerialization.data(withJSONObject: payload)
            return (data, HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil)!)
        }
    }

    private func extractPlaylistID(fromPath path: String) -> String? {
        let parts = path.split(separator: "/").map(String.init)
        guard let idx = parts.firstIndex(of: "Playlists"),
              idx + 2 < parts.count,
              parts[idx + 2] == "Items" else {
            return nil
        }
        return parts[idx + 1]
    }
}

// MARK: - Test Fixtures

private enum SyncTestFixtures {
    static func makeSession(
        url: String = "https://secret-media-box.internal:8443/music/jf",
        serverID: String = "srv-alpha",
        userID: String = "usr-1",
        token: String = "super-secret-access-token-98765"
    ) throws -> JellyfinSession {
        JellyfinSession(
            serverAddress: try JellyfinServerAddress(rawString: url),
            serverID: serverID,
            serverName: "Test Media Server",
            serverVersion: "10.10.3",
            userID: userID,
            userName: "listener",
            accessToken: token,
            deviceID: "dev-test",
            deviceName: "Test Mac"
        )
    }

    static func populateLargeCatalog(
        on transport: MockSyncHTTPTransport,
        artistCount: Int = 12,
        albumCount: Int = 24,
        trackCount: Int = 340,
        playlistCount: Int = 6
    ) {
        let artists = (0..<artistCount).map { idx in
            MockSyncHTTPTransport.ArtistSeed(
                id: String(format: "art-%03d", idx),
                name: idx == 0 ? "Björk" : (idx == 1 ? "AC/DC" : String(format: "Artist %03d", idx)),
                genres: idx.isMultiple(of: 2) ? ["Electronic"] : ["Ambient"]
            )
        }
        let albums = (0..<albumCount).map { idx in
            let artist = artists[idx % artists.count]
            return MockSyncHTTPTransport.AlbumSeed(
                id: String(format: "alb-%03d", idx),
                title: idx == 0 ? "Homogenic" : String(format: "Album %03d", idx),
                artistID: artist.id,
                artistName: artist.name,
                productionYear: 2000 + (idx % 25),
                genres: artist.genres,
                childCount: max(1, trackCount / max(1, albumCount))
            )
        }
        let tracks = (0..<trackCount).map { idx in
            let album = albums[idx % albums.count]
            return MockSyncHTTPTransport.TrackSeed(
                id: String(format: "trk-%04d", idx),
                title: idx == 0 ? "Jóga" : String(format: "Track %04d", idx),
                artist: album.artistName,
                artistID: album.artistID,
                albumID: album.id,
                albumTitle: album.title,
                productionYear: album.productionYear,
                discNumber: (idx % 2) + 1,
                trackNumber: (idx % 12) + 1,
                durationSeconds: 185.5 + Double(idx % 60),
                mediaSourceID: String(format: "ms-%04d", idx),
                container: idx.isMultiple(of: 2) ? "flac" : "m4a",
                codec: idx.isMultiple(of: 2) ? "flac" : "aac",
                bitrate: idx.isMultiple(of: 2) ? 980_000 : 256_000,
                sampleRate: idx.isMultiple(of: 2) ? 48_000 : 44_100,
                channels: idx == 5 ? 6 : 2,
                sizeBytes: 18_000_000 + Int64(idx * 1024),
                normalizationGainDB: idx.isMultiple(of: 3) ? -3.25 : nil,
                genres: album.genres,
                isFavorite: idx.isMultiple(of: 10)
            )
        }
        let playlists = (0..<playlistCount).map { idx in
            let base = (idx * 3) % max(1, trackCount)
            // Deliberately include a duplicate track in playlist 0 to verify duplicate preservation.
            let ids: [String]
            if idx == 0 && trackCount >= 3 {
                ids = [tracks[0].id, tracks[1].id, tracks[0].id, tracks[2].id]
            } else if trackCount >= 2 {
                ids = [tracks[base].id, tracks[(base + 1) % trackCount].id]
            } else {
                ids = []
            }
            return MockSyncHTTPTransport.PlaylistSeed(
                id: String(format: "pl-%02d", idx),
                title: idx == 0 ? "Late Night Focus" : String(format: "Playlist %02d", idx),
                overview: "Curated test set \(idx)",
                trackIDs: ids
            )
        }
        transport.setCatalog(artists: artists, albums: albums, tracks: tracks, playlists: playlists)
    }

    static func makeTempDatabaseURL(prefix: String = "toccata-sync-test") throws -> URL {
        let dir = URL(fileURLWithPath: "/tmp/toccata-sync-tests/\(prefix)-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir.appendingPathComponent("library.sqlite3", isDirectory: false)
    }
}

private actor ProgressRecorder {
    private(set) var snapshots: [LibrarySyncProgress] = []
    func append(_ snapshot: LibrarySyncProgress) {
        snapshots.append(snapshot)
    }
}

// MARK: - Swift Testing Suite

@Suite("Paginated SQLite Library Sync")
struct LibrarySyncTests {

    @Test("SQLite round-trips 64-bit server integers and embedded NUL, and ignores isolated search marks")
    func wideTrackFields() async throws {
        let store = try LocalLibraryStore.inMemory()
        let scope = LibraryScope(serverID: "s", userID: "u")
        let wide = Int(Int32.max) + 77
        let track = JellyfinTrack(id: "one", title: "before\0after हिंदी", artist: "artist",
                                  albumID: "id", albumTitle: "title", productionYear: wide,
                                  discNumber: wide, trackNumber: wide, durationSeconds: 30, bitrate: wide)
        let item = SyncedTrack(track: track, playCount: wide)
        try await store.upsertTracks([item], scope: scope, syncGeneration: "one")
        let loaded = try await store.fetchSyncedTracks(scope: scope, limit: Int.max)
        #expect(loaded.first?.track == track)
        #expect(loaded.first?.playCount == wide)
        #expect(LocalLibraryStore.makeFTSMatchQuery(from: "ि") == nil)
        #expect(try await store.searchTracks(scope: scope, query: "after ि").totalCount == 1)
        #expect(try await store.searchTracks(scope: scope, query: "हिंदी").totalCount == 1)
    }

    @Test("Missing names preserve rows and a transient zero count cannot empty a populated table")
    func confirmEmptyScan() async throws {
        let store = try LocalLibraryStore.inMemory()
        let transport = MockSyncHTTPTransport()
        SyncTestFixtures.populateLargeCatalog(on: transport, artistCount: 2, albumCount: 2, trackCount: 3, playlistCount: 0)
        let session = try SyncTestFixtures.makeSession()
        let scope = LibraryScope(session: session)
        let engine = LibrarySyncEngine(client: JellyfinClient(transport: transport), store: store)
        transport.enqueueFault(.nullName, key: "Audio:0")
        #expect(await engine.sync(session: session, itemTypes: [.tracks]).outcome == .succeeded)
        let url = try #require(transport.recordedRequestURLs.first)
        let sort = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems?.first { $0.name == "SortBy" }
        #expect(sort?.value == "SortName,DateCreated,Name")
        transport.enqueueFault(.emptySuccess, key: "Audio:0")
        let report = await engine.sync(session: session, itemTypes: [.tracks])
        #expect(report.failures.first?.code == .inconsistentPagination)
        #expect(try await store.counts(for: scope).tracks == 3)
        transport.mutateCatalog { _, _, tracks, _ in tracks.removeAll() }
        #expect(await engine.sync(session: session, itemTypes: [.tracks]).outcome == .succeeded)
        #expect(try await store.counts(for: scope).tracks == 0)
    }

    @Test("Targeted edits retain track storage and unchanged syncs retain the entire catalog")
    func selectiveCatalogRefresh() async throws {
        let store = try LocalLibraryStore.inMemory()
        let transport = MockSyncHTTPTransport()
        SyncTestFixtures.populateLargeCatalog(on: transport, artistCount: 2, albumCount: 4, trackCount: 40, playlistCount: 1)
        let session = try SyncTestFixtures.makeSession()
        let scope = LibraryScope(session: session)
        let engine = LibrarySyncEngine(client: JellyfinClient(transport: transport), store: store)
        #expect(await engine.sync(session: session).outcome == .succeeded)
        let first = try await store.loadCatalog(scope: scope)
        #expect(await engine.sync(session: session).outcome == .succeeded)
        let unchanged = try await store.loadCatalog(scope: scope, reusing: first)
        #expect(unchanged.catalog.revision == first.catalog.revision)
        #expect(unchanged.metadata[.tracks]?.lastCompletedSyncID != first.metadata[.tracks]?.lastCompletedSyncID)

        transport.mutateCatalog { _, _, _, playlists in
            playlists[0].title = "Edited"
            playlists[0].trackIDs = ["trk-0002", "trk-0001", "trk-0002"]
        }
        #expect(await engine.sync(session: session, itemTypes: [.playlists]).outcome == .succeeded)
        let edited = try await store.loadCatalog(scope: scope, reusing: unchanged)
        #expect(edited.catalog.revision != first.catalog.revision)
        #expect(edited.catalog.trackRevision == first.catalog.trackRevision)
        let sharesSongs = first.catalog.library.songs.withUnsafeBufferPointer { original in
            edited.catalog.library.songs.withUnsafeBufferPointer { $0.baseAddress == original.baseAddress }
        }
        #expect(sharesSongs)
        #expect(edited.catalog.library.playlists.first?.songs.compactMap(\.track.jellyfinID) == ["trk-0002", "trk-0001", "trk-0002"])
        #expect(edited.catalog.browseMetadata.syncedPlaylistsByID["pl-00"]?.title == "Edited")

        transport.mutateCatalog { artists, _, _, _ in artists[0].name = "Renamed" }
        #expect(await engine.sync(session: session, itemTypes: [.artists]).outcome == .succeeded)
        let renamed = try await store.loadCatalog(scope: scope, reusing: edited)
        #expect(renamed.catalog.trackRevision == first.catalog.trackRevision)
        #expect(renamed.catalog.browseMetadata.syncedArtist(named: "Renamed")?.id == "art-000")
        #expect(renamed.catalog.library.playlists.first?.title == "Edited")

        transport.mutateCatalog { _, albums, _, _ in albums[0].title = "Updated album" }
        #expect(await engine.sync(session: session, itemTypes: [.albums]).outcome == .succeeded)
        let updated = try await store.loadCatalog(scope: scope, reusing: renamed)
        #expect(updated.catalog.songsByItemID["trk-0000"]?.album.title == "Updated album")
        #expect(updated.catalog.library.songs.map(\.id) == first.catalog.library.songs.map(\.id))
        #expect(updated.catalog.library.playlists.first?.title == "Edited")
    }

    @Test("Collection and album favorite updates reuse the song index")
    func metadataOnlyCatalogChanges() async throws {
        let store = try LocalLibraryStore.inMemory()
        let transport = MockSyncHTTPTransport()
        SyncTestFixtures.populateLargeCatalog(on: transport, albumCount: 2, trackCount: 4)
        let session = try SyncTestFixtures.makeSession()
        let scope = LibraryScope(session: session)
        let engine = LibrarySyncEngine(client: JellyfinClient(transport: transport), store: store)
        #expect(await engine.sync(session: session).outcome == .succeeded)
        let first = try await store.loadCatalog(scope: scope)
        let collection = SyncedAlbumCollection(id: "one", title: "Test", albumIDs: ["alb-001"])
        try await store.replaceAlbumCollections([collection], scope: scope)
        let grouped = try await store.loadCatalog(scope: scope, reusing: first)
        #expect(grouped.catalog.albumCollections.first?.albums.map(\.id) == ["jf:alb-001"])
        #expect(grouped.catalog.trackRevision == first.catalog.trackRevision)
        let target = try #require(LibraryFavoriteTarget(kind: .album, itemID: "alb-001"))
        let old = try #require(grouped.catalog.browseMetadata.syncedAlbumsByID[target.itemID])
        try await store.updateFavorite(!old.isFavorite, for: target, scope: scope)
        let changed = try await store.loadCatalog(scope: scope, reusing: grouped)
        #expect(changed.catalog.browseMetadata.syncedAlbumsByID[target.itemID]?.isFavorite == !old.isFavorite)
        #expect(changed.catalog.trackRevision == first.catalog.trackRevision)
        #expect(changed.catalog.albumCollections.first?.id == "one")
    }

    @Test("Committed partial pages, deletions and scope changes invalidate catalog reuse")
    func catalogScopeAndPartialChanges() async throws {
        let store = try LocalLibraryStore.inMemory()
        let transport = MockSyncHTTPTransport()
        SyncTestFixtures.populateLargeCatalog(on: transport, trackCount: 40)
        let session = try SyncTestFixtures.makeSession()
        let scope = LibraryScope(session: session)
        let engine = LibrarySyncEngine(client: JellyfinClient(transport: transport), store: store,
                                       configuration: LibrarySyncConfiguration(pageSize: 20))
        #expect(await engine.sync(session: session).outcome == .succeeded)
        let first = try await store.loadCatalog(scope: scope)
        transport.mutateCatalog { _, _, tracks, _ in
            tracks[0].title = "First page edit"
            tracks.removeLast()
        }
        transport.enqueueFault(.httpStatus(500), key: "Audio:20")
        #expect(await engine.sync(session: session, itemTypes: [.tracks]).outcome == .failed)
        let partial = try await store.loadCatalog(scope: scope, reusing: first)
        #expect(partial.catalog.songsByItemID["trk-0000"]?.title == "First page edit")
        #expect(partial.catalog.library.songs.count == 40)
        #expect(await engine.sync(session: session, itemTypes: [.tracks]).outcome == .succeeded)
        let complete = try await store.loadCatalog(scope: scope, reusing: partial)
        #expect(complete.catalog.library.songs.count == 39)
        let other = LibraryScope(serverID: scope.serverID, userID: "different")
        let empty = try await store.loadCatalog(scope: other, reusing: complete)
        #expect(empty.catalog.library.songs.isEmpty)
        try await store.clearScope(scope)
        let cleared = try await store.loadCatalog(scope: scope, reusing: complete)
        #expect(cleared.catalog.library.songs.isEmpty)
    }

    @Test("Startup always imports a new account and honors the preference for cached accounts")
    func startupImportAndPreference() {
        let config = LibrarySyncConfiguration()
        let cached = LibraryCounts(tracks: 1, albums: 0, artists: 0, playlists: 0)
        #expect(config.startupTrigger(counts: .empty, metadata: [:], syncOnStartup: false) == .initial)
        #expect(config.startupTrigger(counts: cached, metadata: [:], syncOnStartup: false) == nil)
        #expect(config.startupTrigger(counts: cached, metadata: [:], syncOnStartup: true) == .startup)
    }

    @Test("Only recent successful scans of every requested type suppress startup refresh")
    func startupUsesPersistedTypeHistory() async throws {
        let store = try LocalLibraryStore.inMemory()
        let scope = LibraryScope(serverID: "server", userID: "listener")
        let config = LibrarySyncConfiguration()
        let lastScan = Date(timeIntervalSince1970: 1_800_000_000)
        let now = lastScan.addingTimeInterval(60)

        func trigger(at date: Date) async throws -> LibrarySyncTrigger? {
            let metadata = try await store.syncMetadata(for: scope)
            return config.startupTrigger(counts: .empty, metadata: metadata, syncOnStartup: true, now: date)
        }

        // A single recent playlist edit says nothing about the rest of the library.
        try await store.commitCompletedTypeScan(
            scope: scope, itemType: .playlists, syncGeneration: "edit", itemCount: 0, completedAt: now
        )
        #expect(try await trigger(at: now) == .startup)
        for type in config.itemTypes where type != .playlists {
            try await store.commitCompletedTypeScan(
                scope: scope, itemType: type, syncGeneration: "scan", itemCount: 0,
                completedAt: lastScan
            )
        }
        // A successfully scanned empty library is also a valid cache.
        #expect(try await trigger(at: now) == nil)
        #expect(try await trigger(at: lastScan.addingTimeInterval(3599)) == nil)
        #expect(try await trigger(at: lastScan.addingTimeInterval(3600)) == .startup)
        #expect(try await trigger(at: now.addingTimeInterval(-1)) == .startup)

        try await store.recordTypeFailure(
            scope: scope, itemType: .tracks,
            failure: .sanitized(itemType: .tracks, code: .networkUnavailable), attemptedAt: now
        )
        #expect(try await trigger(at: now) == .startup)
    }

    @Test("Only first imports and explicit refreshes keep the display awake")
    func automaticRefreshAllowsDisplaySleep() {
        #expect(!LibrarySyncTrigger.startup.keepsDisplayAwake)
        #expect(!LibrarySyncTrigger.backgroundRefresh.keepsDisplayAwake)
        #expect(LibrarySyncTrigger.initial.keepsDisplayAwake)
        #expect(LibrarySyncTrigger.manualHome.keepsDisplayAwake)
        #expect(LibrarySyncTrigger.manualSettings.keepsDisplayAwake)
    }

    @Test("SQLite migrations upgrade from v1 to v4 and preserve FTS5 search")
    func sqliteSchemaMigrationV1ToV4() async throws {
        let dbURL = try SyncTestFixtures.makeTempDatabaseURL(prefix: "migration")
        defer { try? FileManager.default.removeItem(at: dbURL.deletingLastPathComponent()) }

        let scope = LibraryScope(serverID: "srv-mig", userID: "usr-mig")
        let track = JellyfinTrack(
            id: "trk-mig-1",
            title: "All Melody",
            artist: "Nils Frahm",
            albumID: "alb-mig-1",
            albumTitle: "All Melody",
            productionYear: 2018,
            discNumber: 1,
            trackNumber: 2,
            durationSeconds: 570.25,
            mediaSourceID: "ms-mig-1",
            container: "flac",
            codec: "flac",
            bitrate: 1_120_000,
            sampleRate: 96_000,
            channels: 2,
            sizeBytes: 79_812_000,
            normalizationGainDB: -4.1
        )

        // Open at schema v1, write data before FTS5 exists.
        do {
            let v1Store = try LocalLibraryStore(databasePath: dbURL.path, maxMigrationVersion: 1)
            #expect(try await v1Store.schemaVersion() == 1)
            #expect(try await v1Store.appliedMigrationVersions() == [1])
            try await v1Store.upsertTracks([SyncedTrack(track: track)], scope: scope, syncGeneration: "gen-v1")
            try await v1Store.commitCompletedTypeScan(
                scope: scope,
                itemType: .tracks,
                syncGeneration: "gen-v1",
                itemCount: 1
            )
        }

        // Re-open with current schema (v4) and verify upgrade + automatic FTS5 backfill.
        let upgradedStore = try LocalLibraryStore(databaseURL: dbURL)
        #expect(try await upgradedStore.schemaVersion() == LocalLibraryStore.currentSchemaVersion)
        #expect(try await upgradedStore.appliedMigrationVersions() == [1, 2, 3, 4, 5])

        let fetched = try await upgradedStore.fetchTracks(scope: scope)
        #expect(fetched == [track])

        let searchResult = try await upgradedStore.searchTracks(scope: scope, query: "Nils Melody")
        #expect(searchResult.totalCount == 1)
        #expect(searchResult.tracks.first == track)
    }

    @Test("Unchanged catalog pages avoid durable writes and only a completed scan prunes missing tracks")
    func unchangedCatalogPages() async throws {
        let url = try SyncTestFixtures.makeTempDatabaseURL(prefix: "unchanged")
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        let store = try LocalLibraryStore(databaseURL: url)
        let scope = LibraryScope(serverID: "server", userID: "one")
        let other = LibraryScope(serverID: "server", userID: "two")
        func song(_ id: String) -> SyncedTrack {
            SyncedTrack(track: JellyfinTrack(id: id, title: id, artist: "Orchestra", albumID: "a",
                                             albumTitle: "Suite", discNumber: 1, trackNumber: 1, durationSeconds: 30))
        }
        let a = song("Overture"), b = song("Finale"), c = song("Encore")
        for account in [scope, other] {
            try await store.upsertTracks([a, b, c], scope: account, syncGeneration: "first")
        }

        // A separate connection sees main-database commits, including FTS writes.
        var observer: OpaquePointer?
        try #require(sqlite3_open_v2(url.path, &observer, SQLITE_OPEN_READONLY, nil) == SQLITE_OK)
        defer { sqlite3_close(observer) }
        func dataVersion() throws -> Int32 {
            var statement: OpaquePointer?
            try #require(sqlite3_prepare_v2(observer, "PRAGMA data_version", -1, &statement, nil) == SQLITE_OK)
            defer { sqlite3_finalize(statement) }
            try #require(sqlite3_step(statement) == SQLITE_ROW)
            return sqlite3_column_int(statement, 0)
        }

        func upsertMetadata(_ generation: String) async throws {
            try await store.upsertArtists([SyncedArtist(id: "a", name: "Orchestra")],
                                          scope: scope, syncGeneration: generation)
            try await store.upsertAlbums([SyncedAlbum(id: "a", title: "Suite", artistName: "Orchestra")],
                                         scope: scope, syncGeneration: generation)
            try await store.upsertPlaylists([SyncedPlaylist(id: "a", title: "Favorites", itemCount: 1)],
                                            scope: scope, syncGeneration: generation)
        }
        try await upsertMetadata("first")
        try await store.replacePlaylistEntries(
            [SyncedPlaylistEntry(playlistID: "a", position: 0, trackID: "Overture")],
            forPlaylistID: "a", scope: scope, syncGeneration: "first"
        )
        let version = try dataVersion()
        try await upsertMetadata("retry")
        try await store.upsertTracks([c], scope: scope, syncGeneration: "interrupted")
        try await store.upsertTracks([a], scope: scope, syncGeneration: "retry")
        try await store.upsertTracks([b], scope: scope, syncGeneration: "retry")
        #expect(try dataVersion() == version)
        for type in [LibrarySyncItemType.artists, .albums, .playlists] {
            let removedMetadata = try await store.commitCompletedTypeScan(
                scope: scope, itemType: type, syncGeneration: "retry", itemCount: 1,
                prunePlaylistItemsByGeneration: false
            )
            #expect(removedMetadata == 0)
        }
        #expect(try await store.fetchPlaylists(scope: scope).first?.trackIDs == ["Overture"])
        let updated = SyncedAlbum(id: "a", title: "Suite", artistName: "Orchestra", primaryImageTag: "new")
        try await store.upsertAlbums([updated], scope: scope, syncGeneration: "art")
        #expect(try await store.fetchAlbums(scope: scope) == [updated])
        #expect(try await store.fetchSyncedTracks(scope: scope).count == 3)
        // A new connection cannot finalize another connection's incomplete scan.
        let reopened = try LocalLibraryStore(databaseURL: url)
        await #expect(throws: LocalLibraryStoreError.self) {
            _ = try await reopened.commitCompletedTypeScan(
                scope: scope, itemType: .tracks, syncGeneration: "retry", itemCount: 2
            )
        }
        #expect(try await reopened.searchTracks(scope: scope, query: "Orchestra").totalCount == 3)
        let removed = try await store.commitCompletedTypeScan(
            scope: scope, itemType: .tracks, syncGeneration: "retry", itemCount: 2
        )
        #expect(removed == 1)
        #expect(try await store.searchTracks(scope: scope, query: "Orchestra").totalCount == 2)
        #expect(try await store.searchTracks(scope: other, query: "Orchestra").totalCount == 3)

        let played = SyncedTrack(track: a.track, playCount: 1, lastPlayedDate: "2026-01-02")
        try await store.upsertTracks([played], scope: scope, syncGeneration: "played")
        #expect(try await store.fetchSyncedTracks(scope: scope).contains(played))
        let tagged = SyncedTrack(track: a.track, genres: ["Chamber"])
        try await store.upsertTracks([tagged], scope: scope, syncGeneration: "tagged")
        #expect(try await store.searchTracks(scope: scope, query: "Chamber").tracks == [a.track])
    }

    @Test("Large multi-page import tracks progress, survives mid-scan interruption, and retries via idempotent upsert")
    func largeMultiPageInterruptionAndRetry() async throws {
        let dbURL = try SyncTestFixtures.makeTempDatabaseURL(prefix: "multipage")
        defer { try? FileManager.default.removeItem(at: dbURL.deletingLastPathComponent()) }

        let transport = MockSyncHTTPTransport()
        SyncTestFixtures.populateLargeCatalog(
            on: transport,
            artistCount: 15,
            albumCount: 30,
            trackCount: 2_750,
            playlistCount: 4
        )
        // Fail page 3 (StartIndex=500) of Audio tracks on the first attempt!
        transport.enqueueFault(.httpStatus(503), key: "Audio:500")

        let session = try SyncTestFixtures.makeSession()
        let store = try LocalLibraryStore(databaseURL: dbURL)
        let client = JellyfinClient(transport: transport)
        let engine = LibrarySyncEngine(
            client: client,
            store: store,
            configuration: LibrarySyncConfiguration(pageSize: 250)
        )

        let recorder = ProgressRecorder()
        let firstReport = await engine.sync(
            session: session,
            trigger: .initial,
            onProgress: { snapshot in
                await recorder.append(snapshot)
            }
        )

        // Artists, albums, playlists succeeded; tracks failed on page 3 (StartIndex=500).
        #expect(firstReport.outcome == .partialFailure)
        #expect(firstReport.completedTypes == [.artists, .albums, .playlists])
        #expect(firstReport.failedTypes == [.tracks])
        #expect(firstReport.failures.count == 1)
        #expect(firstReport.failures.first?.code == .httpStatus(503))
        #expect(firstReport.failures.first?.pageStartIndex == 500)

        // Sanitization: error must never expose raw server host, base path, or access token.
        let failureText = try #require(firstReport.failures.first?.message)
        #expect(!failureText.contains("secret-media-box.internal"))
        #expect(!failureText.contains("super-secret-access-token"))
        #expect(!failureText.contains("/music/jf"))

        // First 2 pages (500 tracks) were already upserted before page 3 failed.
        let scope = LibraryScope(session: session)
        let partialCounts = try await store.counts(for: scope)
        #expect(partialCounts.artists == 15)
        #expect(partialCounts.albums == 30)
        #expect(partialCounts.playlists == 4)
        #expect(partialCounts.tracks == 500)

        // Progress advanced during the initial import.
        let snapshots = await recorder.snapshots
        #expect(snapshots.count >= 6)
        #expect(snapshots.first?.isInitialSync == true)
        let trackSnapshots = snapshots.filter { $0.activeType == .tracks }
        #expect(trackSnapshots.contains(where: { $0.typeStates[.tracks]?.fetchedCount == 250 }))
        #expect(trackSnapshots.contains(where: { $0.typeStates[.tracks]?.fetchedCount == 500 }))

        // Retry full sync: previously upserted 500 tracks are updated in-place, remaining 2,250 added.
        let retryReport = await engine.sync(session: session, trigger: .manualHome)
        #expect(retryReport.outcome == .succeeded)
        #expect(retryReport.failures.isEmpty)

        let finalCounts = try await store.counts(for: scope)
        #expect(finalCounts == LibraryCounts(tracks: 2_750, albums: 30, artists: 15, playlists: 4))

        // Verify full JellyfinTrack playback metadata fidelity on round-trip.
        let allTracks = try await store.fetchTracks(scope: scope)
        #expect(Set(allTracks.map(\.id)).count == 2_750)
        #expect(allTracks.count == 2_750)
        #expect(retryReport.typeStates[.tracks]?.pagesCompleted == 11)
        let sampleFlac = try #require(allTracks.first(where: { $0.id == "trk-0000" }))
        #expect(sampleFlac.title == "Jóga")
        #expect(sampleFlac.artist == "Björk")
        #expect(sampleFlac.albumTitle == "Homogenic")
        #expect(sampleFlac.mediaSourceID == "ms-0000")
        #expect(sampleFlac.container == "flac")
        #expect(sampleFlac.codec == "flac")
        #expect(sampleFlac.bitrate == 980_000)
        #expect(sampleFlac.sampleRate == 48_000)
        #expect(sampleFlac.channels == 2)
        #expect(sampleFlac.normalizationGainDB == -3.25)

        let surroundTrack = try #require(allTracks.first(where: { $0.id == "trk-0005" }))
        #expect(surroundTrack.channels == 6)

        // Verify playlist duplicate preservation & ordering.
        let pl0Tracks = try await store.fetchTracks(scope: scope, playlistID: "pl-00")
        #expect(pl0Tracks.map(\.id) == ["trk-0000", "trk-0001", "trk-0000", "trk-0002"])

        // Replay sync unchanged -> idempotent upsert, zero duplicates.
        let replayReport = await engine.sync(session: session, trigger: .manualSettings)
        #expect(replayReport.outcome == .succeeded)
        #expect(try await store.counts(for: scope) == finalCounts)
    }

    @Test("A same-count edit that skips a boundary item cannot prune it from the cache")
    func equalCountPageDrift() async throws {
        let session = try SyncTestFixtures.makeSession()
        let scope = LibraryScope(session: session)
        let store = try LocalLibraryStore.inMemory()
        let transport = MockSyncHTTPTransport()
        SyncTestFixtures.populateLargeCatalog(
            on: transport, artistCount: 1, albumCount: 1, trackCount: 5, playlistCount: 0
        )
        transport.mutateCatalog { _, _, tracks, _ in
            for index in tracks.indices { tracks[index].title = "Track \(index)" }
        }
        let engine = LibrarySyncEngine(client: JellyfinClient(transport: transport), store: store)
        let baseline = await engine.sync(session: session, itemTypes: [.tracks], pageSize: 2)
        #expect(baseline.outcome == .succeeded)
        let before = transport.recordedRequestURLs.count
        let result = await engine.sync(session: session, itemTypes: [.tracks], pageSize: 2) { progress in
            guard progress.typeStates[.tracks]?.phase == .syncing, progress.totalFetched == 2 else { return }
            transport.mutateCatalog { _, _, tracks, _ in
                var newTrack = tracks.removeFirst()
                newTrack.id = "new-track"
                newTrack.title = "Track 5"
                tracks.append(newTrack)
            }
        }
        #expect(result.failures.first?.code == .inconsistentPagination)
        let retained = try await store.loadCatalog(scope: scope)
        #expect(retained.catalog.songsByItemID["trk-0002"] != nil)
        #expect(transport.recordedRequestURLs.count - before == 2)
        #expect(try await store.counts(for: scope).tracks == 5)
        let retry = await engine.sync(session: session, itemTypes: [.tracks], pageSize: 2)
        #expect(retry.outcome == .succeeded)
        #expect(retry.typeStates[.tracks]?.staleRemovedCount == 1)
        #expect(try await store.counts(for: scope).tracks == 5)
    }

    @Test("Failed page and inconsistent pagination preserve all existing stale records")
    func failedAndInconsistentPagesPreserveStaleRecords() async throws {
        let store = try LocalLibraryStore.inMemory()
        let transport = MockSyncHTTPTransport()
        SyncTestFixtures.populateLargeCatalog(
            on: transport,
            artistCount: 6,
            albumCount: 10,
            trackCount: 250,
            playlistCount: 3
        )
        let session = try SyncTestFixtures.makeSession()
        let scope = LibraryScope(session: session)
        let engine = LibrarySyncEngine(
            client: JellyfinClient(transport: transport),
            store: store,
            configuration: LibrarySyncConfiguration(pageSize: 100)
        )

        // Baseline complete sync.
        let baseline = await engine.sync(session: session, trigger: .initial)
        #expect(baseline.outcome == .succeeded)
        #expect(try await store.counts(for: scope).tracks == 250)
        let baselineMeta = try await store.syncMetadata(for: scope)[.tracks]
        let baselineCompletedAt = try #require(baselineMeta?.lastCompletedAt)

        // Scenario A: network error on page 2 -> all 250 tracks must survive.
        transport.enqueueFault(.networkFailure, key: "Audio:100")
        let netFail = await engine.sync(session: session, trigger: .manualHome, itemTypes: [.tracks])
        #expect(netFail.outcome == .failed)
        #expect(netFail.failures.first?.code == .networkUnavailable)
        #expect(try await store.counts(for: scope).tracks == 250)
        // Prior lastCompletedAt must remain preserved!
        let metaAfterFail = try await store.syncMetadata(for: scope)[.tracks]
        #expect(metaAfterFail?.lastCompletedAt == baselineCompletedAt)
        #expect(metaAfterFail?.lastErrorCode == "network_unavailable")

        // Scenario B: TotalRecordCount changes mid-scan -> reject with inconsistentPagination, keep 250 tracks.
        transport.enqueueFault(.changeTotalOnPage(newTotal: 210), key: "Audio:100")
        let totalShift = await engine.sync(session: session, trigger: .manualHome, itemTypes: [.tracks])
        #expect(totalShift.outcome == .failed)
        #expect(totalShift.failures.first?.code == .inconsistentPagination)
        #expect(try await store.counts(for: scope).tracks == 250)

        // Scenario C: premature empty page before reaching TotalRecordCount -> keep 250 tracks.
        transport.enqueueFault(.prematureEmptyPage, key: "Audio:100")
        let emptyEarly = await engine.sync(session: session, trigger: .manualHome, itemTypes: [.tracks])
        #expect(emptyEarly.outcome == .failed)
        #expect(emptyEarly.failures.first?.code == .inconsistentPagination)
        #expect(try await store.counts(for: scope).tracks == 250)

        // Scenario D: duplicate item ID across shifted pages -> keep 250 tracks.
        transport.enqueueFault(.duplicatePreviousItem, key: "Audio:100")
        let dupPage = await engine.sync(session: session, trigger: .manualHome, itemTypes: [.tracks])
        #expect(dupPage.outcome == .failed)
        #expect(dupPage.failures.first?.code == .inconsistentPagination)
        #expect(try await store.counts(for: scope).tracks == 250)

        // Scenario E: mismatched StartIndex in server response -> keep 250 tracks.
        transport.enqueueFault(.mismatchedStartIndex(0), key: "Audio:100")
        let badStart = await engine.sync(session: session, trigger: .manualHome, itemTypes: [.tracks])
        #expect(badStart.outcome == .failed)
        #expect(badStart.failures.first?.code == .inconsistentPagination)
        #expect(try await store.counts(for: scope).tracks == 250)
    }

    @Test("Per-type failure isolation lets healthy types reconcile while preserving failed type cache")
    func perTypeFailureIsolation() async throws {
        let store = try LocalLibraryStore.inMemory()
        let transport = MockSyncHTTPTransport()
        SyncTestFixtures.populateLargeCatalog(
            on: transport,
            artistCount: 5,
            albumCount: 8,
            trackCount: 40,
            playlistCount: 3
        )
        let session = try SyncTestFixtures.makeSession()
        let scope = LibraryScope(session: session)
        let engine = LibrarySyncEngine(
            client: JellyfinClient(transport: transport),
            store: store,
            configuration: LibrarySyncConfiguration(pageSize: 20)
        )

        #expect(await engine.sync(session: session).outcome == .succeeded)

        // Delete 2 tracks and 2 albums on the server, but inject HTTP 500 for MusicAlbum only!
        transport.mutateCatalog { _, albums, tracks, _ in
            albums.removeLast(2)
            tracks.removeLast(2)
        }
        transport.enqueueFault(.httpStatus(500), key: "MusicAlbum:0")

        let report = await engine.sync(session: session)
        #expect(report.outcome == .partialFailure)
        #expect(report.failedTypes == [.albums])
        #expect(report.completedTypes == [.artists, .playlists, .tracks])

        let counts = try await store.counts(for: scope)
        // Tracks reconciled deletions (40 -> 38), while failed Albums kept all 8 cached rows!
        #expect(counts.tracks == 38)
        #expect(counts.albums == 8)
        #expect(counts.artists == 5)
        #expect(counts.playlists == 3)
    }

    @Test("Complete refresh reconciles server edits, deletions, empty types, and search index")
    func serverEditsAndDeletionsReconciledAfterCompleteScan() async throws {
        let store = try LocalLibraryStore.inMemory()
        let transport = MockSyncHTTPTransport()
        SyncTestFixtures.populateLargeCatalog(
            on: transport,
            artistCount: 4,
            albumCount: 6,
            trackCount: 25,
            playlistCount: 2
        )
        let session = try SyncTestFixtures.makeSession()
        let scope = LibraryScope(session: session)
        let engine = LibrarySyncEngine(
            client: JellyfinClient(transport: transport),
            store: store,
            configuration: LibrarySyncConfiguration(pageSize: 10)
        )

        #expect(await engine.sync(session: session).outcome == .succeeded)
        #expect(try await store.searchTracks(scope: scope, query: "Joga").totalCount == 1)

        // Apply edits and deletions on server (including emptying playlists completely).
        transport.mutateCatalog { artists, albums, tracks, playlists in
            artists[0].name = "Björk Guðmundsdóttir"
            albums[0].title = "Homogenic (Remastered)"
            tracks[0].title = "Jóga (Live)"
            tracks[0].bitrate = 1_411_000
            tracks[0].normalizationGainDB = -1.5
            tracks.removeAll { $0.id == "trk-0024" || $0.id == "trk-0023" }
            playlists.removeAll()
        }

        let report = await engine.sync(session: session)
        #expect(report.outcome == .succeeded)
        #expect(report.typeStates[.tracks]?.staleRemovedCount == 2)
        #expect(report.typeStates[.playlists]?.staleRemovedCount == 2)

        let counts = try await store.counts(for: scope)
        #expect(counts == LibraryCounts(tracks: 23, albums: 6, artists: 4, playlists: 0))

        let editedTrack = try #require(try await store.fetchTracks(scope: scope).first(where: { $0.id == "trk-0000" }))
        #expect(editedTrack.title == "Jóga (Live)")
        #expect(editedTrack.bitrate == 1_411_000)
        #expect(editedTrack.normalizationGainDB == -1.5)

        // Deleted tracks are gone from both table and FTS5 search index.
        #expect(try await store.searchTracks(scope: scope, query: "Track 0024").totalCount == 0)
        // Edited titles and diacritic-insensitive search work immediately.
        #expect(try await store.searchTracks(scope: scope, query: "Joga Live").totalCount == 1)
        let libSearch = try await store.searchLibrary(scope: scope, query: "Homogenic Remastered")
        #expect(libSearch.albums.count == 1)
        #expect(libSearch.albums.first?.title == "Homogenic (Remastered)")
    }

    @Test("Scoping isolates users and servers while alternate addresses for the same server share one library")
    func serverAndUserIsolationPlusAlternateAddressReuse() async throws {
        let store = try LocalLibraryStore.inMemory()
        let transportA = MockSyncHTTPTransport()
        let transportB = MockSyncHTTPTransport()

        SyncTestFixtures.populateLargeCatalog(on: transportA, artistCount: 3, albumCount: 4, trackCount: 15, playlistCount: 1)
        SyncTestFixtures.populateLargeCatalog(on: transportB, artistCount: 2, albumCount: 2, trackCount: 5, playlistCount: 1)
        // Give transportB distinct titles for overlapping item IDs ("trk-0000") to verify zero cross-talk.
        transportB.mutateCatalog { _, _, tracks, _ in
            tracks[0].title = "User Two Secret Track"
        }

        let lanSessionUser1 = try SyncTestFixtures.makeSession(
            url: "http://192.0.2.10:8096/jf",
            serverID: "srv-shared",
            userID: "user-1"
        )
        let wanSessionUser1 = try SyncTestFixtures.makeSession(
            url: "https://remote.example.test/jellyfin",
            serverID: "srv-shared",
            userID: "user-1"
        )
        let sessionUser2 = try SyncTestFixtures.makeSession(
            url: "http://192.0.2.10:8096/jf",
            serverID: "srv-shared",
            userID: "user-2"
        )
        let otherServerUser1 = try SyncTestFixtures.makeSession(
            url: "https://other.example.test",
            serverID: "srv-other",
            userID: "user-1"
        )

        let engineA = LibrarySyncEngine(client: JellyfinClient(transport: transportA), store: store)
        let engineB = LibrarySyncEngine(client: JellyfinClient(transport: transportB), store: store)

        // Sync user-1 via LAN address, then refresh via WAN address -> same scope!
        #expect(await engineA.sync(session: lanSessionUser1).outcome == .succeeded)
        #expect(LibraryScope(session: lanSessionUser1) == LibraryScope(session: wanSessionUser1))
        #expect(await engineA.sync(session: wanSessionUser1).outcome == .succeeded)
        #expect(try await store.counts(for: LibraryScope(session: wanSessionUser1)).tracks == 15)

        // Sync user-2 on same server AND user-1 on another server.
        #expect(await engineB.sync(session: sessionUser2).outcome == .succeeded)
        #expect(await engineB.sync(session: otherServerUser1).outcome == .succeeded)

        // Verify strict isolation across reads and FTS5 search.
        let scope1 = LibraryScope(session: lanSessionUser1)
        let scope2 = LibraryScope(session: sessionUser2)
        let scopeOther = LibraryScope(session: otherServerUser1)

        #expect(try await store.counts(for: scope1).tracks == 15)
        #expect(try await store.counts(for: scope2).tracks == 5)
        #expect(try await store.counts(for: scopeOther).tracks == 5)
        #expect(try await store.searchTracks(scope: scope1, query: "Secret").totalCount == 0)
        #expect(try await store.searchTracks(scope: scope2, query: "Secret").totalCount == 1)

        // Clearing user-1 on sign-out must not touch user-2 or other server.
        try await store.clearScope(scope1)
        #expect(try await store.counts(for: scope1).isEmpty)
        #expect(try await store.searchTracks(scope: scope1, query: "Joga").totalCount == 0)
        #expect(try await store.counts(for: scope2).tracks == 5)
        #expect(try await store.counts(for: scopeOther).tracks == 5)
    }

    @Test("Cancellation mid-scan stops promptly without deleting stale records")
    func cancellationPreservesExistingLibrary() async throws {
        let store = try LocalLibraryStore.inMemory()
        let transport = MockSyncHTTPTransport()
        SyncTestFixtures.populateLargeCatalog(
            on: transport,
            artistCount: 4,
            albumCount: 6,
            trackCount: 300,
            playlistCount: 2
        )
        let session = try SyncTestFixtures.makeSession()
        let scope = LibraryScope(session: session)
        let engine = LibrarySyncEngine(
            client: JellyfinClient(transport: transport),
            store: store,
            configuration: LibrarySyncConfiguration(pageSize: 100)
        )

        // Complete initial sync.
        #expect(await engine.sync(session: session).outcome == .succeeded)
        #expect(try await store.counts(for: scope).tracks == 300)

        // Gate page 2 (StartIndex=100) of Audio so we can deterministically cancel mid-scan.
        let gate = AsyncStream<Void>.makeStream()
        let reached = AsyncStream<Void>.makeStream()
        transport.enqueueFault(
            .gate(gate.stream, onReached: {
                reached.continuation.yield(())
                reached.continuation.finish()
            }),
            key: "Audio:100"
        )

        let syncTask = Task {
            await engine.sync(session: session, trigger: .backgroundRefresh, itemTypes: [.tracks])
        }

        // Wait until page 2 request is in-flight, then cancel and unblock the gate.
        var reachedIter = reached.stream.makeAsyncIterator()
        _ = await reachedIter.next()
        syncTask.cancel()
        gate.continuation.finish()

        let report = await syncTask.value
        #expect(report.outcome == .cancelled)
        #expect(report.typeStates[.tracks]?.phase == .cancelled)
        // All 300 previously synced tracks must remain untouched!
        #expect(try await store.counts(for: scope).tracks == 300)
    }

    @Test("Overlapping scans of a scope cannot overwrite generation markers")
    func overlappingScansCannotPruneEachOthersRows() async throws {
        let session = try SyncTestFixtures.makeSession()
        let scope = LibraryScope(session: session)
        let store = try LocalLibraryStore.inMemory()
        let transport = MockSyncHTTPTransport()
        SyncTestFixtures.populateLargeCatalog(
            on: transport, artistCount: 1, albumCount: 1, trackCount: 4, playlistCount: 0
        )
        let client = JellyfinClient(transport: transport)
        let first = LibrarySyncEngine(client: client, store: store)
        let other = LibrarySyncEngine(client: client, store: store)

        let gate = AsyncStream<Void>.makeStream()
        let reached = AsyncStream<Void>.makeStream()
        transport.enqueueFault(.gate(gate.stream, onReached: {
            reached.continuation.yield(())
            reached.continuation.finish()
        }), key: "Audio:2")
        let scan = Task {
            await first.sync(session: session, itemTypes: [.tracks], pageSize: 2)
        }
        defer {
            scan.cancel()
            gate.continuation.finish()
        }
        var arrival = reached.stream.makeAsyncIterator()
        _ = await arrival.next()

        let competing = await other.sync(session: session, itemTypes: [.tracks], pageSize: 3)
        #expect(competing.outcome == .cancelled)
        #expect(try await store.counts(for: scope).tracks == 2)
        #expect(transport.recordedRequestURLs.count == 2)

        gate.continuation.finish()
        #expect(await scan.value.outcome == .succeeded)
        #expect(try await store.counts(for: scope).tracks == 4)
        #expect(await other.sync(session: session, itemTypes: [.tracks]).outcome == .succeeded)
        #expect(try await store.counts(for: scope).tracks == 4)
    }

    @Test("A delayed sync page preserves favorites confirmed during that scan, then accepts later server edits")
    func favoritesConfirmedDuringScan() async throws {
        let session = try SyncTestFixtures.makeSession()
        let scope = LibraryScope(session: session)
        let store = try LocalLibraryStore.inMemory()
        let transport = MockSyncHTTPTransport()
        SyncTestFixtures.populateLargeCatalog(
            on: transport, artistCount: 1, albumCount: 1, trackCount: 2, playlistCount: 1
        )
        let engine = LibrarySyncEngine(client: JellyfinClient(transport: transport), store: store)
        let initial = await engine.sync(session: session)
        try #require(initial.outcome == .succeeded)
        let tracks = try await store.fetchSyncedTracks(scope: scope)
        let albums = try await store.fetchAlbums(scope: scope)
        let artists = try await store.fetchArtists(scope: scope)
        let playlists = try await store.fetchPlaylists(scope: scope)
        let song = try #require(tracks.first)
        let album = try #require(albums.first)
        let artist = try #require(artists.first)
        let playlist = try #require(playlists.first)
        let targets: [(LibraryFavoriteTargetKind, String, Bool)] = [
            (.song, song.id, song.isFavorite), (.album, album.id, album.isFavorite),
            (.artist, artist.id, artist.isFavorite), (.playlist, playlist.id, playlist.isFavorite)
        ]

        try #require(await store.beginScan(scope: scope))
        for (kind, id, flag) in targets {
            let target = try #require(LibraryFavoriteTarget(kind: kind, itemID: id))
            try await store.updateFavorite(!flag, for: target, scope: scope)
        }
        try await store.upsertTracks(tracks, scope: scope, syncGeneration: "delayed")
        try await store.upsertAlbums(albums, scope: scope, syncGeneration: "delayed")
        try await store.upsertArtists(artists, scope: scope, syncGeneration: "delayed")
        try await store.upsertPlaylists(playlists, scope: scope, syncGeneration: "delayed")
        await store.endScan(scope: scope)
        #expect(try await store.fetchSyncedTracks(scope: scope).first?.isFavorite == !song.isFavorite)
        #expect(try await store.fetchAlbums(scope: scope).first?.isFavorite == !album.isFavorite)
        #expect(try await store.fetchArtists(scope: scope).first?.isFavorite == !artist.isFavorite)
        #expect(try await store.fetchPlaylists(scope: scope).first?.isFavorite == !playlist.isFavorite)

        let later = await engine.sync(session: session)
        #expect(later.outcome == .succeeded)
        #expect(try await store.fetchSyncedTracks(scope: scope).first?.isFavorite == song.isFavorite)
        #expect(try await store.fetchAlbums(scope: scope).first?.isFavorite == album.isFavorite)
        #expect(try await store.fetchArtists(scope: scope).first?.isFavorite == artist.isFavorite)
        #expect(try await store.fetchPlaylists(scope: scope).first?.isFavorite == playlist.isFavorite)
    }

    @Test("Cancellation after the terminal page preserves unseen rows and search entries")
    func cancelledBeforeReconciliation() async throws {
        let session = try SyncTestFixtures.makeSession()
        let scope = LibraryScope(session: session)
        let store = try LocalLibraryStore.inMemory()
        let transport = MockSyncHTTPTransport()
        SyncTestFixtures.populateLargeCatalog(
            on: transport, artistCount: 1, albumCount: 1, trackCount: 2, playlistCount: 0
        )
        let client = JellyfinClient(transport: transport)
        let engine = LibrarySyncEngine(client: client, store: store)
        #expect(await engine.sync(session: session, itemTypes: [.tracks]).outcome == .succeeded)
        transport.mutateCatalog { _, _, tracks, _ in tracks.removeFirst() }

        let reached = AsyncStream<Void>.makeStream()
        let gate = AsyncStream<Void>.makeStream()
        let scan = Task {
            await engine.sync(session: session, itemTypes: [.tracks]) { progress in
                guard progress.activeType == .tracks,
                      progress.typeStates[.tracks]?.pagesCompleted == 1 else { return }
                reached.continuation.yield(())
                reached.continuation.finish()
                var wait = gate.stream.makeAsyncIterator()
                _ = await wait.next()
            }
        }
        defer {
            scan.cancel()
            gate.continuation.finish()
        }
        var arrival = reached.stream.makeAsyncIterator()
        _ = await arrival.next()
        scan.cancel()
        gate.continuation.finish()
        #expect(await scan.value.outcome == .cancelled)
        #expect(try await store.searchTracks(scope: scope, query: "Joga").totalCount == 1)
        #expect(try await store.counts(for: scope).tracks == 2)

        #expect(await engine.sync(session: session, itemTypes: [.tracks]).outcome == .succeeded)
        #expect(try await store.searchTracks(scope: scope, query: "Joga").totalCount == 0)
        #expect(try await store.fetchTracks(scope: scope).map(\.id) == ["trk-0001"])
    }

    @Test("Indexed search handles punctuation, diacritics, multi-term queries, and pagination safely")
    func ftsSearchEdgeCasesAndPagination() async throws {
        let store = try LocalLibraryStore.inMemory()
        let transport = MockSyncHTTPTransport()
        SyncTestFixtures.populateLargeCatalog(
            on: transport,
            artistCount: 4,
            albumCount: 4,
            trackCount: 45,
            playlistCount: 2
        )
        let session = try SyncTestFixtures.makeSession()
        let scope = LibraryScope(session: session)
        let engine = LibrarySyncEngine(client: JellyfinClient(transport: transport), store: store)
        #expect(await engine.sync(session: session).outcome == .succeeded)

        // Punctuation / operator characters must never fail SQLite FTS5 syntax.
        let acdc = try await store.searchLibrary(scope: scope, query: "AC/DC")
        #expect(acdc.artists.contains(where: { $0.name == "AC/DC" }))

        let hostile = try await store.searchLibrary(scope: scope, query: "\"quoted\" * -NOT OR (test):^")
        #expect(hostile.tracks.isEmpty) // executes cleanly with zero error

        let blank = try await store.searchLibrary(scope: scope, query: "   ---   ")
        #expect(blank.isEmpty)

        // Paged track search.
        let page1 = try await store.searchTracks(scope: scope, query: "Track", limit: 10, offset: 0)
        let page2 = try await store.searchTracks(scope: scope, query: "Track", limit: 10, offset: 10)
        #expect(page1.totalCount == 44) // 45 tracks minus "Jóga"
        #expect(page1.tracks.count == 10)
        #expect(page1.hasMore == true)
        #expect(page2.tracks.count == 10)
        #expect(Set(page1.tracks.map(\.id)).isDisjoint(with: Set(page2.tracks.map(\.id))))
    }

    @Test("Playlist item pagination failure preserves existing playlists and entries while isolating other types")
    func playlistItemsFailurePreservesCache() async throws {
        let store = try LocalLibraryStore.inMemory()
        let transport = MockSyncHTTPTransport()
        SyncTestFixtures.populateLargeCatalog(
            on: transport,
            artistCount: 3,
            albumCount: 4,
            trackCount: 20,
            playlistCount: 2
        )
        let session = try SyncTestFixtures.makeSession()
        let scope = LibraryScope(session: session)
        let engine = LibrarySyncEngine(
            client: JellyfinClient(transport: transport),
            store: store,
            configuration: LibrarySyncConfiguration(pageSize: 2)
        )

        #expect(await engine.sync(session: session).outcome == .succeeded)
        let baselineEntries = try await store.fetchTracks(scope: scope, playlistID: "pl-00")
        #expect(baselineEntries.map(\.id) == ["trk-0000", "trk-0001", "trk-0000", "trk-0002"])

        // Inject failure on page 2 (StartIndex=2) of pl-00's playlist items while tracks/albums/artists stay healthy.
        transport.enqueueFault(.httpStatus(502), key: "playlistItems:pl-00:2")
        let report = await engine.sync(session: session)
        #expect(report.outcome == .partialFailure)
        #expect(report.failedTypes == [.playlists])
        #expect(report.completedTypes == [.artists, .albums, .tracks])

        // Existing playlists and pl-00's 4 entries must remain intact!
        #expect(try await store.counts(for: scope).playlists == 2)
        let preservedEntries = try await store.fetchTracks(scope: scope, playlistID: "pl-00")
        #expect(preservedEntries.map(\.id) == ["trk-0000", "trk-0001", "trk-0000", "trk-0002"])

        // A missing playlist should not prevent later ones from receiving their edits.
        transport.mutateCatalog { _, _, _, playlists in playlists[1].trackIDs = ["trk-0003"] }
        transport.enqueueFault(.httpStatus(404), key: "playlistItems:pl-00:0")
        let partial = await engine.sync(session: session, itemTypes: [.playlists])
        #expect(partial.failures.first?.code == .httpStatus(404))
        #expect(try await store.fetchTracks(scope: scope, playlistID: "pl-00") == baselineEntries)
        #expect(try await store.fetchTracks(scope: scope, playlistID: "pl-01").map(\.id) == ["trk-0003"])

        transport.mutateCatalog { _, _, _, playlists in playlists[1].trackIDs = ["trk-0004"] }
        transport.enqueueFault(.httpStatus(403), key: "playlistItems:pl-00:0")
        let forbidden = await engine.sync(session: session, itemTypes: [.playlists])
        #expect(forbidden.failures.first?.code == .httpStatus(403))
        #expect(try await store.fetchTracks(scope: scope, playlistID: "pl-01").map(\.id) == ["trk-0004"])

        // A complete listing can retire a deleted playlist despite another's inaccessible entries.
        transport.mutateCatalog { _, _, _, playlists in playlists.removeLast() }
        transport.enqueueFault(.httpStatus(403), key: "playlistItems:pl-00:0")
        let inaccessible = await engine.sync(session: session, itemTypes: [.playlists])
        #expect(inaccessible.failures.first?.code == .httpStatus(403))
        #expect(try await store.fetchPlaylists(scope: scope).map(\.id) == ["pl-00"])
        #expect(try await store.fetchTracks(scope: scope, playlistID: "pl-01").isEmpty)
        #expect(try await store.fetchTracks(scope: scope, playlistID: "pl-00") == baselineEntries)
        let metadata = try await store.syncMetadata(for: scope)
        let counts = try await store.counts(for: scope)
        #expect(engine.configuration.startupTrigger(counts: counts, metadata: metadata, syncOnStartup: true) == nil)
        #expect(engine.configuration.startupTrigger(counts: counts, metadata: metadata,
            syncOnStartup: true, now: Date().addingTimeInterval(3601)) == .startup)

        // The live server reports PlaylistItemId == Id even across page boundaries.
        let repeated = ["trk-0001", "trk-0000", "trk-0001", "trk-0002"]
        transport.mutateCatalog { _, _, _, playlists in playlists[0].trackIDs = repeated }
        for start in [0, 2] {
            transport.enqueueFault(.duplicatePlaylistEntryID("trk-0001"), key: "playlistItems:pl-00:\(start)")
        }
        #expect(await engine.sync(session: session, itemTypes: [.playlists]).outcome == .succeeded)
        let repeatedEntries = try await store.fetchTracks(scope: scope, playlistID: "pl-00")
        #expect(repeatedEntries.map(\.id) == repeated)

        // Repeated songs are valid. A repeated occurrence ID across pages indicates
        // a shifted list and must preserve the previous ordering until retry.
        let edited = ["trk-0002", "trk-0000", "trk-0001", "trk-0000"]
        transport.mutateCatalog { _, _, _, playlists in playlists[0].trackIDs = edited }
        transport.enqueueFault(.duplicatePlaylistEntryID("pli-pl-00-0"), key: "playlistItems:pl-00:2")
        transport.enqueueFault(.duplicatePlaylistEntryID("pli-pl-00-0"), key: "playlistItems:pl-00:2")
        let drifted = await engine.sync(session: session, itemTypes: [.playlists])
        #expect(drifted.failures.first?.code == .inconsistentPagination)
        #expect(try await store.fetchTracks(scope: scope, playlistID: "pl-00") == repeatedEntries)
        // A new, unique occurrence at the boundary can also signal a shifted list.
        for _ in 0..<2 {
            transport.enqueueFault(.duplicatePlaylistEntryID("new-occurrence"), key: "playlistItems:pl-00:2")
        }
        let shifted = await engine.sync(session: session, itemTypes: [.playlists])
        #expect(shifted.failures.first?.code == .inconsistentPagination)
        #expect(try await store.fetchTracks(scope: scope, playlistID: "pl-00") == repeatedEntries)
        // One transient shift restarts only this playlist at zero.
        transport.enqueueFault(.duplicatePlaylistEntryID("pli-pl-00-0"), key: "playlistItems:pl-00:2")
        let start = transport.recordedRequestURLs.count
        #expect(await engine.sync(session: session, itemTypes: [.playlists]).outcome == .succeeded)
        #expect(try await store.fetchTracks(scope: scope, playlistID: "pl-00").map(\.id) == edited)
        let requests = transport.recordedRequestURLs.dropFirst(start)
        #expect(requests.count == 5)
        #expect(requests.dropFirst().allSatisfy {
            $0.query?.contains("EnableImages=false") == true && $0.query?.contains("EnableUserData=false") == true
        })
    }

    @Test("Unauthorized 401 response produces sanitized error and preserves existing local cache")
    func unauthorizedResponseSanitizedAndSafe() async throws {
        let store = try LocalLibraryStore.inMemory()
        let transport = MockSyncHTTPTransport()
        SyncTestFixtures.populateLargeCatalog(
            on: transport,
            artistCount: 2,
            albumCount: 2,
            trackCount: 10,
            playlistCount: 1
        )
        let session = try SyncTestFixtures.makeSession()
        let scope = LibraryScope(session: session)
        let engine = LibrarySyncEngine(client: JellyfinClient(transport: transport), store: store)

        #expect(await engine.sync(session: session).outcome == .succeeded)

        transport.enqueueFault(.httpStatus(401), key: "Audio:0")
        let report = await engine.sync(session: session, itemTypes: [.tracks])
        #expect(report.outcome == .failed)
        let failure = try #require(report.failures.first)
        #expect(failure.code == .unauthorized)
        #expect(!failure.message.contains("secret-media-box.internal"))
        #expect(!failure.message.contains("super-secret-access-token"))
        #expect(try await store.counts(for: scope).tracks == 10)
    }
}

private struct CollectionSyncTransport: HTTPTransport {
    var duplicateSecondPage = false
    var secondMemberPageStatus = 200
    var replacementSnapshot = false
    var multipleSets = false

    func data(for request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        let url = try #require(request.url)
        #expect(url.path == "/music/jf/Users/usr-1/Items")
        #expect(request.value(forHTTPHeaderField: "Authorization") != nil)
        let query = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems ?? []
        func parameter(_ name: String) -> String? { query.first { $0.name == name }?.value }
        let offset = Int(parameter("StartIndex") ?? "") ?? -1
        var status = 200
        let result: String
        switch parameter("IncludeItemTypes") {
        case "Audio":
            result = """
            {"Items":[{"Id":"track","Name":"First","AlbumId":"A","Album":"January",
            "PremiereDate":"2022-05-04T00:00:00Z","UserData":{"PlayCount":2,"LastPlayedDate":"2026-07-07T07:07:07.0000000Z"}}],
            "StartIndex":0,"TotalRecordCount":1}
            """
        case "BoxSet":
            #expect(parameter("Recursive") == "true")
            if multipleSets {
                result = """
                {"Items":[{"Id":"first"},{"Id":"film"},{"Id":"third"},{"Id":"fourth"}],"StartIndex":0,"TotalRecordCount":4}
                """
                break
            }
            let title = replacementSnapshot ? "Winter" : "Season"
            result = """
            {"Items":[{"Id":"box","Name":"\(title)"}],"StartIndex":0,"TotalRecordCount":1}
            """
        case "MusicAlbum":
            #expect(parameter("Recursive") == "false")
            if multipleSets {
                let set = try #require(parameter("ParentId"))
                if set == "first" { try await Task.sleep(for: .milliseconds(30)) }
                result = set == "film"
                    ? #"{"Items":[],"StartIndex":0,"TotalRecordCount":0}"#
                    : #"{"Items":[{"Id":"album-\#(set)"}],"StartIndex":0,"TotalRecordCount":1}"#
                break
            }
            #expect(parameter("ParentId") == "box")
            if offset == 1 { status = secondMemberPageStatus }
            let secondMember = replacementSnapshot ? "C" : "B"
            let id = offset == 0 || duplicateSecondPage ? "A" : secondMember
            result = """
            {"Items":[{"Id":"\(id)","Name":"Album \(id)"}],"StartIndex":\(offset),"TotalRecordCount":2}
            """
        default:
            throw URLError(.unsupportedURL)
        }
        let response = try #require(HTTPURLResponse(url: url, statusCode: status, httpVersion: nil, headerFields: nil))
        return (Data(result.utf8), response)
    }

    func stream(for request: URLRequest) async throws -> HTTPResponseChunkStream {
        throw URLError(.unsupportedURL)
    }
}

@Suite struct LibraryActivitySyncTests {
    @Test func concurrentCollectionLookupsKeepOrderAndSkipMovieSets() async throws {
        let client = JellyfinClient(transport: CollectionSyncTransport(multipleSets: true))
        let collections = try await client.fetchAlbumCollections(session: SyncTestFixtures.makeSession())
        #expect(collections.map(\.id) == ["first", "third", "fourth"])
        #expect(collections.map(\.albumIDs) == [["album-first"], ["album-third"], ["album-fourth"]])
    }

    @Test func cachedDatesAndMembershipSurviveReopenAndRespectAccountBoundaries() async throws {
        let session = try SyncTestFixtures.makeSession()
        let scope = LibraryScope(session: session)
        let other = LibraryScope(serverID: scope.serverID, userID: "different")
        let client = JellyfinClient(transport: CollectionSyncTransport())
        let tracks = try await client.fetchTracksPage(session: session, startIndex: 0, limit: 50).items
        let track = try #require(tracks.first)
        #expect(track.track.trackNumber == 0)
        #expect(track.lastPlayedDate == "2026-07-07T07:07:07.0000000Z")
        #expect(track.releaseDate == "2022-05-04T00:00:00Z")
        let collections = try await client.fetchAlbumCollections(session: session)
        #expect(collections == [SyncedAlbumCollection(id: "box", title: "Season", albumIDs: ["A", "B"])])
        let url = try SyncTestFixtures.makeTempDatabaseURL(prefix: "collections")
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        do {
            let store = try LocalLibraryStore(databasePath: url.path, maxMigrationVersion: 3)
            try await store.upsertTracks([SyncedTrack(track: track.track)], scope: scope, syncGeneration: "one")
            try await store.upsertTracks(tracks, scope: scope, syncGeneration: "two")
            try await store.replaceAlbumCollections(collections, scope: scope)
            #expect(try await store.fetchAlbumCollections(scope: other).isEmpty)
            try await store.replaceAlbumCollections(collections, scope: other)
        }
        let store = try LocalLibraryStore(databaseURL: url)
        let saved = try await store.fetchSyncedTracks(scope: scope)
        #expect(saved == tracks)
        let cached = try await store.fetchAlbumCollections(scope: scope)
        #expect(cached == collections)
        let catalog = PlaybackCatalog(tracks: saved, playlists: [], collections: cached)
        #expect(catalog.albumCollections.first?.albums.map(\.id) == ["jf:A"])
        #expect(catalog.syncedTracksByItemID["track"]?.playCount == 2)
        // Failing halfway through an atomic replacement must retain the old collection.
        await #expect(throws: LocalLibraryStoreError.self) {
            try await store.replaceAlbumCollections(collections + collections, scope: scope)
        }
        #expect(try await store.fetchAlbumCollections(scope: scope) == collections)
        try await store.clearScope(scope)
        #expect(try await store.fetchAlbumCollections(scope: scope).isEmpty)
        #expect(try await store.fetchAlbumCollections(scope: other) == collections)
    }

    @Test func collectionScanRejectsShiftedMemberPages() async throws {
        let client = JellyfinClient(transport: CollectionSyncTransport(duplicateSecondPage: true))
        let session = try SyncTestFixtures.makeSession()
        await #expect(throws: LibrarySyncAPIError.code(.invalidResponse)) {
            _ = try await client.fetchAlbumCollections(session: session)
        }
    }

    @Test(arguments: [206, 503])
    func incompleteCollectionScanKeepsSnapshotUntilRetry(status: Int) async throws {
        let session = try SyncTestFixtures.makeSession()
        let scope = LibraryScope(session: session)
        let store = try LocalLibraryStore.inMemory()

        func refresh(_ transport: CollectionSyncTransport) async throws {
            let client = JellyfinClient(transport: transport)
            let collections = try await client.fetchAlbumCollections(session: session)
            try await store.replaceAlbumCollections(collections, scope: scope)
        }

        try await refresh(CollectionSyncTransport())
        let old = [SyncedAlbumCollection(id: "box", title: "Season", albumIDs: ["A", "B"])]
        #expect(try await store.fetchAlbumCollections(scope: scope) == old)

        let expectedError: LibrarySyncErrorCode = status == 206 ? .invalidResponse : .httpStatus(status)
        await #expect(throws: LibrarySyncAPIError.code(expectedError)) {
            try await refresh(CollectionSyncTransport(secondMemberPageStatus: status, replacementSnapshot: true))
        }
        #expect(try await store.fetchAlbumCollections(scope: scope) == old)

        let next = CollectionSyncTransport(replacementSnapshot: true)
        let expected = [SyncedAlbumCollection(id: "box", title: "Winter", albumIDs: ["A", "C"])]
        for _ in 0..<2 {
            try await refresh(next)
            #expect(try await store.fetchAlbumCollections(scope: scope) == expected)
        }
    }

    @Test func albumPlaybackOrderSurvivesUnnumberedAndTiedTitles() throws {
        func song(_ id: String, _ title: String, _ disc: Int, _ number: Int) -> SyncedTrack {
            SyncedTrack(track: JellyfinTrack(id: id, title: title, artist: "Orchestra", albumID: "a",
                                             albumTitle: "Suite", discNumber: disc, trackNumber: number, durationSeconds: 30))
        }
        let tracks = [song("last", "B", 2, 1), song("ten", "Take 10", 1, 0), song("two", "Take 2", 1, 0),
                      song("b", "Finale", 1, 1), song("a", "Finale", 1, 1)]
        for input in [tracks, Array(tracks.reversed())] {
            let catalog = PlaybackCatalog(tracks: input, playlists: [])
            let album = try #require(catalog.library.albums.first)
            let ids = album.songs.compactMap { $0.track.jellyfinID }
            #expect(ids == ["a", "b", "two", "ten", "last"])
            #expect(album.songs.map { catalog.tracksBySongID[$0.id]?.id } == ids.map(Optional.some))
        }
    }
}
