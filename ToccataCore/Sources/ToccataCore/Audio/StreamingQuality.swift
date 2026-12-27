import AVFAudio
import Foundation
import os
#if os(macOS)
import CoreAudio
#endif

/// Quality choices for both streaming and downloads. Raw values are also stored in
/// transfer manifests and the stream cache, where the original bitrate must survive.
public enum StreamingQuality: String, CaseIterable, Identifiable, Codable, Hashable, Sendable {
    case maximum
    case high
    case kbps256
    case low
    // Older builds also offered 192 and 96 kbps. Existing transfers keep their request.
    case medium
    case dataSaver

    public static let playbackChoices: [Self] = [.maximum, .high, .kbps256, .low]

    /// Use the lower supported ceiling for 192 kbps and the minimum for 96 kbps.
    var currentPreference: Self {
        switch self {
        case .medium, .dataSaver: .low
        default: self
        }
    }

    public var id: Self { self }

    public var title: String {
        guard let maxBitrate else { return String(localized: "Original") }
        return String(localized: "\(maxBitrate / 1_000) kbps")
    }

    public var shortTitle: String { title }

    public var detailText: String {
        self == .maximum ? String(localized: "Original quality · Direct Play when eligible") : String(localized: "Up to \(title)")
    }

    /// Maximum streaming bitrate in bits per second, or nil for uncapped original quality.
    public var maxBitrate: Int? {
        switch self {
        case .maximum: nil
        case .high: 320_000
        case .kbps256: 256_000
        case .low: 128_000
        case .medium: 192_000
        case .dataSaver: 96_000
        }
    }

    /// Bitrate used when a source format is incompatible with direct play and must be transcoded.
    public var targetTranscodeBitrate: Int {
        maxBitrate ?? 320_000
    }

    /// Whether lossless sources with unknown bitrate should attempt direct play under this tier.
    public var allowsLosslessDirectPlay: Bool {
        self == .maximum
    }
}

/// Network class used to resolve independent Wi-Fi and cellular streaming quality.
public enum StreamingNetworkClass: String, CaseIterable, Identifiable, Codable, Hashable, Sendable {
    case wifi
    case cellular

    public var id: Self { self }

    public var title: String {
        switch self {
        case .wifi: "Wi-Fi"
        case .cellular: String(localized: "Cellular")
        }
    }
}

/// Persisted user preferences for Jellyfin audio streaming quality and transcode compatibility.
public struct StreamingQualitySettings: Codable, Hashable, Sendable {
    public var wifiQuality: StreamingQuality
    public var cellularQuality: StreamingQuality
    public var preferredTranscodeCodec: TranscodeAudioCodec
    public var allowMultichannelDirectPlay: Bool

    public static let `default` = StreamingQualitySettings()

    public init(
        wifiQuality: StreamingQuality = .maximum,
        cellularQuality: StreamingQuality = .maximum,
        preferredTranscodeCodec: TranscodeAudioCodec = .aac,
        allowMultichannelDirectPlay: Bool = true
    ) {
        self.wifiQuality = wifiQuality
        self.cellularQuality = cellularQuality
        self.preferredTranscodeCodec = preferredTranscodeCodec
        self.allowMultichannelDirectPlay = allowMultichannelDirectPlay
    }

    public init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        wifiQuality = try values.decode(StreamingQuality.self, forKey: .wifiQuality).currentPreference
        // Linked settings stored an unused cellular value. Start both pickers at the
        // actual previous ceiling, then persist subsequent edits independently.
        enum LegacyKeys: CodingKey { case useSeparateCellularQuality }
        let legacy = try decoder.container(keyedBy: LegacyKeys.self)
        if try legacy.decodeIfPresent(Bool.self, forKey: .useSeparateCellularQuality) == false {
            cellularQuality = wifiQuality
        } else {
            cellularQuality = try values.decode(StreamingQuality.self, forKey: .cellularQuality).currentPreference
        }
        preferredTranscodeCodec = try values.decode(TranscodeAudioCodec.self, forKey: .preferredTranscodeCodec)
        allowMultichannelDirectPlay = try values.decode(Bool.self, forKey: .allowMultichannelDirectPlay)
    }

    public func effectiveQuality(for network: StreamingNetworkClass = .wifi) -> StreamingQuality {
        network == .cellular ? cellularQuality : wifiQuality
    }
}

/// Thread-safe persistent store for `StreamingQualitySettings`.
public final class StreamingQualityStore: Sendable {
    public static let defaultStorageKey = "toccata.streaming.qualitySettings.v1"

