import AudioToolbox
import AVFAudio
import Foundation
import Testing
@testable import ToccataCore

// MARK: - Mock HTTP Transport

private final class MockHTTPTransport: HTTPTransport, @unchecked Sendable {
    typealias DataHandler = @Sendable (URLRequest) async throws -> (Data, HTTPURLResponse)
    typealias StreamHandler = @Sendable (URLRequest) async throws -> HTTPResponseChunkStream

    private let lock = NSLock()
    private var _recordedRequests: [URLRequest] = []
    private let dataHandler: DataHandler
    private let streamHandler: StreamHandler

    var recordedRequests: [URLRequest] {
        lock.lock()
        defer { lock.unlock() }
        return _recordedRequests
    }

    init(
        dataHandler: @escaping DataHandler,
        streamHandler: @escaping StreamHandler = { req in
            let url = req.url ?? URL(string: "https://example.invalid")!
            let resp = HTTPURLResponse(url: url, statusCode: 404, httpVersion: nil, headerFields: nil)!
            return HTTPResponseChunkStream(response: resp, chunks: AsyncThrowingStream { $0.finish() })
        }
    ) {
        self.dataHandler = dataHandler
        self.streamHandler = streamHandler
    }

    func data(for request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        lock.withLock { _recordedRequests.append(request) }
        return try await dataHandler(request)
    }

    func stream(for request: URLRequest) async throws -> HTTPResponseChunkStream {
        lock.withLock { _recordedRequests.append(request) }
        return try await streamHandler(request)
    }
}

// MARK: - Synthetic PCM / WAV Test Helpers

private enum SyntheticAudioBuilder {
    static func writeSineWAV(
        to url: URL,
        sampleRate: Double = 44_100,
        channels: Int = 2,
        frameCount: Int,
        frequency: Double = 440,
        startFrameOffset: Int = 0,
        amplitude: Float = 0.25
    ) throws {
        let format: AVAudioFormat
        if channels <= 2 {
            format = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: sampleRate, channels: AVAudioChannelCount(channels), interleaved: false)!
        } else {
            let layout = AVAudioChannelLayout(layoutTag: kAudioChannelLayoutTag_DiscreteInOrder | AVAudioChannelCount(channels))!
            format = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: sampleRate, interleaved: false, channelLayout: layout)
        }

        let settings: [String: Any] = [
            AVFormatIDKey: kAudioFormatLinearPCM,
            AVSampleRateKey: sampleRate,
            AVNumberOfChannelsKey: channels,
            AVLinearPCMBitDepthKey: 16,
            AVLinearPCMIsFloatKey: false,
            AVLinearPCMIsBigEndianKey: false,
            AVLinearPCMIsNonInterleaved: false
        ]
        let file = try AVAudioFile(forWriting: url, settings: settings, commonFormat: .pcmFormatFloat32, interleaved: false)
        let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(frameCount))!
        buffer.frameLength = AVAudioFrameCount(frameCount)
        let channelData = buffer.floatChannelData!

        let twoPiOverSR = 2.0 * Double.pi * frequency / sampleRate
        for frame in 0..<frameCount {
            let sample = Float(sin(twoPiOverSR * Double(startFrameOffset + frame))) * amplitude
            for ch in 0..<channels {
                channelData[ch][frame] = sample
            }
        }
        try file.write(from: buffer)
    }

    static func rms(of buffer: AVAudioPCMBuffer, channel: Int = 0, skipFrames: Int = 0) -> Double {
        guard let data = buffer.floatChannelData, Int(buffer.frameLength) > skipFrames else { return 0 }
        let ptr = data[channel]
        let count = Int(buffer.frameLength) - skipFrames
        var sumSq = 0.0
        for i in skipFrames..<Int(buffer.frameLength) {
            let v = Double(ptr[i])
            sumSq += v * v
        }
        return sqrt(sumSq / Double(max(1, count)))
    }
}

// MARK: - Tests

