import Foundation
import os
import Testing
@testable import ToccataCore

// MARK: - Deterministic Mock Jellyfin Editing Server & Transport

private struct RecordedEditRequest: Sendable {
    let method: String
    let url: URL
    let path: String
    let queryItems: [URLQueryItem]
    let headers: [String: String]
    let body: Data?

    func queryValue(_ name: String) -> String? {
        queryItems.first(where: { $0.name.caseInsensitiveCompare(name) == .orderedSame })?.value
    }
}

private enum InjectedFault: Sendable {
    case passThrough
    case dropAfterCommit(URLError.Code)
    case httpStatusAfterCommit(Int)
    case dropBeforeCommit(URLError.Code)
    case partialPlaylistAddThenHTTP(appliedCount: Int, statusCode: Int)
    case redirectTo(String)
}

private final class MockJellyfinEditingServer: HTTPTransport, @unchecked Sendable {
    struct PlaylistRecord: Sendable {
        var id: String
        var name: String
        var overview: String?
        var isPublic: Bool
        var primaryImageTag: String?
        var genres: [String]
        var providerIDs: [String: String]
        var entries: [(entryID: String, trackID: String, title: String)]
    }

    struct CollectionRecord: Sendable {
        var id: String
        var name: String
        var overview: String?
        var primaryImageTag: String?
        var genres: [String]
        var albumIDs: [String]
    }

    struct MediaItemRecord: Sendable {
        let id: String
        let name: String
        let artist: String?
        let type: String
        let year: Int?
    }

    private struct State: Sendable {
        var playlists: [String: PlaylistRecord] = [:]
        var playlistOrder: [String] = []
        var collections: [String: CollectionRecord] = [:]
        var collectionOrder: [String] = []
        var mediaItems: [String: MediaItemRecord] = [:]
        var nextPlaylistSeq = 1
        var nextCollectionSeq = 1
        var nextEntrySeq = 0
        var nextImageTagSeq = 1
        var legacyPlaylistEndpoints = false
        var omitLastInitialAlbum = false
        var requests: [RecordedEditRequest] = []
        var faultsByKey: [String: [InjectedFault]] = [:]
        var uploadedCoverBase64ByItem: [String: (mimeType: String, body: Data)] = [:]
    }

    private let state = OSAllocatedUnfairLock(initialState: State())
    let basePath: String

    init(basePath: String = "/jellyfin") {
        self.basePath = basePath
        state.withLock { state in
            state.mediaItems["track-1"] = MediaItemRecord(id: "track-1", name: "Opening", artist: "Artist A", type: "Audio", year: 2024)
            state.mediaItems["track-2"] = MediaItemRecord(id: "track-2", name: "Bridge", artist: "Artist A", type: "Audio", year: 2024)
            state.mediaItems["track-3"] = MediaItemRecord(id: "track-3", name: "Finale", artist: "Artist B", type: "Audio", year: 2024)
            state.mediaItems["album-1"] = MediaItemRecord(id: "album-1", name: "First Record", artist: "Artist A", type: "MusicAlbum", year: 2022)
            state.mediaItems["album-2"] = MediaItemRecord(id: "album-2", name: "Second Record", artist: "Artist B", type: "MusicAlbum", year: 2024)
            state.mediaItems["album-3"] = MediaItemRecord(id: "album-3", name: "Third Record", artist: "Artist C", type: "MusicAlbum", year: 2025)
        }
    }

    var requests: [RecordedEditRequest] {
        state.withLock { $0.requests }
    }

    func omitLastAlbumOnCreate() {
        state.withLock { $0.omitLastInitialAlbum = true }
    }

    func setLegacyPlaylistEndpoints(_ enabled: Bool) {
        state.withLock { $0.legacyPlaylistEndpoints = enabled }
    }

    func enqueueFault(_ fault: InjectedFault, forKey key: String) {
        state.withLock { $0.faultsByKey[key, default: []].append(fault) }
    }

    func seedPlaylist(
        id: String,
        name: String,
        isPublic: Bool = false,
        overview: String? = nil,
        primaryImageTag: String? = nil,
        genres: [String] = ["Electronic"],
        providerIDs: [String: String] = ["Custom": "KeepMe"],
        trackIDs: [String],
        useTrackIDsForOccurrences: Bool = false
    ) -> [String] {
        state.withLock { state in
            var entries: [(entryID: String, trackID: String, title: String)] = []
            for trackID in trackIDs {
                let entryID = useTrackIDsForOccurrences ? trackID : "PlaylistItem\(state.nextEntrySeq)"
                state.nextEntrySeq += 1
                let title = state.mediaItems[trackID]?.name ?? trackID
                entries.append((entryID, trackID, title))
            }
            state.playlists[id] = PlaylistRecord(
                id: id,
                name: name,
                overview: overview,
                isPublic: isPublic,
                primaryImageTag: primaryImageTag,
                genres: genres,
                providerIDs: providerIDs,
                entries: entries
            )
            if !state.playlistOrder.contains(id) {
                state.playlistOrder.append(id)
            }
            return entries.map(\.entryID)
        }
    }

    func seedCollection(
        id: String,
        name: String,
        overview: String? = nil,
        primaryImageTag: String? = nil,
        genres: [String] = ["Jazz"],
        albumIDs: [String]
    ) {
        state.withLock { state in
            state.collections[id] = CollectionRecord(
                id: id,
                name: name,
                overview: overview,
                primaryImageTag: primaryImageTag,
                genres: genres,
                albumIDs: albumIDs
            )
            if !state.collectionOrder.contains(id) {
                state.collectionOrder.append(id)
            }
        }
    }

    func playlist(id: String) -> PlaylistRecord? {
        state.withLock { $0.playlists[id] }
    }

    func allPlaylists() -> [PlaylistRecord] {
        state.withLock { state in
            state.playlistOrder.compactMap { state.playlists[$0] }
        }
    }

    func collection(id: String) -> CollectionRecord? {
        state.withLock { $0.collections[id] }
    }

    func uploadedCover(for itemID: String) -> (mimeType: String, body: Data)? {
        state.withLock { $0.uploadedCoverBase64ByItem[itemID] }
    }

    func data(for request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        guard let url = request.url else {
            throw HTTPTransportError.nonHTTPResponse
        }
        let method = (request.httpMethod ?? "GET").uppercased()
        let components = URLComponents(url: url, resolvingAgainstBaseURL: false)
        let recorded = RecordedEditRequest(
            method: method,
            url: url,
            path: url.path,
            queryItems: components?.queryItems ?? [],
            headers: request.allHTTPHeaderFields ?? [:],
            body: request.httpBody
        )
        state.withLock { $0.requests.append(recorded) }

        let relativePath: String
        if !basePath.isEmpty, url.path.hasPrefix(basePath) {
            relativePath = String(url.path.dropFirst(basePath.count))
        } else {
            relativePath = url.path
        }

        let faultKey = "\(method) \(relativePath)"
        let nextFault: InjectedFault? = state.withLock { state in
            guard var queue = state.faultsByKey[faultKey], !queue.isEmpty else { return nil }
            let first = queue.removeFirst()
            state.faultsByKey[faultKey] = queue
            return first
        }

        if case let .redirectTo(location) = nextFault {
            let response = HTTPURLResponse(
                url: url,
                statusCode: 302,
                httpVersion: nil,
                headerFields: ["Location": location]
            )!
            return (Data(), response)
        }
        if case let .dropBeforeCommit(code) = nextFault {
            throw URLError(code)
        }

        let (status, payload) = handle(
            method: method,
            relativePath: relativePath,
            recorded: recorded,
            fault: nextFault
        )

        if case let .dropAfterCommit(code) = nextFault {
            throw URLError(code)
        }
        if case let .httpStatusAfterCommit(errorStatus) = nextFault {
            let response = HTTPURLResponse(url: url, statusCode: errorStatus, httpVersion: nil, headerFields: nil)!
            return (Data(), response)
        }

        let response = HTTPURLResponse(url: url, statusCode: status, httpVersion: nil, headerFields: nil)!
        return (payload, response)
    }

    func stream(for request: URLRequest) async throws -> HTTPResponseChunkStream {
        let url = request.url ?? URL(string: "https://media.example.test")!
        let response = HTTPURLResponse(url: url, statusCode: 404, httpVersion: nil, headerFields: nil)!
        return HTTPResponseChunkStream(response: response, chunks: AsyncThrowingStream { $0.finish() })
    }

    // MARK: - Route Dispatch