    private let keyValueStore: any AccountKeyValueStore
    private let storageKey: String
    private let cached: OSAllocatedUnfairLock<StreamingQualitySettings>

    public init(
        keyValueStore: any AccountKeyValueStore = UserDefaultsAccountKeyValueStore(),
        storageKey: String = StreamingQualityStore.defaultStorageKey
    ) {
        self.keyValueStore = keyValueStore
        self.storageKey = storageKey

        let initial: StreamingQualitySettings
        if let data = keyValueStore.data(forKey: storageKey),
           let decoded = try? JSONDecoder().decode(StreamingQualitySettings.self, from: data) {
            initial = decoded
        } else {
            initial = .default
        }
        self.cached = OSAllocatedUnfairLock(initialState: initial)
    }

    public convenience init(
        defaults: UserDefaults,
        storageKey: String = StreamingQualityStore.defaultStorageKey
    ) {
        self.init(
            keyValueStore: UserDefaultsAccountKeyValueStore(defaults: defaults),
            storageKey: storageKey
        )
    }

    public var settings: StreamingQualitySettings {
        cached.withLock { $0 }
    }

    public func save(_ newSettings: StreamingQualitySettings) {
        cached.withLock { $0 = newSettings }
        if let data = try? JSONEncoder().encode(newSettings) {
            keyValueStore.set(data, forKey: storageKey)
        }
    }

    @discardableResult
    public func update(_ mutate: @Sendable (inout StreamingQualitySettings) -> Void) -> StreamingQualitySettings {
        let updated = cached.withLock { current -> StreamingQualitySettings in
            var copy = current
            mutate(&copy)
            current = copy
            return copy
        }
        if let data = try? JSONEncoder().encode(updated) {
            keyValueStore.set(data, forKey: storageKey)
        }
        return updated
    }

    public func reset() {
        cached.withLock { $0 = .default }
        keyValueStore.set(nil, forKey: storageKey)
    }
}

/// Describes the active audio output route's channel and sample rate capabilities.
public struct AudioOutputRouteCapabilities: Codable, Hashable, Sendable {
    public let routeName: String
    public let maxOutputChannels: Int
    public let preferredSampleRate: Double?
    public let supportsMultichannel: Bool

    public init(
        routeName: String = "Default",
        maxOutputChannels: Int = 2,
        preferredSampleRate: Double? = nil,
        supportsMultichannel: Bool? = nil
    ) {
        let clampedChannels = max(1, maxOutputChannels)
        self.routeName = routeName.isEmpty ? "Default" : routeName
        self.maxOutputChannels = clampedChannels
        self.preferredSampleRate = preferredSampleRate.flatMap { $0 > 0 ? $0 : nil }
        self.supportsMultichannel = supportsMultichannel ?? (clampedChannels > 2)
    }

    public static func stereo(
        routeName: String = "Default",
        preferredSampleRate: Double? = nil
    ) -> AudioOutputRouteCapabilities {
        AudioOutputRouteCapabilities(
            routeName: routeName,
            maxOutputChannels: 2,
            preferredSampleRate: preferredSampleRate,
            supportsMultichannel: false
        )
    }

    public static func multichannel(
        routeName: String,
        channels: Int = 6,
        preferredSampleRate: Double? = nil
    ) -> AudioOutputRouteCapabilities {
        let clamped = max(3, min(channels, 8))
        return AudioOutputRouteCapabilities(
            routeName: routeName,
            maxOutputChannels: clamped,
            preferredSampleRate: preferredSampleRate,
            supportsMultichannel: true
        )
    }

    /// Queries the current system audio output route capabilities on iOS, iPadOS, and macOS.
    public static func currentSystemRoute() -> AudioOutputRouteCapabilities {
        #if os(iOS)
        let session = AVAudioSession.sharedInstance()
        let routeName: String
        if let output = session.currentRoute.outputs.first {
            routeName = output.portName.isEmpty ? output.portType.rawValue : output.portName
        } else {
            routeName = "Device Speaker"
        }
        let reportedMax = max(session.maximumOutputNumberOfChannels, session.outputNumberOfChannels)
        let channels = reportedMax > 0 ? reportedMax : 2
        let sampleRate = session.sampleRate > 0 ? session.sampleRate : nil
        return AudioOutputRouteCapabilities(
            routeName: routeName,
            maxOutputChannels: channels,
            preferredSampleRate: sampleRate,
            supportsMultichannel: channels > 2
        )
        #elseif os(macOS)
        return macOSCurrentDefaultOutputCapabilities() ?? .stereo(routeName: "Mac Output")
        #else
        return .stereo()
        #endif
    }

