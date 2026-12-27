import Foundation

/// A single paginated Jellyfin library response.
public struct JellyfinLibraryPage<Item: Sendable>: Sendable {
    public let items: [Item]
    public let startIndex: Int?
    public let totalRecordCount: Int?

    public init(items: [Item], startIndex: Int?, totalRecordCount: Int?) {
        self.items = items
        self.startIndex = startIndex
        self.totalRecordCount = totalRecordCount
    }
}

/// Sanitized transport/decoding failure mapped to a `LibrarySyncErrorCode`.
public enum LibrarySyncAPIError: Error, Sendable, Equatable {
    case code(LibrarySyncErrorCode)
}

/// Paginated Jellyfin library endpoints extending the existing `JellyfinClient` without
/// modifying `JellyfinClient.swift`.
public extension JellyfinClient {

    func fetchArtistsPage(
        session: JellyfinSession,
        startIndex: Int,
        limit: Int
    ) async throws -> JellyfinLibraryPage<SyncedArtist> {
        let payload = try await fetchItemsPage(
            session: session,
            includeItemType: LibrarySyncItemType.artists.jellyfinIncludeItemType,
            fields: "Overview,Genres,DateCreated,SortName",
            startIndex: startIndex,
            limit: limit
        )
        let mapped = payload.Items.map { item in
            SyncedArtist(
                id: item.Id,
                name: item.displayName,
                sortName: item.SortName,
                overview: item.Overview,
                genres: item.Genres ?? [],
                isFavorite: item.UserData?.IsFavorite ?? false,
                dateCreated: item.DateCreated,
                primaryImageTag: item.ImageTags?.Primary
            )
        }
        return JellyfinLibraryPage(
            items: mapped,
            startIndex: payload.StartIndex,
            totalRecordCount: payload.TotalRecordCount
        )
    }

    func fetchAlbumsPage(
        session: JellyfinSession,
        startIndex: Int,
        limit: Int
    ) async throws -> JellyfinLibraryPage<SyncedAlbum> {
        let payload = try await fetchItemsPage(
            session: session,
            includeItemType: LibrarySyncItemType.albums.jellyfinIncludeItemType,
            fields: "Overview,Genres,DateCreated,SortName,ChildCount",
            startIndex: startIndex,
            limit: limit
        )
        let mapped = payload.Items.map { item in
            let artistName = item.AlbumArtist
                ?? item.AlbumArtists?.first?.Name
                ?? item.Artists?.first
                ?? item.ArtistItems?.first?.Name
                ?? "Unknown Artist"
            let artistID = item.AlbumArtists?.first?.Id ?? item.ArtistItems?.first?.Id
            let durationSeconds = item.RunTimeTicks.flatMap { $0 > 0 ? Double($0) / 10_000_000.0 : nil } ?? 0

            return SyncedAlbum(
                id: item.Id,
                title: item.displayName,
                sortName: item.SortName,
                artistID: artistID,
                artistName: artistName,
                productionYear: item.ProductionYear,
                overview: item.Overview,
                genres: item.Genres ?? [],
                isFavorite: item.UserData?.IsFavorite ?? false,
                childCount: item.ChildCount ?? item.RecursiveItemCount,
                durationSeconds: durationSeconds,
                dateCreated: item.DateCreated,
                primaryImageTag: item.ImageTags?.Primary
            )
        }
        return JellyfinLibraryPage(
            items: mapped,
            startIndex: payload.StartIndex,
            totalRecordCount: payload.TotalRecordCount
        )
    }

