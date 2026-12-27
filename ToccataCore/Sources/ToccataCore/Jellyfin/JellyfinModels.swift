import Foundation

/// Supported transport protocols for connecting to a Jellyfin server.
public enum JellyfinServerProtocol: String, CaseIterable, Identifiable, Hashable, Sendable {
    case https
    case http

    public var id: String { rawValue }

    public var displayName: String {
        switch self {
        case .https: return "HTTPS"
        case .http: return "HTTP"
        }
    }

    public var defaultPort: Int {
        switch self {
        case .https: return 443
        case .http: return 80
        }
    }
}

/// Normalizes and compares Jellyfin server/user identifiers (32-char hex or hyphenated UUIDs).
public enum JellyfinIdentity: Sendable {
    static func uuidForms(_ raw: String) -> [String]? {
        let compact = raw.lowercased().replacingOccurrences(of: "-", with: "")
        guard compact.utf8.count == 32, compact.utf8.allSatisfy({ (48...57).contains($0) || (97...102).contains($0) }) else {
            return nil
        }
        let dashed = [0..<8, 8..<12, 12..<16, 16..<20, 20..<32]
            .map { String(compact.dropFirst($0.lowerBound).prefix($0.count)) }.joined(separator: "-")
        guard raw.lowercased() == compact || raw.lowercased() == dashed else { return nil }
        return [compact, compact.uppercased(), dashed, dashed.uppercased(), raw]
    }

    static func sameStorageID(_ lhs: String, _ rhs: String) -> Bool {
        if lhs == rhs { return true }
        guard let a = uuidForms(lhs), let b = uuidForms(rhs) else { return false }
        return a[0] == b[0]
    }

    public static func normalize(_ raw: String) -> String {
        raw.trimmingCharacters(in: .whitespacesAndNewlines)
            .replacingOccurrences(of: "-", with: "")
            .lowercased()
    }

    public static func matches(_ lhs: String, _ rhs: String) -> Bool {
        let a = normalize(lhs)
        let b = normalize(rhs)
        return !a.isEmpty && a == b
    }
}

/// Editable server connection fields (protocol, host, optional port, optional base path).
/// Redacts host and port in string descriptions.
public struct JellyfinServerConfiguration: Hashable, Sendable, CustomStringConvertible, CustomDebugStringConvertible {
    public var serverProtocol: JellyfinServerProtocol
    public var host: String
    public var portText: String
    public var basePath: String

    public init(
        serverProtocol: JellyfinServerProtocol = .https,
        host: String = "",
        portText: String = "",
        basePath: String = ""
    ) {
        self.serverProtocol = serverProtocol
        self.host = host
        self.portText = portText
        self.basePath = basePath
    }

    /// Validate both the pasted URL and the configuration used by authentication.
    public init(serverURL: String) throws {
        self.init(from: try JellyfinServerAddress(userInput: serverURL))
        _ = try makeServerAddress()
    }

    public init(from address: JellyfinServerAddress) {
        self.serverProtocol = address.serverProtocol
        self.host = address.host
        self.portText = address.port.map(String.init) ?? ""
        self.basePath = address.normalizedBasePath
    }

    public var isHostEmpty: Bool {
        host.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    public func makeServerAddress() throws -> JellyfinServerAddress {
        try JellyfinServerAddress(
            scheme: serverProtocol,
            host: host,
            portText: portText,
            basePath: basePath
        )
    }

    public var description: String {
        let trimmedBase = basePath.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmedBase.isEmpty || trimmedBase == "/" {
            return "\(serverProtocol.rawValue)://<redacted>"
        }
        return "\(serverProtocol.rawValue)://<redacted>\(trimmedBase.hasPrefix("/") ? trimmedBase : "/" + trimmedBase)"
    }

    public var debugDescription: String {
        "JellyfinServerConfiguration(\(description))"
    }
}

/// Validated Jellyfin server base address that preserves non-root base paths
/// and redacts itself from descriptions and debug logs.
public struct JellyfinServerAddress: Hashable, Sendable, CustomStringConvertible, CustomDebugStringConvertible {
    public let baseURL: URL
    public let normalizedBasePath: String

