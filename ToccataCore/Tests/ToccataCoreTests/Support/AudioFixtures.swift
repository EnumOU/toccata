import Foundation

/// Errors thrown while materializing or inspecting deterministic audio fixtures.
public enum AudioFixtureError: Error, Equatable, Sendable {
    case unknownFixture(String)
    case invalidFrameRange(fixtureID: String, requested: Range<Int64>, validFrameCount: Int64)
    case invalidChannel(fixtureID: String, channel: Int, channelCount: Int)
    case ioFailure(String)
}

/// Metadata describing a deterministic, playable synthetic PCM WAV fixture.
public struct AudioFixture: Identifiable, Hashable, Sendable {
    /// Logical channel configuration encoded in the WAV header.
    public enum ChannelLayout: String, Hashable, Sendable {
        case mono
        case stereo
        case surround51

        /// Number of interleaved audio channels for this layout.
        public var channelCount: Int {
            switch self {
            case .mono: 1
            case .stereo: 2
            case .surround51: 6
            }
        }

        /// Human-readable channel order matching the interleaved PCM frame layout.
        public var channelNames: [String] {
            switch self {
            case .mono:
                ["M"]
            case .stereo:
                ["FL", "FR"]
            case .surround51:
                ["FL", "FR", "FC", "LFE", "BL", "BR"]
            }
        }

        /// `dwChannelMask` written when `WAVE_FORMAT_EXTENSIBLE` is used, or `nil` for standard PCM.
        public var waveChannelMask: UInt32? {
            switch self {
            case .mono, .stereo:
                nil
            case .surround51:
                // FL (0x01) | FR (0x02) | FC (0x04) | LFE (0x08) | BL (0x10) | BR (0x20)
                0x0000_003F
            }
        }

        /// WAV header byte length preceding the `data` payload.
        public var wavHeaderByteCount: Int64 {
            waveChannelMask == nil ? 44 : 68
        }
    }

    /// A deterministic audible beacon placed at a known seek offset inside a long-form fixture.
    public struct SeekMarker: Hashable, Sendable {
        public let index: Int
        public let label: String
        public let startFrame: Int64
        public let frameCount: Int64
        public let startSeconds: Double
        public let durationSeconds: Double
        public let frequencyHz: Double

        public var frameRange: Range<Int64> {
            startFrame ..< (startFrame + frameCount)
        }
    }

    public let id: String
    public let title: String
    public let sampleRate: Double
    public let channels: Int
    public let frameCount: Int64
    public let duration: Double
    public let bitDepth: Int
    public let channelLayout: ChannelLayout
    public let continuousSourceFrameOffset: Int64?
    public let seekMarkers: [SeekMarker]
    public let isSparse: Bool
    public let summary: String

    /// Deterministic filename used when materializing into a directory.
    public var fileName: String { "\(id).wav" }

    /// Exact logical WAV file size in bytes (`header + frameCount * channels * (bitDepth / 8)`).
    public var expectedByteCount: Int64 {
        let bytesPerSample = Int64(bitDepth / 8)
        let dataBytes = frameCount * Int64(channels) * bytesPerSample
        return channelLayout.wavHeaderByteCount + dataBytes
    }

    public init(
        id: String,
        title: String,
        sampleRate: Double,
        channels: Int,
        frameCount: Int64,
        duration: Double,
        bitDepth: Int = 16,
        channelLayout: ChannelLayout,
        continuousSourceFrameOffset: Int64? = nil,
        seekMarkers: [SeekMarker] = [],
        isSparse: Bool = false,
        summary: String = ""
    ) {
        self.id = id
        self.title = title
        self.sampleRate = sampleRate
        self.channels = channels
        self.frameCount = frameCount
        self.duration = duration
        self.bitDepth = bitDepth
        self.channelLayout = channelLayout
        self.continuousSourceFrameOffset = continuousSourceFrameOffset
        self.seekMarkers = seekMarkers
        self.isSparse = isSparse
        self.summary = summary
    }
}

/// Deterministic, playable synthetic audio fixtures shared across iPhone, iPad and Mac.
///
/// Files are generated on demand as signed 16-bit PCM WAVs inside an app-owned cache or
/// temporary directory rather than checked into source control.
public enum AudioFixtures {
    /// Exact splice point between two consecutive tracks cut from ``continuousOriginal``.
    public struct ContinuousBoundary: Hashable, Sendable {
        public let precedingTrackID: String
        public let followingTrackID: String
        public let frameOffset: Int64
        public let timeSeconds: Double
        public let sampleRate: Double
        public let channels: Int
    }

    /// Exact frame index inside ``continuousOriginal`` where track 1 ends and track 2 begins.
    ///
    /// Chosen intentionally as a non-power-of-two, non-1024-aligned frame count (`165,375`) that
    /// equals `3.75` seconds exactly at `44,100 Hz`, exercising partial audio-buffer boundaries.
    public static let continuousSplitFrame: Int64 = 165_375

    /// Total frames in the unsplit continuous recording (`8.0` seconds at `44,100 Hz`).
    public static let continuousTotalFrames: Int64 = 352_800

