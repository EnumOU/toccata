import AVFAudio
import Foundation
import os
import Testing
@testable import ToccataCore

// MARK: - Test Support Helpers

private final class DownloadTestHTTPTransport: HTTPTransport, @unchecked Sendable {
    typealias DataHandler = @Sendable (URLRequest, Int) async throws -> (Data, HTTPURLResponse)
    typealias StreamHandler = @Sendable (URLRequest, Int) async throws -> HTTPResponseChunkStream

    private let lock = NSLock()
    private var _dataRequests: [URLRequest] = []
    private var _streamRequests: [URLRequest] = []
    private var _activeStreams = 0
    private var _maxConcurrentStreams = 0
    private let dataHandler: DataHandler
    private let streamHandler: StreamHandler

    var dataRequests: [URLRequest] { lock.withLock { _dataRequests } }
    var streamRequests: [URLRequest] { lock.withLock { _streamRequests } }
    var maxConcurrentStreams: Int { lock.withLock { _maxConcurrentStreams } }

    init(
        dataHandler: @escaping DataHandler,
        streamHandler: @escaping StreamHandler
    ) {
        self.dataHandler = dataHandler
        self.streamHandler = streamHandler
    }

    func recordStreamEnter() {
        lock.withLock {
            _activeStreams += 1
            if _activeStreams > _maxConcurrentStreams {
                _maxConcurrentStreams = _activeStreams
            }
        }
    }

    func recordStreamExit() {
        lock.withLock {
            _activeStreams = max(0, _activeStreams - 1)
        }
    }

    func data(for request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        let index: Int = lock.withLock {
            let i = _dataRequests.count
            _dataRequests.append(request)
            return i
        }
        return try await dataHandler(request, index)
    }

    func stream(for request: URLRequest) async throws -> HTTPResponseChunkStream {
        let index: Int = lock.withLock {
            let i = _streamRequests.count
            _streamRequests.append(request)
            return i
        }
        return try await streamHandler(request, index)
    }
}

private actor AsyncGate {
    private var opened = false
    private var waiters: [CheckedContinuation<Void, Never>] = []

    func wait() async {
        if opened { return }
        await withCheckedContinuation { continuation in
            if opened {
                continuation.resume()
            } else {
                waiters.append(continuation)
            }
        }
    }

    func open() {
        guard !opened else { return }
        opened = true
        let pending = waiters
        waiters.removeAll()
        for waiter in pending {
            waiter.resume()
        }
    }
}

private final class CallbackRecorder: Sendable {
    private let lock = OSAllocatedUnfairLock(initialState: [Set<String>]())

    func record(_ ids: Set<String>) {
        lock.withLock { $0.append(ids) }
    }

    var snapshots: [Set<String>] {
        lock.withLock { $0 }
    }
}

private enum DownloadAudioFixtureFactory {
    static func makeTranscodedAAC(in directory: URL) throws -> Data {
        let url = directory.appendingPathComponent("transcode.aac")
        try DeterministicAudioFileWriter.write(format: .aacADTS, to: url, frameCount: 44_100)
        return try Data(contentsOf: url)
    }

    static func makeTempDirectory(_ label: String) throws -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("toccata-dl-\(label)-\(UUID().uuidString.prefix(8))", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    static func makeWAVData(
        sampleRate: Double = 44_100,
        channels: Int = 2,
        frameCount: Int = 8_820,
        frequency: Double = 440.0
    ) throws -> Data {
        let dir = try makeTempDirectory("wav")
        defer { try? FileManager.default.removeItem(at: dir) }
        let url = dir.appendingPathComponent("tone.wav")

        let format = AVAudioFormat(
            commonFormat: .pcmFormatFloat32,
            sampleRate: sampleRate,
            channels: AVAudioChannelCount(channels),
            interleaved: false
        )!
        let settings: [String: Any] = [
            AVFormatIDKey: kAudioFormatLinearPCM,
            AVSampleRateKey: sampleRate,
            AVNumberOfChannelsKey: channels,
            AVLinearPCMBitDepthKey: 16,
            AVLinearPCMIsFloatKey: false,
            AVLinearPCMIsBigEndianKey: false,
            AVLinearPCMIsNonInterleaved: false
        ]
        do {
            let file = try AVAudioFile(
                forWriting: url,
                settings: settings,
                commonFormat: .pcmFormatFloat32,
                interleaved: false
            )
            let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(frameCount))!
            buffer.frameLength = AVAudioFrameCount(frameCount)
            let channelData = buffer.floatChannelData!
            let twoPiOverSR = 2.0 * Double.pi * frequency / sampleRate
            for ch in 0..<channels {
                for frame in 0..<frameCount {
                    channelData[ch][frame] = Float(sin(twoPiOverSR * Double(frame))) * 0.25
                }
            }
            try file.write(from: buffer)
        }
        return try Data(contentsOf: url)
    }

    static func makeFLACData(
        sampleRate: Double = 44_100,
        channels: Int = 2,
        frameCount: Int = 8_820
    ) throws -> Data {
        let dir = try makeTempDirectory("flac")
        defer { try? FileManager.default.removeItem(at: dir) }
        let url = dir.appendingPathComponent("tone.flac")

        let format = AVAudioFormat(
            commonFormat: .pcmFormatFloat32,
            sampleRate: sampleRate,
            channels: AVAudioChannelCount(channels),
            interleaved: false
        )!
        let settings: [String: Any] = [
            AVFormatIDKey: kAudioFormatFLAC,
            AVSampleRateKey: sampleRate,
            AVNumberOfChannelsKey: channels
        ]
        do {
            let file = try AVAudioFile(
                forWriting: url,
                settings: settings,
                commonFormat: .pcmFormatFloat32,
                interleaved: false
            )
            let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(frameCount))!
            buffer.frameLength = AVAudioFrameCount(frameCount)
            let channelData = buffer.floatChannelData!
            let twoPiOverSR = 2.0 * Double.pi * 523.25 / sampleRate
            for ch in 0..<channels {
                for frame in 0..<frameCount {
                    channelData[ch][frame] = Float(sin(twoPiOverSR * Double(frame))) * 0.2
                }
            }
            try file.write(from: buffer)
        }
        return try Data(contentsOf: url)
    }

    static func makeSession(
        address: String = "https://primary.jellyfin.invalid",
        serverID: String = "srv-alpha-1111",
        userID: String = "usr-alice-2222",
        token: String = "secret-access-token-xyz"
    ) throws -> JellyfinSession {
        JellyfinSession(
            serverAddress: try JellyfinServerAddress(rawString: address),
            serverID: serverID,
            serverName: "Test Jellyfin",
            serverVersion: "10.10.0",
            userID: userID,
            userName: "Alice",
            accessToken: token,
            deviceID: "dev-test-1",
            deviceName: "Test Mac"
        )
    }

    static func makeTrack(
        id: String,
        title: String = "Test Track",
        artist: String = "Test Artist",
        albumID: String = "album-1",
        albumTitle: String = "Test Album",
        container: String = "wav",
        codec: String = "pcm_s16le",
        bitrate: Int = 1_411_200,
        sampleRate: Int = 44_100,
        channels: Int = 2,
        sizeBytes: Int64? = nil,
        durationSeconds: Double = 0.2
    ) -> JellyfinTrack {
        JellyfinTrack(
            id: id,
            title: title,
            artist: artist,
            albumID: albumID,
            albumTitle: albumTitle,
            productionYear: 2026,
            discNumber: 1,
            trackNumber: 1,
            durationSeconds: durationSeconds,
            mediaSourceID: "ms-\(id)",
            container: container,
            codec: codec,
            bitrate: bitrate,
            sampleRate: sampleRate,
            channels: channels,
            sizeBytes: sizeBytes
        )
    }

    static func makePlaybackInfoJSON(
        itemID: String,
        container: String = "wav",
        codec: String = "pcm_s16le",
        bitrate: Int = 1_411_200,
        size: Int64? = nil,
        supportsDirectPlay: Bool = true,
        supportsTranscoding: Bool = true,
        transcodingURL: String? = nil,
        transcodingContainer: String? = nil,
        errorCode: String? = nil
    ) -> Data {
        var source: [String: Any] = [
            "Id": "ms-\(itemID)",
            "Container": container,
            "Bitrate": bitrate,
            "SupportsDirectPlay": supportsDirectPlay,
            "SupportsDirectStream": supportsDirectPlay,
            "SupportsTranscoding": supportsTranscoding,
            "MediaStreams": [
                [
                    "Type": "Audio",
                    "Codec": codec,
                    "BitRate": bitrate,
                    "SampleRate": 44_100,
                    "Channels": 2
                ]
            ]
        ]
        if let size { source["Size"] = size }
        if let transcodingURL { source["TranscodingUrl"] = transcodingURL }
        if let transcodingContainer { source["TranscodingContainer"] = transcodingContainer }

        var payload: [String: Any] = [
            "PlaySessionId": "ps-\(itemID)",
            "MediaSources": [source]
        ]
        if let errorCode { payload["ErrorCode"] = errorCode }
        return try! JSONSerialization.data(withJSONObject: payload)
    }

    static func chunkedStream(
        data: Data,
        url: URL,
        statusCode: Int = 200,
        headers: [String: String] = [:],
        chunkSize: Int = 2048,
        delayPerChunkNanoseconds: UInt64 = 0,
        onStart: (@Sendable () -> Void)? = nil,
        onFinish: (@Sendable () -> Void)? = nil
    ) -> HTTPResponseChunkStream {
        let response = HTTPURLResponse(
            url: url,
            statusCode: statusCode,
            httpVersion: "HTTP/1.1",
            headerFields: headers
        )!
        let stream = AsyncThrowingStream<Data, Error> { continuation in
            let task = Task {
                onStart?()
                var offset = 0
                while offset < data.count && !Task.isCancelled {
                    let end = min(offset + chunkSize, data.count)
                    continuation.yield(data.subdata(in: offset..<end))
                    offset = end
                    if delayPerChunkNanoseconds > 0 {
                        try? await Task.sleep(nanoseconds: delayPerChunkNanoseconds)
                    }
                }
                // Close the measured interval before waking the consumer. It
                // can start the next transfer as soon as finish() is called.
                onFinish?()
                continuation.finish(throwing: Task.isCancelled ? CancellationError() : nil)
            }
            continuation.onTermination = { _ in
                task.cancel()
            }
        }
        return HTTPResponseChunkStream(response: response, chunks: stream)
    }
}

// MARK: - Test Suite

@Suite("Durable Offline Downloads & Recoverable Transfer Queue")
struct DownloadTransferTests {

    @Test("Background playback resumes expired workers and releases finite execution time")
    func backgroundAudioExecution() throws {
        var policy = DownloadBackgroundPolicy()
        let scope = AccountScope(session: try DownloadAudioFixtureFactory.makeSession())
        guard case let .begin(first)? = policy.update(isForeground: false, activeScope: scope).first else {
            Issue.record("Missing background request")
            return
        }
        #expect(policy.expire(first) == [.end, .pause])
        #expect(policy.update(isForeground: false, activeScope: scope, audioPlaying: true) == [.resume])
        #expect(policy.update(isForeground: false, activeScope: scope, audioPlaying: true).isEmpty)
        guard case let .begin(second)? = policy.update(isForeground: false, activeScope: scope).first else {
            Issue.record("Missing request after playback paused")
            return
        }
        #expect(policy.update(isForeground: false, activeScope: scope, audioPlaying: true) == [.end])
        #expect(policy.expire(second).isEmpty)
    }