    func fetchTracksPage(
        session: JellyfinSession,
        startIndex: Int,
        limit: Int
    ) async throws -> JellyfinLibraryPage<SyncedTrack> {
        let payload = try await fetchItemsPage(
            session: session,
            includeItemType: LibrarySyncItemType.tracks.jellyfinIncludeItemType,
            fields: "MediaSources,Genres,DateCreated,SortName",
            startIndex: startIndex,
            limit: limit
        )
        let mapped = payload.Items.map { item in
            let mediaSource = item.MediaSources?.first
            let audioStream = mediaSource?.MediaStreams?.first(where: { $0.Type?.lowercased() == "audio" })
            let durationSeconds: Double
            if let ticks = item.RunTimeTicks ?? mediaSource?.RunTimeTicks, ticks > 0 {
                durationSeconds = Double(ticks) / 10_000_000.0
            } else {
                durationSeconds = 0
            }
            let artistName = item.Artists?.first
                ?? item.ArtistItems?.first?.Name
                ?? item.AlbumArtist
                ?? "Unknown Artist"
            let artistID = item.ArtistItems?.first?.Id ?? item.AlbumArtists?.first?.Id
            let albumTitle = item.Album ?? "Unknown Album"
            let albumID = item.AlbumId ?? "\((item.AlbumArtist ?? artistName).lowercased())::\(albumTitle.lowercased())"

            let jellyfinTrack = JellyfinTrack(
                id: item.Id,
                title: item.displayName,
                artist: artistName,
                albumID: albumID,
                albumTitle: albumTitle,
                productionYear: item.ProductionYear,
                discNumber: max(1, item.ParentIndexNumber ?? 1),
                trackNumber: max(0, item.IndexNumber ?? 0),
                durationSeconds: durationSeconds,
                mediaSourceID: mediaSource?.Id ?? item.Id,
                container: mediaSource?.Container ?? item.Container,
                codec: audioStream?.Codec,
                bitrate: audioStream?.BitRate ?? mediaSource?.Bitrate,
                sampleRate: audioStream?.SampleRate,
                channels: audioStream?.Channels,
                sizeBytes: mediaSource?.Size,
                normalizationGainDB: item.NormalizationGain
            )
            return SyncedTrack(
                track: jellyfinTrack,
                sortName: item.SortName,
                artistID: artistID,
                genres: item.Genres ?? [],
                isFavorite: item.UserData?.IsFavorite ?? false,
                playCount: item.UserData?.PlayCount ?? 0,
                hasExplicitUnplayedHistory: item.UserData?.PlayCount == 0 && item.UserData?.Played != true,
                lastPlayedDate: item.UserData?.LastPlayedDate,
                releaseDate: item.PremiereDate,
                dateCreated: item.DateCreated,
                primaryImageTag: item.ImageTags?.Primary
            )
        }
        return JellyfinLibraryPage(
            items: mapped,
            startIndex: payload.StartIndex,
            totalRecordCount: payload.TotalRecordCount
        )
    }

    func fetchPlaylistsPage(
        session: JellyfinSession,
        startIndex: Int,
        limit: Int
    ) async throws -> JellyfinLibraryPage<SyncedPlaylist> {
        let payload = try await fetchItemsPage(
            session: session,
            includeItemType: LibrarySyncItemType.playlists.jellyfinIncludeItemType,
            fields: "Overview,DateCreated,SortName,ChildCount",
            startIndex: startIndex,
            limit: limit
        )
        let mapped = payload.Items.map { item in
            let durationSeconds = item.RunTimeTicks.flatMap { $0 > 0 ? Double($0) / 10_000_000.0 : nil } ?? 0
            return SyncedPlaylist(
                id: item.Id,
                title: item.displayName,
                sortName: item.SortName,
                overview: item.Overview,
                isFavorite: item.UserData?.IsFavorite ?? false,
                itemCount: item.ChildCount ?? item.RecursiveItemCount ?? 0,
                durationSeconds: durationSeconds,
                dateCreated: item.DateCreated,
                primaryImageTag: item.ImageTags?.Primary,
                trackIDs: []
            )
        }
        return JellyfinLibraryPage(
            items: mapped,
            startIndex: payload.StartIndex,
            totalRecordCount: payload.TotalRecordCount
        )
    }

    func fetchPlaylistItemsPage(
        session: JellyfinSession,
        playlistID: String,
        startIndex: Int,
        limit: Int
    ) async throws -> JellyfinLibraryPage<SyncedPlaylistEntry> {
        let clampedLimit = max(1, min(limit, 1000))
        let clampedStart = max(0, startIndex)
        let queryItems: [URLQueryItem] = [
            URLQueryItem(name: "UserId", value: session.userID),
            URLQueryItem(name: "EnableImages", value: "false"),
            URLQueryItem(name: "EnableUserData", value: "false"),
            URLQueryItem(name: "StartIndex", value: String(clampedStart)),
            URLQueryItem(name: "Limit", value: String(clampedLimit))
        ]
        let url: URL
        do {
            url = try session.serverAddress.endpointURL(
                path: "/Playlists/\(playlistID)/Items",
                queryItems: queryItems
            )
        } catch {
            throw LibrarySyncAPIError.code(.invalidResponse)
        }

        let data = try await performAuthenticatedSyncGET(url: url, session: session, playlistEntries: true)
        let payload: SyncItemsEnvelope
        do {
            payload = try JSONDecoder().decode(SyncItemsEnvelope.self, from: data)
        } catch {
            throw LibrarySyncAPIError.code(.invalidResponse)
        }

        let entries = payload.Items.enumerated().map { idx, item in
            SyncedPlaylistEntry(
                playlistID: playlistID,
                position: clampedStart + idx,
                trackID: item.Id,
                playlistItemID: item.PlaylistItemId
            )
        }
        return JellyfinLibraryPage(
            items: entries,
            startIndex: payload.StartIndex,
            totalRecordCount: payload.TotalRecordCount
        )
    }