    /// Deterministic seek markers embedded in ``longFormTrack`` every 5 minutes plus a closing cue.
    public static let longFormSeekMarkers: [AudioFixture.SeekMarker] = {
        let sampleRate = 8_000.0
        let markerDurationSeconds = 4.0
        let markerFrames = Int64(markerDurationSeconds * sampleRate)
        let startSecondsList: [Int] = [
            0, 300, 600, 900, 1200, 1500, 1800, 2100, 2400, 2700, 3000, 3300, 3600, 3656
        ]
        return startSecondsList.enumerated().map { index, seconds in
            let minutes = seconds / 60
            let remainder = seconds % 60
            let label = String(format: "%02d:%02d", minutes, remainder)
            let frequency = 220.0 + Double(index) * 85.0
            return AudioFixture.SeekMarker(
                index: index,
                label: label,
                startFrame: Int64(seconds) * Int64(sampleRate),
                frameCount: markerFrames,
                startSeconds: Double(seconds),
                durationSeconds: markerDurationSeconds,
                frequencyHz: frequency
            )
        }
    }()

    /// Unsplit continuous stereo reference recording (`8.0 s`, `44,100 Hz`, `352,800` frames).
    ///
    /// Materialize this fixture or query ``referenceSamples(for:frameRange:)`` to compare
    /// gapless rendered playback (including with EQ enabled) against the continuous original.
    public static let continuousOriginal = AudioFixture(
        id: "continuous-original",
        title: "Continuous Suite — Original",
        sampleRate: 44_100,
        channels: 2,
        frameCount: continuousTotalFrames,
        duration: Double(continuousTotalFrames) / 44_100.0,
        bitDepth: 16,
        channelLayout: .stereo,
        continuousSourceFrameOffset: 0,
        summary: "Unsplit 8.0 s stereo continuous reference for gapless and EQ boundary comparison."
    )

    /// First consecutive slice of ``continuousOriginal`` (`0.00 s ..< 3.75 s`).
    public static let continuousPart1 = AudioFixture(
        id: "continuous-part-1",
        title: "Continuous Suite — Part 1",
        sampleRate: 44_100,
        channels: 2,
        frameCount: continuousSplitFrame,
        duration: Double(continuousSplitFrame) / 44_100.0,
        bitDepth: 16,
        channelLayout: .stereo,
        continuousSourceFrameOffset: 0,
        summary: "First consecutive slice of the continuous recording (frames 0..<165,375)."
    )

    /// Second consecutive slice of ``continuousOriginal`` (`3.75 s ..< 8.00 s`).
    public static let continuousPart2 = AudioFixture(
        id: "continuous-part-2",
        title: "Continuous Suite — Part 2",
        sampleRate: 44_100,
        channels: 2,
        frameCount: continuousTotalFrames - continuousSplitFrame,
        duration: Double(continuousTotalFrames - continuousSplitFrame) / 44_100.0,
        bitDepth: 16,
        channelLayout: .stereo,
        continuousSourceFrameOffset: continuousSplitFrame,
        summary: "Second consecutive slice of the continuous recording (frames 165,375..<352,800)."
    )

    /// Standard 48 kHz stereo fixture (`4.0 s`).
    public static let studio48kHz = AudioFixture(
        id: "rate-48khz-stereo",
        title: "Studio Reference 48 kHz",
        sampleRate: 48_000,
        channels: 2,
        frameCount: 192_000,
        duration: 4.0,
        bitDepth: 16,
        channelLayout: .stereo,
        summary: "48 kHz stereo chord fixture for sample-rate switching verification."
    )

    /// High-resolution 96 kHz stereo fixture (`3.0 s`) with ultrasonic-band carriers (24 kHz / 28 kHz).
    public static let hiRes96kHz = AudioFixture(
        id: "rate-96khz-hires",
        title: "High-Resolution 96 kHz",
        sampleRate: 96_000,
        channels: 2,
        frameCount: 288_000,
        duration: 3.0,
        bitDepth: 16,
        channelLayout: .stereo,
        summary: "96 kHz stereo fixture including 24 kHz / 28 kHz high-band carriers."
    )

    /// 6-channel 5.1 surround fixture (`4.5 s`, `48 kHz`, `WAVE_FORMAT_EXTENSIBLE`, mask `0x003F`).
    public static let surround51 = AudioFixture(
        id: "surround-5-1-48khz",
        title: "Surround Soundcheck 5.1",
        sampleRate: 48_000,
        channels: 6,
        frameCount: 216_000,
        duration: 4.5,
        bitDepth: 16,
        channelLayout: .surround51,
        summary: "5.1 surround fixture with 0.5 s per-channel solo windows followed by a 1.5 s ensemble."
    )

    /// Track longer than 1 hour (`61:00` / `3,660 s`, `8,000 Hz` mono, sparse PCM WAV).
    public static let longFormTrack = AudioFixture(
        id: "long-form-61m",
        title: "Long-Form Endurance (61 min)",
        sampleRate: 8_000,
        channels: 1,
        frameCount: 29_280_000,
        duration: 3_660.0,
        bitDepth: 16,
        channelLayout: .mono,
        seekMarkers: longFormSeekMarkers,
        isSparse: true,
        summary: "61-minute sparse 8 kHz mono PCM WAV with 14 unique deterministic seek markers."
    )

