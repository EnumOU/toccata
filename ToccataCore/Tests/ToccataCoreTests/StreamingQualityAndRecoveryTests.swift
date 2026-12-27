import AudioToolbox
import AVFAudio
import Foundation
import Testing
@testable import ToccataCore

// MARK: - Test Helpers

private final class InMemoryKeyValueStore: AccountKeyValueStore, @unchecked Sendable {
    private let lock = NSLock()
    private var storage: [String: Data] = [:]

    func data(forKey key: String) -> Data? {
        lock.withLock { storage[key] }
    }

    func set(_ data: Data?, forKey key: String) {
        lock.withLock { storage[key] = data }
    }

    func allKeys(withPrefix prefix: String) -> [String] {
        lock.withLock { storage.keys.filter { $0.hasPrefix(prefix) }.sorted() }
    }

    func removeAllKeys(withPrefix prefix: String) {
        lock.withLock {
            for key in storage.keys where key.hasPrefix(prefix) {
                storage.removeValue(forKey: key)
            }
        }
    }
}

private final class ScriptedHTTPTransport: HTTPTransport, @unchecked Sendable {
    typealias DataHandler = @Sendable (URLRequest, Int) async throws -> (Data, HTTPURLResponse)
    typealias StreamHandler = @Sendable (URLRequest, Int) async throws -> HTTPResponseChunkStream

    private let lock = NSLock()
    private var _dataRequests: [URLRequest] = []
    private var _streamRequests: [URLRequest] = []
    private let dataHandler: DataHandler
    private let streamHandler: StreamHandler

    var dataRequests: [URLRequest] { lock.withLock { _dataRequests } }
    var streamRequests: [URLRequest] { lock.withLock { _streamRequests } }

    init(
        dataHandler: @escaping DataHandler = { req, _ in
            let url = req.url ?? URL(string: "https://example.invalid")!
            return (Data(), HTTPURLResponse(url: url, statusCode: 404, httpVersion: nil, headerFields: nil)!)
        },
        streamHandler: @escaping StreamHandler = { req, _ in
            let url = req.url ?? URL(string: "https://example.invalid")!
            let resp = HTTPURLResponse(url: url, statusCode: 404, httpVersion: nil, headerFields: nil)!
            return HTTPResponseChunkStream(response: resp, chunks: AsyncThrowingStream { $0.finish() })
        }
    ) {
        self.dataHandler = dataHandler
        self.streamHandler = streamHandler
    }

    func data(for request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        let index: Int = lock.withLock {
            let idx = _dataRequests.count
            _dataRequests.append(request)
            return idx
        }
        return try await dataHandler(request, index)
    }

    func stream(for request: URLRequest) async throws -> HTTPResponseChunkStream {
        let index: Int = lock.withLock {
            let idx = _streamRequests.count
            _streamRequests.append(request)
            return idx
        }
        return try await streamHandler(request, index)
    }
}

private enum StreamingTestAudioBuilder {
    static func makeTempDir(_ name: String) throws -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("toccata-issue11-\(name)-\(UUID().uuidString.prefix(8))", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    static func makeWAVData(
        sampleRate: Double = 44_100,
        channels: Int = 2,
        frameCount: Int,
        startFrameOffset: Int = 0,
        channelFrequencies: [Double]? = nil,
        channelAmplitudes: [Float]? = nil
    ) throws -> Data {
        let dir = try makeTempDir("wav")
        defer { try? FileManager.default.removeItem(at: dir) }
        let url = dir.appendingPathComponent("audio.wav")

        let format: AVAudioFormat
        if channels <= 2 {
            format = AVAudioFormat(
                commonFormat: .pcmFormatFloat32,
                sampleRate: sampleRate,
                channels: AVAudioChannelCount(channels),
                interleaved: false
            )!
        } else {
            let layout = AVAudioChannelLayout(layoutTag: kAudioChannelLayoutTag_DiscreteInOrder | AVAudioChannelCount(channels))!
            format = AVAudioFormat(
                commonFormat: .pcmFormatFloat32,
                sampleRate: sampleRate,
                interleaved: false,
                channelLayout: layout
            )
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
        do {
            let file = try AVAudioFile(forWriting: url, settings: settings, commonFormat: .pcmFormatFloat32, interleaved: false)
            let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(frameCount))!
            buffer.frameLength = AVAudioFrameCount(frameCount)
            let channelData = buffer.floatChannelData!

            for ch in 0..<channels {
                let freq = (channelFrequencies != nil && ch < channelFrequencies!.count)
                    ? channelFrequencies![ch]
                    : (440.0 + Double(ch) * 110.0)
                let amp = (channelAmplitudes != nil && ch < channelAmplitudes!.count)
                    ? channelAmplitudes![ch]
                    : Float(0.25)
                let twoPiOverSR = 2.0 * Double.pi * freq / sampleRate
                for frame in 0..<frameCount {
                    channelData[ch][frame] = Float(sin(twoPiOverSR * Double(startFrameOffset + frame))) * amp
                }
            }
            try file.write(from: buffer)
        }
        return try Data(contentsOf: url)
    }

    static func makeFLACData(
        sampleRate: Double = 44_100,
        channels: Int = 2,
        frameCount: Int,
        startFrameOffset: Int = 0
    ) throws -> Data {
        let dir = try makeTempDir("flac")
        defer { try? FileManager.default.removeItem(at: dir) }
        let url = dir.appendingPathComponent("audio.flac")
        let signal = DeterministicAudioSignal()
        try DeterministicAudioFileWriter.write(
            signal: signal,
            format: .flac,
            to: url,
            startFrame: Int64(startFrameOffset),
            frameCount: Int64(frameCount),
            sampleRate: sampleRate,
            channels: channels
        )
        return try Data(contentsOf: url)
    }

    // AudioFile may probe the WAV tail while opening a stream. Serve those
    // independent reads, leaving sequential recovery to the scripted stream.
    static func wavRangeResponse(_ data: Data) -> ScriptedHTTPTransport.DataHandler {
        { request, _ in
            let url = try #require(request.url)
            let range = try #require(parseRangeHeader(request.value(forHTTPHeaderField: "Range")))
            try #require(range.upperBound < data.count)
            let bytes = data.subdata(in: Int(range.lowerBound)..<Int(range.upperBound + 1))
            let response = try #require(HTTPURLResponse(
                url: url, statusCode: 206, httpVersion: "HTTP/1.1",
                headerFields: [
                    "Content-Type": "audio/wav",
                    "Content-Length": "\(bytes.count)",
                    "Content-Range": "bytes \(range.lowerBound)-\(range.upperBound)/\(data.count)"
                ]
            ))
            return (bytes, response)
        }
    }

    static func parseRangeHeader(_ raw: String?) -> ClosedRange<Int64>? {
        guard let raw else { return nil }
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.lowercased().hasPrefix("bytes=") else { return nil }
        let parts = trimmed.dropFirst("bytes=".count).split(separator: "-", omittingEmptySubsequences: false)
        guard parts.count == 2,
              let start = Int64(parts[0]),
              let end = Int64(parts[1]),
              start >= 0, end >= start else {
            return nil
        }
        return start...end
    }

    static func chunkedStream(
        data: Data,
        chunkSize: Int = 16_384,
        truncateAfterBytes: Int? = nil,
        errorAfterTruncation: Error? = nil
    ) -> AsyncThrowingStream<Data, Error> {
        let limit = truncateAfterBytes.map { min($0, data.count) } ?? data.count
        return AsyncThrowingStream { continuation in
            Task.detached {
                var offset = 0
                while offset < limit {
                    let end = min(offset + chunkSize, limit)
                    continuation.yield(data.subdata(in: offset..<end))
                    offset = end
                }
                if let errorAfterTruncation {
                    continuation.finish(throwing: errorAfterTruncation)
                } else {
                    continuation.finish()
                }
            }
        }
    }

    static func readAllFrames(from decoder: any AudioTrackDecoder, capacity: AVAudioFrameCount = 4096) throws -> [Float] {
        var samples: [Float] = []
        while let buffer = try decoder.readNextBuffer(frameCapacity: capacity), buffer.frameLength > 0 {
            guard let data = buffer.floatChannelData else { continue }
            let ptr = data[0]
            for i in 0..<Int(buffer.frameLength) {
                samples.append(ptr[i])
            }
        }
        return samples
    }

    static func rms(of buffer: AVAudioPCMBuffer, channel: Int) -> Double {
        guard let data = buffer.floatChannelData,
              channel < Int(buffer.format.channelCount),
              buffer.frameLength > 0 else { return 0 }
        let ptr = data[channel]
        var sumSq = 0.0
        for i in 0..<Int(buffer.frameLength) {
            let v = Double(ptr[i])
            sumSq += v * v
        }
        return sqrt(sumSq / Double(buffer.frameLength))
    }

    static func makeTrack(
        id: String = "trk-1",
        container: String? = "flac",
        codec: String? = "flac",
        bitrate: Int? = 980_000,
        sampleRate: Int? = 44_100,
        channels: Int? = 2,
        durationSeconds: Double = 180,
        sizeBytes: Int64? = 22_000_000
    ) -> JellyfinTrack {
        JellyfinTrack(
            id: id,
            title: "Test Track",
            artist: "Test Artist",
            albumID: "alb-1",
            albumTitle: "Test Album",
            durationSeconds: durationSeconds,
            mediaSourceID: "src-\(id)",
            container: container,
            codec: codec,
            bitrate: bitrate,
            sampleRate: sampleRate,
            channels: channels,
            sizeBytes: sizeBytes
        )
    }

    static func makeSession() throws -> JellyfinSession {
        JellyfinSession(
            serverAddress: try JellyfinServerAddress(rawString: "https://media.example.test/jf"),
            serverID: "srv-1",
            serverName: "Test Jellyfin",
            serverVersion: "10.10.3",
            userID: "user-1",
            userName: "Tester",
            accessToken: "secret-test-token-999",
            deviceID: "dev-1",
            deviceName: "Test Mac"
        )
    }
}

private final class LockedCollector<T: Sendable>: @unchecked Sendable {
    private let lock = NSLock()
    private var items: [T] = []

    func append(_ value: T) {
        lock.withLock { items.append(value) }
    }

    var values: [T] {
        lock.withLock { items }
    }
}

// MARK: - Tests

@Suite("Streaming Quality, Direct Play, Denial & Bounded Recovery")
struct StreamingQualityAndRecoveryTests {

    // MARK: 1. Quality Settings & Persistence

    @Test("StreamingQualityStore persists settings and resolves Wi-Fi vs Cellular ceilings")
    func qualityStoreAndNetworkResolution() {
        let kv = InMemoryKeyValueStore()
        let store = StreamingQualityStore(keyValueStore: kv, storageKey: "test.streaming.quality")
        #expect(store.settings == .default)
        #expect(store.settings.effectiveQuality(for: .wifi) == .maximum)
        #expect(store.settings.effectiveQuality(for: .cellular) == .maximum)

        store.update { settings in
            settings.wifiQuality = .high
            settings.cellularQuality = .low
            settings.preferredTranscodeCodec = .mp3
            settings.allowMultichannelDirectPlay = false
        }

        let reloaded = StreamingQualityStore(keyValueStore: kv, storageKey: "test.streaming.quality")
        #expect(reloaded.settings.wifiQuality == .high)
        #expect(reloaded.settings.cellularQuality == .low)
        #expect(reloaded.settings.preferredTranscodeCodec == .mp3)
        #expect(reloaded.settings.allowMultichannelDirectPlay == false)
        #expect(reloaded.settings.effectiveQuality(for: .wifi) == .high)
        #expect(reloaded.settings.effectiveQuality(for: .cellular) == .low)

        reloaded.reset()
        #expect(reloaded.settings == .default)
    }

    @Test("Playback quality menus share the four reference choices and persist independent settings")
    func referenceQualityChoices() {
        let choices = StreamingQuality.playbackChoices
        #expect(choices.map(\.title) == ["Original", "320 kbps", "256 kbps", "128 kbps"])
        #expect(choices.map(\.maxBitrate) == [nil, 320_000, 256_000, 128_000])
        let storage = InMemoryKeyValueStore()
        let streams = StreamingQualityStore(keyValueStore: storage)
        let downloads = DownloadQualityStore(keyValueStore: storage)
        #expect(downloads.settings.quality == .maximum)
        for choice in choices {
            streams.update { $0.wifiQuality = choice }
            streams.update { $0.cellularQuality = .low }
            downloads.update { $0.quality = .kbps256 }
            let saved = StreamingQualityStore(keyValueStore: storage).settings
            #expect(saved.effectiveQuality(for: .wifi) == choice)
            #expect(saved.effectiveQuality(for: .cellular) == .low)
            #expect(DownloadQualityStore(keyValueStore: storage).settings.quality == .kbps256)
        }
    }

