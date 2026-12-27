import Foundation
import Testing
import ToccataCore

private final class InstantMixMockTransport: HTTPTransport, @unchecked Sendable {
    typealias Handler = @Sendable (URLRequest) async throws -> (Data, HTTPURLResponse)

    private let lock = NSLock()
    private var _requests: [URLRequest] = []
    private let handler: Handler

    var requests: [URLRequest] {
        lock.withLock { _requests }
    }

    init(handler: @escaping Handler) {
        self.handler = handler
    }

    func data(for request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        lock.withLock { _requests.append(request) }
        return try await handler(request)
    }

    func stream(for request: URLRequest) async throws -> HTTPResponseChunkStream {
        let url = request.url ?? URL(string: "https://example.invalid")!
        let response = HTTPURLResponse(url: url, statusCode: 404, httpVersion: nil, headerFields: nil)!
        return HTTPResponseChunkStream(response: response, chunks: AsyncThrowingStream { $0.finish() })
    }
}

@Suite("Jellyfin Instant Mix API & Stale Result Coordination")
struct JellyfinInstantMixTests {
    private func makeSession(baseURL: String = "https://music.example.test:8443/jellyfin") throws -> JellyfinSession {
        JellyfinSession(
            serverAddress: try JellyfinServerAddress(rawString: baseURL),
            serverID: "srv-1234567890abcdef1234567890ab",
            serverName: "Home Jellyfin",
            serverVersion: "10.10.0",
            userID: "user-42",
            userName: "Listener",
            accessToken: "SECRET_TOKEN_VALUE",
            deviceID: "dev-1",
            deviceName: "Test Mac"
        )
    }

    private func makeCatalog() -> PlaybackCatalog {
        let tracks = [
            SyncedTrack(track: JellyfinTrack(id: "t1", title: "One", artist: "A", albumID: "alb1", albumTitle: "Alb 1", trackNumber: 1, durationSeconds: 200)),
            SyncedTrack(track: JellyfinTrack(id: "t2", title: "Two", artist: "B", albumID: "alb2", albumTitle: "Alb 2", trackNumber: 1, durationSeconds: 210)),
            SyncedTrack(track: JellyfinTrack(id: "t3", title: "Three", artist: "C", albumID: "alb3", albumTitle: "Alb 3", trackNumber: 1, durationSeconds: 220))
        ]
        return PlaybackCatalog(tracks: tracks, playlists: [])
    }

