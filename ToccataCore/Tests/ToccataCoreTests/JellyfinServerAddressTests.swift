import Foundation
import Testing
@testable import ToccataCore

// MARK: - Test Support

private final class AddressTestTransport: HTTPTransport, @unchecked Sendable {
    typealias DataHandler = @Sendable (URLRequest) async throws -> (Data, HTTPURLResponse)
    typealias StreamHandler = @Sendable (URLRequest) async throws -> HTTPResponseChunkStream

    private let lock = NSLock()
    private var recordedRequests: [URLRequest] = []
    private let streamHandler: StreamHandler
    private let handler: DataHandler

    var requests: [URLRequest] {
        lock.withLock { recordedRequests }
    }

    init(
        streamHandler: @escaping StreamHandler = { _ in throw URLError(.unsupportedURL) },
        handler: @escaping DataHandler
    ) {
        self.streamHandler = streamHandler
        self.handler = handler
    }

    func data(for request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        lock.withLock { recordedRequests.append(request) }
        return try await handler(request)
    }

    func stream(for request: URLRequest) async throws -> HTTPResponseChunkStream {
        lock.withLock { recordedRequests.append(request) }
        return try await streamHandler(request)
    }
}

private func publicIdentityResponse(for request: URLRequest) throws -> (Data, HTTPURLResponse) {
    let url = try #require(request.url)
    let json = #"{"Id":"srv-home-1a2b3c","ServerName":"Home Jellyfin","Version":"10.10.7"}"#
    return (Data(json.utf8), try #require(HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil)))
}

private func waveFixture() -> Data {
    // 0.1 seconds of 44.1 kHz, 16-bit stereo PCM, with distinct sample bytes.
    let samples = Data(repeating: 0x11, count: 4_410 * 4)
    var wave = Data()
    func appendWord(_ value: UInt16) {
        withUnsafeBytes(of: value.littleEndian) { wave.append(contentsOf: $0) }
    }
    func appendDoubleWord(_ value: UInt32) {
        withUnsafeBytes(of: value.littleEndian) { wave.append(contentsOf: $0) }
    }
    wave.append(contentsOf: "RIFF".utf8)
    appendDoubleWord(UInt32(samples.count + 36))
    wave.append(contentsOf: "WAVEfmt ".utf8)
    appendDoubleWord(16)
    appendWord(1)
    appendWord(2)
    appendDoubleWord(44_100)
    appendDoubleWord(176_400)
    appendWord(4)
    appendWord(16)
    wave.append(contentsOf: "data".utf8)
    appendDoubleWord(UInt32(samples.count))
    wave.append(samples)
    return wave
}

private enum SimulatedCommitError: Error, LocalizedError {
    case keychainWriteFailed

    var errorDescription: String? {
        "Unable to save updated session to Keychain."
    }
}

private func makeSession(
    url: String,
    serverID: String = "srv-home-1a2b3c",
    serverName: String = "Home Jellyfin",
    serverVersion: String = "10.10.6",
    userID: String = "user-42",
    userName: String = "listener",
    accessToken: String = "secret-access-token-987654",
    deviceID: String = "dev-001",
    deviceName: String = "Toccata Mac"
) throws -> JellyfinSession {
    JellyfinSession(
        serverAddress: try JellyfinServerAddress(rawString: url),
        serverID: serverID,
        serverName: serverName,
        serverVersion: serverVersion,
        userID: userID,
        userName: userName,
        accessToken: accessToken,
        deviceID: deviceID,
        deviceName: deviceName
    )
}

private func assertUnauthenticatedPublicInfoRequest(
    _ request: URLRequest,
    expectedURL: String,
    forbiddenSecrets: [String]
) {
    #expect(request.httpMethod == "GET")
    #expect(request.url?.absoluteString == expectedURL)
    #expect(request.url?.query == nil)
    #expect(request.httpBody == nil)
    #expect(request.httpShouldHandleCookies == false)

    let headers = request.allHTTPHeaderFields ?? [:]
    let lowerHeaderNames = Set(headers.keys.map { $0.lowercased() })
    #expect(!lowerHeaderNames.contains("authorization"))
    #expect(!lowerHeaderNames.contains("x-emby-token"))
    #expect(!lowerHeaderNames.contains("x-mediabrowser-token"))
    #expect(!lowerHeaderNames.contains("cookie"))

    let serializedHeaders = headers.map { "\($0.key)=\($0.value)" }.joined(separator: "\n")
    let rawURL = request.url?.absoluteString ?? ""
    for secret in forbiddenSecrets where !secret.isEmpty {
        #expect(!rawURL.contains(secret))
        #expect(!serializedHeaders.contains(secret))
    }
}

// MARK: - Suite

@Suite("Verified Jellyfin Address Switching & Scoped Persistence")
struct JellyfinServerAddressTests {
    @Test(arguments: [
        "https://music.example.test",
        "http://localhost:8096",
        "https://music.example.test:8443/media/jellyfin/",
        "http://[2001:db8::1]:8096/jellyfin"
    ])
    func signInConfigurationPreservesAddress(_ input: String) throws {
        let config = try JellyfinServerConfiguration(serverURL: "  " + input + "  ")
        #expect(try config.makeServerAddress() == JellyfinServerAddress(rawString: input))
    }

    @Test(arguments: [
        "music.example.test", "localhost:8443/media/jellyfin/", "192.0.2.1:8096", "[2001:db8::1]:8920/jf"
    ])
    func typedAddressesDefaultToHTTPS(_ input: String) throws {
        let expected = try JellyfinServerAddress(rawString: "https://" + input)
        let config = try JellyfinServerConfiguration(serverURL: "  " + input + "  ")
        #expect(try config.makeServerAddress() == expected)
        #expect(try JellyfinServerAddress(userInput: input) == expected)
        #expect(throws: JellyfinClientError.self) { try JellyfinServerAddress(rawString: input) }
    }

    @Test(arguments: [
        "", "ftp://server", "https://user:password@server", "https://server:99999",
        "user:password@server", "music.example.test:99999", "server:abc", "/jellyfin", "https:/server"
    ])
    func signInConfigurationRejectsInvalidURLs(_ input: String) {
        #expect(throws: JellyfinClientError.self) {
            try JellyfinServerConfiguration(serverURL: input)
        }
    }


    @Test("Address equivalence respects scheme, host case, effective port, and exact base path; descriptions redact hosts")
    func addressEquivalenceAndRedaction() throws {
        let httpsDefault = try JellyfinServerAddress(rawString: "https://Music.Example.Test/media/jf/")
        let httpsExplicit443 = try JellyfinServerAddress(rawString: "https://music.example.test:443/media/jf")
        let httpsCustomPort = try JellyfinServerAddress(rawString: "https://music.example.test:8443/media/jf")
        let httpDefault = try JellyfinServerAddress(rawString: "http://music.example.test/media/jf")
        let httpExplicit80 = try JellyfinServerAddress(rawString: "http://music.example.test:80/media/jf/")
        let differentPathCase = try JellyfinServerAddress(rawString: "https://music.example.test/Media/jf")

        #expect(httpsDefault.isEquivalent(to: httpsExplicit443))
        #expect(httpDefault.isEquivalent(to: httpExplicit80))
        #expect(!httpsDefault.isEquivalent(to: httpsCustomPort))
        #expect(!httpsDefault.isEquivalent(to: httpDefault))
        #expect(!httpsDefault.isEquivalent(to: differentPathCase))

        let scope = JellyfinAccountScope(serverID: "srv-1", userID: "user-1")
        let config = JellyfinServerAddressConfiguration(
            scope: scope,
            primary: httpsDefault,
            alternate: httpsCustomPort,
            activeSlot: .primary
        )
        #expect(!config.description.contains("music.example.test"))
        #expect(!config.debugDescription.contains("8443"))
        #expect(config.description.contains("<redacted>/media/jf"))

        let identity = JellyfinPublicServerIdentity(
            serverID: "srv-1",
            serverName: "Home",
            version: "10.10.6",
            address: httpsCustomPort
        )
        #expect(!identity.description.contains("music.example.test"))
        #expect(!identity.description.contains("8443"))

        // Hyphenated and compact Jellyfin GUIDs match canonically; empty/hyphen-only/unknown are rejected.
        #expect(JellyfinServerIdentity.matches("12345678-1234-1234-1234-1234567890ab", "123456781234123412341234567890AB"))
        #expect(!JellyfinServerIdentity.isValidServerID(""))
        #expect(!JellyfinServerIdentity.isValidServerID("---"))
        #expect(!JellyfinServerIdentity.isValidServerID("unknown"))
        #expect(!JellyfinServerIdentity.isValidServerID("UNKNOWN"))

        let hyphenScope = JellyfinAccountScope(serverID: "12345678-1234-1234-1234-1234567890ab", userID: "aaaa-bbbb")
        let compactScope = JellyfinAccountScope(serverID: "123456781234123412341234567890AB", userID: "AAAABBBB")
        #expect(hyphenScope == compactScope)
        #expect(hyphenScope.storageKey == compactScope.storageKey)
    }

    @Test("Both-way switch preserves identity, token, duplicate queued songs, position, existing download, port, and base path")
    func bothWayTransitionsPreserveQueueDuplicatesAndDownloads() async throws {
        let primaryURL = "http://lan.local.test:8096/media/jf"
        let alternateInput = "https://remote.example.test:8443/sub/jellyfin/"
        let normalizedAlternateURL = "https://remote.example.test:8443/sub/jellyfin"

        let initialSession = try makeSession(url: primaryURL)
        let forbiddenSecrets = [initialSession.accessToken, initialSession.userName, initialSession.deviceID]

        let wave = waveFixture()
        let transport = AddressTestTransport(streamHandler: { request in
            let url = try #require(request.url)
            let headers = ["Content-Type": "audio/wav", "Content-Length": "\(wave.count)"]
            let response = try #require(HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: headers))
            return HTTPResponseChunkStream(response: response, chunks: AsyncThrowingStream {
                $0.yield(wave)
                $0.finish()
            })
        }) { request in
            let url = try #require(request.url)
            if url.path.hasSuffix("/System/Info/Public") {
                return try publicIdentityResponse(for: request)
            }
            guard url.lastPathComponent == "PlaybackInfo" else { throw URLError(.unsupportedURL) }
            let itemID = try #require(url.pathComponents.dropLast().last)
            let auth = request.value(forHTTPHeaderField: "Authorization") ?? ""
            #expect(auth.contains("Token=\"\(initialSession.accessToken)\""))
            let json = """
            {
              "PlaySessionId": "ps-switch",
              "MediaSources": [{
                "Id": "src-\(itemID)", "Container": "wav", "Size": \(wave.count),
                "SupportsDirectPlay": true, "SupportsDirectStream": true, "SupportsTranscoding": false,
                "MediaStreams": [{ "Type": "Audio", "Codec": "pcm_s16le", "SampleRate": 44100, "Channels": 2 }]
              }]
            }
            """
            return (Data(json.utf8), try #require(HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil)))
        }
        let client = JellyfinClient(transport: transport)
        let store = InMemoryJellyfinServerAddressStore()
        let manager = JellyfinServerAddressManager(store: store)

        let tracks = (1...3).map { number in
            JellyfinTrack(
                id: "trk-\(number)", title: "Movement \(number)", artist: "Artist",
                albumID: "alb-7", albumTitle: "Suite", trackNumber: number, durationSeconds: 180,
                mediaSourceID: "src-trk-\(number)", container: "wav", codec: "pcm_s16le", sizeBytes: Int64(wave.count)
            )
        }
        let albumGroup = JellyfinAlbumGroup(id: "alb-7", title: "Suite", artist: "Artist", year: "2026", tracks: tracks)
        let (album, _) = albumGroup.makeAlbumAndTrackMap()
        var queue = PlaybackQueue(songs: album.songs, index: 1, position: 42.5)
        queue.enqueue([album.songs[1]], next: false)
        queue.repeatMode = .all
        let originalQueue = queue
        #expect(queue.entries[1].song.id == queue.entries[3].song.id)
        #expect(queue.entries[1].id != queue.entries[3].id)

        let tempDir = FileManager.default.temporaryDirectory.appendingPathComponent("toccata-issue6-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: tempDir) }
        let library = try LocalLibraryStore(databaseURL: tempDir.appendingPathComponent("library.sqlite3"))
        let libraryScope = LibraryScope(session: initialSession)
        try await library.upsertTracks(tracks.map { SyncedTrack(track: $0) }, scope: libraryScope, syncGeneration: "initial")
        let expectedIDs = Set(tracks.map(\.id))
        let downloads = DownloadTransferManager(
            client: client,
            rootDirectory: tempDir.appendingPathComponent("downloads"),
            qualityStore: DownloadQualityStore(keyValueStore: InMemoryAccountKeyValueStore()),
            configuration: DownloadTransferConfiguration(maxConcurrentDownloads: 1, recoveryPolicy: .none)
        )
        await downloads.attachSession(initialSession)
        await downloads.enqueue(tracks[0], quality: .maximum)
        await downloads.waitUntilIdle()
        let originalDownload = try #require(downloads.currentSummary().downloads.first)
        let originalURL = try #require(downloads.downloadedFileURL(forItemID: originalDownload.id))
        #expect(try Data(contentsOf: originalURL) == wave)

        let beforeSave = transport.requests.count
        let savedConfig = try manager.saveAlternateAddress(alternateInput, for: initialSession)
        #expect(savedConfig.activeSlot == .primary)
        #expect(savedConfig.alternate?.displayString == normalizedAlternateURL)
        #expect(transport.requests.count == beforeSave)

        // Leave one persisted transfer queued without starting its request on the primary.
        await downloads.detachSession()
        await downloads.enqueue(tracks[1], quality: .maximum)
        await downloads.attachSession(initialSession, resumePending: false)
        let queued = try #require(downloads.currentSummary().transfers.first)
        #expect(queued.id == tracks[1].id)
        #expect(queued.state == .queued)

        let activeSession = SessionBox(initialSession)
        for (slot, expectedURL, track) in [
            (JellyfinAddressSlot.alternate, normalizedAlternateURL, tracks[1]),
            (.primary, primaryURL, tracks[2])
        ] {
            let switchRequestIndex = transport.requests.count
            let result = try await manager.switchSession(activeSession.value, to: slot, using: client) { session in
                activeSession.value = session
                await downloads.updateSessionAddress(session)
            }
            assertUnauthenticatedPublicInfoRequest(
                transport.requests[switchRequestIndex],
                expectedURL: "\(expectedURL)/System/Info/Public",
                forbiddenSecrets: forbiddenSecrets
            )
            #expect(result.preservesAccountIdentity)
            #expect(result.session.serverAddress.displayString == expectedURL)
            #expect(result.configuration.activeSlot == slot)
            #expect(store.configuration(for: result.scope)?.activeSlot == slot)
            #expect(activeSession.value == result.session)
            #expect(queue == originalQueue)

            let cachedTracks = try await library.fetchTracks(scope: LibraryScope(session: result.session))
            #expect(cachedTracks.count == tracks.count)
            #expect(Set(cachedTracks.map(\.id)) == expectedIDs)
            #expect(downloads.currentSummary().downloads.contains(originalDownload))
            #expect(downloads.downloadedFileURL(forItemID: originalDownload.id) == originalURL)

            // The alternate picks up the queued transfer. A new transfer verifies the return trip.
            if slot == .primary { await downloads.enqueue(track, quality: .maximum) }
            await downloads.waitUntilIdle()
            let audioURL = try #require(downloads.downloadedFileURL(forItemID: track.id))
            #expect(try Data(contentsOf: audioURL) == wave)
            let requests = Array(transport.requests.dropFirst(switchRequestIndex + 1))
            #expect(requests.count == 2)
            #expect(requests.first?.url?.absoluteString.hasPrefix("\(expectedURL)/Items/\(track.id)/PlaybackInfo") == true)
            #expect(requests.last?.url?.absoluteString.hasPrefix("\(expectedURL)/Audio/\(track.id)/stream") == true)
        }

        #expect(try Data(contentsOf: originalURL) == wave)
        #expect(downloads.availableItemIDs == expectedIDs)
        #expect(downloads.currentSummary().downloads.count == tracks.count)
        let key = try #require(DownloadAccountKey(session: activeSession.value))
        let manifest = try downloads.storage.loadManifest(for: key)
        #expect(Set(manifest.downloads.map(\.id)) == expectedIDs)
        let persisted = try #require(manifest.downloads.first { $0.id == originalDownload.id })
        #expect(persisted.relativeFileName == originalDownload.relativeFileName)
        #expect(persisted.fileSizeBytes == originalDownload.fileSizeBytes)
    }

    @Test("Rejects mismatched, empty, missing, and unknown destination server IDs before auth without leaking credentials")
    func rejectsInvalidOrMismatchedDestinationIdentitiesBeforeAuth() async throws {
        let primaryURL = "https://primary.example.test/jf"
        let alternateURL = "https://wrong.example.test:9443/other"
        let session = try makeSession(url: primaryURL, serverID: "srv-expected-111", serverName: "My Music")
        let forbiddenSecrets = [session.accessToken, session.userName, session.deviceID]

        let cases: [(payload: String, expectedError: JellyfinAddressSwitchError)] = [
            (
                #"{"Id":"srv-different-999","ServerName":"Someone Else","Version":"10.10.6"}"#,
                .serverIdentityMismatch(expectedServerName: "My Music", actualServerName: "Someone Else")
            ),
            (
                #"{"Id":"","ServerName":"Empty ID","Version":"10.10.6"}"#,
                .missingDestinationServerIdentity
            ),
            (
                #"{"Id":"   ","ServerName":"Whitespace ID","Version":"10.10.6"}"#,
                .missingDestinationServerIdentity
            ),
            (
                #"{"Id":"unknown","ServerName":"Unknown ID","Version":"10.10.6"}"#,
                .missingDestinationServerIdentity
            ),
            (
                #"{"Id":"UNKNOWN","ServerName":"Upper Unknown","Version":"10.10.6"}"#,
                .missingDestinationServerIdentity
            ),
            (
                #"{"ServerName":"No ID Field","Version":"10.10.6"}"#,
                .missingDestinationServerIdentity
            ),
            (
                #"not-valid-json"#,
                .invalidResponse
            )
        ]

        for testCase in cases {
            let transport = AddressTestTransport { request in
                let url = try #require(request.url)
                return (Data(testCase.payload.utf8), HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil)!)
            }
            let client = JellyfinClient(transport: transport)
            let store = InMemoryJellyfinServerAddressStore()
            let manager = JellyfinServerAddressManager(store: store)
            _ = try manager.saveAlternateAddress(alternateURL, for: session)

            let commitCalled = FlagBox()
            do {
                _ = try await manager.switchSession(
                    session,
                    to: .alternate,
                    using: client,
                    onCommit: { _ in commitCalled.set() }
                )
                Issue.record("Expected \(testCase.expectedError) for payload \(testCase.payload)")
            } catch let error as JellyfinAddressSwitchError {
                #expect(error == testCase.expectedError)
                // Error description never leaks raw host, port, or token.
                let desc = error.errorDescription ?? ""
                #expect(!desc.contains("wrong.example.test"))
                #expect(!desc.contains("9443"))
                #expect(!desc.contains(session.accessToken))
            }

            #expect(!commitCalled.isSet)
            #expect(transport.requests.count == 1)
            assertUnauthenticatedPublicInfoRequest(
                transport.requests[0],
                expectedURL: "\(alternateURL)/System/Info/Public",
                forbiddenSecrets: forbiddenSecrets
            )

            // Stored active slot remains primary.
            let config = try manager.configuration(for: session)
            #expect(config.activeSlot == .primary)
            #expect(config.activeAddress.displayString == primaryURL)
        }
    }

    @Test("Rejects empty or unknown expected session serverID before making any network request")
    func rejectsMissingOrUnknownExpectedServerID() async throws {
        for badID in ["", "   ", "unknown", "UNKNOWN"] {
            let session = try makeSession(url: "https://primary.example.test", serverID: badID)
            let transport = AddressTestTransport { _ in
                Issue.record("Transport must not be called when expected serverID is invalid.")
                throw URLError(.unknown)
            }
            let client = JellyfinClient(transport: transport)
            let manager = JellyfinServerAddressManager(store: InMemoryJellyfinServerAddressStore())

            #expect(throws: JellyfinAddressSwitchError.missingExpectedServerIdentity) {
                _ = try manager.saveAlternateAddress("https://alt.example.test", for: session)
            }

            do {
                _ = try await manager.switchSession(session, to: .alternate, using: client)
                Issue.record("Expected missingExpectedServerIdentity")
            } catch let error as JellyfinAddressSwitchError {
                #expect(error == .missingExpectedServerIdentity)
            }
            #expect(transport.requests.isEmpty)
        }
    }

    @Test("Offline, HTTP errors, and commit failures preserve active slot and existing state without leaking credentials")
    func offlineHTTPErrorAndCommitFailureHandling() async throws {
        let primaryURL = "https://primary.example.test/jf"
        let alternateURL = "https://alt.example.test:8096/jf"
        let session = try makeSession(url: primaryURL)
        let forbiddenSecrets = [session.accessToken, session.userName, session.deviceID]

        // 1) Offline network error.
        let offlineTransport = AddressTestTransport { _ in
            throw URLError(.notConnectedToInternet)
        }
        let offlineManager = JellyfinServerAddressManager(store: InMemoryJellyfinServerAddressStore())
        _ = try offlineManager.saveAlternateAddress(alternateURL, for: session)

        do {
            _ = try await offlineManager.switchSession(session, to: .alternate, using: JellyfinClient(transport: offlineTransport))
            Issue.record("Expected networkFailure")
        } catch let error as JellyfinAddressSwitchError {
            #expect(error == .networkFailure)
            #expect(!(error.errorDescription ?? "").contains("alt.example.test"))
        }
        #expect(offlineTransport.requests.count == 1)
        assertUnauthenticatedPublicInfoRequest(
            offlineTransport.requests[0],
            expectedURL: "\(alternateURL)/System/Info/Public",
            forbiddenSecrets: forbiddenSecrets
        )
        #expect(try offlineManager.configuration(for: session).activeSlot == .primary)

        // 2) HTTP 404 -> endpointNotFound, HTTP 503 -> httpError(503).
        for (status, expected): (Int, JellyfinAddressSwitchError) in [(404, .endpointNotFound), (503, .httpError(503))] {
            let httpTransport = AddressTestTransport { request in
                (Data(), HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: nil, headerFields: nil)!)
            }
            let manager = JellyfinServerAddressManager(store: InMemoryJellyfinServerAddressStore())
            _ = try manager.saveAlternateAddress(alternateURL, for: session)
            do {
                _ = try await manager.switchSession(session, to: .alternate, using: JellyfinClient(transport: httpTransport))
                Issue.record("Expected \(expected)")
            } catch let error as JellyfinAddressSwitchError {
                #expect(error == expected)
            }
            #expect(try manager.configuration(for: session).activeSlot == .primary)
        }

        // 2b) Cross-origin redirect spoofing on /System/Info/Public is rejected even if body matches serverID.
        let spoofedRedirectTransport = AddressTestTransport { _ in
            let redirectedURL = URL(string: "\(primaryURL)/System/Info/Public")!
            let json = #"{"Id":"srv-home-1a2b3c","ServerName":"Home Jellyfin","Version":"10.10.6"}"#
            return (Data(json.utf8), HTTPURLResponse(url: redirectedURL, statusCode: 200, httpVersion: nil, headerFields: nil)!)
        }
        let redirectManager = JellyfinServerAddressManager(store: InMemoryJellyfinServerAddressStore())
        _ = try redirectManager.saveAlternateAddress(alternateURL, for: session)
        do {
            _ = try await redirectManager.switchSession(session, to: .alternate, using: JellyfinClient(transport: spoofedRedirectTransport))
            Issue.record("Expected crossOriginRedirectRejected")
        } catch let error as JellyfinAddressSwitchError {
            #expect(error == .crossOriginRedirectRejected)
        }
        #expect(try redirectManager.configuration(for: session).activeSlot == .primary)

        // 3) Commit (e.g. Keychain update) throws -> activeSlot stays primary.
        let okTransport = AddressTestTransport { request in
            let json = #"{"Id":"srv-home-1a2b3c","ServerName":"Home Jellyfin","Version":"10.10.6"}"#
            return (Data(json.utf8), HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!)
        }
        let commitManager = JellyfinServerAddressManager(store: InMemoryJellyfinServerAddressStore())
        _ = try commitManager.saveAlternateAddress(alternateURL, for: session)
        do {
            _ = try await commitManager.switchSession(
                session,
                to: .alternate,
                using: JellyfinClient(transport: okTransport),
                onCommit: { _ in throw SimulatedCommitError.keychainWriteFailed }
            )
            Issue.record("Expected commitFailed")
        } catch let error as JellyfinAddressSwitchError {
            #expect(error == .commitFailed("Unable to save updated session to Keychain."))
        }
        #expect(try commitManager.configuration(for: session).activeSlot == .primary)
        #expect(commitManager.store.configuration(for: try #require(JellyfinAccountScope(session: session)))?.activeSlot == .primary)
    }

    @Test("Rejects same-origin redirects whether returned directly or already followed")
    func sameOriginRedirectsFailBeforeCommit() async throws {
        let session = try makeSession(url: "https://primary.example.test/jf")
        let manager = JellyfinServerAddressManager(store: InMemoryJellyfinServerAddressStore())
        try manager.saveAlternateAddress("https://alternate.example.test/jf", for: session)
        for status in [302, 200] {
            let transport = AddressTestTransport { request in
                let (data, originalResponse) = try publicIdentityResponse(for: request)
                let originalURL = try #require(originalResponse.url)
                let redirectedURL = originalURL.deletingLastPathComponent().appendingPathComponent("Other")
                let response = try #require(HTTPURLResponse(
                    url: status == 302 ? originalURL : redirectedURL,
                    statusCode: status,
                    httpVersion: nil,
                    headerFields: status == 302 ? ["Location": redirectedURL.absoluteString] : nil
                ))
                return (data, response)
            }
            await #expect(throws: JellyfinAddressSwitchError.redirectRejected) {
                try await manager.switchSession(session, to: .alternate, using: JellyfinClient(transport: transport)) { _ in
                    Issue.record("Redirected identity must never reach the commit callback.")
                }
            }
            #expect(transport.requests.count == 1)
        }
    }

    @Test("Rejects overlapping switches and invalidates a probe after an address edit")
    func staleVerificationDoesNotCommit() async throws {
        let session = try makeSession(url: "https://primary.example.test/jf")
        let manager = JellyfinServerAddressManager(store: InMemoryJellyfinServerAddressStore())
        try manager.saveAlternateAddress("https://alternate.example.test/jf", for: session)
        let started = AsyncStream<Void>.makeStream()
        let release = AsyncStream<Void>.makeStream()
        let transport = AddressTestTransport { request in
            started.continuation.yield()
            for await _ in release.stream {}
            return try publicIdentityResponse(for: request)
        }
        let client = JellyfinClient(transport: transport)
        let first = Task {
            try await manager.switchSession(session, to: .alternate, using: client) { _ in
                Issue.record("The stale probe must never reach the commit callback.")
            }
        }
        var startedIterator = started.stream.makeAsyncIterator()
        _ = await startedIterator.next()
        await #expect(throws: JellyfinAddressSwitchError.switchInProgress) {
            try await manager.switchSession(session, to: .alternate, using: client)
        }
        let replacement = try manager.saveAlternateAddress("https://new.example.test/jf", for: session)
        release.continuation.finish()
        await #expect(throws: JellyfinAddressSwitchError.staleTransition) { try await first.value }
        #expect(manager.store.configuration(for: replacement.scope) == replacement)
        #expect(transport.requests.count == 1)
    }

    @Test("Cancellation before session persistence rolls back the staged slot; cancellation after persistence completes it")
    func cancellationAroundCommit() async throws {
        let session = try makeSession(url: "https://primary.example.test/jf")
        let manager = JellyfinServerAddressManager(store: InMemoryJellyfinServerAddressStore())
        let original = try manager.saveAlternateAddress("https://alternate.example.test/jf", for: session)
        let client = JellyfinClient(transport: AddressTestTransport(handler: publicIdentityResponse))
        let activeSession = SessionBox(session)

        await #expect(throws: JellyfinAddressSwitchError.cancelled) {
            try await Task {
                try await manager.switchSession(session, to: .alternate, using: client) { next in
                    withUnsafeCurrentTask { $0?.cancel() }
                    try Task.checkCancellation()
                    activeSession.value = next
                }
            }.value
        }
        #expect(manager.store.configuration(for: original.scope) == original)
        #expect(activeSession.value == session)

        let result = try await Task {
            try await manager.switchSession(session, to: .alternate, using: client) { next in
                activeSession.value = next
                withUnsafeCurrentTask { $0?.cancel() }
            }
        }.value
        #expect(activeSession.value == result.session)
        #expect(manager.store.configuration(for: original.scope) == result.configuration)
        #expect(result.configuration.activeSlot == .alternate)
    }

    @Test("An address preference write failure prevents session persistence")
    func preferenceFailurePreventsSessionCommit() async throws {
        let session = try makeSession(url: "https://primary.example.test/jf")
        let manager = JellyfinServerAddressManager(store: FailingSelectionStore())
        let original = try manager.saveAlternateAddress("https://alternate.example.test/jf", for: session)
        let client = JellyfinClient(transport: AddressTestTransport(handler: publicIdentityResponse))
        await #expect(throws: CocoaError.self) {
            try await manager.switchSession(session, to: .alternate, using: client) { _ in
                Issue.record("A failed preference write must not reach the commit callback.")
            }
        }
        #expect(manager.store.configuration(for: original.scope) == original)
    }

    @Test("Sign-out during commit cannot restore cleared address preferences")
    func signOutDuringCommitDoesNotResurrectPreferences() async throws {
        let session = try makeSession(url: "https://primary.example.test/jf")
        let manager = JellyfinServerAddressManager(store: InMemoryJellyfinServerAddressStore())
        let original = try manager.saveAlternateAddress("https://alternate.example.test/jf", for: session)
        let client = JellyfinClient(transport: AddressTestTransport(handler: publicIdentityResponse))
        await #expect(throws: JellyfinAddressSwitchError.staleTransition) {
            try await manager.switchSession(session, to: .alternate, using: client) { _ in
                manager.clearAddresses(for: original.scope)
            }
        }
        #expect(manager.store.configuration(for: original.scope) == nil)
    }

    @Test("Cancellation before or during verification aborts cleanly without committing or leaking credentials")
    func cancellationPreservesSessionAndState() async throws {
        let primaryURL = "https://primary.example.test/jf"
        let alternateURL = "https://slow.example.test/jf"
        let session = try makeSession(url: primaryURL)
        let forbiddenSecrets = [session.accessToken, session.userName, session.deviceID]

        let requestStarted = AsyncStream<Void>.makeStream()
        let transport = AddressTestTransport { _ in
            requestStarted.continuation.yield()
            try await Task.sleep(for: .seconds(30))
            throw CancellationError()
        }
        let client = JellyfinClient(transport: transport)
        let manager = JellyfinServerAddressManager(store: InMemoryJellyfinServerAddressStore())
        _ = try manager.saveAlternateAddress(alternateURL, for: session)

        let commitCalled = FlagBox()
        let switchTask = Task {
            try await manager.switchSession(
                session,
                to: .alternate,
                using: client,
                onCommit: { _ in commitCalled.set() }
            )
        }

        var iter = requestStarted.stream.makeAsyncIterator()
        _ = await iter.next()
        switchTask.cancel()

        do {
            _ = try await switchTask.value
            Issue.record("Expected cancelled error")
        } catch let error as JellyfinAddressSwitchError {
            #expect(error == .cancelled)
        }

        #expect(!commitCalled.isSet)
        #expect(transport.requests.count == 1)
        assertUnauthenticatedPublicInfoRequest(
            transport.requests[0],
            expectedURL: "\(alternateURL)/System/Info/Public",
            forbiddenSecrets: forbiddenSecrets
        )
        #expect(try manager.configuration(for: session).activeSlot == .primary)

        // Pre-cancelled task does not even hit transport.
        let neverCalledTransport = AddressTestTransport { _ in
            Issue.record("Transport must not run for an already cancelled task.")
            throw CancellationError()
        }
        let preCancelledTask = Task {
            await withTaskGroup(of: Void.self) { group in
                group.cancelAll()
            }
            withUnsafeCurrentTask { $0?.cancel() }
            return try await manager.switchSession(session, to: .alternate, using: JellyfinClient(transport: neverCalledTransport))
        }
        do {
            _ = try await preCancelledTask.value
            Issue.record("Expected cancelled error for pre-cancelled task")
        } catch let error as JellyfinAddressSwitchError {
            #expect(error == .cancelled)
        }
        #expect(neverCalledTransport.requests.isEmpty)
    }

    @Test("Validation guards reject duplicate addresses, embedded credentials, and editing the active slot")
    func validationAndActiveSlotGuards() async throws {
        let primaryURL = "https://home.example.test:8096/jf"
        let alternateURL = "https://remote.example.test/jf"
        let session = try makeSession(url: primaryURL)
        let manager = JellyfinServerAddressManager(store: InMemoryJellyfinServerAddressStore())

        // Embedded credentials rejected.
        #expect(throws: JellyfinAddressSwitchError.self) {
            _ = try manager.saveAlternateAddress("https://user:pass@remote.example.test/jf", for: session)
        }

        // Duplicate of primary (ignoring trailing slash & case) rejected.
        #expect(throws: JellyfinAddressSwitchError.duplicateAddress) {
            _ = try manager.saveAlternateAddress("https://HOME.EXAMPLE.TEST:8096/jf/", for: session)
        }

        // Switching without alternate saved fails before network.
        let transport = AddressTestTransport { request in
            let json = #"{"Id":"srv-home-1a2b3c","ServerName":"Home Jellyfin","Version":"10.10.6"}"#
            return (Data(json.utf8), HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!)
        }
        let client = JellyfinClient(transport: transport)
        do {
            _ = try await manager.switchSession(session, to: .alternate, using: client)
            Issue.record("Expected alternateAddressNotConfigured")
        } catch let error as JellyfinAddressSwitchError {
            #expect(error == .alternateAddressNotConfigured)
        }
        #expect(transport.requests.isEmpty)

        // Save alternate, switch to alternate, verify active slot cannot be removed or overwritten.
        _ = try manager.saveAlternateAddress(alternateURL, for: session)
        let switched = try await manager.switchSession(session, to: .alternate, using: client)

        #expect(throws: JellyfinAddressSwitchError.cannotModifyActiveAddress) {
            _ = try manager.removeAlternateAddress(for: switched.session)
        }
        #expect(throws: JellyfinAddressSwitchError.cannotModifyActiveAddress) {
            _ = try manager.saveAlternateAddress("https://other-alt.example.test/jf", for: switched.session)
        }

        // Updating inactive primary while on alternate IS allowed, and switching back uses the updated primary.
        let updatedPrimaryURL = "https://new-lan.example.test:8096/jf"
        let updatedConfig = try manager.savePrimaryAddress(updatedPrimaryURL, for: switched.session)
        #expect(updatedConfig.primary.displayString == updatedPrimaryURL)
        #expect(updatedConfig.activeSlot == .alternate)

        let returned = try await manager.switchSession(switched.session, to: .primary, using: client)
        #expect(returned.session.serverAddress.displayString == updatedPrimaryURL)
        #expect(returned.configuration.activeSlot == .primary)

        // Now on primary, removing alternate succeeds.
        let removed = try manager.removeAlternateAddress(for: returned.session)
        #expect(removed.alternate == nil)
        #expect(!removed.canSwitch)
    }

    @Test("Scoped persistence isolates accounts, cleans up on sign-out, and never persists credentials in UserDefaults")
    func persistenceIsolationSignOutCleanupAndZeroCredentials() async throws {
        let suiteName = "app.toccata.tests.addresses.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let sessionA = try makeSession(
            url: "https://lan-a.example.test:8096",
            serverID: "srv-alpha",
            userID: "user-1",
            userName: "login-alice-private",
            accessToken: "alice-secret-token-xyz",
            deviceID: "device-alice-99"
        )
        let sessionB = try makeSession(
            url: "https://lan-a.example.test:8096",
            serverID: "srv-alpha",
            userID: "user-2",
            userName: "login-bob-private",
            accessToken: "bob-secret-token-uvw",
            deviceID: "device-bob-88"
        )
        let sessionC = try makeSession(
            url: "https://other.example.test/jf",
            serverID: "srv-beta",
            userID: "user-1",
            userName: "login-charlie-private",
            accessToken: "beta-secret-token-111",
            deviceID: "device-beta-77"
        )

        // Scope key collision check.
        let collision1 = JellyfinAccountScope(serverID: "a:b", userID: "c")
        let collision2 = JellyfinAccountScope(serverID: "a", userID: "b:c")
        #expect(collision1.storageKey != collision2.storageKey)

        // Persist across separate store & manager instances.
        let store1 = UserDefaultsJellyfinServerAddressStore(userDefaults: defaults)
        let manager1 = JellyfinServerAddressManager(store: store1)

        _ = try manager1.saveAlternateAddress("https://wan-a.example.test/jellyfin", for: sessionA)
        _ = try manager1.saveAlternateAddress("https://bob-alt.example.test:8443/jf", for: sessionB)
        _ = try manager1.saveAlternateAddress("https://beta-alt.example.test/music", for: sessionC)

        // Switch Account A to alternate so activeSlot == .alternate is persisted too.
        let transport = AddressTestTransport { request in
            let json = #"{"Id":"srv-alpha","ServerName":"Alpha","Version":"10.10.6"}"#
            return (Data(json.utf8), HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!)
        }
        let switchedA = try await manager1.switchSession(sessionA, to: .alternate, using: JellyfinClient(transport: transport))

        // Verify raw UserDefaults contains ZERO credentials.
        let rawData = try #require(defaults.data(forKey: UserDefaultsJellyfinServerAddressStore.defaultStorageKey))
        let rawText = String(decoding: rawData, as: UTF8.self)
        for secret in [
            sessionA.accessToken, sessionB.accessToken, sessionC.accessToken,
            sessionA.userName, sessionB.userName, sessionC.userName,
            sessionA.deviceID, sessionB.deviceID, sessionC.deviceID
        ] {
            #expect(!rawText.contains(secret))
        }

        // Fresh manager instance backed by the same UserDefaults reads back exact scoped state.
        let store2 = UserDefaultsJellyfinServerAddressStore(userDefaults: defaults)
        let manager2 = JellyfinServerAddressManager(store: store2)

        let reloadedA = try manager2.configuration(for: switchedA.session)
        #expect(reloadedA.primary.displayString == "https://lan-a.example.test:8096")
        #expect(reloadedA.alternate?.displayString == "https://wan-a.example.test/jellyfin")
        #expect(reloadedA.activeSlot == .alternate)

        // Reconciles activeSlot if session relaunches on primary address.
        let reconciledA = try manager2.configuration(for: sessionA)
        #expect(reconciledA.activeSlot == .primary)
        #expect(reconciledA.alternate?.displayString == "https://wan-a.example.test/jellyfin")

        let reloadedB = try manager2.configuration(for: sessionB)
        #expect(reloadedB.alternate?.displayString == "https://bob-alt.example.test:8443/jf")
        #expect(reloadedB.activeSlot == .primary)

        let reloadedC = try manager2.configuration(for: sessionC)
        #expect(reloadedC.alternate?.displayString == "https://beta-alt.example.test/music")

        // Scoped sign-out cleanup removes ONLY Account A, leaving Accounts B and C intact.
        manager2.clearAddresses(for: switchedA.session)

        let afterSignOutA = try manager2.configuration(for: sessionA)
        #expect(afterSignOutA.alternate == nil)
        #expect(afterSignOutA.activeSlot == .primary)

        let stillPresentB = try manager2.configuration(for: sessionB)
        #expect(stillPresentB.alternate?.displayString == "https://bob-alt.example.test:8443/jf")

        let stillPresentC = try manager2.configuration(for: sessionC)
        #expect(stillPresentC.alternate?.displayString == "https://beta-alt.example.test/music")
    }
}

