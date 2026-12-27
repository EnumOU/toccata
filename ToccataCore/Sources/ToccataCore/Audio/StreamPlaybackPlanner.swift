import Foundation

/// Audio formats natively eligible for direct play on Apple platforms via Toccata's CoreAudio pipeline.
public enum DirectPlayCodec: String, CaseIterable, Hashable, Sendable {
    case flac
    case mp3
    case aac
    case alac
    case pcm

    public var displayName: String {
        switch self {
        case .flac: "FLAC"
        case .mp3: "MP3"
        case .aac: "AAC"
        case .alac: "ALAC"
        case .pcm: "PCM"
        }
    }

    public var isLossless: Bool {
        switch self {
        case .flac, .alac, .pcm: true
        case .mp3, .aac: false
        }
    }

    /// Supported sample rate range (Hz) for native CoreAudio decoding and AVAudioEngine playback.
    public var supportedSampleRateRange: ClosedRange<Int> {
        switch self {
        case .flac, .alac, .pcm: 8_000...192_000
        case .aac: 8_000...96_000
        case .mp3: 8_000...48_000
        }
    }

    /// Maximum supported channel count for native decoding.
    public var maxSupportedChannels: Int {
        switch self {
        case .mp3: 2
        case .flac, .alac, .aac, .pcm: 8
        }
    }

    /// Detects a natively direct-playable codec from Jellyfin container and/or codec metadata.
    /// Returns `nil` for incompatible formats (e.g., WMA, Ogg Vorbis/Opus, DSD, AC3/DTS) or
    /// when both container and codec are unknown.
    public static func detect(container: String?, codec: String?) -> DirectPlayCodec? {
        let normalizedCodec = codec?
            .lowercased()
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let containerAliases: Set<String> = Set(
            (container ?? "")
                .lowercased()
                .split(separator: ",")
                .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
                .filter { !$0.isEmpty }
        )

        // Explicitly reject containers that Apple CoreAudio cannot reliably direct-stream over HTTP.
        let incompatibleContainers: Set<String> = [
            "wma", "asf", "ogg", "oga", "opus", "webm", "mkv", "mka",
            "matroska", "ape", "wv", "mpc", "dsf", "dff", "ac3", "dts"
        ]
        if !containerAliases.isEmpty && !containerAliases.isDisjoint(with: incompatibleContainers) {
            // Only reject if none of the aliases are native Apple containers (avoids false positives on weird aliases).
            let nativeContainers: Set<String> = ["flac", "mp3", "aac", "adts", "m4a", "mp4", "m4b", "alac", "wav", "wave", "aiff", "aif", "aifc", "caf"]
            if containerAliases.isDisjoint(with: nativeContainers) {
                return nil
            }
        }

        if let normalizedCodec, !normalizedCodec.isEmpty {
            switch normalizedCodec {
            case "flac":
                return containerAliases.isEmpty || containerAliases.contains("flac") ? .flac : nil
            case "mp3", ".mp3", "mp3float", "mpeg":
                return containerAliases.isEmpty || containerAliases.contains("mp3") || containerAliases.contains("mpeg") ? .mp3 : nil
            case "aac", "aac_lc", "aac-lc", "mp4a", "aacp", "he-aac", "heaac", "aac_eld":
                let aacContainers: Set<String> = ["m4a", "mp4", "m4b", "aac", "adts", "mov", "caf"]
                return containerAliases.isEmpty || !containerAliases.isDisjoint(with: aacContainers) ? .aac : nil
            case "alac":
                let alacContainers: Set<String> = ["m4a", "mp4", "m4b", "alac", "mov", "caf"]
                return containerAliases.isEmpty || !containerAliases.isDisjoint(with: alacContainers) ? .alac : nil
            default:
                if normalizedCodec == "lpcm" || normalizedCodec == "pcm" || normalizedCodec.hasPrefix("pcm_") {
                    let pcmContainers: Set<String> = ["wav", "wave", "aiff", "aif", "aifc", "caf"]
                    return containerAliases.isEmpty || !containerAliases.isDisjoint(with: pcmContainers) ? .pcm : nil
                }
                // Explicit non-native codec (e.g., wmav2, vorbis, opus, ac3, eac3, dts, dsd_lsbf, ape, wavpack).
                return nil
            }
        }

        // Codec missing: infer only from unambiguous single-codec containers.
        if containerAliases.contains("flac") { return .flac }
        if containerAliases.contains("mp3") { return .mp3 }
        if containerAliases.contains("aac") || containerAliases.contains("adts") { return .aac }
        if containerAliases.contains("alac") { return .alac }
        if !containerAliases.isDisjoint(with: ["wav", "wave", "aiff", "aif", "aifc"]) { return .pcm }
        return nil
    }

