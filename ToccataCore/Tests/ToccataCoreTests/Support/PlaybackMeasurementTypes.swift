import AVFoundation
import AudioToolbox
import Foundation
@testable import ToccataCore

public enum MeasurementScope: String, Codable, Sendable {
    case offlineReferenceHarness = "offline_reference_harness"
    case engineOfflineVerification = "engine_offline_verification"
    case liveAppIntegration = "live_app_integration"
}

public struct PlaybackMeasurementEnvironment: Codable, Sendable {
    public let platform: String
    public let osVersion: String
    public let architecture: String
    public let measuredAtISO8601: String
    public let scope: MeasurementScope

    public init(
        platform: String = Self.currentPlatform,
        osVersion: String = ProcessInfo.processInfo.operatingSystemVersionString,
        architecture: String = Self.currentArchitecture,
        measuredAtISO8601: String = ISO8601DateFormatter().string(from: Date()),
        scope: MeasurementScope
    ) {
        self.platform = platform
        self.osVersion = osVersion
        self.architecture = architecture
        self.measuredAtISO8601 = measuredAtISO8601
        self.scope = scope
    }

    public static var currentPlatform: String {
        #if os(macOS)
        return "macOS"
        #elseif os(iOS)
        return "iOS"
        #else
        return "unknown"
        #endif
    }

    public static var currentArchitecture: String {
        #if arch(arm64)
        return "arm64"
        #elseif arch(x86_64)
        return "x86_64"
        #else
        return "unknown"
        #endif
    }
}

public struct EQBandConfiguration: Codable, Equatable, Sendable {
    public enum FilterKind: String, Codable, Sendable {
        case parametric
        case lowShelf
        case highShelf
    }

    public let frequency: Float
    public let bandwidth: Float
    public let gainDB: Float
    public let filterKind: FilterKind
    public let bypass: Bool

    public init(
        frequency: Float,
        bandwidth: Float = 1.0,
        gainDB: Float,
        filterKind: FilterKind = .parametric,
        bypass: Bool = false
    ) {
        self.frequency = frequency
        self.bandwidth = bandwidth
        self.gainDB = gainDB
        self.filterKind = filterKind
        self.bypass = bypass
    }

    public var avFilterType: AVAudioUnitEQFilterType {
        switch filterKind {
        case .parametric: .parametric
        case .lowShelf: .lowShelf
        case .highShelf: .highShelf
        }
    }
}

public struct EqualizerProfile: Codable, Equatable, Sendable {
    public let name: String
    public let globalGainDB: Float
    public let bands: [EQBandConfiguration]
    public let isEnabled: Bool

    public init(name: String, globalGainDB: Float = 0, bands: [EQBandConfiguration], isEnabled: Bool = true) {
        self.name = name
        self.globalGainDB = globalGainDB
        self.bands = bands
        self.isEnabled = isEnabled
    }

    /// Fixed reference for the original measurement suite, including low and high shelves.
    public static let toccataMeasurementDefault = EqualizerProfile(
        name: "Toccata 6-Band Measurement Non-Flat",
        globalGainDB: -1.5,
        bands: [
            EQBandConfiguration(frequency: 60, bandwidth: 1.0, gainDB: 4.5, filterKind: .lowShelf),
            EQBandConfiguration(frequency: 230, bandwidth: 1.0, gainDB: -3.0, filterKind: .parametric),
            EQBandConfiguration(frequency: 910, bandwidth: 1.0, gainDB: 2.5, filterKind: .parametric),
            EQBandConfiguration(frequency: 3600, bandwidth: 1.0, gainDB: -4.0, filterKind: .parametric),
            EQBandConfiguration(frequency: 8000, bandwidth: 1.0, gainDB: 3.5, filterKind: .parametric),
            EQBandConfiguration(frequency: 14000, bandwidth: 1.0, gainDB: -2.0, filterKind: .highShelf),
        ],
        isEnabled: true
    )

