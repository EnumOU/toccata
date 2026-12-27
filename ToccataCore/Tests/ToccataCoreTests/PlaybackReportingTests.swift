import Foundation
import os
import Testing
@testable import ToccataCore

// MARK: - Test Doubles

private final class MutableClock: @unchecked Sendable {
    private let lock = OSAllocatedUnfairLock(initialState: Date(timeIntervalSince1970: 1_700_000_000))

    var now: Date {
        lock.withLock { $0 }
    }

    func advance(by seconds: TimeInterval) {
        lock.withLock { $0 = $0.addingTimeInterval(seconds) }
    }
}

private final class SequencedIDGenerator: @unchecked Sendable {
    private let lock = OSAllocatedUnfairLock(initialState: 0)
    private let prefix: String

    init(prefix: String = "play-session") {
        self.prefix = prefix
    }

    func next() -> String {
        lock.withLock { count in
            count += 1
            return "\(prefix)-\(count)"
        }
    }
}

private struct RecordedHTTPRequest: Sendable {
    let method: String
    let url: URL
    let path: String
    let queryItems: [URLQueryItem]
    let authorizationHeader: String?
    let body: Data?

    func decodeJSON<T: Decodable>(_ type: T.Type) throws -> T {
        let data = try #require(body)
        return try JSONDecoder().decode(type, from: data)
    }
}

private final class RecordingReportingTransport: HTTPTransport, @unchecked Sendable {
    typealias Handler = @Sendable (URLRequest) async throws -> (Data, HTTPURLResponse)

    private struct State: Sendable {
        var requests: [RecordedHTTPRequest] = []
        var handler: Handler
    }

    private let state: OSAllocatedUnfairLock<State>

    init(handler: @escaping Handler = { request in
        let url = request.url ?? URL(string: "https://media.example.test")!
        let response = HTTPURLResponse(url: url, statusCode: 204, httpVersion: nil, headerFields: nil)!
        return (Data(), response)
    }) {
        self.state = OSAllocatedUnfairLock(initialState: State(handler: handler))
    }

    var requests: [RecordedHTTPRequest] {
        state.withLock { $0.requests }
    }

    func setHandler(_ handler: @escaping Handler) {
        state.withLock { $0.handler = handler }
    }

    func data(for request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        let url = try #require(request.url)
        let components = URLComponents(url: url, resolvingAgainstBaseURL: false)
        let recorded = RecordedHTTPRequest(
            method: request.httpMethod ?? "GET",
            url: url,
            path: url.path,
            queryItems: components?.queryItems ?? [],
            authorizationHeader: request.value(forHTTPHeaderField: "Authorization"),
            body: request.httpBody
        )
        let handler = state.withLock { state -> Handler in
            state.requests.append(recorded)
            return state.handler
        }
        return try await handler(request)
    }

    func stream(for request: URLRequest) async throws -> HTTPResponseChunkStream {
        let url = request.url ?? URL(string: "https://media.example.test")!
        let response = HTTPURLResponse(url: url, statusCode: 404, httpVersion: nil, headerFields: nil)!
        return HTTPResponseChunkStream(response: response, chunks: AsyncThrowingStream { $0.finish() })
    }
}

private func makeTestSession(
    rawURL: String = "https://media.example.test:8443/music/jellyfin",
    serverID: String = "srv-11111111111111111111111111111111",
    userID: String = "usr-aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa",
    token: String = "secret-access-token-999"
) throws -> JellyfinSession {
    let address = try JellyfinServerAddress(rawString: rawURL)
    return JellyfinSession(
        serverAddress: address,
        serverID: serverID,
        serverName: "Home Jellyfin",
        serverVersion: "10.10.3",
        userID: userID,
        userName: "Listener",
        accessToken: token,
        deviceID: "dev-unit-test",
        deviceName: "Test Mac"
    )
}

private func makeReportingItem(
    entryID: UUID = UUID(),
    itemID: String = "track-001",
    mediaSourceID: String? = "source-001",
    duration: Double = 200,
    playMethod: JellyfinPlayMethod = .directStream
) -> PlaybackReportingItem {
    PlaybackReportingItem(
        queueEntryID: entryID,
        itemID: itemID,
        mediaSourceID: mediaSourceID,
        durationSeconds: duration,
        playMethod: playMethod
    )
}

// MARK: - Playback Reporting & Interruption Tests

@Suite("Playback Reporting, 50% Threshold & Audio Interruptions")
struct PlaybackReportingTests {

