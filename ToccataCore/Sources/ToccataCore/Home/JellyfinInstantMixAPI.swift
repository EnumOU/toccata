import Foundation

/// Seed item or genre used to request an Instant Mix from Jellyfin.
public enum InstantMixSeed: Hashable, Sendable {
    case item(id: String, title: String)
    case album(id: String, title: String)
    case artist(id: String, name: String)
    case playlist(id: String, title: String)
    case song(id: String, title: String)
    case genre(name: String)

    public var displayTitle: String {
        switch self {
        case let .item(_, title),
             let .album(_, title),
             let .playlist(_, title),
             let .song(_, title):
            return title
        case let .artist(_, name):
            return name
        case let .genre(name):
            return name
        }
    }

    public static func forAlbum(_ album: Album, eligibleSongs: [Song]? = nil) -> InstantMixSeed? {
        if let rawAlbumID = HomeItemIdentity.jellyfinAlbumID(from: album.id) {
            return .album(id: rawAlbumID, title: album.title)
        }
        let candidates = eligibleSongs ?? album.songs
        if let firstTrackID = candidates.compactMap(\.track.jellyfinID).first(where: HomeItemIdentity.isSafeServerItemID) {
            return .song(id: firstTrackID, title: album.title)
        }
        return nil
    }

    public static func forSong(_ song: Song) -> InstantMixSeed? {
        guard let itemID = song.track.jellyfinID,
              HomeItemIdentity.isSafeServerItemID(itemID)
        else { return nil }
        return .song(id: itemID, title: song.title)
    }

    public static func forPlaylist(_ playlist: Playlist) -> InstantMixSeed? {
        if let rawID = HomeItemIdentity.rawJellyfinID(from: playlist.id),
           playlist.songs.contains(where: { $0.track.jellyfinID != nil }) {
            return .playlist(id: rawID, title: playlist.title)
        }
        if let firstTrackID = playlist.songs.compactMap(\.track.jellyfinID).first(where: HomeItemIdentity.isSafeServerItemID) {
            return .song(id: firstTrackID, title: playlist.title)
        }
        return nil
    }

    public static func forGenre(_ genre: HomeGenre) -> InstantMixSeed? {
        let trimmed = genre.name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty,
              genre.songs.contains(where: { $0.track.jellyfinID != nil })
        else { return nil }
        return .genre(name: trimmed)
    }

    public static func forArtist(name: String, syncedArtistID: String?, songs: [Song]) -> InstantMixSeed? {
        if let syncedArtistID, HomeItemIdentity.isSafeServerItemID(syncedArtistID) {
            return .artist(id: syncedArtistID, name: name)
        }
        if let firstTrackID = songs.compactMap(\.track.jellyfinID).first(where: HomeItemIdentity.isSafeServerItemID) {
            return .song(id: firstTrackID, title: name)
        }
        return nil
    }
}

/// Server response for a Jellyfin Instant Mix request (ordered and deduplicated item IDs).
public struct InstantMixResponse: Equatable, Sendable {
    public let seed: InstantMixSeed
    public let itemIDs: [String]

    public init(seed: InstantMixSeed, itemIDs: [String]) {
        self.seed = seed
        self.itemIDs = itemIDs
    }
}

/// Jellyfin Instant Mix endpoint extension using `JellyfinClient`'s existing auth headers and `HTTPTransport`.
public extension JellyfinClient {
    /// Requests an Instant Mix from Jellyfin for an item (`/Items/{id}/InstantMix`)
    /// or music genre (`/MusicGenres/{name}/InstantMix`), preserving base paths and
    /// sending credentials exclusively in the `Authorization` header.
    func fetchInstantMix(
        session: JellyfinSession,
        seed: InstantMixSeed,
        limit: Int = 50
    ) async throws -> InstantMixResponse {
        try Task.checkCancellation()

        let path = try Self.instantMixEndpointPath(for: seed)
        let clampedLimit = max(1, min(limit, 200))
        let queryItems: [URLQueryItem] = [
            URLQueryItem(name: "UserId", value: session.userID),
            URLQueryItem(name: "Limit", value: String(clampedLimit))
        ]
        let url = try session.serverAddress.endpointURL(path: path, queryItems: queryItems)

        var request = URLRequest(url: url)
        request.httpMethod = "GET"
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        for (header, value) in authHeaders(for: session) {
            request.setValue(value, forHTTPHeaderField: header)
        }

        let (data, response): (Data, HTTPURLResponse)
        do {
            (data, response) = try await transport.data(for: request)
        } catch is CancellationError {
            throw CancellationError()
        } catch let urlError as URLError where urlError.code == .cancelled {
            throw CancellationError()
        } catch HTTPTransportError.cancelled {
            throw CancellationError()
        } catch HTTPTransportError.crossOriginRedirectBlocked {
            throw JellyfinClientError.crossOriginRedirectBlocked
        } catch let error as JellyfinClientError {
            throw error
        } catch {
            if Task.isCancelled { throw CancellationError() }
            throw JellyfinClientError.networkFailure
        }

        try Task.checkCancellation()

        // Defense in depth for custom/mock transports returning unfollowed 3xx cross-origin redirects.
        if (300...399).contains(response.statusCode),
           HTTPRedirectPolicy.isCredentialBearing(request),
           let requestURL = request.url,
           let location = response.value(forHTTPHeaderField: "Location"),
           let targetURL = URL(string: location, relativeTo: requestURL)?.absoluteURL,
           !HTTPRedirectPolicy.isSameOrigin(requestURL, targetURL) {
            throw JellyfinClientError.crossOriginRedirectBlocked
        }

        switch response.statusCode {
        case 200...299:
            break
        case 401, 403:
            throw JellyfinClientError.sessionExpired
        case 404:
            throw JellyfinClientError.endpointNotFound
        default:
            throw JellyfinClientError.httpError(response.statusCode)
        }

        let payload: InstantMixItemsEnvelope
        do {
            payload = try JSONDecoder().decode(InstantMixItemsEnvelope.self, from: data)
        } catch {
            throw JellyfinClientError.invalidResponse("Unable to decode Jellyfin Instant Mix response.")
        }

        var orderedIDs: [String] = []
        orderedIDs.reserveCapacity(payload.Items.count)
        var seen = Set<String>()
        for item in payload.Items {
            let trimmed = item.Id.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty, seen.insert(trimmed).inserted else { continue }
            orderedIDs.append(trimmed)
        }

        return InstantMixResponse(seed: seed, itemIDs: orderedIDs)
    }

    private static func instantMixEndpointPath(for seed: InstantMixSeed) throws -> String {
        switch seed {
        case let .item(id, _),
             let .album(id, _),
             let .artist(id, _),
             let .playlist(id, _),
             let .song(id, _):
            guard let rawID = HomeItemIdentity.rawJellyfinID(from: id) else {
                throw JellyfinClientError.invalidResponse("Invalid item identifier for Instant Mix.")
            }
            return "/Items/\(rawID)/InstantMix"

        case let .genre(name):
            let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty,
                  !trimmed.contains("/"),
                  !trimmed.contains("\\"),
                  !trimmed.contains(".."),
                  !trimmed.contains("?"),
                  !trimmed.contains("#")
            else {
                throw JellyfinClientError.invalidResponse("Invalid genre name for Instant Mix.")
            }
            return "/MusicGenres/\(trimmed)/InstantMix"
        }
    }
}

private struct InstantMixItemsEnvelope: Decodable {
    struct Item: Decodable {
        let Id: String
    }

    let Items: [Item]
}