    private func handle(
        method: String,
        relativePath: String,
        recorded: RecordedEditRequest,
        fault: InjectedFault?
    ) -> (Int, Data) {
        let segments = relativePath.split(separator: "/").map(String.init)

        // GET /Users/{userId}/Items
        if method == "GET", segments.count == 3, segments[0] == "Users", segments[2] == "Items" {
            let includeType = recorded.queryValue("IncludeItemTypes") ?? ""
            let parentID = recorded.queryValue("ParentId")
            return handleListUserItems(includeType: includeType, parentID: parentID)
        }

        // GET /Users/{userId}/Items/{itemId}
        if method == "GET", segments.count == 4, segments[0] == "Users", segments[2] == "Items" {
            return handleGetSingleItem(itemID: segments[3])
        }

        // POST /Playlists
        if method == "POST", segments == ["Playlists"] {
            return handleCreatePlaylist(recorded: recorded)
        }

        // GET /Playlists/{playlistId}
        if method == "GET", segments.count == 2, segments[0] == "Playlists" {
            let legacy = state.withLock { $0.legacyPlaylistEndpoints }
            if legacy { return (404, Data()) }
            return handleGetPlaylistDetails(playlistID: segments[1])
        }

        // POST /Playlists/{playlistId}
        if method == "POST", segments.count == 2, segments[0] == "Playlists" {
            let legacy = state.withLock { $0.legacyPlaylistEndpoints }
            if legacy { return (404, Data()) }
            return handleUpdatePlaylist(playlistID: segments[1], body: recorded.body)
        }

        // GET /Playlists/{playlistId}/Items
        if method == "GET", segments.count == 3, segments[0] == "Playlists", segments[2] == "Items" {
            return handleGetPlaylistItems(
                playlistID: segments[1], start: Int(recorded.queryValue("StartIndex") ?? "") ?? 0,
                limit: Int(recorded.queryValue("Limit") ?? "") ?? 500
            )
        }

        // POST /Playlists/{playlistId}/Items
        if method == "POST", segments.count == 3, segments[0] == "Playlists", segments[2] == "Items" {
            let ids = splitCSV(recorded.queryValue("Ids"))
            if case let .partialPlaylistAddThenHTTP(appliedCount, statusCode) = fault {
                _ = handleAddPlaylistItems(playlistID: segments[1], trackIDs: Array(ids.prefix(appliedCount)))
                return (statusCode, Data())
            }
            return handleAddPlaylistItems(playlistID: segments[1], trackIDs: ids)
        }

        // DELETE /Playlists/{playlistId}/Items
        if method == "DELETE", segments.count == 3, segments[0] == "Playlists", segments[2] == "Items" {
            let entryIDs = splitCSV(recorded.queryValue("EntryIds"))
            return handleRemovePlaylistItems(playlistID: segments[1], entryIDs: entryIDs)
        }

        // POST /Playlists/{playlistId}/Items/{entryId}/Move/{newIndex}
        if method == "POST", segments.count == 6, segments[0] == "Playlists", segments[2] == "Items", segments[4] == "Move",
           let newIndex = Int(segments[5]) {
            return handleMovePlaylistItem(playlistID: segments[1], entryID: segments[3], newIndex: newIndex)
        }

        // POST /Collections
        if method == "POST", segments == ["Collections"] {
            return handleCreateCollection(recorded: recorded)
        }

        // POST /Collections/{collectionId}/Items
        if method == "POST", segments.count == 3, segments[0] == "Collections", segments[2] == "Items" {
            let ids = splitCSV(recorded.queryValue("Ids"))
            return handleAddCollectionItems(collectionID: segments[1], albumIDs: ids)
        }

        // DELETE /Collections/{collectionId}/Items
        if method == "DELETE", segments.count == 3, segments[0] == "Collections", segments[2] == "Items" {
            let ids = splitCSV(recorded.queryValue("Ids"))
            return handleRemoveCollectionItems(collectionID: segments[1], albumIDs: ids)
        }

        // POST /Items/{itemId}/Images/Primary
        if method == "POST", segments.count == 4, segments[0] == "Items", segments[2] == "Images", segments[3] == "Primary" {
            return handleUploadCover(itemID: segments[1], recorded: recorded)
        }

        // DELETE /Items/{itemId}/Images/Primary
        if method == "DELETE", segments.count == 4, segments[0] == "Items", segments[2] == "Images", segments[3] == "Primary" {
            return handleDeleteCover(itemID: segments[1])
        }

        // POST /Items/{itemId}
        if method == "POST", segments.count == 2, segments[0] == "Items" {
            return handleUpdateItemMetadata(itemID: segments[1], body: recorded.body)
        }

        // DELETE /Items/{itemId}
        if method == "DELETE", segments.count == 2, segments[0] == "Items" {
            return handleDeleteItem(itemID: segments[1])
        }

        return (404, Data())
    }

    private func handleListUserItems(includeType: String, parentID: String?) -> (Int, Data) {
        state.withLock { state in
            let items: [[String: Any]]
            if includeType == "Playlist" {
                items = state.playlistOrder.compactMap { id in
                    guard let p = state.playlists[id] else { return nil }
                    return encodePlaylistItem(p)
                }
            } else if includeType == "BoxSet" {
                items = state.collectionOrder.compactMap { id in
                    guard let c = state.collections[id] else { return nil }
                    return encodeCollectionItem(c)
                }
            } else if includeType == "MusicAlbum", let parentID, let collection = state.collections[parentID] {
                items = collection.albumIDs.map { albumID in
                    let media = state.mediaItems[albumID]
                    var dict: [String: Any] = [
                        "Id": albumID,
                        "Name": media?.name ?? albumID,
                        "Type": "MusicAlbum"
                    ]
                    if let artist = media?.artist { dict["AlbumArtist"] = artist }
                    if let year = media?.year { dict["ProductionYear"] = year }
                    return dict
                }
            } else {
                items = []
            }
            return jsonResponse(200, [
                "Items": items,
                "TotalRecordCount": items.count,
                "StartIndex": 0
            ])
        }
    }

    private func handleGetSingleItem(itemID: String) -> (Int, Data) {
        state.withLock { state in
            if let playlist = state.playlists[itemID] {
                return jsonResponse(200, encodePlaylistItem(playlist))
            }
            if let collection = state.collections[itemID] {
                return jsonResponse(200, encodeCollectionItem(collection))
            }
            if let media = state.mediaItems[itemID] {
                return jsonResponse(200, [
                    "Id": media.id,
                    "Name": media.name,
                    "Type": media.type
                ])
            }
            return (404, Data())
        }
    }

    private func handleGetPlaylistDetails(playlistID: String) -> (Int, Data) {
        state.withLock { state in
            guard let playlist = state.playlists[playlistID] else { return (404, Data()) }
            return jsonResponse(200, [
                "OpenAccess": playlist.isPublic,
                "ItemIds": playlist.entries.map(\.trackID)
            ])
        }
    }

    private func handleCreatePlaylist(recorded: RecordedEditRequest) -> (Int, Data) {
        let isLegacy = state.withLock { $0.legacyPlaylistEndpoints }
        if isLegacy && recorded.body != nil {
            return (415, Data())
        }

        let name: String
        let ids: [String]
        let isPublic: Bool

        if let body = recorded.body,
           let obj = (try? JSONSerialization.jsonObject(with: body)) as? [String: Any] {
            name = (obj["Name"] as? String) ?? ""
            ids = (obj["Ids"] as? [String]) ?? []
            isPublic = (obj["IsPublic"] as? Bool) ?? false
        } else {
            name = recorded.queryValue("Name") ?? ""
            ids = splitCSV(recorded.queryValue("Ids"))
            isPublic = false
        }

        let createdID: String = state.withLock { state in
            let id = "pl-\(state.nextPlaylistSeq)"
            state.nextPlaylistSeq += 1
            var entries: [(entryID: String, trackID: String, title: String)] = []
            for trackID in ids {
                let entryID = "PlaylistItem\(state.nextEntrySeq)"
                state.nextEntrySeq += 1
                entries.append((entryID, trackID, state.mediaItems[trackID]?.name ?? trackID))
            }
            state.playlists[id] = PlaylistRecord(
                id: id,
                name: name,
                overview: nil,
                isPublic: isPublic,
                primaryImageTag: nil,
                genres: [],
                providerIDs: [:],
                entries: entries
            )
            state.playlistOrder.append(id)
            return id
        }
        return jsonResponse(200, ["Id": createdID])
    }

    private func handleUpdatePlaylist(playlistID: String, body: Data?) -> (Int, Data) {
        guard let body,
              let obj = (try? JSONSerialization.jsonObject(with: body)) as? [String: Any]
        else {
            return (400, Data())
        }
        let updatedName = obj["Name"] as? String
        let updatedPublic = obj["IsPublic"] as? Bool
        let updatedIDs = obj["Ids"] as? [String]
        let ok: Bool = state.withLock { state in
            guard var playlist = state.playlists[playlistID] else { return false }
            if let updatedName {
                playlist.name = updatedName
            }
            if let updatedPublic {
                playlist.isPublic = updatedPublic
            }
            if let updatedIDs {
                playlist.entries = updatedIDs.map { id in
                    (entryID: id, trackID: id, title: state.mediaItems[id]?.name ?? id)
                }
            }
            state.playlists[playlistID] = playlist
            return true
        }
        return (ok ? 204 : 404, Data())
    }

    private func handleGetPlaylistItems(playlistID: String, start: Int, limit: Int) -> (Int, Data) {
        state.withLock { state in
            guard let playlist = state.playlists[playlistID] else { return (404, Data()) }
            let items: [[String: Any]] = playlist.entries.dropFirst(start).prefix(limit).map { entry in
                [
                    "Id": entry.trackID,
                    "Name": entry.title,
                    "PlaylistItemId": entry.entryID,
                    "Type": "Audio"
                ]
            }
            return jsonResponse(200, [
                "Items": items,
                "TotalRecordCount": playlist.entries.count,
                "StartIndex": start
            ])
        }
    }

    private func handleAddPlaylistItems(playlistID: String, trackIDs: [String]) -> (Int, Data) {
        let ok: Bool = state.withLock { state in
            guard var playlist = state.playlists[playlistID] else { return false }
            for trackID in trackIDs {
                let entryID = "PlaylistItem\(state.nextEntrySeq)"
                state.nextEntrySeq += 1
                playlist.entries.append((entryID, trackID, state.mediaItems[trackID]?.name ?? trackID))
            }
            state.playlists[playlistID] = playlist
            return true
        }
        return (ok ? 204 : 404, Data())
    }

    private func handleRemovePlaylistItems(playlistID: String, entryIDs: [String]) -> (Int, Data) {
        let targetSet = Set(entryIDs)
        let ok: Bool = state.withLock { state in
            guard var playlist = state.playlists[playlistID] else { return false }
            playlist.entries.removeAll { targetSet.contains($0.entryID) }
            state.playlists[playlistID] = playlist
            return true
        }
        return (ok ? 204 : 404, Data())
    }

    private func handleMovePlaylistItem(playlistID: String, entryID: String, newIndex: Int) -> (Int, Data) {
        let ok: Bool = state.withLock { state in
            guard var playlist = state.playlists[playlistID],
                  let currentIndex = playlist.entries.firstIndex(where: { $0.entryID == entryID })
            else {
                return false
            }
            let moved = playlist.entries.remove(at: currentIndex)
            let clamped = min(max(0, newIndex), playlist.entries.count)
            playlist.entries.insert(moved, at: clamped)
            state.playlists[playlistID] = playlist
            return true
        }
        return (ok ? 204 : 404, Data())
    }