    @Test("An in-play favorite survives progress and stop without duplicating playback reports",
          arguments: [false, true], [false, true])
    func protectFavoriteDuringPlayback(favorite: Bool, staleServer: Bool) async throws {
        let session = try makeTestSession()
        let alternate = try makeTestSession(rawURL: "https://alternate.example.test/sub")
        let stored = OSAllocatedUnfairLock(initialState: !favorite)
        let transport = RecordingReportingTransport { request in
            let url = try #require(request.url)
            let data = stored.withLock { value -> Data in
                if url.path.contains("/FavoriteItems/") {
                    value = request.httpMethod == "POST"
                } else if url.path.hasSuffix("/UserData") {
                    return Data("{\"IsFavorite\":\(value)}".utf8)
                } else if staleServer, url.path.hasSuffix("/Progress") || url.path.hasSuffix("/Stopped") {
                    // Reproduce Jellyfin #14981. Every playback save reuses the start value.
                    value = !favorite
                }
                return Data()
            }
            return (data, HTTPURLResponse(url: url, statusCode: data.isEmpty ? 204 : 200,
                                          httpVersion: nil, headerFields: nil)!)
        }
        let client = JellyfinClient(transport: transport)
        let coordinator = PlaybackReportingCoordinator(client: client)
        let item = makeReportingItem(duration: 40)
        let start = Date()
        await coordinator.updateSession(session)
        await coordinator.handleSnapshot(item: item, state: .playing, position: 0, observedAt: start)
        await coordinator.handleSnapshot(item: item, state: .playing, position: 20,
                                         observedAt: start.addingTimeInterval(20))
        await coordinator.flush()
        #expect(transport.requests.count == 2)
        let result = try await client.setFavorite(session: session, itemID: item.itemID, isFavorite: favorite)
        #expect(result == favorite)
        await coordinator.updateSession(alternate)
        await coordinator.handleSnapshot(item: item, state: .paused, position: 21,
                                         observedAt: start.addingTimeInterval(21))
        await coordinator.flush()
        #expect(stored.withLock { $0 } == favorite)
        await coordinator.handleStop(position: 21)
        await coordinator.flush()
        #expect(stored.withLock { $0 } == favorite)

        let requests = transport.requests
        let reports = requests.filter { $0.path.contains("/Sessions/") }
        #expect(reports.map(\.url.lastPathComponent) == ["Playing", "Progress", "Progress", "Stopped"])
        #expect(requests.filter { $0.path.contains("/FavoriteItems/") }.count == (staleServer ? 3 : 1))
        let reads = requests.filter { $0.method == "GET" }
        #expect(reads.count == 4)
        #expect(reads.allSatisfy {
            $0.url.host == "alternate.example.test" && $0.path == "/sub/UserItems/track-001/UserData" &&
            $0.queryItems == [URLQueryItem(name: "userId", value: session.userID)] &&
            $0.authorizationHeader?.contains(session.accessToken) == true
        })
    }

    @Test("A missing read or another client's edit never triggers a blind favorite rewrite",
          arguments: [false, true])
    func favoriteReadGuard(unavailable: Bool) async throws {
        let transport = RecordingReportingTransport { request in
            let url = try #require(request.url)
            if request.httpMethod == "GET" {
                if unavailable { throw URLError(.notConnectedToInternet) }
                return (Data(#"{"IsFavorite":false}"#.utf8),
                        HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil)!)
            }
            return (Data(), HTTPURLResponse(url: url, statusCode: 204, httpVersion: nil, headerFields: nil)!)
        }
        let client = JellyfinClient(transport: transport)
        let session = try makeTestSession()
        let other = try makeTestSession(userID: "different")
        let start = JellyfinPlaybackStartPayload(itemID: "song", playSessionID: "one", positionTicks: 1)
        let stop = JellyfinPlaybackStopPayload(itemID: "song", playSessionID: "one", positionTicks: 2)
        try await client.reportPlaybackStart(session: session, payload: start)
        _ = try await client.setFavorite(session: session, itemID: "song", isFavorite: true)
        try await client.reportPlaybackStopped(session: other, payload: stop)
        #expect(transport.requests.count == 3)
        try await client.reportPlaybackStopped(session: session, payload: stop)
        try await client.reportPlaybackStart(session: session, payload: start)
        try await client.reportPlaybackStopped(session: session, payload: stop)
        #expect(transport.requests.map(\.url.lastPathComponent) == [
            "Playing", "song", "Stopped", "UserData", "Stopped", "Playing", "Stopped"
        ])
    }

    @Test("An unconfirmed favorite must never be replayed")
    func unconfirmedFavorite() async throws {
        let transport = RecordingReportingTransport { request in
            let url = try #require(request.url)
            let data = url.path.contains("/FavoriteItems/") ? Data(#"{"IsFavorite":false}"#.utf8) : Data()
            return (data, HTTPURLResponse(url: url, statusCode: data.isEmpty ? 204 : 200,
                                          httpVersion: nil, headerFields: nil)!)
        }
        let client = JellyfinClient(transport: transport)
        let session = try makeTestSession()
        try await client.reportPlaybackStart(
            session: session, payload: .init(itemID: "song", playSessionID: "one", positionTicks: 1)
        )
        let confirmed = try await client.setFavorite(session: session, itemID: "song", isFavorite: true)
        #expect(!confirmed)
        try await client.reportPlaybackStopped(
            session: session, payload: .init(itemID: "song", playSessionID: "one", positionTicks: 2)
        )
        #expect(transport.requests.map(\.url.lastPathComponent) == ["Playing", "song", "Stopped"])
    }

    @Test("A new favorite edit wins over a repair already in flight", .timeLimit(.minutes(1)))
    func favoriteDuringStop() async throws {
        let stopped = AsyncStream<Void>.makeStream()
        let resume = AsyncStream<Void>.makeStream()
        defer { stopped.continuation.finish(); resume.continuation.finish() }
        let stored = OSAllocatedUnfairLock(initialState: false)
        let transport = RecordingReportingTransport { request in
            let url = try #require(request.url)
            var data = Data()
            if url.path.hasSuffix("/Stopped") {
                stored.withLock { $0 = false }
                stopped.continuation.finish()
                for await _ in resume.stream {}
            } else if url.path.hasSuffix("/UserData") {
                data = Data("{\"IsFavorite\":\(stored.withLock { $0 })}".utf8)
            } else if url.path.hasSuffix("/FavoriteItems/song") {
                stored.withLock { $0 = request.httpMethod == "POST" }
            }
            return (data, HTTPURLResponse(url: url, statusCode: data.isEmpty ? 204 : 200,
                                          httpVersion: nil, headerFields: nil)!)
        }
        let client = JellyfinClient(transport: transport)
        let session = try makeTestSession()
        try await client.reportPlaybackStart(
            session: session, payload: .init(itemID: "song", playSessionID: "one", positionTicks: 1)
        )
        _ = try await client.setFavorite(session: session, itemID: "song", isFavorite: true)
        async let stop: Void = client.reportPlaybackStopped(
            session: session, payload: .init(itemID: "song", playSessionID: "one", positionTicks: 2)
        )
        for await _ in stopped.stream {}
        async let edit = client.setFavorite(session: session, itemID: "song", isFavorite: false)
        // Another item can still change while the report owns the first song.
        _ = try await client.setFavorite(session: session, itemID: "another", isFavorite: true)
        resume.continuation.finish()
        try await stop
        let confirmed = try await edit
        #expect(!confirmed)
        #expect(!stored.withLock { $0 })
        let writes = transport.requests.filter { $0.path.hasSuffix("/FavoriteItems/song") }
        #expect(writes.map(\.method) == ["POST", "POST", "DELETE"])
    }

    // MARK: - Jellyfin Client Endpoints & Security

    @Test("Jellyfin reporting endpoints preserve base path, sanitize headers/errors, and never contact Last.fm")
    func clientEndpointsAndSecurity() async throws {
        let transport = RecordingReportingTransport()
        let client = JellyfinClient(transport: transport, clientName: "Toccata", clientVersion: "1.0.0")
        let session = try makeTestSession(
            rawURL: "https://private-box.example.test:8443/sub/jf",
            token: "SUPER_SECRET_TOKEN_ABC"
        )

        let start = JellyfinPlaybackStartPayload(
            itemID: "trk-42",
            mediaSourceID: "src-42",
            playSessionID: "ps-1",
            positionTicks: JellyfinTicks.fromSeconds(-12.5), // clamped to 0
            isPaused: false,
            isMuted: false,
            volumeLevel: 75,
            canSeek: true,
            playMethod: .directStream,
            repeatMode: .repeatNone,
            playbackOrder: .default
        )
        #expect(start.positionTicks == 0)

        try await client.reportPlaybackStart(session: session, payload: start)
        try await client.reportPlaybackProgress(
            session: session,
            payload: JellyfinPlaybackProgressPayload(
                itemID: "trk-42",
                mediaSourceID: "src-42",
                playSessionID: "ps-1",
                positionTicks: JellyfinTicks.fromSeconds(42.5),
                isPaused: false,
                volumeLevel: 75,
                playMethod: .directStream,
                eventName: .timeUpdate
            )
        )
        try await client.reportPlaybackStopped(
            session: session,
            payload: JellyfinPlaybackStopPayload(
                itemID: "trk-42",
                mediaSourceID: "src-42",
                playSessionID: "ps-1",
                positionTicks: JellyfinTicks.fromSeconds(120),
                failed: false
            )
        )

        let reqs = transport.requests
        #expect(reqs.count == 3)
        #expect(reqs.map(\.method) == ["POST", "POST", "POST"])
        #expect(reqs.map(\.path) == [
            "/sub/jf/Sessions/Playing",
            "/sub/jf/Sessions/Playing/Progress",
            "/sub/jf/Sessions/Playing/Stopped"
        ])

        // Every request stays on the Jellyfin host, carries credentials only in Authorization header,
        // and never puts tokens in query params or contacts Last.fm.
        for req in reqs {
            #expect(req.url.host == "private-box.example.test")
            #expect(!req.url.absoluteString.lowercased().contains("last.fm"))
            #expect(!req.url.absoluteString.contains("SUPER_SECRET_TOKEN_ABC"))
            let auth = try #require(req.authorizationHeader)
            #expect(auth.hasPrefix("MediaBrowser "))
            #expect(auth.contains("Token=\"SUPER_SECRET_TOKEN_ABC\""))
        }

        // Cross-origin redirect is blocked with a sanitized error containing no host or token.
        transport.setHandler { req in
            let url = try #require(req.url)
            let redirect = HTTPURLResponse(
                url: url,
                statusCode: 302,
                httpVersion: nil,
                headerFields: ["Location": "https://evil.example.net/steal"]
            )!
            return (Data(), redirect)
        }
        do {
            try await client.reportPlaybackStart(session: session, payload: start)
            Issue.record("Expected crossOriginRedirectBlocked")
        } catch let error as PlaybackReportingError {
            #expect(error == .crossOriginRedirectBlocked)
            let desc = error.localizedDescription
            #expect(!desc.contains("private-box.example.test"))
            #expect(!desc.contains("evil.example.net"))
            #expect(!desc.contains("SUPER_SECRET_TOKEN_ABC"))
        }

        // Invalid path-traversal item ID is rejected locally without hitting transport.
        let countBefore = transport.requests.count
        await #expect(throws: PlaybackReportingError.invalidItemID) {
            try await client.reportPlaybackStopped(session: session, payload: JellyfinPlaybackStopPayload(
                itemID: "../other/item", mediaSourceID: nil, playSessionID: "p", positionTicks: 1, failed: false
            ))
        }
        #expect(transport.requests.count == countBefore)
    }

    // MARK: - Below vs At 50% Threshold

    @Test("Stopping just before halfway makes no history-changing requests")
    func stopBelowPlayedThreshold() async throws {
        let transport = RecordingReportingTransport()
        let client = JellyfinClient(transport: transport)
        let clock = MutableClock()
        let ids = SequencedIDGenerator()
        let coordinator = PlaybackReportingCoordinator(
            client: client,
            configuration: PlaybackReportingConfiguration(playedThresholdFraction: 0.5, progressIntervalSeconds: 10),
            clock: { clock.now },
            playSessionIDGenerator: { ids.next() }
        )

        let session = try makeTestSession()
        await coordinator.updateSession(session)

        let item = makeReportingItem(itemID: "trk-below", duration: 200)
        await coordinator.handleSnapshot(item: item, state: .playing, position: 0, duration: 200)

        for sec in stride(from: 10.0, through: 90.0, by: 10.0) {
            clock.advance(by: 10)
            await coordinator.handleSnapshot(item: item, state: .playing, position: sec, duration: 200)
            await coordinator.flush()
        }
        clock.advance(by: 9.9)
        await coordinator.handleSnapshot(item: item, state: .paused, position: 99.9)
        await coordinator.handleReconnect()
        await coordinator.handleSnapshot(item: item, state: .playing, position: 99.9)
        await coordinator.handleStop(reason: .skipped, position: 99.9)
        await coordinator.handleStop(reason: .stopped, position: 99.9)
        await coordinator.flush()
        #expect(transport.requests.isEmpty)
    }

    @Test("Reaching 50% listened marks played once and avoids duplicate marks on resume or stop")
    func reachPlayedThresholdAtFiftyPercent() async throws {
        let transport = RecordingReportingTransport()
        let client = JellyfinClient(transport: transport)
        let clock = MutableClock()
        let ids = SequencedIDGenerator()
        let coordinator = PlaybackReportingCoordinator(
            client: client,
            configuration: PlaybackReportingConfiguration(playedThresholdFraction: 0.5, progressIntervalSeconds: 10),
            clock: { clock.now },
            playSessionIDGenerator: { ids.next() }
        )

        let session = try makeTestSession()
        await coordinator.updateSession(session)

        let item = makeReportingItem(itemID: "trk-at-50", duration: 200)
        await coordinator.handleSnapshot(item: item, state: .playing, position: 0, duration: 200)

        for sec in stride(from: 10.0, through: 100.0, by: 10.0) {
            clock.advance(by: 10)
            await coordinator.handleSnapshot(item: item, state: .playing, position: sec, duration: 200)
        }
        await coordinator.flush()

        let statusAt50 = await coordinator.status()
        #expect(statusAt50.hasReachedPlayedThreshold == true)
        #expect(statusAt50.hasMarkedPlayed == true)
        #expect(abs(statusAt50.listenedSeconds - 100.0) < 0.001)

        // Pause, wait, resume, play past 120s, then finish — must never duplicate Playing.
        clock.advance(by: 5)
        await coordinator.handleSnapshot(item: item, state: .paused, position: 105, duration: 200)
        clock.advance(by: 30)
        await coordinator.handleSnapshot(item: item, state: .playing, position: 105, duration: 200)
        clock.advance(by: 15)
        await coordinator.handleSnapshot(item: item, state: .playing, position: 120, duration: 200)
        await coordinator.handleStop(reason: .skipped, position: 120)
        await coordinator.flush()

        let reqs = transport.requests
        #expect(reqs.filter { $0.path.hasSuffix("/Sessions/Playing") }.count == 1)
        let start = try #require(reqs.first).decodeJSON(JellyfinPlaybackStartPayload.self)
        #expect(start.positionTicks == JellyfinTicks.fromSeconds(100))
        #expect(start.itemID == item.itemID)
        #expect(reqs.allSatisfy { $0.path.contains("/Sessions/Playing") })
        let events = try reqs.filter { $0.path.hasSuffix("/Progress") }
            .map { try $0.decodeJSON(JellyfinPlaybackProgressPayload.self).eventName }
        #expect(events == [.timeUpdate, .pause, .unpause, .timeUpdate])

        let stops = reqs.filter { $0.path.hasSuffix("/Sessions/Playing/Stopped") }
        #expect(stops.count == 1)
        let stopPayload = try stops[0].decodeJSON(JellyfinPlaybackStopPayload.self)
        #expect(stopPayload.playSessionID == "play-session-1")
        #expect(stopPayload.positionTicks == JellyfinTicks.fromSeconds(120))
        #expect(stopPayload.failed == false)
    }

    // MARK: - Seek vs Listened Time

    @Test("Forward seeking past 50% does not satisfy threshold; backward seeking accumulates genuine listened time")
    func seekVsListenedTime() async throws {
        let transport = RecordingReportingTransport()
        let client = JellyfinClient(transport: transport)
        let clock = MutableClock()
        let ids = SequencedIDGenerator()
        let coordinator = PlaybackReportingCoordinator(
            client: client,
            configuration: PlaybackReportingConfiguration(playedThresholdFraction: 0.5, progressIntervalSeconds: 10),
            clock: { clock.now },
            playSessionIDGenerator: { ids.next() }
        )
        let session = try makeTestSession()
        await coordinator.updateSession(session)

        // Case A: Play 10s, seek forward to 170s (85%), play 15s -> 185s (only 25s listened = 12.5% < 50%).
        let itemA = makeReportingItem(itemID: "trk-seek-fwd", duration: 200)
        await coordinator.handleSnapshot(item: itemA, state: .playing, position: 0, duration: 200)
        clock.advance(by: 10)
        await coordinator.handleSnapshot(item: itemA, state: .playing, position: 10, duration: 200)
        await coordinator.handleManualSeek(to: 170, queueEntryID: itemA.queueEntryID)
        clock.advance(by: 15)
        await coordinator.handleSnapshot(item: itemA, state: .playing, position: 185, duration: 200)
        clock.advance(by: 15)
        await coordinator.handleTrackFinished(queueEntryID: itemA.queueEntryID, finalDuration: 200)
        await coordinator.flush()

        // Total listened = 10 + 15 + 15 = 40s (20% < 50%) even though track finished at 200s!
        #expect(transport.requests.isEmpty)

        // Case B: Unannounced forward jump snapshot (without explicit handleManualSeek) is also excluded from listened time.
        let itemJump = makeReportingItem(itemID: "trk-jump-fwd", duration: 200)
        await coordinator.handleSnapshot(item: itemJump, state: .playing, position: 0, duration: 200)
        clock.advance(by: 10)
        await coordinator.handleSnapshot(item: itemJump, state: .playing, position: 10, duration: 200)
        clock.advance(by: 0.25)
        await coordinator.handleSnapshot(item: itemJump, state: .playing, position: 185, duration: 200)
        clock.advance(by: 15)
        await coordinator.handleTrackFinished(queueEntryID: itemJump.queueEntryID, finalDuration: 200)
        await coordinator.flush()
        #expect(transport.requests.isEmpty)

        // Case C: Play 0 -> 60s, seek backward to 10s, play 10 -> 50s (total listened = 100s = 50%).
        let itemB = makeReportingItem(itemID: "trk-seek-back", duration: 200)
        await coordinator.handleSnapshot(item: itemB, state: .playing, position: 0, duration: 200)
        for sec in stride(from: 10.0, through: 60.0, by: 10.0) {
            clock.advance(by: 10)
            await coordinator.handleSnapshot(item: itemB, state: .playing, position: sec, duration: 200)
        }
        await coordinator.handleManualSeek(to: 10, queueEntryID: itemB.queueEntryID)
        for sec in stride(from: 20.0, through: 50.0, by: 10.0) {
            clock.advance(by: 10)
            await coordinator.handleSnapshot(item: itemB, state: .playing, position: sec, duration: 200)
        }
        await coordinator.flush()

        let statusB = await coordinator.status()
        #expect(statusB.hasReachedPlayedThreshold == true)
        #expect(statusB.hasMarkedPlayed == true)
        #expect(abs(statusB.listenedSeconds - 100.0) < 0.001)
        let start = try #require(transport.requests.first).decodeJSON(JellyfinPlaybackStartPayload.self)
        #expect(start.itemID == itemB.itemID)
        #expect(start.positionTicks == JellyfinTicks.fromSeconds(50))
    }

    // MARK: - Interruption, Route Changes & Single Session Preservation

    @Test("Interruption pause and resume keep one PlaySessionId and exclude paused time from listened duration")
    func interruptionKeepsSingleSessionAndExcludesPausedTime() async throws {
        let transport = RecordingReportingTransport()
        let client = JellyfinClient(transport: transport)
        let clock = MutableClock()
        let ids = SequencedIDGenerator()
        let coordinator = PlaybackReportingCoordinator(
            client: client,
            configuration: PlaybackReportingConfiguration(playedThresholdFraction: 0.5, progressIntervalSeconds: 10),
            clock: { clock.now },
            playSessionIDGenerator: { ids.next() }
        )
        let session = try makeTestSession()
        await coordinator.updateSession(session)

        let item = makeReportingItem(itemID: "trk-call", duration: 200)
        await coordinator.handleSnapshot(item: item, state: .playing, position: 0, duration: 200)
        clock.advance(by: 30)
        await coordinator.handleSnapshot(item: item, state: .playing, position: 30, duration: 200)

        // Incoming phone call pauses playback for 120 seconds.
        await coordinator.handleSnapshot(item: item, state: .paused, position: 30, duration: 200)
        clock.advance(by: 120)
        // Call ends -> resumes playback.
        await coordinator.handleSnapshot(item: item, state: .playing, position: 30, duration: 200)
        await coordinator.flush()

        let midStatus = await coordinator.status()
        #expect(midStatus.playSessionID == "play-session-1")
        #expect(abs(midStatus.listenedSeconds - 30.0) < 0.001)
        #expect(midStatus.hasReachedPlayedThreshold == false)

        #expect(transport.requests.isEmpty)

        // Listen remaining 70 seconds to reach 100s (50%).
        for sec in stride(from: 40.0, through: 100.0, by: 10.0) {
            clock.advance(by: 10)
            await coordinator.handleSnapshot(item: item, state: .playing, position: sec, duration: 200)
        }
        await coordinator.flush()

        await coordinator.handleSnapshot(item: item, state: .paused, position: 100)
        clock.advance(by: 40)
        await coordinator.handleSnapshot(item: item, state: .playing, position: 100)
        await coordinator.flush()
        let starts = transport.requests.filter { $0.path.hasSuffix("/Sessions/Playing") }
        #expect(starts.count == 1)

        let progressPayloads = try transport.requests
            .filter { $0.path.hasSuffix("/Sessions/Playing/Progress") }
            .map { try $0.decodeJSON(JellyfinPlaybackProgressPayload.self) }
        #expect(progressPayloads.allSatisfy { $0.playSessionID == "play-session-1" })
        #expect(progressPayloads.contains { $0.eventName == .pause && $0.isPaused })
        #expect(progressPayloads.contains { $0.eventName == .unpause && !$0.isPaused })
        #expect(await coordinator.status().listenedSeconds == 100)
    }

    @Test("AudioInterruptionState resumes only when appropriate across calls, nested interruptions, routes, and user overrides")
    func audioInterruptionPolicyRules() {
        var policy = AudioInterruptionState()

        // 1. Live interruption while playing pauses and resumes on shouldResume == true.
        #expect(policy.handleInterruptionBegan(isCurrentlyPlaying: true) == .pausePlayback(reason: .interruption))
        #expect(policy.handleInterruptionEnded(systemSuggestsResume: true, isCurrentlyPlaying: false) == .resumePlayback)

        // 2. Interruption while already paused never auto-resumes.
        #expect(policy.handleInterruptionBegan(isCurrentlyPlaying: false) == .none)
        #expect(policy.handleInterruptionEnded(systemSuggestsResume: true, isCurrentlyPlaying: false) == .none)

        // 3. Interruption ending with shouldResume == false clears intent and does not leak to later events.
        #expect(policy.handleInterruptionBegan(isCurrentlyPlaying: true) == .pausePlayback(reason: .interruption))
        #expect(policy.handleInterruptionEnded(systemSuggestsResume: false, isCurrentlyPlaying: false) == .none)
        #expect(policy.handleInterruptionEnded(systemSuggestsResume: true, isCurrentlyPlaying: false) == .none)

        // 4. Nested interruptions (e.g., Siri then phone call) preserve resume eligibility.
        #expect(policy.handleInterruptionBegan(isCurrentlyPlaying: true) == .pausePlayback(reason: .interruption))
        #expect(policy.handleInterruptionBegan(isCurrentlyPlaying: false) == .none)
        #expect(policy.handleInterruptionEnded(systemSuggestsResume: true, isCurrentlyPlaying: false) == .resumePlayback)

        // 5. Explicit user action during interruption suppresses automatic resume.
        #expect(policy.handleInterruptionBegan(isCurrentlyPlaying: true) == .pausePlayback(reason: .interruption))
        policy.noteUserPlaybackInteraction()
        #expect(policy.handleInterruptionEnded(systemSuggestsResume: true, isCurrentlyPlaying: false) == .none)

        // 6. System suspension notification is ignored.
        #expect(policy.handleInterruptionBegan(isCurrentlyPlaying: true, wasAppSuspended: true) == .none)
        #expect(policy.isInterrupted == false)

        // 7. Connecting Bluetooth or AirPlay continues playback seamlessly; disconnecting pauses.
        let airPlayConnected = AudioRouteChangeEvent(routeName: "Living Room", routeKind: .airPlay, oldDeviceUnavailable: false)
        #expect(policy.handleRouteChange(airPlayConnected, isCurrentlyPlaying: true) == .none)

        let bluetoothDisconnected = AudioRouteChangeEvent(
            routeName: "iPhone",
            routeKind: .builtInSpeaker,
            oldDeviceUnavailable: true,
            previousRouteKind: .bluetooth
        )
        #expect(policy.handleRouteChange(bluetoothDisconnected, isCurrentlyPlaying: true) == .pausePlayback(reason: .routeUnavailable))

        // 8. Output disconnect DURING a phone call blocks automatic resume over speaker when call ends.
        #expect(policy.handleInterruptionBegan(isCurrentlyPlaying: true) == .pausePlayback(reason: .interruption))
        #expect(policy.handleRouteChange(bluetoothDisconnected, isCurrentlyPlaying: false) == .none)
        #expect(policy.handleInterruptionEnded(systemSuggestsResume: true, isCurrentlyPlaying: false) == .none)

        // 9. Media services lost & reset preserve autoplay intent without double sessions.
        #expect(policy.handleMediaServicesLost(isCurrentlyPlaying: true) == .pausePlayback(reason: .mediaServicesLost))
        #expect(policy.handleMediaServicesReset(isCurrentlyPlaying: false) == .reloadAfterMediaServicesReset(autoplay: true))
        #expect(policy.handleMediaServicesReset(isCurrentlyPlaying: false) == .reloadAfterMediaServicesReset(autoplay: false))

        // A media-services reset must not start audio over a call or a disconnected route.
        _ = policy.handleInterruptionBegan(isCurrentlyPlaying: true)
        _ = policy.handleMediaServicesLost(isCurrentlyPlaying: false)
        #expect(policy.handleMediaServicesReset(isCurrentlyPlaying: false) == .reloadAfterMediaServicesReset(autoplay: false))
        _ = policy.handleMediaServicesLost(isCurrentlyPlaying: true)
        _ = policy.handleRouteChange(bluetoothDisconnected, isCurrentlyPlaying: false)
        #expect(policy.handleMediaServicesReset(isCurrentlyPlaying: false) == .reloadAfterMediaServicesReset(autoplay: false))
    }

    @Test("Manual playback after a missing interruption end allows the next call to resume")
    func manualPlaybackAfterUnendedInterruption() {
        var policy = AudioInterruptionState()
        #expect(policy.handleInterruptionBegan(isCurrentlyPlaying: true) == .pausePlayback(reason: .interruption))

        // The user presses Play before the system sends an end notification.
        policy.noteUserPlaybackInteraction(startsPlayback: true)
        #expect(!policy.isInterrupted)
        #expect(policy.handleInterruptionBegan(isCurrentlyPlaying: true) == .pausePlayback(reason: .interruption))
        #expect(policy.handleInterruptionEnded(systemSuggestsResume: true, isCurrentlyPlaying: false) == .resumePlayback)
    }

    @Test("Repeated interruption notifications preserve a user's decision and a reset cannot resume an active interruption")
    func repeatedInterruptionDoesNotRestoreResumeIntent() {
        var policy = AudioInterruptionState()
        _ = policy.handleInterruptionBegan(isCurrentlyPlaying: true)
        policy.noteUserPlaybackInteraction()
        #expect(policy.handleInterruptionBegan(isCurrentlyPlaying: true) == .pausePlayback(reason: .interruption))
        #expect(policy.handleInterruptionEnded(systemSuggestsResume: true, isCurrentlyPlaying: false) == .none)

        _ = policy.handleInterruptionBegan(isCurrentlyPlaying: true)
        let disconnect = AudioRouteChangeEvent(routeName: "Speaker", routeKind: .builtInSpeaker, oldDeviceUnavailable: true)
        #expect(policy.handleRouteChange(disconnect, isCurrentlyPlaying: true) == .pausePlayback(reason: .routeUnavailable))
        #expect(policy.handleMediaServicesReset(isCurrentlyPlaying: true) == .reloadAfterMediaServicesReset(autoplay: false))
    }

    // MARK: - Reconnect, Address Switch & Quality Rebind

    @Test("Reconnect, verified alternate address switch, and quality rebind keep one session without duplicate start")
    func reconnectAddressSwitchAndRebind() async throws {
        let transport = RecordingReportingTransport()
        let client = JellyfinClient(transport: transport)
        let clock = MutableClock()
        let ids = SequencedIDGenerator()
        let coordinator = PlaybackReportingCoordinator(
            client: client,
            configuration: PlaybackReportingConfiguration(playedThresholdFraction: 0.5, progressIntervalSeconds: 10),
            clock: { clock.now },
            playSessionIDGenerator: { ids.next() }
        )

        let lanSession = try makeTestSession(rawURL: "https://lan.example.test/jf")
        let wanSession = try makeTestSession(rawURL: "https://wan.example.test/jf") // same serverID + userID
        await coordinator.updateSession(lanSession)

        let entryID = UUID()
        let directItem = makeReportingItem(entryID: entryID, itemID: "trk-rebind", duration: 40, playMethod: .directStream)
        await coordinator.handleSnapshot(item: directItem, state: .playing, position: 0, duration: 40)
        clock.advance(by: 20)
        await coordinator.handleSnapshot(item: directItem, state: .playing, position: 20, duration: 40)
        await coordinator.flush()

        // Simulate temporary network drop during progress.
        transport.setHandler { _ in throw URLError(.notConnectedToInternet) }
        clock.advance(by: 10)
        await coordinator.handleSnapshot(item: directItem, state: .playing, position: 30, duration: 40)
        await coordinator.flush()
        let errStatus = await coordinator.status()
        #expect(errStatus.lastError == .networkUnavailable)

        // Switch to verified WAN address and rebind to transcoded stream on the same queue entry.
        transport.setHandler { req in
            let url = try #require(req.url)
            return (Data(), HTTPURLResponse(url: url, statusCode: 204, httpVersion: nil, headerFields: nil)!)
        }
        await coordinator.updateSession(wanSession)
        await coordinator.handleRebind(queueEntryID: entryID, playMethod: .transcode)
        let transcodedItem = makeReportingItem(entryID: entryID, itemID: "trk-rebind", duration: 40, playMethod: .transcode)
        await coordinator.handleSnapshot(item: transcodedItem, state: .idle, position: 30, duration: 40)
        await coordinator.handleSnapshot(item: transcodedItem, state: .loading, position: 30, duration: 40)
        clock.advance(by: 5)
        await coordinator.handleSnapshot(item: transcodedItem, state: .playing, position: 30, duration: 40)
        await coordinator.flush()

        let starts = transport.requests.filter { $0.path.hasSuffix("/Sessions/Playing") }
        #expect(starts.count == 1)
        #expect(starts[0].url.host == "lan.example.test")

        let wanProgress = transport.requests.filter {
            $0.url.host == "wan.example.test" && $0.path.hasSuffix("/Sessions/Playing/Progress")
        }
        #expect(wanProgress.count == 1)
        let progressBody = try wanProgress[0].decodeJSON(JellyfinPlaybackProgressPayload.self)
        #expect(progressBody.playSessionID == "play-session-1")
        #expect(progressBody.playMethod == .transcode)
        #expect(progressBody.positionTicks == JellyfinTicks.fromSeconds(30))
    }

    @Test("A disconnected start can retry once connected, an uncertain response cannot duplicate a play")
    func offlineStartAndLostResponse() async throws {
        for failure in [URLError.Code.notConnectedToInternet, .timedOut, .networkConnectionLost] {
            let transport = RecordingReportingTransport { _ in throw URLError(failure) }
            let clock = MutableClock()
            let coordinator = PlaybackReportingCoordinator(
                client: JellyfinClient(transport: transport), clock: { clock.now }
            )
            await coordinator.updateSession(try makeTestSession())
            let item = makeReportingItem(duration: 100)
            await coordinator.handleSnapshot(item: item, state: .playing, position: 0)
            clock.advance(by: 50)
            await coordinator.handleSnapshot(item: item, state: .playing, position: 50)
            await coordinator.flush()
            #expect(await coordinator.status().hasReachedPlayedThreshold)
            #expect(await !coordinator.status().hasDeliveredStart)
            #expect(transport.requests.count == 1)

            transport.setHandler { req in
                let url = try #require(req.url)
                return (Data(), HTTPURLResponse(url: url, statusCode: 204, httpVersion: nil, headerFields: nil)!)
            }
            clock.advance(by: 0.1)
            await coordinator.handleSnapshot(item: item, state: .playing, position: 50.1)
            await coordinator.flush()
            #expect(transport.requests.count == 1)
            await coordinator.handleReconnect()
            await coordinator.flush()
            let retry = failure == .notConnectedToInternet
            #expect(await coordinator.status().hasDeliveredStart == retry)
            await coordinator.handleReconnect()
            await coordinator.handleStop(position: 50.1)
            await coordinator.flush()
            let starts = transport.requests.filter { $0.path.hasSuffix("/Sessions/Playing") }
            #expect(starts.count == (retry ? 2 : 1))
            #expect(transport.requests.filter { $0.path.hasSuffix("/Stopped") }.count == (retry ? 1 : 0))
            let sessionIDs = try starts.map { try $0.decodeJSON(JellyfinPlaybackStartPayload.self).playSessionID }
            #expect(Set(sessionIDs).count == 1)
        }
    }

    @Test("Reconnect during an in-flight start retries only after a definite connection failure")
    func reconnectWhileStartIsInFlight() async throws {
        for error in [URLError.Code.cannotConnectToHost, .networkConnectionLost] {
            let entered = AsyncStream<Void>.makeStream()
            let release = AsyncStream<Void>.makeStream()
            let transport = RecordingReportingTransport { _ in
                entered.continuation.yield()
                for await _ in release.stream { break }
                throw URLError(error)
            }
            let clock = MutableClock()
            let coordinator = PlaybackReportingCoordinator(client: JellyfinClient(transport: transport), clock: { clock.now })
            await coordinator.updateSession(try makeTestSession())
            let item = makeReportingItem(duration: 20)
            await coordinator.handleSnapshot(item: item, state: .playing, position: 0)
            clock.advance(by: 10)
            await coordinator.handleSnapshot(item: item, state: .playing, position: 10)
            for await _ in entered.stream { break }
            await coordinator.handleReconnect()
            await coordinator.handleReconnect()
            transport.setHandler { request in
                let url = try #require(request.url)
                return (Data(), try #require(HTTPURLResponse(url: url, statusCode: 204, httpVersion: nil, headerFields: nil)))
            }
            release.continuation.finish()
            await coordinator.flush()

            let starts = transport.requests.filter { $0.path.hasSuffix("/Sessions/Playing") }
            let retry = error == .cannotConnectToHost
            #expect(starts.count == (retry ? 2 : 1))
            let sessionIDs = try starts.map { try $0.decodeJSON(JellyfinPlaybackStartPayload.self).playSessionID }
            #expect(Set(sessionIDs).count == 1)
            #expect(await coordinator.status().hasDeliveredStart == retry)
        }
    }

    @Test("A stale render timestamp on resume cannot credit the same audio twice")
    func resumeTimestampRegression() async throws {
        let transport = RecordingReportingTransport()
        let clock = MutableClock()
        let coordinator = PlaybackReportingCoordinator(
            client: JellyfinClient(transport: transport), clock: { clock.now }
        )
        await coordinator.updateSession(try makeTestSession())
        let item = makeReportingItem(duration: 20)
        await coordinator.handleSnapshot(item: item, state: .playing, position: 0)
        clock.advance(by: 4)
        await coordinator.handleSnapshot(item: item, state: .paused, position: 4)
        clock.advance(by: 15)
        await coordinator.handleSnapshot(item: item, state: .playing, position: 3.978)
        clock.advance(by: 5.99)
        await coordinator.handleSnapshot(item: item, state: .playing, position: 9.99)
        await coordinator.flush()
        #expect(transport.requests.isEmpty)
        clock.advance(by: 0.01)
        await coordinator.handleSnapshot(item: item, state: .playing, position: 10)
        await coordinator.flush()
        #expect(await coordinator.status().hasDeliveredStart)
    }

    @Test("Buffering overlap stays below halfway until fresh audio reaches 50%, and idle reports the last position")
    func bufferingOverlapAndIdleStop() async throws {
        let transport = RecordingReportingTransport()
        let coordinator = PlaybackReportingCoordinator(client: JellyfinClient(transport: transport))
        await coordinator.updateSession(try makeTestSession())
        let item = makeReportingItem(duration: 18)
        let observedAt = Date(timeIntervalSinceReferenceDate: 100)
        await coordinator.handleSnapshot(item: item, state: .playing, position: 0, duration: 20, observedAt: observedAt)
        await coordinator.handleSnapshot(item: item, state: .playing, position: 4, observedAt: observedAt + 4)
        await coordinator.handleSnapshot(item: item, state: .loading, position: 0, observedAt: observedAt + 4)
        await coordinator.handleSnapshot(item: item, state: .playing, position: 3.9, observedAt: observedAt + 30)
        await coordinator.handleSnapshot(item: item, state: .playing, position: 9.999_999_9, observedAt: observedAt + 36.1)
        await coordinator.flush()
        #expect(transport.requests.isEmpty)
        await coordinator.handleSnapshot(item: item, state: .playing, position: 10, observedAt: observedAt + 36.1)
        await coordinator.handleSnapshot(item: item, state: .playing, position: 11.25, observedAt: observedAt + 37.35)
        await coordinator.handleSnapshot(item: item, state: .idle, position: 0, observedAt: observedAt + 37.35)
        await coordinator.flush()

        let start = try #require(transport.requests.first).decodeJSON(JellyfinPlaybackStartPayload.self)
        let stop = try #require(transport.requests.last).decodeJSON(JellyfinPlaybackStopPayload.self)
        #expect(start.positionTicks == 100_000_000)
        #expect(stop.positionTicks == 112_500_000)
        #expect(stop.playSessionID == start.playSessionID)
    }

    @Test("A stop or pause exactly at halfway publishes the final position and one play")
    func qualifiesOnClosingSlice() async throws {
        for pause in [false,true] {
            let transport = RecordingReportingTransport()
            let clock = MutableClock()
            let coordinator = PlaybackReportingCoordinator(
                client: JellyfinClient(transport: transport), clock: { clock.now }
            )
            await coordinator.updateSession(try makeTestSession())
            let item = makeReportingItem(duration: 20)
            await coordinator.handleSnapshot(item: item, state: .playing, position: 0)
            clock.advance(by: 10)
            if pause { await coordinator.handleSnapshot(item: item, state: .paused, position: 10) }
            await coordinator.handleStop(position: 10)
            await coordinator.flush()
            let starts = transport.requests.filter { $0.path.hasSuffix("/Sessions/Playing") }
            #expect(starts.count == 1)
            let start = try #require(starts.first).decodeJSON(JellyfinPlaybackStartPayload.self)
            let stop = try #require(transport.requests.last).decodeJSON(JellyfinPlaybackStopPayload.self)
            #expect(start.positionTicks == 100_000_000)
            #expect(start.positionTicks == stop.positionTicks)
            #expect(start.playSessionID == stop.playSessionID)
        }
    }

    // MARK: - Failed Playback

    @Test("Failed playback before start sends nothing; failure after halfway reports Failed=true")
    func failedPlaybackBeforeAndDuringSession() async throws {
        let transport = RecordingReportingTransport()
        let client = JellyfinClient(transport: transport)
        let clock = MutableClock()
        let ids = SequencedIDGenerator()
        let coordinator = PlaybackReportingCoordinator(
            client: client,
            clock: { clock.now },
            playSessionIDGenerator: { ids.next() }
        )
        await coordinator.updateSession(try makeTestSession())

        // Failure while loading before playback ever started -> zero network calls.
        let unstarted = makeReportingItem(itemID: "trk-fail-early", duration: 200)
        await coordinator.handleSnapshot(item: unstarted, state: .loading, position: 0, duration: 200)
        await coordinator.handlePlaybackFailed(queueEntryID: unstarted.queueEntryID, position: 0)
        await coordinator.flush()
        #expect(transport.requests.isEmpty)

        // A reported session must close even if the decoder fails.
        let midFail = makeReportingItem(itemID: "trk-fail-mid", duration: 40)
        await coordinator.handleSnapshot(item: midFail, state: .playing, position: 0, duration: 40)
        clock.advance(by: 25)
        await coordinator.handleSnapshot(item: midFail, state: .playing, position: 25, duration: 40)
        await coordinator.handlePlaybackFailed(queueEntryID: midFail.queueEntryID, position: 25)
        await coordinator.flush()

        let stopReqs = transport.requests.filter { $0.path.hasSuffix("/Sessions/Playing/Stopped") }
        #expect(stopReqs.count == 1)
        let stopPayload = try stopReqs[0].decodeJSON(JellyfinPlaybackStopPayload.self)
        #expect(stopPayload.itemID == "trk-fail-mid")
        #expect(stopPayload.positionTicks == JellyfinTicks.fromSeconds(25))
        #expect(stopPayload.failed == true)
    }

    // MARK: - Repeated (Repeat One) & Duplicate Queue Entries

    @Test("Duplicate queue entries and Repeat One each get distinct PlaySessionIds in strict Stop-before-Start order")
    func duplicateEntriesAndRepeatOne() async throws {
        let transport = RecordingReportingTransport()
        let client = JellyfinClient(transport: transport)
        let clock = MutableClock()
        let ids = SequencedIDGenerator()
        let coordinator = PlaybackReportingCoordinator(
            client: client,
            configuration: PlaybackReportingConfiguration(playedThresholdFraction: 0.5, progressIntervalSeconds: 60),
            clock: { clock.now },
            playSessionIDGenerator: { ids.next() }
        )
        await coordinator.updateSession(try makeTestSession())

        // Two distinct queue entries for the SAME Jellyfin track ID.
        let duplicate1 = makeReportingItem(entryID: UUID(), itemID: "trk-dup", duration: 100)
        let duplicate2 = makeReportingItem(entryID: UUID(), itemID: "trk-dup", duration: 100)

        await coordinator.handleSnapshot(item: duplicate1, state: .playing, position: 0, duration: 100)
        clock.advance(by: 60)
        await coordinator.handleSnapshot(item: duplicate1, state: .playing, position: 60, duration: 100)
        clock.advance(by: 40)
        await coordinator.handleTrackTransition(fromQueueEntryID: duplicate1.queueEntryID, toItem: duplicate2)

        // Second occurrence plays 60s, then repeats via Repeat One (same entry ID!).
        clock.advance(by: 60)
        await coordinator.handleSnapshot(item: duplicate2, state: .playing, position: 60, duration: 100)
        clock.advance(by: 40)
        await coordinator.handleTrackTransition(fromQueueEntryID: duplicate2.queueEntryID, toItem: duplicate2)

        // Third occurrence plays only 20s (below 50%) and stops.
        clock.advance(by: 20)
        await coordinator.handleSnapshot(item: duplicate2, state: .playing, position: 20, duration: 100)
        await coordinator.handleStop(reason: .stopped, position: 20)
        await coordinator.flush()

        let reqs = transport.requests
        let lifecycleEvents: [(kind: String, sessionID: String)] = try reqs.compactMap { req in
            if req.path.hasSuffix("/Sessions/Playing") {
                let body = try req.decodeJSON(JellyfinPlaybackStartPayload.self)
                return ("start", body.playSessionID)
            }
            if req.path.hasSuffix("/Sessions/Playing/Stopped") {
                let body = try req.decodeJSON(JellyfinPlaybackStopPayload.self)
                return ("stop", body.playSessionID)
            }
            return nil
        }

        // The last repeat was skipped before halfway and did not publish any event.
        #expect(lifecycleEvents.map(\.kind) == ["start", "stop", "start", "stop"])
        #expect(lifecycleEvents.map(\.sessionID) == [
            "play-session-1", "play-session-1",
            "play-session-2", "play-session-2"
        ])
        #expect(await coordinator.status().activeQueueEntryID == nil)
    }

    // MARK: - Sign-Out & Account Isolation

    @Test("Sign-out flushes best-effort stop with outgoing session and drops late events; account switch isolates tokens")
    func signOutAndAccountSwitchIsolation() async throws {
        let transport = RecordingReportingTransport()
        let client = JellyfinClient(transport: transport)
        let clock = MutableClock()
        let ids = SequencedIDGenerator()
        let coordinator = PlaybackReportingCoordinator(
            client: client,
            clock: { clock.now },
            playSessionIDGenerator: { ids.next() }
        )

        let sessionA = try makeTestSession(userID: "user-A", token: "TOKEN_ACCOUNT_A")
        await coordinator.updateSession(sessionA)

        let itemA = makeReportingItem(itemID: "trk-a", duration: 90)
        await coordinator.handleSnapshot(item: itemA, state: .playing, position: 0, duration: 90)
        clock.advance(by: 45)
        await coordinator.handleSnapshot(item: itemA, state: .playing, position: 45, duration: 90)
        await coordinator.flush()

        await coordinator.handleSignOut(outgoingSession: sessionA)

        // Late snapshot after sign-out must be completely ignored.
        clock.advance(by: 100)
        await coordinator.handleSnapshot(item: itemA, state: .playing, position: 145, duration: 90)
        await coordinator.flush()

        let stopReqs = transport.requests.filter { $0.path.hasSuffix("/Sessions/Playing/Stopped") }
        #expect(stopReqs.count == 1)
        #expect(stopReqs[0].authorizationHeader?.contains("TOKEN_ACCOUNT_A") == true)
        let stopPayload = try stopReqs[0].decodeJSON(JellyfinPlaybackStopPayload.self)
        #expect(stopPayload.itemID == "trk-a")
        #expect(stopPayload.positionTicks == JellyfinTicks.fromSeconds(45))

        // Switching to Account B starts fresh and never leaks Account A's token or item.
        let sessionB = try makeTestSession(userID: "user-B", token: "TOKEN_ACCOUNT_B")
        await coordinator.updateSession(sessionB)
        let itemB = makeReportingItem(itemID: "trk-b", duration: 120)
        await coordinator.handleSnapshot(item: itemB, state: .playing, position: 0, duration: 120)
        clock.advance(by: 60)
        await coordinator.handleSnapshot(item: itemB, state: .playing, position: 60, duration: 120)
        await coordinator.flush()

        let lastReq = try #require(transport.requests.last { $0.path.hasSuffix("/Sessions/Playing") })
        #expect(lastReq.path.hasSuffix("/Sessions/Playing"))
        #expect(lastReq.authorizationHeader?.contains("TOKEN_ACCOUNT_B") == true)
        #expect(lastReq.authorizationHeader?.contains("TOKEN_ACCOUNT_A") == false)
        let startB = try lastReq.decodeJSON(JellyfinPlaybackStartPayload.self)
        #expect(startB.itemID == "trk-b")
        #expect(startB.playSessionID == "play-session-2")
    }

    @Test("Sign-out retains the accurate stop for an in-flight start after skips and queue pressure")
    func signOutKeepsPendingStopForInFlightStart() async throws {
        let entered = AsyncStream<Void>.makeStream()
        let release = AsyncStream<Void>.makeStream()
        let transport = RecordingReportingTransport { request in
            if request.url?.path.hasSuffix("/Sessions/Playing") == true {
                entered.continuation.yield()
                for await _ in release.stream { break }
            }
            let url = try #require(request.url)
            return (Data(), try #require(HTTPURLResponse(url: url, statusCode: 204, httpVersion: nil, headerFields: nil)))
        }
        let clock = MutableClock()
        let coordinator = PlaybackReportingCoordinator(
            client: JellyfinClient(transport: transport),
            configuration: PlaybackReportingConfiguration(maxQueuedReports: 4),
            clock: { clock.now }
        )
        let session = try makeTestSession()
        await coordinator.updateSession(session)
        let first = makeReportingItem(itemID: "first", duration: 20)
        await coordinator.handleSnapshot(item: first, state: .playing, position: 0)
        clock.advance(by: 10)
        await coordinator.handleSnapshot(item: first, state: .playing, position: 10)
        for await _ in entered.stream { break }
        await coordinator.handleStop(reason: .skipped, position: 11.25)
        for index in 1...4 {
            let item = makeReportingItem(itemID: "later-\(index)", duration: 20)
            await coordinator.handleSnapshot(item: item, state: .playing, position: 0)
            clock.advance(by: 10)
            await coordinator.handleSnapshot(item: item, state: .playing, position: 10)
            if index < 4 { await coordinator.handleStop(reason: .skipped, position: 11.25) }
        }
        let signOut = Task { await coordinator.handleSignOut(outgoingSession: session) }
        while await coordinator.status().activeQueueEntryID != nil { await Task.yield() }
        release.continuation.finish()
        await signOut.value

        let requests = transport.requests
        #expect(requests.count == 2)
        let start = try #require(requests.first).decodeJSON(JellyfinPlaybackStartPayload.self)
        let stop = try #require(requests.last).decodeJSON(JellyfinPlaybackStopPayload.self)
        #expect(stop.itemID == first.itemID)
        #expect(stop.positionTicks == 112_500_000)
        #expect(stop.playSessionID == start.playSessionID)
    }

    // MARK: - Paused Restoration

    @Test("Restoring a paused queue sends zero requests and does not credit restored offset toward 50% threshold")
    func pausedRestorationSendsNoSpuriousPlay() async throws {
        let transport = RecordingReportingTransport()
        let client = JellyfinClient(transport: transport)
        let clock = MutableClock()
        let ids = SequencedIDGenerator()
        let coordinator = PlaybackReportingCoordinator(
            client: client,
            clock: { clock.now },
            playSessionIDGenerator: { ids.next() }
        )
        await coordinator.updateSession(try makeTestSession())

        // Restored paused at 150s of a 200s track (75% position).
        let restoredItem = makeReportingItem(itemID: "trk-restored", duration: 200)
        await coordinator.handleSnapshot(item: restoredItem, state: .idle, position: 150, duration: 200)
        await coordinator.handleSnapshot(item: restoredItem, state: .paused, position: 150, duration: 200)
        await coordinator.handleManualSeek(to: 160, queueEntryID: restoredItem.queueEntryID)
        await coordinator.flush()
        #expect(transport.requests.isEmpty)

        // User later presses Play at 160s and stops at 175s (only 15s listened < 100s threshold).
        await coordinator.handleSnapshot(item: restoredItem, state: .playing, position: 160, duration: 200)
        clock.advance(by: 15)
        await coordinator.handleSnapshot(item: restoredItem, state: .playing, position: 175, duration: 200)
        await coordinator.handleStop(reason: .stopped, position: 175)
        await coordinator.flush()

        #expect(transport.requests.isEmpty)
    }

    // MARK: - Bounded Queue & Coalescing

    @Test("Pending reporting queue stays strictly bounded and coalesces periodic timeupdate reports")
    func boundedQueueAndProgressCoalescing() async throws {
        let gate = AsyncStream<Void>.makeStream()
        let firstRequestStarted = AsyncStream<Void>.makeStream()
        let requestIndex = OSAllocatedUnfairLock(initialState: 0)

        let transport = RecordingReportingTransport { req in
            let idx = requestIndex.withLock { count -> Int in
                count += 1
                return count
            }
            if idx == 1 {
                firstRequestStarted.continuation.yield()
                for await _ in gate.stream {
                    break
                }
            }
            let url = try #require(req.url)
            return (Data(), HTTPURLResponse(url: url, statusCode: 204, httpVersion: nil, headerFields: nil)!)
        }

        let client = JellyfinClient(transport: transport)
        let clock = MutableClock()
        let coordinator = PlaybackReportingCoordinator(
            client: client,
            configuration: PlaybackReportingConfiguration(
                playedThresholdFraction: 0.5,
                progressIntervalSeconds: 1,
                maxQueuedReports: 6
            ),
            clock: { clock.now }
        )
        await coordinator.updateSession(try makeTestSession())

        let item = makeReportingItem(itemID: "trk-bounded", duration: 1000)
        await coordinator.handleSnapshot(item: item, state: .playing, position: 0, duration: 1000)

        clock.advance(by: 500)
        await coordinator.handleSnapshot(item: item, state: .playing, position: 500)

        // Wait for the first Start request to block inside the transport.
        for await _ in firstRequestStarted.stream {
            break
        }

        // Flood 40 periodic updates while the first request is stalled.
        for i in 1...40 {
            clock.advance(by: 2)
            await coordinator.handleSnapshot(item: item, state: .playing, position: 500 + Double(i * 2), duration: 1000)
        }

        let midStatus = await coordinator.status()
        #expect(midStatus.pendingReportCount <= 6)

        await coordinator.handleStop(reason: .stopped, position: 580)
        gate.continuation.yield()
        gate.continuation.finish()
        await coordinator.flush()

        // Start + coalesced latest timeupdate + Stopped (bounded, not 42 requests).
        let reqs = transport.requests
        #expect(reqs.count <= 4)
        #expect(reqs.first?.path.hasSuffix("/Sessions/Playing") == true)
        #expect(reqs.last?.path.hasSuffix("/Sessions/Playing/Stopped") == true)
    }

    @Test("A volume sweep reports its final value ahead of a pause during rebind")
    func volumeSweepAndPauseWhileLoading() async throws {
        let clock = MutableClock()
        let transport = RecordingReportingTransport()
        let coordinator = PlaybackReportingCoordinator(client: JellyfinClient(transport: transport), clock: { clock.now })
        await coordinator.updateSession(try makeTestSession())
        let item = makeReportingItem(duration: 20)
        await coordinator.handleSnapshot(item: item, state: .playing, position: 0)
        clock.advance(by: 10)
        await coordinator.handleSnapshot(item: item, state: .playing, position: 10)
        await coordinator.flush()

        for level in 0...99 {
            await coordinator.handlePlaybackControlsChanged(.init(volume: Double(level) / 100))
        }
        await coordinator.handleRebind(queueEntryID: item.queueEntryID)
        await coordinator.handlePauseWhileLoading(queueEntryID: UUID(), position: 0)
        #expect(await coordinator.status().isPaused == false)
        await coordinator.handlePauseWhileLoading(queueEntryID: item.queueEntryID, position: 11)
        await coordinator.flush()
        let status = await coordinator.status()
        #expect(status.isPaused)
        #expect(status.positionSeconds == 11)
        #expect(status.listenedSeconds == 10)
        let progress = try transport.requests.filter { $0.path.hasSuffix("/Progress") }
            .map { try $0.decodeJSON(JellyfinPlaybackProgressPayload.self) }
        #expect(progress.map(\.eventName) == [.timeUpdate, .volumeChange, .pause])
        #expect(progress.last?.volumeLevel == 99)
        #expect(progress.last?.isPaused == true)
    }

    @Test("Account replacement sends the paused threshold start and stop to the outgoing account")
    func accountSwitchAfterPausedThreshold() async throws {
        let clock = MutableClock()
        let transport = RecordingReportingTransport()
        let coordinator = PlaybackReportingCoordinator(client: JellyfinClient(transport: transport), clock: { clock.now })
        await coordinator.updateSession(try makeTestSession(userID: "previous", token: "previous-token"))
        let item = makeReportingItem(duration: 20)
        await coordinator.handleSnapshot(item: item, state: .playing, position: 0)
        clock.advance(by: 10)
        await coordinator.handleSnapshot(item: item, state: .paused, position: 10)
        await coordinator.flush()
        let start = try #require(transport.requests.first).decodeJSON(JellyfinPlaybackStartPayload.self)
        #expect(start.isPaused)
        let progress = try transport.requests.filter { $0.path.hasSuffix("/Progress") }
            .map { try $0.decodeJSON(JellyfinPlaybackProgressPayload.self) }
        #expect(progress.allSatisfy { $0.isPaused })

        await coordinator.updateSession(try makeTestSession(userID: "next", token: "next-token"))
        await coordinator.flush()
        let stops = transport.requests.filter { $0.path.hasSuffix("/Stopped") }
        #expect(stops.count == 1)
        #expect(stops.first?.authorizationHeader?.contains("previous-token") == true)
        #expect(await coordinator.status().activeQueueEntryID == nil)
    }

    @Test("Control changes and paused rebind reuse the same PlaySessionId without duplicate start")
    func controlChangesAndPausedRebindKeepSingleSession() async throws {
        let transport = RecordingReportingTransport()
        let client = JellyfinClient(transport: transport)
        let clock = MutableClock()
        let ids = SequencedIDGenerator()
        let coordinator = PlaybackReportingCoordinator(
            client: client,
            clock: { clock.now },
            playSessionIDGenerator: { ids.next() }
        )
        await coordinator.updateSession(try makeTestSession())

        let entryID = UUID()
        let item = makeReportingItem(entryID: entryID, itemID: "trk-ctrl", duration: 30)
        await coordinator.handleSnapshot(
            item: item,
            state: .playing,
            position: 0,
            duration: 30,
            controls: PlaybackReportingControls(repeatMode: .repeatNone, playbackOrder: .default, volume: 0.7)
        )
        clock.advance(by: 15)
        await coordinator.handleSnapshot(item: item, state: .paused, position: 15, duration: 30)
        await coordinator.handlePlaybackControlsChanged(
            PlaybackReportingControls(repeatMode: .repeatOne, playbackOrder: .default, volume: 0.7)
        )
        await coordinator.handlePlaybackControlsChanged(
            PlaybackReportingControls(repeatMode: .repeatOne, playbackOrder: .shuffle, volume: 0.7)
        )

        // Rebind while paused passes through `.idle` and later resumes `.playing` on the same entry.
        await coordinator.handleRebind(queueEntryID: entryID, playMethod: .transcode)
        await coordinator.handleSnapshot(item: item, state: .idle, position: 15, duration: 30)
        clock.advance(by: 20)
        let transcoded = makeReportingItem(entryID: entryID, itemID: "trk-ctrl", duration: 30, playMethod: .transcode)
        await coordinator.handleSnapshot(item: transcoded, state: .playing, position: 15, duration: 30)
        await coordinator.flush()

        #expect(transport.requests.filter { $0.path.hasSuffix("/Sessions/Playing") }.count == 1)
        let progressPayloads = try transport.requests
            .filter { $0.path.hasSuffix("/Sessions/Playing/Progress") }
            .map { try $0.decodeJSON(JellyfinPlaybackProgressPayload.self) }
        #expect(progressPayloads.allSatisfy { $0.playSessionID == "play-session-1" })
        #expect(progressPayloads.map(\.eventName) == [.timeUpdate, .pause, .repeatModeChange, .shuffleChange, .unpause])
        #expect(progressPayloads.last?.playMethod == .transcode)
        #expect(progressPayloads.last?.isPaused == false)
    }
}