@Suite("Jellyfin Client, Delivery Verification & Audio Engine")
struct PlaybackAndJellyfinTests {

    @Test("Collection names preserve literal plus signs under form query decoding")
    func endpointEncodesLiteralPlus() throws {
        let address = try JellyfinServerAddress(rawString: "https://media.example.test/music+video")
        let url = try address.endpointURL(
            path: "/Collections",
            queryItems: [URLQueryItem(name: "Name", value: "R+B Classics & More")]
        )
        #expect(url.absoluteString == "https://media.example.test/music+video/Collections?Name=R%2BB%20Classics%20%26%20More")
    }

    @Test("Base paths are preserved, sensitive query params stripped, and addresses redacted")
    func serverAddressBasePathAndSecurity() throws {
        let addr = try JellyfinServerAddress(rawString: "https://media.example.test:8443/music/jellyfin/")
        #expect(addr.normalizedBasePath == "/music/jellyfin")

        let authURL = try addr.endpointURL(path: "/Users/AuthenticateByName")
        #expect(authURL.absoluteString == "https://media.example.test:8443/music/jellyfin/Users/AuthenticateByName")

        // Relative TranscodingUrl without base path gets base path prepended and api_key stripped.
        let resolved1 = try addr.resolveServerRelativeURL(
            "/Audio/item-99/main.mp3?AudioCodec=mp3&api_key=TOPSECRET123&PlaySessionId=abc"
        )
        #expect(resolved1.path == "/music/jellyfin/Audio/item-99/main.mp3")
        #expect(!resolved1.absoluteString.contains("TOPSECRET123"))
        #expect(!resolved1.absoluteString.lowercased().contains("api_key"))
        #expect(resolved1.absoluteString.contains("AudioCodec=mp3"))

        // Relative TranscodingUrl that already includes base path is NOT duplicated.
        let resolved2 = try addr.resolveServerRelativeURL(
            "/music/jellyfin/Audio/item-99/main.mp3?AudioCodec=mp3&Token=LEAK"
        )
        #expect(resolved2.path == "/music/jellyfin/Audio/item-99/main.mp3")
        #expect(!resolved2.absoluteString.contains("LEAK"))

        // Cross-origin redirect is rejected.
        #expect(throws: JellyfinClientError.self) {
            _ = try addr.resolveServerRelativeURL("https://evil.example.net/Audio/item-99/main.mp3")
        }