    /// Use the playback engine's centers for the independent parametric EQ render.
    public static let engineAlignedNonFlat = EqualizerProfile(
        name: "AudioPlaybackEngine 6-Band Non-Flat",
        globalGainDB: -1.5,
        bands: zip(EqualizerConfiguration.bandFrequencies, [4.5, -3, 2.5, -4, 3.5, -2] as [Float])
            .map { EQBandConfiguration(frequency: $0, gainDB: $1) },
        isEnabled: true
    )

    public static let flat = EqualizerProfile(
        name: "Flat Bypass",
        globalGainDB: 0,
        bands: [
            EQBandConfiguration(frequency: 60, gainDB: 0, bypass: true),
            EQBandConfiguration(frequency: 230, gainDB: 0, bypass: true),
            EQBandConfiguration(frequency: 910, gainDB: 0, bypass: true),
            EQBandConfiguration(frequency: 3600, gainDB: 0, bypass: true),
            EQBandConfiguration(frequency: 8000, gainDB: 0, bypass: true),
            EQBandConfiguration(frequency: 14000, gainDB: 0, bypass: true),
        ],
        isEnabled: false
    )

    public func apply(to eqNode: AVAudioUnitEQ) {
        eqNode.bypass = !isEnabled
        eqNode.globalGain = isEnabled ? globalGainDB : 0
        for (idx, config) in bands.enumerated() where idx < eqNode.bands.count {
            let band = eqNode.bands[idx]
            band.filterType = config.avFilterType
            band.frequency = config.frequency
            band.bandwidth = config.bandwidth
            band.gain = isEnabled ? config.gainDB : 0
            band.bypass = !isEnabled || config.bypass
        }
    }
}

/// Self-contained track descriptor aligned with AudioFixture metadata fields plus a materialized file URL.
public struct AudioTrackDescriptor: Codable, Equatable, Sendable {
    public let id: String
    public let title: String
    public let url: URL
    public let sampleRate: Double
    public let channels: Int
    public let frameCount: Int64
    public let duration: Double

    public init(
        id: String,
        title: String,
        url: URL,
        sampleRate: Double,
        channels: Int,
        frameCount: Int64,
        duration: Double
    ) {
        self.id = id
        self.title = title
        self.url = url
        self.sampleRate = sampleRate
        self.channels = channels
        self.frameCount = frameCount
        self.duration = duration
    }
}

/// Sendable planar 32-bit float PCM container for deterministic sample-level analysis.
public struct RenderedPCMBuffer: Sendable {
    public let sampleRate: Double
    public let channels: Int
    public let frameCount: Int
    public let channelData: [[Float]]

    public init(sampleRate: Double, channelData: [[Float]]) {
        self.sampleRate = sampleRate
        self.channels = channelData.count
        self.frameCount = channelData.first?.count ?? 0
        self.channelData = channelData
    }

    public func rms(range: Range<Int>? = nil) -> Float {
        let lower = max(0, range?.lowerBound ?? 0)
        let upper = min(frameCount, range?.upperBound ?? frameCount)
        guard upper > lower, channels > 0 else { return 0 }
        var sumSq: Double = 0
        var count = 0
        for ch in 0..<channels {
            let samples = channelData[ch]
            for i in lower..<upper {
                let v = Double(samples[i])
                sumSq += v * v
                count += 1
            }
        }
        return count > 0 ? Float(sqrt(sumSq / Double(count))) : 0
    }
}

public struct BoundaryComparisonConfig: Codable, Sendable {
    public let windowRadiusFrames: Int
    public let correlationWindowFrames: Int
    public let maxSearchLagFrames: Int
    public let maxAllowedLagFrames: Int
    public let maxAllowedPeakDelta: Float
    public let maxAllowedRMSDelta: Float
    public let silenceThreshold: Float
    public let maxAllowedSilentRunFrames: Int

