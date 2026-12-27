import AudioToolbox
import AVFAudio
import Foundation

/// User-selected delivery mode for Jellyfin playback testing.
public enum PlaybackDeliveryPreference: String, CaseIterable, Identifiable, Sendable, Hashable {
    case direct = "Direct"
    case forcedTranscode = "Transcode"

    public var id: Self { self }

    public var title: String {
        switch self {
        case .direct: String(localized: "Direct Stream")
        case .forcedTranscode: String(localized: "Forced Transcode")
        }
    }
}

/// Target codec/container when requesting forced server transcoding.
public enum TranscodeAudioCodec: String, CaseIterable, Identifiable, Codable, Sendable, Hashable {
    case mp3 = "mp3"
    case aac = "aac"

    public var id: Self { self }

    public var displayName: String {
        rawValue.uppercased()
    }

    public var container: String {
        switch self {
        case .mp3: "mp3"
        case .aac: "aac"
        }
    }

    public var audioFileTypeHint: AudioFileTypeID {
        switch self {
        case .mp3: kAudioFileMP3Type
        case .aac: kAudioFileAAC_ADTSType
        }
    }
}

public struct TranscodeProfile: Sendable, Hashable {
    public let codec: TranscodeAudioCodec
    public let maxBitrate: Int
    public let maxChannels: Int

    public init(codec: TranscodeAudioCodec = .mp3, maxBitrate: Int = 192_000, maxChannels: Int = 2) {
        self.codec = codec
        self.maxBitrate = maxBitrate
        self.maxChannels = maxChannels
    }
}

/// How audio media was requested, negotiated, and actually delivered.
public enum DeliveryMethod: String, Sendable, Hashable {
    case localFile = "Local File"
    case directStream = "Direct Stream"
    case transcoded = "Server Transcode"
    case unknown = "Unknown"
}

/// Decoded audio stream format description suitable for diagnostics and UI.
public struct AudioFormatSummary: Sendable, Hashable {
    public let formatID: String
    public let sampleRate: Double
    public let channelCount: Int
    public let bitsPerChannel: Int
    public let isInterleaved: Bool

    public init(
        formatID: String,
        sampleRate: Double,
        channelCount: Int,
        bitsPerChannel: Int,
        isInterleaved: Bool
    ) {
        self.formatID = formatID
        self.sampleRate = sampleRate
        self.channelCount = channelCount
        self.bitsPerChannel = bitsPerChannel
        self.isInterleaved = isInterleaved
    }

    public init(asbd: AudioStreamBasicDescription) {
        self.formatID = Self.fourCCString(asbd.mFormatID)
        self.sampleRate = asbd.mSampleRate
        self.channelCount = Int(asbd.mChannelsPerFrame)
        self.bitsPerChannel = Int(asbd.mBitsPerChannel)
        self.isInterleaved = (asbd.mFormatFlags & kAudioFormatFlagIsNonInterleaved) == 0
    }

    public var humanReadable: String {
        let rateStr = AudioMetadataFormatter.sampleRate(sampleRate)
        let bitPart = bitsPerChannel > 0 ? " · \(bitsPerChannel)-bit" : ""
        return "\(formatID) · \(rateStr) · \(AudioMetadataFormatter.channels(channelCount))\(bitPart)"
    }

    public static func fourCCString(_ code: AudioFormatID) -> String {
        let bytes: [UInt8] = [
            UInt8((code >> 24) & 0xFF),
            UInt8((code >> 16) & 0xFF),
            UInt8((code >> 8) & 0xFF),
            UInt8(code & 0xFF)
        ]
        if bytes.allSatisfy({ $0 >= 32 && $0 <= 126 }) {
            return String(bytes: bytes, encoding: .ascii)?.trimmingCharacters(in: .whitespaces) ?? "\(code)"
        }
        return String(format: "0x%08X", code)
    }
}