    private func handleCreateCollection(recorded: RecordedEditRequest) -> (Int, Data) {
        let name = recorded.queryValue("Name") ?? ""
        let ids = splitCSV(recorded.queryValue("Ids"))
        let createdID: String = state.withLock { state in
            let id = "col-\(state.nextCollectionSeq)"
            state.nextCollectionSeq += 1
            state.collections[id] = CollectionRecord(
                id: id,
                name: name,
                overview: nil,
                primaryImageTag: nil,
                genres: [],
                albumIDs: state.omitLastInitialAlbum ? Array(ids.dropLast()) : ids
            )
            state.collectionOrder.append(id)
            return id
        }
        return jsonResponse(200, ["Id": createdID])
    }

    private func handleAddCollectionItems(collectionID: String, albumIDs: [String]) -> (Int, Data) {
        let ok: Bool = state.withLock { state in
            guard var collection = state.collections[collectionID] else { return false }
            for albumID in albumIDs where !collection.albumIDs.contains(albumID) {
                collection.albumIDs.append(albumID)
            }
            state.collections[collectionID] = collection
            return true
        }
        return (ok ? 204 : 404, Data())
    }

    private func handleRemoveCollectionItems(collectionID: String, albumIDs: [String]) -> (Int, Data) {
        let removeSet = Set(albumIDs)
        let ok: Bool = state.withLock { state in
            guard var collection = state.collections[collectionID] else { return false }
            collection.albumIDs.removeAll { removeSet.contains($0) }
            state.collections[collectionID] = collection
            return true
        }
        return (ok ? 204 : 404, Data())
    }

    private func handleUploadCover(itemID: String, recorded: RecordedEditRequest) -> (Int, Data) {
        guard let body = recorded.body,
              let decoded = Data(base64Encoded: body),
              !decoded.isEmpty,
              let mime = recorded.headers["Content-Type"]
        else {
            return (400, Data())
        }
        let ok: Bool = state.withLock { state in
            let tag = "img-tag-\(state.nextImageTagSeq)"
            state.nextImageTagSeq += 1
            state.uploadedCoverBase64ByItem[itemID] = (mime, body)
            if var playlist = state.playlists[itemID] {
                playlist.primaryImageTag = tag
                state.playlists[itemID] = playlist
                return true
            }
            if var collection = state.collections[itemID] {
                collection.primaryImageTag = tag
                state.collections[itemID] = collection
                return true
            }
            return false
        }
        return (ok ? 204 : 404, Data())
    }

    private func handleDeleteCover(itemID: String) -> (Int, Data) {
        let ok: Bool = state.withLock { state in
            if var playlist = state.playlists[itemID] {
                playlist.primaryImageTag = nil
                state.playlists[itemID] = playlist
                return true
            }
            if var collection = state.collections[itemID] {
                collection.primaryImageTag = nil
                state.collections[itemID] = collection
                return true
            }
            return false
        }
        return (ok ? 204 : 404, Data())
    }

    private func handleUpdateItemMetadata(itemID: String, body: Data?) -> (Int, Data) {
        guard let body,
              let obj = (try? JSONSerialization.jsonObject(with: body)) as? [String: Any]
        else {
            return (400, Data())
        }
        let updatedName = obj["Name"] as? String
        let updatedOverview = obj["Overview"] as? String
        let updatedGenres = (obj["Genres"] as? [String]) ?? []
        let updatedProviderIDs = (obj["ProviderIds"] as? [String: String]) ?? [:]
        let ok: Bool = state.withLock { state in
            if var playlist = state.playlists[itemID] {
                if let updatedName { playlist.name = updatedName }
                playlist.overview = updatedOverview
                playlist.genres = updatedGenres
                playlist.providerIDs = updatedProviderIDs
                state.playlists[itemID] = playlist
                return true
            }
            if var collection = state.collections[itemID] {
                if let updatedName { collection.name = updatedName }
                collection.overview = updatedOverview
                collection.genres = updatedGenres
                state.collections[itemID] = collection
                return true
            }
            return false
        }
        return (ok ? 204 : 404, Data())
    }

    private func handleDeleteItem(itemID: String) -> (Int, Data) {
        let ok: Bool = state.withLock { state in
            if state.playlists.removeValue(forKey: itemID) != nil {
                state.playlistOrder.removeAll { $0 == itemID }
                return true
            }
            if state.collections.removeValue(forKey: itemID) != nil {
                state.collectionOrder.removeAll { $0 == itemID }
                return true
            }
            return false
        }
        return (ok ? 204 : 404, Data())
    }

    private func encodePlaylistItem(_ playlist: PlaylistRecord) -> [String: Any] {
        var dict: [String: Any] = [
            "Id": playlist.id,
            "Name": playlist.name,
            "Type": "Playlist",
            "OpenAccess": playlist.isPublic,
            "ChildCount": playlist.entries.count,
            "Genres": playlist.genres,
            "ProviderIds": playlist.providerIDs
        ]
        if let overview = playlist.overview { dict["Overview"] = overview }
        if let tag = playlist.primaryImageTag { dict["ImageTags"] = ["Primary": tag] }
        return dict
    }

    private func encodeCollectionItem(_ collection: CollectionRecord) -> [String: Any] {
        var dict: [String: Any] = [
            "Id": collection.id,
            "Name": collection.name,
            "Type": "BoxSet",
            "ChildCount": collection.albumIDs.count,
            "Genres": collection.genres
        ]
        if let overview = collection.overview { dict["Overview"] = overview }
        if let tag = collection.primaryImageTag { dict["ImageTags"] = ["Primary": tag] }
        return dict
    }

    private func splitCSV(_ raw: String?) -> [String] {
        guard let raw, !raw.isEmpty else { return [] }
        return raw.split(separator: ",").map(String.init)
    }

    private func jsonResponse(_ status: Int, _ object: Any) -> (Int, Data) {
        let data = (try? JSONSerialization.data(withJSONObject: object)) ?? Data()
        return (status, data)
    }
}

// MARK: - Fixtures

private func makeTestSession(
    rawURL: String = "https://music.example.test/jellyfin",
    serverID: String = "server-alpha-001",
    userID: String = "user-001",
    token: String = "secret-session-token-xyz"
) throws -> JellyfinSession {
    JellyfinSession(
        serverAddress: try JellyfinServerAddress(rawString: rawURL),
        serverID: serverID,
        serverName: "Test Jellyfin",
        serverVersion: "10.10.3",
        userID: userID,
        userName: "Listener",
        accessToken: token,
        deviceID: "device-test-1",
        deviceName: "Test Mac"
    )
}

private let samplePNGBytes = Data([0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A, 0x00, 0x00, 0x00, 0x0D])
private let sampleJPEGBytes = Data([0xFF, 0xD8, 0xFF, 0xE0, 0x00, 0x10, 0x4A, 0x46, 0x49, 0x46])

// MARK: - Tests

@Suite struct LibraryEditingTests {

    @Test func acknowledgedPlaylistWritesSurviveFailedRefresh() async throws {
        let server = MockJellyfinEditingServer()
        let coordinator = LibraryEditingCoordinator(
            client: JellyfinClient(transport: server), keyValueStore: InMemoryAccountKeyValueStore()
        )
        await coordinator.updateSession(try makeTestSession())
        let read = "GET /Playlists/pl-1/Items"
        server.enqueueFault(.dropBeforeCommit(.timedOut), forKey: read)
        let created = try await coordinator.createPlaylist(name: " Mix ", trackIDs: ["track-1"])
        #expect(created.snapshot == nil)
        #expect(await coordinator.lastUsedPlaylist()?.playlistTitle == "Mix")

        server.enqueueFault(.passThrough, forKey: read)
        server.enqueueFault(.dropBeforeCommit(.timedOut), forKey: read)
        let added = try await coordinator.addTracksToPlaylist(playlistID: created.playlistID, trackIDs: ["track-1"])
        #expect(added.snapshot == nil)
        #expect(added.addedEntryIDs.isEmpty)
        #expect(try await coordinator.fetchPlaylistsSummary().count == 1)
        let saved = try await coordinator.fetchPlaylistSnapshot(playlistID: created.playlistID)
        #expect(saved.entries.map(\.trackID) == ["track-1", "track-1"])
    }