    public init(
        windowRadiusFrames: Int = 2048,
        correlationWindowFrames: Int = 4096,
        maxSearchLagFrames: Int = 4096,
        maxAllowedLagFrames: Int = 0,
        maxAllowedPeakDelta: Float = 1e-3,
        maxAllowedRMSDelta: Float = 2e-4,
        silenceThreshold: Float = 1e-5,
        maxAllowedSilentRunFrames: Int = 8
    ) {
        self.windowRadiusFrames = windowRadiusFrames
        self.correlationWindowFrames = correlationWindowFrames
        self.maxSearchLagFrames = maxSearchLagFrames
        self.maxAllowedLagFrames = maxAllowedLagFrames
        self.maxAllowedPeakDelta = maxAllowedPeakDelta
        self.maxAllowedRMSDelta = maxAllowedRMSDelta
        self.silenceThreshold = silenceThreshold
        self.maxAllowedSilentRunFrames = maxAllowedSilentRunFrames
    }

    public static let strictLossless = BoundaryComparisonConfig()

    // At the second track, absolute lag includes two encoder delays and one
    // remainder. A 4096-frame search misses the true peak on Apple AAC-LC.
    // Allow lossy coding error against PCM, but never a frame of timing error.
    static let aacTiming = BoundaryComparisonConfig(
        maxSearchLagFrames: 8192, maxAllowedPeakDelta: 0.05, maxAllowedRMSDelta: 0.01
    )
}

public enum BoundaryAnomalyKind: Codable, Equatable, Sendable {
    case none
    case gap(frames: Int)
    case overlap(frames: Int)
    case eqStateTransient
    case waveformDiscontinuity
    case insufficientFrames
}

public struct BoundaryComparisonResult: Codable, Equatable, Sendable {
    public let label: String
    public let scope: MeasurementScope
    public let boundaryIndex: Int
    public let expectedBoundaryFrame: Int64
    public let sampleRate: Double
    public let equalizerName: String
    public let equalizerEnabled: Bool
    /// Positive lag means rendered audio is delayed relative to reference (a gap/insertion of N frames).
    /// Negative lag means rendered audio arrives early relative to reference (an overlap/drop of |N| frames).
    public let detectedLagFrames: Int
    public let detectedLagMilliseconds: Double
    public let lagCorrelation: Double
    public let maxAbsDelta: Float
    public let rmsDelta: Float
    public let preBoundaryRMSDelta: Float
    public let postBoundaryRMSDelta: Float
    public let referenceRMS: Float
    public let snrDB: Double
    public let maxSilentRunFrames: Int
    public let boundaryMaxStepDelta: Float
    public let referenceMaxStepDelta: Float
    public let eqDeltaVsFlatRMS: Float?
    public let anomaly: BoundaryAnomalyKind
    public let passed: Bool
    public let notes: String

    public init(
        label: String,
        scope: MeasurementScope,
        boundaryIndex: Int,
        expectedBoundaryFrame: Int64,
        sampleRate: Double,
        equalizerName: String,
        equalizerEnabled: Bool,
        detectedLagFrames: Int,
        detectedLagMilliseconds: Double,
        lagCorrelation: Double,
        maxAbsDelta: Float,
        rmsDelta: Float,
        preBoundaryRMSDelta: Float,
        postBoundaryRMSDelta: Float,
        referenceRMS: Float,
        snrDB: Double,
        maxSilentRunFrames: Int,
        boundaryMaxStepDelta: Float,
        referenceMaxStepDelta: Float,
        eqDeltaVsFlatRMS: Float?,
        anomaly: BoundaryAnomalyKind,
        passed: Bool,
        notes: String
    ) {
        self.label = label
        self.scope = scope
        self.boundaryIndex = boundaryIndex
        self.expectedBoundaryFrame = expectedBoundaryFrame
        self.sampleRate = sampleRate
        self.equalizerName = equalizerName
        self.equalizerEnabled = equalizerEnabled
        self.detectedLagFrames = detectedLagFrames
        self.detectedLagMilliseconds = detectedLagMilliseconds
        self.lagCorrelation = lagCorrelation
        self.maxAbsDelta = maxAbsDelta
        self.rmsDelta = rmsDelta
        self.preBoundaryRMSDelta = preBoundaryRMSDelta
        self.postBoundaryRMSDelta = postBoundaryRMSDelta
        self.referenceRMS = referenceRMS
        self.snrDB = snrDB
        self.maxSilentRunFrames = maxSilentRunFrames
        self.boundaryMaxStepDelta = boundaryMaxStepDelta
        self.referenceMaxStepDelta = referenceMaxStepDelta
        self.eqDeltaVsFlatRMS = eqDeltaVsFlatRMS
        self.anomaly = anomaly
        self.passed = passed
        self.notes = notes
    }
}

