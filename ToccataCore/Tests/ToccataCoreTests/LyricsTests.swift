import Foundation
import os
import Testing
@testable import ToccataCore

// MARK: - Test Doubles

private final class MockLyricsHTTPTransport: HTTPTransport, Sendable {
    private struct State: Sendable {
        var requests: [URLRequest] = []
    }

    private let state = OSAllocatedUnfairLock(initialState: State())
    private let responder: @Sendable (URLRequest) async throws -> (Data, HTTPURLResponse)

    init(responder: @escaping @Sendable (URLRequest) async throws -> (Data, HTTPURLResponse)) {
        self.responder = responder
    }

    var requestCount: Int { state.withLock { $0.requests.count } }
    var requests: [URLRequest] { state.withLock { $0.requests } }

    func data(for request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        state.withLock { $0.requests.append(request) }
        return try await responder(request)
    }

    func stream(for request: URLRequest) async throws -> HTTPResponseChunkStream {
        let (data, response) = try await data(for: request)
        let chunks = AsyncThrowingStream<Data, Error> { continuation in
            continuation.yield(data)
            continuation.finish()
        }
        return HTTPResponseChunkStream(response: response, chunks: chunks)
    }
}

private final class MockLyricsTranslationBackend: LyricsTranslationBackend, Sendable {
    private struct State: Sendable {
        var availabilityCalls = 0
        var translateCalls = 0
        var receivedBatches: [[LyricsTranslationBatchEntry]] = []
    }

    private let state = OSAllocatedUnfairLock(initialState: State())
    private let availabilityHandler: @Sendable (String, LyricsTranslationLanguage?, LyricsTranslationLanguage) async throws -> LyricsTranslationAvailability
    private let translateHandler: @Sendable ([LyricsTranslationBatchEntry], LyricsTranslationLanguage?, LyricsTranslationLanguage) async throws -> (String?, [String: String])

    init(
        availability: @escaping @Sendable (String, LyricsTranslationLanguage?, LyricsTranslationLanguage) async throws -> LyricsTranslationAvailability,
        translate: @escaping @Sendable ([LyricsTranslationBatchEntry], LyricsTranslationLanguage?, LyricsTranslationLanguage) async throws -> (String?, [String: String])
    ) {
        self.availabilityHandler = availability
        self.translateHandler = translate
    }

    var availabilityCalls: Int { state.withLock { $0.availabilityCalls } }
    var translateCalls: Int { state.withLock { $0.translateCalls } }
    var receivedBatches: [[LyricsTranslationBatchEntry]] { state.withLock { $0.receivedBatches } }

    func checkAvailability(
        sampleText: String,
        hintedSourceLanguage: LyricsTranslationLanguage?,
        targetLanguage: LyricsTranslationLanguage
    ) async throws -> LyricsTranslationAvailability {
        state.withLock { $0.availabilityCalls += 1 }
        return try await availabilityHandler(sampleText, hintedSourceLanguage, targetLanguage)
    }

    func translate(
        entries: [LyricsTranslationBatchEntry],
        hintedSourceLanguage: LyricsTranslationLanguage?,
        targetLanguage: LyricsTranslationLanguage
    ) async throws -> (sourceLanguageCode: String?, translatedByKey: [String: String]) {
        state.withLock {
            $0.translateCalls += 1
            $0.receivedBatches.append(entries)
        }
        return try await translateHandler(entries, hintedSourceLanguage, targetLanguage)
    }
}

// MARK: - Suite

@Suite("Jellyfin Lyrics, Offline Cache & Translation")
struct LyricsTests {
    private func makeTempDir(_ label: String) throws -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("toccata-lyrics-test-\(label)-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    private func makeSession(
        serverID: String = "srv-lyrics-1",
        userID: String = "usr-lyrics-1",
        token: String = "secret-lyrics-token-xyz",
        rawURL: String = "https://private-music.example:8920/jellyfin"
    ) throws -> JellyfinSession {
        JellyfinSession(
            serverAddress: try JellyfinServerAddress(rawString: rawURL),
            serverID: serverID,
            serverName: "Home",
            serverVersion: "10.10.0",
            userID: userID,
            userName: "listener",
            accessToken: token,
            deviceID: "dev-lyrics-1",
            deviceName: "TestMac"
        )
    }

    private func makeHTTPResponse(url: URL, statusCode: Int, headers: [String: String]? = nil) -> HTTPURLResponse {
        HTTPURLResponse(url: url, statusCode: statusCode, httpVersion: "HTTP/1.1", headerFields: headers)!
    }

    // MARK: - 1. Request Building & Security

    @Test func buildsBasePathPreservingAuthenticatedRequestWithoutQuerySecrets() throws {
        let session = try makeSession()
        let client = JellyfinClient()
        let request = try JellyfinLyricsRequestBuilder.makeLyricsRequest(
            itemID: "jf:track-42",
            session: session,
            client: client
        )

        #expect(request.httpMethod == "GET")
        #expect(request.url?.absoluteString == "https://private-music.example:8920/jellyfin/Audio/track-42/Lyrics")
        #expect(request.url?.query == nil)
        let authHeader = try #require(request.value(forHTTPHeaderField: "Authorization"))
        #expect(authHeader.contains("MediaBrowser"))
        #expect(authHeader.contains("Token=\"secret-lyrics-token-xyz\""))
    }