    /// Returns `true` if the container could hold a native codec (such as `m4a`/`mp4` when codec metadata is missing)
    /// and should be evaluated by Jellyfin's `PlaybackInfo` with our strict `DirectPlayProfiles`.
    public static func isAmbiguousNativeContainer(container: String?, codec: String?) -> Bool {
        let hasCodec = !(codec?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ?? true)
        guard !hasCodec else { return false }
        let aliases = Set(
            (container ?? "")
                .lowercased()
                .split(separator: ",")
                .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
                .filter { !$0.isEmpty }
        )
        if aliases.isEmpty { return true }
        return !aliases.isDisjoint(with: ["m4a", "mp4", "m4b", "caf"])
    }
}

/// Reason a track requires server-side transcoding instead of direct play.
public enum TranscodeReason: Equatable, Hashable, Sendable {
    case qualityBitrateLimit(sourceBitrate: Int?, maxBitrate: Int)
    case unsupportedFormat(codec: String?, container: String?)
    case unsupportedSampleRate(sampleRate: Int, maxSupported: Int)
    case unsupportedChannelCount(channels: Int, maxSupported: Int)
    case multichannelDirectPlayDisabled(channels: Int)

    public var summary: String {
        switch self {
        case let .qualityBitrateLimit(sourceBitrate, maxBitrate):
            let limitKbps = maxBitrate / 1000
            if let sourceBitrate, sourceBitrate > 0 {
                return "Source bitrate (\(sourceBitrate / 1000) kbps) exceeds \(limitKbps) kbps quality limit."
            }
            return "Lossless source exceeds \(limitKbps) kbps quality limit."
        case let .unsupportedFormat(codec, container):
            let label = (codec ?? container ?? "unknown").uppercased()
            return "Format \(label) is not eligible for direct play on this device."
        case let .unsupportedSampleRate(sampleRate, maxSupported):
            return "Sample rate \(sampleRate) Hz exceeds native direct-play limit (\(maxSupported) Hz)."
        case let .unsupportedChannelCount(channels, maxSupported):
            return "Channel count (\(channels) ch) exceeds native direct-play limit (\(maxSupported) ch)."
        case let .multichannelDirectPlayDisabled(channels):
            return "Multichannel direct play is disabled for \(channels)-channel audio."
        }
    }
}

/// Outcome of evaluating a track's direct-play eligibility under the user's quality setting and output route.
public enum DirectPlayEligibility: Equatable, Hashable, Sendable {
    case eligible(codec: DirectPlayCodec?, reason: String)
    case requiresTranscode(reason: TranscodeReason)

    public var isEligible: Bool {
        if case .eligible = self { return true }
        return false
    }
}

/// Deterministic delivery plan produced for a track, streaming quality setting, network class, and output route.
public struct StreamSelectionPlan: Equatable, Hashable, Sendable {
    public let selectedQuality: StreamingQuality
    public let networkClass: StreamingNetworkClass
    public let route: AudioOutputRouteCapabilities
    public let eligibility: DirectPlayEligibility
    public let preferredDelivery: DeliveryMethod
    public let maxStreamingBitrate: Int?
    public let targetOutputChannels: Int
    public let preservesMultichannel: Bool
    public let transcodeProfile: TranscodeProfile
    public let fallbackTranscodeProfile: TranscodeProfile
    public let directPlayEligibleAtMaximum: Bool
    public let allowMultichannelDirectPlay: Bool
    public let notes: [String]

