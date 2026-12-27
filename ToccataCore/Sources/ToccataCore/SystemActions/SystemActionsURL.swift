import Foundation

/// Safe, strictly navigational destinations supported by `toccata://` deep links
/// and CoreSpotlight continuations.
///
/// By design, no URL or Spotlight continuation can trigger unsolicited playback,
/// favorites mutations, playlist edits, EQ edits, server switches, or sign-out.
public enum SystemNavigationRoute: Equatable, Hashable, Sendable {
    case home
    case nowPlaying
    case library
    case search(query: String?)
    case favorites
    case downloads
    case albums
    case artists
    case songs
    case genres
    case playlists
    case collections
    case album(id: String)
    case artist(name: String)
    case playlist(id: String)
    case song(id: String)
    case genre(name: String)
    case collection(id: String)
}

/// Reason a `toccata://` URL was rejected by `SystemActionsURL`.
public enum SystemURLRejectionReason: Equatable, Hashable, Sendable {
    case unsupportedScheme
    case embeddedCredentialsNotAllowed
    case unsafeOrMalformedPath
    case mutationNotAllowed
    case unsupportedQueryParameter(String)
    case unknownRoute
    case missingIdentifier
    case queryTooLong
}

/// Result of parsing an incoming URL through `SystemActionsURL`.
public enum SystemURLParseResult: Equatable, Hashable, Sendable {
    case route(SystemNavigationRoute)
    case rejected(SystemURLRejectionReason)

    public var route: SystemNavigationRoute? {
        if case let .route(route) = self { return route }
        return nil
    }
}

/// Safe parser and canonical builder for `toccata://` navigational URLs.
///
/// Security & safety guarantees:
/// - Accepts only the `toccata` scheme.
/// - Rejects embedded userinfo/passwords, path traversal, control characters, and extra path segments.
/// - Explicitly blocks mutating action routes and query parameters (`play`, `shuffle`, `favorite`,
///   `delete`, `switch-address`, `eq`, `sign-out`, `autoplay`, etc.) so external links can never
///   cause unsolicited playback or state changes.
public enum SystemActionsURL: Sendable {
    public static let scheme = "toccata"
    public static let maxQueryLength = 200
    public static let maxIdentifierLength = 256

    /// Explicitly forbidden hosts/routes that could represent state mutations or playback triggers.
    private static let forbiddenActionHosts: Set<String> = [
        "play", "pause", "resume", "stop", "next", "previous", "skip", "seek", "shuffle",
        "quick-play", "quickplay", "quick_play",
        "favorite", "unfavorite", "like", "dislike",
        "playlist-add", "add-to-playlist", "edit", "delete", "remove", "create",
        "eq", "equalizer", "preset", "volume",
        "switch", "switch-address", "address", "hostname", "server",
        "signout", "sign-out", "logout", "login", "signin", "sign-in", "auth", "connect",
        "sync", "refresh", "download", "cache", "clear", "reset", "settings-write"
    ]

    /// Explicitly forbidden query keys (in addition to strict per-route allowlisting).
    private static let forbiddenQueryKeys: Set<String> = [
        "play", "autoplay", "start", "shuffle", "action", "command", "cmd",
        "favorite", "like", "dislike", "mutate", "delete", "remove", "add",
        "playlist", "preset", "eq", "gain", "host", "hostname", "address", "url",
        "token", "password", "user", "username", "auth", "apikey", "api_key"
    ]

