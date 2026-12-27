import Foundation
import ImageIO
import os
import Testing
@testable import ToccataCore

private final class MockArtworkHTTPTransport: HTTPTransport, Sendable {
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

@Suite("Offline Persistent Album & Artist Artwork")
struct OfflineArtworkTests {

    // Two distinct valid 1x1 PNG payloads (red vs. blue pixel) for tag-refresh verification.
    private static let pngRed = Data(base64Encoded: "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAIAAACQd1PeAAAADElEQVR4nGP4z8AAAAMBAQDJ/pLvAAAAAElFTkSuQmCC")!
    private static let pngBlue = Data(base64Encoded: "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAIAAACQd1PeAAAADElEQVR4nGNgYPgPAAEDAQAIicLsAAAAAElFTkSuQmCC")!

    private func makeTempDir(_ label: String) throws -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("toccata-offline-artwork-\(label)-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    private func makeSession(serverID: String = "srv-art-1", userID: String = "usr-art-1") throws -> JellyfinSession {
        JellyfinSession(
            serverAddress: try JellyfinServerAddress(rawString: "https://private-jellyfin.example:8920/jellyfin"),
            serverID: serverID,
            serverName: "Home",
            serverVersion: "10.10.0",
            userID: userID,
            userName: "listener",
            accessToken: "super-secret-artwork-token",
            deviceID: "dev-1",
            deviceName: "TestMac"
        )
    }

    @Test func purgeDuringImageReadDiscardsOldBytes() async throws {
        let root = try makeTempDir("purge-read")
        defer { try? FileManager.default.removeItem(at: root) }
        let scope = AccountScope(session: try makeSession())
        let started = AsyncStream<Void>.makeStream()
        let resume = AsyncStream<Void>.makeStream()
        let store = OfflineArtworkStore(rootDirectory: root, validator: ImageIOArtworkValidator(),
                                        browseLimit: 1024) { url in
            let bytes = try? Data(contentsOf: url)
            started.continuation.finish()
            for await _ in resume.stream {}
            return bytes
        }
        try await store.store(imageData: Self.pngRed, itemID: "album", kind: .album,
                              imageTag: "current", pixelSize: 600, scope: scope)
        let read = Task { await store.lookup(itemID: "album", scope: scope) }
        for await _ in started.stream {}
        try await store.purge(scope: scope)
        resume.continuation.finish()
        #expect(await read.value == .miss)
    }

    @Test func missingPreferredFileFallsBackToOtherSizeImmediately() async throws {
        let root = try makeTempDir("missing-size")
        defer { try? FileManager.default.removeItem(at: root) }
        let scope = AccountScope(session: try makeSession())
        let store = OfflineArtworkStore(rootDirectory: root)
        for size in [240, 600] {
            try await store.store(imageData: Self.pngRed, itemID: "album", kind: .album,
                                  imageTag: "current", pixelSize: size, scope: scope)
        }
        let filename = OfflineArtworkEntry.makeID(itemID: "album", pixelSize: 600) + ".img"
        let files = FileManager.default.enumerator(at: root, includingPropertiesForKeys: nil)
        let url = try #require((files?.allObjects as? [URL])?.first { $0.lastPathComponent == filename })
        try FileManager.default.removeItem(at: url)
        let result = await store.lookup(itemID: "album", scope: scope, expectedTag: "current")
        guard case let .hit(data, entry) = result else { Issue.record("Expected cached thumbnail"); return }
        #expect(entry.pixelSize == 240)
        #expect(data == Self.pngRed)
    }

    // MARK: - 1. Durable Persistence Across Restart & Offline Lookup (session == nil)