    /// A Jellyfin BoxSet may also contain movies. Resolve just the direct album
    /// members, and return a snapshot only once every page has been validated.
    func fetchAlbumCollections(session: JellyfinSession) async throws -> [SyncedAlbumCollection] {
        let sets = try await collectionItems(session: session, parentID: nil)
        // A failed member page still discards the entire snapshot. Limit concurrent
        // lookups, and preserve the original order regardless of response order.
        return try await withThrowingTaskGroup(of: (Int, SyncedAlbumCollection?).self) { group in
            var result = [SyncedAlbumCollection?](repeating: nil, count: sets.count)
            for (index, set) in sets.enumerated() {
                try Task.checkCancellation()
                if index >= 3, let (finished, collection) = try await group.next() {
                    result[finished] = collection
                }
                let id = set.Id, title = set.displayName
                group.addTask {
                    let members = try await self.collectionItems(session: session, parentID: id)
                    return (index, members.isEmpty ? nil : SyncedAlbumCollection(
                        id: id, title: title, albumIDs: members.map(\.Id)
                    ))
                }
            }
            for try await (index, collection) in group { result[index] = collection }
            return result.compactMap { $0 }
        }
    }

    private func collectionItems(session: JellyfinSession, parentID: String?) async throws -> [SyncItemDTO] {
        let limit = 200
        var collected: [SyncItemDTO] = []
        var seen = Set<String>()
        var total: Int?
        while true {
            try Task.checkCancellation()
            let page = try await fetchItemsPage(
                session: session, includeItemType: parentID == nil ? "BoxSet" : "MusicAlbum",
                fields: "SortName", startIndex: collected.count, limit: limit, parentID: parentID
            )
            guard page.StartIndex == nil || page.StartIndex == collected.count,
                  let count = page.TotalRecordCount, count >= collected.count + page.Items.count,
                  total == nil || count == total,
                  page.Items.allSatisfy({ !$0.Id.isEmpty && seen.insert($0.Id).inserted })
            else { throw LibrarySyncAPIError.code(.invalidResponse) }
            total = count
            collected += page.Items
            if collected.count == count { return collected }
            guard !page.Items.isEmpty else { throw LibrarySyncAPIError.code(.invalidResponse) }
        }
    }

    // MARK: - Private Request Helpers

    internal func confirmEmptyLibraryType(_ type: LibrarySyncItemType, session: JellyfinSession) async throws {
        let page = try await fetchItemsPage(
            session: session, includeItemType: type.jellyfinIncludeItemType, fields: "SortName", startIndex: 0, limit: 1
        )
        guard page.Items.isEmpty, page.TotalRecordCount == 0, (page.StartIndex ?? 0) == 0 else {
            throw LibrarySyncAPIError.code(.inconsistentPagination)
        }
    }

    private func fetchItemsPage(
        session: JellyfinSession,
        includeItemType: String,
        fields: String,
        startIndex: Int,
        limit: Int,
        parentID: String? = nil
    ) async throws -> SyncItemsEnvelope {
        let clampedLimit = max(1, min(limit, 1000))
        let clampedStart = max(0, startIndex)
        var queryItems: [URLQueryItem] = [
            URLQueryItem(name: "IncludeItemTypes", value: includeItemType),
            URLQueryItem(name: "Recursive", value: parentID == nil ? "true" : "false"),
            URLQueryItem(name: "Fields", value: fields),
            URLQueryItem(name: "SortBy", value: "SortName,DateCreated,Name"),
            URLQueryItem(name: "SortOrder", value: "Ascending"),
            URLQueryItem(name: "StartIndex", value: String(clampedStart)),
            URLQueryItem(name: "Limit", value: String(clampedLimit))
        ]
        if fields == "SortName" {
            // Box sets, their members and empty-scan confirmation need no user or image data.
            queryItems.append(URLQueryItem(name: "EnableImages", value: "false"))
            queryItems.append(URLQueryItem(name: "EnableUserData", value: "false"))
        } else {
            queryItems.append(URLQueryItem(name: "EnableImageTypes", value: "Primary"))
        }
        if let parentID { queryItems.append(URLQueryItem(name: "ParentId", value: parentID)) }
        let url: URL
        do {
            url = try session.serverAddress.endpointURL(
                path: "/Users/\(session.userID)/Items",
                queryItems: queryItems
            )
        } catch {
            throw LibrarySyncAPIError.code(.invalidResponse)
        }

        let data = try await performAuthenticatedSyncGET(url: url, session: session)
        do {
            return try JSONDecoder().decode(SyncItemsEnvelope.self, from: data)
        } catch {
            throw LibrarySyncAPIError.code(.invalidResponse)
        }
    }

