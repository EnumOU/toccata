import Foundation

/// Read-only deep links exposed by Toccata's system media surfaces (such as the Now Playing widget).
///
/// Security:
/// - Only read-only UI navigation routes are accepted.
/// - Any URL carrying query parameters, fragments, credentials, ports, extra path segments,
///   or unrecognized hosts (including any account-mutating action) is rejected.
public enum SystemMediaDeepLink: Equatable, Hashable, Sendable {
    /// Opens the Now Playing view for the currently loaded playback queue.
    case nowPlaying

    public static let scheme = "toccata"
    public static let nowPlayingHost = "now-playing"

    /// Canonical deep link used by the Now Playing widget (`toccata://now-playing`).
    public static var nowPlayingURL: URL {
        var components = URLComponents()
        components.scheme = scheme
        components.host = nowPlayingHost
        // Valid static URL components always produce a URL.
        return components.url ?? URL(filePath: "/")
    }

    /// Parses a deep-link URL into a safe, read-only system media destination.
    ///
    /// Returns `nil` for any unrecognized route or URL containing query items, fragments,
    /// userinfo, ports, or extra path components so URLs can never mutate account state.
    public init?(url: URL) {
        guard let components = URLComponents(url: url, resolvingAgainstBaseURL: false) else {
            return nil
        }
        guard let scheme = components.scheme?.lowercased(), scheme == Self.scheme else {
            return nil
        }
        guard components.user == nil,
              components.password == nil,
              components.port == nil,
              components.query == nil,
              components.percentEncodedQuery == nil,
              components.fragment == nil else {
            return nil
        }
        guard let host = components.host?.lowercased(), host == Self.nowPlayingHost else {
            return nil
        }
        let path = components.path
        guard path.isEmpty || path == "/" else {
            return nil
        }
        self = .nowPlaying
    }

    public var url: URL {
        switch self {
        case .nowPlaying:
            Self.nowPlayingURL
        }
    }
}
