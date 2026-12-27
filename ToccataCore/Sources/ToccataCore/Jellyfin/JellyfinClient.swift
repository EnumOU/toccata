import Foundation

/// Secure, unit-testable Jellyfin client for authentication, Quick Connect,
/// session validation, track listing, and playback negotiation.
///
/// Security guarantees:
/// - Sends access tokens exclusively via the `Authorization: MediaBrowser ...` HTTP header.
/// - Strips `api_key` / `token` query parameters from server-returned transcoding URLs.
/// - Prevents credential-bearing requests from following redirects across origins.
/// - Never includes raw server URLs, passwords, Quick Connect secrets, or tokens in thrown errors.
public final class JellyfinClient: Sendable {
    public let transport: any HTTPTransport
    public let clientName: String
    public let clientVersion: String
    let playbackFavorites = PlaybackFavoriteGuard()

    public init(
        transport: any HTTPTransport = URLSessionHTTPTransport(),
        clientName: String = "Toccata",
        clientVersion: String = "0.1.0"
    ) {
        self.transport = transport
        self.clientName = clientName
        self.clientVersion = clientVersion
    }

    // MARK: - Server Discovery & Info

    /// Fetches `/System/Info/Public` (and optionally `/QuickConnect/Enabled`) to inspect
    /// reachability, server identity, version, and Quick Connect availability.
    public func fetchServerInfo(
        address: JellyfinServerAddress,
        checkQuickConnect: Bool = true
    ) async throws -> JellyfinServerInfo {
        let infoURL = try address.endpointURL(path: "/System/Info/Public")
        // A silent server should not delay offline access for URLSession’s full default timeout.
        var request = URLRequest(url: infoURL, timeoutInterval: 10)
        request.httpMethod = "GET"
        request.setValue("application/json", forHTTPHeaderField: "Accept")

        let (data, response) = try await performDataRequest(request, followRedirects: false)
        switch response.statusCode {
        case 300...399:
            throw JellyfinClientError.invalidResponse("The server redirected the connection. Enter the final Jellyfin address and base path.")
        case 401, 403:
            // This public probe sent no credentials, so a denial cannot establish token revocation.
            throw JellyfinClientError.httpError(response.statusCode)
        default:
            try validateHTTPStatus(response.statusCode, forAuthentication: false)
        }

        // Only the configured endpoint can establish identity for session restoration.
        guard response.url == infoURL else { throw JellyfinClientError.serverIdentityMismatch }
        let decoded: PublicSystemInfoBody
        do {
            decoded = try JSONDecoder().decode(PublicSystemInfoBody.self, from: data)
        } catch {
            throw JellyfinClientError.invalidResponse("Server did not return valid Jellyfin system information. Verify the address and base path.")
        }

        let serverID = decoded.Id?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let serverVersion = decoded.Version?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        guard JellyfinServerIdentity.isValidServerID(serverID), !serverVersion.isEmpty else {
            throw JellyfinClientError.invalidResponse("Server response was missing Jellyfin server identity or version.")
        }

        let quickConnectEnabled: Bool?
        if checkQuickConnect {
            quickConnectEnabled = try? await isQuickConnectEnabled(address: address)
        } else {
            quickConnectEnabled = nil
        }

        return JellyfinServerInfo(
            id: serverID,
            name: decoded.ServerName?.trimmingCharacters(in: .whitespacesAndNewlines).nonEmpty ?? "Jellyfin Server",
            version: serverVersion,
            productName: decoded.ProductName,
            startupWizardCompleted: decoded.StartupWizardCompleted,
            quickConnectEnabled: quickConnectEnabled
        )
    }