    #if os(macOS)
    private static func macOSCurrentDefaultOutputCapabilities() -> AudioOutputRouteCapabilities? {
        var deviceID = AudioDeviceID(kAudioObjectUnknown)
        var size = UInt32(MemoryLayout<AudioDeviceID>.size)
        var defaultAddress = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDefaultOutputDevice,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        let status = AudioObjectGetPropertyData(
            AudioObjectID(kAudioObjectSystemObject),
            &defaultAddress,
            0,
            nil,
            &size,
            &deviceID
        )
        guard status == noErr, deviceID != AudioDeviceID(kAudioObjectUnknown) else {
            return nil
        }

        let name = macOSDeviceName(deviceID) ?? "Mac Output"
        let channels = max(1, macOSOutputChannelCount(deviceID) ?? 2)
        let sampleRate = macOSNominalSampleRate(deviceID)
        return AudioOutputRouteCapabilities(
            routeName: name,
            maxOutputChannels: channels,
            preferredSampleRate: sampleRate,
            supportsMultichannel: channels > 2
        )
    }

    private static func macOSDeviceName(_ deviceID: AudioDeviceID) -> String? {
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyDeviceNameCFString,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var unmanagedName: Unmanaged<CFString>?
        var size = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
        let status = AudioObjectGetPropertyData(deviceID, &address, 0, nil, &size, &unmanagedName)
        guard status == noErr, let cfName = unmanagedName?.takeRetainedValue() else { return nil }
        return cfName as String
    }

    private static func macOSOutputChannelCount(_ deviceID: AudioDeviceID) -> Int? {
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyStreamConfiguration,
            mScope: kAudioDevicePropertyScopeOutput,
            mElement: kAudioObjectPropertyElementMain
        )
        var dataSize: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(deviceID, &address, 0, nil, &dataSize) == noErr,
              dataSize > 0 else {
            return nil
        }
        let raw = UnsafeMutableRawPointer.allocate(
            byteCount: Int(dataSize),
            alignment: MemoryLayout<AudioBufferList>.alignment
        )
        defer { raw.deallocate() }
        guard AudioObjectGetPropertyData(deviceID, &address, 0, nil, &dataSize, raw) == noErr else {
            return nil
        }
        let bufferList = UnsafeMutableAudioBufferListPointer(raw.assumingMemoryBound(to: AudioBufferList.self))
        let total = bufferList.reduce(0) { $0 + Int($1.mNumberChannels) }
        return total > 0 ? total : nil
    }

    private static func macOSNominalSampleRate(_ deviceID: AudioDeviceID) -> Double? {
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyNominalSampleRate,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var rate: Float64 = 0
        var size = UInt32(MemoryLayout<Float64>.size)
        let status = AudioObjectGetPropertyData(deviceID, &address, 0, nil, &size, &rate)
        guard status == noErr, rate > 0 else { return nil }
        return rate
    }
    #endif
}

/// Specific reason a Jellyfin server denied or failed to provide a required transcode.
public enum TranscodingDenialReason: String, Codable, Equatable, Hashable, Sendable {
    case accountPermissionDenied
    case noCompatibleStream
    case transcodeURLMissing
}

/// Actionable streaming, transcoding denial, range validation, and mid-stream recovery errors.
/// Never includes raw server URLs, hostnames, or credentials.
public enum StreamingPlaybackError: Error, LocalizedError, Equatable, Sendable {
    case transcodingDenied(
        reason: TranscodingDenialReason,
        sourceFormat: String?,
        selectedQuality: StreamingQuality,
        canDirectPlayAtMaximum: Bool
    )
    case directPlayUnavailable(sourceFormat: String?)
    case streamInterrupted(attempts: Int, reason: String)
    case invalidRangeResponse(expectedOffset: Int64, statusCode: Int)