    public init(
        selectedQuality: StreamingQuality,
        networkClass: StreamingNetworkClass,
        route: AudioOutputRouteCapabilities,
        eligibility: DirectPlayEligibility,
        preferredDelivery: DeliveryMethod,
        maxStreamingBitrate: Int?,
        targetOutputChannels: Int,
        preservesMultichannel: Bool,
        transcodeProfile: TranscodeProfile,
        fallbackTranscodeProfile: TranscodeProfile,
        directPlayEligibleAtMaximum: Bool,
        allowMultichannelDirectPlay: Bool = true,
        notes: [String]
    ) {
        self.selectedQuality = selectedQuality
        self.networkClass = networkClass
        self.route = route
        self.eligibility = eligibility
        self.preferredDelivery = preferredDelivery
        self.maxStreamingBitrate = maxStreamingBitrate
        self.targetOutputChannels = targetOutputChannels
        self.preservesMultichannel = preservesMultichannel
        self.transcodeProfile = transcodeProfile
        self.fallbackTranscodeProfile = fallbackTranscodeProfile
        self.directPlayEligibleAtMaximum = directPlayEligibleAtMaximum
        self.allowMultichannelDirectPlay = allowMultichannelDirectPlay
        self.notes = notes
    }
}

/// Evaluates direct-play eligibility and compatible transcode profiles for Jellyfin tracks
/// based on streaming quality settings, track format metadata, and output route capabilities.
public enum StreamPlaybackPlanner: Sendable {
    public static func plan(
        track: JellyfinTrack,
        settings: StreamingQualitySettings,
        route: AudioOutputRouteCapabilities = .stereo(),
        network: StreamingNetworkClass = .wifi
    ) -> StreamSelectionPlan {
        let quality = settings.effectiveQuality(for: network)
        return plan(
            track: track,
            quality: quality,
            route: route,
            network: network,
            preferredTranscodeCodec: settings.preferredTranscodeCodec,
            allowMultichannelDirectPlay: settings.allowMultichannelDirectPlay
        )
    }