    public var serverProtocol: JellyfinServerProtocol {
        (baseURL.scheme?.lowercased() == "http") ? .http : .https
    }

    public var host: String {
        URLComponents(url: baseURL, resolvingAgainstBaseURL: false)?.host ?? ""
    }

    public var port: Int? {
        URLComponents(url: baseURL, resolvingAgainstBaseURL: false)?.port
    }

    public var effectivePort: Int {
        port ?? serverProtocol.defaultPort
    }

    /// Only typed addresses can omit the scheme. Stored session URLs remain explicit.
    init(userInput: String) throws {
        let input = userInput.trimmingCharacters(in: .whitespacesAndNewlines)
        // URLComponents interprets host:port as a scheme, so check the delimiter first.
        if input.isEmpty || input.contains("://") {
            try self.init(rawString: input)
        } else {
            let authority = input.prefix { !"/?#".contains($0) }
            guard !authority.hasSuffix(":") else {
                throw JellyfinClientError.invalidServerAddress("Server URL could not be parsed.")
            }
            try self.init(rawString: "https://" + input)
        }
    }

    public init(rawString: String) throws {
        let trimmed = rawString.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            throw JellyfinClientError.invalidServerAddress("Enter a server URL (for example, https://server.example/jellyfin).")
        }
        guard var components = URLComponents(string: trimmed) else {
            throw JellyfinClientError.invalidServerAddress("Server URL could not be parsed.")
        }
        guard let scheme = components.scheme?.lowercased(), scheme == "http" || scheme == "https" else {
            throw JellyfinClientError.invalidServerAddress("Server URL must start with http:// or https://.")
        }
        guard let host = components.host, !host.isEmpty else {
            throw JellyfinClientError.invalidServerAddress("Server URL must include a valid host.")
        }
        guard components.user == nil && components.password == nil else {
            throw JellyfinClientError.invalidServerAddress("Do not embed credentials in the server URL.")
        }
        if let port = components.port, !(1...65535).contains(port) {
            throw JellyfinClientError.invalidServerAddress("Port must be a number between 1 and 65535.")
        }

        components.scheme = scheme
        components.query = nil
        components.fragment = nil

        let path = components.path
        let cleanedPath = try Self.normalizeBasePath(
            path.hasSuffix("/web/index.html") ? String(path.dropLast("/web/index.html".count)) : path
        )
        components.path = cleanedPath

        guard let url = components.url else {
            throw JellyfinClientError.invalidServerAddress("Server URL could not be normalized.")
        }
        self.baseURL = url
        self.normalizedBasePath = cleanedPath
    }

