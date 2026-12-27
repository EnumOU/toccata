import AVFAudio
import CryptoKit
import Foundation

/// Configuration for the bounded, account-scoped on-disk audio stream cache.
public struct StreamCacheConfiguration: Equatable, Hashable, Sendable {
    /// Default stream cache budget (512 MiB).
    public static let defaultMaxBytes: Int64 = 512 * 1024 * 1024

    /// Maximum total bytes kept on disk per account scope.
    public let maxBytes: Int64
    /// Maximum single cached entry size in bytes (clamped to `maxBytes`).
    public let maxEntryBytes: Int64

    public static let `default` = StreamCacheConfiguration()

    public init(
        maxBytes: Int64 = StreamCacheConfiguration.defaultMaxBytes,
        maxEntryBytes: Int64? = nil
    ) {
        let safeMax = max(0, maxBytes)
        self.maxBytes = safeMax
        if let maxEntryBytes {
            self.maxEntryBytes = min(safeMax, max(0, maxEntryBytes))
        } else {
            self.maxEntryBytes = safeMax
        }
    }
}

/// Serializable delivery class for cached stream variants.
public enum StreamCacheDelivery: String, Codable, Hashable, Sendable {
    case directStream
    case transcoded

    public init?(deliveryMethod: DeliveryMethod) {
        switch deliveryMethod {
        case .directStream:
            self = .directStream
        case .transcoded:
            self = .transcoded
        case .localFile, .unknown:
            return nil
        }
    }

    public var deliveryMethod: DeliveryMethod {
        switch self {
        case .directStream: .directStream
        case .transcoded: .transcoded
        }
    }
}

/// Quality and delivery identity of a cached stream file.
///
/// Intentionally excludes URLs, hostnames, server paths, and credentials so it can be
/// safely persisted in the local cache index.
public struct StreamCacheVariant: Codable, Hashable, Sendable {
    public let delivery: StreamCacheDelivery
    public let quality: StreamingQuality?
    public let codec: String?
    public let container: String?
    public let maxBitrate: Int?
    public let channels: Int?

    public init(
        delivery: StreamCacheDelivery,
        quality: StreamingQuality? = nil,
        codec: String? = nil,
        container: String? = nil,
        maxBitrate: Int? = nil,
        channels: Int? = nil
    ) {
        self.delivery = delivery
        self.quality = quality
        self.codec = Self.normalizeToken(codec)
        self.container = Self.normalizeToken(container)
        self.maxBitrate = maxBitrate.flatMap { $0 > 0 ? $0 : nil }
        self.channels = channels.flatMap { $0 > 0 ? $0 : nil }
    }

    public static func direct(
        container: String? = nil,
        codec: String? = nil,
        channels: Int? = nil
    ) -> StreamCacheVariant {
        StreamCacheVariant(
            delivery: .directStream,
            quality: .maximum,
            codec: codec,
            container: container,
            maxBitrate: nil,
            channels: channels
        )
    }

    public static func transcoded(
        quality: StreamingQuality? = nil,
        codec: String? = nil,
        container: String? = nil,
        maxBitrate: Int? = nil,
        channels: Int? = nil
    ) -> StreamCacheVariant {
        StreamCacheVariant(
            delivery: .transcoded,
            quality: quality,
            codec: codec,
            container: container,
            maxBitrate: maxBitrate ?? quality?.targetTranscodeBitrate,
            channels: channels
        )
    }

    /// Derives a cache variant from a negotiated `AudioStreamRequest`.
    public static func from(request: AudioStreamRequest) -> StreamCacheVariant {
        let effectiveDelivery: StreamCacheDelivery =
            (request.negotiatedMethod == .transcoded || request.requestedMode == .transcoded)
            ? .transcoded
            : .directStream

        switch effectiveDelivery {
        case .directStream:
            return .direct(
                container: request.sourceContainer,
                codec: request.sourceCodec,
                channels: request.sourceChannels ?? request.targetOutputChannels
            )
        case .transcoded:
            let effectiveBitrate: Int? = request.selectedQuality?.targetTranscodeBitrate
                ?? Self.extractAudioBitrate(from: request.url)
            return .transcoded(
                quality: request.selectedQuality,
                codec: request.negotiatedTranscodeCodec ?? request.sourceCodec,
                container: request.negotiatedTranscodeContainer ?? request.negotiatedTranscodeCodec,
                maxBitrate: effectiveBitrate,
                channels: request.targetOutputChannels ?? request.sourceChannels
            )
        }
    }