    @Test func persistsAlbumAndArtistArtworkAcrossRestartAndResolvesOfflineWithExplicitScope() async throws {
        let tempDir = try makeTempDir("restart")
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let root = tempDir.appendingPathComponent("OfflineArtwork", isDirectory: true)
        let store = OfflineArtworkStore(rootDirectory: root)
        let session = try makeSession()
        let scope = AccountScope(session: session)

        let transport = MockArtworkHTTPTransport { request in
            let url = request.url!
            let path = url.path
            let payload: Data = path.contains("/Items/artist-1/") ? Self.pngBlue : Self.pngRed
            let response = HTTPURLResponse(url: url, statusCode: 200, httpVersion: "HTTP/1.1", headerFields: ["Content-Type": "image/png"])!
            return (payload, response)
        }
        let client = JellyfinClient(transport: transport)

        let targets = [
            OfflineArtworkTarget(kind: .album, itemID: "jf:album-1", imageTag: "tag-alb-1", pixelSize: 600),
            OfflineArtworkTarget(kind: .artist, itemID: "artist-1", imageTag: "tag-art-1", pixelSize: 600)
        ]

        let warmReport = await store.warm(targets: targets, session: session, client: client)
        #expect(try root.resourceValues(forKeys: [.isExcludedFromBackupKey]).isExcludedFromBackup == true)
        #expect(warmReport.fetched == 2)
        #expect(warmReport.failed == 0)
        #expect(transport.requestCount == 2)

        // Verify auth stayed in headers and never in URL query strings.
        for req in transport.requests {
            #expect(req.url?.query?.contains("super-secret-artwork-token") != true)
            #expect(req.value(forHTTPHeaderField: "Authorization")?.contains("super-secret-artwork-token") == true)
        }

        // Simulate app restart offline: brand-new store instance, NO JellyfinSession needed!
        let restartedStore = OfflineArtworkStore(rootDirectory: root)
        let offlineAlbum = await restartedStore.cachedImageDataOffline(
            itemID: "jf:album-1",
            scope: scope,
            expectedTag: "tag-alb-1",
            preferredPixelSize: 600
        )
        let offlineAlbumThumb = await restartedStore.cachedImageDataOffline(
            itemID: "jf:album-1",
            scope: scope,
            expectedTag: "tag-alb-1",
            preferredPixelSize: 240 // downscale fallback from 600px cached copy!
        )
        let offlineArtist = await restartedStore.cachedImageDataOffline(
            itemID: "artist-1",
            scope: scope,
            expectedTag: "tag-art-1",
            preferredPixelSize: 360
        )
        #expect(offlineAlbum == Self.pngRed)
        #expect(offlineAlbumThumb == Self.pngRed)
        #expect(offlineArtist == Self.pngBlue)
    }

    // MARK: - 2. Tag Change Detection & Automatic Refresh on Reconnect