    /// Ordered playback catalog of all playable test tracks.
    ///
    /// The first two entries (``continuousPart1`` and ``continuousPart2``) are consecutive
    /// slices of ``continuousOriginal`` split at ``continuousSplitFrame``.
    public static let tracks: [AudioFixture] = [
        continuousPart1,
        continuousPart2,
        studio48kHz,
        hiRes96kHz,
        surround51,
        longFormTrack
    ]

    /// Known boundaries between consecutive tracks cut from ``continuousOriginal``.
    public static let continuousBoundaries: [ContinuousBoundary] = [
        ContinuousBoundary(
            precedingTrackID: continuousPart1.id,
            followingTrackID: continuousPart2.id,
            frameOffset: continuousSplitFrame,
            timeSeconds: Double(continuousSplitFrame) / continuousOriginal.sampleRate,
            sampleRate: continuousOriginal.sampleRate,
            channels: continuousOriginal.channels
        )
    ]

    /// Looks up any known fixture by ID, including ``tracks`` and ``continuousOriginal``.
    public static func fixture(id: String) -> AudioFixture? {
        if id == continuousOriginal.id {
            return continuousOriginal
        }
        return tracks.first { $0.id == id }
    }

    /// Default app-owned cache directory for materialized fixture WAV files.
    public static func defaultCacheDirectory() -> URL {
        let base = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first
            ?? FileManager.default.temporaryDirectory
        return base
            .appendingPathComponent("ToccataAudioFixtures", isDirectory: true)
            .appendingPathComponent("v1", isDirectory: true)
    }

    /// Deterministically creates (or reuses if already valid) the PCM WAV file for `fixture`
    /// inside `directory` and returns its file URL.
    ///
    /// Materialization uses chunked writes and an atomic rename so concurrent callers never
    /// observe a partially written file. The 61-minute track is written sparsely on APFS.
    public static func materialize(_ fixture: AudioFixture, in directory: URL) throws -> URL {
        guard let spec = AudioFixtureSynthesis.spec(for: fixture) else {
            throw AudioFixtureError.unknownFixture(fixture.id)
        }
        return try AudioFixtureSynthesis.materialize(fixture, spec: spec, in: directory)
    }

    /// Materializes every track in ``tracks`` inside `directory`, keyed by `fixture.id`.
    public static func materializeAll(in directory: URL) throws -> [String: URL] {
        var urls: [String: URL] = [:]
        urls.reserveCapacity(tracks.count)
        for fixture in tracks {
            urls[fixture.id] = try materialize(fixture, in: directory)
        }
        return urls
    }

    /// Returns the exact interleaved signed 16-bit PCM samples written for `fixture` in `frameRange`.
    public static func referencePCM16Samples(
        for fixture: AudioFixture,
        frameRange: Range<Int64>
    ) throws -> [Int16] {
        guard let spec = AudioFixtureSynthesis.spec(for: fixture) else {
            throw AudioFixtureError.unknownFixture(fixture.id)
        }
        guard frameRange.lowerBound >= 0, frameRange.upperBound <= fixture.frameCount else {
            throw AudioFixtureError.invalidFrameRange(
                fixtureID: fixture.id,
                requested: frameRange,
                validFrameCount: fixture.frameCount
            )
        }
        return AudioFixtureSynthesis.synthesizeInterleavedPCM16(spec: spec, frameRange: frameRange)
    }

    /// Returns the deterministic interleaved `Float` samples (`Int16 / 32768.0`, matching CoreAudio
    /// `AVAudioFile` Float32 decoding) for `fixture` across `frameRange`.
    public static func referenceSamples(
        for fixture: AudioFixture,
        frameRange: Range<Int64>
    ) throws -> [Float] {
        let pcm16 = try referencePCM16Samples(for: fixture, frameRange: frameRange)
        return pcm16.map { Float($0) / 32768.0 }
    }

    /// Returns deterministic non-interleaved `Float` samples for a single `channel` of `fixture`
    /// across `frameRange`, matching `AVAudioPCMBuffer.floatChannelData[channel]`.
    public static func referenceSamples(
        for fixture: AudioFixture,
        channel: Int,
        frameRange: Range<Int64>
    ) throws -> [Float] {
        guard channel >= 0, channel < fixture.channels else {
            throw AudioFixtureError.invalidChannel(
                fixtureID: fixture.id,
                channel: channel,
                channelCount: fixture.channels
            )
        }
        let interleaved = try referencePCM16Samples(for: fixture, frameRange: frameRange)
        let frameCount = Int(frameRange.upperBound - frameRange.lowerBound)
        let stride = fixture.channels
        var output = [Float](repeating: 0, count: frameCount)
        for frame in 0 ..< frameCount {
            output[frame] = Float(interleaved[frame * stride + channel]) / 32768.0
        }
        return output
    }
}