    public var errorDescription: String? {
        switch self {
        case let .transcodingDenied(reason, sourceFormat, selectedQuality, canDirectPlayAtMaximum):
            let formatLabel = sourceFormat?.uppercased() ?? String(localized: "this track")
            switch reason {
            case .accountPermissionDenied:
                if canDirectPlayAtMaximum && selectedQuality != .maximum {
                    return String(localized: "Transcoding is not enabled for your Jellyfin account, so \(formatLabel) cannot be transcoded to \(selectedQuality.title). Select Original in Playback Quality to play it directly, or ask your server administrator to enable audio transcoding.")
                }
                return String(localized: "Transcoding is not enabled for your Jellyfin account, and \(formatLabel) requires transcoding on this device. Ask your Jellyfin server administrator to enable audio transcoding for your user.")
            case .noCompatibleStream:
                if canDirectPlayAtMaximum && selectedQuality != .maximum {
                    return String(localized: "The Jellyfin server could not provide a \(selectedQuality.title) transcoded stream for \(formatLabel). Select Original in Playback Quality to play it directly, or check your account's transcoding permissions.")
                }
                return String(localized: "The Jellyfin server could not provide a compatible audio stream for \(formatLabel). Check that audio transcoding is permitted and configured on the server.")
            case .transcodeURLMissing:
                if canDirectPlayAtMaximum && selectedQuality != .maximum {
                    return String(localized: "The Jellyfin server declined to transcode \(formatLabel) for \(selectedQuality.title). Select Original in Playback Quality to play it directly, or ask your server administrator to allow audio transcoding.")
                }
                return String(localized: "The Jellyfin server did not provide a transcoded stream for \(formatLabel). Check that audio transcoding is permitted for your account.")
            }

        case let .directPlayUnavailable(sourceFormat):
            let formatLabel = sourceFormat?.uppercased() ?? String(localized: "this track")
            return String(localized: "Direct playback is unavailable for \(formatLabel) and no compatible transcoded stream was offered.")

        case let .streamInterrupted(attempts, _):
            if attempts > 0 {
                return "Audio stream was interrupted and could not recover after \(attempts) retry attempt\(attempts == 1 ? "" : "s"). Tap Retry to resume from your current position."
            }
            return String(localized: "Audio stream was interrupted due to a network error. Tap Retry to resume from your current position.")

        case let .invalidRangeResponse(_, statusCode):
            return String(localized: "The server returned an invalid byte-range response (HTTP \(statusCode)) while resuming the audio stream.")
        }
    }

    public var recoverySuggestion: String? {
        switch self {
        case let .transcodingDenied(reason, _, selectedQuality, canDirectPlayAtMaximum):
            let serverAction: String
            switch reason {
            case .accountPermissionDenied:
                serverAction = String(localized: "Ask your Jellyfin administrator to enable Audio Transcoding in Dashboard > Users > Playback.")
            case .noCompatibleStream, .transcodeURLMissing:
                serverAction = String(localized: "Ask your Jellyfin administrator to check the server's audio transcoding configuration and your playback permissions.")
            }
            if canDirectPlayAtMaximum && selectedQuality != .maximum {
                return "Select Original in Playback Quality for direct play. " + serverAction
            }
            return serverAction
        case .directPlayUnavailable:
            return String(localized: "Check that the media file is accessible on the server and that audio transcoding is enabled.")
        case .streamInterrupted:
            return String(localized: "Check your network connection and retry playback.")
        case .invalidRangeResponse:
            return String(localized: "Retry playback or check proxy/server HTTP byte-range configuration.")
        }
    }

    public var isRetryable: Bool {
        switch self {
        case .streamInterrupted: true
        case .transcodingDenied, .directPlayUnavailable, .invalidRangeResponse: false
        }
    }
}

/// Live progress indicator for bounded in-track stream recovery.
public enum StreamRecoveryState: Equatable, Hashable, Sendable {
    case recovering(attempt: Int, maxAttempts: Int, resumePosition: Double)
    case recovered(attempts: Int)
}

/// Structured, actionable playback failure surfaced on `PlaybackEngineSnapshot`.
public struct PlaybackFailureInfo: Equatable, Hashable, Sendable {
    public enum Kind: String, Equatable, Hashable, Sendable {
        case transcodingDenied
        case directPlayUnavailable
        case networkInterrupted
        case httpError
        case decodeError
        case engineError
        case unknown
    }

    public let kind: Kind
    public let message: String
    public let recoverySuggestion: String?
    public let isRetryable: Bool
    public let httpStatusCode: Int?
    public let resumePosition: Double
    public let canSwitchToMaximumForDirectPlay: Bool

    public var requiresAccountAttention: Bool {
        httpStatusCode == 401 || httpStatusCode == 403
    }

    public init(
        kind: Kind,
        message: String,
        recoverySuggestion: String? = nil,
        isRetryable: Bool = false,
        httpStatusCode: Int? = nil,
        resumePosition: Double = 0,
        canSwitchToMaximumForDirectPlay: Bool = false
    ) {
        self.kind = kind
        self.message = message
        self.recoverySuggestion = recoverySuggestion
        self.isRetryable = isRetryable
        self.httpStatusCode = httpStatusCode
        self.resumePosition = max(0, resumePosition)
        self.canSwitchToMaximumForDirectPlay = canSwitchToMaximumForDirectPlay
    }
}