    @Test func failedReconciliationDoesNotConfirmAnUnacknowledgedAdd() async throws {
        let server = MockJellyfinEditingServer()
        _ = server.seedPlaylist(id: "mix", name: "Mix", trackIDs: [])
        let coordinator = LibraryEditingCoordinator(
            client: JellyfinClient(transport: server), keyValueStore: InMemoryAccountKeyValueStore()
        )
        await coordinator.updateSession(try makeTestSession())
        let path = "/Playlists/mix/Items"
        server.enqueueFault(.passThrough, forKey: "GET " + path)
        server.enqueueFault(.dropAfterCommit(.networkConnectionLost), forKey: "POST " + path)
        server.enqueueFault(.dropBeforeCommit(.timedOut), forKey: "GET " + path)
        await #expect(throws: LibraryEditingError.self) {
            try await coordinator.addTracksToPlaylist(playlistID: "mix", trackIDs: ["track-1"])
        }
        #expect(await coordinator.lastUsedPlaylist() == nil)
        #expect(server.playlist(id: "mix")?.entries.count == 1)
    }

    @Test func acknowledgedCollectionWritesSurviveFailedRefresh() async throws {
        let server = MockJellyfinEditingServer()
        let coordinator = LibraryEditingCoordinator(
            client: JellyfinClient(transport: server), keyValueStore: InMemoryAccountKeyValueStore()
        )
        await coordinator.updateSession(try makeTestSession())
        let read = "GET /Users/user-001/Items/col-1"
        server.enqueueFault(.dropBeforeCommit(.timedOut), forKey: read)
        let created = try await coordinator.createCollection(name: "Records", albumIDs: ["album-1"])
        #expect(created.snapshot == nil)
        server.enqueueFault(.passThrough, forKey: read)
        server.enqueueFault(.dropBeforeCommit(.timedOut), forKey: read)
        let added = try await coordinator.addAlbumsToCollection(collectionID: created.collectionID, albumIDs: ["album-2"])
        #expect(added.snapshot == nil)
        let saved = try await coordinator.fetchCollectionSnapshot(collectionID: created.collectionID)
        #expect(saved.albums.map(\.albumID) == ["album-1", "album-2"])
    }

    @Test func createPublicPlaylistWithCustomCoverAndInitialTracks() async throws {
        let server = MockJellyfinEditingServer(basePath: "/jellyfin")
        let client = JellyfinClient(transport: server)
        let kv = InMemoryAccountKeyValueStore()
        let coordinator = LibraryEditingCoordinator(client: client, keyValueStore: kv)
        let session = try makeTestSession()
        _ = await coordinator.updateSession(session)

        let cover = try LibraryCoverImagePayload(data: samplePNGBytes)
        let result = try await coordinator.createPlaylist(
            name: "Late Night Drives",
            trackIDs: ["track-1", "track-2"],
            isPublic: true,
            overview: "Synth and ambient cuts",
            coverImage: cover
        )

        #expect(result.coverUploaded)
        #expect(!result.reconciledAfterUncertainResponse)
        #expect(result.snapshot?.metadata.name == "Late Night Drives")
        #expect(result.snapshot?.metadata.isPublic == true)
        #expect(result.snapshot?.metadata.overview == "Synth and ambient cuts")
        #expect(result.snapshot?.metadata.primaryImageTag != nil)
        #expect(result.snapshot?.entries.map(\.trackID) == ["track-1", "track-2"])

        // Verify base path preservation and header-only auth across every request.
        for req in server.requests {
            #expect(req.path.hasPrefix("/jellyfin/"))
            let auth = req.headers["Authorization"] ?? ""
            #expect(auth.contains("MediaBrowser"))
            #expect(auth.contains("Token=\"secret-session-token-xyz\""))
            #expect(req.queryValue("api_key") == nil)
            #expect(req.queryValue("token") == nil)
        }

        // Verify cover uploaded as Base64 with matching MIME Content-Type.
        let uploaded = try #require(server.uploadedCover(for: result.playlistID))
        #expect(uploaded.mimeType == "image/png")
        #expect(Data(base64Encoded: uploaded.body) == samplePNGBytes)

        // Last-used playlist saved for active scope.
        let lastUsed = await coordinator.lastUsedPlaylist()
        #expect(lastUsed?.playlistID == result.playlistID)
        #expect(lastUsed?.playlistTitle == "Late Night Drives")
    }

    @Test func largeEditsKeepQueriesBoundedAndPreserveOccurrences() async throws {
        let server = MockJellyfinEditingServer()
        let client = JellyfinClient(transport: server)
        let session = try makeTestSession()
        let ids = (0..<251).map { String(format: "%032d", $0) }
        let tracks = ids + [ids[0]]
        server.setLegacyPlaylistEndpoints(true)
        let playlistID = try await client.createPlaylist(
            session: session, name: "Box set", trackIDs: tracks, isPublic: false, overview: nil
        )
        let playlist = try #require(server.playlist(id: playlistID))
        #expect(playlist.entries.map(\.trackID) == tracks)
        try await client.removeEntriesFromPlaylist(
            session: session, playlistID: playlistID, entryIDs: playlist.entries.map(\.entryID)
        )
        #expect(server.playlist(id: playlistID)?.entries.isEmpty == true)
        try await client.addItemsToPlaylist(session: session, playlistID: playlistID, trackIDs: tracks)
        #expect(server.playlist(id: playlistID)?.entries.map(\.trackID) == tracks)

        let collectionID = try await client.createCollection(
            session: session, name: "Box set", albumIDs: ids, overview: nil
        )
        #expect(server.collection(id: collectionID)?.albumIDs == ids)
        try await client.removeAlbumsFromCollection(session: session, collectionID: collectionID, albumIDs: ids)
        #expect(server.collection(id: collectionID)?.albumIDs == [])
        try await client.addAlbumsToCollection(session: session, collectionID: collectionID, albumIDs: ids)
        #expect(server.collection(id: collectionID)?.albumIDs == ids)
        for request in server.requests {
            if let value = request.queryValue("Ids") ?? request.queryValue("EntryIds") {
                #expect(value.split(separator: ",").count <= 100)
                #expect(request.url.absoluteString.utf8.count < 8192)
            }
        }
    }

    @Test func longIDsRespectTheEncodedURLBudget() async throws {
        let server = MockJellyfinEditingServer()
        let client = JellyfinClient(transport: server)
        let session = try makeTestSession()
        let ids = (0..<90).map { String(repeating: "a", count: 100) + String($0) }
        let id = try await client.createCollection(session: session, name: "Large", albumIDs: ids, overview: nil)
        #expect(server.collection(id: id)?.albumIDs == ids)
        #expect(server.requests.count > 1)
        #expect(server.requests.allSatisfy { $0.url.absoluteString.utf8.count <= 7_168 })
    }

    @Test func interruptedLegacyPlaylistAppendDoesNotRecreatePlaylist() async throws {
        let server = MockJellyfinEditingServer()
        server.setLegacyPlaylistEndpoints(true)
        server.enqueueFault(.dropAfterCommit(.networkConnectionLost), forKey: "POST /Playlists/pl-1/Items")
        let coordinator = LibraryEditingCoordinator(
            client: JellyfinClient(transport: server), keyValueStore: InMemoryAccountKeyValueStore()
        )
        _ = await coordinator.updateSession(try makeTestSession())
        let tracks = Array(repeating: "track-1", count: 220)
        let result = try await coordinator.createPlaylist(name: "Box set", trackIDs: tracks)
        #expect(result.playlistID == "pl-1")
        #expect(result.memberWarning == .partialEdit(acknowledged: 100, total: 220))
        #expect(server.allPlaylists().count == 1)
        #expect(server.playlist(id: "pl-1")?.entries.count == 200)
    }

    @Test func interruptedCollectionAppendPreservesCreatedID() async throws {
        let server = MockJellyfinEditingServer()
        server.enqueueFault(.dropBeforeCommit(.notConnectedToInternet), forKey: "POST /Collections/col-1/Items")
        let coordinator = LibraryEditingCoordinator(
            client: JellyfinClient(transport: server), keyValueStore: InMemoryAccountKeyValueStore()
        )
        _ = await coordinator.updateSession(try makeTestSession())
        let albums = (0..<150).map { "album-\($0)" }
        let result = try await coordinator.createCollection(name: "Box set", albumIDs: albums)
        #expect(result.collectionID == "col-1")
        #expect(result.memberWarning == .partialEdit(acknowledged: 100, total: 150))
        #expect(server.requests.filter { $0.method == "POST" }.count == 2)
    }

    @Test func failedLaterBatchStopsWithoutReplayingAcceptedSongs() async throws {
        let server = MockJellyfinEditingServer()
        _ = server.seedPlaylist(id: "mix", name: "Mix", trackIDs: [])
        let key = "POST /Playlists/mix/Items"
        server.enqueueFault(.httpStatusAfterCommit(204), forKey: key)
        server.enqueueFault(.dropBeforeCommit(.notConnectedToInternet), forKey: key)
        let coordinator = LibraryEditingCoordinator(
            client: JellyfinClient(transport: server), keyValueStore: InMemoryAccountKeyValueStore()
        )
        _ = await coordinator.updateSession(try makeTestSession())
        let tracks = Array(repeating: "track-1", count: 250)
        await #expect(throws: LibraryEditingError.partialEdit(acknowledged: 100, total: 250)) {
            _ = try await coordinator.addTracksToPlaylist(playlistID: "mix", trackIDs: tracks)
        }
        #expect(server.playlist(id: "mix")?.entries.count == 100)
        #expect(server.requests.filter { $0.method == "POST" }.count == 2)
    }

    @Test func createPlaylistFallsBackToQueryParamsOnLegacyServer() async throws {
        let server = MockJellyfinEditingServer(basePath: "/jellyfin")
        server.setLegacyPlaylistEndpoints(true)
        let client = JellyfinClient(transport: server)
        let coordinator = LibraryEditingCoordinator(client: client, keyValueStore: InMemoryAccountKeyValueStore())
        _ = await coordinator.updateSession(try makeTestSession())

        let result = try await coordinator.createPlaylist(
            name: "Legacy Mix",
            trackIDs: ["track-1", "track-3"],
            isPublic: false
        )

        #expect(result.snapshot?.metadata.name == "Legacy Mix")
        #expect(result.snapshot?.entries.map(\.trackID) == ["track-1", "track-3"])
        let postCalls = server.requests.filter { $0.method == "POST" && $0.path == "/jellyfin/Playlists" }
        #expect(postCalls.count == 2)
        #expect(postCalls[0].body != nil)
        #expect(postCalls[1].queryValue("Name") == "Legacy Mix")
        #expect(postCalls[1].queryValue("Ids") == "track-1,track-3")
    }

    @Test func updatePlaylistMetadataPreservesTrackOrderAndUnrelatedFields() async throws {
        let server = MockJellyfinEditingServer(basePath: "/jellyfin")
        _ = server.seedPlaylist(
            id: "pl-edit",
            name: "Original",
            isPublic: false,
            overview: "Old notes",
            genres: ["Ambient", "Post-Rock"],
            providerIDs: ["External": "preserve-123"],
            trackIDs: ["track-1", "track-2", "track-1"]
        )
        let client = JellyfinClient(transport: server)
        let coordinator = LibraryEditingCoordinator(client: client, keyValueStore: InMemoryAccountKeyValueStore())
        _ = await coordinator.updateSession(try makeTestSession())

        let result = try await coordinator.updatePlaylistMetadata(
            playlistID: "pl-edit",
            name: "Renamed Mix",
            isPublic: true,
            overview: "Fresh notes"
        )

        #expect(result.snapshot?.metadata.name == "Renamed Mix")
        #expect(result.snapshot?.metadata.isPublic == true)
        #expect(result.snapshot?.metadata.overview == "Fresh notes")
        #expect(result.snapshot?.entries.map(\.trackID) == ["track-1", "track-2", "track-1"])

        // Ensure POST /Playlists/{id} did not send `Ids` (which would replace order/duplicates).
        let playlistPost = try #require(server.requests.first {
            $0.method == "POST" && $0.path == "/jellyfin/Playlists/pl-edit"
        })
        let bodyObj = try #require(playlistPost.body.flatMap {
            try? JSONSerialization.jsonObject(with: $0) as? [String: Any]
        })
        #expect(bodyObj["Ids"] == nil)
        #expect(bodyObj["IsPublic"] as? Bool == true)

        // Ensure read-modify-write POST /Items/{id} preserved Genres and ProviderIds.
        let stored = try #require(server.playlist(id: "pl-edit"))
        #expect(stored.genres == ["Ambient", "Post-Rock"])
        #expect(stored.providerIDs == ["External": "preserve-123"])
    }

    @Test func exactDuplicateOccurrenceDragReorderAndRemoval() async throws {
        let server = MockJellyfinEditingServer(basePath: "/jellyfin")
        let entryIDs = server.seedPlaylist(
            id: "pl-dup",
            name: "Duplicates",
            trackIDs: ["track-1", "track-2", "track-1"]
        )
        #expect(entryIDs.count == 3)
        let firstCopy = entryIDs[0]
        let middleTrack = entryIDs[1]
        let secondCopy = entryIDs[2]

        let client = JellyfinClient(transport: server)
        let coordinator = LibraryEditingCoordinator(client: client, keyValueStore: InMemoryAccountKeyValueStore())
        _ = await coordinator.updateSession(try makeTestSession())

        let initial = try await coordinator.fetchPlaylistSnapshot(playlistID: "pl-dup")
        // Simulate dragging the second copy (index 2) up before index 1 (SwiftUI destination = 1).
        let moves = PlaylistMoveCalculator.resolveSwiftUIMove(
            entries: initial.entries,
            fromOffsets: IndexSet(integer: 2),
            toOffset: 1
        )
        #expect(moves == [.init(entryID: secondCopy, fromIndex: 2, toIndex: 1)])

        let moveResult = try await coordinator.movePlaylistEntry(
            playlistID: "pl-dup",
            entryID: moves[0].entryID,
            toIndex: moves[0].toIndex
        )
        #expect(moveResult.snapshot?.entries.map(\.playlistItemID) == [firstCopy, secondCopy, middleTrack])
        #expect(moveResult.snapshot?.entries.map(\.trackID) == ["track-1", "track-1", "track-2"])

        // Now remove ONLY the first copy (`firstCopy`) while keeping `secondCopy`.
        let removeResult = try await coordinator.removePlaylistEntry(playlistID: "pl-dup", entryID: firstCopy)
        #expect(removeResult.snapshot?.entries.map(\.playlistItemID) == [secondCopy, middleTrack])
        #expect(removeResult.snapshot?.entries.map(\.trackID) == ["track-1", "track-2"])

        // Verify membership DELETE used EntryIds and NEVER called DELETE /Items/{trackId}.
        let deleteRequests = server.requests.filter { $0.method == "DELETE" }
        #expect(deleteRequests.count == 1)
        #expect(deleteRequests[0].path == "/jellyfin/Playlists/pl-dup/Items")
        #expect(deleteRequests[0].queryValue("EntryIds") == firstCopy)
        #expect(!server.requests.contains { $0.method == "DELETE" && $0.path.hasPrefix("/jellyfin/Items/") })
    }

    @Test func filteredDuplicateDragAndSortedRemovalRecoverDroppedResponses() async throws {
        let server = MockJellyfinEditingServer(basePath: "/jellyfin")
        _ = server.seedPlaylist(
            id: "pl-filtered", name: "Filtered",
            trackIDs: ["track-1", "unknown", "track-3", "track-2", "track-1"],
            useTrackIDsForOccurrences: true
        )
        let client = JellyfinClient(transport: server)
        let coordinator = LibraryEditingCoordinator(client: client, keyValueStore: InMemoryAccountKeyValueStore())
        _ = await coordinator.updateSession(try makeTestSession())
        let album = Album(
            id: "jf:album-1", artist: "Artist", title: "Record", year: "2024",
            tracks: [
                Album.Track(number: 1, title: "Zeta", duration: 200, jellyfinID: "track-1"),
                Album.Track(number: 2, title: "Alpha", duration: 180, jellyfinID: "track-2"),
                Album.Track(number: 3, title: "Excluded", duration: 180, jellyfinID: "track-3")
            ]
        )
        let songs = album.songs
        let catalog = ["track-1": songs[0], "track-2": songs[1], "track-3": songs[2]]
        let eligible: Set<Song.ID> = [songs[0].id, songs[1].id]
        let initial = try await coordinator.fetchPlaylistSnapshot(playlistID: "pl-filtered")
        let visible = PlaylistEditingOccurrence.resolve(
            entries: initial.entries, songsByTrackID: catalog, eligibleSongIDs: eligible
        )
        #expect(visible.map { $0.entry.position } == [0, 3, 4])
        let sorted = BrowseEngine.sortPlaylistSongs(visible.map(\.song), by: .title, direction: .ascending)
        #expect(sorted.map { visible[$0.originalIndex].entry.position } == [3, 0, 4])
        let play = try #require(BrowseEngine.playRequest(for: sorted, startingAt: 2))
        #expect(play.startIndex == 2)
        #expect(play.songs.map(\.title) == ["Alpha", "Zeta", "Zeta"])

        let move = try #require(PlaylistMoveCalculator.resolveVisibleMove(
            entries: visible.map(\.entry), from: 2, toSwiftUIDestination: 1
        ))
        #expect(move.fromIndex == 4)
        #expect(move.toIndex == 3)
        let write = "POST /Playlists/pl-filtered"
        server.enqueueFault(.dropBeforeCommit(.networkConnectionLost), forKey: write)
        server.enqueueFault(.dropAfterCommit(.networkConnectionLost), forKey: write)
        let moved = try await coordinator.movePlaylistEntry(playlistID: "pl-filtered", entryID: move.entryID, toIndex: move.toIndex)
        #expect(moved.reconciledAfterUncertainResponse)
        #expect(moved.snapshot?.entries.map(\.trackID) == ["track-1", "unknown", "track-3", "track-1", "track-2"])

        let movedVisible = PlaylistEditingOccurrence.resolve(
            entries: try #require(moved.snapshot).entries, songsByTrackID: catalog, eligibleSongIDs: eligible
        )
        let movedSorted = BrowseEngine.sortPlaylistSongs(movedVisible.map(\.song), by: .title, direction: .ascending)
        let selected = movedVisible[movedSorted[2].originalIndex].entry
        #expect(selected.position == 3)
        server.enqueueFault(.dropAfterCommit(.networkConnectionLost), forKey: write)
        let removed = try await coordinator.removePlaylistEntry(playlistID: "pl-filtered", entryID: selected.id)
        #expect(removed.reconciledAfterUncertainResponse)
        #expect(removed.snapshot?.entries.map(\.trackID) == ["track-1", "unknown", "track-3", "track-2"])
        #expect(server.requests.filter { $0.method == "POST" }.map(\.path) ==
                Array(repeating: "/jellyfin/Playlists/pl-filtered", count: 3))
    }

    @Test func failedCoverUploadPreservesNewContainersAndLastUsedPlaylist() async throws {
        let server = MockJellyfinEditingServer(basePath: "/jellyfin")
        let coordinator = LibraryEditingCoordinator(
            client: JellyfinClient(transport: server), keyValueStore: InMemoryAccountKeyValueStore()
        )
        _ = await coordinator.updateSession(try makeTestSession())
        let cover = try LibraryCoverImagePayload(data: samplePNGBytes)
        for id in ["pl-1", "col-1"] {
            for _ in 0..<2 {
                server.enqueueFault(.dropBeforeCommit(.networkConnectionLost), forKey: "POST /Items/\(id)/Images/Primary")
            }
        }

        let playlist = try await coordinator.createPlaylist(
            name: "Playlist", trackIDs: ["track-1"], isPublic: true, coverImage: cover
        )
        let collection = try await coordinator.createCollection(
            name: "Collection", albumIDs: ["album-1"], coverImage: cover
        )
        #expect(!playlist.coverUploaded)
        #expect(!collection.coverUploaded)
        #expect(playlist.snapshot?.entries.map(\.trackID) == ["track-1"])
        #expect(collection.snapshot?.albums.map(\.albumID) == ["album-1"])
        #expect(await coordinator.lastUsedPlaylist()?.playlistID == playlist.playlistID)
        #expect(server.allPlaylists().count == 1)
        #expect(server.requests.filter { $0.method == "POST" && $0.path == "/jellyfin/Collections" }.count == 1)
        #expect(server.uploadedCover(for: playlist.playlistID) == nil)
        #expect(server.uploadedCover(for: collection.collectionID) == nil)
    }

    @Test func unknownVisibilityCannotConfirmAnInterruptedPublicChange() {
        let metadata = ServerPlaylistMetadata(id: "playlist", name: "Road Trip")
        #expect(!LibraryEditingReconciler.isPlaylistMetadataApplied(
            after: metadata, requestedName: "Road Trip", requestedIsPublic: true, requestedOverview: nil
        ))
    }

    @Test func sortedPlaybackPreservedAfterDuplicateEdits() {
        let album = Album(
            id: "jf:album-1",
            artist: "Artist A",
            title: "First Record",
            year: "2024",
            tracks: [
                Album.Track(number: 1, title: "Zeta", duration: 200, jellyfinID: "track-1", artist: "Artist A"),
                Album.Track(number: 2, title: "Alpha", duration: 180, jellyfinID: "track-2", artist: "Artist A")
            ]
        )
        let zeta = album.songs[0]
        let alpha = album.songs[1]
        let editedPlaylist = Playlist(id: "pl-dup", title: "Duplicates", songs: [zeta, zeta, alpha])

        let playlistOrderItems = BrowseEngine.sortPlaylistTracks(editedPlaylist, by: .playlistOrder, direction: .ascending)
        #expect(playlistOrderItems.map(\.song.title) == ["Zeta", "Zeta", "Alpha"])
        let reqFromSecondCopy = BrowseEngine.playRequest(for: playlistOrderItems, startingAt: 1, source: .playlist("pl-dup"))
        #expect(reqFromSecondCopy?.startIndex == 1)
        #expect(reqFromSecondCopy?.songs.map(\.title) == ["Zeta", "Zeta", "Alpha"])

        let titleSorted = BrowseEngine.sortPlaylistTracks(editedPlaylist, by: .title, direction: .ascending)
        #expect(titleSorted.map(\.song.title) == ["Alpha", "Zeta", "Zeta"])
        #expect(titleSorted.map(\.originalIndex) == [2, 0, 1])
        let sortedPlay = BrowseEngine.playRequest(for: titleSorted, startingAt: 0, source: .playlist("pl-dup"))
        #expect(sortedPlay?.songs.map(\.title) == ["Alpha", "Zeta", "Zeta"])
    }

    @Test(arguments: [0, 1, 2])
    func successfulPlaylistAddCountsOnlyNewOccurrences(applied: Int) async throws {
        let server = MockJellyfinEditingServer(basePath: "/jellyfin")
        _ = server.seedPlaylist(id: "pl-1", name: "Road Trip", trackIDs: ["track-1"])
        server.enqueueFault(
            .partialPlaylistAddThenHTTP(appliedCount: applied, statusCode: 204),
            forKey: "POST /Playlists/pl-1/Items"
        )
        let coordinator = LibraryEditingCoordinator(
            client: JellyfinClient(transport: server), keyValueStore: InMemoryAccountKeyValueStore()
        )
        _ = await coordinator.updateSession(try makeTestSession())

        let requested = ["track-2", "track-2", "track-1"]
        let result = try await coordinator.addTracksToPlaylist(playlistID: "pl-1", trackIDs: requested)
        #expect(result.addedTrackIDs == Array(requested.prefix(applied)))
        #expect(result.alreadyPresentCount == 1)
        #expect(result.addedEntryIDs == result.snapshot?.entries.dropFirst().map(\.id))
        #expect(!result.reconciledAfterUncertainResponse)
        #expect(server.requests.filter { $0.method == "POST" }.count == 1)
    }

    @Test func reconcileLostResponseDuringDuplicateAddPreventsAccidentalThirdCopy() async throws {
        let server = MockJellyfinEditingServer(basePath: "/jellyfin")
        let initialEntries = server.seedPlaylist(
            id: "pl-1",
            name: "Road Trip",
            trackIDs: ["track-1", "track-2"]
        )
        // Server commits the duplicate add of `track-1` and then drops the connection.
        server.enqueueFault(.dropAfterCommit(.networkConnectionLost), forKey: "POST /Playlists/pl-1/Items")

        let client = JellyfinClient(transport: server)
        let coordinator = LibraryEditingCoordinator(client: client, keyValueStore: InMemoryAccountKeyValueStore())
        _ = await coordinator.updateSession(try makeTestSession())

        let result = try await coordinator.addTracksToPlaylist(playlistID: "pl-1", trackIDs: ["track-1"])
        #expect(result.reconciledAfterUncertainResponse)
        #expect(result.snapshot?.entries.map(\.trackID) == ["track-1", "track-2", "track-1"])
        #expect(result.addedEntryIDs.count == 1)
        #expect(!initialEntries.contains(result.addedEntryIDs[0]))

        // Crucial: POST /Playlists/pl-1/Items was sent ONCE (no accidental retry creating a 3rd copy).
        let addPosts = server.requests.filter { $0.method == "POST" && $0.path == "/jellyfin/Playlists/pl-1/Items" }
        #expect(addPosts.count == 1)
    }

    @Test func uncertainAddDoesNotReplayOnStaleRead() async throws {
        let server = MockJellyfinEditingServer(basePath: "/jellyfin")
        _ = server.seedPlaylist(id: "pl-1", name: "Road Trip", trackIDs: ["track-1"])
        // Drop BEFORE commit so server state is unchanged when reconciled.
        server.enqueueFault(.dropBeforeCommit(.timedOut), forKey: "POST /Playlists/pl-1/Items")

        let client = JellyfinClient(transport: server)
        let coordinator = LibraryEditingCoordinator(client: client, keyValueStore: InMemoryAccountKeyValueStore())
        _ = await coordinator.updateSession(try makeTestSession())

        await #expect(throws: LibraryEditingError.uncertainOutcomeUnresolved) {
            try await coordinator.addTracksToPlaylist(playlistID: "pl-1", trackIDs: ["track-1"])
        }
        let posts = server.requests.filter { $0.method == "POST" }
        #expect(posts.count == 1)
    }

    @Test func partialAddDoesNotReplayWhileServerMayStillBeWriting() async throws {
        let server = MockJellyfinEditingServer(basePath: "/jellyfin")
        _ = server.seedPlaylist(id: "pl-album", name: "Full Albums", trackIDs: ["track-1"])
        // Adding whole album [track-1, track-2, track-3]: server only commits first track before HTTP 503.
        server.enqueueFault(
            .partialPlaylistAddThenHTTP(appliedCount: 1, statusCode: 503),
            forKey: "POST /Playlists/pl-album/Items"
        )

        let client = JellyfinClient(transport: server)
        let coordinator = LibraryEditingCoordinator(client: client, keyValueStore: InMemoryAccountKeyValueStore())
        _ = await coordinator.updateSession(try makeTestSession())

        await #expect(throws: LibraryEditingError.partialEdit(acknowledged: 1, total: 3)) {
            try await coordinator.addTracksToPlaylist(playlistID: "pl-album", trackIDs: ["track-1", "track-2", "track-3"])
        }
        let posts = server.requests.filter { $0.method == "POST" }
        #expect(posts.count == 1)
    }

    @Test func reconcileLostResponseOnPlaylistMoveAndRemove() async throws {
        let server = MockJellyfinEditingServer(basePath: "/jellyfin")
        let entries = server.seedPlaylist(id: "pl-rec", name: "Reconcile", trackIDs: ["track-1", "track-2", "track-1"])
        server.enqueueFault(.dropAfterCommit(.timedOut), forKey: "POST /Playlists/pl-rec/Items/\(entries[2])/Move/0")
        server.enqueueFault(.httpStatusAfterCommit(504), forKey: "DELETE /Playlists/pl-rec/Items")

        let client = JellyfinClient(transport: server)
        let coordinator = LibraryEditingCoordinator(client: client, keyValueStore: InMemoryAccountKeyValueStore())
        _ = await coordinator.updateSession(try makeTestSession())

        let moved = try await coordinator.movePlaylistEntry(playlistID: "pl-rec", entryID: entries[2], toIndex: 0)
        #expect(moved.reconciledAfterUncertainResponse)
        #expect(moved.snapshot?.entries.map(\.playlistItemID) == [entries[2], entries[0], entries[1]])

        let removed = try await coordinator.removePlaylistEntry(playlistID: "pl-rec", entryID: entries[0])
        #expect(removed.reconciledAfterUncertainResponse)
        #expect(removed.snapshot?.entries.map(\.playlistItemID) == [entries[2], entries[1]])

        let movePosts = server.requests.filter { $0.path.contains("/Move/") }
        let removeDeletes = server.requests.filter { $0.method == "DELETE" && $0.path == "/jellyfin/Playlists/pl-rec/Items" }
        #expect(movePosts.count == 1)
        #expect(removeDeletes.count == 1)
    }

    @Test func reconcileLostResponseDuringPlaylistCreationAvoidsDuplicatePlaylist() async throws {
        let server = MockJellyfinEditingServer(basePath: "/jellyfin")
        server.enqueueFault(.dropAfterCommit(.networkConnectionLost), forKey: "POST /Playlists")

        let client = JellyfinClient(transport: server)
        let coordinator = LibraryEditingCoordinator(client: client, keyValueStore: InMemoryAccountKeyValueStore())
        _ = await coordinator.updateSession(try makeTestSession())

        let result = try await coordinator.createPlaylist(
            name: "No Duplicate Please",
            trackIDs: ["track-1"],
            isPublic: false, overview: "Lost"
        )
        #expect(result.overviewNotConfirmed)
        #expect(result.reconciledAfterUncertainResponse)
        #expect(server.allPlaylists().count == 1)
        #expect(result.snapshot?.entries.map(\.trackID) == ["track-1"])
        let createPosts = server.requests.filter { $0.method == "POST" && $0.path == "/jellyfin/Playlists" }
        #expect(createPosts.count == 1)
    }

    @Test func collectionCreationRepairsOnlyMissingInitialAlbums() async throws {
        let server = MockJellyfinEditingServer()
        server.omitLastAlbumOnCreate()
        let coordinator = LibraryEditingCoordinator(
            client: JellyfinClient(transport: server), keyValueStore: InMemoryAccountKeyValueStore()
        )
        _ = await coordinator.updateSession(try makeTestSession())
        let result = try await coordinator.createCollection(name: "Incomplete", albumIDs: ["album-1", "album-2"])
        #expect(result.snapshot?.albums.map(\.albumID) == ["album-1", "album-2"])
        let writes = server.requests.filter { $0.method == "POST" }
        #expect(writes.filter { $0.path == "/jellyfin/Collections" }.count == 1)
        let adds = writes.filter { $0.path == "/jellyfin/Collections/\(result.collectionID)/Items" }
        #expect(adds.map { $0.queryValue("Ids") } == ["album-2"])
    }

    @Test func collectionCreateMembershipReconciliationAndCoverOperations() async throws {
        let server = MockJellyfinEditingServer(basePath: "/jellyfin")
        let client = JellyfinClient(transport: server)
        let coordinator = LibraryEditingCoordinator(client: client, keyValueStore: InMemoryAccountKeyValueStore())
        _ = await coordinator.updateSession(try makeTestSession())

        // Create collection with initial album and custom JPEG cover.
        let cover = try LibraryCoverImagePayload(data: sampleJPEGBytes)
        let created = try await coordinator.createCollection(
            name: "Essential Vinyl",
            albumIDs: ["album-1"],
            overview: "Favorite pressings",
            coverImage: cover
        )
        #expect(created.coverUploaded)
        #expect(created.snapshot?.metadata.name == "Essential Vinyl")
        #expect(created.snapshot?.metadata.overview == "Favorite pressings")
        #expect(created.snapshot?.metadata.primaryImageTag != nil)
        #expect(created.snapshot?.albums.map(\.albumID) == ["album-1"])

        let uploaded = try #require(server.uploadedCover(for: created.collectionID))
        #expect(uploaded.mimeType == "image/jpeg")
        #expect(Data(base64Encoded: uploaded.body) == sampleJPEGBytes)

        // Adding an already-present album is an idempotent no-op (zero POST /Collections/{id}/Items calls).
        let alreadyResult = try await coordinator.addAlbumsToCollection(
            collectionID: created.collectionID,
            albumIDs: ["album-1"]
        )
        #expect(alreadyResult.changedAlbumIDs.isEmpty)
        #expect(alreadyResult.alreadySatisfiedAlbumIDs == ["album-1"])
        let addCallsBefore = server.requests.filter {
            $0.method == "POST" && $0.path == "/jellyfin/Collections/\(created.collectionID)/Items"
        }
        #expect(addCallsBefore.isEmpty)

        // Add album-2 with lost response after commit -> reconciles without retry.
        server.enqueueFault(
            .dropAfterCommit(.networkConnectionLost),
            forKey: "POST /Collections/\(created.collectionID)/Items"
        )
        let added = try await coordinator.addAlbumsToCollection(
            collectionID: created.collectionID,
            albumIDs: ["album-1", "album-2"]
        )
        #expect(added.reconciledAfterUncertainResponse)
        #expect(added.changedAlbumIDs == ["album-2"])
        #expect(added.snapshot?.albums.map(\.albumID) == ["album-1", "album-2"])

        let addCallsAfter = server.requests.filter {
            $0.method == "POST" && $0.path == "/jellyfin/Collections/\(created.collectionID)/Items"
        }
        #expect(addCallsAfter.count == 1)
        #expect(addCallsAfter[0].queryValue("Ids") == "album-2")

        // Remove album-1 with lost response after commit -> reconciles and NEVER calls DELETE /Items/{albumId}.
        server.enqueueFault(
            .httpStatusAfterCommit(502),
            forKey: "DELETE /Collections/\(created.collectionID)/Items"
        )
        let removed = try await coordinator.removeAlbumsFromCollection(
            collectionID: created.collectionID,
            albumIDs: ["album-1"]
        )
        #expect(removed.reconciledAfterUncertainResponse)
        #expect(removed.snapshot?.albums.map(\.albumID) == ["album-2"])
        #expect(!server.requests.contains { $0.method == "DELETE" && $0.path == "/jellyfin/Items/album-1" })

        // Remove custom cover with uncertain response after commit -> reconciles via nil primaryImageTag.
        server.enqueueFault(
            .dropAfterCommit(.timedOut),
            forKey: "DELETE /Items/\(created.collectionID)/Images/Primary"
        )
        let coverRemoved = try await coordinator.removeCover(itemID: created.collectionID, kind: .collection)
        #expect(coverRemoved.reconciledAfterUncertainResponse)
        #expect(coverRemoved.primaryImageTag == nil)
    }

    @Test func containerDeletionBlocksMediaItemsAndPermitsVerifiedContainers() async throws {
        let server = MockJellyfinEditingServer(basePath: "/jellyfin")
        _ = server.seedPlaylist(id: "pl-del", name: "Disposable", trackIDs: ["track-1"])
        server.seedCollection(id: "col-del", name: "Disposable Set", albumIDs: ["album-1"])

        let client = JellyfinClient(transport: server)
        let coordinator = LibraryEditingCoordinator(client: client, keyValueStore: InMemoryAccountKeyValueStore())
        _ = await coordinator.updateSession(try makeTestSession())

        // Refuses deleting an Audio track even if passed to deleteContainerItem(.playlist).
        await #expect(throws: LibraryEditingError.unsafeMediaDeletionBlocked) {
            _ = try await coordinator.deleteContainerItem(itemID: "track-1", kind: .playlist)
        }
        // Refuses deleting a MusicAlbum even if passed to deleteContainerItem(.collection).
        await #expect(throws: LibraryEditingError.unsafeMediaDeletionBlocked) {
            _ = try await coordinator.deleteContainerItem(itemID: "album-1", kind: .collection)
        }
        // Refuses kind mismatch (BoxSet passed as playlist).
        await #expect(throws: LibraryEditingError.unsafeMediaDeletionBlocked) {
            _ = try await coordinator.deleteContainerItem(itemID: "col-del", kind: .playlist)
        }
        #expect(server.requests.filter { $0.method == "DELETE" }.isEmpty)

        // Verified Playlist and BoxSet deletions succeed.
        _ = try await coordinator.deleteContainerItem(itemID: "pl-del", kind: .playlist)
        _ = try await coordinator.deleteContainerItem(itemID: "col-del", kind: .collection)
        #expect(server.playlist(id: "pl-del") == nil)
        #expect(server.collection(id: "col-del") == nil)
    }

    @Test func lastUsedPlaylistIsScopeIsolatedPreservedAcrossAddressSwitchAndWritesNoCredentials() async throws {
        let server = MockJellyfinEditingServer(basePath: "/jellyfin")
        _ = server.seedPlaylist(id: "pl-a", name: "User A Mix", trackIDs: [])
        _ = server.seedPlaylist(id: "pl-b", name: "User B Mix", trackIDs: [])

        let kv = InMemoryAccountKeyValueStore()
        let client = JellyfinClient(transport: server)
        let coordinator = LibraryEditingCoordinator(client: client, keyValueStore: kv)

        let sessionA1 = try makeTestSession(
            rawURL: "https://home.example.test/jellyfin",
            serverID: "srv-unique-secret-id",
            userID: "usr-alpha-secret-id",
            token: "tok-super-secret-A"
        )
        let sessionA2AltAddress = try makeTestSession(
            rawURL: "https://remote.example.test/jellyfin",
            serverID: "srv-unique-secret-id",
            userID: "usr-alpha-secret-id",
            token: "tok-super-secret-A"
        )
        let sessionB = try makeTestSession(
            rawURL: "https://home.example.test/jellyfin",
            serverID: "srv-unique-secret-id",
            userID: "usr-beta-secret-id",
            token: "tok-super-secret-B"
        )

        _ = await coordinator.updateSession(sessionA1)
        _ = try await coordinator.addTracksToPlaylist(playlistID: "pl-a", trackIDs: ["track-1"])
        #expect(await coordinator.lastUsedPlaylist()?.playlistID == "pl-a")

        // Alternate address switch for same (serverID, userID) preserves epoch and last-used playlist.
        let epochBefore = await coordinator.currentEpoch()
        await coordinator.updateSessionAddress(sessionA2AltAddress)
        #expect(await coordinator.currentEpoch() == epochBefore)
        #expect(await coordinator.lastUsedPlaylist()?.playlistID == "pl-a")

        // Verify persisted key-value storage never contains URLs, hosts, tokens, or raw server/user IDs.
        let keys = kv.allKeys(withPrefix: LastUsedPlaylistStore.keyPrefix)
        #expect(keys.count == 1)
        for key in keys {
            #expect(!key.contains("home.example.test"))
            #expect(!key.contains("srv-unique-secret-id"))
            #expect(!key.contains("usr-alpha-secret-id"))
            #expect(!key.contains("tok-super-secret"))
            if let data = kv.data(forKey: key), let raw = String(data: data, encoding: .utf8) {
                #expect(!raw.contains("home.example.test"))
                #expect(!raw.contains("tok-super-secret"))
                #expect(!raw.contains("srv-unique-secret-id"))
                #expect(!raw.contains("usr-alpha-secret-id"))
            }
        }

        // Switching to user B isolates last-used playlist.
        _ = await coordinator.updateSession(sessionB)
        #expect(await coordinator.lastUsedPlaylist() == nil)
        #expect(await coordinator.currentEpoch() > epochBefore)

        // Switching back to user A restores user A's last-used playlist; signing out purges it.
        _ = await coordinator.updateSession(sessionA1)
        #expect(await coordinator.lastUsedPlaylist()?.playlistID == "pl-a")

        await coordinator.handleSignOut(purgePersistedState: true)
        #expect(await coordinator.lastUsedPlaylist() == nil)
        #expect(kv.allKeys(withPrefix: LastUsedPlaylistStore.keyPrefix).isEmpty)

        // Writing while signed out fails cleanly with `.notConnected`.
        await #expect(throws: LibraryEditingError.notConnected) {
            _ = try await coordinator.addTracksToPlaylist(playlistID: "pl-a", trackIDs: ["track-1"])
        }
    }

    @Test func securityCrossOriginRedirectBlockedAndIDValidationAndErrorRedaction() async throws {
        let server = MockJellyfinEditingServer(basePath: "/jellyfin")
        _ = server.seedPlaylist(id: "pl-sec", name: "Secure", trackIDs: [])
        server.enqueueFault(
            .redirectTo("https://evil.other-origin.test/steal"),
            forKey: "POST /Playlists/pl-sec/Items"
        )

        let client = JellyfinClient(transport: server)
        let coordinator = LibraryEditingCoordinator(client: client, keyValueStore: InMemoryAccountKeyValueStore())
        let session = try makeTestSession(
            rawURL: "https://private-host.example.test/jellyfin",
            token: "secret-bearer-token-999"
        )
        _ = await coordinator.updateSession(session)

        do {
            _ = try await coordinator.addTracksToPlaylist(playlistID: "pl-sec", trackIDs: ["track-1"])
            Issue.record("Expected crossOriginRedirectBlocked")
        } catch let error as LibraryEditingError {
            #expect(error == .crossOriginRedirectBlocked)
            let description = error.localizedDescription
            #expect(!description.contains("private-host.example.test"))
            #expect(!description.contains("secret-bearer-token-999"))
            #expect(!description.contains("evil.other-origin.test"))
        }

        // Path traversal IDs are rejected before any request is sent.
        #expect(LibraryEditingIDResolver.rawJellyfinID(from: "../Items/audio-1") == nil)
        #expect(LibraryEditingIDResolver.rawJellyfinID(from: "track?api_key=leak") == nil)
        #expect(LibraryEditingIDResolver.rawJellyfinID(from: "jf:album-42") == "album-42")
    }

    @Test func searchableDestinationPickerRankingAndDiacritics() {
        let candidates: [LibraryEditingDestinationCandidate] = [
            .init(id: "1", title: "My Café Favorites", itemCount: 12),
            .init(id: "2", title: "Café", itemCount: 5),
            .init(id: "3", title: "Café Morning", itemCount: 8),
            .init(id: "4", title: "Decaf Beats", itemCount: 4),
            .init(id: "5", title: "Ambient Study", itemCount: 20)
        ]

        // Empty query puts last-used first, then alphabetical.
        let defaultOrder = LibraryEditingDestinationSearch.filter(candidates, query: "", prioritizingID: "5")
        #expect(defaultOrder.first?.id == "5")
        #expect(defaultOrder.dropFirst().map(\.id) == ["2", "3", "4", "1"])

        // Diacritic-insensitive search ranks exact > prefix > word-prefix > substring.
        let searchOrder = LibraryEditingDestinationSearch.filter(candidates, query: "cafe")
        #expect(searchOrder.map(\.id) == ["2", "3", "1"])
    }

    @Test func movingMultipleRowsPreservesEveryOccurrence() {
        let entries = (0..<5).map { ServerPlaylistEntry(playlistItemID: String($0), trackID: "same", position: $0) }
        for mask in 1..<32 {
            let selected = IndexSet(entries.indices.filter { mask & (1 << $0) != 0 })
            for destination in 0...entries.count {
                let moves = PlaylistMoveCalculator.resolveSwiftUIMove(entries: entries, fromOffsets: selected, toOffset: destination)
                var actual = entries.map(\.id)
                for move in moves {
                    let id = actual.remove(at: move.fromIndex)
                    #expect(id == move.entryID)
                    actual.insert(id, at: move.toIndex)
                }
                var expected = entries.indices.filter { !selected.contains($0) }.map(String.init)
                expected.insert(contentsOf: selected.map(String.init), at: destination - selected.filter { $0 < destination }.count)
                #expect(actual == expected)
            }
        }
    }

    @Test func unavailablePlaylistClearsLastUsedAndPaginationRetainsAllRows() async throws {
        let server = MockJellyfinEditingServer()
        let store = InMemoryAccountKeyValueStore()
        let coordinator = LibraryEditingCoordinator(client: JellyfinClient(transport: server), keyValueStore: store)
        let session = try makeTestSession()
        _ = await coordinator.updateSession(session)
        let tracks = (0...500).map { "track-\($0)" }
        _ = server.seedPlaylist(id: "large", name: "Large", trackIDs: tracks)
        let snapshot = try await coordinator.fetchPlaylistSnapshot(playlistID: "large")
        #expect(snapshot.entries.map(\.trackID) == tracks)
        #expect(server.requests.filter { $0.path.hasSuffix("/large/Items") }.count == 2)
        LastUsedPlaylistStore(store: store).save(.init(playlistID: "gone", playlistTitle: "Gone"), for: LibraryScope(session: session))
        await #expect(throws: LibraryEditingError.playlistUnavailable) {
            try await coordinator.addTracksToPlaylist(playlistID: "gone", trackIDs: ["track-1"])
        }
        #expect(await coordinator.lastUsedPlaylist() == nil)
    }

    @Test func uncertainCreateNeverReplaysAndPublicCreateNeverDowngrades() async throws {
        let server = MockJellyfinEditingServer()
        let coordinator = LibraryEditingCoordinator(client: JellyfinClient(transport: server), keyValueStore: InMemoryAccountKeyValueStore())
        _ = await coordinator.updateSession(try makeTestSession())
        server.enqueueFault(.dropBeforeCommit(.timedOut), forKey: "POST /Playlists")
        await #expect(throws: LibraryEditingError.uncertainOutcomeUnresolved) {
            try await coordinator.createPlaylist(name: "Delayed")
        }
        server.setLegacyPlaylistEndpoints(true)
        await #expect(throws: LibraryEditingError.httpStatus(415)) {
            try await coordinator.createPlaylist(name: "Public", isPublic: true)
        }
        #expect(server.allPlaylists().isEmpty)
        #expect(server.requests.filter { $0.method == "POST" }.count == 2)
    }

    @Test func swiftUIMoveIndexTranslationEdgeCases() {
        #expect(PlaylistMoveCalculator.finalIndex(from: 0, toSwiftUIDestination: 3, count: 4) == 2)
        #expect(PlaylistMoveCalculator.finalIndex(from: 3, toSwiftUIDestination: 0, count: 4) == 0)
        #expect(PlaylistMoveCalculator.finalIndex(from: 1, toSwiftUIDestination: 1, count: 4) == nil)
        #expect(PlaylistMoveCalculator.finalIndex(from: 1, toSwiftUIDestination: 2, count: 4) == nil)
        #expect(PlaylistMoveCalculator.finalIndex(from: 2, toSwiftUIDestination: 4, count: 4) == 3)
    }

    @Test func reconcileLostResponseDuringCollectionCreateAndCoverUpload() async throws {
        let server = MockJellyfinEditingServer(basePath: "/jellyfin")
        server.enqueueFault(.dropAfterCommit(.networkConnectionLost), forKey: "POST /Collections")

        let client = JellyfinClient(transport: server)
        let coordinator = LibraryEditingCoordinator(client: client, keyValueStore: InMemoryAccountKeyValueStore())
        _ = await coordinator.updateSession(try makeTestSession())

        let created = try await coordinator.createCollection(name: "Lost Ack Set", albumIDs: ["album-1"])
        #expect(created.reconciledAfterUncertainResponse)
        #expect(created.snapshot?.metadata.name == "Lost Ack Set")
        #expect(created.snapshot?.albums.map(\.albumID) == ["album-1"])
        let createCalls = server.requests.filter { $0.method == "POST" && $0.path == "/jellyfin/Collections" }
        #expect(createCalls.count == 1)

        // Upload cover with lost response after commit -> reconciles via new primaryImageTag, zero retry.
        server.enqueueFault(
            .dropAfterCommit(.timedOut),
            forKey: "POST /Items/\(created.collectionID)/Images/Primary"
        )
        let cover = try LibraryCoverImagePayload(data: samplePNGBytes)
        let uploaded = try await coordinator.uploadCover(itemID: created.collectionID, kind: .collection, image: cover)
        #expect(uploaded.reconciledAfterUncertainResponse)
        #expect(uploaded.primaryImageTag != nil)
        let coverCalls = server.requests.filter {
            $0.method == "POST" && $0.path == "/jellyfin/Items/\(created.collectionID)/Images/Primary"
        }
        #expect(coverCalls.count == 1)
    }

    @Test func moveMissingEntryReportsEntryNotFoundWithoutSendingMove() async throws {
        let server = MockJellyfinEditingServer(basePath: "/jellyfin")
        _ = server.seedPlaylist(id: "pl-stale", name: "Concurrent Edit", trackIDs: ["track-1", "track-2"])
        let client = JellyfinClient(transport: server)
        let coordinator = LibraryEditingCoordinator(client: client, keyValueStore: InMemoryAccountKeyValueStore())
        _ = await coordinator.updateSession(try makeTestSession())

        await #expect(throws: LibraryEditingError.entryNotFound) {
            _ = try await coordinator.movePlaylistEntry(
                playlistID: "pl-stale",
                entryID: "PlaylistItem999",
                toIndex: 0
            )
        }
        #expect(server.requests.filter { $0.path.contains("/Move/") }.isEmpty)
    }

    @Test func signOutDuringInFlightWriteRejectsStaleCompletionAndSkipsLastUsedPersistence() async throws {
        final class GatedTransport: HTTPTransport, @unchecked Sendable {
            let inner: MockJellyfinEditingServer
            private let gateLock = OSAllocatedUnfairLock<CheckedContinuation<Void, Never>?>(initialState: nil)
            private let enteredLock = OSAllocatedUnfairLock<CheckedContinuation<Void, Never>?>(initialState: nil)
            private let armedLock = OSAllocatedUnfairLock(initialState: false)

            init(inner: MockJellyfinEditingServer) {
                self.inner = inner
            }

            func armGate() {
                armedLock.withLock { $0 = true }
            }

            func waitUntilPOSTEntered() async {
                await withCheckedContinuation { cont in
                    enteredLock.withLock { $0 = cont }
                }
            }

            func releaseGate() {
                let cont = gateLock.withLock { c -> CheckedContinuation<Void, Never>? in
                    defer { c = nil }
                    return c
                }
                cont?.resume()
            }

            func data(for request: URLRequest) async throws -> (Data, HTTPURLResponse) {
                let shouldPause = request.httpMethod?.uppercased() == "POST"
                    && armedLock.withLock { armed -> Bool in
                        if armed {
                            armed = false
                            return true
                        }
                        return false
                    }
                if shouldPause {
                    let entered = enteredLock.withLock { c -> CheckedContinuation<Void, Never>? in
                        defer { c = nil }
                        return c
                    }
                    entered?.resume()
                    await withCheckedContinuation { cont in
                        gateLock.withLock { $0 = cont }
                    }
                }
                return try await inner.data(for: request)
            }

            func stream(for request: URLRequest) async throws -> HTTPResponseChunkStream {
                try await inner.stream(for: request)
            }
        }

        let server = MockJellyfinEditingServer(basePath: "/jellyfin")
        _ = server.seedPlaylist(id: "pl-race", name: "Race", trackIDs: ["track-1"])
        let gated = GatedTransport(inner: server)
        let kv = InMemoryAccountKeyValueStore()
        let coordinator = LibraryEditingCoordinator(
            client: JellyfinClient(transport: gated),
            keyValueStore: kv
        )
        _ = await coordinator.updateSession(try makeTestSession())
        gated.armGate()

        let editTask = Task {
            try await coordinator.addTracksToPlaylist(playlistID: "pl-race", trackIDs: ["track-2"])
        }

        await gated.waitUntilPOSTEntered()
        await coordinator.handleSignOut(purgePersistedState: true)
        gated.releaseGate()

        do {
            _ = try await editTask.value
            Issue.record("Expected staleSession error after sign-out mid-flight")
        } catch let error as LibraryEditingError {
            #expect(error == .staleSession)
        }
        #expect(kv.allKeys(withPrefix: LastUsedPlaylistStore.keyPrefix).isEmpty)
    }
}