/// Sanitized verification report describing the negotiated and observed audio delivery path.
/// Intentionally omits private server URLs, hostnames, and credentials.
public struct PlaybackDeliveryReport: Sendable, Hashable {
    public let requestedMode: DeliveryMethod
    public let negotiatedMethod: DeliveryMethod
    public let actualMethod: DeliveryMethod
    public let verified: Bool
    public let sourceContainer: String?
    public let sourceCodec: String?
    public let sourceBitrate: Int?
    public let deliveredContainer: String?
    public let deliveredContentType: String?
    public let httpStatusCode: Int?
    public let supportsByteRanges: Bool
    public let contentLength: Int64?
    public let decodedFormat: AudioFormatSummary?
    public let bytesReceivedBeforeFirstRender: Int64
    public let peakBufferedBytes: Int64
    public let outputRoute: String
    public let selectedQuality: StreamingQuality?
    public let sourceSampleRate: Int?
    public let sourceChannels: Int?
    public let outputChannels: Int?
    public let recoveryAttempts: Int
    public let notes: [String]

    public init(
        requestedMode: DeliveryMethod,
        negotiatedMethod: DeliveryMethod,
        actualMethod: DeliveryMethod,
        verified: Bool,
        sourceContainer: String? = nil,
        sourceCodec: String? = nil,
        sourceBitrate: Int? = nil,
        deliveredContainer: String? = nil,
        deliveredContentType: String? = nil,
        httpStatusCode: Int? = nil,
        supportsByteRanges: Bool = false,
        contentLength: Int64? = nil,
        decodedFormat: AudioFormatSummary? = nil,
        bytesReceivedBeforeFirstRender: Int64 = 0,
        peakBufferedBytes: Int64 = 0,
        outputRoute: String = "Default",
        selectedQuality: StreamingQuality? = nil,
        sourceSampleRate: Int? = nil,
        sourceChannels: Int? = nil,
        outputChannels: Int? = nil,
        recoveryAttempts: Int = 0,
        notes: [String] = []
    ) {
        self.requestedMode = requestedMode
        self.negotiatedMethod = negotiatedMethod
        self.actualMethod = actualMethod
        self.verified = verified
        self.sourceContainer = sourceContainer
        self.sourceCodec = sourceCodec
        self.sourceBitrate = sourceBitrate
        self.deliveredContainer = deliveredContainer
        self.deliveredContentType = deliveredContentType
        self.httpStatusCode = httpStatusCode
        self.supportsByteRanges = supportsByteRanges
        self.contentLength = contentLength
        self.decodedFormat = decodedFormat
        self.bytesReceivedBeforeFirstRender = bytesReceivedBeforeFirstRender
        self.peakBufferedBytes = peakBufferedBytes
        self.outputRoute = outputRoute
        self.selectedQuality = selectedQuality
        self.sourceSampleRate = sourceSampleRate
        self.sourceChannels = sourceChannels
        self.outputChannels = outputChannels
        self.recoveryAttempts = recoveryAttempts
        self.notes = notes
    }

    public func withUpdatedMetrics(
        bytesReceivedBeforeFirstRender: Int64? = nil,
        peakBufferedBytes: Int64? = nil,
        outputRoute: String? = nil,
        outputChannels: Int? = nil,
        recoveryAttempts: Int? = nil,
        additionalNotes: [String] = []
    ) -> PlaybackDeliveryReport {
        PlaybackDeliveryReport(
            requestedMode: requestedMode,
            negotiatedMethod: negotiatedMethod,
            actualMethod: actualMethod,
            verified: verified,
            sourceContainer: sourceContainer,
            sourceCodec: sourceCodec,
            sourceBitrate: sourceBitrate,
            deliveredContainer: deliveredContainer,
            deliveredContentType: deliveredContentType,
            httpStatusCode: httpStatusCode,
            supportsByteRanges: supportsByteRanges,
            contentLength: contentLength,
            decodedFormat: decodedFormat,
            bytesReceivedBeforeFirstRender: bytesReceivedBeforeFirstRender ?? self.bytesReceivedBeforeFirstRender,
            peakBufferedBytes: peakBufferedBytes ?? self.peakBufferedBytes,
            outputRoute: outputRoute ?? self.outputRoute,
            selectedQuality: selectedQuality,
            sourceSampleRate: sourceSampleRate,
            sourceChannels: sourceChannels,
            outputChannels: outputChannels ?? self.outputChannels,
            recoveryAttempts: recoveryAttempts ?? self.recoveryAttempts,
            notes: additionalNotes.isEmpty ? notes : notes + additionalNotes
        )
    }
}