    /// Checks `GET /QuickConnect/Enabled` on the target server.
    public func isQuickConnectEnabled(address: JellyfinServerAddress) async throws -> Bool {
        let url = try address.endpointURL(path: "/QuickConnect/Enabled")
        var request = URLRequest(url: url)
        request.httpMethod = "GET"
        request.setValue("application/json", forHTTPHeaderField: "Accept")

        let (data, response) = try await performDataRequest(request)
        try validateHTTPStatus(response.statusCode, forAuthentication: false)

        if let decoded = try? JSONDecoder().decode(Bool.self, from: data) {
            return decoded
        }
        let text = String(data: data, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if text == "true" { return true }
        if text == "false" { return false }
        throw JellyfinClientError.invalidResponse("Unexpected Quick Connect status response from server.")
    }

    // MARK: - Password Authentication

    public func authenticate(
        serverURLString: String,
        username: String,
        password: String,
        deviceName: String = "Apple Device"
    ) async throws -> JellyfinSession {
        let address = try JellyfinServerAddress(userInput: serverURLString)
        return try await authenticate(
            address: address,
            username: username,
            password: password,
            deviceName: deviceName
        )
    }

    public func authenticate(
        address: JellyfinServerAddress,
        username: String,
        password: String,
        deviceName: String = "Apple Device",
        deviceID: String? = nil
    ) async throws -> JellyfinSession {
        let trimmedUser = username.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedUser.isEmpty, !password.isEmpty else {
            throw JellyfinClientError.emptyCredentials
        }

        let resolvedDeviceID = deviceID ?? UUID().uuidString
        // A failed identity probe must not strand a freshly issued token.
        let info = try await fetchServerInfo(address: address, checkQuickConnect: false)
        let authURL = try address.endpointURL(path: "/Users/AuthenticateByName")

        var request = URLRequest(url: authURL)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        request.setValue(
            authorizationHeaderValue(deviceName: deviceName, deviceID: resolvedDeviceID, token: nil),
            forHTTPHeaderField: "Authorization"
        )
        let body = AuthenticateRequestBody(Username: trimmedUser, Pw: password)
        request.httpBody = try JSONEncoder().encode(body)

        let (data, response) = try await performDataRequest(request)
        try validateHTTPStatus(response.statusCode, forAuthentication: true)

        let decoded: AuthenticateResponseBody
        do {
            decoded = try JSONDecoder().decode(AuthenticateResponseBody.self, from: data)
        } catch {
            throw JellyfinClientError.invalidResponse("Unexpected authentication response from server.")
        }

        return try authenticatedSession(
            decoded, info: info, address: address, defaultName: trimmedUser, deviceID: resolvedDeviceID, deviceName: deviceName
        )
    }

    // MARK: - Quick Connect (Sign-In & Device Authorization)

    /// Initiates a Quick Connect sign-in request (`POST /QuickConnect/Initiate`).
    public func initiateQuickConnect(
        address: JellyfinServerAddress,
        deviceName: String = "Apple Device",
        deviceID: String? = nil
    ) async throws -> JellyfinQuickConnectRequest {
        let resolvedDeviceID = deviceID ?? UUID().uuidString
        let url = try address.endpointURL(path: "/QuickConnect/Initiate")
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        request.setValue(
            authorizationHeaderValue(deviceName: deviceName, deviceID: resolvedDeviceID, token: nil),
            forHTTPHeaderField: "Authorization"
        )

        let (data, response) = try await performDataRequest(request)
        switch response.statusCode {
        case 200...299:
            break
        case 401:
            throw JellyfinClientError.quickConnectDisabled
        case 404:
            throw JellyfinClientError.endpointNotFound
        default:
            throw JellyfinClientError.httpError(response.statusCode)
        }

        let decoded: QuickConnectResultBody
        do {
            decoded = try JSONDecoder().decode(QuickConnectResultBody.self, from: data)
        } catch {
            throw JellyfinClientError.invalidResponse("Unexpected Quick Connect initiation response from server.")
        }

        let code = decoded.Code.trimmingCharacters(in: .whitespacesAndNewlines)
        let secret = decoded.Secret.trimmingCharacters(in: .whitespacesAndNewlines)
        guard Self.isValidQuickConnectCode(code), !secret.isEmpty else {
            throw JellyfinClientError.invalidResponse("Server did not return a valid Quick Connect code and secret. Generate a new code and try again.")
        }

        return JellyfinQuickConnectRequest(
            code: code,
            secret: secret,
            deviceID: decoded.DeviceId?.nonEmpty ?? resolvedDeviceID,
            deviceName: decoded.DeviceName?.nonEmpty ?? deviceName,
            dateAdded: decoded.DateAdded.flatMap(Self.parseISO8601Date),
            authenticated: decoded.Authenticated
        )
    }

    /// Polls a pending Quick Connect request (`GET /QuickConnect/Connect?secret=...`).
    public func pollQuickConnect(
        address: JellyfinServerAddress,
        secret: String
    ) async throws -> JellyfinQuickConnectStatus {
        let trimmedSecret = secret.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedSecret.isEmpty else {
            throw JellyfinClientError.quickConnectExpired
        }

        let url = try address.endpointURL(
            path: "/QuickConnect/Connect",
            queryItems: [URLQueryItem(name: "secret", value: trimmedSecret)]
        )
        var request = URLRequest(url: url)
        request.httpMethod = "GET"
        request.setValue("application/json", forHTTPHeaderField: "Accept")

        let (data, response) = try await performDataRequest(request)
        switch response.statusCode {
        case 200...299:
            break
        case 404:
            throw JellyfinClientError.quickConnectExpired
        case 401:
            throw JellyfinClientError.quickConnectDisabled
        default:
            throw JellyfinClientError.httpError(response.statusCode)
        }

        let decoded: QuickConnectResultBody
        do {
            decoded = try JSONDecoder().decode(QuickConnectResultBody.self, from: data)
        } catch {
            throw JellyfinClientError.invalidResponse("Unexpected Quick Connect status response from server.")
        }

        return JellyfinQuickConnectStatus(
            code: decoded.Code,
            secret: decoded.Secret,
            authenticated: decoded.Authenticated,
            dateAdded: decoded.DateAdded.flatMap(Self.parseISO8601Date)
        )
    }

    /// Exchanges an approved Quick Connect secret for an authenticated session
    /// (`POST /Users/AuthenticateWithQuickConnect`).
    public func authenticateWithQuickConnect(
        address: JellyfinServerAddress,
        secret: String,
        deviceName: String = "Apple Device",
        deviceID: String
    ) async throws -> JellyfinSession {
        let trimmedSecret = secret.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedSecret.isEmpty else {
            throw JellyfinClientError.quickConnectExpired
        }

        // A failed identity probe must not strand a freshly issued token.
        let info = try await fetchServerInfo(address: address, checkQuickConnect: false)
        let url = try address.endpointURL(path: "/Users/AuthenticateWithQuickConnect")
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        request.setValue(
            authorizationHeaderValue(deviceName: deviceName, deviceID: deviceID, token: nil),
            forHTTPHeaderField: "Authorization"
        )
        request.httpBody = try JSONEncoder().encode(QuickConnectExchangeRequestBody(Secret: trimmedSecret))

        let (data, response) = try await performDataRequest(request)
        switch response.statusCode {
        case 200...299:
            break
        case 404:
            throw JellyfinClientError.quickConnectExpired
        case 401:
            throw JellyfinClientError.quickConnectDisabled
        case 400:
            throw JellyfinClientError.quickConnectCodeInvalid
        default:
            throw JellyfinClientError.httpError(response.statusCode)
        }

        let decoded: AuthenticateResponseBody
        do {
            decoded = try JSONDecoder().decode(AuthenticateResponseBody.self, from: data)
        } catch {
            throw JellyfinClientError.invalidResponse("Unexpected Quick Connect authentication response from server.")
        }

        return try authenticatedSession(
            decoded, info: info, address: address, defaultName: "Jellyfin User", deviceID: deviceID, deviceName: deviceName
        )
    }

    /// Authorizes another client's Quick Connect code from a signed-in session
    /// (`POST /QuickConnect/Authorize?code=...&userId=...`).
    public func authorizeQuickConnect(
        session: JellyfinSession,
        code: String
    ) async throws {
        let normalizedCode = Self.normalizeQuickConnectCode(code)
        guard Self.isValidQuickConnectCode(normalizedCode) else {
            throw JellyfinClientError.quickConnectCodeInvalid
        }

        var queryItems = [URLQueryItem(name: "code", value: normalizedCode)]
        if !session.userID.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            queryItems.append(URLQueryItem(name: "userId", value: session.userID))
        }

        let url = try session.serverAddress.endpointURL(
            path: "/QuickConnect/Authorize",
            queryItems: queryItems
        )
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        for (k, v) in authHeaders(for: session) {
            request.setValue(v, forHTTPHeaderField: k)
        }

        let (data, response) = try await performDataRequest(request)
        switch response.statusCode {
        case 200...299:
            if data.isEmpty {
                return
            }
            if let approved = try? JSONDecoder().decode(Bool.self, from: data) {
                guard approved else { throw JellyfinClientError.quickConnectAuthorizationFailed }
                return
            }
            let text = String(data: data, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            if text == "true" { return }
            if text == "false" { throw JellyfinClientError.quickConnectAuthorizationFailed }
            throw JellyfinClientError.invalidResponse("Unexpected Quick Connect authorization response from server.")

        case 404:
            throw JellyfinClientError.quickConnectExpired
        case 400:
            throw JellyfinClientError.quickConnectCodeInvalid
        case 401:
            let bodyText = String(data: data, encoding: .utf8)?.lowercased() ?? ""
            if bodyText.contains("quick connect is disabled") {
                throw JellyfinClientError.quickConnectDisabled
            }
            if let enabled = try? await isQuickConnectEnabled(address: session.serverAddress), !enabled {
                throw JellyfinClientError.quickConnectDisabled
            }
            throw JellyfinClientError.sessionExpired
        case 403:
            throw JellyfinClientError.quickConnectAuthorizationFailed
        default:
            throw JellyfinClientError.httpError(response.statusCode)
        }
    }

    // MARK: - Session & Identity Validation

    /// Fetches the authenticated user's identity (`GET /Users/Me`).
    public func fetchCurrentUser(session: JellyfinSession) async throws -> JellyfinUserIdentity {
        let url = try session.serverAddress.endpointURL(path: "/Users/Me")
        var request = URLRequest(url: url)
        request.httpMethod = "GET"
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        for (k, v) in authHeaders(for: session) {
            request.setValue(v, forHTTPHeaderField: k)
        }

        let (data, response) = try await performDataRequest(request)
        switch response.statusCode {
        case 200...299:
            break
        case 401:
            throw JellyfinClientError.sessionExpired
        case 404:
            throw JellyfinClientError.endpointNotFound
        default:
            throw JellyfinClientError.httpError(response.statusCode)
        }

        let decoded: UserMeBody
        do {
            decoded = try JSONDecoder().decode(UserMeBody.self, from: data)
        } catch {
            throw JellyfinClientError.invalidResponse("Unexpected user profile response from server.")
        }

        let userID = decoded.Id.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !userID.isEmpty else {
            throw JellyfinClientError.invalidResponse("Server did not return a valid user identifier.")
        }

        return JellyfinUserIdentity(
            id: userID,
            name: decoded.Name?.trimmingCharacters(in: .whitespacesAndNewlines).nonEmpty ?? session.userName,
            serverID: decoded.ServerId?.trimmingCharacters(in: .whitespacesAndNewlines).nonEmpty
        )
    }

    /// Validates both server identity (`/System/Info/Public`) and user identity (`/Users/Me`)
    /// before reusing restored credentials. Server identity is verified first so access tokens
    /// are never transmitted to an unexpected server.
    public func validateSession(_ session: JellyfinSession) async throws -> JellyfinValidatedSession {
        // An explicit connection check can discover Quick Connect availability later.
        let serverInfo = try await fetchServerInfo(address: session.serverAddress, checkQuickConnect: false)
        guard JellyfinServerIdentity.matches(serverInfo.id, session.serverID) else {
            throw JellyfinClientError.serverIdentityMismatch
        }

        let user = try await fetchCurrentUser(session: session)
        guard JellyfinIdentity.matches(user.id, session.userID) else {
            throw JellyfinClientError.userIdentityMismatch
        }
        if let userServerID = user.serverID, !JellyfinServerIdentity.matches(userServerID, session.serverID) {
            throw JellyfinClientError.serverIdentityMismatch
        }

        let refreshedSession = JellyfinSession(
            serverAddress: session.serverAddress,
            serverID: session.serverID,
            serverName: serverInfo.name,
            serverVersion: serverInfo.version,
            userID: session.userID,
            userName: user.name,
            accessToken: session.accessToken,
            deviceID: session.deviceID,
            deviceName: session.deviceName
        )
        return JellyfinValidatedSession(session: refreshedSession, serverInfo: serverInfo)
    }

    public func signOut(session: JellyfinSession) async {
        _ = await logoutConfirmed(session)
    }

    func logoutConfirmed(_ session: JellyfinSession) async -> Bool {
        guard let url = try? session.serverAddress.endpointURL(path: "/Sessions/Logout") else { return false }
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        for (k, v) in authHeaders(for: session) {
            request.setValue(v, forHTTPHeaderField: k)
        }
        guard let (_, response) = try? await transport.dataWithoutRedirects(for: request) else { return false }
        return (200...299).contains(response.statusCode)
    }

    // MARK: - Track Picker

    public func fetchAudioTracks(
        session: JellyfinSession,
        searchTerm: String? = nil,
        limit: Int = 200
    ) async throws -> [JellyfinTrack] {
        var queryItems: [URLQueryItem] = [
            URLQueryItem(name: "IncludeItemTypes", value: "Audio"),
            URLQueryItem(name: "Recursive", value: "true"),
            URLQueryItem(name: "Fields", value: "MediaSources"),
            URLQueryItem(name: "SortBy", value: "AlbumArtist,Album,ParentIndexNumber,IndexNumber,SortName"),
            URLQueryItem(name: "SortOrder", value: "Ascending"),
            URLQueryItem(name: "Limit", value: String(max(1, min(limit, 500))))
        ]
        if let term = searchTerm?.trimmingCharacters(in: .whitespacesAndNewlines), !term.isEmpty {
            queryItems.append(URLQueryItem(name: "SearchTerm", value: term))
        }

        let url = try session.serverAddress.endpointURL(
            path: "/Users/\(session.userID)/Items",
            queryItems: queryItems
        )
        var request = URLRequest(url: url)
        request.httpMethod = "GET"
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        for (k, v) in authHeaders(for: session) {
            request.setValue(v, forHTTPHeaderField: k)
        }

        let (data, response) = try await performDataRequest(request)
        try validateHTTPStatus(response.statusCode, forAuthentication: false)

        let payload: ItemsResponseBody
        do {
            payload = try JSONDecoder().decode(ItemsResponseBody.self, from: data)
        } catch {
            throw JellyfinClientError.invalidResponse("Unable to decode audio library items.")
        }

        return payload.Items.map { item in
            let mediaSource = item.MediaSources?.first
            let audioStream = mediaSource?.MediaStreams?.first(where: { $0.Type?.lowercased() == "audio" })
            let durationSeconds: Double
            if let ticks = item.RunTimeTicks ?? mediaSource?.RunTimeTicks, ticks > 0 {
                durationSeconds = Double(ticks) / 10_000_000.0
            } else {
                durationSeconds = 0
            }
            let artistName = item.AlbumArtist
                ?? item.Artists?.first
                ?? item.ArtistItems?.first?.Name
                ?? "Unknown Artist"
            let albumTitle = item.Album ?? "Unknown Album"
            let albumID = item.AlbumId ?? "\(artistName.lowercased())::\(albumTitle.lowercased())"

            return JellyfinTrack(
                id: item.Id,
                title: item.Name,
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
        }
    }

    // MARK: - PlaybackInfo Negotiation (Direct vs Forced Server Transcode)

    public func preparePlayback(
        session: JellyfinSession,
        track: JellyfinTrack,
        preference: PlaybackDeliveryPreference,
        transcodeProfile: TranscodeProfile = TranscodeProfile()
    ) async throws -> AudioStreamRequest {
        let infoURL = try session.serverAddress.endpointURL(
            path: "/Items/\(track.id)/PlaybackInfo",
            queryItems: [URLQueryItem(name: "UserId", value: session.userID)]
        )

        let body: PlaybackInfoRequestBody
        switch preference {
        case .direct:
            body = PlaybackInfoRequestBody(
                UserId: session.userID,
                MediaSourceId: track.mediaSourceID,
                MaxStreamingBitrate: nil,
                AutoOpenLiveStream: true,
                EnableDirectPlay: true,
                EnableDirectStream: true,
                EnableTranscoding: false,
                DeviceProfile: DeviceProfileBody(
                    Name: "\(clientName) Direct Audio",
                    MaxStreamingBitrate: 140_000_000,
                    DirectPlayProfiles: [
                        DirectPlayProfileBody(
                            Type: "Audio",
                            Container: "flac,mp3,aac,m4a,alac,wav,aiff,caf,mp4",
                            AudioCodec: nil
                        )
                    ],
                    TranscodingProfiles: []
                )
            )
        case .forcedTranscode:
            body = PlaybackInfoRequestBody(
                UserId: session.userID,
                MediaSourceId: track.mediaSourceID,
                MaxStreamingBitrate: transcodeProfile.maxBitrate,
                AutoOpenLiveStream: true,
                EnableDirectPlay: false,
                EnableDirectStream: false,
                EnableTranscoding: true,
                DeviceProfile: DeviceProfileBody(
                    Name: "\(clientName) Forced Transcode",
                    MaxStreamingBitrate: transcodeProfile.maxBitrate,
                    DirectPlayProfiles: [],
                    TranscodingProfiles: [
                        TranscodingProfileBody(
                            Type: "Audio",
                            Container: transcodeProfile.codec.container,
                            AudioCodec: transcodeProfile.codec.rawValue,
                            Protocol: "http",
                            Context: "Streaming",
                            MaxAudioChannels: String(transcodeProfile.maxChannels),
                            TranscodeSeekInfo: "Auto"
                        )
                    ]
                )
            )
        }

        var request = URLRequest(url: infoURL)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        for (k, v) in authHeaders(for: session) {
            request.setValue(v, forHTTPHeaderField: k)
        }
        request.httpBody = try JSONEncoder().encode(body)

        let (data, response) = try await performDataRequest(request)
        try validateHTTPStatus(response.statusCode, forAuthentication: false)

        let info: PlaybackInfoResponseBody
        do {
            info = try JSONDecoder().decode(PlaybackInfoResponseBody.self, from: data)
        } catch {
            throw JellyfinClientError.invalidResponse("Unable to decode PlaybackInfo response.")
        }

        let mediaSource = info.MediaSources?.first(where: { $0.Id == track.mediaSourceID }) ?? info.MediaSources?.first
        guard let mediaSource else {
            throw JellyfinClientError.invalidResponse("Server returned no playable media source for this track.")
        }

        let audioStream = mediaSource.MediaStreams?.first(where: { $0.Type?.lowercased() == "audio" })
        let sourceContainer = mediaSource.Container ?? track.container
        let sourceCodec = audioStream?.Codec ?? track.codec
        let sourceBitrate = audioStream?.BitRate ?? mediaSource.Bitrate ?? track.bitrate
        let headers = authHeaders(for: session)
        let duration: Double? = {
            if track.durationSeconds > 0 { return track.durationSeconds }
            if let ticks = mediaSource.RunTimeTicks, ticks > 0 { return Double(ticks) / 10_000_000.0 }
            return nil
        }()

        switch preference {
        case .direct:
            let canDirect = (mediaSource.SupportsDirectPlay ?? false) || (mediaSource.SupportsDirectStream ?? false)
            guard canDirect else {
                throw JellyfinClientError.directPlayNotSupported
            }
            var query: [URLQueryItem] = [
                URLQueryItem(name: "static", value: "true")
            ]
            if let sourceID = mediaSource.Id ?? track.mediaSourceID {
                query.append(URLQueryItem(name: "mediaSourceId", value: sourceID))
            }
            if let playSessionID = info.PlaySessionId, !playSessionID.isEmpty {
                query.append(URLQueryItem(name: "playSessionId", value: playSessionID))
            }
            let streamURL = try session.serverAddress.endpointURL(
                path: "/Audio/\(track.id)/stream",
                queryItems: query
            )
            return AudioStreamRequest(
                url: streamURL,
                headers: headers,
                seekURLBuilder: nil,
                fileTypeHint: AudioFileTypeHints.fileTypeHint(container: sourceContainer, contentType: nil),
                expectedDuration: duration,
                requestedMode: .directStream,
                negotiatedMethod: .directStream,
                sourceContainer: sourceContainer,
                sourceCodec: sourceCodec,
                sourceBitrate: sourceBitrate,
                expectedContentLength: mediaSource.Size ?? track.sizeBytes,
                negotiatedTranscodeContainer: nil,
                negotiatedTranscodeCodec: nil
            )

        case .forcedTranscode:
            guard let rawTranscodingURL = mediaSource.TranscodingUrl, !rawTranscodingURL.isEmpty else {
                throw JellyfinClientError.transcodingNotPermitted
            }
            let resolvedURL = try session.serverAddress.resolveServerRelativeURL(
                rawTranscodingURL,
                strippingSensitiveQueryParams: true
            )
            let negotiatedContainer = mediaSource.TranscodingContainer ?? transcodeProfile.codec.container
            let negotiatedCodec = mediaSource.TranscodingSubProtocol == "hls"
                ? transcodeProfile.codec.rawValue
                : (extractQueryValue(named: "AudioCodec", from: resolvedURL) ?? transcodeProfile.codec.rawValue)

            let seekBuilder: @Sendable (Double) -> URL = { seconds in
                Self.urlWithStartTimeTicks(base: resolvedURL, seconds: seconds)
            }

            return AudioStreamRequest(
                url: resolvedURL,
                headers: headers,
                seekURLBuilder: seekBuilder,
                fileTypeHint: AudioFileTypeHints.fileTypeHint(container: negotiatedContainer, contentType: nil)
                    ?? transcodeProfile.codec.audioFileTypeHint,
                expectedDuration: duration,
                requestedMode: .transcoded,
                negotiatedMethod: .transcoded,
                sourceContainer: sourceContainer,
                sourceCodec: sourceCodec,
                sourceBitrate: sourceBitrate,
                expectedContentLength: nil,
                negotiatedTranscodeContainer: negotiatedContainer,
                negotiatedTranscodeCodec: negotiatedCodec
            )
        }
    }

    // MARK: - Quality-Driven PlaybackInfo Negotiation

    /// Negotiates an eligible direct stream or compatible server transcode using persisted
    /// `StreamingQualitySettings`, output route capabilities, and active network class.
    public func preparePlayback(
        session: JellyfinSession,
        track: JellyfinTrack,
        quality settings: StreamingQualitySettings,
        route: AudioOutputRouteCapabilities = .stereo(),
        network: StreamingNetworkClass = .wifi
    ) async throws -> AudioStreamRequest {
        let plan = StreamPlaybackPlanner.plan(
            track: track,
            settings: settings,
            route: route,
            network: network
        )
        return try await preparePlayback(session: session, track: track, plan: plan)
    }

    /// Convenience overload for negotiating playback from a single `StreamingQuality` choice.
    public func preparePlayback(
        session: JellyfinSession,
        track: JellyfinTrack,
        quality: StreamingQuality,
        route: AudioOutputRouteCapabilities = .stereo(),
        preferredTranscodeCodec: TranscodeAudioCodec = .aac,
        allowMultichannelDirectPlay: Bool = true
    ) async throws -> AudioStreamRequest {
        let plan = StreamPlaybackPlanner.plan(
            track: track,
            quality: quality,
            route: route,
            preferredTranscodeCodec: preferredTranscodeCodec,
            allowMultichannelDirectPlay: allowMultichannelDirectPlay
        )
        return try await preparePlayback(session: session, track: track, plan: plan)
    }

    /// Negotiates playback against `/Items/{id}/PlaybackInfo` using a precomputed `StreamSelectionPlan`.
    /// Surfaces actionable `StreamingPlaybackError.transcodingDenied` errors when transcoding is required
    /// but forbidden by the Jellyfin server or account policy.
    public func preparePlayback(
        session: JellyfinSession,
        track: JellyfinTrack,
        plan: StreamSelectionPlan
    ) async throws -> AudioStreamRequest {
        try await preparePlayback(session: session, track: track, plan: plan, allowTranscodeRenegotiation: true)
    }

    private func preparePlayback(
        session: JellyfinSession,
        track: JellyfinTrack,
        plan: StreamSelectionPlan,
        allowTranscodeRenegotiation: Bool
    ) async throws -> AudioStreamRequest {
        let infoURL = try session.serverAddress.endpointURL(
            path: "/Items/\(track.id)/PlaybackInfo",
            queryItems: [URLQueryItem(name: "UserId", value: session.userID)]
        )

        let allowDirect = plan.preferredDelivery == .directStream
        let directProfiles: [DirectPlayProfileBody] = allowDirect
            ? [
                DirectPlayProfileBody(Type: "Audio", Container: "flac", AudioCodec: "flac"),
                DirectPlayProfileBody(Type: "Audio", Container: "mp3", AudioCodec: "mp3"),
                DirectPlayProfileBody(Type: "Audio", Container: "m4a,mp4,m4b", AudioCodec: "aac,alac"),
                DirectPlayProfileBody(Type: "Audio", Container: "aac,adts", AudioCodec: "aac"),
                DirectPlayProfileBody(Type: "Audio", Container: "alac", AudioCodec: "alac"),
                DirectPlayProfileBody(Type: "Audio", Container: "wav,aiff,caf", AudioCodec: nil)
            ]
            : []

        let transcodeProfiles: [TranscodingProfileBody] = [
            TranscodingProfileBody(
                Type: "Audio",
                Container: plan.transcodeProfile.codec.container,
                AudioCodec: plan.transcodeProfile.codec.rawValue,
                Protocol: "http",
                Context: "Streaming",
                MaxAudioChannels: String(plan.transcodeProfile.maxChannels),
                TranscodeSeekInfo: "Auto"
            ),
            TranscodingProfileBody(
                Type: "Audio",
                Container: plan.fallbackTranscodeProfile.codec.container,
                AudioCodec: plan.fallbackTranscodeProfile.codec.rawValue,
                Protocol: "http",
                Context: "Streaming",
                MaxAudioChannels: String(plan.fallbackTranscodeProfile.maxChannels),
                TranscodeSeekInfo: "Auto"
            )
        ]

        let profileBitrate = plan.maxStreamingBitrate ?? (allowDirect ? 140_000_000 : plan.transcodeProfile.maxBitrate)
        let body = PlaybackInfoRequestBody(
            UserId: session.userID,
            MediaSourceId: track.mediaSourceID,
            MaxStreamingBitrate: allowDirect ? plan.maxStreamingBitrate : plan.transcodeProfile.maxBitrate,
            AutoOpenLiveStream: true,
            EnableDirectPlay: allowDirect,
            EnableDirectStream: allowDirect,
            EnableTranscoding: true,
            DeviceProfile: DeviceProfileBody(
                Name: "\(clientName) Streaming Audio",
                MaxStreamingBitrate: profileBitrate,
                DirectPlayProfiles: directProfiles,
                TranscodingProfiles: transcodeProfiles
            )
        )

        var request = URLRequest(url: infoURL)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        for (k, v) in authHeaders(for: session) {
            request.setValue(v, forHTTPHeaderField: k)
        }
        request.httpBody = try JSONEncoder().encode(body)

        let (data, response) = try await performDataRequest(request)
        if response.statusCode == 403 {
            // Preserve a direct stream permission denial instead of asking the user to sign in again.
            if allowDirect { throw JellyfinClientError.httpError(403) }
            throw StreamingPlaybackError.transcodingDenied(
                reason: .accountPermissionDenied,
                sourceFormat: track.codec ?? track.container,
                selectedQuality: plan.selectedQuality,
                canDirectPlayAtMaximum: plan.directPlayEligibleAtMaximum
            )
        }
        try validateHTTPStatus(response.statusCode, forAuthentication: false)

        let info: PlaybackInfoResponseBody
        do {
            info = try JSONDecoder().decode(PlaybackInfoResponseBody.self, from: data)
        } catch {
            throw JellyfinClientError.invalidResponse("Unable to decode PlaybackInfo response.")
        }

        let mediaSources = info.MediaSources ?? []
        let mediaSource = mediaSources.first(where: { $0.Id == track.mediaSourceID }) ?? mediaSources.first
        let sourceFormatLabel = mediaSource?.MediaStreams?.first(where: { $0.Type?.lowercased() == "audio" })?.Codec
            ?? mediaSource?.Container
            ?? track.codec
            ?? track.container

        let errorCode = info.ErrorCode?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let playbackInfoDenial: TranscodingDenialReason?
        switch errorCode {
        case "notallowed": playbackInfoDenial = .accountPermissionDenied
        case "nocompatiblestream": playbackInfoDenial = .noCompatibleStream
        default: playbackInfoDenial = nil
        }

        guard let mediaSource else {
            if let reason = playbackInfoDenial ?? (allowDirect ? nil : .noCompatibleStream) {
                throw StreamingPlaybackError.transcodingDenied(
                    reason: reason,
                    sourceFormat: sourceFormatLabel,
                    selectedQuality: plan.selectedQuality,
                    canDirectPlayAtMaximum: plan.directPlayEligibleAtMaximum
                )
            }
            throw JellyfinClientError.invalidResponse("Server returned no playable media source for this track.")
        }

        let audioStream = mediaSource.MediaStreams?.first(where: { $0.Type?.lowercased() == "audio" })
        let sourceContainer = mediaSource.Container ?? track.container
        let sourceCodec = audioStream?.Codec ?? track.codec
        let sourceBitrate = audioStream?.BitRate ?? mediaSource.Bitrate ?? track.bitrate
        let sourceSampleRate = audioStream?.SampleRate ?? track.sampleRate
        let sourceChannels = audioStream?.Channels ?? track.channels
        let headers = authHeaders(for: session)
        let duration: Double? = {
            if track.durationSeconds > 0 { return track.durationSeconds }
            if let ticks = mediaSource.RunTimeTicks, ticks > 0 { return Double(ticks) / 10_000_000.0 }
            return nil
        }()

        // PlaybackInfo describes the selected media source and can supersede library metadata.
        let enrichedTrack = JellyfinTrack(
            id: track.id,
            title: track.title,
            artist: track.artist,
            albumID: track.albumID,
            albumTitle: track.albumTitle,
            productionYear: track.productionYear,
            discNumber: track.discNumber,
            trackNumber: track.trackNumber,
            durationSeconds: duration ?? track.durationSeconds,
            mediaSourceID: mediaSource.Id ?? track.mediaSourceID,
            container: sourceContainer,
            codec: sourceCodec,
            bitrate: sourceBitrate,
            sampleRate: sourceSampleRate,
            channels: sourceChannels,
            sizeBytes: mediaSource.Size ?? track.sizeBytes,
            normalizationGainDB: track.normalizationGainDB
        )
        let refinedPlan = StreamPlaybackPlanner.plan(
            track: enrichedTrack,
            quality: plan.selectedQuality,
            route: plan.route,
            network: plan.networkClass,
            preferredTranscodeCodec: plan.transcodeProfile.codec,
            allowMultichannelDirectPlay: plan.allowMultichannelDirectPlay
        )

        if let reason = playbackInfoDenial {
            throw StreamingPlaybackError.transcodingDenied(
                reason: reason,
                sourceFormat: sourceCodec ?? sourceContainer,
                selectedQuality: plan.selectedQuality,
                canDirectPlayAtMaximum: refinedPlan.directPlayEligibleAtMaximum
            )
        }

        // Jellyfin's DirectStream flag allows a remux. A static URL sends the original file.
        let serverAllowsDirect = mediaSource.SupportsDirectPlay == true
        if allowDirect && serverAllowsDirect && refinedPlan.eligibility.isEligible {
            var query: [URLQueryItem] = [
                URLQueryItem(name: "static", value: "true")
            ]
            if let sourceID = mediaSource.Id ?? track.mediaSourceID {
                query.append(URLQueryItem(name: "mediaSourceId", value: sourceID))
            }
            if let playSessionID = info.PlaySessionId, !playSessionID.isEmpty {
                query.append(URLQueryItem(name: "playSessionId", value: playSessionID))
            }
            let streamURL = try session.serverAddress.endpointURL(
                path: "/Audio/\(track.id)/stream",
                queryItems: query
            )
            return AudioStreamRequest(
                url: streamURL,
                headers: headers,
                seekURLBuilder: nil,
                fileTypeHint: AudioFileTypeHints.fileTypeHint(container: sourceContainer, contentType: nil),
                expectedDuration: duration,
                requestedMode: .directStream,
                negotiatedMethod: .directStream,
                sourceContainer: sourceContainer,
                sourceCodec: sourceCodec,
                sourceBitrate: sourceBitrate,
                expectedContentLength: mediaSource.Size ?? track.sizeBytes,
                negotiatedTranscodeContainer: nil,
                negotiatedTranscodeCodec: nil,
                selectedQuality: plan.selectedQuality,
                sourceSampleRate: sourceSampleRate,
                sourceChannels: sourceChannels,
                targetOutputChannels: refinedPlan.targetOutputChannels,
                directPlayEligibleAtMaximum: refinedPlan.directPlayEligibleAtMaximum,
                selectionNotes: refinedPlan.notes
            )
        }

        let transcode: (url: URL, profile: TranscodeProfile, container: String)?
        if mediaSource.SupportsTranscoding != false,
           let rawURL = mediaSource.TranscodingUrl, !rawURL.isEmpty,
           mediaSource.TranscodingSubProtocol?.lowercased() != "hls" {
            let url = try session.serverAddress.resolveServerRelativeURL(rawURL, strippingSensitiveQueryParams: true)
            let containerHint = mediaSource.TranscodingContainer ?? url.pathExtension
            let codec = extractQueryValue(named: "AudioCodec", from: url)?.lowercased()
                ?? TranscodeAudioCodec(rawValue: containerHint.lowercased())?.rawValue
                ?? plan.transcodeProfile.codec.rawValue
            let profile = [plan.transcodeProfile, plan.fallbackTranscodeProfile].first { $0.codec.rawValue == codec }
            let container = mediaSource.TranscodingContainer ?? profile?.codec.container
            if let profile, let container, url.pathExtension.lowercased() != "m3u8",
               DirectPlayCodec.detect(container: container, codec: codec) != nil {
                transcode = (url, profile, container)
            } else {
                transcode = nil
            }
        } else {
            transcode = nil
        }

        // The channel limits in the first request were based on library metadata.
        let profilesChanged = plan.transcodeProfile != refinedPlan.transcodeProfile
            || plan.fallbackTranscodeProfile != refinedPlan.fallbackTranscodeProfile
        if allowTranscodeRenegotiation,
           (profilesChanged || (allowDirect && transcode == nil)),
           mediaSource.SupportsTranscoding != false {
            let forcedTranscodePlan = StreamSelectionPlan(
                selectedQuality: refinedPlan.selectedQuality,
                networkClass: refinedPlan.networkClass,
                route: refinedPlan.route,
                eligibility: refinedPlan.eligibility,
                preferredDelivery: .transcoded,
                maxStreamingBitrate: refinedPlan.maxStreamingBitrate,
                targetOutputChannels: refinedPlan.targetOutputChannels,
                preservesMultichannel: refinedPlan.preservesMultichannel,
                transcodeProfile: refinedPlan.transcodeProfile,
                fallbackTranscodeProfile: refinedPlan.fallbackTranscodeProfile,
                directPlayEligibleAtMaximum: refinedPlan.directPlayEligibleAtMaximum,
                allowMultichannelDirectPlay: refinedPlan.allowMultichannelDirectPlay,
                notes: refinedPlan.notes
            )
            return try await preparePlayback(
                session: session,
                track: enrichedTrack,
                plan: forcedTranscodePlan,
                allowTranscodeRenegotiation: false
            )
        }

        if let (resolvedURL, negotiatedProfile, negotiatedContainer) = transcode {
            let negotiatedCodec = negotiatedProfile.codec.rawValue
            let seekBuilder: @Sendable (Double) -> URL = { seconds in
                Self.urlWithStartTimeTicks(base: resolvedURL, seconds: seconds)
            }

            var notes = refinedPlan.notes
            if allowDirect && !serverAllowsDirect {
                notes.append("Server declined direct play; using compatible \(negotiatedCodec.uppercased()) transcode.")
            }

            return AudioStreamRequest(
                url: resolvedURL,
                headers: headers,
                seekURLBuilder: seekBuilder,
                fileTypeHint: AudioFileTypeHints.fileTypeHint(container: negotiatedContainer, contentType: nil)
                    ?? negotiatedProfile.codec.audioFileTypeHint,
                expectedDuration: duration,
                requestedMode: .transcoded,
                negotiatedMethod: .transcoded,
                sourceContainer: sourceContainer,
                sourceCodec: sourceCodec,
                sourceBitrate: sourceBitrate,
                expectedContentLength: nil,
                negotiatedTranscodeContainer: negotiatedContainer,
                negotiatedTranscodeCodec: negotiatedCodec,
                selectedQuality: plan.selectedQuality,
                sourceSampleRate: sourceSampleRate,
                sourceChannels: sourceChannels,
                targetOutputChannels: negotiatedProfile.maxChannels,
                directPlayEligibleAtMaximum: refinedPlan.directPlayEligibleAtMaximum,
                selectionNotes: notes
            )
        }

        // No direct stream and no transcoding URL -> surface an actionable denial error.
        let denialReason: TranscodingDenialReason = (mediaSource.SupportsTranscoding == false)
            ? .accountPermissionDenied
            : .transcodeURLMissing
        throw StreamingPlaybackError.transcodingDenied(
            reason: denialReason,
            sourceFormat: sourceCodec ?? sourceContainer,
            selectedQuality: plan.selectedQuality,
            canDirectPlayAtMaximum: refinedPlan.directPlayEligibleAtMaximum
        )
    }

    // MARK: - Helpers

    public func authHeaders(for session: JellyfinSession) -> [String: String] {
        [
            "Authorization": authorizationHeaderValue(
                deviceName: session.deviceName,
                deviceID: session.deviceID,
                token: session.accessToken
            )
        ]
    }

    public func authorizationHeaderValue(deviceName: String, deviceID: String, token: String?) -> String {
        var parts = [
            "Client=\"\(escapeHeaderValue(clientName))\"",
            "Device=\"\(escapeHeaderValue(deviceName))\"",
            "DeviceId=\"\(escapeHeaderValue(deviceID))\"",
            "Version=\"\(escapeHeaderValue(clientVersion))\""
        ]
        if let token, !token.isEmpty {
            parts.append("Token=\"\(escapeHeaderValue(token))\"")
        }
        return "MediaBrowser " + parts.joined(separator: ", ")
    }

    public static func urlWithStartTimeTicks(base: URL, seconds: Double) -> URL {
        guard var components = URLComponents(url: base, resolvingAgainstBaseURL: false) else {
            return base
        }
        let scaled = seconds * 10_000_000
        let ticks = seconds.isFinite && scaled > 0 ? (scaled >= Double(Int64.max) ? Int64.max : Int64(scaled)) : 0
        var items = (components.queryItems ?? []).filter { $0.name.lowercased() != "starttimeticks" }
        items.append(URLQueryItem(name: "StartTimeTicks", value: String(ticks)))
        components.queryItems = items
        components.percentEncodedQuery = components.percentEncodedQuery?.replacingOccurrences(of: "+", with: "%2B")
        return components.url ?? base
    }

    // Password and Quick Connect must identify the same account namespace as restoration.
    // Never share a placeholder server ID between unrelated libraries.
    private func authenticatedSession(
        _ decoded: AuthenticateResponseBody, info: JellyfinServerInfo, address: JellyfinServerAddress,
        defaultName: String, deviceID: String, deviceName: String
    ) throws -> JellyfinSession {
        let userID = decoded.User.Id.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !decoded.AccessToken.isEmpty, !userID.isEmpty else {
            throw JellyfinClientError.invalidResponse("The server did not return an access token and user ID.")
        }
        if let serverID = decoded.ServerId, !JellyfinServerIdentity.matches(serverID, info.id) {
            throw JellyfinClientError.serverIdentityMismatch
        }
        return JellyfinSession(
            serverAddress: address, serverID: info.id, serverName: info.name, serverVersion: info.version,
            userID: userID, userName: decoded.User.Name ?? defaultName,
            accessToken: decoded.AccessToken, deviceID: deviceID, deviceName: deviceName
        )
    }

    private func performDataRequest(_ request: URLRequest, followRedirects: Bool = true) async throws -> (Data, HTTPURLResponse) {
        try Task.checkCancellation()
        let (data, response): (Data, HTTPURLResponse)
        do {
            if followRedirects {
                (data, response) = try await transport.data(for: request)
            } else {
                (data, response) = try await transport.dataWithoutRedirects(for: request)
            }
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
            throw JellyfinClientError.networkFailure
        }
        try Task.checkCancellation()

        // Defense in depth: if a custom/mock transport returned an unfollowed 3xx redirect
        // for a credential-bearing request targeting another origin, surface it cleanly.
        if (300...399).contains(response.statusCode),
           HTTPRedirectPolicy.isCredentialBearing(request),
           let requestURL = request.url,
           let location = response.value(forHTTPHeaderField: "Location"),
           let targetURL = URL(string: location, relativeTo: requestURL)?.absoluteURL,
           !HTTPRedirectPolicy.isSameOrigin(requestURL, targetURL) {
            throw JellyfinClientError.crossOriginRedirectBlocked
        }

        return (data, response)
    }

    public static func normalizeQuickConnectCode(_ raw: String) -> String {
        let separators = CharacterSet.whitespacesAndNewlines.union(CharacterSet(charactersIn: "-"))
        return raw.components(separatedBy: separators).joined()
    }

    static func isValidQuickConnectCode(_ code: String) -> Bool {
        code.utf8.count == 6 && code.utf8.allSatisfy { (48...57).contains($0) }
    }

    private static func parseISO8601Date(_ raw: String) -> Date? {
        let fractional = ISO8601DateFormatter()
        fractional.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        if let date = fractional.date(from: raw) {
            return date
        }
        let standard = ISO8601DateFormatter()
        standard.formatOptions = [.withInternetDateTime]
        return standard.date(from: raw)
    }

    private func validateHTTPStatus(_ statusCode: Int, forAuthentication: Bool) throws {
        if (200...299).contains(statusCode) { return }
        switch statusCode {
        case 401, 403:
            throw JellyfinClientError.invalidCredentials
        case 404:
            throw JellyfinClientError.endpointNotFound
        default:
            if forAuthentication && statusCode == 400 {
                throw JellyfinClientError.invalidCredentials
            }
            throw JellyfinClientError.httpError(statusCode)
        }
    }

    private func escapeHeaderValue(_ raw: String) -> String {
        raw.replacingOccurrences(of: "\\", with: "\\\\")
            .replacingOccurrences(of: "\"", with: "\\\"")
            .replacingOccurrences(of: "\r", with: "")
            .replacingOccurrences(of: "\n", with: "")
    }

    private func extractQueryValue(named name: String, from url: URL) -> String? {
        URLComponents(url: url, resolvingAgainstBaseURL: false)?
            .queryItems?
            .first(where: { $0.name.lowercased() == name.lowercased() })?
            .value
    }
}

// MARK: - Jellyfin Wire DTOs

private struct AuthenticateRequestBody: Encodable {
    let Username: String
    let Pw: String
}

private struct AuthenticateResponseBody: Decodable {
    struct UserBody: Decodable {
        let Id: String
        let Name: String?
    }
    let User: UserBody
    let AccessToken: String
    let ServerId: String?
}

private struct PublicSystemInfoBody: Decodable {
    let Id: String?
    let ServerName: String?
    let Version: String?
    let ProductName: String?
    let StartupWizardCompleted: Bool?
}

private struct QuickConnectResultBody: Decodable {
    let Authenticated: Bool
    let Secret: String
    let Code: String
    let DeviceId: String?
    let DeviceName: String?
    let DateAdded: String?
}

private struct QuickConnectExchangeRequestBody: Encodable {
    let Secret: String
}

private struct UserMeBody: Decodable {
    let Id: String
    let Name: String?
    let ServerId: String?
}

private extension String {
    var nonEmpty: String? {
        isEmpty ? nil : self
    }
}

private struct ItemsResponseBody: Decodable {
    let Items: [ItemBody]
}

private struct ItemBody: Decodable {
    struct ArtistItem: Decodable {
        let Name: String?
    }
    let Id: String
    let Name: String
    let Album: String?
    let AlbumId: String?
    let AlbumArtist: String?
    let Artists: [String]?
    let ArtistItems: [ArtistItem]?
    let ProductionYear: Int?
    let ParentIndexNumber: Int?
    let IndexNumber: Int?
    let RunTimeTicks: Int64?
    let Container: String?
    let NormalizationGain: Double?
    let MediaSources: [MediaSourceBody]?
}

private struct MediaSourceBody: Decodable {
    let Id: String?
    let Container: String?
    let Bitrate: Int?
    let Size: Int64?
    let RunTimeTicks: Int64?
    let SupportsDirectPlay: Bool?
    let SupportsDirectStream: Bool?
    let SupportsTranscoding: Bool?
    let TranscodingUrl: String?
    let TranscodingContainer: String?
    let TranscodingSubProtocol: String?
    let MediaStreams: [MediaStreamBody]?
}

private struct MediaStreamBody: Decodable {
    let `Type`: String?
    let Codec: String?
    let BitRate: Int?
    let SampleRate: Int?
    let Channels: Int?
}

private struct PlaybackInfoRequestBody: Encodable {
    let UserId: String
    let MediaSourceId: String?
    let MaxStreamingBitrate: Int?
    let AutoOpenLiveStream: Bool
    let EnableDirectPlay: Bool
    let EnableDirectStream: Bool
    let EnableTranscoding: Bool
    let DeviceProfile: DeviceProfileBody
}

private struct DeviceProfileBody: Encodable {
    let Name: String
    let MaxStreamingBitrate: Int
    let DirectPlayProfiles: [DirectPlayProfileBody]
    let TranscodingProfiles: [TranscodingProfileBody]
}

private struct DirectPlayProfileBody: Encodable {
    let `Type`: String
    let Container: String
    let AudioCodec: String?
}

private struct TranscodingProfileBody: Encodable {
    let `Type`: String
    let Container: String
    let AudioCodec: String
    let `Protocol`: String
    let Context: String
    let MaxAudioChannels: String
    let TranscodeSeekInfo: String
}

private struct PlaybackInfoResponseBody: Decodable {
    let MediaSources: [MediaSourceBody]?
    let PlaySessionId: String?
    let ErrorCode: String?
}