/// Reusable probe protocol allowing both the offline reference pipeline and playback engine
/// to be evaluated by the exact same boundary analyzer.
public protocol GaplessRenderProbe: Sendable {
    var name: String { get }
    var scope: MeasurementScope { get }
    func renderSequence(
        trackURLs: [URL],
        sampleRate: Double,
        channels: Int,
        equalizer: EqualizerProfile
    ) throws -> RenderedPCMBuffer
}

public struct StreamingFirstAudioEvent: Codable, Sendable {
    public let timeToFirstByteMilliseconds: Double?
    public let timeToFirstPCMFrameMilliseconds: Double
    public let bytesReceivedAtFirstPCM: Int64
    public let serverBytesSentAtFirstPCM: Int64
    public let decodedPCMFramesAtStartup: Int
    public let totalDownloadMilliseconds: Double
    public let totalBytesReceived: Int64
    public let errorDescription: String?

    public init(
        timeToFirstByteMilliseconds: Double?,
        timeToFirstPCMFrameMilliseconds: Double,
        bytesReceivedAtFirstPCM: Int64,
        serverBytesSentAtFirstPCM: Int64,
        decodedPCMFramesAtStartup: Int,
        totalDownloadMilliseconds: Double,
        totalBytesReceived: Int64,
        errorDescription: String? = nil
    ) {
        self.timeToFirstByteMilliseconds = timeToFirstByteMilliseconds
        self.timeToFirstPCMFrameMilliseconds = timeToFirstPCMFrameMilliseconds
        self.bytesReceivedAtFirstPCM = bytesReceivedAtFirstPCM
        self.serverBytesSentAtFirstPCM = serverBytesSentAtFirstPCM
        self.decodedPCMFramesAtStartup = decodedPCMFramesAtStartup
        self.totalDownloadMilliseconds = totalDownloadMilliseconds
        self.totalBytesReceived = totalBytesReceived
        self.errorDescription = errorDescription
    }
}

/// Reusable probe protocol allowing live streaming playback engine to be tested
/// against `ThrottledHTTPMediaServer`.
public protocol StreamingPlaybackTarget: Sendable {
    var name: String { get }
    var scope: MeasurementScope { get }
    func measureStartup(
        url: URL,
        fileTypeHint: AudioFileTypeID?,
        serverBytesSent: @escaping @Sendable () -> Int64
    ) async throws -> StreamingFirstAudioEvent
}

public struct StreamingStartupMeasurement: Codable, Sendable {
    public let label: String
    public let probeName: String
    public let scope: MeasurementScope
    public let totalBytes: Int64
    public let initialBurstBytes: Int
    public let chunkSizeBytes: Int
    public let chunkIntervalMilliseconds: Double
    public let timeToFirstByteMilliseconds: Double?
    public let timeToFirstPCMFrameMilliseconds: Double
    public let totalDownloadMilliseconds: Double
    public let bytesReceivedAtFirstPCM: Int64
    public let serverBytesSentAtFirstPCM: Int64
    /// First byte of a completed nonzero HTTP 206 range that reached the end of the file.
    public let tailRangeStartAtFirstPCM: Int64?
    public let firstBufferPeak: Float?
    public let percentBytesAtFirstPCM: Double
    public let decodedPCMFramesAtStartup: Int
    public let startupHeadroomMilliseconds: Double
    public let startedBeforeAllBytesArrived: Bool
    public let errorDescription: String?

