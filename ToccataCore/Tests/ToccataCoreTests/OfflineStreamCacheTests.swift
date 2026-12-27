import AVFAudio
import Foundation
import os
import Testing
@testable import ToccataCore

private enum MockStreamError: Error {
    case droppedMidStream
    case unexpectedCall
}

/// Configurable mock HTTPTransport that supports chunk-by-chunk pull tracking for backpressure tests.
private final class MockStreamHTTPTransport: HTTPTransport, Sendable {
    struct RecordedRequest: Sendable {
        let url: URL?
        let headers: [String: String]
        let method: String?
    }

    private struct State: Sendable {
        var streamCalls: Int = 0
        var dataCalls: Int = 0
        var pulledChunkCounts: [Int] = []
        var recordedRequests: [RecordedRequest] = []
    }

    private let state = OSAllocatedUnfairLock(initialState: State())
    private let handler: @Sendable (URLRequest, Int, @escaping @Sendable () -> Void) async throws -> HTTPResponseChunkStream

    init(
        handler: @escaping @Sendable (URLRequest, Int, @escaping @Sendable () -> Void) async throws -> HTTPResponseChunkStream
    ) {
        self.handler = handler
    }

    var streamCallCount: Int { state.withLock { $0.streamCalls } }
    var dataCallCount: Int { state.withLock { $0.dataCalls } }
    var recordedRequests: [RecordedRequest] { state.withLock { $0.recordedRequests } }
    var pulledChunkCountForFirstStream: Int {
        state.withLock { $0.pulledChunkCounts.first ?? 0 }
    }

    func data(for request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        state.withLock {
            $0.dataCalls += 1
            $0.recordedRequests.append(RecordedRequest(
                url: request.url,
                headers: request.allHTTPHeaderFields ?? [:],
                method: request.httpMethod
            ))
        }
        let response = HTTPURLResponse(
            url: request.url ?? URL(string: "https://example.invalid")!,
            statusCode: 200,
            httpVersion: "HTTP/1.1",
            headerFields: nil
        )!
        return (Data(), response)
    }

    func stream(for request: URLRequest) async throws -> HTTPResponseChunkStream {
        let streamIndex = state.withLock { state -> Int in
            let idx = state.streamCalls
            state.streamCalls += 1
            state.pulledChunkCounts.append(0)
            state.recordedRequests.append(RecordedRequest(
                url: request.url,
                headers: request.allHTTPHeaderFields ?? [:],
                method: request.httpMethod
            ))
            return idx
        }

        let onPull: @Sendable () -> Void = { [weak self] in
            self?.state.withLock { state in
                if streamIndex < state.pulledChunkCounts.count {
                    state.pulledChunkCounts[streamIndex] += 1
                }
            }
        }
        return try await handler(request, streamIndex, onPull)
    }
}

private struct ByteCountOnlyValidator: StreamCacheFileValidator, Sendable {
    func validate(_ context: StreamCacheValidationContext) -> Bool {
        guard context.bytesWritten > 0 else { return false }
        if let httpLength = context.httpContentLength, httpLength > 0 {
            return context.bytesWritten == httpLength
        }
        return true
    }
}

private final class PausedStreamValidator: StreamCacheFileValidator, Sendable {
    let started = OSAllocatedUnfairLock(initialState: false)
    let release = DispatchSemaphore(value: 0)

    func validate(_ context: StreamCacheValidationContext) -> Bool {
        started.withLock { $0 = true }
        guard release.wait(timeout: .now() + 5) == .success else {
            Issue.record("Playback did not reach EOF while validation was paused")
            return false
        }
        return true
    }
}

@Suite("Offline Stream Cache & Incremental Caching Transport")
struct OfflineStreamCacheTests {

    private func makeTempDir(_ label: String) throws -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("toccata-offline-stream-\(label)-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    private func synthesizeWAVFixture(in directory: URL) throws -> (url: URL, data: Data, duration: Double) {
        let fixture = AudioFixtures.tracks[0]
        let url = try AudioFixtures.materialize(fixture, in: directory)
        let data = try Data(contentsOf: url)
        return (url, data, fixture.duration)
    }

    private func chunked(_ data: Data, chunkSize: Int) -> [Data] {
        var result: [Data] = []
        var offset = 0
        while offset < data.count {
            let end = min(data.count, offset + chunkSize)
            result.append(data.subdata(in: offset..<end))
            offset = end
        }
        return result
    }

    private func makeTrack(
        id: String = "track-1",
        container: String = "wav",
        codec: String = "pcm_s16le",
        bitrate: Int? = 1_411_200,
        channels: Int = 2,
        duration: Double = 3.0,
        sizeBytes: Int64? = nil
    ) -> JellyfinTrack {
        JellyfinTrack(
            id: id,
            title: "Track \(id)",
            artist: "Test Artist",
            albumID: "alb-1",
            albumTitle: "Test Album",
            productionYear: 2025,
            discNumber: 1,
            trackNumber: 1,
            durationSeconds: duration,
            mediaSourceID: "src-\(id)",
            container: container,
            codec: codec,
            bitrate: bitrate,
            sampleRate: 44_100,
            channels: channels,
            sizeBytes: sizeBytes
        )
    }

    private func makePullStream(
        chunks: [Data],
        url: URL,
        statusCode: Int = 200,
        contentType: String = "audio/wav",
        contentLength: Int64? = nil,
        failAfterChunkIndex: Int? = nil,
        onPull: @escaping @Sendable () -> Void
    ) -> HTTPResponseChunkStream {
        var headers: [String: String] = ["Content-Type": contentType]
        if let contentLength {
            headers["Content-Length"] = String(contentLength)
        }
        let response = HTTPURLResponse(
            url: url,
            statusCode: statusCode,
            httpVersion: "HTTP/1.1",
            headerFields: headers
        )!

        final class Cursor: @unchecked Sendable {
            var index = 0
        }
        let cursor = Cursor()
        let stream = AsyncThrowingStream<Data, Error>(unfolding: {
            if let failAfter = failAfterChunkIndex, cursor.index == failAfter {
                throw MockStreamError.droppedMidStream
            }
            guard cursor.index < chunks.count else {
                return nil
            }
            let chunk = chunks[cursor.index]
            cursor.index += 1
            onPull()
            return chunk
        })
        return HTTPResponseChunkStream(response: response, chunks: stream)
    }

