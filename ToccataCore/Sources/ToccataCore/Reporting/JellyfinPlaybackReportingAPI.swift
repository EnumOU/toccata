import Foundation

/// Abstraction for Jellyfin playback reporting endpoints.
///
/// Reporting goes exclusively through the authenticated Jellyfin server — Toccata never
/// contacts Last.fm directly; server-side Jellyfin plugins mediate any scrobbling.
public protocol JellyfinPlaybackReportingService: Sendable {
    func reportPlaybackStart(
        session: JellyfinSession,
        payload: JellyfinPlaybackStartPayload
    ) async throws

    func reportPlaybackProgress(
        session: JellyfinSession,
        payload: JellyfinPlaybackProgressPayload
    ) async throws

    func reportPlaybackStopped(
        session: JellyfinSession,
        payload: JellyfinPlaybackStopPayload
    ) async throws
}

/// Playback reporting endpoints extending `JellyfinClient` using its existing `HTTPTransport`
/// and `Authorization: MediaBrowser ...` header construction.
///
/// Security guarantees:
/// - Credentials travel exclusively in the `Authorization` header, never in query parameters.
/// - Non-root server base paths are preserved through `JellyfinServerAddress.endpointURL`.
/// - Cross-origin redirects on credential-bearing requests are rejected.
/// - All thrown errors are sanitized `PlaybackReportingError` values with no URLs, hosts, or tokens.
/// - Destructive unplay endpoints (`DELETE /UserPlayedItems/{itemId}`) are intentionally omitted.
extension JellyfinClient: JellyfinPlaybackReportingService {
    public func reportPlaybackStart(
        session: JellyfinSession,
        payload: JellyfinPlaybackStartPayload
    ) async throws {
        guard Self.isValidReportingItemID(payload.itemID) else {
            throw PlaybackReportingError.invalidItemID
        }
        try await playbackFavorites.report(
            .start, client: self, session: session, itemID: payload.itemID, playSessionID: payload.playSessionID
        ) {
            try await self.performReportingPOST(session: session, path: "/Sessions/Playing", body: payload)
        }
    }

    public func reportPlaybackProgress(
        session: JellyfinSession,
        payload: JellyfinPlaybackProgressPayload
    ) async throws {
        guard Self.isValidReportingItemID(payload.itemID) else {
            throw PlaybackReportingError.invalidItemID
        }
        try await playbackFavorites.report(
            .progress, client: self, session: session, itemID: payload.itemID, playSessionID: payload.playSessionID
        ) {
            try await self.performReportingPOST(session: session, path: "/Sessions/Playing/Progress", body: payload)
        }
    }

    public func reportPlaybackStopped(
        session: JellyfinSession,
        payload: JellyfinPlaybackStopPayload
    ) async throws {
        guard Self.isValidReportingItemID(payload.itemID) else {
            throw PlaybackReportingError.invalidItemID
        }
        try await playbackFavorites.report(
            .stop, client: self, session: session, itemID: payload.itemID, playSessionID: payload.playSessionID
        ) {
            try await self.performReportingPOST(session: session, path: "/Sessions/Playing/Stopped", body: payload)
        }
    }

    // MARK: - Private Transport Helpers

    private func performReportingPOST<Body: Encodable>(
        session: JellyfinSession,
        path: String,
        body: Body
    ) async throws {
        let encoded: Data
        do {
            encoded = try JSONEncoder().encode(body)
        } catch {
            throw PlaybackReportingError.invalidRequest
        }
        try Task.checkCancellation()

        let url: URL
        do {
            url = try session.serverAddress.endpointURL(path: path, queryItems: [])
        } catch {
            throw PlaybackReportingError.invalidRequest
        }

        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        request.timeoutInterval = 6
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = encoded
        for (key, value) in authHeaders(for: session) {
            request.setValue(value, forHTTPHeaderField: key)
        }

        let response: HTTPURLResponse
        do {
            (_, response) = try await transport.data(for: request)
        } catch is CancellationError {
            throw PlaybackReportingError.cancelled
        } catch let urlError as URLError where urlError.code == .cancelled {
            throw PlaybackReportingError.cancelled
        } catch let error as URLError where [
            .notConnectedToInternet, .cannotFindHost, .cannotConnectToHost, .dnsLookupFailed
        ].contains(error.code) {
            throw PlaybackReportingError.networkUnavailable
        } catch HTTPTransportError.cancelled {
            throw PlaybackReportingError.cancelled
        } catch HTTPTransportError.crossOriginRedirectBlocked {
            throw PlaybackReportingError.crossOriginRedirectBlocked
        } catch let HTTPTransportError.httpStatus(code, _) {
            throw Self.mapReportingHTTPStatus(code)
        } catch {
            if Task.isCancelled {
                throw PlaybackReportingError.cancelled
            }
            throw PlaybackReportingError.deliveryUnconfirmed
        }

        // Defense in depth: block unfollowed cross-origin 3xx redirects from custom/mock transports.
        if (300...399).contains(response.statusCode),
           HTTPRedirectPolicy.isCredentialBearing(request),
           let requestURL = request.url,
           let location = response.value(forHTTPHeaderField: "Location"),
           let targetURL = URL(string: location, relativeTo: requestURL)?.absoluteURL,
           !HTTPRedirectPolicy.isSameOrigin(requestURL, targetURL) {
            throw PlaybackReportingError.crossOriginRedirectBlocked
        }

        guard (200...299).contains(response.statusCode) else {
            throw Self.mapReportingHTTPStatus(response.statusCode)
        }
    }

    private static func mapReportingHTTPStatus(_ statusCode: Int) -> PlaybackReportingError {
        switch statusCode {
        case 401, 403:
            return .unauthorized
        case 404:
            return .endpointNotFound
        default:
            return .httpStatus(statusCode)
        }
    }

    private static func isValidReportingItemID(_ raw: String) -> Bool {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, trimmed == raw else { return false }
        if trimmed.contains("/") || trimmed.contains("\\") || trimmed.contains("?") || trimmed.contains("#") || trimmed.contains("..") {
            return false
        }
        return trimmed.rangeOfCharacter(from: .whitespacesAndNewlines) == nil
    }
}