    public init(
        label: String,
        probeName: String,
        scope: MeasurementScope,
        totalBytes: Int64,
        initialBurstBytes: Int,
        chunkSizeBytes: Int,
        chunkIntervalMilliseconds: Double,
        timeToFirstByteMilliseconds: Double?,
        timeToFirstPCMFrameMilliseconds: Double,
        totalDownloadMilliseconds: Double,
        bytesReceivedAtFirstPCM: Int64,
        serverBytesSentAtFirstPCM: Int64,
        tailRangeStartAtFirstPCM: Int64? = nil,
        firstBufferPeak: Float? = nil,
        percentBytesAtFirstPCM: Double,
        decodedPCMFramesAtStartup: Int,
        startupHeadroomMilliseconds: Double,
        startedBeforeAllBytesArrived: Bool,
        errorDescription: String?
    ) {
        self.label = label
        self.probeName = probeName
        self.scope = scope
        self.totalBytes = totalBytes
        self.initialBurstBytes = initialBurstBytes
        self.chunkSizeBytes = chunkSizeBytes
        self.chunkIntervalMilliseconds = chunkIntervalMilliseconds
        self.timeToFirstByteMilliseconds = timeToFirstByteMilliseconds
        self.timeToFirstPCMFrameMilliseconds = timeToFirstPCMFrameMilliseconds
        self.totalDownloadMilliseconds = totalDownloadMilliseconds
        self.bytesReceivedAtFirstPCM = bytesReceivedAtFirstPCM
        self.serverBytesSentAtFirstPCM = serverBytesSentAtFirstPCM
        self.tailRangeStartAtFirstPCM = tailRangeStartAtFirstPCM
        self.firstBufferPeak = firstBufferPeak
        self.percentBytesAtFirstPCM = percentBytesAtFirstPCM
        self.decodedPCMFramesAtStartup = decodedPCMFramesAtStartup
        self.startupHeadroomMilliseconds = startupHeadroomMilliseconds
        self.startedBeforeAllBytesArrived = startedBeforeAllBytesArrived
        self.errorDescription = errorDescription
    }
}

public struct MemorySnapshot: Codable, Sendable {
    public let label: String
    public let elapsedSeconds: Double
    public let playbackPositionSeconds: Double?
    public let physicalFootprintBytes: UInt64
    public let residentBytes: UInt64
    public let peakResidentBytes: UInt64

    public init(
        label: String,
        elapsedSeconds: Double,
        playbackPositionSeconds: Double?,
        physicalFootprintBytes: UInt64,
        residentBytes: UInt64,
        peakResidentBytes: UInt64
    ) {
        self.label = label
        self.elapsedSeconds = elapsedSeconds
        self.playbackPositionSeconds = playbackPositionSeconds
        self.physicalFootprintBytes = physicalFootprintBytes
        self.residentBytes = residentBytes
        self.peakResidentBytes = peakResidentBytes
    }
}

public struct SeekVerificationSample: Codable, Sendable {
    public let targetSeconds: Double
    public let actualFrame: Int64
    public let seekLatencyMilliseconds: Double
    public let waveformCorrelation: Double?
    public let maxAbsError: Float?
    public let passed: Bool

    public init(
        targetSeconds: Double,
        actualFrame: Int64,
        seekLatencyMilliseconds: Double,
        waveformCorrelation: Double?,
        maxAbsError: Float?,
        passed: Bool
    ) {
        self.targetSeconds = targetSeconds
        self.actualFrame = actualFrame
        self.seekLatencyMilliseconds = seekLatencyMilliseconds
        self.waveformCorrelation = waveformCorrelation
        self.maxAbsError = maxAbsError
        self.passed = passed
    }
}