    @Test func refreshesAlbumAndArtistArtworkWhenPrimaryImageTagChangesAndDeletesOldFiles() async throws {
        let tempDir = try makeTempDir("tag-refresh")
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let root = tempDir.appendingPathComponent("OfflineArtwork", isDirectory: true)
        let store = OfflineArtworkStore(rootDirectory: root)
        let session = try makeSession()
        let scope = AccountScope(session: session)

        // Initially save v1 covers for album-1 (both 240 and 600) and artist-1 (600), plus unchanged album-2.
        _ = try await store.store(imageData: Self.pngRed, itemID: "album-1", kind: .album, imageTag: "v1", pixelSize: 240, scope: scope)
        _ = try await store.store(imageData: Self.pngRed, itemID: "album-1", kind: .album, imageTag: "v1", pixelSize: 600, scope: scope)
        _ = try await store.store(imageData: Self.pngRed, itemID: "album-2", kind: .album, imageTag: "steady", pixelSize: 600, scope: scope)
        _ = try await store.store(imageData: Self.pngRed, itemID: "artist-1", kind: .artist, imageTag: "art-v1", pixelSize: 600, scope: scope)

        // Online lookup with new tag reports .staleTag so caller knows to refresh.
        let lookupBefore = await store.lookup(
            itemID: "album-1",
            scope: scope,
            expectedTag: "v2",
            preferredPixelSize: 600,
            allowStaleTag: false
        )
        if case let .staleTag(previousData, entry) = lookupBefore {
            #expect(previousData == Self.pngRed)
            #expect(entry.imageTag == "v1")
        } else {
            Issue.record("Expected .staleTag when primaryImageTag changed")
        }

        // Mock server returns new blue PNG for tag v2 / art-v2.
        let transport = MockArtworkHTTPTransport { request in
            let url = request.url!
            let response = HTTPURLResponse(url: url, statusCode: 200, httpVersion: "HTTP/1.1", headerFields: ["Content-Type": "image/png"])!
            return (Self.pngBlue, response)
        }
        let client = JellyfinClient(transport: transport)

        let syncedAlbums = [
            SyncedAlbum(id: "album-1", title: "Changed", artistName: "Artist", primaryImageTag: "v2"),
            SyncedAlbum(id: "album-2", title: "Unchanged", artistName: "Artist", primaryImageTag: "steady")
        ]
        let syncedArtists = [
            SyncedArtist(id: "artist-1", name: "Artist", primaryImageTag: "art-v2")
        ]

        let report = await store.refreshChangedArtwork(
            albums: syncedAlbums,
            artists: syncedArtists,
            session: session,
            client: client
        )

        #expect(report.refreshedChangedTags >= 2)
        #expect(report.updatedItemIDs.contains("album-1"))
        #expect(report.updatedItemIDs.contains("artist-1"))
        #expect(!report.updatedItemIDs.contains("album-2"))

        // Verify updated covers are returned and unchanged album-2 stayed red.
        let album1After = await store.lookup(itemID: "album-1", scope: scope, expectedTag: "v2", preferredPixelSize: 600)
        if case let .hit(data, entry) = album1After {
            #expect(data == Self.pngBlue)
            #expect(entry.imageTag == "v2")
        } else {
            Issue.record("Expected updated .hit for album-1")
        }

        let artist1After = await store.lookup(itemID: "artist-1", scope: scope, expectedTag: "art-v2", preferredPixelSize: 600)
        if case let .hit(data, entry) = artist1After {
            #expect(data == Self.pngBlue)
            #expect(entry.imageTag == "art-v2")
        } else {
            Issue.record("Expected updated .hit for artist-1")
        }

        let album2After = await store.lookup(itemID: "album-2", scope: scope, expectedTag: "steady", preferredPixelSize: 600)
        if case let .hit(data, _) = album2After {
            #expect(data == Self.pngRed)
        } else {
            Issue.record("Expected unchanged .hit for album-2")
        }
    }

    // MARK: - 3. Warm Downloaded Songs Targets, Skip Up-To-Date & 404 Fallback

    @Test func lateArtistFallbackCannotOverwriteFreshAlbumData() async throws {
        let root = try makeTempDir("late-fallback")
        defer { try? FileManager.default.removeItem(at: root) }
        let store = OfflineArtworkStore(rootDirectory: root)
        let scope = AccountScope(session: try makeSession())
        let original = try await store.store(
            imageData: Self.pngBlue, itemID: "album", kind: .album, imageTag: "current",
            pixelSize: 600, scope: scope
        )
        let fallback = try await store.store(
            imageData: Self.pngRed, itemID: "album", kind: .artist, imageTag: nil,
            pixelSize: 600, scope: scope
        )
        #expect(original != nil)
        #expect(fallback == original)
        let cached = await store.cachedImageDataOffline(itemID: "album", scope: scope, expectedTag: "current")
        #expect(cached == Self.pngBlue)
    }