    public static func plan(
        track: JellyfinTrack,
        quality: StreamingQuality,
        route: AudioOutputRouteCapabilities = .stereo(),
        network: StreamingNetworkClass = .wifi,
        preferredTranscodeCodec: TranscodeAudioCodec = .aac,
        allowMultichannelDirectPlay: Bool = true
    ) -> StreamSelectionPlan {
        var notes: [String] = []
        let sourceChannels = max(1, track.channels ?? 2)

        // Compute target output channel count for this track and route.
        let preservesMultichannel: Bool
        let targetOutputChannels: Int
        if sourceChannels > 2 {
            if route.supportsMultichannel && allowMultichannelDirectPlay {
                targetOutputChannels = min(sourceChannels, min(route.maxOutputChannels, 8))
                preservesMultichannel = targetOutputChannels > 2
            } else {
                targetOutputChannels = min(2, route.maxOutputChannels)
                preservesMultichannel = false
            }
        } else {
            targetOutputChannels = min(sourceChannels, route.maxOutputChannels)
            preservesMultichannel = false
        }

        // Build primary and fallback compatible transcode profiles.
        let transcodeBitrate = quality.targetTranscodeBitrate
        // AAC can deliver up to 5.1 over Jellyfin HTTP. MP3 delivers up to stereo.
        let aacChannels = min(targetOutputChannels, 6)
        let mp3Channels = min(targetOutputChannels, 2)
        let fallbackCodec: TranscodeAudioCodec = preferredTranscodeCodec == .aac ? .mp3 : .aac
        let transcodeProfile = TranscodeProfile(
            codec: preferredTranscodeCodec,
            maxBitrate: transcodeBitrate,
            maxChannels: preferredTranscodeCodec == .aac ? aacChannels : mp3Channels
        )
        let fallbackTranscodeProfile = TranscodeProfile(
            codec: fallbackCodec,
            maxBitrate: transcodeBitrate,
            maxChannels: fallbackCodec == .aac ? aacChannels : mp3Channels
        )

        // 1. Evaluate format, sample rate, and channel compatibility independent of bitrate cap.
        let detectedCodec = DirectPlayCodec.detect(container: track.container, codec: track.codec)
        let ambiguousNative = detectedCodec == nil
            && DirectPlayCodec.isAmbiguousNativeContainer(container: track.container, codec: track.codec)

        var formatRejection: TranscodeReason?
        if let detectedCodec {
            if let sampleRate = track.sampleRate, sampleRate > 0,
               !detectedCodec.supportedSampleRateRange.contains(sampleRate) {
                formatRejection = .unsupportedSampleRate(
                    sampleRate: sampleRate,
                    maxSupported: detectedCodec.supportedSampleRateRange.upperBound
                )
            } else if let channels = track.channels, channels > detectedCodec.maxSupportedChannels {
                formatRejection = .unsupportedChannelCount(
                    channels: channels,
                    maxSupported: detectedCodec.maxSupportedChannels
                )
            }
        } else if !ambiguousNative {
            formatRejection = .unsupportedFormat(codec: track.codec, container: track.container)
        }

        if formatRejection == nil && sourceChannels > 2 && !allowMultichannelDirectPlay {
            formatRejection = .multichannelDirectPlayDisabled(channels: sourceChannels)
        }

        let directPlayEligibleAtMaximum = (formatRejection == nil)

        // 2. Apply bitrate ceiling if a non-maximum quality tier is selected.
        let eligibility: DirectPlayEligibility
        if let rejection = formatRejection {
            eligibility = .requiresTranscode(reason: rejection)
            notes.append(rejection.summary)
        } else if let maxBitrate = quality.maxBitrate {
            if let sourceBitrate = track.bitrate, sourceBitrate > 0 {
                if sourceBitrate > maxBitrate {
                    let reason = TranscodeReason.qualityBitrateLimit(sourceBitrate: sourceBitrate, maxBitrate: maxBitrate)
                    eligibility = .requiresTranscode(reason: reason)
                    notes.append(reason.summary)
                } else {
                    let codecName = detectedCodec?.displayName ?? "eligible source"
                    let reason = "Direct-play eligible (\(codecName) at \(sourceBitrate / 1000) kbps fits within \(quality.title))."
                    eligibility = .eligible(codec: detectedCodec, reason: reason)
                    notes.append(reason)
                }
            } else if let detectedCodec, detectedCodec.isLossless {
                let reason = TranscodeReason.qualityBitrateLimit(sourceBitrate: nil, maxBitrate: maxBitrate)
                eligibility = .requiresTranscode(reason: reason)
                notes.append(reason.summary)
            } else {
                // Unknown bitrate on lossy/ambiguous source: let Jellyfin PlaybackInfo enforce MaxStreamingBitrate.
                let reason = "Direct-play candidate subject to server bitrate check (\(quality.title))."
                eligibility = .eligible(codec: detectedCodec, reason: reason)
                notes.append(reason)
            }
        } else {
            let codecName = detectedCodec?.displayName ?? "compatible audio"
            let reason = "Direct-play eligible (\(codecName) at \(quality.title))."
            eligibility = .eligible(codec: detectedCodec, reason: reason)
            notes.append(reason)
        }

        // Record route and multichannel note.
        if sourceChannels > 2 {
            if preservesMultichannel {
                notes.append("Multichannel output preserved (\(sourceChannels) ch -> \(targetOutputChannels) ch on \(route.routeName)).")
            } else if eligibility.isEligible {
                notes.append("Multichannel direct stream (\(sourceChannels) ch) downmixed to \(targetOutputChannels) ch for \(route.routeName).")
            } else {
                notes.append("Requesting \(transcodeProfile.maxChannels)-channel \(transcodeProfile.codec.displayName) transcode for \(route.routeName).")
            }
        }

        let preferredDelivery: DeliveryMethod = eligibility.isEligible ? .directStream : .transcoded

        return StreamSelectionPlan(
            selectedQuality: quality,
            networkClass: network,
            route: route,
            eligibility: eligibility,
            preferredDelivery: preferredDelivery,
            maxStreamingBitrate: quality.maxBitrate,
            targetOutputChannels: targetOutputChannels,
            preservesMultichannel: preservesMultichannel,
            transcodeProfile: transcodeProfile,
            fallbackTranscodeProfile: fallbackTranscodeProfile,
            directPlayEligibleAtMaximum: directPlayEligibleAtMaximum,
            allowMultichannelDirectPlay: allowMultichannelDirectPlay,
            notes: notes
        )
    }
}