    @Test("Item Instant Mix preserves base path, sends Authorization header only, and deduplicates returned IDs in order")
    func itemInstantMixRequestAndDeduplication() async throws {
        let session = try makeSession()
        let json = """
        {
          "Items": [
            { "Id": "t2" },
            { "Id": "t1" },
            { "Id": "t2" },
            { "Id": "   " },
            { "Id": "t3" }
          ]
        }
        """
        let transport = InstantMixMockTransport { req in
            let response = HTTPURLResponse(url: req.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!
            return (Data(json.utf8), response)
        }
        let client = JellyfinClient(transport: transport)

        let result = try await client.fetchInstantMix(
            session: session,
            seed: .album(id: "jf:alb-99", title: "Migration"),
            limit: 40
        )

        #expect(result.itemIDs == ["t2", "t1", "t3"])
        let req = try #require(transport.requests.first)
        let url = try #require(req.url)
        let components = try #require(URLComponents(url: url, resolvingAgainstBaseURL: false))
        #expect(req.httpMethod == "GET")
        #expect(components.path == "/jellyfin/Items/alb-99/InstantMix")
        let query = Dictionary(uniqueKeysWithValues: (components.queryItems ?? []).map { ($0.name, $0.value ?? "") })
        #expect(query["UserId"] == "user-42")
        #expect(query["Limit"] == "40")
        #expect(query["api_key"] == nil)
        #expect(query["token"] == nil)
        #expect(!url.absoluteString.contains("SECRET_TOKEN_VALUE"))
        let authHeader = try #require(req.value(forHTTPHeaderField: "Authorization"))
        #expect(authHeader.hasPrefix("MediaBrowser "))
        #expect(authHeader.contains("Token=\"SECRET_TOKEN_VALUE\""))
    }

    @Test("Genre Instant Mix uses MusicGenres endpoint without double-encoding spaces or ampersands")
    func genreInstantMixEndpoint() async throws {
        let session = try makeSession()
        let transport = InstantMixMockTransport { req in
            let response = HTTPURLResponse(url: req.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!
            return (Data(#"{"Items":[{"Id":"t1"}]}"#.utf8), response)
        }
        let client = JellyfinClient(transport: transport)

        let result = try await client.fetchInstantMix(
            session: session,
            seed: .genre(name: "Drum & Bass"),
            limit: 25
        )

        #expect(result.itemIDs == ["t1"])
        let url = try #require(transport.requests.first?.url)
        #expect(url.absoluteString.contains("/jellyfin/MusicGenres/Drum%20&%20Bass/InstantMix"))
        #expect(!url.absoluteString.contains("%2520"))
    }

    @Test("Unsafe Instant Mix identifiers are rejected before hitting transport")
    func unsafeSeedRejected() async throws {
        let session = try makeSession()
        let transport = InstantMixMockTransport { req in
            let response = HTTPURLResponse(url: req.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!
            return (Data(#"{"Items":[]}"#.utf8), response)
        }
        let client = JellyfinClient(transport: transport)

        await #expect(throws: JellyfinClientError.self) {
            _ = try await client.fetchInstantMix(session: session, seed: .item(id: "../Users", title: "Bad"))
        }
        await #expect(throws: JellyfinClientError.self) {
            _ = try await client.fetchInstantMix(session: session, seed: .genre(name: "Rock/Pop"))
        }
        #expect(transport.requests.isEmpty)
    }

    @Test("Instant Mix maps auth, not-found, server, decode, and cross-origin redirect errors")
    func errorMapping() async throws {
        let session = try makeSession()

        let unauthorizedClient = JellyfinClient(transport: InstantMixMockTransport { req in
            (Data(), HTTPURLResponse(url: req.url!, statusCode: 401, httpVersion: nil, headerFields: nil)!)
        })
        await #expect(throws: JellyfinClientError.sessionExpired) {
            _ = try await unauthorizedClient.fetchInstantMix(session: session, seed: .song(id: "t1", title: "One"))
        }

        let notFoundClient = JellyfinClient(transport: InstantMixMockTransport { req in
            (Data(), HTTPURLResponse(url: req.url!, statusCode: 404, httpVersion: nil, headerFields: nil)!)
        })
        await #expect(throws: JellyfinClientError.endpointNotFound) {
            _ = try await notFoundClient.fetchInstantMix(session: session, seed: .song(id: "t1", title: "One"))
        }

        let redirectClient = JellyfinClient(transport: InstantMixMockTransport { req in
            let resp = HTTPURLResponse(
                url: req.url!,
                statusCode: 302,
                httpVersion: nil,
                headerFields: ["Location": "https://evil.example.invalid/steal"]
            )!
            return (Data(), resp)
        })
        await #expect(throws: JellyfinClientError.crossOriginRedirectBlocked) {
            _ = try await redirectClient.fetchInstantMix(session: session, seed: .song(id: "t1", title: "One"))
        }

        let badJSONClient = JellyfinClient(transport: InstantMixMockTransport { req in
            (Data("not json".utf8), HTTPURLResponse(url: req.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!)
        })
        do {
            _ = try await badJSONClient.fetchInstantMix(session: session, seed: .song(id: "t1", title: "One"))
            Issue.record("Expected invalidResponse error")
        } catch let error as JellyfinClientError {
            if case .invalidResponse = error {
                // Expected.
            } else {
                Issue.record("Unexpected error: \(error)")
            }
        }
    }

    @Test("InstantMixResolver filters excluded and unknown items while preserving server order and deduplicating")
    func resolverEligibilityAndDeduplication() {
        let catalog = makeCatalog()
        let response = InstantMixResponse(
            seed: .song(id: "t1", title: "One"),
            itemIDs: ["t3", "unknown-id", "t2", "t1", "t3"]
        )
        // Exclude t2 (ignored track).
        let resolution = InstantMixResolver.resolve(
            response: response,
            songsByItemID: catalog.songsByItemID,
            eligibleSongIDs: ["jf:t1", "jf:t3"]
        )

        #expect(resolution.songs.map(\.id) == ["jf:t3", "jf:t1"])
        #expect(resolution.serverItemCount == 5)
        #expect(resolution.filteredOutCount == 2) // unknown-id and excluded t2
    }

    @Test("HomeInstantMixCoordinator discards superseded requests, account switches, and uses latest eligibility")
    @MainActor
    func staleRequestAndAccountSwitchHandling() async throws {
        let session = try makeSession()
        let catalog = makeCatalog()
        let initialGeneration = UUID()
        var currentGeneration = initialGeneration
        var currentEligible: Set<Song.ID> = ["jf:t1", "jf:t2", "jf:t3"]

        let gate = AsyncGate()
        let transport = InstantMixMockTransport { req in
            let path = req.url?.path ?? ""
            if path.contains("/Items/slow/") {
                await gate.wait()
                let resp = HTTPURLResponse(url: req.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!
                return (Data(#"{"Items":[{"Id":"t1"}]}"#.utf8), resp)
            }
            let resp = HTTPURLResponse(url: req.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!
            return (Data(#"{"Items":[{"Id":"t2"},{"Id":"t3"}]}"#.utf8), resp)
        }
        let client = JellyfinClient(transport: transport)
        let coordinator = HomeInstantMixCoordinator()

        // 1. Start slow request A, then supersede it with fast request B.
        let slowTask = Task { @MainActor in
            await coordinator.fetchMix(
                client: client,
                session: session,
                seed: .album(id: "slow", title: "Slow"),
                expectedGeneration: initialGeneration
            ) {
                .init(accountGeneration: currentGeneration, songsByItemID: catalog.songsByItemID, eligibleSongIDs: currentEligible)
            }
        }

        await gate.waitUntilEntered()

        // Exclude t2 before fastTask resolves to confirm latest eligibility is applied.
        currentEligible = ["jf:t1", "jf:t3"]
        let fastOutcome = await coordinator.fetchMix(
            client: client,
            session: session,
            seed: .album(id: "fast", title: "Fast"),
            expectedGeneration: initialGeneration
        ) {
            .init(accountGeneration: currentGeneration, songsByItemID: catalog.songsByItemID, eligibleSongIDs: currentEligible)
        }

        if case let .ready(resolution) = fastOutcome {
            #expect(resolution.songs.map(\.id) == ["jf:t3"])
        } else {
            Issue.record("Expected fast mix to succeed, got \(fastOutcome)")
        }

        // Now release slow request A; it must be discarded as stale.
        await gate.open()
        let slowOutcome = await slowTask.value
        #expect(slowOutcome == .stale)

        // 2. Account generation change mid-flight must discard the result as stale.
        let accountGate = AsyncGate()
        let accountTransport = InstantMixMockTransport { req in
            await accountGate.wait()
            let resp = HTTPURLResponse(url: req.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!
            return (Data(#"{"Items":[{"Id":"t1"}]}"#.utf8), resp)
        }
        let accountClient = JellyfinClient(transport: accountTransport)
        let switchTask = Task { @MainActor in
            await coordinator.fetchMix(
                client: accountClient,
                session: session,
                seed: .album(id: "acct", title: "Account"),
                expectedGeneration: initialGeneration
            ) {
                .init(accountGeneration: currentGeneration, songsByItemID: catalog.songsByItemID, eligibleSongIDs: currentEligible)
            }
        }

        await accountGate.waitUntilEntered()
        currentGeneration = UUID()
        await accountGate.open()
        let switchOutcome = await switchTask.value
        #expect(switchOutcome == .stale)

        // 3. All server tracks excluded yields .empty rather than playing disallowed tracks.
        let emptyClient = JellyfinClient(transport: InstantMixMockTransport { req in
            let resp = HTTPURLResponse(url: req.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!
            return (Data(#"{"Items":[{"Id":"t2"}]}"#.utf8), resp)
        })
        let emptyOutcome = await coordinator.fetchMix(
            client: emptyClient,
            session: session,
            seed: .song(id: "t1", title: "Filtered"),
            expectedGeneration: currentGeneration
        ) {
            .init(accountGeneration: currentGeneration, songsByItemID: catalog.songsByItemID, eligibleSongIDs: ["jf:t1"])
        }
        #expect(emptyOutcome == .empty(seed: .song(id: "t1", title: "Filtered"), serverItemCount: 1))
    }

    @Test("A cancelled transport failure is stale")
    @MainActor
    func cancelledFailure() async throws {
        let session = try makeSession()
        let generation = UUID()
        let gate = AsyncGate()
        let client = JellyfinClient(transport: InstantMixMockTransport { _ in
            await gate.wait()
            throw URLError(.notConnectedToInternet)
        })
        let coordinator = HomeInstantMixCoordinator()
        let task = Task {
            await coordinator.fetchMix(
                client: client, session: session, seed: .album(id: "album", title: "Album"),
                expectedGeneration: generation
            ) {
                .init(accountGeneration: generation, songsByItemID: [:], eligibleSongIDs: [])
            }
        }

        await gate.waitUntilEntered()
        task.cancel()
        await gate.open()
        #expect(await task.value == .stale)
    }

}

private actor AsyncGate {
    private var isOpen = false
    private var entered = false
    private var entryWaiters: [CheckedContinuation<Void, Never>] = []
    private var waiters: [CheckedContinuation<Void, Never>] = []

    func waitUntilEntered() async {
        guard !entered else { return }
        await withCheckedContinuation { entryWaiters.append($0) }
    }

    func wait() async {
        entered = true
        for waiter in entryWaiters { waiter.resume() }
        entryWaiters.removeAll()
        guard !isOpen else { return }
        await withCheckedContinuation { continuation in
            waiters.append(continuation)
        }
    }

    func open() {
        isOpen = true
        let pending = waiters
        waiters.removeAll()
        for waiter in pending {
            waiter.resume()
        }
    }
}