    /// Creates a validated Jellyfin server address from separate protocol, host, optional port, and optional base path.
    public init(
        scheme: JellyfinServerProtocol,
        host: String,
        port: Int? = nil,
        basePath: String = ""
    ) throws {
        let trimmedHost = host.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedHost.isEmpty else {
            throw JellyfinClientError.invalidServerAddress("Enter a server host name or IP address.")
        }
        if trimmedHost.contains("://") {
            throw JellyfinClientError.invalidServerAddress("Enter only the host name without http:// or https://.")
        }
        if trimmedHost.contains("@") {
            throw JellyfinClientError.invalidServerAddress("Do not embed credentials in the server host.")
        }
        if trimmedHost.contains("/") || trimmedHost.contains("?") || trimmedHost.contains("#") {
            throw JellyfinClientError.invalidServerAddress("Enter only the host name in the Host field; place path prefixes in Base Path.")
        }
        if trimmedHost.rangeOfCharacter(from: .whitespacesAndNewlines) != nil {
            throw JellyfinClientError.invalidServerAddress("Server host cannot contain spaces.")
        }

        let normalizedHost: String
        if trimmedHost.hasPrefix("[") || trimmedHost.hasSuffix("]") {
            guard trimmedHost.hasPrefix("[") && trimmedHost.hasSuffix("]") && trimmedHost.count > 2 else {
                throw JellyfinClientError.invalidServerAddress("IPv6 host addresses must have matching brackets.")
            }
            normalizedHost = String(trimmedHost.dropFirst().dropLast())
        } else {
            let colonCount = trimmedHost.filter { $0 == ":" }.count
            if colonCount == 1 {
                throw JellyfinClientError.invalidServerAddress("Enter the port in the Port field rather than inside Host.")
            }
            normalizedHost = trimmedHost
        }

        if let port, !(1...65535).contains(port) {
            throw JellyfinClientError.invalidServerAddress("Port must be a number between 1 and 65535.")
        }

        let cleanedPath = try Self.normalizeBasePath(basePath)

        var components: URLComponents
        if normalizedHost.contains(":") {
            guard let ipv6Components = URLComponents(string: "\(scheme.rawValue)://[\(normalizedHost)]") else {
                throw JellyfinClientError.invalidServerAddress("Server host or address settings are invalid.")
            }
            components = ipv6Components
        } else {
            components = URLComponents()
            components.scheme = scheme.rawValue
            components.host = normalizedHost
        }
        components.port = port
        components.path = cleanedPath

        guard let url = components.url,
              let parsedHost = URLComponents(url: url, resolvingAgainstBaseURL: false)?.host,
              !parsedHost.isEmpty else {
            throw JellyfinClientError.invalidServerAddress("Server host or address settings are invalid.")
        }

        self.baseURL = url
        self.normalizedBasePath = cleanedPath
    }

    /// Creates a validated Jellyfin server address from separate form inputs, parsing an optional port string.
    public init(
        scheme: JellyfinServerProtocol,
        host: String,
        portText: String,
        basePath: String = ""
    ) throws {
        let trimmedPort = portText.trimmingCharacters(in: .whitespacesAndNewlines)
        let parsedPort: Int?
        if trimmedPort.isEmpty {
            parsedPort = nil
        } else {
            guard let numeric = Int(trimmedPort),
                  trimmedPort.allSatisfy(\.isASCII),
                  trimmedPort.allSatisfy(\.isNumber),
                  (1...65535).contains(numeric) else {
                throw JellyfinClientError.invalidServerAddress("Port must be a number between 1 and 65535.")
            }
            parsedPort = numeric
        }
        try self.init(scheme: scheme, host: host, port: parsedPort, basePath: basePath)
    }

    private static func normalizeBasePath(_ raw: String) throws -> String {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty {
            return ""
        }
        if trimmed.contains("?") || trimmed.contains("#") || trimmed.contains("://") {
            throw JellyfinClientError.invalidServerAddress("Base path must only contain path segments (for example, /jellyfin).")
        }
        if trimmed.rangeOfCharacter(from: .whitespacesAndNewlines) != nil {
            throw JellyfinClientError.invalidServerAddress("Base path cannot contain spaces.")
        }
        let segments = trimmed.split(separator: "/", omittingEmptySubsequences: true)
        if segments.contains(where: { $0 == "." || $0 == ".." }) {
            throw JellyfinClientError.invalidServerAddress("Base path cannot contain relative dot segments.")
        }
        if segments.isEmpty {
            return ""
        }
        return "/" + segments.joined(separator: "/")
    }

    /// Builds an endpoint URL under the configured base path without losing path prefixes.
    public func endpointURL(path: String, queryItems: [URLQueryItem] = []) throws -> URL {
        guard var components = URLComponents(url: baseURL, resolvingAgainstBaseURL: false) else {
            throw JellyfinClientError.invalidServerAddress("Invalid server URL components.")
        }
        let cleanSegment = path.hasPrefix("/") ? path : "/" + path
        components.path = normalizedBasePath + cleanSegment
        components.queryItems = queryItems.isEmpty ? nil : queryItems
        // URLComponents leaves "+" literal, but form query decoders read it as a space.
        if let query = components.percentEncodedQuery, query.contains("+") {
            components.percentEncodedQuery = query.replacingOccurrences(of: "+", with: "%2B")
        }
        guard let url = components.url else {
            throw JellyfinClientError.invalidServerAddress("Unable to construct endpoint URL.")
        }
        return url
    }