    /// Parses an incoming URL into a safe navigational `SystemNavigationRoute`, or rejects it.
    public static func parse(_ url: URL) -> SystemURLParseResult {
        guard let components = URLComponents(url: url, resolvingAgainstBaseURL: false) else {
            return .rejected(.unsafeOrMalformedPath)
        }
        guard let rawScheme = components.scheme?.lowercased(), rawScheme == scheme else {
            return .rejected(.unsupportedScheme)
        }
        if components.user != nil || components.password != nil || components.port != nil {
            return .rejected(.embeddedCredentialsNotAllowed)
        }
        if let fragment = components.fragment, !fragment.isEmpty {
            return .rejected(.unsafeOrMalformedPath)
        }

        // Reject raw control characters or backslash traversal in the raw URL string.
        let rawString = url.absoluteString
        if containsControlCharacters(rawString) || rawString.contains("\\") {
            return .rejected(.unsafeOrMalformedPath)
        }

        let host = components.host?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() ?? ""
        let rawPercentPath = components.percentEncodedPath

        let pathSegments = splitSafePathSegments(fromPercentEncodedPath: rawPercentPath)
        guard let pathSegments else {
            return .rejected(.unsafeOrMalformedPath)
        }

        // Check query parameters globally for mutation attempts before route allowlist check.
        let queryItems = components.queryItems ?? []
        for item in queryItems {
            let key = item.name.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            if forbiddenQueryKeys.contains(key) {
                return .rejected(.mutationNotAllowed)
            }
            if containsControlCharacters(item.name) || (item.value.map(containsControlCharacters) ?? false) {
                return .rejected(.unsafeOrMalformedPath)
            }
        }

        // Handle bare `toccata://` or `toccata:///`
        if host.isEmpty && pathSegments.isEmpty {
            if !queryItems.isEmpty {
                return .rejected(.unsupportedQueryParameter(queryItems[0].name))
            }
            return .route(.home)
        }

        let routeKey: String
        let remainingSegments: [String]
        if !host.isEmpty {
            routeKey = host
            remainingSegments = pathSegments
        } else {
            routeKey = pathSegments[0].lowercased()
            remainingSegments = Array(pathSegments.dropFirst())
        }

        if forbiddenActionHosts.contains(routeKey) {
            return .rejected(.mutationNotAllowed)
        }

        switch routeKey {
        case "home":
            return validateNoExtras(segments: remainingSegments, queryItems: queryItems, route: .home)
        case "now-playing", "nowplaying":
            return validateNoExtras(segments: remainingSegments, queryItems: queryItems, route: .nowPlaying)
        case "library":
            return validateNoExtras(segments: remainingSegments, queryItems: queryItems, route: .library)
        case "favorites":
            return validateNoExtras(segments: remainingSegments, queryItems: queryItems, route: .favorites)
        case "downloads":
            return validateNoExtras(segments: remainingSegments, queryItems: queryItems, route: .downloads)
        case "albums":
            return validateNoExtras(segments: remainingSegments, queryItems: queryItems, route: .albums)
        case "artists":
            return validateNoExtras(segments: remainingSegments, queryItems: queryItems, route: .artists)
        case "songs":
            return validateNoExtras(segments: remainingSegments, queryItems: queryItems, route: .songs)
        case "genres":
            return validateNoExtras(segments: remainingSegments, queryItems: queryItems, route: .genres)
        case "playlists":
            return validateNoExtras(segments: remainingSegments, queryItems: queryItems, route: .playlists)
        case "collections":
            return validateNoExtras(segments: remainingSegments, queryItems: queryItems, route: .collections)

        case "search":
            guard remainingSegments.isEmpty else {
                return .rejected(.unsafeOrMalformedPath)
            }
            var queryText: String?
            for item in queryItems {
                let key = item.name.lowercased()
                guard key == "q" else {
                    return .rejected(.unsupportedQueryParameter(item.name))
                }
                let trimmed = (item.value ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
                if trimmed.count > maxQueryLength {
                    return .rejected(.queryTooLong)
                }
                queryText = trimmed.isEmpty ? nil : trimmed
            }
            return .route(.search(query: queryText))

        case "album":
            return parseSingleIdentifierRoute(
                segments: remainingSegments,
                queryItems: queryItems,
                allowSlashInValue: false
            ) { .album(id: $0) }

        case "playlist":
            return parseSingleIdentifierRoute(
                segments: remainingSegments,
                queryItems: queryItems,
                allowSlashInValue: false
            ) { .playlist(id: $0) }

        case "song":
            return parseSingleIdentifierRoute(
                segments: remainingSegments,
                queryItems: queryItems,
                allowSlashInValue: true
            ) { .song(id: $0) }

        case "collection":
            return parseSingleIdentifierRoute(
                segments: remainingSegments,
                queryItems: queryItems,
                allowSlashInValue: false
            ) { .collection(id: $0) }

        case "artist":
            return parseSingleIdentifierRoute(
                segments: remainingSegments,
                queryItems: queryItems,
                allowSlashInValue: true
            ) { .artist(name: $0) }

        case "genre":
            return parseSingleIdentifierRoute(
                segments: remainingSegments,
                queryItems: queryItems,
                allowSlashInValue: true
            ) { .genre(name: $0) }

        default:
            return .rejected(.unknownRoute)
        }
    }

    /// Builds a canonical `toccata://` URL for `route`, or returns `nil` if the identifier cannot be safely encoded.
    public static func url(for route: SystemNavigationRoute) -> URL? {
        var components = URLComponents()
        components.scheme = scheme

        switch route {
        case .home:
            components.host = "home"
        case .nowPlaying:
            components.host = "now-playing"
        case .library:
            components.host = "library"
        case let .search(query):
            components.host = "search"
            if let query {
                let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
                guard trimmed.count <= maxQueryLength, !containsControlCharacters(trimmed) else { return nil }
                if !trimmed.isEmpty {
                    components.queryItems = [URLQueryItem(name: "q", value: trimmed)]
                }
            }
        case .favorites:
            components.host = "favorites"
        case .downloads:
            components.host = "downloads"
        case .albums:
            components.host = "albums"
        case .artists:
            components.host = "artists"
        case .songs:
            components.host = "songs"
        case .genres:
            components.host = "genres"
        case .playlists:
            components.host = "playlists"
        case .collections:
            components.host = "collections"
        case let .album(id):
            guard let encoded = encodeSingleSegment(id, allowSlash: false) else { return nil }
            components.host = "album"
            components.percentEncodedPath = "/\(encoded)"
        case let .artist(name):
            guard let encoded = encodeSingleSegment(name, allowSlash: true) else { return nil }
            components.host = "artist"
            components.percentEncodedPath = "/\(encoded)"
        case let .playlist(id):
            guard let encoded = encodeSingleSegment(id, allowSlash: false) else { return nil }
            components.host = "playlist"
            components.percentEncodedPath = "/\(encoded)"
        case let .song(id):
            guard let encoded = encodeSingleSegment(id, allowSlash: true) else { return nil }
            components.host = "song"
            components.percentEncodedPath = "/\(encoded)"
        case let .genre(name):
            guard let encoded = encodeSingleSegment(name, allowSlash: true) else { return nil }
            components.host = "genre"
            components.percentEncodedPath = "/\(encoded)"
        case let .collection(id):
            guard let encoded = encodeSingleSegment(id, allowSlash: false) else { return nil }
            components.host = "collection"
            components.percentEncodedPath = "/\(encoded)"
        }

        return components.url
    }

    /// Canonical `toccata://now-playing` URL.
    public static var nowPlayingURL: URL {
        URL(string: "toccata://now-playing")!
    }

    // MARK: - Helpers

    private static func validateNoExtras(
        segments: [String],
        queryItems: [URLQueryItem],
        route: SystemNavigationRoute
    ) -> SystemURLParseResult {
        guard segments.isEmpty else {
            return .rejected(.unsafeOrMalformedPath)
        }
        if let unexpected = queryItems.first {
            return .rejected(.unsupportedQueryParameter(unexpected.name))
        }
        return .route(route)
    }

    private static func parseSingleIdentifierRoute(
        segments: [String],
        queryItems: [URLQueryItem],
        allowSlashInValue: Bool,
        makeRoute: (String) -> SystemNavigationRoute
    ) -> SystemURLParseResult {
        if let unexpected = queryItems.first {
            return .rejected(.unsupportedQueryParameter(unexpected.name))
        }
        guard !segments.isEmpty else {
            return .rejected(.missingIdentifier)
        }
        guard segments.count == 1 else {
            return .rejected(.unsafeOrMalformedPath)
        }
        let value = segments[0].trimmingCharacters(in: .whitespacesAndNewlines)
        guard isSafeIdentifierValue(value, allowSlash: allowSlashInValue) else {
            return .rejected(.unsafeOrMalformedPath)
        }
        return .route(makeRoute(value))
    }

    private static func splitSafePathSegments(fromPercentEncodedPath rawPath: String) -> [String]? {
        if rawPath.isEmpty || rawPath == "/" {
            return []
        }
        let rawSegments = rawPath.split(separator: "/", omittingEmptySubsequences: false)
        var decoded: [String] = []
        for (index, rawSegment) in rawSegments.enumerated() {
            if rawSegment.isEmpty {
                // Allow leading slash and a single trailing slash, reject empty interior `//`.
                if index == 0 || index == rawSegments.count - 1 {
                    continue
                }
                return nil
            }
            guard let unescaped = String(rawSegment).removingPercentEncoding else {
                return nil
            }
            if containsTraversal(unescaped) || unescaped.contains("\\") || containsControlCharacters(unescaped) {
                return nil
            }
            decoded.append(unescaped)
        }
        return decoded
    }

    private static func isSafeIdentifierValue(_ value: String, allowSlash: Bool) -> Bool {
        guard !value.isEmpty,
              value.count <= maxIdentifierLength,
              !containsTraversal(value),
              !value.contains("\\"),
              !containsControlCharacters(value) else {
            return false
        }
        if !allowSlash && value.contains("/") {
            return false
        }
        return true
    }

    private static func encodeSingleSegment(_ rawValue: String, allowSlash: Bool) -> String? {
        let trimmed = rawValue.trimmingCharacters(in: .whitespacesAndNewlines)
        guard isSafeIdentifierValue(trimmed, allowSlash: allowSlash) else { return nil }
        var allowed = CharacterSet.urlPathAllowed
        allowed.remove(charactersIn: "/?#%\\")
        return trimmed.addingPercentEncoding(withAllowedCharacters: allowed)
    }

    private static func containsTraversal(_ value: String) -> Bool {
        value.split(separator: "/").contains { $0 == "." || $0 == ".." }
    }

    private static func containsControlCharacters(_ string: String) -> Bool {
        string.unicodeScalars.contains { scalar in
            scalar.properties.generalCategory == .control
        }
    }
}