    /// Derives a cache variant from a `StreamSelectionPlan` and `JellyfinTrack`.
    public static func from(plan: StreamSelectionPlan, track: JellyfinTrack) -> StreamCacheVariant {
        switch plan.preferredDelivery {
        case .directStream:
            return .direct(
                container: track.container,
                codec: track.codec,
                channels: track.channels ?? plan.targetOutputChannels
            )
        case .transcoded:
            return .transcoded(
                quality: plan.selectedQuality,
                codec: plan.transcodeProfile.codec.rawValue,
                container: plan.transcodeProfile.codec.container,
                maxBitrate: plan.transcodeProfile.maxBitrate,
                channels: plan.transcodeProfile.maxChannels
            )
        case .localFile, .unknown:
            return .direct(container: track.container, codec: track.codec, channels: track.channels)
        }
    }

    /// Deterministic non-identifying string used to hash entries on disk.
    public var canonicalKey: String {
        switch delivery {
        case .directStream:
            return "direct"
        case .transcoded:
            let codecPart = codec ?? "any"
            let bitratePart = maxBitrate.map(String.init) ?? quality?.rawValue ?? "default"
            let channelsPart = channels.map(String.init) ?? "2"
            return "transcode|\(codecPart)|\(bitratePart)|\(channelsPart)"
        }
    }

    /// Ranking used to pick the highest-quality cached stream when multiple entries exist.
    public var qualityRank: Int {
        switch delivery {
        case .directStream:
            return Int.max
        case .transcoded:
            return maxBitrate ?? quality?.targetTranscodeBitrate ?? 0
        }
    }

    private static func normalizeToken(_ raw: String?) -> String? {
        guard let trimmed = raw?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(),
              !trimmed.isEmpty else {
            return nil
        }
        return trimmed
    }

    private static func extractAudioBitrate(from url: URL) -> Int? {
        guard let items = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems else {
            return nil
        }
        for item in items {
            let name = item.name.lowercased()
            if name == "audiobitrate" || name == "maxstreamingbitrate",
               let raw = item.value,
               let parsed = Int(raw),
               parsed > 0 {
                return parsed
            }
        }
        return nil
    }
}

/// Controls how cached streams are matched against a requested quality/delivery profile.
public enum StreamCacheReusePolicy: Hashable, Sendable {
    /// Quality-aware online reuse:
    /// - Reuses direct streams whenever direct play is requested or when the track is
    ///   direct-play eligible at Maximum (avoiding redundant transcode traffic for an
    ///   already-cached original file).
    /// - Reuses transcoded streams only when codec/channels are compatible and cached
    ///   bitrate meets or exceeds the requested ceiling.
    /// - Never silently downgrades a higher-quality request to a lower-quality cached file.
    case qualityAware

    /// Require the same delivery method, codec, channel count and bitrate.
    case exactVariant

    /// Offline-resilient reuse: prefers a quality-aware match, otherwise falls back to the
    /// highest-quality completed cached copy available for that track.
    case offlineBestAvailable
}

/// Metadata persisted for a single validated, completed cached audio stream.
/// Contains zero URLs, hostnames, or credentials.
public struct StreamCacheEntry: Identifiable, Codable, Hashable, Sendable {
    public let id: String
    public let trackID: String
    public let mediaSourceID: String?
    public let variant: StreamCacheVariant
    public let filename: String
    public let byteCount: Int64
    public let expectedContentLength: Int64?
    public let expectedDuration: Double?
    public let createdAt: Date
    public var lastAccessedAt: Date

    public init(
        id: String,
        trackID: String,
        mediaSourceID: String?,
        variant: StreamCacheVariant,
        filename: String,
        byteCount: Int64,
        expectedContentLength: Int64? = nil,
        expectedDuration: Double? = nil,
        createdAt: Date = Date(),
        lastAccessedAt: Date = Date()
    ) {
        self.id = id
        self.trackID = trackID
        self.mediaSourceID = mediaSourceID
        self.variant = variant
        self.filename = filename
        self.byteCount = byteCount
        self.expectedContentLength = expectedContentLength
        self.expectedDuration = expectedDuration
        self.createdAt = createdAt
        self.lastAccessedAt = lastAccessedAt
    }