    /// Resolves a server-returned relative URL (such as `TranscodingUrl`), preserving the server's
    /// base path without duplicating it, enforcing same-origin, and stripping sensitive query keys.
    public func resolveServerRelativeURL(
        _ rawPathAndQuery: String,
        strippingSensitiveQueryParams: Bool = true
    ) throws -> URL {
        let trimmed = rawPathAndQuery.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            throw JellyfinClientError.invalidResponse("Server returned an empty media URL.")
        }

        guard let incoming = URLComponents(string: trimmed) else {
            throw JellyfinClientError.invalidResponse("Server returned a malformed media URL.")
        }

        // Prevent redirecting authenticated requests to an unrelated origin.
        if incoming.host != nil {
            guard let url = incoming.url(relativeTo: baseURL), HTTPRedirectPolicy.isSameOrigin(url, baseURL) else {
                throw JellyfinClientError.invalidResponse("Rejected media URL pointing to a different host.")
            }
        }

        guard var target = URLComponents(url: baseURL, resolvingAgainstBaseURL: false) else {
            throw JellyfinClientError.invalidServerAddress("Invalid server URL components.")
        }

        var incomingPath = incoming.percentEncodedPath
        if !incomingPath.hasPrefix("/") {
            incomingPath = "/" + incomingPath
        }

        // Join encoded paths only. Keep escaped slashes in the media path intact.
        let prefix = target.percentEncodedPath
        if prefix.isEmpty || incomingPath == prefix || incomingPath.hasPrefix(prefix + "/") {
            target.percentEncodedPath = incomingPath
        } else {
            target.percentEncodedPath = prefix + incomingPath
        }

        if let items = incoming.queryItems {
            let filtered: [URLQueryItem]
            if strippingSensitiveQueryParams {
                let forbidden: Set<String> = ["api_key", "apikey", "token", "access_token"]
                filtered = items.filter { !forbidden.contains($0.name.lowercased()) }
            } else {
                filtered = items
            }
            target.queryItems = filtered.isEmpty ? nil : filtered
            target.percentEncodedQuery = target.percentEncodedQuery?.replacingOccurrences(of: "+", with: "%2B")
        }

        guard let resolved = target.url else {
            throw JellyfinClientError.invalidResponse("Unable to resolve server media URL.")
        }
        return resolved
    }

    public var redactedSummary: String {
        let scheme = baseURL.scheme ?? "https"
        if normalizedBasePath.isEmpty {
            return "\(scheme)://<redacted>"
        }
        return "\(scheme)://<redacted>\(normalizedBasePath)"
    }

    public var description: String { redactedSummary }
    public var debugDescription: String { "JellyfinServerAddress(\(redactedSummary))" }
}

/// Ephemeral in-memory Jellyfin authentication session. Intentionally not `Codable` and redacts secrets.
public struct JellyfinSession: Sendable, Equatable, CustomStringConvertible, CustomDebugStringConvertible {
    public let serverAddress: JellyfinServerAddress
    public let serverID: String
    public let serverName: String
    public let serverVersion: String
    public let userID: String
    public let userName: String
    public let accessToken: String
    public let deviceID: String
    public let deviceName: String

    public init(
        serverAddress: JellyfinServerAddress,
        serverID: String,
        serverName: String,
        serverVersion: String,
        userID: String,
        userName: String,
        accessToken: String,
        deviceID: String,
        deviceName: String
    ) {
        self.serverAddress = serverAddress
        self.serverID = serverID
        self.serverName = serverName
        self.serverVersion = serverVersion
        self.userID = userID
        self.userName = userName
        self.accessToken = accessToken
        self.deviceID = deviceID
        self.deviceName = deviceName
    }