public struct LongTrackMemoryReport: Codable, Sendable {
    public let scope: MeasurementScope
    public let trackFormat: String
    public let trackDurationSeconds: Double
    public let sampleRate: Double
    public let channels: Int
    public let encodedFileSizeBytes: UInt64
    public let uncompressedInt16PCMBytes: UInt64
    public let uncompressedFloat32PCMBytes: UInt64
    public let generationDurationSeconds: Double
    public let baselinePhysicalFootprintBytes: UInt64
    public let peakPhysicalFootprintBytes: UInt64
    public let finalPhysicalFootprintBytes: UInt64
    public let peakDeltaPhysicalFootprintBytes: Int64
    public let peakResidentBytes: UInt64
    public let memoryBudgetBytes: UInt64
    public let snapshots: [MemorySnapshot]
    public let seeks: [SeekVerificationSample]
    public let boundedMemoryPassed: Bool
    public let allSeeksPassed: Bool

    public init(
        scope: MeasurementScope,
        trackFormat: String,
        trackDurationSeconds: Double,
        sampleRate: Double,
        channels: Int,
        encodedFileSizeBytes: UInt64,
        uncompressedInt16PCMBytes: UInt64,
        uncompressedFloat32PCMBytes: UInt64,
        generationDurationSeconds: Double,
        baselinePhysicalFootprintBytes: UInt64,
        peakPhysicalFootprintBytes: UInt64,
        finalPhysicalFootprintBytes: UInt64,
        peakDeltaPhysicalFootprintBytes: Int64,
        peakResidentBytes: UInt64,
        memoryBudgetBytes: UInt64,
        snapshots: [MemorySnapshot],
        seeks: [SeekVerificationSample],
        boundedMemoryPassed: Bool,
        allSeeksPassed: Bool
    ) {
        self.scope = scope
        self.trackFormat = trackFormat
        self.trackDurationSeconds = trackDurationSeconds
        self.sampleRate = sampleRate
        self.channels = channels
        self.encodedFileSizeBytes = encodedFileSizeBytes
        self.uncompressedInt16PCMBytes = uncompressedInt16PCMBytes
        self.uncompressedFloat32PCMBytes = uncompressedFloat32PCMBytes
        self.generationDurationSeconds = generationDurationSeconds
        self.baselinePhysicalFootprintBytes = baselinePhysicalFootprintBytes
        self.peakPhysicalFootprintBytes = peakPhysicalFootprintBytes
        self.finalPhysicalFootprintBytes = finalPhysicalFootprintBytes
        self.peakDeltaPhysicalFootprintBytes = peakDeltaPhysicalFootprintBytes
        self.peakResidentBytes = peakResidentBytes
        self.memoryBudgetBytes = memoryBudgetBytes
        self.snapshots = snapshots
        self.seeks = seeks
        self.boundedMemoryPassed = boundedMemoryPassed
        self.allSeeksPassed = allSeeksPassed
    }
}

public enum FormatDirectPlayRecommendation: String, Codable, Sendable {
    case directPlayEligible = "direct_play_eligible"
    case directPlayRequiresFaststartOrRangeBuffering = "direct_play_requires_faststart_or_range_buffering"
    case directPlayWithEncoderPaddingCompensation = "direct_play_with_encoder_padding_compensation"
    case transcodeOrIsolatedDecoderRequired = "transcode_or_isolated_decoder_required"
}

public struct FormatProbeResult: Codable, Sendable {
    public let formatID: String
    public let container: String
    public let codec: String
    public let sampleRate: Double
    public let channels: Int
    public let requiredDirectPlay: Bool
    public let fileSizeBytes: UInt64
    public let avAudioFileOpenPassed: Bool
    public let avAudioFileDecodePassed: Bool
    public let avAudioFileSeekPassed: Bool
    public let avAudioFileReportedFrames: Int64?
    public let avAudioFileError: String?
    public let audioFileStreamParsePassed: Bool
    public let audioFileStreamDecodePassed: Bool
    public let audioFileStreamPacketsBeforeEOF: Bool
    public let audioFileStreamError: String?
    public let gaplessLagFrames: Int?
    public let gaplessMaxAbsDelta: Float?
    public let gaplessPassed: Bool?
    public let recommendation: FormatDirectPlayRecommendation
    public let notes: String