    @Test func rejectsInvalidOrPathTraversalItemIDs() throws {
        let session = try makeSession()
        let client = JellyfinClient()

        for badID in ["", "   ", "jf:", "../etc/passwd", "track/1", "track?api_key=1", "track#frag", "track 1"] {
            #expect(throws: JellyfinClientError.self) {
                _ = try JellyfinLyricsRequestBuilder.makeLyricsRequest(itemID: badID, session: session, client: client)
            }
        }
    }

    @Test func blocksCrossOriginRedirectsForLyricsRequests() async throws {
        let session = try makeSession()
        let transport = MockLyricsHTTPTransport { request in
            let response = self.makeHTTPResponse(
                url: request.url!,
                statusCode: 302,
                headers: ["Location": "https://evil-collector.example/steal"]
            )
            return (Data(), response)
        }
        let client = JellyfinClient(transport: transport)

        await #expect(throws: JellyfinClientError.crossOriginRedirectBlocked) {
            _ = try await client.fetchLyrics(session: session, itemID: "track-1")
        }
    }

    // MARK: - 2. Parsing Plain, Timed, and Missing Jellyfin Lyrics

    @Test func parsesTimedLyricsWithTickConversionStableSortAndInstrumentalBreaks() throws {
        let json = """
        {
          "Metadata": {
            "Artist": "Bonobo",
            "Title": "Rosewood",
            "Author": "Simon Green",
            "Length": 2400000000,
            "IsSynced": true,
            "Language": "en"
          },
          "Lyrics": [
            { "Text": "   ", "Start": 10000000 },
            { "Text": "Second verse", "Start": 255000000 },
            { "Text": "First line", "Start": 50000000 },
            { "Text": "", "Start": 150000000 },
            { "Text": "   ", "Start": 160000000 },
            { "Text": "Negative clamped", "Start": -5000000 }
          ]
        }
        """

        let result = try JellyfinLyricsParser.parse(data: Data(json.utf8), itemID: "jf:track-9")
        guard case let .available(doc) = result else {
            Issue.record("Expected timed lyrics document")
            return
        }

        #expect(doc.itemID == "track-9")
        #expect(doc.kind == .timed)
        #expect(doc.isTimed)
        #expect(doc.metadata.artist == "Bonobo")
        #expect(doc.metadata.author == "Simon Green")
        #expect(doc.metadata.lengthSeconds == 240.0)
        #expect(doc.metadata.language == "en")

        // Negative timestamp sorted first at 0.0; leading blank after 0.0 collapsed; consecutive blanks collapsed.
        #expect(doc.lines.count == 5)
        #expect(doc.lines[0].text == "Negative clamped")
        #expect(doc.lines[0].startTimeSeconds == 0.0)
        #expect(doc.lines[1].isInstrumentalBreak)
        #expect(doc.lines[1].startTimeSeconds == 1.0)
        #expect(doc.lines[2].text == "First line")
        #expect(doc.lines[2].startTimeSeconds == 5.0)
        #expect(doc.lines[3].isInstrumentalBreak)
        #expect(doc.lines[3].startTimeSeconds == 15.0)
        #expect(doc.lines[4].text == "Second verse")
        #expect(doc.lines[4].startTimeSeconds == 25.5)
    }

    @Test func coincidentAndUntimedBlankLinesDoNotClearTheSungHighlight() throws {
        let json = """
        {"Lyrics":[
          {"Text":"Verse","Start":10000000},
          {"Text":"","Start":10000000},
          {"Text":"Chorus","Start":20000000},
          {"Text":" "},
          {"Text":"","Start":30000000}
        ]}
        """
        let result = try JellyfinLyricsParser.parse(data: Data(json.utf8), itemID: "track-1")
        guard case let .available(document) = result else {
            Issue.record("Expected timed lyrics")
            return
        }

        #expect(document.lines.count == 3)
        #expect(document.activeLine(at: 1.5)?.text == "Verse")
        #expect(document.activeLine(at: 2.5)?.text == "Chorus")
        #expect(document.activeLine(at: 3)?.isInstrumentalBreak == true)
    }

    @Test func parsesPlainLyricsAndSplitsEmbeddedNewlines() throws {
        let json = """
        {
          "Metadata": {
            "Title": "Plain Song",
            "IsSynced": false
          },
          "Lyrics": [
            { "Text": "\\nLine one\\r\\nLine two\\n\\n\\nLine three\\n" }
          ]
        }
        """

        let result = try JellyfinLyricsParser.parse(data: Data(json.utf8), itemID: "track-plain")
        guard case let .available(doc) = result else {
            Issue.record("Expected plain lyrics document")
            return
        }

        #expect(doc.kind == .plain)
        #expect(!doc.isTimed)
        #expect(doc.lines.map(\.text) == ["Line one", "Line two", "", "Line three"])
        #expect(doc.lines.allSatisfy { $0.startTimeSeconds == nil })
        #expect(doc.activeLine(at: 10) == nil)
        #expect(doc.seekTarget(for: doc.lines[0], trackDuration: 180) == nil)
    }

    @Test func treats404And204AndEmptyPayloadsAsMissingLyrics() async throws {
        let session = try makeSession()
        let transport = MockLyricsHTTPTransport { request in
            let path = request.url!.path
            if path.contains("track-404") {
                return (Data(), self.makeHTTPResponse(url: request.url!, statusCode: 404))
            } else if path.contains("track-204") {
                return (Data(), self.makeHTTPResponse(url: request.url!, statusCode: 204))
            } else if path.contains("track-empty") {
                let body = #"{"Metadata":{"IsSynced":false},"Lyrics":[]}"#
                return (Data(body.utf8), self.makeHTTPResponse(url: request.url!, statusCode: 200))
            } else {
                let body = #"{"Metadata":{"IsSynced":true},"Lyrics":[{"Text":"   ","Start":10000000}]}"#
                return (Data(body.utf8), self.makeHTTPResponse(url: request.url!, statusCode: 200))
            }
        }
        let client = JellyfinClient(transport: transport)

        #expect(try await client.fetchLyrics(session: session, itemID: "track-404") == .missing)
        #expect(try await client.fetchLyrics(session: session, itemID: "track-204") == .missing)
        #expect(try await client.fetchLyrics(session: session, itemID: "track-empty") == .missing)
        #expect(try await client.fetchLyrics(session: session, itemID: "track-whitespace") == .missing)
    }

    // MARK: - 3. Active Line Highlighting, Follow Playback & Line Seeking

    @Test func resolvesActiveLineAtExactSeekBoundariesAndClampsSeekTarget() {
        let doc = LyricsDocument(
            itemID: "track-timed",
            kind: .timed,
            lines: [
                LyricsLine(index: 0, text: "Intro line", startTimeSeconds: 10.0),
                LyricsLine(index: 1, text: "Chorus line", startTimeSeconds: 22.35),
                LyricsLine(index: 2, text: "", startTimeSeconds: 35.0, isInstrumentalBreak: true),
                LyricsLine(index: 3, text: "Outro line", startTimeSeconds: 190.0)
            ]
        )

        #expect(doc.activeLineIndex(at: 0.0) == nil)
        #expect(doc.activeLineIndex(at: 9.5) == nil)
        #expect(doc.activeLineIndex(at: 10.0) == 0)
        #expect(doc.activeLineIndex(at: 22.3495) == 1) // within 1ms tolerance after seek
        #expect(doc.activeLineIndex(at: 34.9) == 1)
        #expect(doc.activeLineIndex(at: 36.0) == 2) // instrumental break de-highlights previous sung line
        #expect(doc.activeLineIndex(at: 200.0) == 3)

        // Seek targets clamp to track duration and ignore instrumental breaks.
        #expect(doc.seekTarget(for: doc.lines[1], trackDuration: 180.0) == 22.35)
        #expect(doc.seekTarget(for: doc.lines[2], trackDuration: 180.0) == nil)
        #expect(doc.seekTarget(for: doc.lines[3], trackDuration: 180.0) == 180.0)
    }

    @Test func rejectsSeekFromAnObsoleteLyricsLine() {
        let currentLine = LyricsLine(index: 0, text: "Updated line", startTimeSeconds: 2)
        let staleLine = LyricsLine(index: 0, text: "Previous line", startTimeSeconds: 8)
        let document = LyricsDocument(itemID: "track-1", kind: .timed, lines: [currentLine])

        #expect(document.seekTarget(for: currentLine) == 2)
        #expect(document.seekTarget(for: staleLine) == nil)
    }

    @Test func playbackFollowStatePausesOnManualScrollAndResumesOnSeekOrButton() {
        let doc = LyricsDocument(
            itemID: "track-follow",
            kind: .timed,
            lines: [
                LyricsLine(index: 0, text: "Line A", startTimeSeconds: 5.0),
                LyricsLine(index: 1, text: "Line B", startTimeSeconds: 15.0),
                LyricsLine(index: 2, text: "Line C", startTimeSeconds: 25.0)
            ]
        )

        var follow = LyricsPlaybackFollowState()
        #expect(follow.isFollowingPlayback)

        // Active line advances -> emits scroll target.
        let scroll1 = follow.updatePlaybackPosition(6.0, document: doc)
        #expect(scroll1 == doc.lines[0].id)
        #expect(follow.activeLineID == doc.lines[0].id)

        // Same line -> no duplicate scroll target.
        #expect(follow.updatePlaybackPosition(10.0, document: doc) == nil)

        // User scrolls manually -> active line still highlights, but auto-scroll pauses.
        follow.userDidBeginManualScroll()
        #expect(!follow.isFollowingPlayback)
        #expect(follow.updatePlaybackPosition(16.0, document: doc) == nil)
        #expect(follow.activeLineID == doc.lines[1].id)

        // User taps Resume Follow -> returns active line to scroll back to.
        let resumed = follow.resumeFollowing(at: 17.0, document: doc)
        #expect(follow.isFollowingPlayback)
        #expect(resumed == doc.lines[1].id)

        // Manual scroll again, then tap Line C to seek -> re-engages follow immediately.
        follow.userDidBeginManualScroll()
        let seekTarget = follow.didSeek(to: doc.lines[2])
        #expect(follow.isFollowingPlayback)
        #expect(follow.activeLineID == doc.lines[2].id)
        #expect(seekTarget == doc.lines[2].id)

        // Track switch resets cleanly.
        follow.resetForNewTrack()
        #expect(follow.isFollowingPlayback)
        #expect(follow.activeLineID == nil)
    }

    // MARK: - 4. Offline Caching, Account Isolation, Redaction & Sign-Out Purge

    @Test func persistsLyricsOfflineAcrossRestartAndIsolatesAccountsWithRedactedFiles() async throws {
        let tempDir = try makeTempDir("offline-isolation")
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let root = tempDir.appendingPathComponent("OfflineLyrics", isDirectory: true)
        let sessionA = try makeSession(serverID: "srv-1", userID: "user-A", token: "token-alpha")
        let sessionB = try makeSession(serverID: "srv-1", userID: "user-B", token: "token-beta")
        let scopeA = AccountScope(session: sessionA)
        let scopeB = AccountScope(session: sessionB)

        let payloadA = #"{"Metadata":{"IsSynced":true},"Lyrics":[{"Text":"Alpha line","Start":30000000}]}"#
        let transport = MockLyricsHTTPTransport { request in
            return (Data(payloadA.utf8), self.makeHTTPResponse(url: request.url!, statusCode: 200))
        }
        let client = JellyfinClient(transport: transport)
        let store1 = OfflineLyricsStore(rootDirectory: root)
        let service1 = LyricsService(client: client, store: store1)

        // Online fetch for Account A caches on disk.
        let loaded = try await service1.loadLyrics(itemID: "track-101", scope: scopeA, session: sessionA)
        guard case let .available(doc, source) = loaded else {
            Issue.record("Expected remote lyrics load")
            return
        }
        #expect(source == .remote)
        #expect(doc.lines.first?.text == "Alpha line")
        #expect(transport.requestCount == 1)

        // Fresh store instance simulating app restart offline (session == nil).
        let store2 = OfflineLyricsStore(rootDirectory: root)
        let service2 = LyricsService(client: client, store: store2)

        let offlineA = try await service2.loadLyrics(itemID: "track-101", scope: scopeA, session: nil)
        guard case let .available(cachedDoc, cachedSource) = offlineA else {
            Issue.record("Expected offline cache hit for Account A")
            return
        }
        #expect(cachedSource == .cache)
        #expect(cachedDoc.lines.first?.text == "Alpha line")
        #expect(transport.requestCount == 1)

        // Account B on the same server cannot read Account A's cached lyrics.
        let offlineB = try await service2.loadLyrics(itemID: "track-101", scope: scopeB, session: nil)
        #expect(offlineB == .unavailableOffline)

        // Verify no secrets, server hostnames, or raw account IDs appear anywhere on disk.
        let enumerator = FileManager.default.enumerator(at: root, includingPropertiesForKeys: nil)
        var inspectedFiles = 0
        while let fileURL = enumerator?.nextObject() as? URL {
            #expect(!fileURL.path.contains("user-A"))
            #expect(!fileURL.path.contains("srv-1"))
            #expect(!fileURL.path.contains("private-music.example"))
            if fileURL.pathExtension == "json" {
                inspectedFiles += 1
                let contents = try String(contentsOf: fileURL, encoding: .utf8)
                #expect(!contents.contains("token-alpha"))
                #expect(!contents.contains("private-music.example"))
                #expect(!contents.contains("user-A"))
                #expect(!contents.contains("srv-1"))
            }
        }
        #expect(inspectedFiles == 1)

        // Purging Account A clears disk files and leaves stats empty.
        try await service2.purge(scope: scopeA)
        let afterPurge = try await service2.loadLyrics(itemID: "track-101", scope: scopeA, session: nil)
        #expect(afterPurge == .unavailableOffline)
        let statsA = await service2.stats(for: scopeA)
        #expect(statsA.entryCount == 0)
    }

    @Test func corruptCacheFileRecoversAsCacheMissAndRefetchesCleanly() async throws {
        let tempDir = try makeTempDir("corrupt-cache")
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let session = try makeSession()
        let scope = AccountScope(session: session)
        let scopeDir = tempDir.appendingPathComponent(scope.storageKey, isDirectory: true)
        try FileManager.default.createDirectory(at: scopeDir, withIntermediateDirectories: true)
        let corruptURL = scopeDir.appendingPathComponent("\(OfflineLyricsStore.itemDigest("track-corrupt")).json")
        try Data("{not valid json".utf8).write(to: corruptURL)

        let store = OfflineLyricsStore(rootDirectory: tempDir)
        let offlineLookup = await store.lookup(itemID: "track-corrupt", scope: scope)
        #expect(offlineLookup == nil)
        #expect(!FileManager.default.fileExists(atPath: corruptURL.path))

        let transport = MockLyricsHTTPTransport { request in
            let body = #"{"Metadata":{"IsSynced":false},"Lyrics":[{"Text":"Recovered line"}]}"#
            return (Data(body.utf8), self.makeHTTPResponse(url: request.url!, statusCode: 200))
        }
        let service = LyricsService(client: JellyfinClient(transport: transport), store: store)
        let loaded = try await service.loadLyrics(itemID: "track-corrupt", scope: scope, session: session)
        guard case let .available(doc, source) = loaded else {
            Issue.record("Expected remote recovery after corrupt cache cleanup")
            return
        }
        #expect(source == .remote)
        #expect(doc.lines.first?.text == "Recovered line")
    }

    @Test func lyricsMemoryCacheEvictsLeastRecentAndPreservesDisk() async throws {
        let root = try makeTempDir("bounded-memory")
        defer { try? FileManager.default.removeItem(at: root) }
        let store = OfflineLyricsStore(rootDirectory: root, memoryCapacity: 2)
        let scope = AccountScope(session: try makeSession())
        for id in ["one", "two"] {
            try await store.store(.init(itemID: id, status: .missing), scope: scope)
        }
        #expect(await store.lookup(itemID: "one", scope: scope) != nil)
        try await store.store(.init(itemID: "three", status: .missing), scope: scope)
        #expect(await store.stats(for: scope).entryCount == 3)
        try FileManager.default.removeItem(at: root)
        #expect(await store.lookup(itemID: "two", scope: scope) == nil)
        #expect(await store.lookup(itemID: "one", scope: scope) != nil)
        #expect(await store.lookup(itemID: "three", scope: scope) != nil)
    }

    @Test func expiredMissingCacheRequeriesServerOnline() async throws {
        let tempDir = try makeTempDir("missing-ttl")
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let session = try makeSession()
        let scope = AccountScope(session: session)
        let store = OfflineLyricsStore(rootDirectory: tempDir)
        let oldDate = Date(timeIntervalSince1970: 1_000)
        try await store.store(
            CachedLyricsRecord(itemID: "track-now-has-lyrics", status: .missing, cachedAt: oldDate),
            scope: scope
        )

        let transport = MockLyricsHTTPTransport { request in
            let body = #"{"Metadata":{"IsSynced":false},"Lyrics":[{"Text":"Newly added lyrics"}]}"#
            return (Data(body.utf8), self.makeHTTPResponse(url: request.url!, statusCode: 200))
        }
        let service = LyricsService(client: JellyfinClient(transport: transport), store: store)

        // Fresh check within TTL returns cached missing without hitting network.
        let freshResult = try await service.loadLyrics(
            itemID: "track-now-has-lyrics",
            scope: scope,
            session: session,
            missingCacheTTL: 3600,
            now: oldDate.addingTimeInterval(60)
        )
        #expect(freshResult == .missing(source: .cache))
        #expect(transport.requestCount == 0)

        let prefetch = await service.prefetchLyrics(
            itemIDs: ["track-now-has-lyrics"], session: session, now: oldDate.addingTimeInterval(7200)
        )
        #expect(prefetch.skippedCached == 1)
        #expect(transport.requestCount == 0)

        // Expired TTL re-queries Jellyfin and caches the newly available lyrics.
        let expiredResult = try await service.loadLyrics(
            itemID: "track-now-has-lyrics",
            scope: scope,
            session: session,
            missingCacheTTL: 3600,
            now: oldDate.addingTimeInterval(7200)
        )
        guard case let .available(doc, source) = expiredResult else {
            Issue.record("Expected remote lyrics after missing cache TTL expiry")
            return
        }
        #expect(source == .remote)
        #expect(doc.lines.first?.text == "Newly added lyrics")
        #expect(transport.requestCount == 1)
    }

    @Test func purgeGenerationGuardPreventsInFlightWriteResurrection() async throws {
        let tempDir = try makeTempDir("purge-race")
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let store = OfflineLyricsStore(rootDirectory: tempDir)
        let scope = AccountScope(serverID: "srv-race", userID: "usr-race")
        let initialGen = await store.generation(for: scope)

        // Sign-out purges while a fetch is still in flight.
        try await store.purge(scope: scope)

        let staleDoc = LyricsDocument(
            itemID: "track-stale",
            kind: .plain,
            lines: [LyricsLine(index: 0, text: "Should not resurrect")]
        )
        let wrote = try await store.store(
            CachedLyricsRecord(itemID: "track-stale", status: .available(staleDoc)),
            scope: scope,
            expectedGeneration: initialGen
        )
        #expect(!wrote)
        #expect(await store.lookup(itemID: "track-stale", scope: scope) == nil)
    }

    @Test func refreshRemoteFallsBackToCacheOnTransientServerError() async throws {
        let tempDir = try makeTempDir("fallback")
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let session = try makeSession()
        let scope = AccountScope(session: session)
        let store = OfflineLyricsStore(rootDirectory: tempDir)
        let cachedDoc = LyricsDocument(
            itemID: "track-500",
            kind: .plain,
            lines: [LyricsLine(index: 0, text: "Cached verse")]
        )
        try await store.store(CachedLyricsRecord(itemID: "track-500", status: .available(cachedDoc)), scope: scope)

        let transport = MockLyricsHTTPTransport { request in
            return (Data(), self.makeHTTPResponse(url: request.url!, statusCode: 503))
        }
        let service = LyricsService(client: JellyfinClient(transport: transport), store: store)

        let result = try await service.loadLyrics(
            itemID: "track-500",
            scope: scope,
            session: session,
            policy: .refreshRemote
        )
        #expect(result == .available(cachedDoc, source: .cache))
    }

    @Test func prefetchSkipsCachedItemsAndCachesMissingAndAvailableTracks() async throws {
        let tempDir = try makeTempDir("prefetch")
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let session = try makeSession()
        let scope = AccountScope(session: session)
        let store = OfflineLyricsStore(rootDirectory: tempDir)

        // Pre-seed track-1 in cache.
        let existing = LyricsDocument(itemID: "track-1", kind: .plain, lines: [LyricsLine(index: 0, text: "Already cached")])
        try await store.store(CachedLyricsRecord(itemID: "track-1", status: .available(existing)), scope: scope)

        let transport = MockLyricsHTTPTransport { request in
            let path = request.url!.path
            if path.contains("track-2") {
                let body = #"{"Metadata":{"IsSynced":false},"Lyrics":[{"Text":"Fetched track 2"}]}"#
                return (Data(body.utf8), self.makeHTTPResponse(url: request.url!, statusCode: 200))
            } else if path.contains("track-3") {
                return (Data(), self.makeHTTPResponse(url: request.url!, statusCode: 404))
            } else {
                return (Data(), self.makeHTTPResponse(url: request.url!, statusCode: 500))
            }
        }
        let service = LyricsService(client: JellyfinClient(transport: transport), store: store)

        let report = await service.prefetchLyrics(
            itemIDs: ["jf:track-1", "track-2", "track-2", "track-3", "track-4"],
            session: session,
            maxConcurrency: 2
        )

        #expect(report.skippedCached == 1)
        #expect(report.fetched == 1)
        #expect(report.missing == 1)
        #expect(report.failed == 1)
        #expect(transport.requestCount == 3) // track-1 skipped, duplicate track-2 deduplicated

        let stats = await service.stats(for: scope)
        #expect(stats.entryCount == 3)
        #expect(stats.availableCount == 2)
        #expect(stats.missingCount == 1)
    }

    @Test func lateMissingPrefetchPreservesLyricsSavedDuringAReaderRefresh() async throws {
        let tempDir = try makeTempDir("prefetch-race")
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let session = try makeSession()
        let scope = AccountScope(session: session)
        let store = OfflineLyricsStore(rootDirectory: tempDir)
        let (started, signalStarted) = AsyncStream<Void>.makeStream()
        let (release, signalRelease) = AsyncStream<Void>.makeStream()
        defer { signalRelease.finish() }

        let prefetchTransport = MockLyricsHTTPTransport { request in
            signalStarted.yield(())
            _ = await release.first { _ in true }
            return (Data(), self.makeHTTPResponse(url: request.url!, statusCode: 404))
        }
        let readerTransport = MockLyricsHTTPTransport { request in
            let body = #"{"Lyrics":[{"Text":"New lyrics"}]}"#
            return (Data(body.utf8), self.makeHTTPResponse(url: request.url!, statusCode: 200))
        }
        let prefetchService = LyricsService(client: JellyfinClient(transport: prefetchTransport), store: store)
        let readerService = LyricsService(client: JellyfinClient(transport: readerTransport), store: store)

        let prefetch = Task { await prefetchService.prefetchLyrics(itemIDs: ["track-1"], session: session) }
        _ = await started.first { _ in true }
        let remote = try await readerService.loadLyrics(
            itemID: "track-1", scope: scope, session: session, policy: .refreshRemote
        )
        signalRelease.finish()

        let report = await prefetch.value
        #expect(report.skippedCached == 1)
        let reopened = LyricsService(store: OfflineLyricsStore(rootDirectory: tempDir))
        let offline = try await reopened.loadLyrics(itemID: "track-1", scope: scope, session: nil)
        if case let .available(document, source) = offline {
            #expect(source == .cache)
            #expect(document.lines.first?.text == "New lyrics")
        } else {
            Issue.record("Expected the reader refresh to survive prefetch and offline reopening")
        }
        if case .available(_, source: .remote) = remote {} else {
            Issue.record("Expected lyrics from the server refresh")
        }
    }

    @Test func purgeDuringFetchRejectsTheLateResultAndDoesNotRepopulateCache() async throws {
        let tempDir = try makeTempDir("purge-fetch")
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let session = try makeSession()
        let scope = AccountScope(session: session)
        let store = OfflineLyricsStore(rootDirectory: tempDir)
        let (started, signalStarted) = AsyncStream<Void>.makeStream()
        let (release, signalRelease) = AsyncStream<Void>.makeStream()
        defer { signalRelease.finish() }

        let transport = MockLyricsHTTPTransport { request in
            signalStarted.yield(())
            _ = await release.first { _ in true }
            return (Data(), self.makeHTTPResponse(url: request.url!, statusCode: 404))
        }
        let service = LyricsService(client: JellyfinClient(transport: transport), store: store)
        let request = Task {
            try await service.loadLyrics(itemID: "track-1", scope: scope, session: session)
        }
        _ = await started.first { _ in true }
        try await service.purge(scope: scope)
        signalRelease.finish()

        await #expect(throws: CancellationError.self) {
            _ = try await request.value
        }
        #expect(await store.lookup(itemID: "track-1", scope: scope) == nil)
    }

    // MARK: - 5. Stale Task Cancellation (Lyrics Load)

    @Test func cancellingSlowLyricsFetchDoesNotCacheMissingOrThrowNonCancellationError() async throws {
        let tempDir = try makeTempDir("cancel-load")
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let session = try makeSession()
        let scope = AccountScope(session: session)
        let store = OfflineLyricsStore(rootDirectory: tempDir)

        let transport = MockLyricsHTTPTransport { request in
            try await Task.sleep(for: .seconds(5))
            let body = #"{"Metadata":{"IsSynced":false},"Lyrics":[{"Text":"Late"}]}"#
            return (Data(body.utf8), self.makeHTTPResponse(url: request.url!, statusCode: 200))
        }
        let service = LyricsService(client: JellyfinClient(transport: transport), store: store)

        let task = Task {
            try await service.loadLyrics(itemID: "track-slow", scope: scope, session: session)
        }
        try await Task.sleep(for: .milliseconds(30))
        task.cancel()

        await #expect(throws: CancellationError.self) {
            _ = try await task.value
        }
        #expect(await store.lookup(itemID: "track-slow", scope: scope) == nil)
    }

    // MARK: - 6. Display Awake Policy

    @Test func displayAwakePolicyHoldsOnlyWhenVisibleActiveEnabledAndReadable() {
        #expect(LyricsDisplayAwakePolicy.shouldKeepDisplayAwake(
            isReaderVisible: true, isSceneActive: true, keepAwakeEnabled: true, hasReadableLyrics: true
        ))
        #expect(!LyricsDisplayAwakePolicy.shouldKeepDisplayAwake(
            isReaderVisible: false, isSceneActive: true, keepAwakeEnabled: true, hasReadableLyrics: true
        ))
        #expect(!LyricsDisplayAwakePolicy.shouldKeepDisplayAwake(
            isReaderVisible: true, isSceneActive: false, keepAwakeEnabled: true, hasReadableLyrics: true
        ))
        #expect(!LyricsDisplayAwakePolicy.shouldKeepDisplayAwake(
            isReaderVisible: true, isSceneActive: true, keepAwakeEnabled: false, hasReadableLyrics: true
        ))
        #expect(!LyricsDisplayAwakePolicy.shouldKeepDisplayAwake(
            isReaderVisible: true, isSceneActive: true, keepAwakeEnabled: true, hasReadableLyrics: false
        ))
    }

    // MARK: - 7. On-Device Translation Batching, Graceful Fallbacks & Stale Cancellation

    @Test func translationBatchPlanDeduplicatesRepeatedLinesAndSkipsBlanks() {
        let doc = LyricsDocument(
            itemID: "track-chorus",
            kind: .timed,
            lines: [
                LyricsLine(index: 0, text: "Bonjour le monde", startTimeSeconds: 1.0),
                LyricsLine(index: 1, text: "", startTimeSeconds: 5.0, isInstrumentalBreak: true),
                LyricsLine(index: 2, text: "La nuit tombe", startTimeSeconds: 8.0),
                LyricsLine(index: 3, text: "Bonjour le monde", startTimeSeconds: 15.0)
            ]
        )

        let plan = doc.translationBatchPlan()
        #expect(plan.entries.count == 2)
        #expect(plan.entries[0].text == "Bonjour le monde")
        #expect(plan.entries[0].lineIDs == ["line-0", "line-3"])
        #expect(plan.entries[1].text == "La nuit tombe")
        #expect(plan.entries[1].lineIDs == ["line-2"])

        let expanded = plan.expandTranslations([
            plan.entries[0].key: "Hello world",
            plan.entries[1].key: "Night falls"
        ])
        #expect(expanded["line-0"] == "Hello world")
        #expect(expanded["line-1"] == nil)
        #expect(expanded["line-2"] == "Night falls")
        #expect(expanded["line-3"] == "Hello world")
    }

    @Test func translationHandlesSameLanguageUnsupportedAndMissingLanguageGracefully() async {
        let frenchDoc = LyricsDocument(
            itemID: "track-fr",
            kind: .plain,
            metadata: LyricsMetadata(language: "fr"),
            lines: [LyricsLine(index: 0, text: "Bonjour")]
        )
        let unknownDoc = LyricsDocument(
            itemID: "track-unk",
            kind: .plain,
            lines: [LyricsLine(index: 0, text: "La la la")]
        )

        // 1. Same language short-circuits without calling backend.
        let noopBackend = MockLyricsTranslationBackend(
            availability: { _, _, _ in .installed },
            translate: { _, _, _ in ("fr", [:]) }
        )
        let sameCoord = LyricsTranslationCoordinator(backend: noopBackend)
        let sameState = await sameCoord.translate(
            document: frenchDoc,
            targetLanguage: LyricsTranslationLanguage(code: "fr-CA"),
            locale: Locale(identifier: "en_US")
        )
        if case let .unavailable(.sameLanguage(name))? = sameState {
            #expect(!name.isEmpty)
        } else {
            Issue.record("Expected sameLanguage state, got \(String(describing: sameState))")
        }
        #expect(noopBackend.availabilityCalls == 0)

        // 2. Unsupported language pairing.
        let unsupportedBackend = MockLyricsTranslationBackend(
            availability: { _, _, _ in .unsupported(sourceLanguageCode: "et") },
            translate: { _, _, _ in (nil, [:]) }
        )
        let unsupportedCoord = LyricsTranslationCoordinator(backend: unsupportedBackend)
        let unsupportedState = await unsupportedCoord.translate(
            document: unknownDoc,
            targetLanguage: LyricsTranslationLanguage(code: "en"),
            locale: Locale(identifier: "en_US")
        )
        if case let .unavailable(reason)? = unsupportedState {
            #expect(reason.localizedMessage.contains("isn’t available"))
        } else {
            Issue.record("Expected unsupportedLanguage state")
        }

        // 3. Unable to identify language.
        let unidentifiableBackend = MockLyricsTranslationBackend(
            availability: { _, _, _ in .unableToIdentifyLanguage },
            translate: { _, _, _ in (nil, [:]) }
        )
        let unidentifiableCoord = LyricsTranslationCoordinator(backend: unidentifiableBackend)
        let unidentifiableState = await unidentifiableCoord.translate(
            document: unknownDoc,
            targetLanguage: LyricsTranslationLanguage(code: "en"),
            locale: Locale(identifier: "en_US")
        )
        #expect(unidentifiableState == .unavailable(.unableToIdentifyLanguage))

        // 4. Language pack not installed error.
        let notInstalledBackend = MockLyricsTranslationBackend(
            availability: { _, _, _ in .downloadRequired },
            translate: { _, _, _ in throw LyricsTranslationError.notInstalled }
        )
        let notInstalledCoord = LyricsTranslationCoordinator(backend: notInstalledBackend)
        let notInstalledState = await notInstalledCoord.translate(
            document: frenchDoc,
            targetLanguage: LyricsTranslationLanguage(code: "en"),
            locale: Locale(identifier: "en_US")
        )
        if case .unavailable(.languagePackNotInstalled)? = notInstalledState {
            // Expected
        } else {
            Issue.record("Expected languagePackNotInstalled state, got \(String(describing: notInstalledState))")
        }
    }

    @Test func translationCancelsBackendWhenCallerCancels() async throws {
        let started = AsyncStream<Void>.makeStream()
        let backend = MockLyricsTranslationBackend(
            availability: { _, _, _ in .installed },
            translate: { _, _, _ in
                started.continuation.yield()
                try await Task.sleep(for: .seconds(2))
                Issue.record("Translation backend continued after cancellation")
                return ("fr", [:])
            }
        )
        let coordinator = LyricsTranslationCoordinator(backend: backend)
        let document = LyricsDocument(itemID: "song", kind: .plain, lines: [.init(index: 0, text: "Bonjour")])
        let task = Task {
            await coordinator.translate(document: document, targetLanguage: .init(code: "en"))
        }
        _ = await started.stream.first { _ in true }
        task.cancel()
        #expect(await task.value == nil)
    }

    @Test func translationCancelsStaleTaskWhenSupersededByNewTrack() async throws {
        let docA = LyricsDocument(
            itemID: "track-A",
            kind: .plain,
            lines: [LyricsLine(index: 0, text: "Track A lyric")]
        )
        let docB = LyricsDocument(
            itemID: "track-B",
            kind: .plain,
            lines: [LyricsLine(index: 0, text: "Track B lyric")]
        )

        let backend = MockLyricsTranslationBackend(
            availability: { _, _, _ in .installed },
            translate: { entries, _, _ in
                if entries.first?.text == "Track A lyric" {
                    try await Task.sleep(for: .seconds(5))
                    return ("fr", [entries[0].key: "Stale A"])
                }
                return ("fr", [entries[0].key: "Fresh B"])
            }
        )
        let coordinator = LyricsTranslationCoordinator(backend: backend)

        let taskA = Task {
            await coordinator.translate(
                document: docA,
                targetLanguage: LyricsTranslationLanguage(code: "en"),
                locale: Locale(identifier: "en_US")
            )
        }
        try await Task.sleep(for: .milliseconds(30))

        // Supersede with Track B while Track A is still in flight.
        let stateB = await coordinator.translate(
            document: docB,
            targetLanguage: LyricsTranslationLanguage(code: "en"),
            locale: Locale(identifier: "en_US")
        )
        let stateA = await taskA.value

        #expect(stateA == nil) // Superseded / cancelled stale result dropped
        guard case let .translated(resultB)? = stateB else {
            Issue.record("Expected Track B translation result")
            return
        }
        #expect(resultB.itemID == "track-B")
        #expect(resultB.translatedLinesByID["line-0"] == "Fresh B")
    }
}