    public var description: String {
        "JellyfinSession(server: \(serverName), version: \(serverVersion))"
    }

    public var debugDescription: String { description }
}

/// Public server metadata returned by `/System/Info/Public` and `/QuickConnect/Enabled`.
public struct JellyfinServerInfo: Hashable, Sendable, CustomStringConvertible, CustomDebugStringConvertible {
    public let id: String
    public let name: String
    public let version: String
    public let productName: String?
    public let startupWizardCompleted: Bool?
    public let quickConnectEnabled: Bool?

    public init(
        id: String,
        name: String,
        version: String,
        productName: String? = nil,
        startupWizardCompleted: Bool? = nil,
        quickConnectEnabled: Bool? = nil
    ) {
        self.id = id
        self.name = name
        self.version = version
        self.productName = productName
        self.startupWizardCompleted = startupWizardCompleted
        self.quickConnectEnabled = quickConnectEnabled
    }

    public var description: String {
        "JellyfinServerInfo(name: \(name), version: \(version))"
    }

    public var debugDescription: String { description }
}

/// Pending Quick Connect initiation state. Redacts `secret` from descriptions.
public struct JellyfinQuickConnectRequest: Hashable, Sendable, CustomStringConvertible, CustomDebugStringConvertible {
    public let code: String
    public let secret: String
    public let deviceID: String
    public let deviceName: String
    public let dateAdded: Date?
    public let authenticated: Bool

    public init(
        code: String,
        secret: String,
        deviceID: String,
        deviceName: String,
        dateAdded: Date? = nil,
        authenticated: Bool = false
    ) {
        self.code = code
        self.secret = secret
        self.deviceID = deviceID
        self.deviceName = deviceName
        self.dateAdded = dateAdded
        self.authenticated = authenticated
    }

    public var description: String {
        "JellyfinQuickConnectRequest(authenticated: \(authenticated))"
    }

    public var debugDescription: String { description }
}

/// Polling response returned by `/QuickConnect/Connect`. Redacts `secret` from descriptions.
public struct JellyfinQuickConnectStatus: Hashable, Sendable, CustomStringConvertible, CustomDebugStringConvertible {
    public let code: String
    public let secret: String
    public let authenticated: Bool
    public let dateAdded: Date?

    public init(
        code: String,
        secret: String,
        authenticated: Bool,
        dateAdded: Date? = nil
    ) {
        self.code = code
        self.secret = secret
        self.authenticated = authenticated
        self.dateAdded = dateAdded
    }

    public var description: String {
        "JellyfinQuickConnectStatus(authenticated: \(authenticated))"
    }

    public var debugDescription: String { description }
}

/// Verified user identity returned by `/Users/Me`.
public struct JellyfinUserIdentity: Hashable, Sendable {
    public let id: String
    public let name: String
    public let serverID: String?

    public init(id: String, name: String, serverID: String? = nil) {
        self.id = id
        self.name = name
        self.serverID = serverID
    }
}

/// Result of verifying a restored or switched session against the server's public info and `/Users/Me`.
public struct JellyfinValidatedSession: Equatable, Sendable {
    public let session: JellyfinSession
    public let serverInfo: JellyfinServerInfo

    public init(session: JellyfinSession, serverInfo: JellyfinServerInfo) {
        self.session = session
        self.serverInfo = serverInfo
    }
}

/// Audio track fetched from Jellyfin for playback testing.
public struct JellyfinTrack: Identifiable, Hashable, Sendable {
    public let id: String
    public let title: String
    public let artist: String
    public let albumID: String
    public let albumTitle: String
    public let productionYear: Int?
    public let discNumber: Int
    public let trackNumber: Int
    public let durationSeconds: Double
    public let mediaSourceID: String?
    public let container: String?
    public let codec: String?
    public let bitrate: Int?
    public let sampleRate: Int?
    public let channels: Int?
    public let sizeBytes: Int64?
    public let normalizationGainDB: Double?