    public static func makeID(
        trackID: String,
        mediaSourceID: String?,
        variant: StreamCacheVariant
    ) -> String {
        let normalizedTrack = trackID.trimmingCharacters(in: .whitespacesAndNewlines)
        let normalizedSource = mediaSourceID?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let material = "\(normalizedTrack)\u{0000}\(normalizedSource)\u{0000}\(variant.canonicalKey)"
        let digest = SHA256.hash(data: Data(material.utf8))
        return digest.map { String(format: "%02x", $0) }.joined()
    }
}

/// Summary statistics for an account's on-disk stream cache.
public struct StreamCacheStats: Equatable, Hashable, Sendable {
    public let scope: AccountScope
    public let entryCount: Int
    public let totalBytes: Int64
    public let maxBytes: Int64

    public init(
        scope: AccountScope,
        entryCount: Int,
        totalBytes: Int64,
        maxBytes: Int64
    ) {
        self.scope = scope
        self.entryCount = entryCount
        self.totalBytes = totalBytes
        self.maxBytes = maxBytes
    }

    public var isEmpty: Bool { entryCount == 0 || totalBytes == 0 }
}

/// Binding descriptor linking a live `AudioStreamRequest` to its stream-cache identity.
public struct StreamCacheRequestDescriptor: Hashable, Sendable {
    public let scope: AccountScope
    public let trackID: String
    public let mediaSourceID: String?
    public let variant: StreamCacheVariant
    public let expectedContentLength: Int64?
    public let expectedDuration: Double?
    public let preferredFileExtension: String?

    public init(
        scope: AccountScope,
        trackID: String,
        mediaSourceID: String? = nil,
        variant: StreamCacheVariant,
        expectedContentLength: Int64? = nil,
        expectedDuration: Double? = nil,
        preferredFileExtension: String? = nil
    ) {
        self.scope = scope
        self.trackID = trackID.trimmingCharacters(in: .whitespacesAndNewlines)
        let trimmedSource = mediaSourceID?.trimmingCharacters(in: .whitespacesAndNewlines)
        self.mediaSourceID = (trimmedSource?.isEmpty == false) ? trimmedSource : nil
        self.variant = variant
        self.expectedContentLength = expectedContentLength.flatMap { $0 > 0 ? $0 : nil }
        self.expectedDuration = expectedDuration.flatMap { $0 > 0 ? $0 : nil }
        self.preferredFileExtension = preferredFileExtension
    }

    public init(
        scope: AccountScope,
        track: JellyfinTrack,
        request: AudioStreamRequest
    ) {
        let variant = StreamCacheVariant.from(request: request)
        let preferredExt = StreamCacheFileExtension.resolve(
            contentType: nil,
            container: variant.delivery == .transcoded
                ? (request.negotiatedTranscodeContainer ?? request.negotiatedTranscodeCodec)
                : request.sourceContainer,
            codec: variant.delivery == .transcoded
                ? request.negotiatedTranscodeCodec
                : request.sourceCodec,
            url: request.url
        )
        let expectedLen: Int64? = variant.delivery == .directStream
            ? (request.expectedContentLength ?? track.sizeBytes)
            : request.expectedContentLength
        let expectedDur: Double? = request.expectedDuration ?? (track.durationSeconds > 0 ? track.durationSeconds : nil)
        self.init(
            scope: scope,
            trackID: track.id,
            mediaSourceID: track.mediaSourceID,
            variant: variant,
            expectedContentLength: expectedLen,
            expectedDuration: expectedDur,
            preferredFileExtension: preferredExt
        )
    }

    public var entryID: String {
        StreamCacheEntry.makeID(trackID: trackID, mediaSourceID: mediaSourceID, variant: variant)
    }
}

/// Resolves safe local audio file extensions so `AVAudioFile` opens cached streams reliably.
public enum StreamCacheFileExtension: Sendable {
    private static let supportedExtensions: [String] = [
        "flac", "m4a", "mp3", "aac", "wav", "aiff", "aif", "aifc", "caf", "mp4", "m4b"
    ]
    private static let supportedSet = Set(supportedExtensions)