    @Test func lateTaggedResponseCannotReplaceNewerCoverAcrossBuckets() async throws {
        let directory = try makeTempDir("late-tag")
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = OfflineArtworkStore(rootDirectory: directory)
        let session = try makeSession()
        let scope = AccountScope(session: session)
        let newer = MockArtworkHTTPTransport { request in
            (Self.pngBlue, HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!)
        }
        let older = MockArtworkHTTPTransport { request in
            let report = await store.warm(
                targets: [.init(kind: .album, itemID: "album", imageTag: "new", pixelSize: 600)],
                session: session,
                client: JellyfinClient(transport: newer)
            )
            #expect(report.fetched == 1)
            return (Self.pngRed, HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!)
        }

        let report = await store.warm(
            targets: [.init(kind: .album, itemID: "album", imageTag: "old", pixelSize: 240)],
            session: session,
            client: JellyfinClient(transport: older)
        )
        #expect(report.fetched == 0)
        let restarted = OfflineArtworkStore(rootDirectory: directory)
        #expect(await restarted.cachedImageDataOffline(itemID: "album", scope: scope, expectedTag: "new") == Self.pngBlue)
        #expect(await restarted.stats(for: scope).entryCount == 1)
    }

    @Test func warmDownloadedTargetsSkipsUpToDateAndSupportsFallback() async throws {
        let tempDir = try makeTempDir("warm-downloads")
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let store = OfflineArtworkStore(rootDirectory: tempDir.appendingPathComponent("OfflineArtwork", isDirectory: true))
        let session = try makeSession()
        let scope = AccountScope(session: session)

        let album = Album(
            id: "jf:alb-dl",
            artist: "Clara",
            title: "Downloaded LP",
            year: "2025",
            tracks: [
                Album.Track(number: 1, title: "Song 1", duration: 180, jellyfinID: "trk-1", artist: "Clara"),
                Album.Track(number: 2, title: "Song 2", duration: 200, jellyfinID: "trk-2", artist: "Clara")
            ]
        )
        let library = Library(albums: [album], playlists: [])
        let metadata = BrowseMetadataSnapshot(
            cachedAlbums: [SyncedAlbum(id: "alb-dl", title: "Downloaded LP", artistName: "Clara", primaryImageTag: "t-alb")],
            cachedArtists: [SyncedArtist(id: "art-clara", name: "Clara", primaryImageTag: nil)]
        )

        let targets = OfflineArtworkTarget.targets(
            forDownloadedSongIDs: ["jf:trk-1"],
            in: library,
            metadata: metadata
        )
        #expect(targets.count == 2)
        #expect(targets.contains { $0.kind == .album && $0.itemID == "alb-dl" && $0.imageTag == "t-alb" })
        #expect(targets.contains { $0.kind == .artist && $0.itemID == "art-clara" && $0.fallbackItemID == "alb-dl" })

        // Artist returns 404 -> falls back to alb-dl; album returns 200.
        let transport = MockArtworkHTTPTransport { request in
            let url = request.url!
            if url.path.contains("/Items/art-clara/") {
                return (Data(), HTTPURLResponse(url: url, statusCode: 404, httpVersion: "HTTP/1.1", headerFields: nil)!)
            }
            return (Self.pngRed, HTTPURLResponse(url: url, statusCode: 200, httpVersion: "HTTP/1.1", headerFields: ["Content-Type": "image/png"])!)
        }
        let client = JellyfinClient(transport: transport)

        let first = await store.warm(targets: targets, session: session, client: client, maxConcurrent: 1)
        #expect(first.fetched == 1)
        #expect(first.updatedItemIDs == ["alb-dl"])
        #expect(transport.requestCount == 2)
        #expect(first.failed == 0)

        // Both the primary 404 and the already cached fallback are remembered.
        let requestsBefore = transport.requestCount
        let repeatPass = await store.warm(targets: targets, session: session, client: client)
        #expect(repeatPass.skippedUpToDate == 2)
        #expect(!repeatPass.didUpdateAny)
        #expect(transport.requestCount == requestsBefore)
        let second = await store.warm(
            targets: [OfflineArtworkTarget(kind: .album, itemID: "alb-dl", imageTag: "t-alb", pixelSize: 600)],
            session: session,
            client: client
        )
        #expect(second.skippedUpToDate == 1)
        #expect(second.fetched == 0)
        #expect(transport.requestCount == requestsBefore)

        // Offline artist lookup with fallbackItemID resolves the lead album cover!
        let artistFallback = await store.cachedImageDataOffline(
            itemID: "art-clara",
            fallbackItemID: "alb-dl",
            scope: scope
        )
        #expect(artistFallback == Self.pngRed)
    }