    private func performAuthenticatedSyncGET(url: URL, session: JellyfinSession, playlistEntries: Bool = false) async throws -> Data {
        try Task.checkCancellation()

        var request = URLRequest(url: url)
        request.httpMethod = "GET"
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        for (key, value) in authHeaders(for: session) {
            request.setValue(value, forHTTPHeaderField: key)
        }

        let data: Data
        let response: HTTPURLResponse
        do {
            (data, response) = try await transport.data(for: request)
        } catch is CancellationError {
            throw CancellationError()
        } catch let urlError as URLError where urlError.code == .cancelled {
            throw CancellationError()
        } catch let transportError as HTTPTransportError {
            try Task.checkCancellation()
            switch transportError {
            case .cancelled:
                throw CancellationError()
            case let .httpStatus(code, _):
                throw LibrarySyncAPIError.code(Self.mapHTTPStatus(code, playlistEntries: playlistEntries))
            case .nonHTTPResponse, .crossOriginRedirectBlocked:
                throw LibrarySyncAPIError.code(.invalidResponse)
            }
        } catch {
            if Task.isCancelled {
                throw CancellationError()
            }
            throw LibrarySyncAPIError.code(.networkUnavailable)
        }

        try Task.checkCancellation()

        guard response.statusCode == 200 else {
            // These GETs request complete JSON envelopes and send no Range header.
            // A partial HTTP response cannot authorize reconciliation.
            if (200...299).contains(response.statusCode) {
                throw LibrarySyncAPIError.code(.invalidResponse)
            }
            throw LibrarySyncAPIError.code(Self.mapHTTPStatus(response.statusCode, playlistEntries: playlistEntries))
        }
        return data
    }

    private static func mapHTTPStatus(_ statusCode: Int, playlistEntries: Bool) -> LibrarySyncErrorCode {
        // A shared playlist can deny its entries even though the catalog is accessible.
        if playlistEntries && (statusCode == 403 || statusCode == 404) { return .httpStatus(statusCode) }
        switch statusCode {
        case 401, 403:
            return .unauthorized
        case 404:
            return .endpointNotFound
        default:
            return .httpStatus(statusCode)
        }
    }
}

// MARK: - Sync Wire DTOs

private struct SyncItemsEnvelope: Decodable {
    let Items: [SyncItemDTO]
    let TotalRecordCount: Int?
    let StartIndex: Int?
}

private struct SyncItemDTO: Decodable {
    struct NameIDPair: Decodable {
        let Id: String?
        let Name: String?
    }

    struct UserDataDTO: Decodable {
        let IsFavorite: Bool?
        let PlayCount: Int?
        let Played: Bool?
        let LastPlayedDate: String?
    }

    struct ImageTagsDTO: Decodable {
        let Primary: String?
    }

    struct MediaSourceDTO: Decodable {
        let Id: String?
        let Container: String?
        let Bitrate: Int?
        let Size: Int64?
        let RunTimeTicks: Int64?
        let MediaStreams: [MediaStreamDTO]?
    }

    struct MediaStreamDTO: Decodable {
        let `Type`: String?
        let Codec: String?
        let BitRate: Int?
        let SampleRate: Int?
        let Channels: Int?
    }

    let Id: String
    let Name: String?
    var displayName: String { Name ?? SortName ?? Id }
    let SortName: String?
    let Overview: String?
    let Album: String?
    let AlbumId: String?
    let AlbumArtist: String?
    let AlbumArtists: [NameIDPair]?
    let Artists: [String]?
    let ArtistItems: [NameIDPair]?
    let Genres: [String]?
    let ProductionYear: Int?
    let PremiereDate: String?
    let ParentIndexNumber: Int?
    let IndexNumber: Int?
    let ChildCount: Int?
    let RecursiveItemCount: Int?
    let RunTimeTicks: Int64?
    let Container: String?
    let NormalizationGain: Double?
    let DateCreated: String?
    let PlaylistItemId: String?
    let UserData: UserDataDTO?
    let ImageTags: ImageTagsDTO?
    let MediaSources: [MediaSourceDTO]?
}