/// Request metadata for an HTTP-backed audio stream (direct or server-transcoded).
public struct AudioStreamRequest: Sendable {
    public let url: URL
    public let headers: [String: String]
    public let seekURLBuilder: (@Sendable (Double) -> URL)?
    public let fileTypeHint: AudioFileTypeID?
    public let expectedDuration: Double?
    public let requestedMode: DeliveryMethod
    public let negotiatedMethod: DeliveryMethod
    public let sourceContainer: String?
    public let sourceCodec: String?
    public let sourceBitrate: Int?
    public let expectedContentLength: Int64?
    public let negotiatedTranscodeContainer: String?
    public let negotiatedTranscodeCodec: String?
    public let selectedQuality: StreamingQuality?
    public let sourceSampleRate: Int?
    public let sourceChannels: Int?
    public let targetOutputChannels: Int?
    public let directPlayEligibleAtMaximum: Bool
    public let selectionNotes: [String]

    public init(
        url: URL,
        headers: [String: String] = [:],
        seekURLBuilder: (@Sendable (Double) -> URL)? = nil,
        fileTypeHint: AudioFileTypeID? = nil,
        expectedDuration: Double? = nil,
        requestedMode: DeliveryMethod,
        negotiatedMethod: DeliveryMethod,
        sourceContainer: String? = nil,
        sourceCodec: String? = nil,
        sourceBitrate: Int? = nil,
        expectedContentLength: Int64? = nil,
        negotiatedTranscodeContainer: String? = nil,
        negotiatedTranscodeCodec: String? = nil,
        selectedQuality: StreamingQuality? = nil,
        sourceSampleRate: Int? = nil,
        sourceChannels: Int? = nil,
        targetOutputChannels: Int? = nil,
        directPlayEligibleAtMaximum: Bool = false,
        selectionNotes: [String] = []
    ) {
        self.url = url
        self.headers = headers
        self.seekURLBuilder = seekURLBuilder
        self.fileTypeHint = fileTypeHint
        self.expectedDuration = expectedDuration
        self.requestedMode = requestedMode
        self.negotiatedMethod = negotiatedMethod
        self.sourceContainer = sourceContainer
        self.sourceCodec = sourceCodec
        self.sourceBitrate = sourceBitrate
        self.expectedContentLength = expectedContentLength
        self.negotiatedTranscodeContainer = negotiatedTranscodeContainer
        self.negotiatedTranscodeCodec = negotiatedTranscodeCodec
        self.selectedQuality = selectedQuality
        self.sourceSampleRate = sourceSampleRate
        self.sourceChannels = sourceChannels
        self.targetOutputChannels = targetOutputChannels
        self.directPlayEligibleAtMaximum = directPlayEligibleAtMaximum
        self.selectionNotes = selectionNotes
    }

    public func withURL(_ newURL: URL) -> AudioStreamRequest {
        AudioStreamRequest(
            url: newURL,
            headers: headers,
            seekURLBuilder: seekURLBuilder,
            fileTypeHint: fileTypeHint,
            expectedDuration: expectedDuration,
            requestedMode: requestedMode,
            negotiatedMethod: negotiatedMethod,
            sourceContainer: sourceContainer,
            sourceCodec: sourceCodec,
            sourceBitrate: sourceBitrate,
            expectedContentLength: expectedContentLength,
            negotiatedTranscodeContainer: negotiatedTranscodeContainer,
            negotiatedTranscodeCodec: negotiatedTranscodeCodec,
            selectedQuality: selectedQuality,
            sourceSampleRate: sourceSampleRate,
            sourceChannels: sourceChannels,
            targetOutputChannels: targetOutputChannels,
            directPlayEligibleAtMaximum: directPlayEligibleAtMaximum,
            selectionNotes: selectionNotes
        )
    }

