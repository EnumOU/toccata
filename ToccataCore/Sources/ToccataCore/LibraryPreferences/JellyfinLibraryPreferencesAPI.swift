import Foundation

/// Jellyfin favorites and multi-library membership endpoints extending `JellyfinClient`
/// using its existing `transport` and `authHeaders(for:)`.
///
/// Security guarantees:
/// - Sends access tokens exclusively via the `Authorization: MediaBrowser ...` HTTP header.
/// - Validates user and item identifiers to prevent path traversal or query injection.
/// - Blocks credential-bearing cross-origin 3xx redirects even on custom/mock transports.
/// - Never includes raw server URLs, hostnames, ports, or tokens in thrown errors.
public extension JellyfinClient {

    // MARK: - Favorites Sync

    /// Marks or unmarks a Jellyfin item (song, album, artist, or playlist) as favorite.
    ///
    /// - Uses `POST /Users/{userId}/FavoriteItems/{itemId}` when `isFavorite == true`.
    /// - Uses `DELETE /Users/{userId}/FavoriteItems/{itemId}` when `isFavorite == false`.
    /// - Returns the server-confirmed favorite boolean from `UserItemDataDto.IsFavorite` when present,
    ///   or `isFavorite` when the server replies with an empty 2xx body.
    func setFavorite(
        session: JellyfinSession,
        itemID: String,
        isFavorite: Bool
    ) async throws -> Bool {
        let safeID = try Self.validatedServerPathID(itemID)
        return try await playbackFavorites.change(session: session, itemID: safeID, requested: isFavorite) {
            try await self.writeFavorite(session: session, itemID: safeID, isFavorite: isFavorite)
        }
    }

    // Called while the guard owns this song. Repairs must not re-enter setFavorite.
    internal func writeFavorite(
        session: JellyfinSession,
        itemID: String,
        isFavorite: Bool,
        timeout: TimeInterval = 60
    ) async throws -> Bool {
        try Task.checkCancellation()

        let userID = try Self.validatedServerPathID(session.userID)
        let safeItemID = try Self.validatedServerPathID(itemID)

        let url: URL
        do {
            url = try session.serverAddress.endpointURL(
                path: "/Users/\(userID)/FavoriteItems/\(safeItemID)"
            )
        } catch {
            throw LibraryPreferencesError.invalidResponse
        }

        let data = try await performLibraryPreferencesRequest(
            url: url,
            method: isFavorite ? "POST" : "DELETE",
            session: session,
            timeout: timeout
        )

        if data.isEmpty {
            return isFavorite
        }

        let decoded: FavoriteUserDataDTO
        do {
            decoded = try JSONDecoder().decode(FavoriteUserDataDTO.self, from: data)
        } catch {
            throw LibraryPreferencesError.invalidResponse
        }

        return decoded.IsFavorite ?? isFavorite
    }

    internal func readPlaybackFavorite(session: JellyfinSession, itemID: String) async throws -> Bool? {
        let userID = try Self.validatedServerPathID(session.userID)
        let safeID = try Self.validatedServerPathID(itemID)
        let url = try session.serverAddress.endpointURL(
            path: "/UserItems/\(safeID)/UserData",
            queryItems: [URLQueryItem(name: "userId", value: userID)]
        )
        let data = try await performLibraryPreferencesRequest(
            url: url, method: "GET", session: session, timeout: 2
        )
        return try JSONDecoder().decode(FavoriteUserDataDTO.self, from: data).IsFavorite
    }

    /// Marks or unmarks a typed `LibraryFavoriteTarget` (song, album, artist, or playlist) as favorite.
    func setFavorite(
        session: JellyfinSession,
        target: LibraryFavoriteTarget,
        isFavorite: Bool
    ) async throws -> LibraryFavoriteSyncResult {
        let confirmed = try await setFavorite(
            session: session,
            itemID: target.itemID,
            isFavorite: isFavorite
        )
        return LibraryFavoriteSyncResult(
            target: target,
            isFavorite: confirmed,
            serverConfirmed: true
        )
    }

    // MARK: - Music Libraries & Paginated Membership