    @Test func artworkCompactionProtectsDownloadsAndLimitsBrowsing() async throws {
        let root = try makeTempDir("artwork-compaction")
        defer { try? FileManager.default.removeItem(at: root) }
        let store = OfflineArtworkStore(rootDirectory: root, browseLimit: Int64(Self.pngRed.count))
        let session = try makeSession()
        let scope = AccountScope(session: session)
        for id in 0..<130 {
            try await store.store(imageData: Self.pngRed, itemID: "image-\(id)", kind: .album, imageTag: "red", pixelSize: 600, scope: scope)
        }
        let restarted = OfflineArtworkStore(rootDirectory: root, browseLimit: Int64(Self.pngRed.count))
        #expect(await restarted.stats(for: scope).entryCount == 130)
        let client = JellyfinClient(transport: MockArtworkHTTPTransport { _ in
            Issue.record("Pinned image is already available")
            throw URLError(.notConnectedToInternet)
        })
        _ = await restarted.refreshChangedArtwork(
            albums: [], artists: [], downloadedTargets: [.init(kind: .album, itemID: "image-0", imageTag: "red")],
            session: session, client: client
        )
        let after = OfflineArtworkStore(rootDirectory: root)
        #expect(await after.stats(for: scope).entryCount <= 2)
        #expect(await after.cachedImageDataOffline(itemID: "image-0", scope: scope) == Self.pngRed)
    }

    // MARK: - 4. Account Isolation, Sign-Out Purge, Validation & Zero Credentials on Disk

    @Test func accountIsolationPurgeCorruptRejectionAndNoCredentialsOnDisk() async throws {
        let tempDir = try makeTempDir("isolation-privacy")
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let root = tempDir.appendingPathComponent("OfflineArtwork", isDirectory: true)
        let store = OfflineArtworkStore(rootDirectory: root)
        let sessionA = try makeSession(serverID: "raw-server-A", userID: "raw-user-A")
        let sessionB = try makeSession(serverID: "raw-server-A", userID: "raw-user-B")
        let scopeA = AccountScope(session: sessionA)
        let scopeB = AccountScope(session: sessionB)

        // Corrupt payload is rejected and never persisted.
        let corrupt = try await store.store(
            imageData: Data("<html>not an image</html>".utf8),
            itemID: "alb-bad",
            kind: .album,
            imageTag: "bad",
            pixelSize: 600,
            scope: scopeA
        )
        #expect(corrupt == nil)

        // Persist valid images for both accounts.
        #expect(try await store.store(imageData: Self.pngRed, itemID: "alb-1", kind: .album, imageTag: "t1", pixelSize: 600, scope: scopeA) != nil)
        #expect(try await store.store(imageData: Self.pngBlue, itemID: "alb-1", kind: .album, imageTag: "t1", pixelSize: 600, scope: scopeB) != nil)

        // Verify strict account isolation.
        #expect(await store.cachedImageDataOffline(itemID: "alb-1", scope: scopeA) == Self.pngRed)
        #expect(await store.cachedImageDataOffline(itemID: "alb-1", scope: scopeB) == Self.pngBlue)

        // Verify zero credentials, hostnames, or raw account IDs exist on disk.
        let forbidden = [
            "super-secret-artwork-token",
            "private-jellyfin.example",
            "raw-server-A",
            "raw-user-A",
            "raw-user-B"
        ]
        let enumerator = FileManager.default.enumerator(at: root, includingPropertiesForKeys: [.isRegularFileKey])
        while let fileURL = enumerator?.nextObject() as? URL {
            let rel = fileURL.path.replacingOccurrences(of: root.path, with: "")
            for secret in forbidden {
                #expect(!rel.contains(secret))
            }
            if (try? fileURL.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true,
               let text = try? String(contentsOf: fileURL, encoding: .utf8) {
                for secret in forbidden {
                    #expect(!text.contains(secret))
                }
            }
        }

        // Purge Account A on sign-out; Account B's artwork must survive.
        try await store.purge(scope: scopeA)
        #expect(await store.cachedImageDataOffline(itemID: "alb-1", scope: scopeA) == nil)
        #expect(await store.stats(for: scopeA).entryCount == 0)
        #expect(await store.cachedImageDataOffline(itemID: "alb-1", scope: scopeB) == Self.pngBlue)
    }
}

extension OfflineArtworkTests {
    @Test func oversizedOriginalIsDecodedAtDisplaySize() throws {
        let context = try #require(CGContext(
            data: nil, width: 1200, height: 600, bitsPerComponent: 8, bytesPerRow: 0,
            space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ))
        let original = try #require(context.makeImage())
        let bytes = NSMutableData()
        let encoder = try #require(CGImageDestinationCreateWithData(bytes, "public.png" as CFString, 1, nil))
        CGImageDestinationAddImage(encoder, original, nil)
        #expect(CGImageDestinationFinalize(encoder))
        let thumbnail = try #require(ArtworkResponse.thumbnail(bytes as Data, pixelSize: 240))
        #expect(thumbnail.width == 240 && thumbnail.height == 120)
    }