    public init(
        id: String,
        title: String,
        artist: String,
        albumID: String,
        albumTitle: String,
        productionYear: Int? = nil,
        discNumber: Int = 1,
        trackNumber: Int = 1,
        durationSeconds: Double,
        mediaSourceID: String? = nil,
        container: String? = nil,
        codec: String? = nil,
        bitrate: Int? = nil,
        sampleRate: Int? = nil,
        channels: Int? = nil,
        sizeBytes: Int64? = nil,
        normalizationGainDB: Double? = nil
    ) {
        self.id = id
        self.title = title
        self.artist = artist
        self.albumID = albumID
        self.albumTitle = albumTitle
        self.productionYear = productionYear
        self.discNumber = discNumber
        self.trackNumber = trackNumber
        self.durationSeconds = durationSeconds
        self.mediaSourceID = mediaSourceID
        self.container = container
        self.codec = codec
        self.bitrate = bitrate
        self.sampleRate = sampleRate
        self.channels = channels
        self.sizeBytes = sizeBytes
        self.normalizationGainDB = normalizationGainDB
    }

    public var formatSummary: String { formatSummary(locale: .current) }

    func formatSummary(locale: Locale) -> String {
        var parts: [String] = []
        if let container, !container.isEmpty {
            parts.append(container.uppercased())
        } else if let codec, !codec.isEmpty {
            parts.append(codec.uppercased())
        }
        if let sampleRate, sampleRate > 0 {
            parts.append(AudioMetadataFormatter.sampleRate(Double(sampleRate), locale: locale))
        }
        if let channels, channels > 0 {
            parts.append(AudioMetadataFormatter.channels(channels))
        }
        if let bitrate, bitrate > 0 {
            parts.append("\(Int((Double(bitrate) / 1000).rounded())) kbps")
        }
        return parts.joined(separator: " · ")
    }
}

/// Tracks grouped by Jellyfin album for album-level playback verification across platforms.
public struct JellyfinAlbumGroup: Identifiable, Hashable, Sendable {
    public let id: String
    public let title: String
    public let artist: String
    public let year: String
    public let tracks: [JellyfinTrack]

    public init(id: String, title: String, artist: String, year: String, tracks: [JellyfinTrack]) {
        self.id = id
        self.title = title
        self.artist = artist
        self.year = year
        self.tracks = tracks
    }

    /// Converts this Jellyfin album into a `ToccataCore.Album` and returns `(album, songID -> track)` mapping.
    public func makeAlbumAndTrackMap() -> (album: Album, tracksBySongID: [Song.ID: JellyfinTrack]) {
        let albumID = "jf:\(id)"
        var trackEntries: [Album.Track] = []

        for (idx, track) in tracks.enumerated() {
            let number = idx + 1
            let roundedSeconds = max(1, Int(ceil(track.durationSeconds)))
            trackEntries.append(
                Album.Track(
                    number: number,
                    title: track.title,
                    duration: roundedSeconds,
                    exactDuration: track.durationSeconds > 0 ? track.durationSeconds : Double(roundedSeconds),
                    jellyfinID: track.id,
                    artist: track.artist
                )
            )
        }

        let album = Album(
            id: albumID,
            artist: artist,
            title: title,
            year: year,
            tracks: trackEntries
        )
        let map = Dictionary(zip(album.songs.map(\.id), tracks), uniquingKeysWith: { first, _ in first })
        return (album, map)
    }