    /// Fetches all Jellyfin music libraries (`CollectionType == "music"`) visible to `session.userID`
    /// via `GET /Users/{userId}/Views`.
    func fetchMusicLibraries(
        session: JellyfinSession
    ) async throws -> [JellyfinMusicLibrary] {
        try Task.checkCancellation()

        let userID = try Self.validatedServerPathID(session.userID)
        let url: URL
        do {
            url = try session.serverAddress.endpointURL(path: "/Users/\(userID)/Views")
        } catch {
            throw LibraryPreferencesError.invalidResponse
        }

        let data = try await performLibraryPreferencesRequest(
            url: url,
            method: "GET",
            session: session
        )

        let payload: UserViewsEnvelopeDTO
        do {
            payload = try JSONDecoder().decode(UserViewsEnvelopeDTO.self, from: data)
        } catch {
            throw LibraryPreferencesError.invalidResponse
        }

        var libraries: [JellyfinMusicLibrary] = []
        var seenIDs = Set<String>()

        for item in payload.Items {
            let collectionType = item.CollectionType?
                .trimmingCharacters(in: .whitespacesAndNewlines)
                .lowercased() ?? ""
            guard collectionType == "music" else { continue }

            let trimmedID = item.Id.trimmingCharacters(in: .whitespacesAndNewlines)
            let trimmedName = item.Name.trimmingCharacters(in: .whitespacesAndNewlines)
            guard HomeItemIdentity.isSafeServerItemID(trimmedID),
                  !trimmedName.isEmpty,
                  seenIDs.insert(trimmedID).inserted
            else { continue }

            libraries.append(
                JellyfinMusicLibrary(
                    id: trimmedID,
                    name: trimmedName,
                    collectionType: collectionType,
                    childCount: item.ChildCount
                )
            )
        }

        return libraries
    }

    /// Safely paginates through all Audio item IDs contained in a single Jellyfin music library
    /// (`GET /Users/{userId}/Items?ParentId={libraryID}&IncludeItemTypes=Audio&Recursive=true`).
    ///
    /// Validates `StartIndex`, `TotalRecordCount` consistency, non-overrun, premature empty pages,
    /// and duplicate item IDs across pages. Only returns a complete set once every page succeeds.
    func fetchMusicLibraryTrackIDs(
        session: JellyfinSession,
        libraryID: String,
        pageSize: Int = 500
    ) async throws -> Set<String> {
        try Task.checkCancellation()

        let userID = try Self.validatedServerPathID(session.userID)
        let safeLibraryID = try Self.validatedServerPathID(libraryID)
        let clampedLimit = max(1, min(pageSize, 1000))
        let maxPages = 2000

        var collected = Set<String>()
        var offset = 0
        var expectedTotal: Int?
        var pagesFetched = 0

        while true {
            try Task.checkCancellation()

            guard pagesFetched < maxPages else {
                throw LibraryPreferencesError.inconsistentPagination
            }

            let queryItems: [URLQueryItem] = [
                URLQueryItem(name: "ParentId", value: safeLibraryID),
                URLQueryItem(name: "IncludeItemTypes", value: "Audio"),
                URLQueryItem(name: "Recursive", value: "true"),
                URLQueryItem(name: "EnableImages", value: "false"),
                URLQueryItem(name: "EnableUserData", value: "false"),
                URLQueryItem(name: "SortBy", value: "Id"),
                URLQueryItem(name: "SortOrder", value: "Ascending"),
                URLQueryItem(name: "StartIndex", value: String(offset)),
                URLQueryItem(name: "Limit", value: String(clampedLimit))
            ]

            let url: URL
            do {
                url = try session.serverAddress.endpointURL(
                    path: "/Users/\(userID)/Items",
                    queryItems: queryItems
                )
            } catch {
                throw LibraryPreferencesError.invalidResponse
            }

            let data = try await performLibraryPreferencesRequest(
                url: url,
                method: "GET",
                session: session
            )

            let payload: LibraryMembershipItemsEnvelopeDTO
            do {
                payload = try JSONDecoder().decode(LibraryMembershipItemsEnvelopeDTO.self, from: data)
            } catch {
                throw LibraryPreferencesError.invalidResponse
            }

            pagesFetched += 1

            if let reportedStart = payload.StartIndex, reportedStart != offset {
                throw LibraryPreferencesError.inconsistentPagination
            }

            if let reportedTotal = payload.TotalRecordCount {
                guard reportedTotal >= 0 else {
                    throw LibraryPreferencesError.inconsistentPagination
                }
                if let expectedTotal, reportedTotal != expectedTotal {
                    throw LibraryPreferencesError.inconsistentPagination
                }
                expectedTotal = reportedTotal
                guard offset + payload.Items.count <= reportedTotal else {
                    throw LibraryPreferencesError.inconsistentPagination
                }
            }

            for item in payload.Items {
                let trimmedID = item.Id.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !trimmedID.isEmpty, collected.insert(trimmedID).inserted else {
                    throw LibraryPreferencesError.inconsistentPagination
                }
            }

            offset += payload.Items.count

            if let expectedTotal {
                if offset == expectedTotal {
                    return collected
                }
                if payload.Items.isEmpty {
                    throw LibraryPreferencesError.inconsistentPagination
                }
            } else {
                if payload.Items.isEmpty || payload.Items.count < clampedLimit {
                    return collected
                }
            }
        }
    }