    public init(
        formatID: String,
        container: String,
        codec: String,
        sampleRate: Double,
        channels: Int,
        requiredDirectPlay: Bool,
        fileSizeBytes: UInt64,
        avAudioFileOpenPassed: Bool,
        avAudioFileDecodePassed: Bool,
        avAudioFileSeekPassed: Bool,
        avAudioFileReportedFrames: Int64?,
        avAudioFileError: String?,
        audioFileStreamParsePassed: Bool,
        audioFileStreamDecodePassed: Bool,
        audioFileStreamPacketsBeforeEOF: Bool,
        audioFileStreamError: String?,
        gaplessLagFrames: Int?,
        gaplessMaxAbsDelta: Float?,
        gaplessPassed: Bool?,
        recommendation: FormatDirectPlayRecommendation,
        notes: String
    ) {
        self.formatID = formatID
        self.container = container
        self.codec = codec
        self.sampleRate = sampleRate
        self.channels = channels
        self.requiredDirectPlay = requiredDirectPlay
        self.fileSizeBytes = fileSizeBytes
        self.avAudioFileOpenPassed = avAudioFileOpenPassed
        self.avAudioFileDecodePassed = avAudioFileDecodePassed
        self.avAudioFileSeekPassed = avAudioFileSeekPassed
        self.avAudioFileReportedFrames = avAudioFileReportedFrames
        self.avAudioFileError = avAudioFileError
        self.audioFileStreamParsePassed = audioFileStreamParsePassed
        self.audioFileStreamDecodePassed = audioFileStreamDecodePassed
        self.audioFileStreamPacketsBeforeEOF = audioFileStreamPacketsBeforeEOF
        self.audioFileStreamError = audioFileStreamError
        self.gaplessLagFrames = gaplessLagFrames
        self.gaplessMaxAbsDelta = gaplessMaxAbsDelta
        self.gaplessPassed = gaplessPassed
        self.recommendation = recommendation
        self.notes = notes
    }
}

public struct PlaybackMeasurementReport: Codable, Sendable {
    public let environment: PlaybackMeasurementEnvironment
    public let boundaryResults: [BoundaryComparisonResult]
    public let negativeControlBoundaryResults: [BoundaryComparisonResult]
    public let streamingStartupResults: [StreamingStartupMeasurement]
    public let longTrackMemoryReport: LongTrackMemoryReport?
    public let engineLongTrackMemoryReports: [LongTrackMemoryReport]
    public let formatProbeResults: [FormatProbeResult]

    public init(
        environment: PlaybackMeasurementEnvironment,
        boundaryResults: [BoundaryComparisonResult],
        negativeControlBoundaryResults: [BoundaryComparisonResult],
        streamingStartupResults: [StreamingStartupMeasurement],
        longTrackMemoryReport: LongTrackMemoryReport?,
        engineLongTrackMemoryReports: [LongTrackMemoryReport] = [],
        formatProbeResults: [FormatProbeResult]
    ) {
        self.environment = environment
        self.boundaryResults = boundaryResults
        self.negativeControlBoundaryResults = negativeControlBoundaryResults
        self.streamingStartupResults = streamingStartupResults
        self.longTrackMemoryReport = longTrackMemoryReport
        self.engineLongTrackMemoryReports = engineLongTrackMemoryReports
        self.formatProbeResults = formatProbeResults
    }
}

public func formatOSStatus(_ status: OSStatus) -> String {
    let u = UInt32(bitPattern: status)
    let bytes: [UInt8] = [
        UInt8((u >> 24) & 0xFF),
        UInt8((u >> 16) & 0xFF),
        UInt8((u >> 8) & 0xFF),
        UInt8(u & 0xFF),
    ]
    if bytes.allSatisfy({ $0 >= 32 && $0 <= 126 }), let fourCC = String(bytes: bytes, encoding: .ascii) {
        return "\(status) ('\(fourCC)')"
    }
    return "\(status)"
}