    public func makeURLRequest(url overrideURL: URL? = nil, byteRange: ClosedRange<Int64>? = nil) -> URLRequest {
        var req = URLRequest(url: overrideURL ?? url)
        req.httpMethod = "GET"
        req.cachePolicy = .reloadIgnoringLocalCacheData
        for (key, value) in headers {
            req.setValue(value, forHTTPHeaderField: key)
        }
        if let byteRange {
            req.setValue("bytes=\(byteRange.lowerBound)-\(byteRange.upperBound)", forHTTPHeaderField: "Range")
        }
        return req
    }
}

/// Unified audio source fed into `AudioPlaybackEngine`.
public enum AudioTrackSource: Sendable {
    case localFile(url: URL, title: String, expectedDuration: Double? = nil)
    case httpStream(AudioStreamRequest, title: String)

    public var title: String {
        switch self {
        case let .localFile(_, title, _): title
        case let .httpStream(_, title): title
        }
    }
}

/// Six-band EQ and gain state shared by engine and UI.
public struct EqualizerConfiguration: Sendable, Equatable {
    /// Ordered low to high. Stored presets associate each gain with its slider index.
    public static let bandFrequencies: [Float] = [60, 150, 400, 1_000, 4_000, 15_000]
    public static let defaultBands = Array(repeating: 0.0, count: bandFrequencies.count)

    public var enabled: Bool
    public var bands: [Double]
    public var gainDB: Double

    public init(enabled: Bool = true, bands: [Double] = Self.defaultBands, gainDB: Double = 0) {
        self.enabled = enabled
        self.bands = Self.normalizedBands(bands)
        self.gainDB = min(max(gainDB, -24), 12)
    }

    public static func normalizedBands(_ input: [Double]) -> [Double] {
        EqualizerBandDescriptor.sanitizeBands(input)
    }
}

/// Observable snapshot emitted by `AudioPlaybackEngine`.
public struct PlaybackEngineSnapshot: Sendable, Equatable {
    // A seek or reload can supersede an update without changing the queue entry ID.
    // Only the engine that produced the snapshot interprets this value.
    internal var playbackGeneration: UInt64 = 0

    public enum State: String, Sendable, Equatable {
        case idle
        case loading
        case playing
        case paused
        case ended
        case failed
    }

    public let state: State
    public let trackID: String?
    public let position: Double
    public let duration: Double
    public let equalizer: EqualizerConfiguration
    public let volume: Float
    public let deliveryReport: PlaybackDeliveryReport?
    public let errorMessage: String?
    public let recoveryState: StreamRecoveryState?
    public let failure: PlaybackFailureInfo?

    public init(
        state: State = .idle,
        trackID: String? = nil,
        position: Double = 0,
        duration: Double = 0,
        equalizer: EqualizerConfiguration = EqualizerConfiguration(),
        volume: Float = 1.0,
        deliveryReport: PlaybackDeliveryReport? = nil,
        errorMessage: String? = nil,
        recoveryState: StreamRecoveryState? = nil,
        failure: PlaybackFailureInfo? = nil
    ) {
        self.state = state
        self.trackID = trackID
        self.position = position
        self.duration = duration
        self.equalizer = equalizer
        self.volume = volume
        self.deliveryReport = deliveryReport
        self.errorMessage = errorMessage
        self.recoveryState = recoveryState
        self.failure = failure
    }
}