    public static func resolve(
        contentType: String?,
        container: String?,
        codec: String?,
        url: URL? = nil,
        fallback: String = "dat"
    ) -> String {
        if let fromMime = AudioFileTypeHints.containerName(forContentType: contentType),
           supportedSet.contains(fromMime) {
            return fromMime
        }

        if let container {
            let aliases = container
                .lowercased()
                .split(separator: ",")
                .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            // Prefer native Apple audio extensions over generic video aliases like "mov".
            for preferred in ["m4a", "flac", "mp3", "aac", "wav", "aiff", "caf", "mp4", "m4b", "aif", "aifc"] {
                if aliases.contains(preferred) {
                    return preferred
                }
            }
            if aliases.contains("alac") { return "m4a" }
            if aliases.contains("adts") { return "aac" }
            if aliases.contains("wave") { return "wav" }
        }

        if let codec = codec?.lowercased().trimmingCharacters(in: .whitespacesAndNewlines) {
            switch codec {
            case "flac": return "flac"
            case "mp3", ".mp3", "mpeg": return "mp3"
            case "alac": return "m4a"
            case "aac", "aac_lc", "aac-lc", "mp4a", "aacp", "he-aac": return "aac"
            case "lpcm", "pcm": return "wav"
            default:
                if codec.hasPrefix("pcm_") { return "wav" }
            }
        }

        if let pathExt = url?.pathExtension.lowercased(),
           supportedSet.contains(pathExt) {
            return pathExt
        }

        return fallback
    }
}

/// Context passed to a `StreamCacheFileValidator` before a staging file is atomically published.
public struct StreamCacheValidationContext: Sendable {
    public let descriptor: StreamCacheRequestDescriptor
    public let stagingURL: URL
    public let bytesWritten: Int64
    public let httpContentLength: Int64?

    public init(
        descriptor: StreamCacheRequestDescriptor,
        stagingURL: URL,
        bytesWritten: Int64,
        httpContentLength: Int64?
    ) {
        self.descriptor = descriptor
        self.stagingURL = stagingURL
        self.bytesWritten = bytesWritten
        self.httpContentLength = httpContentLength
    }
}

/// Validates a fully streamed staging file before atomic promotion into the stream cache.
public protocol StreamCacheFileValidator: Sendable {
    func validate(_ context: StreamCacheValidationContext) -> Bool
}

/// Allow for imprecise catalog durations and codec padding in both cached and downloaded audio.
func hasSufficientAudioDuration(
    decoded: Double, expected: Double?, minimumRatio: Double = 0.90, threshold: Double = 2.0
) -> Bool {
    guard let expected, expected.isFinite, expected >= threshold else { return true }
    return decoded >= max(0, min(expected - 1.5, expected * minimumRatio))
}

/// Default production validator that checks exact byte counts when known and verifies
/// `AVAudioFile(forReading:)` can open and read a non-empty playable audio stream
/// (matching `LocalFileAudioDecoder`).
public struct AudioFileStreamCacheValidator: StreamCacheFileValidator, Sendable {
    /// Minimum fraction of `expectedDuration` required when `Content-Length` is omitted
    /// (for example, chunked HTTP transcodes) to guard against silent mid-stream truncation.
    public let minimumChunkedDurationRatio: Double
    /// Duration threshold (seconds) above which chunked duration completeness is checked.
    public let durationCheckThresholdSeconds: Double

    public init(
        minimumChunkedDurationRatio: Double = 0.90,
        durationCheckThresholdSeconds: Double = 2.0
    ) {
        self.minimumChunkedDurationRatio = minimumChunkedDurationRatio
        self.durationCheckThresholdSeconds = durationCheckThresholdSeconds
    }

    public func validate(_ context: StreamCacheValidationContext) -> Bool {
        guard context.bytesWritten > 0 else { return false }

        // If the server sent Content-Length, require an exact byte match.
        if let httpLength = context.httpContentLength, httpLength > 0 {
            guard context.bytesWritten == httpLength else { return false }
        }

        // For direct streams with known expected size, verify consistency.
        if context.descriptor.variant.delivery == .directStream,
           let expectedLength = context.descriptor.expectedContentLength,
           expectedLength > 0 {
            guard context.bytesWritten == expectedLength else { return false }
        }

        guard let file = try? AVAudioFile(forReading: context.stagingURL),
              file.length > 0,
              file.fileFormat.sampleRate > 0,
              file.fileFormat.channelCount > 0 else {
            return false
        }

        // When Content-Length was absent (chunked transcode), verify decoded duration isn't truncated.
        if context.httpContentLength == nil {
            return hasSufficientAudioDuration(
                decoded: Double(file.length) / file.fileFormat.sampleRate,
                expected: context.descriptor.expectedDuration,
                minimumRatio: minimumChunkedDurationRatio,
                threshold: durationCheckThresholdSeconds
            )
        }

        return true
    }
}