        // Embedded credentials in URL are rejected.
        #expect(throws: JellyfinClientError.self) {
            _ = try JellyfinServerAddress(rawString: "https://user:pass@media.example.test/jellyfin")
        }

        // Redaction hides hostname/port in description & debugDescription.
        #expect(!addr.description.contains("media.example.test"))
        #expect(!addr.debugDescription.contains("media.example.test"))
        #expect(addr.description.contains("<redacted>/music/jellyfin"))
    }

    @Test("Mocked Jellyfin sign-in, track listing, direct stream & forced transcode negotiation")
    func mockedJellyfinClientFlow() async throws {
        let transport = MockHTTPTransport(dataHandler: { request in
            let url = try #require(request.url)
            let path = url.path

            if path == "/jf/Users/AuthenticateByName" {
                let authHeader = request.value(forHTTPHeaderField: "Authorization") ?? ""
                #expect(authHeader.hasPrefix("MediaBrowser "))
                #expect(!authHeader.contains("Token="))
                let json = """
                {
                  "AccessToken": "ephemeral-secret-token-xyz",
                  "ServerId": "srv-1",
                  "User": { "Id": "user-42", "Name": "Tester" }
                }
                """
                return (Data(json.utf8), HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil)!)
            }

            if path == "/jf/System/Info/Public" {
                let json = #"{"Id":"srv-1","ServerName":"Test Box","Version":"10.10.3"}"#
                return (Data(json.utf8), HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil)!)
            }

            if path == "/jf/Users/user-42/Items" {
                let authHeader = request.value(forHTTPHeaderField: "Authorization") ?? ""
                #expect(authHeader.contains("Token=\"ephemeral-secret-token-xyz\""))
                #expect(!(url.query ?? "").contains("ephemeral-secret-token-xyz"))
                let json = """
                {
                  "Items": [
                    {
                      "Id": "trk-1",
                      "Name": "Prelude",
                      "Album": "Test Album",
                      "AlbumId": "alb-1",
                      "AlbumArtist": "Test Artist",
                      "ProductionYear": 2025,
                      "ParentIndexNumber": 1,
                      "IndexNumber": 1,
                      "RunTimeTicks": 1250000000,
                      "NormalizationGain": -2.5,
                      "MediaSources": [
                        {
                          "Id": "src-1",
                          "Container": "flac",
                          "Bitrate": 980000,
                          "Size": 15000000,
                          "MediaStreams": [
                            { "Type": "Audio", "Codec": "flac", "SampleRate": 44100, "Channels": 2, "BitRate": 980000 }
                          ]
                        }
                      ]
                    }
                  ]
                }
                """
                return (Data(json.utf8), HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil)!)
            }

            if path == "/jf/Items/trk-1/PlaybackInfo" {
                let bodyData = try #require(request.httpBody)
                let bodyObj = try #require(JSONSerialization.jsonObject(with: bodyData) as? [String: Any])
                let enableTranscoding = bodyObj["EnableTranscoding"] as? Bool ?? false
                let enableDirect = bodyObj["EnableDirectStream"] as? Bool ?? false

                if enableDirect && !enableTranscoding {
                    let json = """
                    {
                      "PlaySessionId": "ps-direct",
                      "MediaSources": [
                        {
                          "Id": "src-1",
                          "Container": "flac",
                          "Size": 15000000,
                          "SupportsDirectPlay": true,
                          "SupportsDirectStream": true,
                          "SupportsTranscoding": false,
                          "MediaStreams": [{ "Type": "Audio", "Codec": "flac", "SampleRate": 44100, "Channels": 2 }]
                        }
                      ]
                    }
                    """
                    return (Data(json.utf8), HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil)!)
                } else {
                    #expect(enableTranscoding == true)
                    #expect(enableDirect == false)
                    let json = """
                    {
                      "PlaySessionId": "ps-transcode",
                      "MediaSources": [
                        {
                          "Id": "src-1",
                          "Container": "flac",
                          "SupportsDirectPlay": false,
                          "SupportsDirectStream": false,
                          "SupportsTranscoding": true,
                          "TranscodingContainer": "mp3",
                          "TranscodingUrl": "/Audio/trk-1/main.mp3?AudioCodec=mp3&AudioBitrate=192000&api_key=ephemeral-secret-token-xyz&PlaySessionId=ps-transcode"
                        }
                      ]
                    }
                    """
                    return (Data(json.utf8), HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil)!)
                }
            }

            return (Data(), HTTPURLResponse(url: url, statusCode: 404, httpVersion: nil, headerFields: nil)!)
        })

        let client = JellyfinClient(transport: transport)
        let session = try await client.authenticate(
            serverURLString: "https://private.lan.example/jf",
            username: "tester",
            password: "correct-password"
        )

        #expect(session.serverName == "Test Box")
        #expect(session.serverVersion == "10.10.3")
        // Verify session descriptions never leak secrets or private hosts.
        #expect(!session.description.contains("ephemeral-secret-token-xyz"))
        #expect(!session.description.contains("private.lan.example"))

        let tracks = try await client.fetchAudioTracks(session: session)
        #expect(tracks.count == 1)
        let track = try #require(tracks.first)
        #expect(track.title == "Prelude")
        #expect(track.durationSeconds == 125.0)
        #expect(track.container == "flac")
        #expect(track.normalizationGainDB == -2.5)

        // Direct mode negotiation
        let directReq = try await client.preparePlayback(session: session, track: track, preference: .direct)
        #expect(directReq.requestedMode == .directStream)
        #expect(directReq.negotiatedMethod == .directStream)
        #expect(directReq.url.path == "/jf/Audio/trk-1/stream")
        #expect(directReq.url.absoluteString.contains("static=true"))
        #expect(!directReq.url.absoluteString.contains("ephemeral-secret-token-xyz"))
        #expect(directReq.headers["Authorization"]?.contains("ephemeral-secret-token-xyz") == true)

        // Forced transcode negotiation
        let transcodeReq = try await client.preparePlayback(
            session: session,
            track: track,
            preference: .forcedTranscode,
            transcodeProfile: TranscodeProfile(codec: .mp3, maxBitrate: 192_000)
        )
        #expect(transcodeReq.requestedMode == .transcoded)
        #expect(transcodeReq.negotiatedMethod == .transcoded)
        #expect(transcodeReq.url.path == "/jf/Audio/trk-1/main.mp3")
        #expect(!transcodeReq.url.absoluteString.contains("api_key"))
        #expect(!transcodeReq.url.absoluteString.contains("ephemeral-secret-token-xyz"))
        #expect(transcodeReq.headers["Authorization"]?.contains("ephemeral-secret-token-xyz") == true)

        let seekURL = try #require(transcodeReq.seekURLBuilder?(30.0))
        #expect(seekURL.path == "/jf/Audio/trk-1/main.mp3")
        #expect(seekURL.absoluteString.contains("StartTimeTicks=300000000"))
    }

    @Test("Jellyfin error handling maps 401 and denied transcoding cleanly without leaking URLs")
    func jellyfinErrorHandling() async throws {
        let authFailTransport = MockHTTPTransport(dataHandler: { request in
            let url = try #require(request.url)
            if url.path == "/jf/System/Info/Public" {
                return (Data(#"{"Id":"srv","Version":"10.10.8"}"#.utf8),
                        HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil)!)
            }
            return (Data(), HTTPURLResponse(url: url, statusCode: 401, httpVersion: nil, headerFields: nil)!)
        })
        let client = JellyfinClient(transport: authFailTransport)
        do {
            _ = try await client.authenticate(
                serverURLString: "secret-host.internal/jf",
                username: "bad",
                password: "wrong"
            )
            Issue.record("Expected invalidCredentials error")
        } catch let error as JellyfinClientError {
            #expect(error == .invalidCredentials)
            #expect(!(error.errorDescription ?? "").contains("secret-host.internal"))
        }

        // Denied transcoding (no TranscodingUrl returned)
        let deniedTransport = MockHTTPTransport(dataHandler: { request in
            let url = try #require(request.url)
            let json = #"{"PlaySessionId":"ps","MediaSources":[{"Id":"src","SupportsTranscoding":false}]}"#
            return (Data(json.utf8), HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil)!)
        })
        let addr = try JellyfinServerAddress(rawString: "https://secret-host.internal/jf")
        let session = JellyfinSession(
            serverAddress: addr,
            serverID: "s",
            serverName: "S",
            serverVersion: "10.10",
            userID: "u",
            userName: "u",
            accessToken: "tok",
            deviceID: "d",
            deviceName: "Mac"
        )
        let track = JellyfinTrack(id: "t1", title: "T", artist: "A", albumID: "al", albumTitle: "Al", durationSeconds: 10)
        let forbidden = MockHTTPTransport(dataHandler: { request in
            let url = try #require(request.url)
            return (Data(), HTTPURLResponse(url: url, statusCode: 403, httpVersion: nil, headerFields: nil)!)
        })
        let directTrack = JellyfinTrack(id: "t2", title: "T", artist: "A", albumID: "al",
                                        albumTitle: "Al", durationSeconds: 10, container: "mp3", codec: "mp3")
        await #expect(throws: JellyfinClientError.httpError(403)) {
            try await JellyfinClient(transport: forbidden).preparePlayback(
                session: session, track: directTrack, quality: .maximum
            )
        }

        do {
            _ = try await JellyfinClient(transport: deniedTransport).preparePlayback(
                session: session,
                track: track,
                preference: .forcedTranscode
            )
            Issue.record("Expected transcodingNotPermitted")
        } catch let error as JellyfinClientError {
            #expect(error == .transcodingNotPermitted)
        }
    }

    @Test("Gapless consecutive local playback renders 0-sample splice error through AudioPlaybackEngine")
    func gaplessConsecutiveLocalPlayback() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("toccata-issue2-gapless-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let part1URL = dir.appendingPathComponent("part1.wav")
        let part2URL = dir.appendingPathComponent("part2.wav")
        let splitFrame = 5_000 // Deliberately non-4096-aligned boundary!
        let part2Frames = 6_000
        let totalFrames = splitFrame + part2Frames

        try SyntheticAudioBuilder.writeSineWAV(to: part1URL, frameCount: splitFrame, frequency: 440, startFrameOffset: 0, amplitude: 0.25)
        try SyntheticAudioBuilder.writeSineWAV(to: part2URL, frameCount: part2Frames, frequency: 440, startFrameOffset: splitFrame, amplitude: 0.25)

        let engine = AudioPlaybackEngine()
        try engine.enableOfflineRendering(sampleRate: 44_100, channels: 2, maxFramesPerSlice: 2048)
        engine.setEqualizer(EqualizerConfiguration(enabled: false, bands: [0, 0, 0, 0, 0, 0], gainDB: 0))
        engine.setVolume(1.0)

        try await engine.loadForOfflineRendering(
            trackID: "part-1",
            source: .localFile(url: part1URL, title: "Part 1"),
            nextTrackID: "part-2",
            nextSource: .localFile(url: part2URL, title: "Part 2")
        )

        var renderedL: [Float] = []
        renderedL.reserveCapacity(totalFrames)
        while renderedL.count < totalFrames {
            let chunk = AVAudioFrameCount(min(1024, totalFrames - renderedL.count))
            let buf = try engine.renderOffline(frames: chunk)
            let ptr = try #require(buf.floatChannelData?[0])
            for i in 0..<Int(buf.frameLength) {
                renderedL.append(ptr[i])
            }
        }

        // Compare every sample around the splice boundary against the ideal continuous 440 Hz sine wave.
        let twoPiOverSR = 2.0 * Double.pi * 440.0 / 44_100.0
        var maxBoundaryDiff: Double = 0
        for idx in (splitFrame - 128)..<(splitFrame + 128) {
            let expected = sin(twoPiOverSR * Double(idx)) * 0.25
            let diff = abs(Double(renderedL[idx]) - expected)
            maxBoundaryDiff = max(maxBoundaryDiff, diff)
        }
        // 16-bit PCM quantization floor is ~1/32768 ≈ 0.00003; allow small margin.
        #expect(maxBoundaryDiff < 0.002)
        #expect(engine.currentSnapshot().trackID == "part-2")
    }

    @Test("Gain and 6-band EQ measurably modify rendered audio independently and together")
    func equalizerAndGainProcessing() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("toccata-issue2-eq-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let toneURL = dir.appendingPathComponent("tone1k.wav")
        try SyntheticAudioBuilder.writeSineWAV(to: toneURL, frameCount: 16_384, frequency: 1_000, amplitude: 0.2)

        func measureRMS(eqEnabled: Bool, bands: [Double], gainDB: Double) async throws -> Double {
            let engine = AudioPlaybackEngine()
            try engine.enableOfflineRendering(sampleRate: 44_100, channels: 2, maxFramesPerSlice: 4096)
            engine.setVolume(1.0)
            engine.setEqualizer(EqualizerConfiguration(enabled: eqEnabled, bands: bands, gainDB: gainDB))
            try await engine.loadForOfflineRendering(trackID: "tone", source: .localFile(url: toneURL, title: "1kHz"))
            // Warm up 1 block so IIR filter settles, then measure steady-state block.
            _ = try engine.renderOffline(frames: 4096)
            let steady = try engine.renderOffline(frames: 4096)
            return SyntheticAudioBuilder.rms(of: steady, channel: 0)
        }

        let baseline = try await measureRMS(eqEnabled: false, bands: [0, 0, 0, 0, 0, 0], gainDB: 0)
        let gainOnly = try await measureRMS(eqEnabled: false, bands: [0, 0, 0, 0, 0, 0], gainDB: 6)
        let eqOnly = try await measureRMS(eqEnabled: true, bands: [0, 0, 0, 6, 0, 0], gainDB: 0)
        let combined = try await measureRMS(eqEnabled: true, bands: [0, 0, 0, 6, 0, 0], gainDB: -3)

        #expect(baseline > 0.1)
        // +6 dB ≈ 1.995x amplitude
        let gainRatio = gainOnly / baseline
        #expect(gainRatio > 1.85 && gainRatio < 2.15)
        // +6 dB parametric EQ at 1 kHz ≈ 2x amplitude
        let eqRatio = eqOnly / baseline
        #expect(eqRatio > 1.80 && eqRatio < 2.20)
        // +6 dB EQ combined with -3 dB gain ≈ +3 dB ≈ 1.41x
        let combinedRatio = combined / baseline
        #expect(combinedRatio > 1.28 && combinedRatio < 1.55)
    }

    @Test("Direct HTTP range stream decodes incrementally before full download and supports seeking")
    func directHTTPRangeStreamingAndSeek() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("toccata-issue2-http-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let wavURL = dir.appendingPathComponent("stream.wav")
        // Make the file larger than an initial 32 KiB burst plus the range reader's
        // 256 KiB fallback window, even if the two transfers overlap.
        try SyntheticAudioBuilder.writeSineWAV(to: wavURL, frameCount: 705_600, frequency: 440, amplitude: 0.25)
        let fileData = try Data(contentsOf: wavURL)
        let totalSize = Int64(fileData.count)

        let gate = AsyncStream<Void>.makeStream()
        let transport = MockHTTPTransport(
            dataHandler: { _ in throw URLError(.unsupportedURL) },
            streamHandler: { request in
                let url = try #require(request.url)
                if let rangeHeader = request.value(forHTTPHeaderField: "Range"),
                   rangeHeader.hasPrefix("bytes=") {
                    let parts = rangeHeader.dropFirst("bytes=".count).split(separator: "-")
                    let start = Int(parts[0]) ?? 0
                    let end = min(fileData.count - 1, Int(parts.count > 1 ? parts[1] : "") ?? (fileData.count - 1))
                    let slice = fileData.subdata(in: start..<(end + 1))
                    let resp = HTTPURLResponse(
                        url: url,
                        statusCode: 206,
                        httpVersion: nil,
                        headerFields: [
                            "Content-Type": "audio/wav",
                            "Accept-Ranges": "bytes",
                            "Content-Range": "bytes \(start)-\(end)/\(totalSize)",
                            "Content-Length": "\(slice.count)"
                        ]
                    )!
                    return HTTPResponseChunkStream(response: resp, chunks: AsyncThrowingStream {
                        $0.yield(slice)
                        $0.finish()
                    })
                }
                let resp = HTTPURLResponse(
                    url: url,
                    statusCode: 200,
                    httpVersion: nil,
                    headerFields: [
                        "Content-Type": "audio/wav",
                        "Accept-Ranges": "bytes",
                        "Content-Length": "\(totalSize)"
                    ]
                )!
                let chunkSize = 16_384
                let chunks = AsyncThrowingStream<Data, Error> { continuation in
                    Task.detached {
                        // Immediately deliver first 32 KB, then pause on gate before delivering the rest!
                        let firstBatchEnd = min(fileData.count, chunkSize * 2)
                        continuation.yield(fileData.subdata(in: 0..<chunkSize))
                        if firstBatchEnd > chunkSize {
                            continuation.yield(fileData.subdata(in: chunkSize..<firstBatchEnd))
                        }
                        var iter = gate.stream.makeAsyncIterator()
                        _ = await iter.next()
                        var offset = firstBatchEnd
                        while offset < fileData.count {
                            let next = min(fileData.count, offset + chunkSize)
                            continuation.yield(fileData.subdata(in: offset..<next))
                            offset = next
                        }
                        continuation.finish()
                    }
                }
                return HTTPResponseChunkStream(response: resp, chunks: chunks)
            }
        )

        let streamReq = AudioStreamRequest(
            url: URL(string: "https://mock.test/jf/Audio/1/stream?static=true")!,
            fileTypeHint: kAudioFileWAVEType,
            expectedDuration: 16,
            requestedMode: .directStream,
            negotiatedMethod: .directStream,
            sourceContainer: "wav",
            sourceCodec: "lpcm",
            expectedContentLength: totalSize
        )

        let decoder = try await AudioDecoderFactory.open(
            source: .httpStream(streamReq, title: "Direct WAV"),
            transport: transport,
            outputRoute: "Test Route"
        )
        defer {
            gate.continuation.finish()
            decoder.cancel()
        }

        // The sequential transfer is still gated at 32 KiB.
        let firstBuffer = try #require(try decoder.readNextBuffer(frameCapacity: 2048))
        #expect(firstBuffer.frameLength > 0)

        let report = decoder.deliveryReport
        #expect(report.verified == true)
        #expect(report.actualMethod == .directStream)
        #expect(report.supportsByteRanges == true)
        #expect(report.bytesReceivedBeforeFirstRender > 0)
        #expect(report.bytesReceivedBeforeFirstRender < totalSize)

        // Seek near the end (triggers HTTP Range fetch for unreceived bytes) and decode cleanly.
        try decoder.seek(toFrame: 650_000)
        let seekBuffer = try #require(try decoder.readNextBuffer(frameCapacity: 2048))
        #expect(seekBuffer.frameLength > 0)
        #expect(SyntheticAudioBuilder.rms(of: seekBuffer) > 0.1)
    }

    @Test("Forced server-transcoded chunked stream decodes incrementally and verifies delivery")
    func progressiveTranscodedChunkedStream() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("toccata-issue2-prog-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let wavURL = dir.appendingPathComponent("transcoded.wav")
        try SyntheticAudioBuilder.writeSineWAV(to: wavURL, frameCount: 44_100, frequency: 660, amplitude: 0.25)
        let fileData = try Data(contentsOf: wavURL)

        let gate = AsyncStream<Void>.makeStream()
        let transport = MockHTTPTransport(
            dataHandler: { req in
                (Data(), HTTPURLResponse(url: req.url!, statusCode: 404, httpVersion: nil, headerFields: nil)!)
            },
            streamHandler: { request in
                let url = try #require(request.url)
                // Omit Content-Length and Accept-Ranges to mirror chunked server transcoding.
                let resp = HTTPURLResponse(
                    url: url,
                    statusCode: 200,
                    httpVersion: nil,
                    headerFields: ["Content-Type": "audio/wav"]
                )!
                let chunks = AsyncThrowingStream<Data, Error> { continuation in
                    Task.detached {
                        let initialEnd = min(fileData.count, 32_768)
                        continuation.yield(fileData.subdata(in: 0..<initialEnd))
                        var iter = gate.stream.makeAsyncIterator()
                        _ = await iter.next()
                        if initialEnd < fileData.count {
                            continuation.yield(fileData.subdata(in: initialEnd..<fileData.count))
                        }
                        continuation.finish()
                    }
                }
                return HTTPResponseChunkStream(response: resp, chunks: chunks)
            }
        )

        let streamReq = AudioStreamRequest(
            url: URL(string: "https://mock.test/jf/Audio/1/main.wav?AudioCodec=pcm")!,
            seekURLBuilder: { seconds in
                JellyfinClient.urlWithStartTimeTicks(
                    base: URL(string: "https://mock.test/jf/Audio/1/main.wav?AudioCodec=pcm")!,
                    seconds: seconds
                )
            },
            fileTypeHint: kAudioFileWAVEType,
            expectedDuration: 1.0,
            requestedMode: .transcoded,
            negotiatedMethod: .transcoded,
            sourceContainer: "flac",
            sourceCodec: "flac",
            negotiatedTranscodeContainer: "wav",
            negotiatedTranscodeCodec: "pcm"
        )

        let decoder = try await AudioDecoderFactory.open(
            source: .httpStream(streamReq, title: "Transcoded Stream"),
            transport: transport,
            outputRoute: "Test Route"
        )
        defer {
            gate.continuation.finish()
            decoder.cancel()
        }

        let firstBuffer = try #require(try decoder.readNextBuffer(frameCapacity: 2048))
        #expect(firstBuffer.frameLength > 0)
        #expect(SyntheticAudioBuilder.rms(of: firstBuffer) > 0.1)

        let report = decoder.deliveryReport
        #expect(report.verified == true)
        #expect(report.actualMethod == .transcoded)
        #expect(report.bytesReceivedBeforeFirstRender > 0)
        #expect(report.bytesReceivedBeforeFirstRender < Int64(fileData.count))
    }

    @Test("Delivery verifier flags unexpected transcoding when direct stream was requested")
    func deliveryMismatchDetection() {
        let req = AudioStreamRequest(
            url: URL(string: "https://mock.test/Audio/1/stream?static=true")!,
            requestedMode: .directStream,
            negotiatedMethod: .directStream,
            sourceContainer: "flac",
            sourceCodec: "flac"
        )
        let mp3Summary = AudioFormatSummary(
            formatID: ".mp3",
            sampleRate: 44_100,
            channelCount: 2,
            bitsPerChannel: 0,
            isInterleaved: false
        )
        let report = DeliveryVerifier.buildReport(
            request: req,
            httpStatusCode: 200,
            contentType: "audio/mpeg",
            contentLength: nil,
            supportsByteRanges: false,
            decodedFormat: mp3Summary,
            bytesReceivedBeforeFirstRender: 16_384,
            peakBufferedBytes: 32_768,
            outputRoute: "Default"
        )
        #expect(report.verified == false)
        #expect(report.actualMethod == .transcoded)
    }

    @Test("Multichannel 5.1 and 96 kHz files play cleanly through 44.1 kHz stereo AudioPlaybackEngine")
    func multichannelAndHiResConversion() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("toccata-issue2-multi-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let surroundURL = dir.appendingPathComponent("surround51.wav")
        let hiResURL = dir.appendingPathComponent("hires96k.wav")
        try SyntheticAudioBuilder.writeSineWAV(to: surroundURL, sampleRate: 48_000, channels: 6, frameCount: 9_600, frequency: 440, amplitude: 0.2)
        try SyntheticAudioBuilder.writeSineWAV(to: hiResURL, sampleRate: 96_000, channels: 2, frameCount: 19_200, frequency: 880, amplitude: 0.2)

        let engine = AudioPlaybackEngine()
        try engine.enableOfflineRendering(sampleRate: 44_100, channels: 2, maxFramesPerSlice: 4096)

        try await engine.loadForOfflineRendering(trackID: "51", source: .localFile(url: surroundURL, title: "5.1"))
        let buf51 = try engine.renderOffline(frames: 4096)
        #expect(SyntheticAudioBuilder.rms(of: buf51, channel: 0) > 0.05)
        #expect(SyntheticAudioBuilder.rms(of: buf51, channel: 1) > 0.05)

        try await engine.loadForOfflineRendering(trackID: "96k", source: .localFile(url: hiResURL, title: "96k"))
        let buf96 = try engine.renderOffline(frames: 4096)
        #expect(SyntheticAudioBuilder.rms(of: buf96, channel: 0) > 0.05)
    }
}