    @Test("Execution requests end with the worker or account")
    func backgroundExecutionPolicy() throws {
        var policy = DownloadBackgroundPolicy()
        let a = AccountScope(session: try DownloadAudioFixtureFactory.makeSession())
        let b = AccountScope(session: try DownloadAudioFixtureFactory.makeSession(userID: "different"))
        #expect(policy.update(isForeground: true, activeScope: a).isEmpty)
        #expect(policy.update(isForeground: false, activeScope: nil).isEmpty)
        guard case let .begin(first)? = policy.update(isForeground: false, activeScope: a).first else {
            Issue.record("Missing background request")
            return
        }
        #expect(policy.update(isForeground: false, activeScope: a).isEmpty)
        let switched = policy.update(isForeground: false, activeScope: b)
        guard case let .begin(second)? = switched.last else {
            Issue.record("Missing second account request")
            return
        }
        #expect(switched == [.end, .begin(second)])
        #expect(policy.expire(first).isEmpty)
        #expect(policy.expire(second) == [.end, .pause])
        #expect(policy.expire(second).isEmpty)
        #expect(policy.update(isForeground: false, activeScope: a).isEmpty)
        #expect(policy.update(isForeground: true, activeScope: nil) == [.resume])
        #expect(policy.update(isForeground: true, activeScope: a).isEmpty)
        _ = policy.update(isForeground: false, activeScope: a)
        #expect(policy.update(isForeground: false, activeScope: nil) == [.end])
        _ = policy.update(isForeground: false, activeScope: a)
        #expect(policy.update(isForeground: true, activeScope: a) == [.end])
    }