    public static func group(_ tracks: [JellyfinTrack], albums: [SyncedAlbum] = []) -> [JellyfinAlbumGroup] {
        let metadata = Dictionary(albums.lazy.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        var orderedIDs: [String] = []
        var buckets: [String: [JellyfinTrack]] = [:]

        for track in tracks {
            if buckets[track.albumID] == nil {
                orderedIDs.append(track.albumID)
            }
            buckets[track.albumID, default: []].append(track)
        }

        return orderedIDs.compactMap { albumID in
            guard let groupTracks = buckets[albumID], let first = groupTracks.first else { return nil }
            let sorted = groupTracks.sorted { lhs, rhs in
                if lhs.discNumber != rhs.discNumber { return lhs.discNumber < rhs.discNumber }
                let left = lhs.trackNumber > 0 ? lhs.trackNumber : Int.max
                let right = rhs.trackNumber > 0 ? rhs.trackNumber : Int.max
                if left != right { return left < right }
                let order = lhs.title.localizedStandardCompare(rhs.title)
                if order != .orderedSame { return order == .orderedAscending }
                if lhs.title != rhs.title { return lhs.title < rhs.title }
                return lhs.id < rhs.id
            }
            let album = metadata[albumID]
            return JellyfinAlbumGroup(
                id: albumID,
                title: album?.title ?? first.albumTitle,
                artist: album?.artistName ?? first.artist,
                year: (album?.productionYear ?? first.productionYear).map(String.init) ?? "",
                tracks: sorted
            )
        }
    }
}

public enum JellyfinClientError: Error, LocalizedError, Equatable, Sendable {
    case invalidServerAddress(String)
    case emptyCredentials
    case invalidCredentials
    case endpointNotFound
    case httpError(Int)
    case invalidResponse(String)
    case directPlayNotSupported
    case transcodingNotPermitted
    case networkFailure
    case crossOriginRedirectBlocked
    case quickConnectDisabled
    case quickConnectCodeInvalid
    case quickConnectExpired
    case quickConnectAuthorizationFailed
    case serverIdentityMismatch
    case userIdentityMismatch
    case sessionExpired
    case keychainFailure(String)

    public var errorDescription: String? {
        switch self {
        case let .invalidServerAddress(reason):
            return reason
        case .emptyCredentials:
            return String(localized: "Enter both username and password.")
        case .invalidCredentials:
            return String(localized: "Authentication failed. Check your username and password and try again.")
        case .endpointNotFound:
            return String(localized: "Jellyfin API endpoint was not found. Verify the server address and base path.")
        case let .httpError(code):
            return String(localized: "Jellyfin server returned HTTP \(code). Try again or check server status.")
        case let .invalidResponse(reason):
            return reason
        case .directPlayNotSupported:
            return String(localized: "The server declined direct streaming for this track.")
        case .transcodingNotPermitted:
            return String(localized: "The server did not provide a transcoded stream. Check that transcoding is permitted for this account.")
        case .networkFailure:
            return String(localized: "Could not reach the Jellyfin server. Check the protocol, host, port, and network connection.")
        case .crossOriginRedirectBlocked:
            return String(localized: "Blocked an unsafe redirect to a different server origin. Check your protocol (HTTP/HTTPS), host, port, and base path.")
        case .quickConnectDisabled:
            return String(localized: "Quick Connect is disabled on this Jellyfin server. Enable it in the server dashboard or sign in with your password.")
        case .quickConnectCodeInvalid:
            return String(localized: "Enter the six-digit Quick Connect code and try again.")
        case .quickConnectExpired:
            return String(localized: "This Quick Connect code was not found or has expired. Generate a new code and try again.")
        case .quickConnectAuthorizationFailed:
            return String(localized: "Could not authorize that Quick Connect code. Verify the code on the other device and try again.")
        case .serverIdentityMismatch:
            return String(localized: "The server at this address did not match your saved server identity. Sign in again to continue.")
        case .userIdentityMismatch:
            return String(localized: "The signed-in user on the server did not match your saved account. Sign in again to continue.")
        case .sessionExpired:
            return String(localized: "Your saved Jellyfin session is no longer valid. Sign in again.")
        case let .keychainFailure(reason):
            return String(localized: "Could not access Keychain storage: \(reason)")
        }
    }
}