/// Events published by `AudioPlaybackEngine` to coordinate queue advancement and UI updates.
public enum AudioEngineEvent: Sendable {
    case snapshot(PlaybackEngineSnapshot)
    case trackTransitioned(fromTrackID: String, toTrackID: String, report: PlaybackDeliveryReport?)
    case trackFinished(trackID: String)
    case playbackFailed(trackID: String?, message: String)
}

public enum AudioPlaybackError: Error, LocalizedError, Sendable {
    case invalidFile(String)
    case httpStatus(Int)
    case streamOpenFailed(OSStatus, String)
    case decodeFailed(OSStatus, String)
    case converterFailed(OSStatus, String)
    case seekUnsupported
    case engineStartFailed(String)
    case cancelled

    public var errorDescription: String? {
        switch self {
        case let .invalidFile(reason):
            return String(localized: "Unable to open audio file: \(reason)")
        case let .httpStatus(code):
            return String(localized: "Audio stream request failed with HTTP \(code).")
        case let .streamOpenFailed(status, context):
            return String(localized: "Unable to open audio stream (\(context), status \(status)).")
        case let .decodeFailed(status, context):
            return String(localized: "Audio decoding failed (\(context), status \(status)).")
        case let .converterFailed(status, context):
            return String(localized: "Audio format conversion failed (\(context), status \(status)).")
        case .seekUnsupported:
            return String(localized: "Seeking is not supported for this stream.")
        case let .engineStartFailed(reason):
            return String(localized: "Audio engine failed to start: \(reason)")
        case .cancelled:
            return String(localized: "Playback was cancelled.")
        }
    }
}

public enum AudioFileTypeHints {
    public static func fileTypeHint(container: String?, contentType: String?) -> AudioFileTypeID? {
        let normalizedContainer = container?.lowercased().trimmingCharacters(in: .whitespacesAndNewlines)
        switch normalizedContainer {
        case "flac": return kAudioFileFLACType
        case "mp3": return kAudioFileMP3Type
        case "aac", "adts": return kAudioFileAAC_ADTSType
        case "m4a", "alac": return kAudioFileM4AType
        case "mp4", "m4b": return kAudioFileMPEG4Type
        case "wav", "wave": return kAudioFileWAVEType
        case "aiff", "aif": return kAudioFileAIFFType
        case "aifc": return kAudioFileAIFCType
        case "caf": return kAudioFileCAFType
        default: break
        }

        let normalizedMime = contentType?
            .split(separator: ";")
            .first
            .map { $0.lowercased().trimmingCharacters(in: .whitespacesAndNewlines) }
        switch normalizedMime {
        case "audio/flac", "audio/x-flac": return kAudioFileFLACType
        case "audio/mpeg", "audio/mp3": return kAudioFileMP3Type
        case "audio/aac", "audio/aacp", "audio/x-aac": return kAudioFileAAC_ADTSType
        case "audio/mp4", "audio/x-m4a", "audio/m4a": return kAudioFileM4AType
        case "audio/wav", "audio/x-wav", "audio/wave": return kAudioFileWAVEType
        case "audio/aiff", "audio/x-aiff": return kAudioFileAIFFType
        case "audio/x-caf": return kAudioFileCAFType
        default: return nil
        }
    }

    public static func containerName(forContentType contentType: String?) -> String? {
        let mime = contentType?
            .split(separator: ";")
            .first
            .map { $0.lowercased().trimmingCharacters(in: .whitespacesAndNewlines) }
        switch mime {
        case "audio/flac", "audio/x-flac": return "flac"
        case "audio/mpeg", "audio/mp3": return "mp3"
        case "audio/aac", "audio/aacp", "audio/x-aac": return "aac"
        case "audio/mp4", "audio/x-m4a", "audio/m4a": return "m4a"
        case "audio/wav", "audio/x-wav", "audio/wave": return "wav"
        case "audio/aiff", "audio/x-aiff": return "aiff"
        case "audio/x-caf": return "caf"
        default: return nil
        }
    }
}