    @Test("Expiration blocks workers across account switches until foreground", .timeLimit(.minutes(1)))
    func foregroundResumesOnlyCurrentAccount() async throws {
        let rootDir = try DownloadAudioFixtureFactory.makeTempDirectory("expired")
        defer { try? FileManager.default.removeItem(at: rootDir) }
        let audio = try DownloadAudioFixtureFactory.makeWAVData(frameCount: 8_820)
        let transport = DownloadTestHTTPTransport(
            dataHandler: { request, _ in
                let url = request.url!
                let id = url.pathComponents.dropLast().last ?? ""
                return (DownloadAudioFixtureFactory.makePlaybackInfoJSON(itemID: id, size: Int64(audio.count)),
                        HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil)!)
            },
            streamHandler: { request, _ in
                return DownloadAudioFixtureFactory.chunkedStream(
                    data: audio, url: request.url!, headers: ["Content-Type": "audio/wav", "Content-Length": String(audio.count)]
                )
            }
        )
        let manager = DownloadTransferManager(
            client: JellyfinClient(transport: transport), rootDirectory: rootDir,
            qualityStore: DownloadQualityStore(keyValueStore: InMemoryAccountKeyValueStore()),
            configuration: DownloadTransferConfiguration(maxConcurrentDownloads: 1, recoveryPolicy: .none)
        )
        let a = try DownloadAudioFixtureFactory.makeSession()
        let b = try DownloadAudioFixtureFactory.makeSession(userID: "different")
        await manager.attachSession(a)
        await manager.setBackgroundExecutionExpired(true)
        await manager.enqueue(DownloadAudioFixtureFactory.makeTrack(id: "old", sizeBytes: Int64(audio.count)))
        #expect(manager.currentSummary().queuedCount == 1)
        await manager.attachSession(b)
        await manager.enqueue(DownloadAudioFixtureFactory.makeTrack(id: "new", sizeBytes: Int64(audio.count)))
        #expect(manager.currentSummary().queuedCount == 1)
        #expect(transport.streamRequests.isEmpty)
        await manager.setBackgroundExecutionExpired(false)
        await manager.waitUntilIdle()
        #expect(manager.availableItemIDs == ["new"])
        await manager.attachSession(a)
        await manager.waitUntilIdle()
        #expect(manager.availableItemIDs == ["old"])
    }

    enum QueueFailure: CaseIterable, Sendable {
        case unauthorized, cocoaFull, posixFull, disconnected
    }

    @Test(arguments: QueueFailure.allCases)
    func queueWideFailureStopsNewWorkers(_ failure: QueueFailure) async throws {
        let rootDir = try DownloadAudioFixtureFactory.makeTempDirectory("queue-failure")
        defer { try? FileManager.default.removeItem(at: rootDir) }
        let transport = DownloadTestHTTPTransport(
            dataHandler: { request, _ in
                let url = request.url!
                let itemID = url.pathComponents.dropLast().last ?? ""
                return (DownloadAudioFixtureFactory.makePlaybackInfoJSON(itemID: itemID),
                        HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil)!)
            },
            streamHandler: { request, _ in
                switch failure {
                case .unauthorized:
                    let response = HTTPURLResponse(url: request.url!, statusCode: 401, httpVersion: nil, headerFields: nil)!
                    return HTTPResponseChunkStream(response: response, chunks: AsyncThrowingStream { $0.finish() })
                case .cocoaFull: throw CocoaError(.fileWriteOutOfSpace)
                case .posixFull: throw POSIXError(.ENOSPC)
                case .disconnected: throw URLError(.notConnectedToInternet)
                }
            }
        )
        let manager = DownloadTransferManager(
            client: JellyfinClient(transport: transport),
            rootDirectory: rootDir,
            qualityStore: DownloadQualityStore(keyValueStore: InMemoryAccountKeyValueStore()),
            configuration: DownloadTransferConfiguration(maxConcurrentDownloads: 1, recoveryPolicy: .fastForTests)
        )
        try await manager.attachSession(DownloadAudioFixtureFactory.makeSession())
        await manager.enqueue((0..<20).map { DownloadAudioFixtureFactory.makeTrack(id: "track-\($0)") })
        await manager.waitUntilIdle()
        let summary = manager.currentSummary()
        #expect(summary.queuedCount == 0)
        #expect(summary.transfer(forItemID: "track-19")?.failure != nil)
        if failure == .disconnected {
            #expect(summary.waitingForConnectionCount == 20)
            #expect(Set(transport.streamRequests.map { $0.url?.path }).count == 1)
        } else {
            #expect(transport.streamRequests.count == 1)
            #expect(summary.failedCount == 20)
            if failure != .unauthorized {
                #expect(summary.transfers.allSatisfy { $0.failure?.kind == .storageError })
            }
        }
    }

    @Test("Switching accounts rejects ambiguous enqueues and resumes the receiving account", .timeLimit(.minutes(1)))
    func scopeChangeHandoff() async throws {
        let rootDir = try DownloadAudioFixtureFactory.makeTempDirectory("scope-handoff")
        defer { try? FileManager.default.removeItem(at: rootDir) }
        let started = AsyncGate()
        let draining = AsyncGate()
        let release = AsyncGate()
        let audio = try DownloadAudioFixtureFactory.makeWAVData(frameCount: 8_820)
        let transport = DownloadTestHTTPTransport(
            dataHandler: { request, _ in
                let url = request.url!
                let id = url.pathComponents.dropLast().last ?? ""
                return (DownloadAudioFixtureFactory.makePlaybackInfoJSON(itemID: id, size: Int64(audio.count)),
                        HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil)!)
            },
            streamHandler: { request, index in
                if index == 0 {
                    await withTaskCancellationHandler {
                        await started.open()
                        await release.wait()
                    } onCancel: {
                        Task { await draining.open() }
                    }
                    throw CancellationError()
                }
                return DownloadAudioFixtureFactory.chunkedStream(
                    data: audio, url: request.url!, headers: ["Content-Type": "audio/wav", "Content-Length": String(audio.count)]
                )
            }
        )
        let manager = DownloadTransferManager(
            client: JellyfinClient(transport: transport), rootDirectory: rootDir,
            qualityStore: DownloadQualityStore(keyValueStore: InMemoryAccountKeyValueStore()),
            configuration: DownloadTransferConfiguration(maxConcurrentDownloads: 1, recoveryPolicy: .none)
        )
        let a = try DownloadAudioFixtureFactory.makeSession()
        let b = try DownloadAudioFixtureFactory.makeSession(userID: "different")
        let scope = AccountScope(session: b)
        await manager.activateScope(scope)
        await manager.enqueue(DownloadAudioFixtureFactory.makeTrack(id: "next", sizeBytes: Int64(audio.count)))
        await manager.attachSession(a)
        await manager.enqueue(DownloadAudioFixtureFactory.makeTrack(id: "old", sizeBytes: Int64(audio.count)))
        await started.wait()
        let attach = Task { await manager.attachSession(b) }
        await draining.wait()
        let ambiguous = await manager.enqueue(DownloadAudioFixtureFactory.makeTrack(id: "ambiguous"))
        #expect(ambiguous.enqueuedItemIDs.isEmpty)
        let scoped = Task {
            let item = DownloadAudioFixtureFactory.makeTrack(id: "scoped", sizeBytes: Int64(audio.count))
            return await manager.enqueue([item], for: scope)
        }
        let waiter = Task { await manager.activateScope(scope) }
        await Task.yield()
        await release.open()
        await attach.value
        await waiter.value
        #expect(await scoped.value.enqueuedItemIDs == ["scoped"])
        await manager.waitUntilIdle()
        #expect(manager.availableItemIDs == ["next", "scoped"])
        await manager.activateScope(AccountScope(session: a))
        #expect(manager.currentSummary().transfer(forItemID: "ambiguous") == nil)
    }

    @Test("Direct WAV and FLAC downloads stream to disk, validate with CoreAudio, publish atomically, and play via LocalFileAudioDecoder")
    func directDownloadsValidatePublishAndPlay() async throws {
        let rootDir = try DownloadAudioFixtureFactory.makeTempDirectory("direct-play")
        defer { try? FileManager.default.removeItem(at: rootDir) }

        let wavData = try DownloadAudioFixtureFactory.makeWAVData(frameCount: 8_820)
        let flacData = try DownloadAudioFixtureFactory.makeFLACData(frameCount: 8_820)
        let payloads: [String: (Data, String, String)] = [
            "track-wav": (wavData, "wav", "audio/wav"),
            "track-flac": (flacData, "flac", "audio/flac")
        ]

        let firstChunkGate = AsyncGate()
        let firstChunkSent = AsyncGate()

        let transport = DownloadTestHTTPTransport(
            dataHandler: { request, _ in
                let url = request.url!
                let itemID = url.pathComponents.dropLast().last ?? ""
                let (data, container, _) = payloads[itemID]!
                let codec = container == "flac" ? "flac" : "pcm_s16le"
                let json = DownloadAudioFixtureFactory.makePlaybackInfoJSON(
                    itemID: itemID,
                    container: container,
                    codec: codec,
                    size: Int64(data.count)
                )
                let resp = HTTPURLResponse(url: url, statusCode: 200, httpVersion: "HTTP/1.1", headerFields: nil)!
                return (json, resp)
            },
            streamHandler: { request, _ in
                let url = request.url!
                let itemID = url.pathComponents.dropLast().last ?? ""
                let (data, _, mime) = payloads[itemID]!
                let headers = [
                    "Content-Length": "\(data.count)",
                    "Content-Type": mime,
                    "Accept-Ranges": "bytes"
                ]
                let response = HTTPURLResponse(url: url, statusCode: 200, httpVersion: "HTTP/1.1", headerFields: headers)!
                let chunks = AsyncThrowingStream<Data, Error> { continuation in
                    Task {
                        let mid = data.count / 2
                        continuation.yield(data.subdata(in: 0..<mid))
                        if itemID == "track-wav" {
                            await firstChunkSent.open()
                            await firstChunkGate.wait()
                        }
                        continuation.yield(data.subdata(in: mid..<data.count))
                        continuation.finish()
                    }
                }
                return HTTPResponseChunkStream(response: response, chunks: chunks)
            }
        )

        let client = JellyfinClient(transport: transport)
        let qualityStore = DownloadQualityStore(keyValueStore: InMemoryAccountKeyValueStore())
        let callbackRecorder = CallbackRecorder()
        let manager = DownloadTransferManager(
            client: client,
            rootDirectory: rootDir,
            qualityStore: qualityStore,
            configuration: DownloadTransferConfiguration(maxConcurrentDownloads: 2, recoveryPolicy: .fastForTests),
            onDownloadedItemIDsChanged: { ids in callbackRecorder.record(ids) }
        )

        let session = try DownloadAudioFixtureFactory.makeSession()
        await manager.attachSession(session)

        let wavTrack = DownloadAudioFixtureFactory.makeTrack(
            id: "track-wav",
            title: "Wave Piece",
            container: "wav",
            codec: "pcm_s16le",
            sizeBytes: Int64(wavData.count)
        )
        let flacTrack = DownloadAudioFixtureFactory.makeTrack(
            id: "track-flac",
            title: "FLAC Piece",
            container: "flac",
            codec: "flac",
            sizeBytes: Int64(flacData.count)
        )

        let enqueueResult = await manager.enqueue([wavTrack, flacTrack])
        #expect(enqueueResult.enqueuedItemIDs == ["track-wav", "track-flac"])

        // While track-wav is mid-stream, it MUST NOT be published or synchronously resolvable!
        await firstChunkSent.wait()
        #expect(manager.downloadedFileURL(forItemID: "track-wav") == nil)
        #expect(!manager.availableItemIDs.contains("track-wav"))

        await firstChunkGate.open()
        await manager.waitUntilIdle()

        // Both tracks should now be validated, atomically published, and synchronously resolvable.
        #expect(manager.availableItemIDs == Set(["track-wav", "track-flac"]))
        #expect(manager.currentSummary().availableSongIDs == ["jf:track-wav", "jf:track-flac"])
        #expect(manager.currentSummary().completedCount == 2)
        #expect(manager.currentSummary().pendingCount == 0)
        #expect(manager.currentSummary().totalDownloadedBytes == Int64(wavData.count + flacData.count))
        #expect(callbackRecorder.snapshots.last == Set(["track-wav", "track-flac"]))

        let wavURL = try #require(manager.downloadedFileURL(forItemID: "track-wav"))
        let flacURL = try #require(manager.downloadedFileURL(forItemID: "track-flac"))
        #expect(wavURL.pathExtension == "wav")
        #expect(flacURL.pathExtension == "flac")

        // Verify staging directory is completely clean after atomic publish.
        let accountKey = try #require(DownloadAccountKey(session: session))
        let stagingContents = (try? FileManager.default.contentsOfDirectory(
            atPath: manager.storage.stagingDirectory(for: accountKey).path
        )) ?? []
        #expect(stagingContents.isEmpty)

        // Prove real playability through ToccataCore's LocalFileAudioDecoder.
        let wavDecoder = try LocalFileAudioDecoder(url: wavURL)
        let wavBuffer = try #require(try wavDecoder.readNextBuffer(frameCapacity: 2048))
        #expect(wavBuffer.frameLength > 0)

        let flacDecoder = try LocalFileAudioDecoder(url: flacURL)
        let flacBuffer = try #require(try flacDecoder.readNextBuffer(frameCapacity: 2048))
        #expect(flacBuffer.frameLength > 0)
    }

    @Test("Progress is time-limited during large bursts and never checkpoints the manifest")
    func progressDuringBurst() async throws {
        let rootDir = try DownloadAudioFixtureFactory.makeTempDirectory("progress")
        defer { try? FileManager.default.removeItem(at: rootDir) }
        let audio = try DownloadAudioFixtureFactory.makeWAVData(frameCount: 44_100)
        let size = Int64(audio.count)
        let chunkSize = 32 * 1024
        let consumed = AsyncGate()
        let resume = AsyncGate()
        let offset = OSAllocatedUnfairLock(initialState: 0)
        let transport = DownloadTestHTTPTransport(
            dataHandler: { request, _ in
                let json = DownloadAudioFixtureFactory.makePlaybackInfoJSON(
                    itemID: "burst", container: "wav", codec: "pcm_s16le", size: size
                )
                return (json, HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!)
            },
            streamHandler: { request, _ in
                let response = HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil,
                    headerFields: ["Content-Type": "audio/wav", "Content-Length": String(size)])!
                let chunks = AsyncThrowingStream<Data, Error>(unfolding: {
                    let start = offset.withLock { value in
                        defer { value += chunkSize }
                        return value
                    }
                    guard start < audio.count else { return nil }
                    if start == 4 * chunkSize {
                        await consumed.open()
                        await resume.wait()
                    }
                    return audio.subdata(in: start..<min(start + chunkSize, audio.count))
                })
                return HTTPResponseChunkStream(response: response, chunks: chunks)
            }
        )
        let manager = DownloadTransferManager(
            client: JellyfinClient(transport: transport), rootDirectory: rootDir,
            qualityStore: DownloadQualityStore(keyValueStore: InMemoryAccountKeyValueStore()),
            configuration: DownloadTransferConfiguration(progressReportIntervalSeconds: 60)
        )
        let session = try DownloadAudioFixtureFactory.makeSession()
        let key = try #require(DownloadAccountKey(scope: AccountScope(session: session)))
        await manager.attachSession(session)
        await manager.enqueue(DownloadAudioFixtureFactory.makeTrack(id: "burst", sizeBytes: size))
        await consumed.wait()
        let summary = manager.currentSummary()
        let manifest = try? manager.storage.loadManifest(for: key)
        await resume.open()
        await manager.waitUntilIdle()

        #expect(summary.transfers.first?.bytesReceived == Int64(chunkSize))
        #expect(summary.totalPendingBytesReceived == Int64(chunkSize))
        #expect(summary.overallPendingProgress == Double(chunkSize) / Double(size))
        #expect(manifest?.transfers.first?.bytesReceived == 0)
        #expect(manager.availableItemIDs == ["burst"])
        #expect(manager.currentSummary().totalDownloadedBytes == size)
    }

    @Test("Concurrent track, album and playlist enqueueing respects concurrency cap and deduplicates overlapping raw item IDs")
    func concurrencyCapAndDuplicateAvoidance() async throws {
        let rootDir = try DownloadAudioFixtureFactory.makeTempDirectory("concurrency")
        defer { try? FileManager.default.removeItem(at: rootDir) }

        let wavData = try DownloadAudioFixtureFactory.makeWAVData(frameCount: 4_410)
        let startStreams = AsyncGate()
        let streamHitsByItem = OSAllocatedUnfairLock(initialState: [String: Int]())

        final class TransportHolder: @unchecked Sendable {
            var transport: DownloadTestHTTPTransport?
        }
        let holder = TransportHolder()

        let transport = DownloadTestHTTPTransport(
            dataHandler: { request, _ in
                let url = request.url!
                let itemID = url.pathComponents.dropLast().last ?? ""
                let json = DownloadAudioFixtureFactory.makePlaybackInfoJSON(
                    itemID: itemID,
                    container: "wav",
                    codec: "pcm_s16le",
                    size: Int64(wavData.count)
                )
                return (json, HTTPURLResponse(url: url, statusCode: 200, httpVersion: "HTTP/1.1", headerFields: nil)!)
            },
            streamHandler: { request, _ in
                await startStreams.wait()
                let url = request.url!
                let itemID = url.pathComponents.dropLast().last ?? ""
                streamHitsByItem.withLock { $0[itemID, default: 0] += 1 }
                return DownloadAudioFixtureFactory.chunkedStream(
                    data: wavData,
                    url: url,
                    headers: [
                        "Content-Length": "\(wavData.count)",
                        "Content-Type": "audio/wav",
                        "Accept-Ranges": "bytes"
                    ],
                    chunkSize: 2048,
                    delayPerChunkNanoseconds: 8_000_000,
                    onStart: { holder.transport?.recordStreamEnter() },
                    onFinish: { holder.transport?.recordStreamExit() }
                )
            }
        )
        holder.transport = transport

        let client = JellyfinClient(transport: transport)
        let manager = DownloadTransferManager(
            client: client,
            rootDirectory: rootDir,
            qualityStore: DownloadQualityStore(keyValueStore: InMemoryAccountKeyValueStore()),
            configuration: DownloadTransferConfiguration(maxConcurrentDownloads: 2, recoveryPolicy: .fastForTests)
        )
        await manager.attachSession(try DownloadAudioFixtureFactory.makeSession())

        let albumTracks = (1...4).map { idx in
            DownloadAudioFixtureFactory.makeTrack(
                id: "item-\(idx)",
                title: "Album Track \(idx)",
                sizeBytes: Int64(wavData.count)
            )
        }
        // Playlist shares item-2 and item-4 with the album, includes item-5 twice, and adds item-6.
        let playlistTracks = [
            albumTracks[1],
            albumTracks[3],
            DownloadAudioFixtureFactory.makeTrack(id: "item-5", title: "Playlist Track 5", sizeBytes: Int64(wavData.count)),
            DownloadAudioFixtureFactory.makeTrack(id: "item-5", title: "Playlist Track 5", sizeBytes: Int64(wavData.count)),
            DownloadAudioFixtureFactory.makeTrack(id: "item-6", title: "Playlist Track 6", sizeBytes: Int64(wavData.count))
        ]

        async let albumResult = manager.enqueue(albumTracks)
        async let playlistResult = manager.enqueue(playlistTracks)
        async let trackResult = manager.enqueue(albumTracks[1])
        let results = await [albumResult, playlistResult, trackResult]
        let allQueued = results.flatMap(\.enqueuedItemIDs)
        #expect(allQueued.count == 6)
        #expect(Set(allQueued) == Set((1...6).map { "item-\($0)" }))
        #expect(results.flatMap(\.alreadyQueuedItemIDs).sorted() == ["item-2", "item-2", "item-4"])

        let pending = manager.currentSummary()
        #expect(pending.pendingCount == 6)
        #expect(pending.activeCount == 2)
        #expect(pending.queuedCount == 4)
        #expect(pending.totalPendingExpectedBytes == Int64(wavData.count) * 6)
        #expect(pending.overallPendingProgress == 0)

        await startStreams.open()
        await manager.waitUntilIdle()

        #expect(transport.maxConcurrentStreams == 2)
        #expect(manager.availableItemIDs == Set(["item-1", "item-2", "item-3", "item-4", "item-5", "item-6"]))

        // Every raw item ID must have been streamed exactly once.
        let hits = streamHitsByItem.withLock { $0 }
        for idx in 1...6 {
            #expect(hits["item-\(idx)"] == 1)
        }

        // Enqueueing already-downloaded items again must make zero additional HTTP requests.
        let requestsBefore = transport.streamRequests.count
        let repeatResult = await manager.enqueue(albumTracks)
        #expect(repeatResult.enqueuedItemIDs.isEmpty)
        #expect(repeatResult.alreadyDownloadedItemIDs == ["item-1", "item-2", "item-3", "item-4"])
        #expect(transport.streamRequests.count == requestsBefore)

        // Collection status helper verifies album and playlist are fully downloaded.
        if case let .downloaded(totalCount, totalBytes) = manager.status(forItemIDs: albumTracks.map(\.id)) {
            #expect(totalCount == 4)
            #expect(totalBytes == Int64(wavData.count) * 4)
        } else {
            Issue.record("Expected album status to be .downloaded")
        }
    }

    @Test("A short chunked AAC transcode stays unpublished until a complete retry")
    func retryShortTranscode() async throws {
        let rootDir = try DownloadAudioFixtureFactory.makeTempDirectory("short-transcode")
        defer { try? FileManager.default.removeItem(at: rootDir) }
        let short = try DownloadAudioFixtureFactory.makeTranscodedAAC(in: rootDir)
        let fullURL = rootDir.appendingPathComponent("full.aac")
        try DeterministicAudioFileWriter.write(format: .aacADTS, to: fullURL, frameCount: 5 * 44_100)
        let full = try Data(contentsOf: fullURL)
        let transport = DownloadTestHTTPTransport(
            dataHandler: { request, _ in
                let json = DownloadAudioFixtureFactory.makePlaybackInfoJSON(
                    itemID: "short-transcode", container: "flac", codec: "flac", bitrate: 1_000_000,
                    supportsDirectPlay: false, transcodingURL: "/Audio/short-transcode/universal?AudioCodec=aac",
                    transcodingContainer: "aac"
                )
                return (json, HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!)
            },
            streamHandler: { request, index in
                DownloadAudioFixtureFactory.chunkedStream(
                    data: index == 0 ? short : full, url: request.url!, headers: ["Content-Type": "audio/aac"]
                )
            }
        )
        let quality = DownloadQualityStore(keyValueStore: InMemoryAccountKeyValueStore())
        quality.save(DownloadQualitySettings(quality: .kbps256, preferredTranscodeCodec: .aac))
        let manager = DownloadTransferManager(
            client: JellyfinClient(transport: transport), rootDirectory: rootDir, qualityStore: quality,
            configuration: DownloadTransferConfiguration(maxConcurrentDownloads: 1, recoveryPolicy: .none)
        )
        await manager.attachSession(try DownloadAudioFixtureFactory.makeSession())

        // A clean HTTP end without Content-Length can still leave only one
        // second of playable ADTS audio for a much longer track.
        let shortTrack = DownloadAudioFixtureFactory.makeTrack(
            id: "short-transcode", container: "flac", codec: "flac", bitrate: 1_000_000, durationSeconds: 5
        )
        await manager.enqueue(shortTrack)
        await manager.waitUntilIdle()
        #expect(!manager.availableItemIDs.contains(shortTrack.id))
        #expect(manager.downloadedFileURL(forItemID: shortTrack.id) == nil)
        let incomplete = try #require(manager.currentSummary().transfers.first { $0.id == shortTrack.id })
        #expect(incomplete.state == .failed)
        #expect(incomplete.failure?.kind == .incompleteTransfer)
        #expect(incomplete.failure?.isRetryable == true)
        #expect(incomplete.stagingFileName == nil)
        await manager.retryTransfer(itemID: shortTrack.id)
        await manager.waitUntilIdle()
        let published = try #require(manager.downloadedFileURL(forItemID: shortTrack.id))
        #expect(try Data(contentsOf: published) == full)
    }

    @Test("Download quality is independent of streaming quality and surfaces actionable transcoding denial")
    func independentDownloadQualityAndTranscodingDenial() async throws {
        let rootDir = try DownloadAudioFixtureFactory.makeTempDirectory("quality")
        defer { try? FileManager.default.removeItem(at: rootDir) }

        let sharedKV = InMemoryAccountKeyValueStore()
        let streamingStore = StreamingQualityStore(keyValueStore: sharedKV)
        let downloadStore = DownloadQualityStore(keyValueStore: sharedKV)

        // Streaming uses Original while Downloads uses 256 kbps.
        streamingStore.save(StreamingQualitySettings(wifiQuality: .maximum))
        downloadStore.save(DownloadQualitySettings(quality: .kbps256, preferredTranscodeCodec: .aac))

        #expect(streamingStore.settings.wifiQuality == .maximum)
        #expect(downloadStore.settings.quality == .kbps256)

        let aacData = try DownloadAudioFixtureFactory.makeTranscodedAAC(in: rootDir)
        let capturedMaxBitrate = OSAllocatedUnfairLock<Int?>(initialState: nil)

        let transport = DownloadTestHTTPTransport(
            dataHandler: { request, _ in
                let url = request.url!
                let itemID = url.pathComponents.dropLast().last ?? ""
                if let body = request.httpBody,
                   let obj = try? JSONSerialization.jsonObject(with: body) as? [String: Any],
                   let bitrate = obj["MaxStreamingBitrate"] as? Int {
                    capturedMaxBitrate.withLock { $0 = bitrate }
                }
                if itemID == "denied-track" {
                    let json = DownloadAudioFixtureFactory.makePlaybackInfoJSON(
                        itemID: itemID,
                        container: "flac",
                        codec: "flac",
                        bitrate: 1_000_000,
                        supportsDirectPlay: true,
                        supportsTranscoding: false,
                        transcodingURL: nil,
                        errorCode: "NotAllowed"
                    )
                    return (json, HTTPURLResponse(url: url, statusCode: 200, httpVersion: "HTTP/1.1", headerFields: nil)!)
                }
                let json = DownloadAudioFixtureFactory.makePlaybackInfoJSON(
                    itemID: itemID,
                    container: "flac",
                    codec: "flac",
                    bitrate: 1_000_000,
                    supportsDirectPlay: false,
                    supportsTranscoding: true,
                    transcodingURL: "/Audio/\(itemID)/universal?AudioCodec=aac&api_key=LEAKME",
                    transcodingContainer: "aac"
                )
                return (json, HTTPURLResponse(url: url, statusCode: 200, httpVersion: "HTTP/1.1", headerFields: nil)!)
            },
            streamHandler: { request, _ in
                // Ensure JellyfinClient stripped api_key query param and used Authorization header.
                let query = request.url?.query ?? ""
                #expect(!query.contains("api_key"))
                return DownloadAudioFixtureFactory.chunkedStream(
                    data: aacData,
                    url: request.url!,
                    headers: ["Content-Type": "audio/aac"]
                )
            }
        )

        let client = JellyfinClient(transport: transport)
        let manager = DownloadTransferManager(
            client: client,
            rootDirectory: rootDir,
            qualityStore: downloadStore,
            configuration: DownloadTransferConfiguration(maxConcurrentDownloads: 1, recoveryPolicy: .none)
        )
        await manager.attachSession(try DownloadAudioFixtureFactory.makeSession())

        let transcodeTrack = DownloadAudioFixtureFactory.makeTrack(
            id: "transcode-track",
            container: "flac",
            codec: "flac",
            bitrate: 1_000_000
        )
        await manager.enqueue(transcodeTrack)
        await manager.waitUntilIdle()

        // Only new downloads use the 256 kbps ceiling.
        #expect(capturedMaxBitrate.withLock { $0 } == 256_000)
        #expect(streamingStore.settings.wifiQuality == .maximum)
        #expect(manager.availableItemIDs.contains("transcode-track"))
        let record = try #require(manager.currentSummary().downloads.first(where: { $0.id == "transcode-track" }))
        #expect(record.requestedQuality == .kbps256)
        #expect(record.deliveryMethod == "transcoded")

        // Denied transcoding produces a clear sanitized failure and does not publish a file.
        let deniedTrack = DownloadAudioFixtureFactory.makeTrack(
            id: "denied-track",
            container: "flac",
            codec: "flac",
            bitrate: 1_000_000
        )
        await manager.enqueue(deniedTrack)
        await manager.waitUntilIdle()

        #expect(!manager.availableItemIDs.contains("denied-track"))
        #expect(manager.downloadedFileURL(forItemID: "denied-track") == nil)
        let failed = try #require(manager.currentSummary().transfers.first(where: { $0.id == "denied-track" }))
        #expect(failed.state == .failed)
        #expect(failed.failure?.kind == .transcodingDenied)
        #expect(failed.failure?.canSwitchToMaximumForDirectPlay == true)
    }

    @Test("Truncated and corrupt payloads fail validation and are never published")
    func validationRejectsTruncatedAndCorruptPayloads() async throws {
        let rootDir = try DownloadAudioFixtureFactory.makeTempDirectory("validation")
        defer { try? FileManager.default.removeItem(at: rootDir) }

        let fullWAV = try DownloadAudioFixtureFactory.makeWAVData(frameCount: 16_000)
        let truncatedWAV = fullWAV.subdata(in: 0..<(fullWAV.count / 3))
        let htmlGarbage = Data("<html><body>502 Bad Gateway</body></html>".utf8)

        let transport = DownloadTestHTTPTransport(
            dataHandler: { request, _ in
                let url = request.url!
                let itemID = url.pathComponents.dropLast().last ?? ""
                let size: Int64? = (itemID == "truncated-cl") ? Int64(fullWAV.count) : nil
                let json = DownloadAudioFixtureFactory.makePlaybackInfoJSON(
                    itemID: itemID,
                    container: "wav",
                    codec: "pcm_s16le",
                    size: size
                )
                return (json, HTTPURLResponse(url: url, statusCode: 200, httpVersion: "HTTP/1.1", headerFields: nil)!)
            },
            streamHandler: { request, _ in
                let url = request.url!
                let itemID = url.pathComponents.dropLast().last ?? ""
                switch itemID {
                case "truncated-cl":
                    return DownloadAudioFixtureFactory.chunkedStream(
                        data: truncatedWAV,
                        url: url,
                        headers: [
                            "Content-Length": "\(fullWAV.count)",
                            "Content-Type": "audio/wav"
                        ]
                    )
                case "truncated-nocl":
                    // No Content-Length header, but WAV header claims 16,000 frames while body is cut at 1/3.
                    return DownloadAudioFixtureFactory.chunkedStream(
                        data: truncatedWAV,
                        url: url,
                        headers: ["Content-Type": "audio/wav"]
                    )
                default:
                    return DownloadAudioFixtureFactory.chunkedStream(
                        data: htmlGarbage,
                        url: url,
                        headers: [
                            "Content-Length": "\(htmlGarbage.count)",
                            "Content-Type": "audio/wav"
                        ]
                    )
                }
            }
        )

        let manager = DownloadTransferManager(
            client: JellyfinClient(transport: transport),
            rootDirectory: rootDir,
            qualityStore: DownloadQualityStore(keyValueStore: InMemoryAccountKeyValueStore()),
            configuration: DownloadTransferConfiguration(maxConcurrentDownloads: 2, recoveryPolicy: .none)
        )
        let session = try DownloadAudioFixtureFactory.makeSession()
        await manager.attachSession(session)

        let t1 = DownloadAudioFixtureFactory.makeTrack(id: "truncated-cl", sizeBytes: Int64(fullWAV.count))
        let t2 = DownloadAudioFixtureFactory.makeTrack(id: "truncated-nocl", sizeBytes: nil)
        let t3 = DownloadAudioFixtureFactory.makeTrack(id: "corrupt-html", sizeBytes: nil)

        await manager.enqueue([t1, t2, t3])
        await manager.waitUntilIdle()

        #expect(manager.availableItemIDs.isEmpty)
        #expect(manager.currentSummary().completedCount == 0)
        #expect(manager.currentSummary().failedCount == 3)

        let failuresByID = Dictionary(
            manager.currentSummary().transfers.map { ($0.id, $0.failure) },
            uniquingKeysWith: { first, _ in first }
        )
        #expect(failuresByID["truncated-cl"]??.kind == .incompleteTransfer)
        #expect(failuresByID["truncated-nocl"]??.kind == .incompleteTransfer)
        #expect(failuresByID["corrupt-html"]??.kind == .corruptMedia)

        // Confirm zero published files and zero leftover staging files on disk.
        let accountKey = try #require(DownloadAccountKey(session: session))
        let filesDir = manager.storage.filesDirectory(for: accountKey)
        let stagingDir = manager.storage.stagingDirectory(for: accountKey)
        #expect(((try? FileManager.default.contentsOfDirectory(atPath: filesDir.path)) ?? []).isEmpty)
        #expect(((try? FileManager.default.contentsOfDirectory(atPath: stagingDir.path)) ?? []).isEmpty)
    }

    @Test("Cancelling active and queued transfers aborts streams, cleans staging, and lets remaining transfers finish")
    func cancelActiveAndQueuedTransfers() async throws {
        let rootDir = try DownloadAudioFixtureFactory.makeTempDirectory("cancel")
        defer { try? FileManager.default.removeItem(at: rootDir) }

        let wavData = try DownloadAudioFixtureFactory.makeWAVData(frameCount: 4_410)
        let track1Started = AsyncGate()
        let track1Block = AsyncGate()

        let transport = DownloadTestHTTPTransport(
            dataHandler: { request, _ in
                let url = request.url!
                let itemID = url.pathComponents.dropLast().last ?? ""
                let json = DownloadAudioFixtureFactory.makePlaybackInfoJSON(
                    itemID: itemID,
                    container: "wav",
                    codec: "pcm_s16le",
                    size: Int64(wavData.count)
                )
                return (json, HTTPURLResponse(url: url, statusCode: 200, httpVersion: "HTTP/1.1", headerFields: nil)!)
            },
            streamHandler: { request, _ in
                let url = request.url!
                let itemID = url.pathComponents.dropLast().last ?? ""
                if itemID == "cancel-1" {
                    let response = HTTPURLResponse(
                        url: url,
                        statusCode: 200,
                        httpVersion: "HTTP/1.1",
                        headerFields: [
                            "Content-Length": "\(wavData.count)",
                            "Content-Type": "audio/wav",
                            "Accept-Ranges": "bytes"
                        ]
                    )!
                    let chunks = AsyncThrowingStream<Data, Error> { continuation in
                        let task = Task {
                            continuation.yield(wavData.subdata(in: 0..<1024))
                            await track1Started.open()
                            await track1Block.wait()
                            if Task.isCancelled {
                                continuation.finish(throwing: CancellationError())
                            } else {
                                continuation.yield(wavData.subdata(in: 1024..<wavData.count))
                                continuation.finish()
                            }
                        }
                        continuation.onTermination = { _ in
                            task.cancel()
                            Task { await track1Block.open() }
                        }
                    }
                    return HTTPResponseChunkStream(response: response, chunks: chunks)
                }
                return DownloadAudioFixtureFactory.chunkedStream(
                    data: wavData,
                    url: url,
                    headers: ["Content-Length": "\(wavData.count)", "Content-Type": "audio/wav"]
                )
            }
        )

        let manager = DownloadTransferManager(
            client: JellyfinClient(transport: transport),
            rootDirectory: rootDir,
            qualityStore: DownloadQualityStore(keyValueStore: InMemoryAccountKeyValueStore()),
            configuration: DownloadTransferConfiguration(maxConcurrentDownloads: 1, recoveryPolicy: .none)
        )
        let session = try DownloadAudioFixtureFactory.makeSession()
        await manager.attachSession(session)

        let t1 = DownloadAudioFixtureFactory.makeTrack(id: "cancel-1", sizeBytes: Int64(wavData.count))
        let t2 = DownloadAudioFixtureFactory.makeTrack(id: "cancel-2", sizeBytes: Int64(wavData.count))
        let t3 = DownloadAudioFixtureFactory.makeTrack(id: "keep-3", sizeBytes: Int64(wavData.count))

        await manager.enqueue([t1, t2, t3])
        await track1Started.wait()

        // Cancel queued track 2, then cancel active track 1.
        await manager.cancelTransfer(itemID: "cancel-2")
        await manager.cancelTransfer(itemID: "cancel-1")
        await manager.waitUntilIdle()

        #expect(manager.availableItemIDs == Set(["keep-3"]))
        #expect(manager.downloadedFileURL(forItemID: "cancel-1") == nil)
        #expect(manager.downloadedFileURL(forItemID: "cancel-2") == nil)
        #expect(manager.downloadedFileURL(forItemID: "keep-3") != nil)
        #expect(manager.currentSummary().transfers.isEmpty)

        // Ensure cancelled track 1 left no staging files behind.
        let accountKey = try #require(DownloadAccountKey(session: session))
        let stagingContents = (try? FileManager.default.contentsOfDirectory(
            atPath: manager.storage.stagingDirectory(for: accountKey).path
        )) ?? []
        #expect(stagingContents.isEmpty)
    }

    @Test("Manual retry and retryAllFailed recover failed transfers without duplicates")
    func manualRetryRecoversFailedTransfers() async throws {
        let rootDir = try DownloadAudioFixtureFactory.makeTempDirectory("retry")
        defer { try? FileManager.default.removeItem(at: rootDir) }

        let wavData = try DownloadAudioFixtureFactory.makeWAVData(frameCount: 4_410)
        let shouldFail = OSAllocatedUnfairLock(initialState: true)

        let transport = DownloadTestHTTPTransport(
            dataHandler: { request, _ in
                let url = request.url!
                let itemID = url.pathComponents.dropLast().last ?? ""
                let json = DownloadAudioFixtureFactory.makePlaybackInfoJSON(
                    itemID: itemID,
                    container: "wav",
                    codec: "pcm_s16le",
                    size: Int64(wavData.count)
                )
                return (json, HTTPURLResponse(url: url, statusCode: 200, httpVersion: "HTTP/1.1", headerFields: nil)!)
            },
            streamHandler: { request, _ in
                let url = request.url!
                if shouldFail.withLock({ $0 }) {
                    let resp = HTTPURLResponse(url: url, statusCode: 503, httpVersion: "HTTP/1.1", headerFields: nil)!
                    return HTTPResponseChunkStream(response: resp, chunks: AsyncThrowingStream { $0.finish() })
                }
                return DownloadAudioFixtureFactory.chunkedStream(
                    data: wavData,
                    url: url,
                    headers: ["Content-Length": "\(wavData.count)", "Content-Type": "audio/wav"]
                )
            }
        )

        let manager = DownloadTransferManager(
            client: JellyfinClient(transport: transport),
            rootDirectory: rootDir,
            qualityStore: DownloadQualityStore(keyValueStore: InMemoryAccountKeyValueStore()),
            configuration: DownloadTransferConfiguration(maxConcurrentDownloads: 2, recoveryPolicy: .none)
        )
        await manager.attachSession(try DownloadAudioFixtureFactory.makeSession())

        let t1 = DownloadAudioFixtureFactory.makeTrack(id: "fail-1", sizeBytes: Int64(wavData.count))
        let t2 = DownloadAudioFixtureFactory.makeTrack(id: "fail-2", sizeBytes: Int64(wavData.count))
        await manager.enqueue([t1, t2])
        await manager.waitUntilIdle()

        #expect(manager.currentSummary().failedCount == 2)
        #expect(manager.availableItemIDs.isEmpty)

        shouldFail.withLock { $0 = false }

        // Retry t1 individually, then retry all remaining failed transfers.
        await manager.retryTransfer(itemID: "fail-1")
        await manager.waitUntilIdle()
        #expect(manager.availableItemIDs == Set(["fail-1"]))
        #expect(manager.currentSummary().failedCount == 1)

        await manager.retryAllFailed()
        await manager.waitUntilIdle()
        #expect(manager.availableItemIDs == Set(["fail-1", "fail-2"]))
        #expect(manager.currentSummary().failedCount == 0)
        #expect(manager.currentSummary().completedCount == 2)
    }

    enum Interruption: CaseIterable, Sendable {
        case detach, connectionLoss, expiration, foreground
    }

    @Test("Foreground or offline launch resumes staged bytes after interruption", .timeLimit(.minutes(1)), arguments: Interruption.allCases)
    func offlineLaunchReattachAlternateAddressAndRangeResume(_ interruption: Interruption) async throws {
        let connectionLost = interruption == .connectionLoss
        let rootDir = try DownloadAudioFixtureFactory.makeTempDirectory("offline-resume")
        defer { try? FileManager.default.removeItem(at: rootDir) }

        let wavA = try DownloadAudioFixtureFactory.makeWAVData(frameCount: 4_410, frequency: 440)
        let wavB = try DownloadAudioFixtureFactory.makeWAVData(frameCount: 8_820, frequency: 660)
        let splitOffset = wavB.count / 2

        let trackBHold = AsyncGate()

        // Phase 1: Manager 1 downloads Track A completely and interrupts Track B halfway through.
        let transport1 = DownloadTestHTTPTransport(
            dataHandler: { request, _ in
                let url = request.url!
                let itemID = url.pathComponents.dropLast().last ?? ""
                let data = (itemID == "track-a") ? wavA : wavB
                let json = DownloadAudioFixtureFactory.makePlaybackInfoJSON(
                    itemID: itemID,
                    container: "wav",
                    codec: "pcm_s16le",
                    size: Int64(data.count)
                )
                return (json, HTTPURLResponse(url: url, statusCode: 200, httpVersion: "HTTP/1.1", headerFields: nil)!)
            },
            streamHandler: { request, _ in
                let url = request.url!
                let itemID = url.pathComponents.dropLast().last ?? ""
                if itemID == "track-a" {
                    return DownloadAudioFixtureFactory.chunkedStream(
                        data: wavA,
                        url: url,
                        headers: [
                            "Content-Length": "\(wavA.count)",
                            "Content-Type": "audio/wav",
                            "Accept-Ranges": "bytes"
                        ]
                    )
                }
                if interruption == .foreground, let range = request.value(forHTTPHeaderField: "Range") {
                    #expect(range == "bytes=\(splitOffset)-")
                    return DownloadAudioFixtureFactory.chunkedStream(
                        data: wavB.subdata(in: splitOffset..<wavB.count), url: url, statusCode: 206,
                        headers: [
                            "Content-Length": "\(wavB.count - splitOffset)",
                            "Content-Range": "bytes \(splitOffset)-\(wavB.count - 1)/\(wavB.count)",
                            "Content-Type": "audio/wav",
                            "Accept-Ranges": "bytes"
                        ]
                    )
                }
                let response = HTTPURLResponse(
                    url: url,
                    statusCode: 200,
                    httpVersion: "HTTP/1.1",
                    headerFields: [
                        "Content-Length": "\(wavB.count)",
                        "Content-Type": "audio/wav",
                        "Accept-Ranges": "bytes"
                    ]
                )!
                let chunks = AsyncThrowingStream<Data, Error> { continuation in
                    let task = Task {
                        continuation.yield(wavB.subdata(in: 0..<splitOffset))
                        if connectionLost {
                            continuation.finish(throwing: URLError(.networkConnectionLost))
                        } else {
                            await trackBHold.wait()
                            continuation.finish(throwing: CancellationError())
                        }
                    }
                    continuation.onTermination = { _ in
                        task.cancel()
                        Task { await trackBHold.open() }
                    }
                }
                return HTTPResponseChunkStream(response: response, chunks: chunks)
            }
        )

        let primarySession = try DownloadAudioFixtureFactory.makeSession(
            address: "https://primary.jellyfin.invalid",
            serverID: "SRV-SAME-9999",
            userID: "USR-SAME-8888"
        )
        let manager1 = DownloadTransferManager(
            client: JellyfinClient(transport: transport1),
            rootDirectory: rootDir,
            qualityStore: DownloadQualityStore(keyValueStore: InMemoryAccountKeyValueStore()),
            configuration: DownloadTransferConfiguration(
                maxConcurrentDownloads: 1, recoveryPolicy: .none
            )
        )
        await manager1.attachSession(primarySession)

        let trackA = DownloadAudioFixtureFactory.makeTrack(id: "track-a", title: "Track A", sizeBytes: Int64(wavA.count))
        let trackB = DownloadAudioFixtureFactory.makeTrack(id: "track-b", title: "Track B", sizeBytes: Int64(wavB.count))

        await manager1.enqueue([trackA, trackB])
        for await summary in manager1.makeSummaryStream() {
            if summary.transfers.contains(where: { $0.id == trackB.id && $0.bytesReceived == Int64(splitOffset) }) {
                break
            }
        }
        if connectionLost {
            await manager1.waitUntilIdle()
            #expect(manager1.currentSummary().waitingForConnectionCount == 1)
        } else if interruption == .expiration || interruption == .foreground {
            await manager1.setBackgroundExecutionExpired(true)
            #expect(manager1.currentSummary().hasAttachedSession)
            #expect(manager1.currentSummary().queuedCount == 1)
        } else {
            await manager1.detachSession()
        }
        #expect(manager1.availableItemIDs == Set(["track-a"]))

        if interruption == .foreground {
            #expect(transport1.streamRequests.count == 2)
            await manager1.setBackgroundExecutionExpired(false)
            await manager1.waitUntilIdle()
            #expect(transport1.streamRequests.count == 3)
            #expect(manager1.availableItemIDs == Set(["track-a", "track-b"]))
            let file = try #require(manager1.downloadedFileURL(forItemID: "track-b"))
            #expect(try Data(contentsOf: file) == wavB)
            return
        }

        // Phase 2: Brand-new Manager 2 launches OFFLINE with only a saved LibraryScope (different casing/hyphens normalized).
        let observedRangeHeader = OSAllocatedUnfairLock<String?>(initialState: nil)
        let observedStreamHosts = OSAllocatedUnfairLock<[String]>(initialState: [])

        let transport2 = DownloadTestHTTPTransport(
            dataHandler: { request, _ in
                let url = request.url!
                let itemID = url.pathComponents.dropLast().last ?? ""
                let data = (itemID == "track-a") ? wavA : wavB
                let json = DownloadAudioFixtureFactory.makePlaybackInfoJSON(
                    itemID: itemID,
                    container: "wav",
                    codec: "pcm_s16le",
                    size: Int64(data.count)
                )
                return (json, HTTPURLResponse(url: url, statusCode: 200, httpVersion: "HTTP/1.1", headerFields: nil)!)
            },
            streamHandler: { request, _ in
                let url = request.url!
                if let host = url.host {
                    observedStreamHosts.withLock { $0.append(host) }
                }
                let rangeHeader = request.value(forHTTPHeaderField: "Range")
                observedRangeHeader.withLock { $0 = rangeHeader }

                if let rangeHeader, rangeHeader.hasPrefix("bytes="),
                   let startStr = rangeHeader.dropFirst("bytes=".count).split(separator: "-").first,
                   let start = Int(startStr), start > 0, start < wavB.count {
                    let slice = wavB.subdata(in: start..<wavB.count)
                    return DownloadAudioFixtureFactory.chunkedStream(
                        data: slice,
                        url: url,
                        statusCode: 206,
                        headers: [
                            "Content-Length": "\(slice.count)",
                            "Content-Range": "bytes \(start)-\(wavB.count - 1)/\(wavB.count)",
                            "Content-Type": "audio/wav",
                            "Accept-Ranges": "bytes"
                        ]
                    )
                }
                return DownloadAudioFixtureFactory.chunkedStream(
                    data: wavB,
                    url: url,
                    headers: [
                        "Content-Length": "\(wavB.count)",
                        "Content-Type": "audio/wav",
                        "Accept-Ranges": "bytes"
                    ]
                )
            }
        )

        let manager2 = DownloadTransferManager(
            client: JellyfinClient(transport: transport2),
            rootDirectory: rootDir,
            qualityStore: DownloadQualityStore(keyValueStore: InMemoryAccountKeyValueStore()),
            configuration: DownloadTransferConfiguration(maxConcurrentDownloads: 2, recoveryPolicy: .fastForTests)
        )

        // Launch offline using saved LibraryScope without any JellyfinSession!
        let savedLibraryScope = LibraryScope(serverID: "srvsame9999", userID: "usrsame8888")
        await manager2.activateScope(savedLibraryScope)

        // Completed Track A is immediately playable offline!
        #expect(!manager2.currentSummary().hasAttachedSession)
        #expect(manager2.availableItemIDs == Set(["track-a"]))
        let offlineURLA = try #require(manager2.downloadedFileURL(forItemID: "track-a"))
        let offlineDecoderA = try LocalFileAudioDecoder(url: offlineURLA)
        #expect(try offlineDecoderA.readNextBuffer(frameCapacity: 1024)?.frameLength ?? 0 > 0)

        // Interrupted Track B is recovered in `.waitingForConnection` with its partial bytes preserved.
        let pendingB = try #require(manager2.currentSummary().transfers.first(where: { $0.id == "track-b" }))
        #expect(pendingB.state == .waitingForConnection)
        #expect(pendingB.bytesReceived == Int64(splitOffset))
        #expect(manager2.currentSummary().pendingCount == 1)

        // Now attach a verified session pointing to an ALTERNATE server address for the same server/user!
        let alternateSession = try DownloadAudioFixtureFactory.makeSession(
            address: "https://alternate.jellyfin.invalid/music",
            serverID: "SRV-SAME-9999",
            userID: "USR-SAME-8888"
        )
        await manager2.attachSession(alternateSession, resumePending: true)
        await manager2.waitUntilIdle()

        // Track B resumed via HTTP 206 Range on the alternate server address, while Track A was never re-downloaded!
        #expect(observedRangeHeader.withLock { $0 } == "bytes=\(splitOffset)-")
        #expect(observedStreamHosts.withLock { $0 } == ["alternate.jellyfin.invalid"])
        #expect(transport2.streamRequests.count == 1)
        #expect(manager2.availableItemIDs == Set(["track-a", "track-b"]))
        #expect(manager2.currentSummary().pendingCount == 0)

        // Verify the resumed file is bit-exact and playable!
        let urlB = try #require(manager2.downloadedFileURL(forItemID: "track-b"))
        let savedBytesB = try Data(contentsOf: urlB)
        #expect(savedBytesB == wavB)
        let decoderB = try LocalFileAudioDecoder(url: urlB)
        #expect(try decoderB.readNextBuffer(frameCapacity: 2048)?.frameLength ?? 0 > 0)
    }

    @Test("Ignored and inconsistent ranges restart from byte zero", arguments: [false, true])
    func invalidRangeRestartsCleanlyAtZero(inconsistentRange: Bool) async throws {
        let rootDir = try DownloadAudioFixtureFactory.makeTempDirectory("range-fallback-200")
        defer { try? FileManager.default.removeItem(at: rootDir) }

        let wavData = try DownloadAudioFixtureFactory.makeWAVData(frameCount: 8_820)
        let attemptCounter = OSAllocatedUnfairLock(initialState: 0)

        let transport = DownloadTestHTTPTransport(
            dataHandler: { request, _ in
                let url = request.url!
                let itemID = url.pathComponents.dropLast().last ?? ""
                let json = DownloadAudioFixtureFactory.makePlaybackInfoJSON(
                    itemID: itemID,
                    container: "wav",
                    codec: "pcm_s16le",
                    size: Int64(wavData.count)
                )
                return (json, HTTPURLResponse(url: url, statusCode: 200, httpVersion: "HTTP/1.1", headerFields: nil)!)
            },
            streamHandler: { request, _ in
                let attempt = attemptCounter.withLock { count -> Int in
                    count += 1
                    return count
                }
                if attempt == 1 {
                    // First attempt truncates midway after advertising Accept-Ranges.
                    return DownloadAudioFixtureFactory.chunkedStream(
                        data: wavData.subdata(in: 0..<3000),
                        url: request.url!,
                        statusCode: 200,
                        headers: [
                            "Content-Length": "\(wavData.count)",
                            "Content-Type": "audio/wav",
                            "Accept-Ranges": "bytes"
                        ]
                    )
                }
                if attempt == 2 {
                    #expect(request.value(forHTTPHeaderField: "Range") == "bytes=3000-")
                    if inconsistentRange {
                        // The offset and total match, but the stated end doesn't cover the actual body.
                        let staleTail = Data(repeating: 0, count: wavData.count - 3000)
                        return DownloadAudioFixtureFactory.chunkedStream(
                            data: staleTail,
                            url: request.url!,
                            statusCode: 206,
                            headers: [
                                "Content-Length": "\(staleTail.count)",
                                "Content-Range": "bytes 3000-\(wavData.count - 2)/\(wavData.count)",
                                "Content-Type": "audio/wav"
                            ]
                        )
                    }
                } else {
                    #expect(request.value(forHTTPHeaderField: "Range") == nil)
                }
                return DownloadAudioFixtureFactory.chunkedStream(
                    data: wavData,
                    url: request.url!,
                    statusCode: 200,
                    headers: [
                        "Content-Length": "\(wavData.count)",
                        "Content-Type": "audio/wav",
                        "Accept-Ranges": "bytes"
                    ]
                )
            }
        )

        let manager = DownloadTransferManager(
            client: JellyfinClient(transport: transport),
            rootDirectory: rootDir,
            qualityStore: DownloadQualityStore(keyValueStore: InMemoryAccountKeyValueStore()),
            configuration: DownloadTransferConfiguration(maxConcurrentDownloads: 1, recoveryPolicy: .fastForTests)
        )
        await manager.attachSession(try DownloadAudioFixtureFactory.makeSession())

        await manager.enqueue(DownloadAudioFixtureFactory.makeTrack(id: "range-200", sizeBytes: Int64(wavData.count)))
        await manager.waitUntilIdle()

        let url = try #require(manager.downloadedFileURL(forItemID: "range-200"))
        #expect(try Data(contentsOf: url) == wavData)
        #expect(attemptCounter.withLock { $0 } == (inconsistentRange ? 3 : 2))
    }

    @Test("A delayed cancelled response cannot change a newly queued transfer", .timeLimit(.minutes(1)))
    func staleCancelledResponseDoesNotChangeReplacement() async throws {
        let rootDir = try DownloadAudioFixtureFactory.makeTempDirectory("stale-response")
        defer { try? FileManager.default.removeItem(at: rootDir) }
        let staleBytes = try DownloadAudioFixtureFactory.makeWAVData(frequency: 220)
        let freshBytes = try DownloadAudioFixtureFactory.makeWAVData(frequency: 660)
        let requestStarted = AsyncGate()
        let releaseResponse = AsyncGate()
        let transport = DownloadTestHTTPTransport(
            dataHandler: { request, _ in
                let url = try #require(request.url)
                let json = DownloadAudioFixtureFactory.makePlaybackInfoJSON(
                    itemID: "replacement", container: "wav", codec: "pcm_s16le", size: Int64(freshBytes.count)
                )
                return (json, HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil)!)
            },
            streamHandler: { request, index in
                if index == 0 {
                    await requestStarted.open()
                    await releaseResponse.wait()
                }
                let bytes = index == 0 ? staleBytes : freshBytes
                return DownloadAudioFixtureFactory.chunkedStream(
                    data: bytes, url: try #require(request.url),
                    headers: ["Content-Type": "audio/wav", "Content-Length": "\(bytes.count)"]
                )
            }
        )
        let manager = DownloadTransferManager(
            client: JellyfinClient(transport: transport),
            rootDirectory: rootDir,
            qualityStore: DownloadQualityStore(keyValueStore: InMemoryAccountKeyValueStore()),
            configuration: DownloadTransferConfiguration(maxConcurrentDownloads: 1, recoveryPolicy: .none)
        )
        await manager.attachSession(try DownloadAudioFixtureFactory.makeSession())
        let track = DownloadAudioFixtureFactory.makeTrack(id: "replacement", sizeBytes: Int64(freshBytes.count))
        await manager.enqueue(track)
        await requestStarted.wait()

        let summaries = manager.makeSummaryStream()
        let cancellation = Task { await manager.cancelTransfer(itemID: track.id) }
        for await summary in summaries where summary.pendingCount == 0 { break }
        let queued = await manager.enqueue(track)
        #expect(queued.enqueuedItemIDs == [track.id])
        #expect(manager.currentSummary().queuedCount == 1)
        #expect(transport.streamRequests.count == 1)

        await releaseResponse.open()
        await cancellation.value
        await manager.waitUntilIdle()
        #expect(transport.streamRequests.count == 2)
        #expect(manager.currentSummary().failedCount == 0)
        let downloaded = try #require(manager.downloadedFileURL(forItemID: track.id))
        #expect(try Data(contentsOf: downloaded) == freshBytes)
    }

    @Test("AAC in MP4 validates with no HTTP length and rejects a truncated trailing box")
    func rejectsTruncatedMP4Box() throws {
        let rootDir = try DownloadAudioFixtureFactory.makeTempDirectory("m4a-validation")
        defer { try? FileManager.default.removeItem(at: rootDir) }
        let url = rootDir.appendingPathComponent("audio.m4a")
        try DeterministicAudioFileWriter.write(format: .aacM4A, to: url, frameCount: 44_100)
        let valid = try DownloadMediaValidator.validateDownloadedFile(
            at: url, expectedByteCount: nil, expectedContainer: "m4a"
        )
        #expect(valid.frameCount >= 44_100)

        var bytes = try Data(contentsOf: url)
        bytes.append(contentsOf: [0, 0, 0, 32, 0x66, 0x72, 0x65, 0x65, 0])
        try bytes.write(to: url)
        #expect(throws: DownloadMediaValidationError.truncatedAudioData) {
            try DownloadMediaValidator.validateDownloadedFile(at: url, expectedByteCount: nil, expectedContainer: "m4a")
        }
    }

    @Test("Individual removal, confirmation-gated Delete All, account isolation, and sign-out cancel/purge")
    func removalConfirmationAccountIsolationAndSignOutPurge() async throws {
        let rootDir = try DownloadAudioFixtureFactory.makeTempDirectory("removal-signout")
        defer { try? FileManager.default.removeItem(at: rootDir) }

        let wavData = try DownloadAudioFixtureFactory.makeWAVData(frameCount: 4_410)
        let blockedTrackStarted = AsyncGate()
        let blockedTrackHold = AsyncGate()

        let transport = DownloadTestHTTPTransport(
            dataHandler: { request, _ in
                let url = request.url!
                let itemID = url.pathComponents.dropLast().last ?? ""
                let json = DownloadAudioFixtureFactory.makePlaybackInfoJSON(
                    itemID: itemID,
                    container: "wav",
                    codec: "pcm_s16le",
                    size: Int64(wavData.count)
                )
                return (json, HTTPURLResponse(url: url, statusCode: 200, httpVersion: "HTTP/1.1", headerFields: nil)!)
            },
            streamHandler: { request, _ in
                let url = request.url!
                let itemID = url.pathComponents.dropLast().last ?? ""
                if itemID == "active-on-signout" {
                    let resp = HTTPURLResponse(
                        url: url,
                        statusCode: 200,
                        httpVersion: "HTTP/1.1",
                        headerFields: ["Content-Length": "\(wavData.count)", "Content-Type": "audio/wav"]
                    )!
                    let chunks = AsyncThrowingStream<Data, Error> { continuation in
                        let task = Task {
                            continuation.yield(wavData.subdata(in: 0..<512))
                            await blockedTrackStarted.open()
                            await blockedTrackHold.wait()
                            continuation.finish(throwing: CancellationError())
                        }
                        continuation.onTermination = { _ in
                            task.cancel()
                            Task { await blockedTrackHold.open() }
                        }
                    }
                    return HTTPResponseChunkStream(response: resp, chunks: chunks)
                }
                return DownloadAudioFixtureFactory.chunkedStream(
                    data: wavData,
                    url: url,
                    headers: ["Content-Length": "\(wavData.count)", "Content-Type": "audio/wav"]
                )
            }
        )

        let callbackRecorder = CallbackRecorder()
        let manager = DownloadTransferManager(
            client: JellyfinClient(transport: transport),
            rootDirectory: rootDir,
            qualityStore: DownloadQualityStore(keyValueStore: InMemoryAccountKeyValueStore()),
            configuration: DownloadTransferConfiguration(maxConcurrentDownloads: 2, recoveryPolicy: .none),
            onDownloadedItemIDsChanged: { ids in callbackRecorder.record(ids) }
        )

        let sessionA = try DownloadAudioFixtureFactory.makeSession(serverID: "srv-1", userID: "user-a")
        let sessionB = try DownloadAudioFixtureFactory.makeSession(serverID: "srv-1", userID: "user-b")

        // Account A downloads track-1 and track-2.
        await manager.attachSession(sessionA)
        await manager.enqueue([
            DownloadAudioFixtureFactory.makeTrack(id: "track-1", sizeBytes: Int64(wavData.count)),
            DownloadAudioFixtureFactory.makeTrack(id: "track-2", sizeBytes: Int64(wavData.count))
        ])
        await manager.waitUntilIdle()
        #expect(manager.availableItemIDs == Set(["track-1", "track-2"]))

        // Account B downloads track-3; strictly isolated from Account A.
        await manager.attachSession(sessionB)
        #expect(manager.availableItemIDs.isEmpty)
        await manager.enqueue(DownloadAudioFixtureFactory.makeTrack(id: "track-3", sizeBytes: Int64(wavData.count)))
        await manager.waitUntilIdle()
        #expect(manager.availableItemIDs == Set(["track-3"]))

        // Switch back to Account A: track-1 and track-2 are intact, track-3 is invisible.
        await manager.attachSession(sessionA)
        #expect(manager.availableItemIDs == Set(["track-1", "track-2"]))
        #expect(manager.downloadedFileURL(forItemID: "track-3") == nil)

        // Retry an old cleanup after another account has already attached.
        let keyB = try #require(DownloadAccountKey(session: sessionB))
        try await manager.purgeAccount(#require(JellyfinAccountScope(session: sessionB)))
        #expect(!FileManager.default.fileExists(atPath: manager.storage.accountDirectory(for: keyB).path))
        #expect(manager.availableItemIDs == Set(["track-1", "track-2"]))
        await manager.attachSession(sessionB)
        await manager.enqueue(DownloadAudioFixtureFactory.makeTrack(id: "track-3", sizeBytes: Int64(wavData.count)))
        await manager.waitUntilIdle()
        await manager.attachSession(sessionA)

        // Remove one download (track-1).
        let url1Before = try #require(manager.downloadedFileURL(forItemID: "track-1"))
        try await manager.removeDownload(itemID: "track-1")
        #expect(manager.availableItemIDs == Set(["track-2"]))
        #expect(!FileManager.default.fileExists(atPath: url1Before.path))
        #expect(callbackRecorder.snapshots.last == Set(["track-2"]))

        // Delete All WITHOUT confirmation must throw and preserve track-2!
        await #expect(throws: DownloadTransferError.confirmationRequired) {
            try await manager.removeAllDownloads(confirmed: false)
        }
        #expect(manager.availableItemIDs == Set(["track-2"]))
        #expect(manager.downloadedFileURL(forItemID: "track-2") != nil)

        // Delete All WITH confirmation removes track-2 cleanly.
        try await manager.removeAllDownloads(confirmed: true)
        #expect(manager.availableItemIDs.isEmpty)
        #expect(manager.currentSummary().totalDownloadedBytes == 0)

        // Re-download track-1 and start an active transfer, then sign out Account A.
        await manager.enqueue(DownloadAudioFixtureFactory.makeTrack(id: "track-1", sizeBytes: Int64(wavData.count)))
        await manager.waitUntilIdle()
        await manager.enqueue(DownloadAudioFixtureFactory.makeTrack(id: "active-on-signout", sizeBytes: Int64(wavData.count)))
        await blockedTrackStarted.wait()

        try await manager.handleSignOut()

        #expect(manager.availableItemIDs.isEmpty)
        #expect(manager.currentSummary().scope == nil)
        #expect(manager.currentSummary().transfers.isEmpty)

        // Account A directory must be completely purged from disk.
        let keyA = try #require(DownloadAccountKey(session: sessionA))
        #expect(!FileManager.default.fileExists(atPath: manager.storage.accountDirectory(for: keyA).path))

        // Account B's durable download must remain completely intact!
        await manager.activateScope(AccountScope(session: sessionB))
        #expect(manager.availableItemIDs == Set(["track-3"]))
        #expect(manager.downloadedFileURL(forItemID: "track-3") != nil)
    }

    @Test("Persisted manifests and failure messages never store credentials, tokens, or server URLs")
    func persistenceAndErrorsContainNoCredentialsOrURLs() async throws {
        let rootDir = try DownloadAudioFixtureFactory.makeTempDirectory("no-secrets")
        defer { try? FileManager.default.removeItem(at: rootDir) }

        let sampleHost = "media.example.invalid"
        let sampleToken = "test-only"
        let wavData = try DownloadAudioFixtureFactory.makeWAVData(frameCount: 4_410)

        let transport = DownloadTestHTTPTransport(
            dataHandler: { request, _ in
                let url = request.url!
                let itemID = url.pathComponents.dropLast().last ?? ""
                if itemID == "secret-fail" {
                    // Simulate a raw error carrying host & token text to prove sanitization.
                    throw NSError(
                        domain: "TestError",
                        code: 1,
                        userInfo: [NSLocalizedDescriptionKey: "Failed contacting https://\(sampleHost)/Audio/x?api_key=\(sampleToken)"]
                    )
                }
                let json = DownloadAudioFixtureFactory.makePlaybackInfoJSON(
                    itemID: itemID,
                    container: "wav",
                    codec: "pcm_s16le",
                    size: Int64(wavData.count)
                )
                return (json, HTTPURLResponse(url: url, statusCode: 200, httpVersion: "HTTP/1.1", headerFields: nil)!)
            },
            streamHandler: { request, _ in
                DownloadAudioFixtureFactory.chunkedStream(
                    data: wavData,
                    url: request.url!,
                    headers: ["Content-Length": "\(wavData.count)", "Content-Type": "audio/wav"]
                )
            }
        )

        let session = try DownloadAudioFixtureFactory.makeSession(
            address: "https://\(sampleHost):8920/jellyfin",
            serverID: "srv-secret-id",
            userID: "usr-secret-id",
            token: sampleToken
        )
        let manager = DownloadTransferManager(
            client: JellyfinClient(transport: transport),
            rootDirectory: rootDir,
            qualityStore: DownloadQualityStore(keyValueStore: InMemoryAccountKeyValueStore()),
            configuration: DownloadTransferConfiguration(maxConcurrentDownloads: 2, recoveryPolicy: .none)
        )
        await manager.attachSession(session)

        await manager.enqueue([
            DownloadAudioFixtureFactory.makeTrack(id: "ok-track", sizeBytes: Int64(wavData.count)),
            DownloadAudioFixtureFactory.makeTrack(id: "secret-fail")
        ])
        await manager.waitUntilIdle()

        // Inspect persisted manifest.json directly on disk.
        let key = try #require(DownloadAccountKey(session: session))
        let manifestURL = manager.storage.manifestURL(for: key)
        let rawManifest = try String(contentsOf: manifestURL, encoding: .utf8)

        #expect(!rawManifest.contains(sampleHost))
        #expect(!rawManifest.contains(sampleToken))
        #expect(!rawManifest.contains("https://"))
        #expect(!rawManifest.contains("http://"))
        #expect(!rawManifest.contains("api_key"))
        #expect(!rawManifest.contains("TranscodingUrl"))
        #expect(!rawManifest.contains("MediaBrowser"))

        // Inspect failure message surfaced to UI.
        let failed = try #require(manager.currentSummary().transfers.first(where: { $0.id == "secret-fail" }))
        let message = try #require(failed.failure?.message)
        #expect(!message.contains(sampleHost))
        #expect(!message.contains(sampleToken))
        #expect(!message.contains("https://"))
    }

    enum ManifestFailure: CaseIterable, Sendable {
        case truncated, unknownQuality, unsupportedVersion, unreadable, missing
    }

    @Test(arguments: ManifestFailure.allCases)
    func preservesDownloadsUntilManifestCanBeRead(_ failure: ManifestFailure) async throws {
        let root = try DownloadAudioFixtureFactory.makeTempDirectory("manifest-recovery")
        let fm = FileManager.default
        defer { try? fm.removeItem(at: root) }
        let session = try DownloadAudioFixtureFactory.makeSession()
        let key = try #require(DownloadAccountKey(session: session))
        let manager = DownloadTransferManager(client: JellyfinClient(), rootDirectory: root)
        let storage = manager.storage
        try storage.ensureDirectoriesExist(for: key)
        let url = storage.manifestURL(for: key)
        let audio = try DownloadAudioFixtureFactory.makeWAVData()
        let file = try storage.publishedFileURL(relativeFileName: "track.wav", for: key)
        let partial = try storage.stagingFileURL(relativeFileName: "partial.wav", for: key)
        try audio.write(to: file)
        try audio.prefix(64).write(to: partial)
        let track = DownloadAudioFixtureFactory.makeTrack(id: "track")
        let record = DownloadedTrackRecord(
            track: DownloadTrackSnapshot(track: track), relativeFileName: file.lastPathComponent,
            fileSizeBytes: Int64(audio.count), deliveredContainer: "wav", deliveredCodec: "pcm_s16le",
            sampleRate: 44_100, channelCount: 2, decodedDurationSeconds: 0.2,
            requestedQuality: .maximum, deliveryMethod: "DirectPlay"
        )
        let manifest = DownloadAccountManifest(downloads: [record])
        try storage.saveManifest(manifest, for: key)
        switch failure {
        case .truncated:
            try Data("{".utf8).write(to: url)
        case .unknownQuality:
            let json = try String(contentsOf: url, encoding: .utf8)
            try json.replacingOccurrences(of: "maximum", with: "futureQuality")
                .write(to: url, atomically: true, encoding: .utf8)
        case .unsupportedVersion:
            var future = manifest
            future.schemaVersion += 1
            try storage.saveManifest(future, for: key)
        case .unreadable:
            try fm.removeItem(at: url)
            try fm.createDirectory(at: url, withIntermediateDirectories: false)
        case .missing:
            try fm.removeItem(at: url)
        }
        let original = try? Data(contentsOf: url)
        await manager.activateScope(key.accountScope)
        #expect(manager.currentSummary().manifestUnavailable)
        await manager.attachSession(session, resumePending: false)
        #expect(manager.currentSummary().manifestUnavailable)
        let outcome = await manager.enqueue(track)
        #expect(outcome == .empty)
        #expect((try? Data(contentsOf: url)) == original)
        #expect(try Data(contentsOf: file) == audio)
        #expect(try Data(contentsOf: partial) == audio.prefix(64))

        if failure == .unreadable { try fm.removeItem(at: url) }
        let recovery = try #require(manager.currentSummary().manifestRecoveryID)
        await #expect(throws: (any Error).self) { try await manager.recoverManifest(recovery) }
        #expect(try Data(contentsOf: file) == audio)
        try storage.saveManifest(manifest, for: key)
        try await manager.recoverManifest(recovery, discardConfirmed: true)
        #expect(manager.currentSummary().hasAttachedSession)
        #expect(!manager.currentSummary().manifestUnavailable)
        #expect(manager.availableItemIDs == [track.id])
        #expect(!fm.fileExists(atPath: partial.path))
    }

    @Test(arguments: [false, true])
    func resetUnavailableDownloads(missing: Bool) async throws {
        let root = try DownloadAudioFixtureFactory.makeTempDirectory("download-reset")
        defer { try? FileManager.default.removeItem(at: root) }
        let manager = DownloadTransferManager(client: JellyfinClient(), rootDirectory: root)
        let storage = manager.storage
        let session = try DownloadAudioFixtureFactory.makeSession()
        let other = try DownloadAudioFixtureFactory.makeSession(userID: "other")
        let key = try #require(DownloadAccountKey(session: session))
        let otherKey = try #require(DownloadAccountKey(session: other))
        for account in [key, otherKey] {
            try storage.ensureDirectoriesExist(for: account)
            try Data([1]).write(to: storage.filesDirectory(for: account).appendingPathComponent("audio.wav"))
            try Data([2]).write(to: storage.stagingDirectory(for: account).appendingPathComponent("partial.wav"))
            if !missing { try Data("{".utf8).write(to: storage.manifestURL(for: account)) }
        }
        await manager.attachSession(other)
        let stale = try #require(manager.currentSummary().manifestRecoveryID)
        await manager.attachSession(session)
        let current = try #require(manager.currentSummary().manifestRecoveryID)
        await #expect(throws: DownloadTransferError.invalidScope) {
            try await manager.recoverManifest(stale, discardConfirmed: true)
        }
        #expect(try Data(contentsOf: storage.filesDirectory(for: key).appendingPathComponent("audio.wav")) == Data([1]))
        await manager.detachSession()
        try await manager.recoverManifest(current, discardConfirmed: true)
        #expect(manager.currentSummary().scope == key.accountScope)
        #expect(!manager.currentSummary().hasAttachedSession)
        #expect(!manager.currentSummary().manifestUnavailable)
        #expect(try storage.loadManifest(for: key) == .empty)
        for directory in [storage.filesDirectory(for: key), storage.stagingDirectory(for: key)] {
            #expect(try FileManager.default.contentsOfDirectory(atPath: directory.path).isEmpty)
        }
        #expect(try Data(contentsOf: storage.filesDirectory(for: otherKey).appendingPathComponent("audio.wav")) == Data([1]))
        let track = DownloadAudioFixtureFactory.makeTrack(id: "new")
        #expect(await manager.enqueue([track], for: otherKey.accountScope) == .empty)
        #expect(await manager.enqueue([track], for: key.accountScope).enqueuedItemIDs == ["new"])
        #expect(try storage.loadManifest(for: key).transfers.map(\.id) == ["new"])
    }

    @Test("Crash reconciliation cleans orphan files, recovers interrupted manifest states offline, and executes offline-queued items after attachSession")
    func crashReconciliationOrphanCleanupAndOfflineEnqueue() async throws {
        let rootDir = try DownloadAudioFixtureFactory.makeTempDirectory("crash-reconcile")
        defer { try? FileManager.default.removeItem(at: rootDir) }

        let wavData = try DownloadAudioFixtureFactory.makeWAVData(frameCount: 4_410)
        let aacData = try DownloadAudioFixtureFactory.makeTranscodedAAC(in: rootDir)
        let scope = AccountScope(serverID: "srv-crash-1", userID: "usr-crash-1")
        let key = try #require(DownloadAccountKey(scope: scope))
        let storage = DownloadTransferStorage(rootDirectory: rootDir)
        try storage.ensureDirectoriesExist(for: key)

        // Plant an orphan file in files/ and an orphan file in staging/.
        let orphanPublished = storage.filesDirectory(for: key).appendingPathComponent("orphan-file.wav")
        let orphanStaging = storage.stagingDirectory(for: key).appendingPathComponent("orphan-temp.wav")
        try Data("orphan".utf8).write(to: orphanPublished)
        try Data("orphan".utf8).write(to: orphanStaging)

        // Plant a crashed `.downloading` record with a valid partial staging file (half of wavData),
        // plus a crashed `.validating` transcoded record whose staging file should be reset cleanly.
        let partialName = storage.newStagingFileName(forItemID: "crashed-direct", fileExtension: "wav")
        let partialURL = try storage.stagingFileURL(relativeFileName: partialName, for: key)
        let partialLength = wavData.count / 2
        try wavData.subdata(in: 0..<partialLength).write(to: partialURL)

        let transcodeStagingName = storage.newStagingFileName(forItemID: "crashed-transcode", fileExtension: "wav")
        let transcodeStagingURL = try storage.stagingFileURL(relativeFileName: transcodeStagingName, for: key)
        try Data("partial-transcode".utf8).write(to: transcodeStagingURL)

        let completeName = storage.newStagingFileName(forItemID: "complete", fileExtension: "wav")
        try wavData.write(to: storage.stagingFileURL(relativeFileName: completeName, for: key))
        let crashedManifest = DownloadAccountManifest(
            schemaVersion: DownloadAccountManifest.currentSchemaVersion,
            transfers: [
                DownloadTransferRecord(
                    track: DownloadTrackSnapshot(track: DownloadAudioFixtureFactory.makeTrack(id: "complete", sizeBytes: Int64(wavData.count))),
                    requestedQuality: .maximum, state: .validating, bytesReceived: Int64(wavData.count),
                    expectedBytes: Int64(wavData.count), stagingFileName: completeName, resumeContainer: "wav",
                    supportsByteRangeResume: true, negotiatedDeliveryMethod: "directStream"
                ),
                DownloadTransferRecord(
                    track: DownloadTrackSnapshot(track: DownloadAudioFixtureFactory.makeTrack(id: "crashed-direct", sizeBytes: Int64(wavData.count))),
                    requestedQuality: .maximum,
                    state: .downloading,
                    bytesReceived: 123, // stale byte count before crash
                    expectedBytes: Int64(wavData.count),
                    stagingFileName: partialName,
                    resumeContainer: "wav",
                    supportsByteRangeResume: true,
                    negotiatedDeliveryMethod: "directStream"
                ),
                DownloadTransferRecord(
                    track: DownloadTrackSnapshot(track: DownloadAudioFixtureFactory.makeTrack(id: "crashed-transcode", sizeBytes: nil)),
                    requestedQuality: .kbps256,
                    state: .validating,
                    bytesReceived: 17,
                    expectedBytes: nil,
                    stagingFileName: transcodeStagingName,
                    resumeContainer: "wav",
                    supportsByteRangeResume: false,
                    negotiatedDeliveryMethod: "transcoded"
                )
            ],
            downloads: []
        )
        try storage.saveManifest(crashedManifest, for: key)

        let transport = DownloadTestHTTPTransport(
            dataHandler: { request, _ in
                let url = request.url!
                let itemID = url.pathComponents.dropLast().last ?? ""
                if itemID == "crashed-transcode" {
                    let json = DownloadAudioFixtureFactory.makePlaybackInfoJSON(
                        itemID: itemID,
                        container: "flac",
                        codec: "flac",
                        bitrate: 1_000_000,
                        supportsDirectPlay: false,
                        supportsTranscoding: true,
                        transcodingURL: "/Audio/\(itemID)/universal?AudioCodec=aac",
                        transcodingContainer: "aac"
                    )
                    return (json, HTTPURLResponse(url: url, statusCode: 200, httpVersion: "HTTP/1.1", headerFields: nil)!)
                }
                let json = DownloadAudioFixtureFactory.makePlaybackInfoJSON(
                    itemID: itemID,
                    container: "wav",
                    codec: "pcm_s16le",
                    size: Int64(wavData.count)
                )
                return (json, HTTPURLResponse(url: url, statusCode: 200, httpVersion: "HTTP/1.1", headerFields: nil)!)
            },
            streamHandler: { request, _ in
                let url = request.url!
                if url.path.contains("crashed-transcode") {
                    #expect(request.value(forHTTPHeaderField: "Range") == nil)
                    return DownloadAudioFixtureFactory.chunkedStream(
                        data: aacData, url: url, headers: ["Content-Type": "audio/aac"]
                    )
                }
                if let rangeHeader = request.value(forHTTPHeaderField: "Range"),
                   rangeHeader.hasPrefix("bytes="),
                   let startStr = rangeHeader.dropFirst("bytes=".count).split(separator: "-").first,
                   let start = Int(startStr), start > 0, start < wavData.count {
                    let slice = wavData.subdata(in: start..<wavData.count)
                    return DownloadAudioFixtureFactory.chunkedStream(
                        data: slice,
                        url: url,
                        statusCode: 206,
                        headers: [
                            "Content-Length": "\(slice.count)",
                            "Content-Range": "bytes \(start)-\(wavData.count - 1)/\(wavData.count)",
                            "Content-Type": "audio/wav",
                            "Accept-Ranges": "bytes"
                        ]
                    )
                }
                return DownloadAudioFixtureFactory.chunkedStream(
                    data: wavData,
                    url: url,
                    headers: ["Content-Length": "\(wavData.count)", "Content-Type": "audio/wav", "Accept-Ranges": "bytes"]
                )
            }
        )

        let manager = DownloadTransferManager(
            client: JellyfinClient(transport: transport),
            rootDirectory: rootDir,
            qualityStore: DownloadQualityStore(keyValueStore: InMemoryAccountKeyValueStore()),
            configuration: DownloadTransferConfiguration(maxConcurrentDownloads: 3, recoveryPolicy: .fastForTests)
        )

        // Launch offline using saved AccountScope.
        await manager.activateScope(scope)

        // Orphans must be cleaned immediately.
        #expect(!FileManager.default.fileExists(atPath: orphanPublished.path))
        #expect(!FileManager.default.fileExists(atPath: orphanStaging.path))
        #expect(!FileManager.default.fileExists(atPath: transcodeStagingURL.path))
        #expect(FileManager.default.fileExists(atPath: partialURL.path))

        // Verify reconciled transfer records.
        let byID = Dictionary(manager.currentSummary().transfers.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        #expect(byID["crashed-direct"]?.state == .waitingForConnection)
        #expect(byID["crashed-direct"]?.bytesReceived == Int64(partialLength))
        #expect(byID["crashed-transcode"]?.state == .waitingForConnection)
        #expect(byID["crashed-transcode"]?.bytesReceived == 0)

        // Enqueue an additional track while still offline; it should persist as `.waitingForConnection`.
        await manager.enqueue(DownloadAudioFixtureFactory.makeTrack(id: "offline-enqueued", sizeBytes: Int64(wavData.count)))
        #expect(manager.currentSummary().pendingCount == 4)
        #expect(manager.currentSummary().waitingForConnectionCount == 4)

        // Attach verified session and verify the completed staging file needs no stream.
        let session = try DownloadAudioFixtureFactory.makeSession(serverID: scope.serverID, userID: scope.userID)
        await manager.attachSession(session, resumePending: true)
        await manager.waitUntilIdle()

        #expect(manager.availableItemIDs == Set(["crashed-direct", "crashed-transcode", "offline-enqueued", "complete"]))
        #expect(!transport.streamRequests.contains { $0.url?.pathComponents.contains("complete") == true })
        #expect(manager.currentSummary().pendingCount == 0)

        // Batch remove two items (simulating album removal).
        try await manager.removeDownloads(itemIDs: ["crashed-direct", "crashed-transcode"])
        #expect(manager.availableItemIDs == Set(["offline-enqueued", "complete"]))

        // Force a manifest write error without changing permissions outside the fixture.
        let manifest = storage.manifestURL(for: key)
        try FileManager.default.removeItem(at: manifest)
        try FileManager.default.createDirectory(at: manifest, withIntermediateDirectories: false)
        await #expect(throws: (any Error).self) { try await manager.removeDownload(itemID: "complete") }
        #expect(manager.currentSummary().downloadedRecord(forItemID: "complete") == nil)
        #expect(manager.availableItemIDs == ["offline-enqueued"])
    }
}
