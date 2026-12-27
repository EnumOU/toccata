import Foundation
import os
import Testing
@testable import ToccataCore

private struct StalledDownloadTransport: HTTPTransport {
    let chunks: AsyncThrowingStream<Data, any Error>
    static let stagedByteCount = 2_048

    func data(for request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        let playbackInfo = """
        {"PlaySessionId":"test","MediaSources":[{
          "Id":"source","Container":"wav","Size":4096,
          "SupportsDirectPlay":true,"SupportsDirectStream":true,
          "MediaStreams":[{"Type":"Audio","Codec":"pcm_s16le","Channels":2,"SampleRate":44100}]
        }]}
        """
        return (Data(playbackInfo.utf8), response(for: request))
    }

    func stream(for request: URLRequest) async throws -> HTTPResponseChunkStream {
        HTTPResponseChunkStream(response: response(for: request, headers: [
            "Content-Length": "4096", "Content-Type": "audio/wav", "Accept-Ranges": "bytes"
        ]), chunks: chunks)
    }

    private func response(for request: URLRequest, headers: [String: String]? = nil) -> HTTPURLResponse {
        HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: "HTTP/1.1", headerFields: headers)!
    }
}

struct SignOutDurableStateTests {
    @Test("Sign-out cancels a staged HTTP download and removes WidgetKit data before the next account", .timeLimit(.minutes(1)))
    func signOutDuringDurableTransfer() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }

        let (chunks, body) = AsyncThrowingStream<Data, any Error>.makeStream()
        let bodyWasCancelled = OSAllocatedUnfairLock(initialState: false)
        body.onTermination = { result in
            if case .cancelled = result { bodyWasCancelled.withLock { $0 = true } }
        }
        defer { body.finish() }
        body.yield(Data(repeating: 0, count: StalledDownloadTransport.stagedByteCount))

        let manager = DownloadTransferManager(
            client: JellyfinClient(transport: StalledDownloadTransport(chunks: chunks)),
            rootDirectory: root.appendingPathComponent("downloads"),
            qualityStore: DownloadQualityStore(keyValueStore: InMemoryAccountKeyValueStore()),
            configuration: DownloadTransferConfiguration(
                maxConcurrentDownloads: 1, recoveryPolicy: .none
            )
        )
        let session = JellyfinSession(
            serverAddress: try JellyfinServerAddress(rawString: "https://fixture.invalid"),
            serverID: "server", serverName: "Fixture", serverVersion: "12.4",
            userID: "alice", userName: "Alice", accessToken: "fake-token",
            deviceID: "test-device", deviceName: "Fixture"
        )
        let scope = AccountScope(session: session)
        let nextScope = AccountScope(serverID: session.serverID, userID: "bob")
        let tracker = SessionEpochTracker()
        let token = tracker.activate(scope: scope)
        let widgets = NowPlayingWidgetSnapshotStore(directoryURL: root.appendingPathComponent("widget"), epochTracker: tracker)
        let extensionReader = NowPlayingWidgetSnapshotStore(directoryURL: widgets.directoryURL)
        let snapshot = NowPlayingWidgetSnapshot(
            accountStorageKey: scope.storageKey, sessionEpoch: token.epoch,
            trackID: "track", trackTitle: "Alice’s Track", artistName: "Artist", albumTitle: "Album",
            duration: 60, elapsed: 3, playbackState: .playing
        )
        try #require(widgets.publish(snapshot, writeGuard: .authenticated(token)))
        #expect(extensionReader.loadSnapshot()?.trackTitle == snapshot.trackTitle)

        let key = try #require(DownloadAccountKey(scope: scope))
        let nextKey = try #require(DownloadAccountKey(scope: nextScope))
        let nextDirectory = manager.storage.accountDirectory(for: nextKey)
        try FileManager.default.createDirectory(at: nextDirectory, withIntermediateDirectories: true)
        let nextAccountMarker = nextDirectory.appendingPathComponent("other-account")
        try Data([42]).write(to: nextAccountMarker)

        await manager.attachSession(session)
        let summaries = manager.makeSummaryStream()
        await manager.enqueue(JellyfinTrack(
            id: "track", title: "Alice’s Track", artist: "Artist", albumID: "album", albumTitle: "Album",
            productionYear: nil, discNumber: 1, trackNumber: 1, durationSeconds: 60,
            mediaSourceID: "source", container: "wav", codec: "pcm_s16le", sizeBytes: 4_096
        ))
        for await summary in summaries {
            try #require(summary.failedCount == 0, "Mock download failed to reach the staging phase")
            if summary.totalPendingBytesReceived == StalledDownloadTransport.stagedByteCount { break }
        }
        let transfer = try #require(manager.currentSummary().transfers.first)
        #expect(transfer.state == .downloading)
        let stagingName = try #require(transfer.stagingFileName)
        let stagingURL = try manager.storage.stagingFileURL(relativeFileName: stagingName, for: key)
        #expect(try Data(contentsOf: stagingURL).count == StalledDownloadTransport.stagedByteCount)
        #expect(FileManager.default.fileExists(atPath: manager.storage.manifestURL(for: key).path))

        let coordinator = SignOutCoordinator(epochTracker: tracker, hooks: SignOutHooks(
            cancelActiveTransfers: { try await manager.handleSignOut(purgeScope: $0) },
            clearWidgetState: { _ in widgets.clearAll() }
        ))
        let report = await coordinator.signOut()
        #expect(report.stepResults.contains(.init(step: .cancelTransfers, outcome: .succeeded)))
        #expect(report.stepResults.contains(.init(step: .clearWidgetState, outcome: .succeeded)))
        #expect(bodyWasCancelled.withLock { $0 })
        #expect(manager.currentSummary() == .empty)
        #expect(!FileManager.default.fileExists(atPath: manager.storage.accountDirectory(for: key).path))
        #expect(!widgets.hasPersistedArtifacts())
        #expect(extensionReader.loadSnapshot() == nil)
        #expect(!widgets.publish(snapshot, writeGuard: .authenticated(token)))

        tracker.activate(scope: nextScope)
        await manager.activateScope(nextScope)
        #expect(manager.currentSummary().scope == nextScope)
        #expect(manager.currentSummary().transfers.isEmpty)
        #expect(manager.availableItemIDs.isEmpty)
        #expect(try Data(contentsOf: nextAccountMarker) == Data([42]))
        #expect(extensionReader.loadSnapshot(expectedAccountStorageKey: nextScope.storageKey, requireMatchingAccountKey: true) == nil)
    }
}