    /// Discovers all Jellyfin music libraries and reads complete paginated Audio membership
    /// for every library. Fails atomically without returning partial snapshots if any library fails.
    func fetchMusicLibraryMembership(
        session: JellyfinSession,
        pageSize: Int = 500,
        now: @Sendable () -> Date = Date.init
    ) async throws -> LibraryMembershipSnapshot {
        let libraries = try await fetchMusicLibraries(session: session)
        var trackIDsByLibraryID: [String: Set<String>] = [:]
        trackIDsByLibraryID.reserveCapacity(libraries.count)

        for library in libraries {
            try Task.checkCancellation()
            let trackIDs = try await fetchMusicLibraryTrackIDs(
                session: session,
                libraryID: library.id,
                pageSize: pageSize
            )
            trackIDsByLibraryID[library.id] = trackIDs
        }

        return LibraryMembershipSnapshot(
            libraries: libraries,
            trackIDsByLibraryID: trackIDsByLibraryID,
            updatedAt: now()
        )
    }

    // MARK: - Private Transport Helper

    private static func validatedServerPathID(_ raw: String) throws -> String {
        guard let safe = HomeItemIdentity.rawJellyfinID(from: raw) else {
            throw LibraryPreferencesError.invalidItemIdentifier
        }
        return safe
    }

    private func performLibraryPreferencesRequest(
        url: URL,
        method: String,
        session: JellyfinSession,
        timeout: TimeInterval = 60
    ) async throws -> Data {
        try Task.checkCancellation()

        var request = URLRequest(url: url)
        request.timeoutInterval = timeout
        request.httpMethod = method
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        for (header, value) in authHeaders(for: session) {
            request.setValue(value, forHTTPHeaderField: header)
        }

        let data: Data
        let response: HTTPURLResponse
        do {
            (data, response) = try await transport.data(for: request)
        } catch is CancellationError {
            throw CancellationError()
        } catch let urlError as URLError where urlError.code == .cancelled {
            throw CancellationError()
        } catch HTTPTransportError.cancelled {
            throw CancellationError()
        } catch HTTPTransportError.crossOriginRedirectBlocked {
            throw LibraryPreferencesError.crossOriginRedirectBlocked
        } catch let transportError as HTTPTransportError {
            switch transportError {
            case .cancelled:
                throw CancellationError()
            case .crossOriginRedirectBlocked:
                throw LibraryPreferencesError.crossOriginRedirectBlocked
            case .nonHTTPResponse:
                throw LibraryPreferencesError.invalidResponse
            case let .httpStatus(code, _):
                throw Self.mapLibraryPreferencesHTTPStatus(code)
            }
        } catch let error as LibraryPreferencesError {
            throw error
        } catch {
            if Task.isCancelled {
                throw CancellationError()
            }
            throw LibraryPreferencesError.networkUnavailable
        }

        try Task.checkCancellation()

        // Defense in depth: reject unfollowed 3xx cross-origin redirects on custom/mock transports.
        if (300...399).contains(response.statusCode),
           HTTPRedirectPolicy.isCredentialBearing(request),
           let requestURL = request.url,
           let location = response.value(forHTTPHeaderField: "Location"),
           let targetURL = URL(string: location, relativeTo: requestURL)?.absoluteURL,
           !HTTPRedirectPolicy.isSameOrigin(requestURL, targetURL) {
            throw LibraryPreferencesError.crossOriginRedirectBlocked
        }

        guard (200...299).contains(response.statusCode) else {
            throw Self.mapLibraryPreferencesHTTPStatus(response.statusCode)
        }

        return data
    }

    private static func mapLibraryPreferencesHTTPStatus(_ statusCode: Int) -> LibraryPreferencesError {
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

// MARK: - Wire DTOs

private struct FavoriteUserDataDTO: Decodable {
    let IsFavorite: Bool?
}

private struct UserViewsEnvelopeDTO: Decodable {
    struct ViewDTO: Decodable {
        let Id: String
        let Name: String
        let CollectionType: String?
        let ChildCount: Int?
    }

    let Items: [ViewDTO]
}

private struct LibraryMembershipItemsEnvelopeDTO: Decodable {
    struct ItemIDDTO: Decodable {
        let Id: String
    }

    let Items: [ItemIDDTO]
    let TotalRecordCount: Int?
    let StartIndex: Int?
}