    @Test("Older linked and independent preferences migrate without relabeling historical transfers")
    func legacyQualityPreferences() throws {
        let storage = InMemoryKeyValueStore()
        let linked = """
        {"wifiQuality":"high","cellularQuality":"medium","useSeparateCellularQuality":false,
         "preferredTranscodeCodec":"mp3","allowMultichannelDirectPlay":false}
        """
        storage.set(Data(linked.utf8), forKey: StreamingQualityStore.defaultStorageKey)
        let migrated = StreamingQualityStore(keyValueStore: storage)
        #expect(migrated.settings == StreamingQualitySettings(
            wifiQuality: .high, cellularQuality: .high, preferredTranscodeCodec: .mp3, allowMultichannelDirectPlay: false
        ))
        migrated.update { $0.wifiQuality = .kbps256 }
        #expect(StreamingQualityStore(keyValueStore: storage).settings.cellularQuality == .high)

        let separate = """
        {"wifiQuality":"medium","cellularQuality":"dataSaver","useSeparateCellularQuality":true,
         "preferredTranscodeCodec":"aac","allowMultichannelDirectPlay":true}
        """
        storage.set(Data(separate.utf8), forKey: StreamingQualityStore.defaultStorageKey)
        let saved = StreamingQualityStore(keyValueStore: storage).settings
        #expect(saved.wifiQuality == .low)
        #expect(saved.cellularQuality == .low)
        for (raw, bitrate) in [("medium", 192_000), ("dataSaver", 96_000)] {
            let previous = try JSONDecoder().decode(StreamingQuality.self, from: JSONEncoder().encode(raw))
            #expect(previous.maxBitrate == bitrate)
            let downloads = DownloadQualitySettings(quality: previous, preferredTranscodeCodec: .mp3)
            storage.set(try JSONEncoder().encode(downloads), forKey: DownloadQualityStore.defaultStorageKey)
            #expect(DownloadQualityStore(keyValueStore: storage).settings == DownloadQualitySettings(
                quality: .low, preferredTranscodeCodec: .mp3
            ))
        }
    }

    @Test("Each capped network preference reaches Jellyfin, including the 256 kbps boundary")
    func networkBitrateRequests() async throws {
        let session = try StreamingTestAudioBuilder.makeSession()
        let track = StreamingTestAudioBuilder.makeTrack(id: "song", container: "flac", codec: "flac", bitrate: 980_000)
        for quality in StreamingQuality.playbackChoices {
            guard let bitrate = quality.maxBitrate else { continue }
            let exact = StreamingTestAudioBuilder.makeTrack(container: "mp3", codec: "mp3", bitrate: bitrate)
            let above = StreamingTestAudioBuilder.makeTrack(container: "mp3", codec: "mp3", bitrate: bitrate + 1)
            #expect(StreamPlaybackPlanner.plan(track: exact, quality: quality).preferredDelivery == .directStream)
            #expect(StreamPlaybackPlanner.plan(track: above, quality: quality).preferredDelivery == .transcoded)
            let transport = ScriptedHTTPTransport(dataHandler: { request, _ in
                let url = try #require(request.url)
                let data = try #require(request.httpBody)
                let body = try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
                #expect(body["EnableDirectPlay"] as? Bool == false)
                #expect(body["MaxStreamingBitrate"] as? Int == bitrate)
                let profile = try #require(body["DeviceProfile"] as? [String: Any])
                #expect(profile["MaxStreamingBitrate"] as? Int == bitrate)
                let response = """
                {"MediaSources":[{"Id":"song","Container":"flac","SupportsTranscoding":true,
                 "TranscodingContainer":"aac","TranscodingUrl":"/Audio/song/main.aac?AudioCodec=aac&AudioBitrate=\(bitrate)"}]}
                """
                return (Data(response.utf8), HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil)!)
            })
            let client = JellyfinClient(transport: transport)
            for network in StreamingNetworkClass.allCases {
                var settings = StreamingQualitySettings.default
                if network == .wifi { settings.wifiQuality = quality } else { settings.cellularQuality = quality }
                let result = try await client.preparePlayback(session: session, track: track, quality: settings, network: network)
                #expect(result.selectedQuality == quality)
                #expect(result.negotiatedMethod == .transcoded)
                #expect(result.url.query?.contains("AudioBitrate=\(bitrate)") == true)
            }
        }
    }

    // MARK: 2. Direct-Play Eligibility, Quality Caps & Multichannel Route Planning

    @Test("Eligible FLAC, MP3, AAC, ALAC direct-play at Original; incompatible formats transcode")
    func directPlayEligibilityMatrix() {
        let eligibleCases: [(String, String, DirectPlayCodec)] = [
            ("flac", "flac", .flac),
            ("mp3", "mp3", .mp3),
            ("m4a", "aac", .aac),
            ("mov,mp4,m4a,3gp,3g2,mj2", "aac", .aac),
            ("m4a", "alac", .alac),
            ("mov,mp4,m4a,3gp,3g2,mj2", "alac", .alac),
            ("wav", "pcm_s16le", .pcm)
        ]

        for (container, codec, expected) in eligibleCases {
            let track = StreamingTestAudioBuilder.makeTrack(container: container, codec: codec, bitrate: 980_000)
            let plan = StreamPlaybackPlanner.plan(track: track, quality: .maximum, route: .stereo())
            #expect(plan.preferredDelivery == .directStream, "Expected direct stream for \(container)/\(codec)")
            #expect(plan.directPlayEligibleAtMaximum == true)
            if case let .eligible(detected, _) = plan.eligibility {
                #expect(detected == expected)
            } else {
                Issue.record("Expected eligible codec \(expected) for \(container)/\(codec)")
            }
        }

        let incompatibleCases: [(String, String)] = [
            ("asf", "wmav2"),
            ("ogg", "vorbis"),
            ("webm", "opus"),
            ("m4a", "opus"),
            ("mkv", "ac3"),
            ("dts", "dts"),
            ("dsf", "dsd_lsbf")
        ]

        for (container, codec) in incompatibleCases {
            let track = StreamingTestAudioBuilder.makeTrack(container: container, codec: codec, bitrate: 192_000)
            let plan = StreamPlaybackPlanner.plan(track: track, quality: .maximum, route: .stereo())
            #expect(plan.preferredDelivery == .transcoded, "Expected transcode for \(container)/\(codec)")
            #expect(plan.directPlayEligibleAtMaximum == false)
        }
    }

    @Test("Quality ceilings direct-play tracks within bitrate cap and transcode tracks above it")
    func qualityBitrateCeilings() {
        let mp3Low = StreamingTestAudioBuilder.makeTrack(container: "mp3", codec: "mp3", bitrate: 128_000)
        let mp3High = StreamingTestAudioBuilder.makeTrack(container: "mp3", codec: "mp3", bitrate: 320_000)
        let flacUnknownBitrate = StreamingTestAudioBuilder.makeTrack(container: "flac", codec: "flac", bitrate: nil)

        let lowPlan = StreamPlaybackPlanner.plan(track: mp3Low, quality: .kbps256)
        #expect(lowPlan.preferredDelivery == .directStream)
        #expect(lowPlan.maxStreamingBitrate == 256_000)

        let highPlan = StreamPlaybackPlanner.plan(track: mp3High, quality: .kbps256)
        #expect(highPlan.preferredDelivery == .transcoded)
        #expect(highPlan.directPlayEligibleAtMaximum == true)
        #expect(highPlan.transcodeProfile.maxBitrate == 256_000)

        let flacPlan = StreamPlaybackPlanner.plan(track: flacUnknownBitrate, quality: .high)
        #expect(flacPlan.preferredDelivery == .transcoded)
        #expect(flacPlan.directPlayEligibleAtMaximum == true)
        #expect(flacPlan.transcodeProfile.maxBitrate == 320_000)
    }

    @Test("Multichannel route negotiation preserves 5.1 on multichannel routes and downmixes on stereo routes")
    func multichannelRouteNegotiation() {
        let flac51 = StreamingTestAudioBuilder.makeTrack(container: "flac", codec: "flac", bitrate: 2_400_000, sampleRate: 48_000, channels: 6)
        let ac351 = StreamingTestAudioBuilder.makeTrack(container: "ac3", codec: "ac3", bitrate: 448_000, sampleRate: 48_000, channels: 6)

        let stereoRoute = AudioOutputRouteCapabilities.stereo(routeName: "Built-in Speakers")
        let avrRoute = AudioOutputRouteCapabilities.multichannel(routeName: "HDMI AVR", channels: 6)

        let directOnStereo = StreamPlaybackPlanner.plan(track: flac51, quality: .maximum, route: stereoRoute)
        #expect(directOnStereo.preferredDelivery == .directStream)
        #expect(directOnStereo.preservesMultichannel == false)
        #expect(directOnStereo.targetOutputChannels == 2)

        let directOnAVR = StreamPlaybackPlanner.plan(track: flac51, quality: .maximum, route: avrRoute)
        #expect(directOnAVR.preferredDelivery == .directStream)
        #expect(directOnAVR.preservesMultichannel == true)
        #expect(directOnAVR.targetOutputChannels == 6)

        let disabledMulti = StreamPlaybackPlanner.plan(
            track: flac51,
            quality: .maximum,
            route: avrRoute,
            allowMultichannelDirectPlay: false
        )
        #expect(disabledMulti.preferredDelivery == .transcoded)
        #expect(disabledMulti.preservesMultichannel == false)
        #expect(disabledMulti.transcodeProfile.maxChannels == 2)

        let ac3OnAVRAAC = StreamPlaybackPlanner.plan(track: ac351, quality: .maximum, route: avrRoute, preferredTranscodeCodec: .aac)
        #expect(ac3OnAVRAAC.preferredDelivery == .transcoded)
        #expect(ac3OnAVRAAC.transcodeProfile.codec == .aac)
        #expect(ac3OnAVRAAC.transcodeProfile.maxChannels == 6)

        let ac3OnAVRMP3 = StreamPlaybackPlanner.plan(track: ac351, quality: .maximum, route: avrRoute, preferredTranscodeCodec: .mp3)
        #expect(ac3OnAVRMP3.preferredDelivery == .transcoded)
        #expect(ac3OnAVRMP3.transcodeProfile.codec == .mp3)
        #expect(ac3OnAVRMP3.transcodeProfile.maxChannels == 2)
        #expect(ac3OnAVRMP3.fallbackTranscodeProfile.maxChannels == 6)
    }

    // MARK: 3. Jellyfin PlaybackInfo Negotiation & Actionable Denial

    @Test("JellyfinClient negotiates direct play, quality-triggered transcode, metadata-revealed transcode, and actionable denials")
    func jellyfinPlaybackNegotiationAndDenial() async throws {
        let session = try StreamingTestAudioBuilder.makeSession()

        // 1. Direct play for ALAC at Original.
        let alacTrack = StreamingTestAudioBuilder.makeTrack(id: "alac-1", container: "m4a", codec: "alac", bitrate: 900_000)
        let directTransport = ScriptedHTTPTransport(dataHandler: { request, _ in
            let url = try #require(request.url)
            let bodyData = try #require(request.httpBody)
            let body = try #require(JSONSerialization.jsonObject(with: bodyData) as? [String: Any])
            #expect(body["EnableDirectPlay"] as? Bool == true)
            #expect(body["EnableDirectStream"] as? Bool == true)
            let json = """
            {
              "PlaySessionId": "ps-alac",
              "MediaSources": [{
                "Id": "src-alac-1",
                "Container": "m4a",
                "Size": 18000000,
                "SupportsDirectPlay": true,
                "SupportsDirectStream": true,
                "SupportsTranscoding": true,
                "MediaStreams": [{ "Type": "Audio", "Codec": "alac", "BitRate": 900000, "SampleRate": 48000, "Channels": 2 }]
              }]
            }
            """
            return (Data(json.utf8), HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil)!)
        })
        let directClient = JellyfinClient(transport: directTransport)
        let directReq = try await directClient.preparePlayback(session: session, track: alacTrack, quality: .maximum)
        #expect(directReq.requestedMode == .directStream)
        #expect(directReq.negotiatedMethod == .directStream)
        #expect(directReq.url.path == "/jf/Audio/alac-1/stream")
        #expect(directReq.url.query?.contains("static=true") == true)
        #expect(directReq.url.absoluteString.contains("secret-test-token") == false)
        #expect(directReq.selectedQuality == .maximum)

        // 2. Incomplete track metadata reveals bitrate over cap -> auto re-negotiates transcode when first response omits TranscodingUrl.
        let unknownBitrateMP3 = StreamingTestAudioBuilder.makeTrack(id: "mp3-unk", container: "mp3", codec: "mp3", bitrate: nil)
        let renegotiateTransport = ScriptedHTTPTransport(dataHandler: { request, callIndex in
            let url = try #require(request.url)
            let bodyData = try #require(request.httpBody)
            let body = try #require(JSONSerialization.jsonObject(with: bodyData) as? [String: Any])
            if callIndex == 0 {
                #expect(body["EnableDirectPlay"] as? Bool == true)
                let json = """
                {
                  "PlaySessionId": "ps-1",
                  "MediaSources": [{
                    "Id": "src-mp3-unk",
                    "Container": "mp3",
                    "SupportsDirectPlay": true,
                    "SupportsDirectStream": true,
                    "SupportsTranscoding": true,
                    "MediaStreams": [{ "Type": "Audio", "Codec": "mp3", "BitRate": 320000, "SampleRate": 44100, "Channels": 2 }]
                  }]
                }
                """
                return (Data(json.utf8), HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil)!)
            } else {
                #expect(body["EnableDirectPlay"] as? Bool == false)
                #expect(body["MaxStreamingBitrate"] as? Int == 256_000)
                let json = """
                {
                  "PlaySessionId": "ps-2",
                  "MediaSources": [{
                    "Id": "src-mp3-unk",
                    "Container": "mp3",
                    "SupportsDirectPlay": false,
                    "SupportsDirectStream": false,
                    "SupportsTranscoding": true,
                    "TranscodingContainer": "aac",
                    "TranscodingUrl": "/Audio/mp3-unk/main.aac?AudioCodec=aac&AudioBitrate=256000&api_key=secret-test-token-999"
                  }]
                }
                """
                return (Data(json.utf8), HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil)!)
            }
        })
        let renegotiateClient = JellyfinClient(transport: renegotiateTransport)
        let transcodeReq = try await renegotiateClient.preparePlayback(session: session, track: unknownBitrateMP3, quality: .kbps256)
        #expect(renegotiateTransport.dataRequests.count == 2)
        #expect(transcodeReq.requestedMode == .transcoded)
        #expect(transcodeReq.url.path == "/jf/Audio/mp3-unk/main.aac")
        #expect(!transcodeReq.url.absoluteString.contains("secret-test-token"))
        let seekURL = try #require(transcodeReq.seekURLBuilder?(12.5))
        #expect(seekURL.absoluteString.contains("StartTimeTicks=125000000"))

        // 3. Actionable denial: account forbids transcoding on FLAC at 256 kbps -> suggests switching to Original.
        let flacTrack = StreamingTestAudioBuilder.makeTrack(id: "flac-deny", container: "flac", codec: "flac", bitrate: 980_000)
        let deniedTransport = ScriptedHTTPTransport(dataHandler: { request, _ in
            let url = try #require(request.url)
            let json = """
            {
              "ErrorCode": "NotAllowed",
              "MediaSources": [{
                "Id": "src-flac-deny",
                "Container": "flac",
                "SupportsDirectPlay": false,
                "SupportsDirectStream": false,
                "SupportsTranscoding": false
              }]
            }
            """
            return (Data(json.utf8), HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil)!)
        })
        let deniedClient = JellyfinClient(transport: deniedTransport)
        do {
            _ = try await deniedClient.preparePlayback(session: session, track: flacTrack, quality: .kbps256)
            Issue.record("Expected StreamingPlaybackError.transcodingDenied")
        } catch let error as StreamingPlaybackError {
            #expect(error == .transcodingDenied(
                reason: .accountPermissionDenied,
                sourceFormat: "flac",
                selectedQuality: .kbps256,
                canDirectPlayAtMaximum: true
            ))
            let description = try #require(error.errorDescription)
            #expect(description.contains("Original"))
            #expect(!description.contains("media.example.test"))
            #expect(!description.contains("secret-test-token"))

            let mapped = PlaybackErrorMapper.map(error: error, resumePosition: 0)
            #expect(mapped.kind == .transcodingDenied)
            #expect(mapped.canSwitchToMaximumForDirectPlay == true)
            #expect(mapped.isRetryable == false)
        }

        // 4. Actionable denial: WMA incompatible format with transcoding disabled -> cannot direct-play at Original.
        let wmaTrack = StreamingTestAudioBuilder.makeTrack(id: "wma-deny", container: "asf", codec: "wmav2", bitrate: 192_000)
        let wmaDeniedTransport = ScriptedHTTPTransport(dataHandler: { request, _ in
            let url = try #require(request.url)
            let json = """
            {
              "MediaSources": [{
                "Id": "src-wma-deny",
                "Container": "asf",
                "SupportsDirectPlay": false,
                "SupportsDirectStream": false,
                "SupportsTranscoding": false,
                "MediaStreams": [{ "Type": "Audio", "Codec": "wmav2" }]
              }]
            }
            """
            return (Data(json.utf8), HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil)!)
        })
        let wmaClient = JellyfinClient(transport: wmaDeniedTransport)
        do {
            _ = try await wmaClient.preparePlayback(session: session, track: wmaTrack, quality: .maximum)
            Issue.record("Expected StreamingPlaybackError.transcodingDenied for WMA")
        } catch let error as StreamingPlaybackError {
            #expect(error == .transcodingDenied(
                reason: .accountPermissionDenied,
                sourceFormat: "wmav2",
                selectedQuality: .maximum,
                canDirectPlayAtMaximum: false
            ))
            let mapped = PlaybackErrorMapper.map(error: error)
            #expect(mapped.kind == .transcodingDenied)
            #expect(mapped.canSwitchToMaximumForDirectPlay == false)
        }
    }

    @Test("PlaybackInfo remux and updated surround metadata trigger one compatible HTTP negotiation")
    func remuxOnlySourceNegotiatesCompatibleTranscode() async throws {
        let session = try StreamingTestAudioBuilder.makeSession()
        let track = StreamingTestAudioBuilder.makeTrack(id: "remux", container: "m4a", codec: "aac", bitrate: 120_000)
        let route = AudioOutputRouteCapabilities.multichannel(routeName: "Test surround", channels: 6)
        let transport = ScriptedHTTPTransport(dataHandler: { request, callIndex in
            let url = try #require(request.url)
            let data = try #require(request.httpBody)
            let body = try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
            let profile = try #require(body["DeviceProfile"] as? [String: Any])
            let transcodes = try #require(profile["TranscodingProfiles"] as? [[String: Any]])
            #expect(body["EnableDirectPlay"] as? Bool == (callIndex == 0))
            #expect(transcodes.first?["MaxAudioChannels"] as? String == (callIndex == 0 ? "2" : "6"))
            let json = callIndex == 0 ? """
                {"MediaSources":[{"Id":"src-remux","Container":"m4a","SupportsDirectPlay":false,
                  "SupportsDirectStream":true,"SupportsTranscoding":true,"TranscodingSubProtocol":"hls",
                  "TranscodingUrl":"/Audio/remux/master.m3u8",
                  "MediaStreams":[{"Type":"Audio","Codec":"aac","Channels":6}]}]}
                """ : """
                {"MediaSources":[{"Id":"src-remux","SupportsTranscoding":true,
                  "TranscodingContainer":"mp3","TranscodingUrl":"/Audio/remux/stream.mp3"}]}
                """
            return (Data(json.utf8), try #require(HTTPURLResponse(
                url: url, statusCode: 200, httpVersion: nil, headerFields: nil
            )))
        })
        let request = try await JellyfinClient(transport: transport)
            .preparePlayback(session: session, track: track, quality: .maximum, route: route)
        #expect(transport.dataRequests.count == 2)
        #expect(request.url.pathExtension == "mp3")
        #expect(request.negotiatedMethod == .transcoded)
        #expect(request.negotiatedTranscodeCodec == "mp3")
        #expect(request.sourceChannels == 6)
        #expect(request.targetOutputChannels == 2)
    }

    @Test("PlaybackInfo errors without sources and denied transcode URLs retain actionable quality feedback")
    func transcodeDenialFromNegotiationOrStream() async throws {
        let session = try StreamingTestAudioBuilder.makeSession()
        let track = StreamingTestAudioBuilder.makeTrack(id: "denied", container: "flac", codec: "flac", bitrate: 900_000)
        let denial = StreamingPlaybackError.transcodingDenied(
            reason: .accountPermissionDenied,
            sourceFormat: "flac",
            selectedQuality: .low,
            canDirectPlayAtMaximum: true
        )
        for denyNegotiation in [true, false] {
            let transport = ScriptedHTTPTransport(dataHandler: { request, _ in
                let json = denyNegotiation ? """
                    {"ErrorCode":"NotAllowed"}
                    """ : """
                    {"MediaSources":[{"Id":"src-denied","SupportsTranscoding":true,
                      "TranscodingUrl":"/Audio/denied/stream.aac?AudioCodec=aac"}]}
                    """
                let url = try #require(request.url)
                return (Data(json.utf8), try #require(HTTPURLResponse(
                    url: url, statusCode: 200, httpVersion: nil, headerFields: nil
                )))
            }, streamHandler: { request, _ in
                let url = try #require(request.url)
                return HTTPResponseChunkStream(
                    response: try #require(HTTPURLResponse(
                        url: url, statusCode: 403, httpVersion: nil, headerFields: nil
                    )),
                    chunks: StreamingTestAudioBuilder.chunkedStream(data: Data())
                )
            })
            await #expect(throws: denial) {
                let request = try await JellyfinClient(transport: transport)
                    .preparePlayback(session: session, track: track, quality: .low)
                _ = try await AudioDecoderFactory.open(
                    source: .httpStream(request, title: track.title),
                    transport: transport,
                    outputRoute: "Test",
                    recoveryPolicy: .fastForTests
                )
            }
            #expect(transport.dataRequests.count == 1)
            #expect(transport.streamRequests.count == (denyNegotiation ? 0 : 1))
            #expect(denial.errorDescription?.contains("Original") == true)
        }
    }

    @Test("A large network callback cannot evict unread sequential audio")
    func oversizedChunkRespectsReadAhead() async throws {
        let data = Data((0..<4096).map { UInt8(truncatingIfNeeded: $0) })
        let url = URL(string: "https://example.invalid/burst")!
        let request = AudioStreamRequest(url: url, requestedMode: .directStream, negotiatedMethod: .directStream)
        let transport = ScriptedHTTPTransport(dataHandler: StreamingTestAudioBuilder.wavRangeResponse(data))
        let reader = BoundedHTTPRangeReader(
            request: request,
            initialStream: HTTPResponseChunkStream(
                response: HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil)!,
                chunks: AsyncThrowingStream { $0.yield(data); $0.finish() }
            ),
            contentLength: Int64(data.count), transport: transport,
            blockSize: 128, maxCacheBytes: 1024, prefetchAheadBytes: 512
        )
        defer { reader.cancel() }

        var bytes = Data(count: data.count)
        let result = bytes.withUnsafeMutableBytes { reader.read(at: 0, length: $0.count, into: $0.baseAddress!) }
        #expect(result.status == noErr)
        #expect(bytes == data)
        #expect(transport.dataRequests.isEmpty)
    }

    @Test("Read-ahead follows actual audio beyond a seek estimate without draining metadata gaps")
    func seekReadAheadFollowsActualOffset() async throws {
        let data = Data((0..<16_384).map { UInt8(truncatingIfNeeded: $0 / 128) })
        let url = URL(string: "https://example.invalid/large-cover")!
        let request = AudioStreamRequest(url: url, requestedMode: .directStream, negotiatedMethod: .directStream)
        let rangeResponse = StreamingTestAudioBuilder.wavRangeResponse(data)
        let transport = ScriptedHTTPTransport(dataHandler: rangeResponse, streamHandler: { request, index in
            let (bytes, response) = try await rangeResponse(request, index)
            return HTTPResponseChunkStream(response: response, chunks: StreamingTestAudioBuilder.chunkedStream(data: bytes))
        })
        let reader = BoundedHTTPRangeReader(
            request: request,
            initialStream: HTTPResponseChunkStream(
                response: HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil)!,
                chunks: AsyncThrowingStream { _ in }
            ),
            contentLength: Int64(data.count), transport: transport,
            blockSize: 128, maxCacheBytes: 2048, prefetchAheadBytes: 512
        )
        defer { reader.cancel() }

        reader.restartPrefetchIfNeeded(nearByteOffset: 1024)
        for _ in 0..<200 where reader.totalBytesReceived < 640 {
            try await Task.sleep(for: .milliseconds(5))
        }
        try #require(reader.totalBytesReceived == 640)
        // A metadata probe must not redirect the sequential stream.
        var metadata: UInt8 = 0
        let probe = reader.read(at: 12_288, length: 1, into: &metadata)
        try #require(probe.status == noErr)
        // The real audio follows a large embedded cover. Read one four-block range.
        var bytes = Data(count: 512)
        let first = bytes.withUnsafeMutableBytes { reader.read(at: 8192, length: $0.count, into: $0.baseAddress!) }
        try #require(first.status == noErr)
        #expect(bytes == data[8192..<8704])
        let next = bytes.withUnsafeMutableBytes { reader.read(at: 8704, length: $0.count, into: $0.baseAddress!) }
        #expect(next.status == noErr)
        #expect(bytes == data[8704..<9216])
        #expect(transport.dataRequests.isEmpty)
        #expect(transport.streamRequests.compactMap { $0.value(forHTTPHeaderField: "Range") } == [
            "bytes=1024-16383", "bytes=12288-12799", "bytes=8192-8703", "bytes=8704-16383"
        ])
        #expect(reader.totalBytesReceived < 4096)
    }

    @Test("Dropping a throttled range reader releases its suspended ingestion")
    func releaseThrottledRangeReader() async throws {
        let url = URL(string: "https://example.invalid/throttled")!
        let request = AudioStreamRequest(url: url, requestedMode: .directStream, negotiatedMethod: .directStream)
        let data = Data(repeating: 1, count: 8192)
        var reader: BoundedHTTPRangeReader? = BoundedHTTPRangeReader(
            request: request,
            initialStream: HTTPResponseChunkStream(
                response: HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil)!,
                chunks: AsyncThrowingStream { $0.yield(data); $0.finish() }
            ),
            contentLength: Int64(data.count), transport: ScriptedHTTPTransport(),
            blockSize: 128, maxCacheBytes: 1024, prefetchAheadBytes: 512
        )
        let retainedReader = { [weak reader] in reader }
        defer { retainedReader()?.cancel() }
        for _ in 0..<200 where reader?.totalBytesReceived != 640 {
            try await Task.sleep(for: .milliseconds(5))
        }
        try #require(reader?.totalBytesReceived == 640)
        reader = nil
        for _ in 0..<100 where retainedReader() != nil {
            try await Task.sleep(for: .milliseconds(5))
        }
        #expect(retainedReader() == nil)
    }

    @Test("Progressive decoder retains unconsumed packet bytes and descriptions across small output fills",
          arguments: [false, true])
    func progressivePartialPacketReads(compressed: Bool) throws {
        let url = URL(string: compressed ? "https://example.invalid/partial.aac" : "https://example.invalid/partial.wav")!
        let fileTypeHint: AudioFileTypeID = compressed ? kAudioFileAAC_ADTSType : kAudioFileWAVEType
        let request = AudioStreamRequest(url: url, fileTypeHint: fileTypeHint,
                                         requestedMode: .directStream, negotiatedMethod: .directStream)
        let data: Data
        if compressed {
            let dir = try StreamingTestAudioBuilder.makeTempDir("adts")
            defer { try? FileManager.default.removeItem(at: dir) }
            let fileURL = dir.appendingPathComponent("partial.aac")
            try DeterministicAudioFileWriter.write(format: .aacADTS, to: fileURL, frameCount: 16_387, sampleRate: 44_100)
            data = try Data(contentsOf: fileURL)
        } else {
            data = try StreamingTestAudioBuilder.makeWAVData(frameCount: 16_387)
        }
        func decode(_ capacity: AVAudioFrameCount) throws -> [Float] {
            let decoder = try ProgressiveStreamAudioDecoder(
                request: request,
                initialStream: HTTPResponseChunkStream(
                    response: HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil)!,
                    chunks: StreamingTestAudioBuilder.chunkedStream(data: data, chunkSize: 8192)
                ),
                contentLength: nil, supportsByteRanges: false, outputRoute: "Test"
            )
            defer { decoder.cancel() }
            return try StreamingTestAudioBuilder.readAllFrames(from: decoder, capacity: capacity)
        }
        let reference = try decode(4096)
        #expect(compressed ? reference.count >= 16_387 : reference.count == 16_387)
        let smallReads = try decode(17)
        #expect(smallReads.elementsEqual(reference))
    }

    @Test("Progressive ingestion wakes when packets drain and releases a paused decoder",
          arguments: [false, true])
    func progressiveBackpressure(drain: Bool) async throws {
        let url = URL(string: "https://example.invalid/throttled.wav")!
        let request = AudioStreamRequest(url: url, fileTypeHint: kAudioFileWAVEType,
                                         requestedMode: .transcoded, negotiatedMethod: .transcoded)
        let wav = try StreamingTestAudioBuilder.makeWAVData(frameCount: 44_100)
        var decoder: ProgressiveStreamAudioDecoder? = try ProgressiveStreamAudioDecoder(
            request: request,
            initialStream: HTTPResponseChunkStream(
                response: HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil)!,
                chunks: StreamingTestAudioBuilder.chunkedStream(data: wav, chunkSize: 4096)
            ),
            contentLength: nil, supportsByteRanges: false, outputRoute: "Test", maxQueuedPacketBytes: 16_384
        )
        let retainedDecoder = { [weak decoder] in decoder }
        defer { retainedDecoder()?.cancel() }
        if drain, let decoder {
            let samples = try StreamingTestAudioBuilder.readAllFrames(from: decoder)
            #expect(samples.count == 44_100)
            #expect(decoder.deliveryReport.peakBufferedBytes <= 16_384)
        }
        decoder = nil
        for _ in 0..<100 where retainedDecoder() != nil {
            try await Task.sleep(for: .milliseconds(5))
        }
        #expect(retainedDecoder() == nil)
    }

    @Test("Cancelling a stalled decoder open stops ingestion without retry or fallback", arguments: [false, true])
    func cancelStalledStreamOpen(rangeBacked: Bool) async throws {
        let url = URL(string: "https://example.invalid/stalled.wav")!
        let request = AudioStreamRequest(url: url, fileTypeHint: kAudioFileWAVEType,
                                         requestedMode: .directStream, negotiatedMethod: .directStream)
        let (events, signal) = AsyncStream<String>.makeStream()
        let transport = ScriptedHTTPTransport(streamHandler: { _, _ in
            var fields = ["Content-Type": "audio/wav", "Content-Length": "1048576"]
            if rangeBacked { fields["Accept-Ranges"] = "bytes" }
            let response = HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: fields)!
            let chunks = AsyncThrowingStream<Data, Error>(unfolding: {
                signal.yield("reading")
                return try await withTaskCancellationHandler {
                    try await Task.sleep(for: .seconds(5))
                    return nil
                } onCancel: {
                    signal.yield("cancelled")
                }
            })
            return HTTPResponseChunkStream(response: response, chunks: chunks)
        })
        let opening = Task {
            try await AudioDecoderFactory.open(
                source: .httpStream(request, title: "Stalled"), transport: transport, outputRoute: "Test",
                recoveryPolicy: StreamRecoveryPolicy(maxAttempts: 0, rangeRequestTimeoutSeconds: 2, streamOpenTimeoutSeconds: 2)
            )
        }
        let watchdog = Task {
            try await Task.sleep(for: .seconds(4))
            signal.finish()
        }
        defer {
            watchdog.cancel()
            opening.cancel()
        }
        var iterator = events.makeAsyncIterator()
        try #require(await iterator.next() == "reading")
        let start = ContinuousClock.now
        opening.cancel()
        do {
            let decoder = try await opening.value
            decoder.cancel()
            Issue.record("Cancelled open returned a decoder")
        } catch AudioPlaybackError.cancelled {
            // Expected even if AudioFileOpenWithCallbacks reported a parse failure on cancellation.
        }
        #expect(await iterator.next() == "cancelled")
        #expect(start.duration(to: .now) < .seconds(1))
        #expect(transport.streamRequests.count == 1)
    }

    @Test("An ignored Range is streamed once and reused only if complete", arguments: [-1, 0, 1])
    func ignoredRangeUsesSingleBody(sizeDelta: Int) throws {
        let data = Data((0..<16_384).map { UInt8(truncatingIfNeeded: $0 / 128) })
        let body = (data + Data([0])).prefix(data.count + sizeDelta)
        let url = URL(string: "https://example.invalid/ignored-range")!
        let request = AudioStreamRequest(url: url, requestedMode: .directStream, negotiatedMethod: .directStream)
        let response = HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil,
                                       headerFields: ["Content-Length": String(data.count)])!
        let transport = ScriptedHTTPTransport(dataHandler: { _, _ in (data, response) }, streamHandler: { _, _ in
            HTTPResponseChunkStream(response: response, chunks: StreamingTestAudioBuilder.chunkedStream(data: body, chunkSize: 128))
        })
        let reader = BoundedHTTPRangeReader(
            request: request,
            initialStream: HTTPResponseChunkStream(response: response, chunks: AsyncThrowingStream { _ in }),
            contentLength: Int64(data.count), transport: transport,
            blockSize: 128, maxCacheBytes: 1024, prefetchAheadBytes: 512
        )
        defer { reader.cancel() }
        for offset in [1024, 4096, 8192, 1024] {
            var bytes = Data(count: 512)
            let result = bytes.withUnsafeMutableBytes {
                reader.read(at: Int64(offset), length: $0.count, into: $0.baseAddress!)
            }
            if sizeDelta != 0 {
                #expect(result.status != noErr)
                #expect(reader.fatalError as? StreamingPlaybackError == .invalidRangeResponse(expectedOffset: 1024, statusCode: 200))
                return
            }
            try #require(result.status == noErr)
            #expect(bytes == data[offset..<(offset + bytes.count)])
        }
        reader.restartPrefetchIfNeeded(nearByteOffset: 12_288)
        #expect(transport.dataRequests.isEmpty)
        #expect(transport.streamRequests.count == 1)
        #expect(reader.totalBytesReceived == Int64(data.count))
        #expect(reader.peakBufferedBytes <= 1024)
    }

    @Test("An evicted partial block never supplies zero-filled audio when its suffix arrives")
    func partialBlockEviction() async throws {
        let data = Data(repeating: 0x79, count: 4096)
        let url = URL(string: "https://example.invalid/eviction")!
        let request = AudioStreamRequest(url: url, requestedMode: .directStream, negotiatedMethod: .directStream)
        let rangeResponse = StreamingTestAudioBuilder.wavRangeResponse(data)
        let transport = ScriptedHTTPTransport(streamHandler: { request, index in
            let (bytes, response) = try await rangeResponse(request, index)
            return HTTPResponseChunkStream(response: response, chunks: StreamingTestAudioBuilder.chunkedStream(data: bytes))
        })
        let body = AsyncThrowingStream<Data, Error>.makeStream()
        let reader = BoundedHTTPRangeReader(
            request: request,
            initialStream: HTTPResponseChunkStream(
                response: HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil)!,
                chunks: body.stream
            ),
            contentLength: Int64(data.count), transport: transport,
            blockSize: 128, maxCacheBytes: 1024, prefetchAheadBytes: 512
        )
        defer { reader.cancel() }
        func read(at offset: Int64, count: Int) throws -> Data {
            var bytes = Data(count: count)
            let result = bytes.withUnsafeMutableBytes { reader.read(at: offset, length: count, into: $0.baseAddress!) }
            try #require(result.status == noErr && result.bytesRead == count)
            return bytes
        }

        body.continuation.yield(data.prefix(64))
        _ = try read(at: 0, count: 64)
        // Each nonsequential read fetches four blocks, evicting the first half-block.
        _ = try read(at: 1024, count: 1)
        _ = try read(at: 2048, count: 1)
        body.continuation.yield(data[64..<384])
        _ = try read(at: 128, count: 128)
        let block = try read(at: 0, count: 128)
        #expect(block == data.prefix(128))
    }

    @Test("A FLAC ending well before its declared frame count is an interruption")
    func truncatedFLACCannotFinishTrack() async throws {
        let full = try StreamingTestAudioBuilder.makeFLACData(frameCount: 176_400)
        let partial = Data(full.prefix(full.count / 2))
        let url = URL(string: "https://example.invalid/short.flac")!
        let transport = ScriptedHTTPTransport(
            dataHandler: StreamingTestAudioBuilder.wavRangeResponse(partial),
            streamHandler: { _, _ in
                let response = HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: [
                    "Content-Length": String(partial.count), "Content-Type": "audio/flac", "Accept-Ranges": "bytes"
                ])!
                return HTTPResponseChunkStream(response: response, chunks: StreamingTestAudioBuilder.chunkedStream(data: partial))
            }
        )
        let request = AudioStreamRequest(url: url, fileTypeHint: kAudioFileFLACType, expectedDuration: 4,
                                         requestedMode: .directStream, negotiatedMethod: .directStream)
        let decoder = try await AudioDecoderFactory.open(source: .httpStream(request, title: "Short"),
                                                         transport: transport, outputRoute: "Test")
        defer { decoder.cancel() }
        #expect(throws: StreamingPlaybackError.self) {
            _ = try StreamingTestAudioBuilder.readAllFrames(from: decoder)
        }
        #expect(decoder.currentFrame > 0 && decoder.currentFrame < 176_400)
    }

    @Test("A direct stream that delivers the whole file before a connection error finishes without resuming")
    func completeRangeStreamIgnoresLateDisconnect() async throws {
        let wave = try StreamingTestAudioBuilder.makeWAVData(sampleRate: 44_100, channels: 2, frameCount: 22_050)
        let url = try #require(URL(string: "https://example.invalid/complete.wav"))
        let transport = ScriptedHTTPTransport(
            dataHandler: StreamingTestAudioBuilder.wavRangeResponse(wave),
            streamHandler: { _, index in
                #expect(index == 0)
                return HTTPResponseChunkStream(
                    response: try #require(HTTPURLResponse(
                        url: url, statusCode: 200, httpVersion: nil,
                        headerFields: ["Content-Length": String(wave.count), "Accept-Ranges": "bytes", "Content-Type": "audio/wav"]
                    )),
                    chunks: StreamingTestAudioBuilder.chunkedStream(data: wave, errorAfterTruncation: URLError(.networkConnectionLost))
                )
            }
        )
        let request = AudioStreamRequest(
            url: url,
            fileTypeHint: kAudioFileWAVEType,
            expectedDuration: 0.5,
            requestedMode: .directStream,
            negotiatedMethod: .directStream,
            sourceContainer: "wav",
            sourceCodec: "pcm_s16le",
            selectedQuality: .maximum
        )
        let decoder = try await AudioDecoderFactory.open(
            source: .httpStream(request, title: "Complete WAV"),
            transport: transport,
            outputRoute: "Test",
            recoveryPolicy: .fastForTests
        )
        #expect(try StreamingTestAudioBuilder.readAllFrames(from: decoder).count == 22_050)
        #expect(decoder.deliveryReport.recoveryAttempts == 0)
        #expect(transport.streamRequests.count == 1)
    }

    // MARK: 4. Strict HTTP Range Validation

    @Test("HTTPRangeResponseValidator prevents offset corruption and flags truncated 206 bodies as retryable")
    func httpRangeValidation() throws {
        let url = URL(string: "https://example.invalid/audio.flac")!
        let fullData = Data((0..<1000).map { UInt8($0 % 251) })

        // Valid 206
        let ok206 = HTTPURLResponse(
            url: url,
            statusCode: 206,
            httpVersion: "HTTP/1.1",
            headerFields: ["Content-Range": "bytes 200-399/1000"]
        )!
        let slice = try HTTPRangeResponseValidator.validateDataResponse(
            response: ok206,
            data: fullData.subdata(in: 200..<400),
            requestedRange: 200...399,
            expectedTotalLength: 1000
        )
        #expect(slice == fullData.subdata(in: 200..<400))

        // Truncated 206 body -> retryable streamInterrupted
        do {
            _ = try HTTPRangeResponseValidator.validateDataResponse(
                response: ok206,
                data: fullData.subdata(in: 200..<300),
                requestedRange: 200...399,
                expectedTotalLength: 1000
            )
            Issue.record("Expected truncated 206 to throw")
        } catch let err as StreamingPlaybackError {
            #expect(err.isRetryable == true)
            if case .streamInterrupted = err {} else {
                Issue.record("Expected streamInterrupted, got \(err)")
            }
        }

        // Wrong start offset in 206 -> non-retryable invalidRangeResponse
        let wrongOffset206 = HTTPURLResponse(
            url: url,
            statusCode: 206,
            httpVersion: "HTTP/1.1",
            headerFields: ["Content-Range": "bytes 0-199/1000"]
        )!
        #expect(throws: StreamingPlaybackError.invalidRangeResponse(expectedOffset: 200, statusCode: 206)) {
            _ = try HTTPRangeResponseValidator.validateDataResponse(
                response: wrongOffset206,
                data: fullData.subdata(in: 0..<200),
                requestedRange: 200...399,
                expectedTotalLength: 1000
            )
        }

        // Stream resume at offset > 0 rejects 200 OK to prevent writing byte-0 data mid-file
        let ignoredRange200 = HTTPURLResponse(
            url: url,
            statusCode: 200,
            httpVersion: "HTTP/1.1",
            headerFields: ["Content-Length": "1000"]
        )!
        #expect(throws: StreamingPlaybackError.invalidRangeResponse(expectedOffset: 200, statusCode: 200)) {
            _ = try HTTPRangeResponseValidator.validateStreamResumeResponse(
                response: ignoredRange200,
                expectedStartOffset: 200,
                expectedTotalLength: 1000
            )
        }
    }

    // MARK: 5. Bounded Recovery of Truncated HTTP Range Streams

    @Test(arguments: [192, 512])
    func rangeRetryBudgetRequiresSustainedProgress(kibibytes: Int) async throws {
        // Test the reader directly so independent metadata probes cannot supply missing bytes.
        let stride = kibibytes * 1024
        let length = stride * 5
        let url = URL(string: "https://media.example.test/recovery.wav")!
        let transport = ScriptedHTTPTransport(streamHandler: { request, index in
            let start = Int(StreamingTestAudioBuilder.parseRangeHeader(
                request.value(forHTTPHeaderField: "Range")
            )?.lowerBound ?? 0)
            #expect(start == index * stride)
            let response = try #require(HTTPURLResponse(
                url: url, statusCode: index == 0 ? 200 : 206, httpVersion: nil,
                headerFields: [
                    "Content-Length": "\(length - start)",
                    "Content-Range": "bytes \(start)-\(length - 1)/\(length)"
                ]
            ))
            return HTTPResponseChunkStream(
                response: response,
                chunks: StreamingTestAudioBuilder.chunkedStream(
                    data: Data(repeating: UInt8(index), count: stride),
                    errorAfterTruncation: index < 4 ? URLError(.networkConnectionLost) : nil
                )
            )
        })
        let request = AudioStreamRequest(url: url, requestedMode: .directStream, negotiatedMethod: .directStream)
        let attempts = LockedCollector<Int>()
        let initial = try await transport.stream(for: request.makeURLRequest())
        let reader = BoundedHTTPRangeReader(
            request: request, initialStream: initial, contentLength: Int64(length), transport: transport,
            recoveryPolicy: .fastForTests,
            onRecoveryEvent: { if case let .recovering(attempt, _, _) = $0 { attempts.append(attempt) } },
            prefetchAheadBytes: Int64(length)
        )
        defer { reader.cancel() }
        let deadline = ContinuousClock.now.advanced(by: .seconds(10))
        while reader.totalBytesReceived < length, reader.fatalError == nil, ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        if kibibytes == 512 {
            #expect(reader.totalBytesReceived == length)
            #expect(attempts.values == [1, 1, 1, 1])
            #expect(reader.recoveryAttempts == 4)
        } else {
            guard case .streamInterrupted(attempts: 3, _)? = reader.fatalError as? StreamingPlaybackError else {
                Issue.record("Expected interruption after three consecutive short recoveries")
                return
            }
            #expect(attempts.values == [1, 2, 3])
            #expect(transport.streamRequests.count == 4)
        }
    }

    @Test
    func transcodeRetryBudgetReplenishesAfterSustainedProgress() async throws {
        let frames = 44_100 * 4
        let audio = try StreamingTestAudioBuilder.makeWAVData(frameCount: frames)
        let url = URL(string: "https://media.example.test/recovery.wav")!
        let transport = ScriptedHTTPTransport(streamHandler: { _, index in
            let response = try #require(HTTPURLResponse(
                url: url, statusCode: 200, httpVersion: nil, headerFields: ["Content-Type": "audio/wav"]
            ))
            return HTTPResponseChunkStream(
                response: response,
                chunks: StreamingTestAudioBuilder.chunkedStream(
                    data: audio, errorAfterTruncation: index < 4 ? URLError(.networkConnectionLost) : nil
                )
            )
        })
        let request = AudioStreamRequest(
            url: url, seekURLBuilder: { JellyfinClient.urlWithStartTimeTicks(base: url, seconds: $0) },
            fileTypeHint: kAudioFileWAVEType, expectedDuration: 20,
            requestedMode: .transcoded, negotiatedMethod: .transcoded
        )
        let decoder = try await AudioDecoderFactory.open(
            source: .httpStream(request, title: "Repeated drops"), transport: transport,
            outputRoute: "Test", recoveryPolicy: .fastForTests
        )
        defer { decoder.cancel() }
        let samples = try StreamingTestAudioBuilder.readAllFrames(from: decoder)
        #expect(samples.count == frames * 5)
        #expect(decoder.deliveryReport.recoveryAttempts == 4)
    }

    @Test("Truncated HTTP range FLAC stream recovers at exact byte offset after network drop without restarting from 0")
    func rangeStreamRecoversAfterNetworkDrop() async throws {
        let flacData = try StreamingTestAudioBuilder.makeFLACData(sampleRate: 44_100, channels: 2, frameCount: 88_200)
        let totalLength = Int64(flacData.count)
        let cutByte = flacData.count / 3
        let streamURL = URL(string: "https://media.example.test/Audio/trk-flac/stream?static=true")!

        // Reference decode from uninterrupted stream.
        let refTransport = ScriptedHTTPTransport(
            dataHandler: { req, _ in
                let range = StreamingTestAudioBuilder.parseRangeHeader(req.value(forHTTPHeaderField: "Range")) ?? 0...(totalLength - 1)
                let slice = flacData.subdata(in: Int(range.lowerBound)..<Int(range.upperBound + 1))
                let resp = HTTPURLResponse(
                    url: streamURL, statusCode: 206, httpVersion: "HTTP/1.1",
                    headerFields: [
                        "Content-Type": "audio/flac",
                        "Accept-Ranges": "bytes",
                        "Content-Range": "bytes \(range.lowerBound)-\(range.upperBound)/\(totalLength)"
                    ]
                )!
                return (slice, resp)
            },
            streamHandler: { _, _ in
                let resp = HTTPURLResponse(
                    url: streamURL, statusCode: 200, httpVersion: "HTTP/1.1",
                    headerFields: [
                        "Content-Type": "audio/flac",
                        "Accept-Ranges": "bytes",
                        "Content-Length": "\(totalLength)"
                    ]
                )!
                return HTTPResponseChunkStream(
                    response: resp,
                    chunks: StreamingTestAudioBuilder.chunkedStream(data: flacData, chunkSize: 16_384)
                )
            }
        )
        let request = AudioStreamRequest(
            url: streamURL,
            fileTypeHint: kAudioFileFLACType,
            expectedDuration: 2.0,
            requestedMode: .directStream,
            negotiatedMethod: .directStream,
            sourceContainer: "flac",
            sourceCodec: "flac",
            expectedContentLength: totalLength,
            selectedQuality: .maximum
        )
        let refDecoder = try await AudioDecoderFactory.open(
            source: .httpStream(request, title: "Ref FLAC"),
            transport: refTransport,
            outputRoute: "Test",
            recoveryPolicy: .fastForTests
        )
        let expectedSamples = try StreamingTestAudioBuilder.readAllFrames(from: refDecoder)
        #expect(expectedSamples.count == 88_200)

        // Now serve the same FLAC with a network drop at `cutByte` on stream call 0, then 206 resume from exact offset.
        let events = LockedCollector<StreamRecoveryState>()
        let faultTransport = ScriptedHTTPTransport(
            dataHandler: { req, _ in
                let range = StreamingTestAudioBuilder.parseRangeHeader(req.value(forHTTPHeaderField: "Range")) ?? 0...(totalLength - 1)
                let slice = flacData.subdata(in: Int(range.lowerBound)..<Int(range.upperBound + 1))
                let resp = HTTPURLResponse(
                    url: streamURL, statusCode: 206, httpVersion: "HTTP/1.1",
                    headerFields: [
                        "Content-Type": "audio/flac",
                        "Accept-Ranges": "bytes",
                        "Content-Range": "bytes \(range.lowerBound)-\(range.upperBound)/\(totalLength)"
                    ]
                )!
                return (slice, resp)
            },
            streamHandler: { req, callIndex in
                if callIndex == 0 {
                    let resp = HTTPURLResponse(
                        url: streamURL, statusCode: 200, httpVersion: "HTTP/1.1",
                        headerFields: [
                            "Content-Type": "audio/flac",
                            "Accept-Ranges": "bytes",
                            "Content-Length": "\(totalLength)"
                        ]
                    )!
                    return HTTPResponseChunkStream(
                        response: resp,
                        chunks: StreamingTestAudioBuilder.chunkedStream(
                            data: flacData,
                            chunkSize: 16_384,
                            truncateAfterBytes: cutByte,
                            errorAfterTruncation: URLError(.networkConnectionLost)
                        )
                    )
                }
                let range = try #require(StreamingTestAudioBuilder.parseRangeHeader(req.value(forHTTPHeaderField: "Range")))
                #expect(range.lowerBound == Int64(cutByte))
                #expect(range.upperBound == totalLength - 1)
                let slice = flacData.subdata(in: Int(range.lowerBound)..<Int(range.upperBound + 1))
                let resp = HTTPURLResponse(
                    url: streamURL, statusCode: 206, httpVersion: "HTTP/1.1",
                    headerFields: [
                        "Content-Type": "audio/flac",
                        "Accept-Ranges": "bytes",
                        "Content-Range": "bytes \(range.lowerBound)-\(range.upperBound)/\(totalLength)",
                        "Content-Length": "\(slice.count)"
                    ]
                )!
                return HTTPResponseChunkStream(
                    response: resp,
                    chunks: StreamingTestAudioBuilder.chunkedStream(data: slice, chunkSize: 16_384)
                )
            }
        )

        let decoder = try await AudioDecoderFactory.open(
            source: .httpStream(request, title: "Fault FLAC"),
            transport: faultTransport,
            outputRoute: "Test",
            recoveryPolicy: .fastForTests,
            onRecoveryEvent: { events.append($0) }
        )
        let recoveredSamples = try StreamingTestAudioBuilder.readAllFrames(from: decoder)

        #expect(recoveredSamples.count == expectedSamples.count)
        #expect(recoveredSamples == expectedSamples)
        #expect(faultTransport.streamRequests.count == 2)
        #expect(faultTransport.streamRequests[1].value(forHTTPHeaderField: "Range") == "bytes=\(cutByte)-\(totalLength - 1)")
        #expect(decoder.deliveryReport.recoveryAttempts == 1)
        #expect(events.values.contains(where: { if case .recovering(attempt: 1, maxAttempts: 3, _) = $0 { true } else { false } }))
        #expect(events.values.contains(.recovered(attempts: 1)))
    }

    @Test("Truncated HTTP range stream with clean premature EOF recovers seamlessly at exact byte offset")
    func rangeStreamRecoversAfterCleanPrematureEOF() async throws {
        let wavData = try StreamingTestAudioBuilder.makeWAVData(sampleRate: 44_100, channels: 2, frameCount: 88_200)
        let totalLength = Int64(wavData.count)
        let cutByte = wavData.count / 3
        let streamURL = URL(string: "https://media.example.test/Audio/trk-wav/stream?static=true")!

        let transport = ScriptedHTTPTransport(
            dataHandler: StreamingTestAudioBuilder.wavRangeResponse(wavData),
            streamHandler: { req, callIndex in
                if callIndex == 0 {
                    let resp = HTTPURLResponse(
                        url: streamURL, statusCode: 200, httpVersion: "HTTP/1.1",
                        headerFields: [
                            "Content-Type": "audio/wav",
                            "Accept-Ranges": "bytes",
                            "Content-Length": "\(totalLength)"
                        ]
                    )!
                    // Clean EOF with NO error thrown after `cutByte` bytes!
                    return HTTPResponseChunkStream(
                        response: resp,
                        chunks: StreamingTestAudioBuilder.chunkedStream(
                            data: wavData,
                            chunkSize: 16_384,
                            truncateAfterBytes: cutByte,
                            errorAfterTruncation: nil
                        )
                    )
                }
                let range = try #require(StreamingTestAudioBuilder.parseRangeHeader(req.value(forHTTPHeaderField: "Range")))
                #expect(range.lowerBound == Int64(cutByte))
                let slice = wavData.subdata(in: Int(range.lowerBound)..<Int(range.upperBound + 1))
                let resp = HTTPURLResponse(
                    url: streamURL, statusCode: 206, httpVersion: "HTTP/1.1",
                    headerFields: [
                        "Content-Type": "audio/wav",
                        "Accept-Ranges": "bytes",
                        "Content-Range": "bytes \(range.lowerBound)-\(range.upperBound)/\(totalLength)"
                    ]
                )!
                return HTTPResponseChunkStream(
                    response: resp,
                    chunks: StreamingTestAudioBuilder.chunkedStream(data: slice, chunkSize: 16_384)
                )
            }
        )

        let request = AudioStreamRequest(
            url: streamURL,
            fileTypeHint: kAudioFileWAVEType,
            expectedDuration: 2.0,
            requestedMode: .directStream,
            negotiatedMethod: .directStream,
            sourceContainer: "wav",
            sourceCodec: "pcm_s16le",
            expectedContentLength: totalLength,
            selectedQuality: .maximum
        )
        let decoder = try await AudioDecoderFactory.open(
            source: .httpStream(request, title: "Clean Premature EOF WAV"),
            transport: transport,
            outputRoute: "Test",
            recoveryPolicy: .fastForTests
        )
        let samples = try StreamingTestAudioBuilder.readAllFrames(from: decoder)
        #expect(samples.count == 88_200)
        #expect(transport.streamRequests.count == 2)
        #expect(decoder.deliveryReport.recoveryAttempts == 1)
    }

    @Test("Range stream immediately fails with invalidRangeResponse when server returns 200 OK to mid-file resume")
    func rangeStreamRejects200OnResume() async throws {
        let wavData = try StreamingTestAudioBuilder.makeWAVData(sampleRate: 44_100, channels: 2, frameCount: 88_200)
        let totalLength = Int64(wavData.count)
        let cutByte = 65_536
        let streamURL = URL(string: "https://media.example.test/Audio/trk-bad-range/stream?static=true")!

        let transport = ScriptedHTTPTransport(
            dataHandler: StreamingTestAudioBuilder.wavRangeResponse(wavData),
            streamHandler: { _, callIndex in
                if callIndex == 0 {
                    let resp = HTTPURLResponse(
                        url: streamURL, statusCode: 200, httpVersion: "HTTP/1.1",
                        headerFields: [
                            "Content-Type": "audio/wav",
                            "Accept-Ranges": "bytes",
                            "Content-Length": "\(totalLength)"
                        ]
                    )!
                    return HTTPResponseChunkStream(
                        response: resp,
                        chunks: StreamingTestAudioBuilder.chunkedStream(
                            data: wavData,
                            chunkSize: 16_384,
                            truncateAfterBytes: cutByte,
                            errorAfterTruncation: nil
                        )
                    )
                }
                // Broken proxy ignores Range header and replies 200 OK from byte 0.
                let resp = HTTPURLResponse(
                    url: streamURL, statusCode: 200, httpVersion: "HTTP/1.1",
                    headerFields: [
                        "Content-Type": "audio/wav",
                        "Content-Length": "\(totalLength)"
                    ]
                )!
                return HTTPResponseChunkStream(
                    response: resp,
                    chunks: StreamingTestAudioBuilder.chunkedStream(data: wavData, chunkSize: 16_384)
                )
            }
        )

        let request = AudioStreamRequest(
            url: streamURL,
            fileTypeHint: kAudioFileWAVEType,
            expectedDuration: 2.0,
            requestedMode: .directStream,
            negotiatedMethod: .directStream,
            sourceContainer: "wav",
            sourceCodec: "pcm_s16le",
            expectedContentLength: totalLength
        )
        do {
            let decoder = try await AudioDecoderFactory.open(
                source: .httpStream(request, title: "Bad Range Proxy"),
                transport: transport,
                outputRoute: "Test",
                recoveryPolicy: .fastForTests
            )
            _ = try StreamingTestAudioBuilder.readAllFrames(from: decoder)
            Issue.record("Expected invalidRangeResponse error")
        } catch let error as StreamingPlaybackError {
            #expect(error == .invalidRangeResponse(expectedOffset: Int64(cutByte), statusCode: 200))
            // Must NOT waste retries after non-retryable invalidRangeResponse.
            #expect(transport.streamRequests.count == 2)
        }
    }

    @Test("Truncated HTTP range stream stops after bounded maxAttempts without skipping to next track")
    func rangeStreamBoundedExhaustionDoesNotSkip() async throws {
        let wavData = try StreamingTestAudioBuilder.makeWAVData(sampleRate: 44_100, channels: 2, frameCount: 88_200)
        let totalLength = Int64(wavData.count)
        let cutByte = 65_536
        let streamURL = URL(string: "https://media.example.test/Audio/trk-exhaust/stream?static=true")!

        let serveProbe = StreamingTestAudioBuilder.wavRangeResponse(wavData)
        let transport = ScriptedHTTPTransport(
            dataHandler: { request, index in
                // Allow independent WAV metadata probes, but never let a fallback range
                // supply the missing audio while the sequential stream is disconnected.
                let range = try #require(StreamingTestAudioBuilder.parseRangeHeader(
                    request.value(forHTTPHeaderField: "Range")
                ))
                if range.contains(Int64(cutByte)) { throw URLError(.networkConnectionLost) }
                return try await serveProbe(request, index)
            },
            streamHandler: { _, callIndex in
                if callIndex == 0 {
                    let resp = HTTPURLResponse(
                        url: streamURL, statusCode: 200, httpVersion: "HTTP/1.1",
                        headerFields: [
                            "Content-Type": "audio/wav",
                            "Accept-Ranges": "bytes",
                            "Content-Length": "\(totalLength)"
                        ]
                    )!
                    return HTTPResponseChunkStream(
                        response: resp,
                        chunks: AsyncThrowingStream { stream in
                            stream.yield(wavData.prefix(cutByte))
                            stream.finish(throwing: URLError(.networkConnectionLost))
                        }
                    )
                }
                throw URLError(.networkConnectionLost)
            }
        )

        let policy = StreamRecoveryPolicy(maxAttempts: 2, initialDelaySeconds: 0.01, maxDelaySeconds: 0.02, backoffMultiplier: 2.0)
        let request = AudioStreamRequest(
            url: streamURL,
            fileTypeHint: kAudioFileWAVEType,
            expectedDuration: 2.0,
            requestedMode: .directStream,
            negotiatedMethod: .directStream,
            sourceContainer: "wav",
            sourceCodec: "pcm_s16le",
            expectedContentLength: totalLength
        )

        do {
            let decoder = try await AudioDecoderFactory.open(
                source: .httpStream(request, title: "Exhausted Range"),
                transport: transport,
                outputRoute: "Test",
                recoveryPolicy: policy
            )
            _ = try StreamingTestAudioBuilder.readAllFrames(from: decoder)
            Issue.record("Expected streamInterrupted after 2 bounded attempts")
        } catch let error as StreamingPlaybackError {
            if case let .streamInterrupted(attempts, _) = error {
                #expect(attempts == 2)
            } else {
                Issue.record("Unexpected error: \(error)")
            }
            // Initial stream + 2 bounded retry attempts = 3 total stream calls.
            #expect(transport.streamRequests.count == 3)
        }
    }

    // MARK: 6. Bounded Recovery of Truncated Transcodes (Error + Clean Premature EOF + No Unnecessary Restart)

    @Test("Truncated transcoded stream recovers at exact StartTimeTicks offset on both network error and clean premature EOF")
    func transcodeRecoversAtCorrectOffset() async throws {
        let sampleRate = 44_100.0
        let totalFrames = 110_250 // 2.5 seconds
        let part1Frames = 44_100  // 1.0 second
        let baseURL = URL(string: "https://media.example.test/jf/Audio/trk-xc/main.wav?AudioCodec=pcm_s16le")!

        let part1WAV = try StreamingTestAudioBuilder.makeWAVData(
            sampleRate: sampleRate, channels: 2, frameCount: part1Frames, startFrameOffset: 0
        )

        for injectCleanEOF in [false, true] {
            let receivedTicks = LockedCollector<Int64>()
            let events = LockedCollector<StreamRecoveryState>()

            let transport = ScriptedHTTPTransport(
                streamHandler: { req, callIndex in
                    let url = try #require(req.url)
                    let resp = HTTPURLResponse(
                        url: url,
                        statusCode: 200,
                        httpVersion: "HTTP/1.1",
                        headerFields: ["Content-Type": "audio/wav"] // Chunked: no Content-Length, no Accept-Ranges
                    )!

                    if callIndex == 0 {
                        // Drop after delivering 1.0s of audio (either cleanly or with URLError).
                        return HTTPResponseChunkStream(
                            response: resp,
                            chunks: StreamingTestAudioBuilder.chunkedStream(
                                data: part1WAV,
                                chunkSize: 16_384,
                                truncateAfterBytes: part1WAV.count,
                                errorAfterTruncation: injectCleanEOF ? nil : URLError(.networkConnectionLost)
                            )
                        )
                    }

                    // Extract StartTimeTicks and serve exact remaining audio from that offset.
                    let ticksStr = URLComponents(url: url, resolvingAgainstBaseURL: false)?
                        .queryItems?
                        .first(where: { $0.name.lowercased() == "starttimeticks" })?
                        .value
                    let ticks = Int64(ticksStr ?? "0") ?? 0
                    receivedTicks.append(ticks)
                    let resumeSeconds = Double(ticks) / 10_000_000.0
                    let startFrame = min(totalFrames, Int((resumeSeconds * sampleRate).rounded()))
                    let remainingFrames = max(0, totalFrames - startFrame)
                    let remainderWAV = try StreamingTestAudioBuilder.makeWAVData(
                        sampleRate: sampleRate,
                        channels: 2,
                        frameCount: remainingFrames,
                        startFrameOffset: startFrame
                    )
                    return HTTPResponseChunkStream(
                        response: resp,
                        chunks: StreamingTestAudioBuilder.chunkedStream(data: remainderWAV, chunkSize: 16_384)
                    )
                }
            )

            let request = AudioStreamRequest(
                url: baseURL,
                seekURLBuilder: { seconds in JellyfinClient.urlWithStartTimeTicks(base: baseURL, seconds: seconds) },
                fileTypeHint: kAudioFileWAVEType,
                expectedDuration: Double(totalFrames) / sampleRate,
                requestedMode: .transcoded,
                negotiatedMethod: .transcoded,
                sourceContainer: "asf",
                sourceCodec: "wmav2",
                negotiatedTranscodeContainer: "wav",
                negotiatedTranscodeCodec: "pcm",
                selectedQuality: .kbps256
            )

            let decoder = try await AudioDecoderFactory.open(
                source: .httpStream(request, title: "Transcode Recovery"),
                transport: transport,
                outputRoute: "Test",
                recoveryPolicy: .fastForTests,
                onRecoveryEvent: { events.append($0) }
            )
            let samples = try StreamingTestAudioBuilder.readAllFrames(from: decoder)

            #expect(transport.streamRequests.count == 2)
            #expect(receivedTicks.values.count == 1)
            let resumeSec = Double(receivedTicks.values[0]) / 10_000_000.0
            #expect(abs(resumeSec - 1.0) < 0.05, "Expected resume near 1.0s (cleanEOF=\(injectCleanEOF)), got \(resumeSec)s")
            #expect(abs(samples.count - totalFrames) <= 16)
            #expect(decoder.deliveryReport.recoveryAttempts == 1)
            #expect(events.values.contains(.recovered(attempts: 1)))
        }
    }

    @Test("Complete transcoded stream finishes cleanly with zero recovery requests or unnecessary restarts")
    func completeTranscodeDoesNotRestart() async throws {
        let wavData = try StreamingTestAudioBuilder.makeWAVData(sampleRate: 44_100, channels: 2, frameCount: 88_200)
        let baseURL = URL(string: "https://media.example.test/jf/Audio/trk-ok/main.wav?AudioCodec=pcm_s16le")!

        let transport = ScriptedHTTPTransport(
            streamHandler: { req, _ in
                let resp = HTTPURLResponse(
                    url: try #require(req.url),
                    statusCode: 200,
                    httpVersion: "HTTP/1.1",
                    headerFields: ["Content-Type": "audio/wav"]
                )!
                return HTTPResponseChunkStream(
                    response: resp,
                    chunks: StreamingTestAudioBuilder.chunkedStream(data: wavData, chunkSize: 16_384)
                )
            }
        )

        let request = AudioStreamRequest(
            url: baseURL,
            seekURLBuilder: { seconds in JellyfinClient.urlWithStartTimeTicks(base: baseURL, seconds: seconds) },
            fileTypeHint: kAudioFileWAVEType,
            expectedDuration: 2.0,
            requestedMode: .transcoded,
            negotiatedMethod: .transcoded,
            negotiatedTranscodeContainer: "wav",
            negotiatedTranscodeCodec: "pcm"
        )
        let decoder = try await AudioDecoderFactory.open(
            source: .httpStream(request, title: "Complete Transcode"),
            transport: transport,
            outputRoute: "Test",
            recoveryPolicy: .fastForTests
        )
        let samples = try StreamingTestAudioBuilder.readAllFrames(from: decoder)
        #expect(samples.count == 88_200)
        #expect(transport.streamRequests.count == 1)
        #expect(decoder.deliveryReport.recoveryAttempts == 0)
    }

    @Test("A clean empty reopen confirms an overstated duration only after an intact transcode",
          arguments: ["clean", "disconnect", "shortBody", "missingReopenBody", "unparseableReopen"])
    func transcodeEmptyReopen(outcome: String) async throws {
        let wav = try StreamingTestAudioBuilder.makeWAVData(frameCount: 44_100)
        let url = URL(string: "https://example.invalid/transcode.wav")!
        let transport = ScriptedHTTPTransport(streamHandler: { request, index in
            var headers = ["Content-Type": "audio/wav"]
            if index == 0 && outcome == "shortBody" {
                headers["Content-Length"] = String(wav.count + 1024)
            } else if index > 0 && outcome == "missingReopenBody" {
                headers["Content-Length"] = "1024"
            }
            let response = HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: headers)!
            let reopened = outcome == "unparseableReopen" ? Data([1, 2, 3]) : Data()
            return HTTPResponseChunkStream(
                response: response,
                chunks: StreamingTestAudioBuilder.chunkedStream(
                    data: index == 0 ? wav : reopened,
                    errorAfterTruncation: index == 0 && outcome == "disconnect" ? URLError(.networkConnectionLost) : nil
                )
            )
        })
        let request = AudioStreamRequest(
            url: url, seekURLBuilder: { JellyfinClient.urlWithStartTimeTicks(base: url, seconds: $0) },
            fileTypeHint: kAudioFileWAVEType, expectedDuration: 1.5,
            requestedMode: .transcoded, negotiatedMethod: .transcoded,
            negotiatedTranscodeContainer: "wav", negotiatedTranscodeCodec: "pcm"
        )
        let decoder = try await AudioDecoderFactory.open(
            source: .httpStream(request, title: "Empty reopen"), transport: transport, outputRoute: "Test",
            recoveryPolicy: StreamRecoveryPolicy(maxAttempts: 2, initialDelaySeconds: 0.01)
        )
        defer { decoder.cancel() }
        if outcome == "clean" {
            let samples = try StreamingTestAudioBuilder.readAllFrames(from: decoder)
            #expect(samples.count == 44_100)
            #expect(transport.streamRequests.count == 2)
        } else {
            #expect(throws: StreamingPlaybackError.self) {
                try StreamingTestAudioBuilder.readAllFrames(from: decoder)
            }
            #expect(transport.streamRequests.count == 3)
        }
    }

    @Test("Truncated transcode exhausts bounded retries without skipping and preserves non-zero resume position")
    func transcodeBoundedExhaustion() async throws {
        let part1WAV = try StreamingTestAudioBuilder.makeWAVData(sampleRate: 44_100, channels: 2, frameCount: 44_100)
        let baseURL = URL(string: "https://media.example.test/jf/Audio/trk-xc-fail/main.wav?AudioCodec=pcm_s16le")!

        let transport = ScriptedHTTPTransport(
            streamHandler: { req, callIndex in
                let url = try #require(req.url)
                if callIndex == 0 {
                    let resp = HTTPURLResponse(url: url, statusCode: 200, httpVersion: "HTTP/1.1", headerFields: ["Content-Type": "audio/wav"])!
                    return HTTPResponseChunkStream(
                        response: resp,
                        chunks: StreamingTestAudioBuilder.chunkedStream(data: part1WAV, chunkSize: 16_384)
                    )
                }
                let resp = HTTPURLResponse(url: url, statusCode: 503, httpVersion: "HTTP/1.1", headerFields: nil)!
                return HTTPResponseChunkStream(response: resp, chunks: AsyncThrowingStream { $0.finish() })
            }
        )

        let policy = StreamRecoveryPolicy(maxAttempts: 2, initialDelaySeconds: 0.01, maxDelaySeconds: 0.02, backoffMultiplier: 2.0)
        let request = AudioStreamRequest(
            url: baseURL,
            seekURLBuilder: { seconds in JellyfinClient.urlWithStartTimeTicks(base: baseURL, seconds: seconds) },
            fileTypeHint: kAudioFileWAVEType,
            expectedDuration: 3.0,
            requestedMode: .transcoded,
            negotiatedMethod: .transcoded,
            negotiatedTranscodeContainer: "wav",
            negotiatedTranscodeCodec: "pcm"
        )

        let decoder = try await AudioDecoderFactory.open(
            source: .httpStream(request, title: "Exhausted Transcode"),
            transport: transport,
            outputRoute: "Test",
            recoveryPolicy: policy
        )
        do {
            _ = try StreamingTestAudioBuilder.readAllFrames(from: decoder)
            Issue.record("Expected streamInterrupted")
        } catch let error as StreamingPlaybackError {
            if case let .streamInterrupted(attempts, _) = error {
                #expect(attempts == 2)
            } else {
                Issue.record("Expected streamInterrupted, got \(error)")
            }
            #expect(transport.streamRequests.count == 3)
            let mapped = PlaybackErrorMapper.map(error: error, resumePosition: Double(decoder.currentFrame) / 44_100.0)
            #expect(mapped.kind == .networkInterrupted)
            #expect(mapped.isRetryable == true)
            #expect(abs(mapped.resumePosition - 1.0) < 0.05)
        }
    }

    // MARK: 7. Multichannel Preservation & Downmix + Gapless Preservation Across Recovery

    @Test("Resampled tracks keep their final samples and hand off on the exact output frame",
          arguments: [(48_000, 44_100), (44_100, 48_000), (96_000, 44_100)])
    func resampledBoundary(rates: (Int, Int)) async throws {
        let (sourceRate, graphRate) = rates
        let dir = try StreamingTestAudioBuilder.makeTempDir("rate-change")
        defer { try? FileManager.default.removeItem(at: dir) }
        let first = dir.appendingPathComponent("first.wav")
        let second = dir.appendingPathComponent("second.wav")
        // A quarter second spans multiple decoder reads and ends on a tone peak.
        try StreamingTestAudioBuilder.makeWAVData(
            sampleRate: Double(sourceRate), frameCount: sourceRate / 4,
            channelFrequencies: [441, 441]
        ).write(to: first)
        try StreamingTestAudioBuilder.makeWAVData(
            sampleRate: Double(graphRate), frameCount: 4096, channelAmplitudes: [0, 0]
        ).write(to: second)

        let engine = AudioPlaybackEngine()
        try engine.enableOfflineRendering(sampleRate: Double(graphRate))
        try await engine.loadForOfflineRendering(
            trackID: "first", source: .localFile(url: first, title: "Tone"),
            nextTrackID: "second", nextSource: .localFile(url: second, title: "Silence")
        )
        var remaining = graphRate / 4 - 1
        while remaining > 0 {
            let count = min(remaining, 4096)
            let buffer = try engine.renderOffline(frames: AVAudioFrameCount(count))
            try #require(buffer.frameLength == count)
            remaining -= count
        }
        #expect(engine.currentSnapshot().trackID == "first")
        let last = try engine.renderOffline(frames: 1)
        try #require(last.frameLength == 1)
        let sample = try #require(last.floatChannelData)[0][0]
        #expect(sample > 0.15)
        #expect(engine.currentSnapshot().trackID == "second")
        let silence = try engine.renderOffline(frames: 128)
        #expect(StreamingTestAudioBuilder.rms(of: silence, channel: 0) < 0.0001)
    }

    @Test("Correlated surround peaks mix down without flattening the waveform",
          arguments: [(3, 2), (4, 2), (5, 2), (6, 2), (7, 2), (8, 2), (8, 6)])
    func downmixHeadroom(layout: (Int, Int)) async throws {
        let (channels, outputChannels) = layout
        let dir = try StreamingTestAudioBuilder.makeTempDir("downmix")
        defer { try? FileManager.default.removeItem(at: dir) }
        let url = dir.appendingPathComponent("surround.wav")
        try StreamingTestAudioBuilder.makeWAVData(
            sampleRate: 48_000, channels: channels, frameCount: 4096,
            channelFrequencies: Array(repeating: 1000, count: channels),
            channelAmplitudes: Array(repeating: 0.95, count: channels)
        ).write(to: url)
        let engine = AudioPlaybackEngine()
        try engine.enableOfflineRendering(sampleRate: 48_000, channels: AVAudioChannelCount(outputChannels))
        try await engine.loadForOfflineRendering(trackID: "surround", source: .localFile(url: url, title: "Peak"))
        let buffer = try engine.renderOffline(frames: 4096)
        try #require(buffer.frameLength == 4096)
        let data = try #require(buffer.floatChannelData)
        for channel in 0..<outputChannels {
            var maxError = 0.0
            for frame in 0..<4096 {
                let reference = 0.95 * sin(2 * Double.pi * Double(frame) / 48)
                maxError = max(maxError, abs(Double(data[channel][frame]) - reference))
            }
            #expect(maxError < 0.001)
        }
    }

    @Test("Center and rear center stay centered in stereo", arguments: [(3, 2), (5, 2), (7, 6)])
    func stereoDownmixCenter(layout: (Int, Int)) async throws {
        let (channels, center) = layout
        let dir = try StreamingTestAudioBuilder.makeTempDir("center")
        defer { try? FileManager.default.removeItem(at: dir) }
        let url = dir.appendingPathComponent("center.wav")
        var amplitudes = [Float](repeating: 0, count: channels)
        amplitudes[center] = 0.5
        try StreamingTestAudioBuilder.makeWAVData(
            channels: channels, frameCount: 4096, channelAmplitudes: amplitudes
        ).write(to: url)
        let engine = AudioPlaybackEngine()
        try engine.enableOfflineRendering()
        try await engine.loadForOfflineRendering(trackID: "center", source: .localFile(url: url, title: "Center"))
        let buffer = try engine.renderOffline(frames: 4096)
        let left = StreamingTestAudioBuilder.rms(of: buffer, channel: 0)
        let right = StreamingTestAudioBuilder.rms(of: buffer, channel: 1)
        #expect(left > 0.04)
        #expect(abs(left - right) < 0.0001)
    }

    @Test("AudioPlaybackEngine preserves 6 channels on multichannel graph and folds 5.1 surround channels on stereo graph")
    func multichannelOfflineRendering() async throws {
        // Put audio ONLY on Center (ch2), Ls (ch4), and Rs (ch5); L/R (ch0/ch1) are silent.
        let wav51 = try StreamingTestAudioBuilder.makeWAVData(
            sampleRate: 48_000,
            channels: 6,
            frameCount: 24_000,
            channelFrequencies: [0, 0, 500, 0, 700, 900],
            channelAmplitudes: [0, 0, 0.4, 0, 0.4, 0.4]
        )
        let dir = try StreamingTestAudioBuilder.makeTempDir("multi51")
        defer { try? FileManager.default.removeItem(at: dir) }
        let fileURL = dir.appendingPathComponent("surround51.wav")
        try wav51.write(to: fileURL)

        // 1. Stereo graph: ITU 5.1 downmix folds C/Ls/Rs into L and R.
        let stereoEngine = AudioPlaybackEngine()
        try stereoEngine.enableOfflineRendering(sampleRate: 48_000, channels: 2, maxFramesPerSlice: 8192)
        try await stereoEngine.loadForOfflineRendering(
            trackID: "multi-stereo",
            source: .localFile(url: fileURL, title: "5.1 Stereo Fold")
        )
        let stereoOut = try stereoEngine.renderOffline(frames: 8192)
        #expect(stereoOut.format.channelCount == 2)
        #expect(StreamingTestAudioBuilder.rms(of: stereoOut, channel: 0) > 0.05)
        #expect(StreamingTestAudioBuilder.rms(of: stereoOut, channel: 1) > 0.05)

        // 2. 6-channel multichannel graph: preserves discrete channels (L/R stay silent, C/Ls/Rs carry signal).
        let multiEngine = AudioPlaybackEngine()
        try multiEngine.enableOfflineRendering(sampleRate: 48_000, channels: 6, maxFramesPerSlice: 8192)
        try await multiEngine.loadForOfflineRendering(
            trackID: "multi-6ch",
            source: .localFile(url: fileURL, title: "5.1 Native")
        )
        let multiOut = try multiEngine.renderOffline(frames: 8192)
        #expect(multiOut.format.channelCount == 6)
        #expect(StreamingTestAudioBuilder.rms(of: multiOut, channel: 0) < 0.001)
        #expect(StreamingTestAudioBuilder.rms(of: multiOut, channel: 1) < 0.001)
        #expect(StreamingTestAudioBuilder.rms(of: multiOut, channel: 2) > 0.1)
        #expect(StreamingTestAudioBuilder.rms(of: multiOut, channel: 4) > 0.1)
        #expect(StreamingTestAudioBuilder.rms(of: multiOut, channel: 5) > 0.1)
    }

    @Test("Surround preamp changes apply to queued PCM within the player volume range", arguments: [6, 8])
    func multichannelLivePreamp(channels: Int) async throws {
        let dir = try StreamingTestAudioBuilder.makeTempDir("surround-preamp")
        defer { try? FileManager.default.removeItem(at: dir) }
        let url = dir.appendingPathComponent("surround.wav")
        let amplitudes = (0..<channels).map { 0.9 - Float($0) * 0.1 }
        try StreamingTestAudioBuilder.makeWAVData(
            sampleRate: 48_000, channels: channels, frameCount: 40_000,
            channelFrequencies: Array(repeating: 1000, count: channels),
            channelAmplitudes: amplitudes
        ).write(to: url)

        let engine = AudioPlaybackEngine()
        try engine.enableOfflineRendering(sampleRate: 48_000, channels: AVAudioChannelCount(channels))
        try await engine.loadForOfflineRendering(
            trackID: "surround", source: .localFile(url: url, title: "Surround")
        )

        for gainDB in [0.0, 12.0, -12.0, 0.0] {
            engine.setGainDB(gainDB)
            #expect((0...1).contains(engine.playerVolume))
            // Let the mixer's volume ramp settle before measuring whole sine cycles.
            _ = try engine.renderOffline(frames: 4080)
            _ = try engine.renderOffline(frames: 4080)
            let output = try engine.renderOffline(frames: 1440)
            try #require(output.frameLength == 1440)
            for (channel, amplitude) in amplitudes.enumerated() {
                let expectedRMS = Double(amplitude) * pow(10, gainDB / 20) / sqrt(2)
                let rms = StreamingTestAudioBuilder.rms(of: output, channel: channel)
                #expect(abs(rms - expectedRMS) < 0.001, "Channel \(channel) at \(gainDB) dB")
            }
        }
    }

    @Test("Gapless Track 1 -> Track 2 over HTTP range stream survives mid-stream Track 1 recovery with zero gap")
    func gaplessPreservedAcrossMidStreamRecovery() async throws {
        let sampleRate = 44_100.0
        let splitFrame = 44_100
        let totalFrames = splitFrame * 2

        let track1FLAC = try StreamingTestAudioBuilder.makeFLACData(sampleRate: sampleRate, channels: 2, frameCount: splitFrame, startFrameOffset: 0)
        let track2FLAC = try StreamingTestAudioBuilder.makeFLACData(sampleRate: sampleRate, channels: 2, frameCount: splitFrame, startFrameOffset: splitFrame)
        let cutByte = track1FLAC.count / 2

        let url1 = URL(string: "https://media.example.test/Audio/gapless-1/stream?static=true")!
        let url2 = URL(string: "https://media.example.test/Audio/gapless-2/stream?static=true")!
        let track1Calls = LockedCollector<Int>()

        let transport = ScriptedHTTPTransport(
            dataHandler: { req, _ in
                let url = try #require(req.url)
                let bytes = url.path.contains("gapless-1") ? track1FLAC : track2FLAC
                let total = Int64(bytes.count)
                let range = StreamingTestAudioBuilder.parseRangeHeader(req.value(forHTTPHeaderField: "Range")) ?? 0...(total - 1)
                let slice = bytes.subdata(in: Int(range.lowerBound)..<Int(range.upperBound + 1))
                let resp = HTTPURLResponse(
                    url: url, statusCode: 206, httpVersion: "HTTP/1.1",
                    headerFields: [
                        "Content-Type": "audio/flac",
                        "Accept-Ranges": "bytes",
                        "Content-Range": "bytes \(range.lowerBound)-\(range.upperBound)/\(total)"
                    ]
                )!
                return (slice, resp)
            },
            streamHandler: { req, _ in
                let url = try #require(req.url)
                if url.path.contains("gapless-1") {
                    let callNum = track1Calls.values.count
                    track1Calls.append(callNum)
                    let total = Int64(track1FLAC.count)
                    if callNum == 0 {
                        // Clean premature EOF halfway through Track 1!
                        let resp = HTTPURLResponse(
                            url: url, statusCode: 200, httpVersion: "HTTP/1.1",
                            headerFields: [
                                "Content-Type": "audio/flac",
                                "Accept-Ranges": "bytes",
                                "Content-Length": "\(total)"
                            ]
                        )!
                        return HTTPResponseChunkStream(
                            response: resp,
                            chunks: StreamingTestAudioBuilder.chunkedStream(
                                data: track1FLAC, chunkSize: 16_384, truncateAfterBytes: cutByte, errorAfterTruncation: nil
                            )
                        )
                    }
                    let range = try #require(StreamingTestAudioBuilder.parseRangeHeader(req.value(forHTTPHeaderField: "Range")))
                    let slice = track1FLAC.subdata(in: Int(range.lowerBound)..<Int(range.upperBound + 1))
                    let resp = HTTPURLResponse(
                        url: url, statusCode: 206, httpVersion: "HTTP/1.1",
                        headerFields: [
                            "Content-Type": "audio/flac",
                            "Accept-Ranges": "bytes",
                            "Content-Range": "bytes \(range.lowerBound)-\(range.upperBound)/\(total)"
                        ]
                    )!
                    return HTTPResponseChunkStream(
                        response: resp,
                        chunks: StreamingTestAudioBuilder.chunkedStream(data: slice, chunkSize: 16_384)
                    )
                } else {
                    let total = Int64(track2FLAC.count)
                    let resp = HTTPURLResponse(
                        url: url, statusCode: 200, httpVersion: "HTTP/1.1",
                        headerFields: [
                            "Content-Type": "audio/flac",
                            "Accept-Ranges": "bytes",
                            "Content-Length": "\(total)"
                        ]
                    )!
                    return HTTPResponseChunkStream(
                        response: resp,
                        chunks: StreamingTestAudioBuilder.chunkedStream(data: track2FLAC, chunkSize: 16_384)
                    )
                }
            }
        )

        let req1 = AudioStreamRequest(
            url: url1, fileTypeHint: kAudioFileFLACType, expectedDuration: 1.0,
            requestedMode: .directStream, negotiatedMethod: .directStream,
            sourceContainer: "flac", sourceCodec: "flac", expectedContentLength: Int64(track1FLAC.count)
        )
        let req2 = AudioStreamRequest(
            url: url2, fileTypeHint: kAudioFileFLACType, expectedDuration: 1.0,
            requestedMode: .directStream, negotiatedMethod: .directStream,
            sourceContainer: "flac", sourceCodec: "flac", expectedContentLength: Int64(track2FLAC.count)
        )

        let engine = AudioPlaybackEngine(transport: transport, recoveryPolicy: .fastForTests)
        try engine.enableOfflineRendering(sampleRate: sampleRate, channels: 2)
        try await engine.loadForOfflineRendering(
            trackID: "gapless-1",
            source: .httpStream(req1, title: "Part 1"),
            nextTrackID: "gapless-2",
            nextSource: .httpStream(req2, title: "Part 2")
        )

        var renderedLeft: [Float] = []
        var renderedRight: [Float] = []
        renderedLeft.reserveCapacity(totalFrames)
        renderedRight.reserveCapacity(totalFrames)

        while renderedLeft.count < totalFrames {
            let need = AVAudioFrameCount(min(4096, totalFrames - renderedLeft.count))
            let buf = try engine.renderOffline(frames: need)
            let ch = try #require(buf.floatChannelData)
            for i in 0..<Int(buf.frameLength) {
                renderedLeft.append(ch[0][i])
                renderedRight.append(ch[1][i])
            }
        }

        let reference = DeterministicAudioSignal().renderBuffer(
            startFrame: 0, frameCount: totalFrames, sampleRate: sampleRate, channels: 2
        )
        let analysis = GaplessBoundaryAnalyzer.analyze(
            label: "gapless-http-range-recovery",
            scope: .offlineReferenceHarness,
            reference: reference,
            rendered: RenderedPCMBuffer(sampleRate: sampleRate, channelData: [renderedLeft, renderedRight]),
            boundaryFrames: [Int64(splitFrame)],
            equalizer: .flat,
            config: .strictLossless
        )
        let first = try #require(analysis.first)
        #expect(track1Calls.values.count == 2)
        #expect(first.passed == true, "Expected zero-gap boundary after recovery: \(first.notes)")
        #expect(first.detectedLagFrames == 0)
        #expect(first.anomaly == .none)
    }

    // MARK: 8. Error Mapping & Sanitization

    @Test("PlaybackErrorMapper maps HTTP/network/denial errors cleanly and strips sensitive URLs and tokens")
    func errorMappingAndSanitization() {
        let http401 = PlaybackErrorMapper.map(error: AudioPlaybackError.httpStatus(401), resumePosition: 14.2)
        #expect(http401.kind == .httpError)
        #expect(http401.httpStatusCode == 401)
        #expect(http401.isRetryable == false)
        #expect(http401.resumePosition == 14.2)
        #expect(http401.requiresAccountAttention)
        #expect(PlaybackErrorMapper.map(error: JellyfinClientError.invalidCredentials).requiresAccountAttention)
        #expect(PlaybackErrorMapper.map(error: JellyfinClientError.sessionExpired).requiresAccountAttention)
        #expect(PlaybackErrorMapper.map(error: AudioPlaybackError.httpStatus(403)).requiresAccountAttention)
        #expect(!PlaybackErrorMapper.map(error: AudioPlaybackError.httpStatus(404)).requiresAccountAttention)

        let http503 = PlaybackErrorMapper.map(error: AudioPlaybackError.httpStatus(503), resumePosition: 22.0)
        #expect(http503.kind == .httpError)
        #expect(http503.httpStatusCode == 503)
        #expect(http503.isRetryable == true)

        let leakyError = NSError(
            domain: "TestDomain",
            code: 99,
            userInfo: [NSLocalizedDescriptionKey: "Failed GET https://private.home.ts.net:8096/Audio/1/stream?api_key=SUPERSECRET"]
        )
        let mappedLeaky = PlaybackErrorMapper.map(error: leakyError)
        #expect(!mappedLeaky.message.contains("private.home.ts.net"))
        #expect(!mappedLeaky.message.contains("SUPERSECRET"))
        #expect(!mappedLeaky.message.contains("https://"))

        let certErr = PlaybackErrorMapper.map(error: URLError(.serverCertificateUntrusted))
        #expect(certErr.kind == .networkInterrupted)
        #expect(certErr.isRetryable == false)
    }

    @Test("Truncated 206 non-sequential range fetch on seek retries boundedly and recovers without offset corruption")
    func seekRecoversFromTruncated206RangeFetch() async throws {
        let wavData = try StreamingTestAudioBuilder.makeWAVData(sampleRate: 44_100, channels: 2, frameCount: 441_000) // Keep the seek well before the final four blocks.
        let totalLength = Int64(wavData.count)
        let streamURL = URL(string: "https://media.example.test/Audio/trk-seek-206/stream?static=true")!
        let rangeResponse = StreamingTestAudioBuilder.wavRangeResponse(wavData)
        let blockRequests = LockedCollector<Int>()
        let transport = ScriptedHTTPTransport(
            streamHandler: { req, callIndex in
                if callIndex == 0 {
                    let resp = HTTPURLResponse(
                        url: streamURL, statusCode: 200, httpVersion: "HTTP/1.1",
                        headerFields: [
                            "Content-Type": "audio/wav",
                            "Accept-Ranges": "bytes",
                            "Content-Length": "\(totalLength)"
                        ]
                    )!
                    // Only send the first 64 KB sequentially, then keep stream stalled/ended cleanly or throttle
                    // so seeking to 4.0s triggers an explicit non-sequential range fetch.
                    return HTTPResponseChunkStream(
                        response: resp,
                        chunks: AsyncThrowingStream { continuation in
                            continuation.yield(wavData.prefix(65_536))
                            // Leave stream open without closing so sequential reader stays at 64 KB.
                        }
                    )
                }
                let range = try #require(StreamingTestAudioBuilder.parseRangeHeader(req.value(forHTTPHeaderField: "Range")))
                let (slice, response) = try await rangeResponse(req, callIndex)
                // Keep speculative read-ahead stalled so only a bounded block request can recover.
                if range.upperBound == totalLength - 1 && range.lowerBound < totalLength / 2 {
                    return HTTPResponseChunkStream(response: response, chunks: AsyncThrowingStream { _ in })
                }
                blockRequests.append(callIndex)
                let bytes = blockRequests.values.count == 1 ? slice.prefix(slice.count / 2) : slice
                return HTTPResponseChunkStream(response: response, chunks: StreamingTestAudioBuilder.chunkedStream(data: bytes))
            }
        )

        let request = AudioStreamRequest(
            url: streamURL,
            fileTypeHint: kAudioFileWAVEType,
            expectedDuration: 10.0,
            requestedMode: .directStream,
            negotiatedMethod: .directStream,
            sourceContainer: "wav",
            sourceCodec: "pcm_s16le",
            expectedContentLength: totalLength
        )
        let decoder = try await AudioDecoderFactory.open(
            source: .httpStream(request, title: "Seek Truncated 206"),
            transport: transport,
            outputRoute: "Test",
            recoveryPolicy: .fastForTests
        )
        defer { decoder.cancel() }

        // Seek to 4.0s (well past the initial 64 KB sequential chunk) to force a non-sequential range fetch.
        try decoder.seek(toFrame: 176_400)
        let buf = try #require(try decoder.readNextBuffer(frameCapacity: 4096))
        #expect(buf.frameLength == 4096)
        #expect(blockRequests.values.count >= 2)
        #expect(decoder.deliveryReport.recoveryAttempts >= 1)
    }

    @Test("AudioPlaybackEngine emits recoveryState and structured PlaybackFailureInfo without skipping on retry exhaustion",
          .timeLimit(.minutes(1)))
    func engineRecoveryEventsAndNonSkippingFailure() async throws {
        let streamURL = URL(string: "https://media.example.test/Audio/trk-engine-fail/stream?static=true")!
        let transport = ScriptedHTTPTransport(
            streamHandler: { _, _ in
                throw URLError(.networkConnectionLost)
            }
        )
        let policy = StreamRecoveryPolicy(maxAttempts: 2, initialDelaySeconds: 0.01, maxDelaySeconds: 0.02, backoffMultiplier: 2.0)
        let engine = AudioPlaybackEngine(transport: transport, recoveryPolicy: policy)
        let eventStream = engine.events()

        let req = AudioStreamRequest(
            url: streamURL,
            fileTypeHint: kAudioFileFLACType,
            expectedDuration: 120.0,
            requestedMode: .directStream,
            negotiatedMethod: .directStream,
            sourceContainer: "flac",
            sourceCodec: "flac"
        )
        let nextReq = req.withURL(URL(string: "https://media.example.test/Audio/trk-next/stream?static=true")!)
        engine.setNextTrack(id: "next-track", source: .httpStream(nextReq, title: "Next Track"))

        defer { engine.stop() }
        engine.loadAndPlay(trackID: "failing-track", source: .httpStream(req, title: "Failing Track"), startPosition: 18.5, autoplay: true)

        // The stream was subscribed before loading. Wait for the terminal event
        // without polling another task that may be delayed by offline rendering.
        var snapshots: [PlaybackEngineSnapshot] = []
        events: for await event in eventStream {
            switch event {
            case let .snapshot(snapshot):
                snapshots.append(snapshot)
                if snapshot.state == .failed { break events }
            case let .trackTransitioned(_, toID, _):
                Issue.record("Unexpected transition to \(toID)")
            case let .trackFinished(id):
                Issue.record("Unexpected completion of \(id)")
            case .playbackFailed:
                break
            }
        }
        #expect(transport.streamRequests.count == 3) // 1 initial + 2 bounded retries
        #expect(snapshots.contains(where: { $0.recoveryState == .recovering(attempt: 1, maxAttempts: 2, resumePosition: 18.5) }))
        #expect(snapshots.contains(where: { $0.recoveryState == .recovering(attempt: 2, maxAttempts: 2, resumePosition: 18.5) }))
        let failedSnap = try #require(snapshots.last(where: { $0.state == .failed }))
        #expect(failedSnap.trackID == "failing-track")
        #expect(failedSnap.recoveryState == nil)
        let failure = try #require(failedSnap.failure)
        #expect(failure.kind == .networkInterrupted)
        #expect(failure.isRetryable == true)
        #expect(abs(failure.resumePosition - 18.5) < 0.01)
        #expect(!failure.message.contains("media.example.test"))
    }
}