// MARK: - Concurrency Test Boxes

private final class SessionBox: @unchecked Sendable {
    private let lock = NSLock()
    private var _value: JellyfinSession

    init(_ value: JellyfinSession) {
        self._value = value
    }

    var value: JellyfinSession {
        get { lock.withLock { _value } }
        set { lock.withLock { _value = newValue } }
    }
}

private final class FlagBox: @unchecked Sendable {
    private let lock = NSLock()
    private var _flag = false

    var isSet: Bool {
        lock.withLock { _flag }
    }

    func set() {
        lock.withLock { _flag = true }
    }
}

private struct FailingSelectionStore: JellyfinServerAddressStoring {
    private let store = InMemoryJellyfinServerAddressStore()

    func configuration(for scope: JellyfinAccountScope) -> JellyfinServerAddressConfiguration? {
        store.configuration(for: scope)
    }

    func save(_ configuration: JellyfinServerAddressConfiguration) throws {
        guard configuration.activeSlot == .primary else { throw CocoaError(.fileWriteUnknown) }
        try store.save(configuration)
    }

    func removeConfiguration(for scope: JellyfinAccountScope) { store.removeConfiguration(for: scope) }
    func removeAllConfigurations() { store.removeAllConfigurations() }
    func allScopes() -> [JellyfinAccountScope] { store.allScopes() }
}