    @Test func artworkRejectsDeclaredAndActualOversizeResponses() async throws {
        let request = URLRequest(url: URL(string: "https://music.example.test/cover")!)
        for declared in [true, false] {
            let mock = MockArtworkHTTPTransport { request in
                let length = ArtworkResponse.maxBytes + 1
                let headers = declared ? ["Content-Length": String(length)] : [:]
                let data = declared ? Self.pngRed : Data(count: length)
                return (data, HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: headers)!)
            }
            do {
                _ = try await ArtworkResponse.read(request, using: mock)
                Issue.record("Oversized artwork was accepted")
            } catch let error as URLError {
                #expect(error.code == .dataLengthExceedsMaximum)
            }
        }
        let decoded = try #require(ArtworkResponse.thumbnail(Self.pngRed, pixelSize: 240))
        #expect(decoded.width == 1 && decoded.height == 1)
    }

    @MainActor @Test(.timeLimit(.minutes(1)))
    func diskHitsBypassPendingNetworkArtwork() async {
        let queue = ArtworkLoadQueue<String, Int>(limit: 1)
        var fetching = false
        let miss = Task {
            await queue.load("missing") { release in
                release()
                fetching = true
                try? await Task.sleep(for: .seconds(5))
                fetching = false
                return 1
            }
        }
        while !fetching { await Task.yield() }
        #expect(await queue.load("cached") { 2 } == 2)
        #expect(fetching)
        miss.cancel()
        #expect(await miss.value == nil)
    }

    @MainActor @Test(.timeLimit(.minutes(1)))
    func sharedReadersSurviveWarmRefreshAndScrolling() async throws {
        let queue = ArtworkLoadQueue<String, Int>(limit: 1)
        var runs = 0
        let first = Task {
            await queue.load("album") {
                runs += 1
                if runs == 1 { try? await Task.sleep(for: .seconds(30)) }
                return runs
            }
        }
        while runs == 0 { await Task.yield() }
        var joined = false
        let second = Task {
            joined = true
            return await queue.load("album") { Issue.record("Duplicate load"); return 0 }
        }
        while !joined { await Task.yield() }
        let scrolled = Task {
            await queue.load("other") { Issue.record("Offscreen load started"); return 0 }
        }
        await Task.yield()
        scrolled.cancel()
        first.cancel()
        #expect(await first.value == nil)
        #expect(await scrolled.value == nil)
        queue.invalidate(reload: true) { $0 == "album" }
        #expect(await second.value == 2)
        #expect(runs == 2)

        let departing = Task {
            await queue.load("old") {
                runs += 1
                try? await Task.sleep(for: .seconds(30))
                return 3
            }
        }
        while runs < 3 { await Task.yield() }
        queue.invalidate()
        #expect(await departing.value == nil)
        #expect(await queue.load("new") { 4 } == 4)
    }
}