    // MARK: - 1. Incremental Tee, Complete-Only Publish, Local Decode & Header Stripping

    @Test(arguments: [false, true])
    func deliversEOFBeforeValidationAndRespectsClearAll(clear: Bool) async throws {
        let directory = try makeTempDir("late-eof")
        defer { try? FileManager.default.removeItem(at: directory) }
        let validator = PausedStreamValidator()
        let cache = StreamCacheStore(rootDirectory: directory, validator: validator)
        let scope = AccountScope(serverID: "server", userID: "listener")
        let bytes = Data([1, 2, 3, 4])
        let upstream = MockStreamHTTPTransport { request, _, onPull in
            self.makePullStream(chunks: [bytes], url: request.url!, onPull: onPull)
        }
        let transport = StreamCachingHTTPTransport(upstream: upstream, cache: cache)
        let request = AudioStreamRequest(
            url: URL(string: "https://jellyfin.example/Audio/test/stream")!,
            requestedMode: .directStream, negotiatedMethod: .directStream
        )
        let bound = transport.bind(request, scope: scope, track: makeTrack(id: "test"))
        let response = try await transport.stream(for: bound.makeURLRequest())
        var received = Data()
        for try await chunk in response.chunks { received.append(chunk) }
        #expect(received == bytes)
        let deadline = ContinuousClock.now + .seconds(3)
        while !validator.started.withLock({ $0 }), ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(5))
        }
        #expect(validator.started.withLock { $0 })
        if clear {
            try await cache.clearAll()
        } else {
            await cache.reconcileStagingFiles()
            #expect(await cache.stats(for: scope).isEmpty)
        }
        validator.release.signal()
        await transport.waitForPendingCommits()
        #expect(await cache.cachedTrackIDs(for: scope) == (clear ? [] : ["test"]))
        if clear {
            #expect(!FileManager.default.fileExists(atPath: directory.appendingPathComponent("accounts").path))
        }
    }

    @Test func cancellationBeforeEOFPullDiscardsCompleteBody() async throws {
        let directory = try makeTempDir("cancel-eof")
        defer { try? FileManager.default.removeItem(at: directory) }
        let cache = StreamCacheStore(rootDirectory: directory, validator: ByteCountOnlyValidator())
        let scope = AccountScope(serverID: "server", userID: "listener")
        let upstream = MockStreamHTTPTransport { request, _, onPull in
            self.makePullStream(chunks: [Data([1])], url: request.url!, onPull: onPull)
        }
        let transport = StreamCachingHTTPTransport(upstream: upstream, cache: cache)
        let request = AudioStreamRequest(
            url: URL(string: "https://jellyfin.example/Audio/test/stream")!,
            requestedMode: .directStream, negotiatedMethod: .directStream
        )
        let bound = transport.bind(request, scope: scope, track: makeTrack(id: "test"))
        try await Task {
            let response = try await transport.stream(for: bound.makeURLRequest())
            var iterator = response.chunks.makeAsyncIterator()
            let body = try await iterator.next()
            #expect(body == Data([1]))
            withUnsafeCurrentTask { $0?.cancel() }
            _ = try? await iterator.next()
        }.value
        await transport.waitForPendingCommits()
        #expect(await cache.stats(for: scope).isEmpty)
        let staging = directory.appendingPathComponent("accounts/\(scope.storageKey)/staging")
        #expect(try FileManager.default.contentsOfDirectory(atPath: staging.path).isEmpty)
    }

    @Test func incrementalTeeCachesValidatedAudioAndDecodesLocally() async throws {
        let tempDir = try makeTempDir("tee-decode")
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let fixtureDir = tempDir.appendingPathComponent("fixtures", isDirectory: true)
        try FileManager.default.createDirectory(at: fixtureDir, withIntermediateDirectories: true)
        let wav = try synthesizeWAVFixture(in: fixtureDir)
        let chunks = chunked(wav.data, chunkSize: 8 * 1024)
        #expect(chunks.count > 4)

        let cache = StreamCacheStore(rootDirectory: tempDir.appendingPathComponent("cache", isDirectory: true))
        let upstream = MockStreamHTTPTransport { request, _, onPull in
            self.makePullStream(
                chunks: chunks,
                url: request.url!,
                statusCode: 200,
                contentType: "audio/wav",
                contentLength: Int64(wav.data.count),
                onPull: onPull
            )
        }
        let transport = StreamCachingHTTPTransport(upstream: upstream, cache: cache)

        let scope = AccountScope(serverID: "srv-1", userID: "usr-1")
        let track = makeTrack(id: "t-wav-1", container: "wav", codec: "pcm", duration: wav.duration, sizeBytes: Int64(wav.data.count))
        let url = URL(string: "https://jellyfin.example/Audio/t-wav-1/stream?static=true")!
        let request = AudioStreamRequest(
            url: url,
            headers: ["Authorization": "MediaBrowser Token=\"test-secret\""],
            expectedDuration: wav.duration,
            requestedMode: .directStream,
            negotiatedMethod: .directStream,
            sourceContainer: "wav",
            sourceCodec: "pcm",
            expectedContentLength: Int64(wav.data.count),
            selectedQuality: .maximum,
            directPlayEligibleAtMaximum: true
        )

        let bound = transport.bind(request, scope: scope, track: track)
        let responseStream = try await transport.stream(for: bound.makeURLRequest())

        var received = Data()
        for try await chunk in responseStream.chunks {
            received.append(chunk)
        }

        // Single upstream HTTP request, exact bytes received, internal token header stripped.
        #expect(upstream.streamCallCount == 1)
        #expect(received == wav.data)
        let forwardedHeaders = upstream.recordedRequests.first?.headers ?? [:]
        #expect(forwardedHeaders[StreamCachingHTTPTransport.internalTokenHeader] == nil)
        #expect(forwardedHeaders["Authorization"] == "MediaBrowser Token=\"test-secret\"")

        // Cached file is now resolvable and playable via LocalFileAudioDecoder.
        await transport.waitForPendingCommits()
        let plan = StreamPlaybackPlanner.plan(track: track, quality: .maximum)
        let cachedURL = await cache.cachedFileURL(for: track, scope: scope, plan: plan)
        #expect(cachedURL != nil)
        if let cachedURL {
            #expect(cachedURL.pathExtension.lowercased() == "wav")
            let decoder = try LocalFileAudioDecoder(url: cachedURL, expectedDuration: wav.duration)
            let buffer = try decoder.readNextBuffer(frameCapacity: 2048)
            #expect((buffer?.frameLength ?? 0) > 0)
        }
    }

    // MARK: - 2. Pull-Driven Backpressure & Early Cancellation Cleanup

    @Test func preservesPullDrivenBackpressureAndDiscardsEarlyCancellation() async throws {
        let tempDir = try makeTempDir("backpressure")
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let chunks = (0..<10).map { Data(repeating: UInt8($0 + 1), count: 4096) }
        let totalSize = Int64(chunks.reduce(0) { $0 + $1.count })

        let cache = StreamCacheStore(
            rootDirectory: tempDir.appendingPathComponent("cache", isDirectory: true),
            validator: ByteCountOnlyValidator()
        )
        let upstream = MockStreamHTTPTransport { request, _, onPull in
            self.makePullStream(
                chunks: chunks,
                url: request.url!,
                statusCode: 200,
                contentType: "audio/mpeg",
                contentLength: totalSize,
                onPull: onPull
            )
        }
        let transport = StreamCachingHTTPTransport(upstream: upstream, cache: cache)
        let scope = AccountScope(serverID: "srv-bp", userID: "usr-bp")
        let track = makeTrack(id: "t-bp", container: "mp3", codec: "mp3", sizeBytes: totalSize)
        let request = AudioStreamRequest(
            url: URL(string: "https://jellyfin.example/Audio/t-bp/stream?static=true")!,
            requestedMode: .directStream,
            negotiatedMethod: .directStream,
            sourceContainer: "mp3",
            sourceCodec: "mp3",
            expectedContentLength: totalSize
        )
        let bound = transport.bind(request, scope: scope, track: track)

        do {
            let chunkStream = try await transport.stream(for: bound.makeURLRequest())
            var iterator = chunkStream.chunks.makeAsyncIterator()

            // Before pulling, upstream has not been drained.
            #expect(upstream.pulledChunkCountForFirstStream == 0)

            let first = try await iterator.next()
            #expect(first?.count == 4096)
            #expect(upstream.pulledChunkCountForFirstStream == 1)

            let second = try await iterator.next()
            #expect(second?.count == 4096)
            #expect(upstream.pulledChunkCountForFirstStream == 2)
            // Stop iterating early (simulates user skipping track).
        }

        // Upstream was never drained beyond the 2 pulled chunks and nothing was published.
        #expect(upstream.pulledChunkCountForFirstStream == 2)
        let stats = await cache.stats(for: scope)
        #expect(stats.entryCount == 0)
        #expect(stats.totalBytes == 0)

        // Staging directory must not retain leaked partial files.
        let stagingDir = tempDir
            .appendingPathComponent("cache/accounts/\(scope.storageKey)/staging", isDirectory: true)
        let remaining = (try? FileManager.default.contentsOfDirectory(atPath: stagingDir.path)) ?? []
        #expect(remaining.isEmpty)
    }

    // MARK: - 3. Complete-Only Validation Rejects Truncated, Errored, Corrupt, Range & Seeked Streams

    @Test func rejectsTruncatedErroredCorruptRangeAndSeekedStreams() async throws {
        let tempDir = try makeTempDir("validation")
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let fixtureDir = tempDir.appendingPathComponent("fixtures", isDirectory: true)
        try FileManager.default.createDirectory(at: fixtureDir, withIntermediateDirectories: true)
        let wav = try synthesizeWAVFixture(in: fixtureDir)

        let cache = StreamCacheStore(rootDirectory: tempDir.appendingPathComponent("cache", isDirectory: true))
        let scope = AccountScope(serverID: "srv-val", userID: "usr-val")

        // A. Truncated Content-Length (server claims full length, delivers half).
        do {
            let halfData = wav.data.prefix(wav.data.count / 2)
            let upstream = MockStreamHTTPTransport { req, _, onPull in
                self.makePullStream(
                    chunks: self.chunked(Data(halfData), chunkSize: 4096),
                    url: req.url!,
                    statusCode: 200,
                    contentType: "audio/wav",
                    contentLength: Int64(wav.data.count),
                    onPull: onPull
                )
            }
            let transport = StreamCachingHTTPTransport(upstream: upstream, cache: cache)
            let track = makeTrack(id: "t-trunc", container: "wav", codec: "pcm", sizeBytes: Int64(wav.data.count))
            let req = AudioStreamRequest(
                url: URL(string: "https://jellyfin.example/Audio/t-trunc/stream?static=true")!,
                requestedMode: .directStream,
                negotiatedMethod: .directStream,
                sourceContainer: "wav",
                sourceCodec: "pcm",
                expectedContentLength: Int64(wav.data.count)
            )
            let bound = transport.bind(req, scope: scope, track: track)
            let stream = try await transport.stream(for: bound.makeURLRequest())
            for try await _ in stream.chunks {}
            await transport.waitForPendingCommits()
            #expect(await cache.stats(for: scope).entryCount == 0)
        }

        // B. Mid-stream network error.
        do {
            let parts = chunked(wav.data, chunkSize: 8192)
            let upstream = MockStreamHTTPTransport { req, _, onPull in
                self.makePullStream(
                    chunks: parts,
                    url: req.url!,
                    statusCode: 200,
                    contentType: "audio/wav",
                    contentLength: Int64(wav.data.count),
                    failAfterChunkIndex: 2,
                    onPull: onPull
                )
            }
            let transport = StreamCachingHTTPTransport(upstream: upstream, cache: cache)
            let track = makeTrack(id: "t-err", container: "wav", codec: "pcm", sizeBytes: Int64(wav.data.count))
            let req = AudioStreamRequest(
                url: URL(string: "https://jellyfin.example/Audio/t-err/stream?static=true")!,
                requestedMode: .directStream,
                negotiatedMethod: .directStream,
                sourceContainer: "wav",
                sourceCodec: "pcm",
                expectedContentLength: Int64(wav.data.count)
            )
            let bound = transport.bind(req, scope: scope, track: track)
            let stream = try await transport.stream(for: bound.makeURLRequest())
            var threw = false
            do {
                for try await _ in stream.chunks {}
            } catch {
                threw = true
            }
            #expect(threw)
            #expect(await cache.stats(for: scope).entryCount == 0)
        }

        // C. Corrupt non-audio payload (HTML error body returned with 200 OK).
        do {
            let bogus = Data("<html><body>Server error</body></html>".utf8)
            let upstream = MockStreamHTTPTransport { req, _, onPull in
                self.makePullStream(
                    chunks: [bogus],
                    url: req.url!,
                    statusCode: 200,
                    contentType: "audio/wav",
                    contentLength: Int64(bogus.count),
                    onPull: onPull
                )
            }
            let transport = StreamCachingHTTPTransport(upstream: upstream, cache: cache)
            let track = makeTrack(id: "t-html", container: "wav", codec: "pcm", sizeBytes: Int64(bogus.count))
            let req = AudioStreamRequest(
                url: URL(string: "https://jellyfin.example/Audio/t-html/stream?static=true")!,
                requestedMode: .directStream,
                negotiatedMethod: .directStream,
                sourceContainer: "wav",
                sourceCodec: "pcm",
                expectedContentLength: Int64(bogus.count)
            )
            let bound = transport.bind(req, scope: scope, track: track)
            let stream = try await transport.stream(for: bound.makeURLRequest())
            for try await _ in stream.chunks {}
            await transport.waitForPendingCommits()
            #expect(await cache.stats(for: scope).entryCount == 0)
        }

        // D. Byte-range request and seeked transcode (StartTimeTicks > 0) and HTTP 206.
        do {
            let upstream = MockStreamHTTPTransport { req, _, onPull in
                let status = req.value(forHTTPHeaderField: "Range") != nil ? 206 : 200
                return self.makePullStream(
                    chunks: [wav.data],
                    url: req.url!,
                    statusCode: status,
                    contentType: "audio/wav",
                    contentLength: Int64(wav.data.count),
                    onPull: onPull
                )
            }
            let transport = StreamCachingHTTPTransport(upstream: upstream, cache: cache)
            let track = makeTrack(id: "t-partial", container: "wav", codec: "pcm", sizeBytes: Int64(wav.data.count))

            // Range header request
            let rangeReq = transport.bind(
                AudioStreamRequest(
                    url: URL(string: "https://jellyfin.example/Audio/t-partial/stream?static=true")!,
                    requestedMode: .directStream,
                    negotiatedMethod: .directStream,
                    sourceContainer: "wav",
                    sourceCodec: "pcm"
                ),
                scope: scope,
                track: track
            )
            let s1 = try await transport.stream(for: rangeReq.makeURLRequest(byteRange: 0...Int64(wav.data.count - 1)))
            for try await _ in s1.chunks {}
            #expect(await cache.stats(for: scope).entryCount == 0)

            // Seeked transcode with StartTimeTicks > 0
            let seekedReq = transport.bind(
                AudioStreamRequest(
                    url: URL(string: "https://jellyfin.example/Audio/t-partial/stream.mp3?StartTimeTicks=300000000")!,
                    requestedMode: .transcoded,
                    negotiatedMethod: .transcoded,
                    negotiatedTranscodeContainer: "mp3",
                    negotiatedTranscodeCodec: "mp3"
                ),
                scope: scope,
                track: track
            )
            let s2 = try await transport.stream(for: seekedReq.makeURLRequest())
            for try await _ in s2.chunks {}
            #expect(await cache.stats(for: scope).entryCount == 0)
        }

        // E. Chunked transcode (no Content-Length) that finishes way shorter than expectedDuration.
        do {
            let upstream = MockStreamHTTPTransport { req, _, onPull in
                self.makePullStream(
                    chunks: [wav.data],
                    url: req.url!,
                    statusCode: 200,
                    contentType: "audio/wav",
                    contentLength: nil,
                    onPull: onPull
                )
            }
            let transport = StreamCachingHTTPTransport(upstream: upstream, cache: cache)
            // Actual WAV fixture is ~2-4s, claim expectedDuration = 120s so ratio check rejects it.
            let track = makeTrack(id: "t-chunked-short", container: "wav", codec: "pcm", duration: 120.0)
            let req = AudioStreamRequest(
                url: URL(string: "https://jellyfin.example/Audio/t-chunked-short/transcode")!,
                expectedDuration: 120.0,
                requestedMode: .transcoded,
                negotiatedMethod: .transcoded,
                negotiatedTranscodeContainer: "wav",
                negotiatedTranscodeCodec: "pcm",
                selectedQuality: .medium
            )
            let bound = transport.bind(req, scope: scope, track: track)
            let stream = try await transport.stream(for: bound.makeURLRequest())
            for try await _ in stream.chunks {}
            await transport.waitForPendingCommits()
            #expect(await cache.stats(for: scope).entryCount == 0)
        }
    }

    // MARK: - 4. Quality-Aware Reuse Rules

    @Test func qualityAwareReusePreventsDowngradeAndReusesEligibleDirectOrHigherQuality() async throws {
        let tempDir = try makeTempDir("quality")
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let cache = StreamCacheStore(
            rootDirectory: tempDir.appendingPathComponent("cache", isDirectory: true),
            validator: ByteCountOnlyValidator()
        )
        let scope = AccountScope(serverID: "srv-q", userID: "usr-q")

        let payload = Data(repeating: 0x55, count: 8192)
        let fileURL = tempDir.appendingPathComponent("sample.aac")
        try payload.write(to: fileURL)

        // Store a Low (128 kbps) transcoded copy for track-low.
        let lowTrack = makeTrack(id: "track-low", container: "flac", codec: "flac", bitrate: 1_000_000, channels: 2)
        let lowVariant = StreamCacheVariant.transcoded(quality: .low, codec: "aac", container: "aac", maxBitrate: 128_000, channels: 2)
        let lowDesc = StreamCacheRequestDescriptor(
            scope: scope,
            trackID: lowTrack.id,
            mediaSourceID: lowTrack.mediaSourceID,
            variant: lowVariant,
            preferredFileExtension: "aac"
        )
        let storedLow = try await cache.storeValidatedFile(from: fileURL, descriptor: lowDesc)
        #expect(storedLow != nil)

        // Requesting Maximum (direct) or High (320k) must NOT reuse 128k transcode online.
        let maxPlan = StreamPlaybackPlanner.plan(track: lowTrack, quality: .maximum)
        let highPlan = StreamPlaybackPlanner.plan(track: lowTrack, quality: .high)
        let lowPlan = StreamPlaybackPlanner.plan(track: lowTrack, quality: .low)
        let saverPlan = StreamPlaybackPlanner.plan(track: lowTrack, quality: .dataSaver)

        #expect(await cache.cachedFileURL(for: lowTrack, scope: scope, plan: maxPlan, policy: .qualityAware) == nil)
        #expect(await cache.cachedFileURL(for: lowTrack, scope: scope, plan: highPlan, policy: .qualityAware) == nil)
        // Matching Low (128k) or lower Data Saver (96k) CAN reuse the cached 128k stream.
        #expect(await cache.cachedFileURL(for: lowTrack, scope: scope, plan: lowPlan, policy: .qualityAware) != nil)
        #expect(await cache.cachedFileURL(for: lowTrack, scope: scope, plan: saverPlan, policy: .qualityAware) != nil)
        // Offline fallback can still play the 128k cached copy even if setting is Maximum.
        #expect(await cache.cachedFileURL(for: lowTrack, scope: scope, plan: maxPlan, policy: .offlineBestAvailable) != nil)

        let unsupported = StreamCacheVariant.transcoded(
            quality: .dataSaver, codec: "unknown", container: "unknown", maxBitrate: 96_000, channels: 2
        )
        #expect(await cache.cachedFileURL(forTrackID: lowTrack.id, mediaSourceID: lowTrack.mediaSourceID,
                                          scope: scope, variant: unsupported) == nil)

        // Store a Direct FLAC copy for track-direct.
        let directTrack = makeTrack(id: "track-direct", container: "flac", codec: "flac", bitrate: 950_000, channels: 2)
        let directDesc = StreamCacheRequestDescriptor(
            scope: scope,
            trackID: directTrack.id,
            mediaSourceID: directTrack.mediaSourceID,
            variant: .direct(container: "flac", codec: "flac", channels: 2),
            preferredFileExtension: "flac"
        )
        #expect(try await cache.storeValidatedFile(from: fileURL, descriptor: directDesc) != nil)

        let directMaxPlan = StreamPlaybackPlanner.plan(track: directTrack, quality: .maximum)
        let directLowPlan = StreamPlaybackPlanner.plan(track: directTrack, quality: .low)
        // Direct cached file satisfies Maximum AND avoids transcoding at Low when direct-play eligible.
        #expect(await cache.cachedFileURL(for: directTrack, scope: scope, plan: directMaxPlan, policy: .qualityAware) != nil)
        #expect(await cache.cachedFileURL(for: directTrack, scope: scope, plan: directLowPlan, policy: .qualityAware) != nil)
        // Exact variant mode (e.g. forced-transcode diagnostics) does NOT substitute direct for transcode.
        #expect(await cache.cachedFileURL(for: directTrack, scope: scope, plan: directLowPlan, policy: .exactVariant) == nil)

        // Multichannel (6ch) request must NOT reuse a 2ch transcoded entry online.
        let multiTrack = makeTrack(id: "track-low", container: "flac", codec: "flac", bitrate: 1_500_000, channels: 6)
        let multiPlan = StreamPlaybackPlanner.plan(
            track: multiTrack,
            quality: .low,
            route: .multichannel(routeName: "HDMI", channels: 6)
        )
        #expect(await cache.cachedFileURL(for: multiTrack, scope: scope, plan: multiPlan, policy: .qualityAware) == nil)
    }

    // MARK: - 5. Bounded LRU Eviction & Dynamic Budget Reduction

    @Test func prunesOrphansButDefersWhenIndexIsUnreadable() async throws {
        let root = try makeTempDir("orphaned-stream")
        defer { try? FileManager.default.removeItem(at: root) }
        let scope = AccountScope(serverID: "server", userID: "user")
        let folder = root.appending(path: "accounts/\(scope.storageKey)")
        let index = folder.appending(path: "index.json")
        let files = folder.appending(path: "files")
        let input = root.appending(path: "input.mp3")
        try Data(repeating: 1, count: 100).write(to: input)
        let descriptor = StreamCacheRequestDescriptor(scope: scope, trackID: "A", variant: .direct(container: "mp3", codec: "mp3"))
        func launch() -> StreamCacheStore { StreamCacheStore(rootDirectory: root, validator: ByteCountOnlyValidator()) }
        let cache = launch()
        let entry = try #require(try await cache.storeValidatedFile(from: input, descriptor: descriptor))
        let orphan = files.appending(path: "unindexed.mp3")
        try Data([1]).write(to: orphan)
        let fm = FileManager.default
        let valid = try Data(contentsOf: index)
        try fm.removeItem(at: index)
        try fm.createDirectory(at: index, withIntermediateDirectories: false)
        let retry = launch()
        let oldLimit = await retry.maxBytes()
        await #expect(throws: (any Error).self) {
            try await retry.setMaxBytes(1, enforcingIn: [scope])
        }
        #expect(await retry.maxBytes() == oldLimit)
        #expect(await retry.stats(for: scope).entryCount == 0)
        #expect(fm.fileExists(atPath: orphan.path))
        try fm.removeItem(at: index)
        try valid.write(to: index)
        #expect(await retry.stats(for: scope).entryCount == 1)
        #expect(!fm.fileExists(atPath: orphan.path))
        #expect(fm.fileExists(atPath: files.appending(path: entry.filename).path))

        try Data("bad index".utf8).write(to: index)
        #expect(await launch().stats(for: scope).entryCount == 0)
        #expect(try fm.contentsOfDirectory(atPath: files.path).isEmpty)
    }

    @Test func enforcesBoundedLRUEvictionAndOversizedSkip() async throws {
        let tempDir = try makeTempDir("lru")
        defer { try? FileManager.default.removeItem(at: tempDir) }

        // Budget holds 2 entries of 10 KiB each (22 KiB cap).
        let cache = StreamCacheStore(
            rootDirectory: tempDir.appendingPathComponent("cache", isDirectory: true),
            configuration: StreamCacheConfiguration(maxBytes: 22 * 1024),
            validator: ByteCountOnlyValidator()
        )
        let scope = AccountScope(serverID: "srv-lru", userID: "usr-lru")

        let file10K = tempDir.appendingPathComponent("chunk10k.mp3")
        try Data(repeating: 0x11, count: 10 * 1024).write(to: file10K)

        let variant = StreamCacheVariant.direct(container: "mp3", codec: "mp3")
        _ = try await cache.storeValidatedFile(from: file10K, descriptor: .init(scope: scope, trackID: "A", variant: variant, preferredFileExtension: "mp3"))
        try await Task.sleep(for: .milliseconds(15))
        _ = try await cache.storeValidatedFile(from: file10K, descriptor: .init(scope: scope, trackID: "B", variant: variant, preferredFileExtension: "mp3"))
        try await Task.sleep(for: .milliseconds(15))

        // Touch A so B becomes least recently used.
        #expect(await cache.cachedFileURL(forTrackID: "A", scope: scope, variant: variant) != nil)
        try await Task.sleep(for: .milliseconds(15))

        // Adding C must evict B and retain A + C within 22 KiB.
        _ = try await cache.storeValidatedFile(from: file10K, descriptor: .init(scope: scope, trackID: "C", variant: variant, preferredFileExtension: "mp3"))

        let stats = await cache.stats(for: scope)
        #expect(stats.entryCount == 2)
        #expect(stats.totalBytes <= 22 * 1024)
        #expect(await cache.cachedFileURL(forTrackID: "A", scope: scope, variant: variant) != nil)
        #expect(await cache.cachedFileURL(forTrackID: "B", scope: scope, variant: variant) == nil)
        #expect(await cache.cachedFileURL(forTrackID: "C", scope: scope, variant: variant) != nil)

        // Shrinking maxBytes dynamically evicts down to 1 entry.
        try await cache.setMaxBytes(12 * 1024, enforcingIn: [scope])
        let shrunk = await cache.stats(for: scope)
        #expect(shrunk.entryCount == 1)
        #expect(shrunk.totalBytes <= 12 * 1024)

        // Entry larger than maxBytes is refused without corrupting existing entries.
        let file30K = tempDir.appendingPathComponent("big30k.mp3")
        try Data(repeating: 0x22, count: 30 * 1024).write(to: file30K)
        let bigResult = try await cache.storeValidatedFile(from: file30K, descriptor: .init(scope: scope, trackID: "BIG", variant: variant, preferredFileExtension: "mp3"))
        #expect(bigResult == nil)
        #expect(await cache.stats(for: scope).entryCount == 1)
    }

    // MARK: - 6. Clear Stream Cache Preserves Explicit Downloads & Artwork

    @Test func clearStreamCacheDoesNotDeleteExplicitDownloadsOrArtwork() async throws {
        let tempDir = try makeTempDir("separation")
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let downloadsDir = tempDir.appendingPathComponent("ExplicitDownloads", isDirectory: true)
        try FileManager.default.createDirectory(at: downloadsDir, withIntermediateDirectories: true)
        let explicitDownloadFile = downloadsDir.appendingPathComponent("saved-song.flac")
        try Data(repeating: 0x77, count: 4096).write(to: explicitDownloadFile)

        let artworkStore = OfflineArtworkStore(rootDirectory: tempDir.appendingPathComponent("OfflineArtwork", isDirectory: true))
        let streamCache = StreamCacheStore(
            rootDirectory: tempDir.appendingPathComponent("StreamCache", isDirectory: true),
            validator: ByteCountOnlyValidator()
        )
        let scope = AccountScope(serverID: "srv-sep", userID: "usr-sep")

        // Store artwork + stream cache entry.
        let png = Self.makeTinyPNG()
        _ = try await artworkStore.store(imageData: png, itemID: "alb-1", kind: .album, imageTag: "v1", pixelSize: 600, scope: scope)
        let streamFile = tempDir.appendingPathComponent("stream.mp3")
        try Data(repeating: 0x33, count: 4096).write(to: streamFile)
        _ = try await streamCache.storeValidatedFile(
            from: streamFile,
            descriptor: .init(scope: scope, trackID: "t1", variant: .direct(container: "mp3", codec: "mp3"), preferredFileExtension: "mp3")
        )

        #expect(await streamCache.stats(for: scope).entryCount == 1)
        #expect(await artworkStore.stats(for: scope).entryCount == 1)

        // Clear ONLY stream cache.
        try await streamCache.clear(scope: scope)

        #expect(await streamCache.stats(for: scope).isEmpty)
        #expect(FileManager.default.fileExists(atPath: explicitDownloadFile.path))
        #expect(await artworkStore.stats(for: scope).entryCount == 1)
        #expect(await artworkStore.cachedImageDataOffline(itemID: "alb-1", scope: scope, expectedTag: "v1") == png)
    }

    // MARK: - 7. Account Isolation, Clear-While-Streaming Race Guard & Restart Persistence

    @Test func accountIsolationSignOutPurgeClearRaceAndRestartPersistence() async throws {
        let tempDir = try makeTempDir("isolation")
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let cacheRoot = tempDir.appendingPathComponent("StreamCache", isDirectory: true)
        let cache = StreamCacheStore(rootDirectory: cacheRoot, validator: ByteCountOnlyValidator())
        let scopeA = AccountScope(serverID: "srv-1", userID: "user-A")
        let scopeB = AccountScope(serverID: "srv-1", userID: "user-B")
        let variant = StreamCacheVariant.direct(container: "mp3", codec: "mp3")

        let file = tempDir.appendingPathComponent("song.mp3")
        try Data(repeating: 0x42, count: 4096).write(to: file)
        _ = try await cache.storeValidatedFile(from: file, descriptor: .init(scope: scopeA, trackID: "t-shared", variant: variant, preferredFileExtension: "mp3"))
        _ = try await cache.storeValidatedFile(from: file, descriptor: .init(scope: scopeB, trackID: "t-b-only", variant: variant, preferredFileExtension: "mp3"))

        // Scope B cannot see Scope A's track.
        #expect(await cache.cachedFileURL(forTrackID: "t-shared", scope: scopeA, variant: variant) != nil)
        #expect(await cache.cachedFileURL(forTrackID: "t-shared", scope: scopeB, variant: variant) == nil)

        // Simulated restart with a fresh StreamCacheStore instance.
        let restarted = StreamCacheStore(rootDirectory: cacheRoot, validator: ByteCountOnlyValidator())
        #expect(await restarted.cachedFileURL(forTrackID: "t-shared", scope: scopeA, variant: variant) != nil)

        // Mid-stream clear prevents in-flight tee from resurrecting deleted cache.
        let chunks = [Data(repeating: 0x01, count: 2048), Data(repeating: 0x02, count: 2048)]
        let upstream = MockStreamHTTPTransport { req, _, onPull in
            self.makePullStream(
                chunks: chunks,
                url: req.url!,
                statusCode: 200,
                contentType: "audio/mpeg",
                contentLength: 4096,
                onPull: onPull
            )
        }
        let transport = StreamCachingHTTPTransport(upstream: upstream, cache: restarted)
        let track = makeTrack(id: "t-race", container: "mp3", codec: "mp3", sizeBytes: 4096)
        let bound = transport.bind(
            AudioStreamRequest(
                url: URL(string: "https://jellyfin.example/Audio/t-race/stream?static=true")!,
                requestedMode: .directStream,
                negotiatedMethod: .directStream,
                sourceContainer: "mp3",
                sourceCodec: "mp3",
                expectedContentLength: 4096
            ),
            scope: scopeA,
            track: track
        )
        let stream = try await transport.stream(for: bound.makeURLRequest())
        var iterator = stream.chunks.makeAsyncIterator()
        _ = try await iterator.next() // chunk 1 written to staging
        try await restarted.clear(scope: scopeA) // clear while stream is in flight!
        _ = try await iterator.next() // chunk 2
        _ = try await iterator.next() // EOF
        await transport.waitForPendingCommits()

        #expect(await restarted.stats(for: scopeA).isEmpty)
        // Scope B remains unaffected by Scope A's clear/purge.
        #expect(await restarted.cachedFileURL(forTrackID: "t-b-only", scope: scopeB, variant: variant) != nil)

        // Orphaned staging reconciliation cleans stray files.
        let orphanDir = cacheRoot.appendingPathComponent("accounts/\(scopeB.storageKey)/staging", isDirectory: true)
        try FileManager.default.createDirectory(at: orphanDir, withIntermediateDirectories: true)
        let orphanFile = orphanDir.appendingPathComponent("crashed.mp3")
        try Data([1, 2, 3]).write(to: orphanFile)
        await restarted.reconcileStagingFiles()
        #expect(!FileManager.default.fileExists(atPath: orphanFile.path))
    }

    @Test func clearDuringResponseHeadersPreventsLateCacheWrite() async throws {
        let directory = try makeTempDir("clear-before-headers")
        defer { try? FileManager.default.removeItem(at: directory) }
        let cache = StreamCacheStore(rootDirectory: directory, validator: ByteCountOnlyValidator())
        let scope = AccountScope(serverID: "server", userID: "listener")
        let bytes = Data([1, 2, 3, 4])
        let upstream = MockStreamHTTPTransport { request, _, onPull in
            try await cache.clear(scope: scope)
            return self.makePullStream(chunks: [bytes], url: request.url!, onPull: onPull)
        }
        let transport = StreamCachingHTTPTransport(upstream: upstream, cache: cache)
        let request = AudioStreamRequest(
            url: URL(string: "https://jellyfin.example/Audio/shared/stream")!,
            requestedMode: .directStream,
            negotiatedMethod: .directStream
        )
        let bound = transport.bind(request, scope: scope, track: makeTrack(id: "shared"))
        let response = try await transport.stream(for: bound.makeURLRequest())
        var received = Data()
        for try await chunk in response.chunks { received.append(chunk) }
        await transport.waitForPendingCommits()

        #expect(received == bytes)
        #expect(await cache.stats(for: scope).isEmpty)
    }

    @Test func sharedURLDoesNotCacheUnboundOrInvalidatedAccountRequests() async throws {
        let directory = try makeTempDir("shared-url")
        defer { try? FileManager.default.removeItem(at: directory) }
        let cache = StreamCacheStore(rootDirectory: directory, validator: ByteCountOnlyValidator())
        let scopeA = AccountScope(serverID: "server", userID: "listener-a")
        let scopeB = AccountScope(serverID: "server", userID: "listener-b")
        let bytes = Data([1, 2, 3, 4])
        let upstream = MockStreamHTTPTransport { request, _, onPull in
            self.makePullStream(chunks: [bytes], url: request.url!, onPull: onPull)
        }
        let transport = StreamCachingHTTPTransport(upstream: upstream, cache: cache)
        let request = AudioStreamRequest(
            url: URL(string: "https://jellyfin.example/Audio/shared/stream")!,
            requestedMode: .directStream,
            negotiatedMethod: .directStream
        )
        let track = makeTrack(id: "shared")
        let boundA = transport.bind(request, scope: scopeA, track: track)
        transport.unbind(scope: scopeA)
        let boundB = transport.bind(request, scope: scopeB, track: track)

        for excluded in [boundA, request] {
            let response = try await transport.stream(for: excluded.makeURLRequest())
            for try await _ in response.chunks {}
            await transport.waitForPendingCommits()
        }
        #expect(await cache.stats(for: scopeA).isEmpty)
        #expect(await cache.stats(for: scopeB).isEmpty)

        let response = try await transport.stream(for: boundB.makeURLRequest())
        for try await _ in response.chunks {}
        await transport.waitForPendingCommits()
        #expect(await cache.cachedTrackIDs(for: scopeB) == ["shared"])
    }

    // MARK: - 8. Zero Credentials, Hostnames, or Raw IDs on Disk

    @Test func neverPersistsCredentialsHostnamesOrRawAccountIDsOnDisk() async throws {
        let tempDir = try makeTempDir("privacy")
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let cacheRoot = tempDir.appendingPathComponent("StreamCache", isDirectory: true)
        let cache = StreamCacheStore(rootDirectory: cacheRoot, validator: ByteCountOnlyValidator())
        let payload = Data(repeating: 0xAA, count: 4096)
        let upstream = MockStreamHTTPTransport { req, _, onPull in
            self.makePullStream(
                chunks: [payload],
                url: req.url!,
                statusCode: 200,
                contentType: "audio/mpeg",
                contentLength: Int64(payload.count),
                onPull: onPull
            )
        }
        let transport = StreamCachingHTTPTransport(upstream: upstream, cache: cache)
        let scope = AccountScope(serverID: "raw-server-id-999", userID: "raw-user-id-888")
        let track = makeTrack(id: "t-priv", container: "mp3", codec: "mp3", sizeBytes: Int64(payload.count))
        let req = AudioStreamRequest(
            url: URL(string: "https://secret-home-nas.example:8920/jellyfin/Audio/t-priv/stream?api_key=query-secret-xyz")!,
            headers: [
                "Authorization": "MediaBrowser Token=\"super-secret-token-123\"",
                "X-Emby-Token": "emby-secret-456"
            ],
            requestedMode: .directStream,
            negotiatedMethod: .directStream,
            sourceContainer: "mp3",
            sourceCodec: "mp3",
            expectedContentLength: Int64(payload.count)
        )
        let bound = transport.bind(req, scope: scope, track: track)
        let stream = try await transport.stream(for: bound.makeURLRequest())
        for try await _ in stream.chunks {}
        await transport.waitForPendingCommits()

        #expect(await cache.stats(for: scope).entryCount == 1)

        let forbidden = [
            "super-secret-token-123",
            "emby-secret-456",
            "query-secret-xyz",
            "secret-home-nas.example",
            "raw-server-id-999",
            "raw-user-id-888"
        ]
        let enumerator = FileManager.default.enumerator(at: cacheRoot, includingPropertiesForKeys: [.isRegularFileKey])
        while let fileURL = enumerator?.nextObject() as? URL {
            let relativePath = fileURL.path.replacingOccurrences(of: cacheRoot.path, with: "")
            for secret in forbidden {
                #expect(!relativePath.contains(secret))
            }
            if (try? fileURL.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true,
               let text = try? String(contentsOf: fileURL, encoding: .utf8) {
                for secret in forbidden {
                    #expect(!text.contains(secret))
                }
            }
        }
    }

    // Minimal valid 1x1 RGB PNG.
    private static func makeTinyPNG() -> Data {
        let base64 = "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAIAAACQd1PeAAAADElEQVR4nGP4z8AAAAMBAQDJ/pLvAAAAAElFTkSuQmCC"
        return Data(base64Encoded: base64)!
    }
}
