import Foundation

/// Metadata describing one of Toccata's six equalizer bands, aligned directly with
/// `EqualizerConfiguration.bandFrequencies`.
public struct EqualizerBandDescriptor: Identifiable, Hashable, Sendable {
    /// Per-band slider limits in decibels.
    public static let bandGainRange: ClosedRange<Double> = -12...12
    /// Toccata's preamp is independent of the per-band sliders.
    public static let preampGainRange: ClosedRange<Double> = -12...12
    /// Effective combined gain range enforced by `AudioPlaybackEngine` / `EqualizerConfiguration`.
    public static let effectiveEngineGainRange: ClosedRange<Double> = -24...12
    /// Step increment for band sliders in decibels.
    public static let bandStepDB: Double = 0.5
    /// Step increment for the preamp slider in decibels.
    public static let preampStepDB: Double = 0.5
    public static let areReferenceFrequenciesVerified = true

    public let index: Int
    public let frequencyHz: Float
    public let label: String
    public let shortLabel: String

    public var id: Int { index }

    public init(index: Int, frequencyHz: Float) {
        self.index = index
        self.frequencyHz = frequencyHz
        self.label = Self.formatFrequency(frequencyHz)
        self.shortLabel = Self.formatShortFrequency(frequencyHz)
    }

    /// All six bands derived from `EqualizerConfiguration.bandFrequencies` so UI, persistence,
    /// and `AudioPlaybackEngine` always agree on band count and center frequencies.
    public static let allBands: [EqualizerBandDescriptor] = EqualizerConfiguration.bandFrequencies
        .enumerated()
        .map { EqualizerBandDescriptor(index: $0.offset, frequencyHz: $0.element) }

    public static func formatFrequency(_ frequencyHz: Float) -> String {
        if frequencyHz >= 1000 {
            let kHz = frequencyHz / 1000
            if kHz.truncatingRemainder(dividingBy: 1) == 0 {
                return "\(Int(kHz)) kHz"
            }
            return String(format: "%.1f kHz", kHz)
        }
        return "\(Int(frequencyHz.rounded())) Hz"
    }

    public static func formatShortFrequency(_ frequencyHz: Float) -> String {
        if frequencyHz >= 1000 {
            let kHz = frequencyHz / 1000
            if kHz.truncatingRemainder(dividingBy: 1) == 0 {
                return "\(Int(kHz))k"
            }
            return String(format: "%.1fk", kHz)
        }
        return "\(Int(frequencyHz.rounded()))"
    }

    public static func formatGain(_ value: Double, locale: Locale = .current) -> String {
        let normalized = abs(value) < 0.05 ? 0.0 : value
        return String(format: "%+.1f", locale: locale, normalized)
    }

    public static func formatDB(_ value: Double) -> String {
        formatGain(value) + " dB"
    }

    public static func sanitizeBandGain(_ value: Double) -> Double {
        guard value.isFinite else { return 0 }
        return min(max(value, bandGainRange.lowerBound), bandGainRange.upperBound)
    }

    public static func sanitizePreampGain(_ value: Double) -> Double {
        guard value.isFinite else { return 0 }
        return min(max(value, preampGainRange.lowerBound), preampGainRange.upperBound)
    }

    public static func sanitizeBands(_ input: [Double]) -> [Double] {
        var result = EqualizerConfiguration.defaultBands
        for index in 0..<min(input.count, result.count) {
            result[index] = sanitizeBandGain(input[index])
        }
        return result
    }
}

/// A user-saved named equalizer preset storing the six band gains and preamp offset.
/// Jellyfin track gain normalization is intentionally kept independent of presets.
public struct EqualizerPreset: Identifiable, Hashable, Codable, Sendable {
    public let id: UUID
    public var name: String
    public var bands: [Double]
    public var gainDB: Double
    public var createdAt: Date
    public var updatedAt: Date

    public init(
        id: UUID = UUID(),
        name: String,
        bands: [Double] = EqualizerConfiguration.defaultBands,
        gainDB: Double = 0,
        createdAt: Date = Date(),
        updatedAt: Date = Date()
    ) {
        self.id = id
        self.name = name.trimmingCharacters(in: .whitespacesAndNewlines)
        self.bands = EqualizerBandDescriptor.sanitizeBands(bands)
        self.gainDB = EqualizerBandDescriptor.sanitizePreampGain(gainDB)
        self.createdAt = createdAt
        self.updatedAt = updatedAt
    }

    private enum CodingKeys: String, CodingKey {
        case id
        case name
        case bands
        case gainDB
        case createdAt
        case updatedAt
    }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let id = try container.decode(UUID.self, forKey: .id)
        let rawName = try container.decode(String.self, forKey: .name)
        let rawBands = try container.decodeIfPresent([Double].self, forKey: .bands) ?? EqualizerConfiguration.defaultBands
        let rawGainDB = try container.decodeIfPresent(Double.self, forKey: .gainDB) ?? 0
        let createdAt = try container.decodeIfPresent(Date.self, forKey: .createdAt) ?? Date(timeIntervalSince1970: 0)
        let updatedAt = try container.decodeIfPresent(Date.self, forKey: .updatedAt) ?? createdAt

        self.init(
            id: id,
            name: rawName,
            bands: rawBands,
            gainDB: rawGainDB,
            createdAt: createdAt,
            updatedAt: updatedAt
        )
    }
}

/// Actionable errors returned by equalizer preset CRUD and persistence operations.
public enum EqualizerPresetError: Error, LocalizedError, Equatable, Sendable {
    case emptyName
    case duplicateName(String)
    case presetNotFound(UUID)
    case persistenceFailed(String)

    public var errorDescription: String? {
        switch self {
        case .emptyName:
            return String(localized: "Enter a name for the equalizer preset.")
        case let .duplicateName(name):
            return String(localized: "A preset named \"\(name)\" already exists.")
        case .presetNotFound:
            return String(localized: "The selected equalizer preset could not be found.")
        case let .persistenceFailed(reason):
            return String(localized: "Could not save equalizer settings: \(reason)")
        }
    }
}

/// Complete persisted equalizer, gain normalization, and named-preset state.
///
/// Property names and types (`bands`, `eqEnabled`, `gainDB`, `useTrackNormalizationGain`)
/// intentionally match `MusicModel` for frictionless integration.
public struct EqualizerSettings: Hashable, Codable, Sendable {
    public static let currentSchemaVersion = 1

    public var schemaVersion: Int
    public var bands: [Double]
    public var eqEnabled: Bool
    public var gainDB: Double
    public var useTrackNormalizationGain: Bool
    public var presets: [EqualizerPreset]
    public var selectedPresetID: UUID?

    public static let `default` = EqualizerSettings(
        bands: EqualizerConfiguration.defaultBands,
        eqEnabled: false,
        gainDB: 0,
        useTrackNormalizationGain: false,
        presets: [],
        selectedPresetID: nil
    )

    public init(
        schemaVersion: Int = EqualizerSettings.currentSchemaVersion,
        bands: [Double] = EqualizerConfiguration.defaultBands,
        eqEnabled: Bool = false,
        gainDB: Double = 0,
        useTrackNormalizationGain: Bool = false,
        presets: [EqualizerPreset] = [],
        selectedPresetID: UUID? = nil
    ) {
        self.schemaVersion = max(1, schemaVersion)
        self.bands = EqualizerBandDescriptor.sanitizeBands(bands)
        self.eqEnabled = eqEnabled
        self.gainDB = EqualizerBandDescriptor.sanitizePreampGain(gainDB)
        self.useTrackNormalizationGain = useTrackNormalizationGain

        var seenIDs = Set<UUID>()
        var sanitizedPresets: [EqualizerPreset] = []
        for preset in presets {
            let trimmed = preset.name.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty, seenIDs.insert(preset.id).inserted else { continue }
            sanitizedPresets.append(
                EqualizerPreset(
                    id: preset.id,
                    name: trimmed,
                    bands: preset.bands,
                    gainDB: preset.gainDB,
                    createdAt: preset.createdAt,
                    updatedAt: preset.updatedAt
                )
            )
        }
        self.presets = sanitizedPresets

        if let selectedPresetID, sanitizedPresets.contains(where: { $0.id == selectedPresetID }) {
            self.selectedPresetID = selectedPresetID
        } else {
            self.selectedPresetID = nil
        }
    }

    private enum CodingKeys: String, CodingKey {
        case schemaVersion
        case bands
        case eqEnabled
        case gainDB
        case useTrackNormalizationGain
        case presets
        case selectedPresetID
    }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let version = try container.decodeIfPresent(Int.self, forKey: .schemaVersion) ?? Self.currentSchemaVersion
        let bands = try container.decodeIfPresent([Double].self, forKey: .bands)
        let eqEnabled = try container.decodeIfPresent(Bool.self, forKey: .eqEnabled) ?? false
        let gainDB = try container.decodeIfPresent(Double.self, forKey: .gainDB)
        let useTrackNormalizationGain = try container.decodeIfPresent(Bool.self, forKey: .useTrackNormalizationGain) ?? false
        let presets = try container.decodeIfPresent([EqualizerPreset].self, forKey: .presets) ?? []
        let selectedPresetID = try container.decodeIfPresent(UUID.self, forKey: .selectedPresetID)

        self.init(
            schemaVersion: version,
            bands: bands ?? EqualizerConfiguration.defaultBands,
            eqEnabled: eqEnabled,
            gainDB: gainDB ?? 0,
            useTrackNormalizationGain: useTrackNormalizationGain,
            presets: presets,
            selectedPresetID: selectedPresetID
        )
        if let selectedPreset {
            self.bands = bands == nil ? selectedPreset.bands : self.bands
            self.gainDB = gainDB == nil ? selectedPreset.gainDB : self.gainDB
        }
    }

    /// Currently selected preset, if `selectedPresetID` references an existing preset.
    public var selectedPreset: EqualizerPreset? {
        guard let selectedPresetID else { return nil }
        return presets.first(where: { $0.id == selectedPresetID })
    }

    /// `true` when a preset is selected and the live bands or preamp differ from the saved preset.
    public var isSelectedPresetModified: Bool {
        guard let preset = selectedPreset else { return false }
        return !Self.bandsEqual(bands, preset.bands) || abs(gainDB - preset.gainDB) > 1e-6
    }

    /// Unclamped combined gain (preamp + optional Jellyfin track normalization gain).
    public func rawEffectiveGainDB(trackNormalizationGainDB: Double?) -> Double {
        Self.rawEffectiveGainDB(
            preampGainDB: gainDB,
            useTrackNormalizationGain: useTrackNormalizationGain,
            trackNormalizationGainDB: trackNormalizationGainDB
        )
    }

    /// Combined gain clamped to `AudioPlaybackEngine`'s supported `[-24, +12]` dB range.
    public func effectiveGainDB(trackNormalizationGainDB: Double?) -> Double {
        Self.effectiveGainDB(
            preampGainDB: gainDB,
            useTrackNormalizationGain: useTrackNormalizationGain,
            trackNormalizationGainDB: trackNormalizationGainDB
        )
    }

    /// `true` when `preamp + trackNormalization` exceeds the engine's `[-24, +12]` dB clamp.
    public func isEffectiveGainClamped(trackNormalizationGainDB: Double?) -> Bool {
        let raw = rawEffectiveGainDB(trackNormalizationGainDB: trackNormalizationGainDB)
        let clamped = effectiveGainDB(trackNormalizationGainDB: trackNormalizationGainDB)
        return abs(raw - clamped) > 1e-6
    }

    /// Builds the `EqualizerConfiguration` to apply directly to `AudioPlaybackEngine`.
    /// Note that `gainDB` (including Jellyfin track normalization) is applied independently of `enabled`.
    public func engineConfiguration(trackNormalizationGainDB: Double?) -> EqualizerConfiguration {
        EqualizerConfiguration(
            enabled: eqEnabled,
            bands: bands,
            gainDB: effectiveGainDB(trackNormalizationGainDB: trackNormalizationGainDB)
        )
    }

    public static func rawEffectiveGainDB(
        preampGainDB: Double,
        useTrackNormalizationGain: Bool,
        trackNormalizationGainDB: Double?
    ) -> Double {
        let safePreamp = EqualizerBandDescriptor.sanitizePreampGain(preampGainDB)
        let normalization: Double
        if useTrackNormalizationGain, let trackGain = trackNormalizationGainDB, trackGain.isFinite {
            normalization = trackGain
        } else {
            normalization = 0
        }
        return safePreamp + normalization
    }

    public static func effectiveGainDB(
        preampGainDB: Double,
        useTrackNormalizationGain: Bool,
        trackNormalizationGainDB: Double?
    ) -> Double {
        let raw = rawEffectiveGainDB(
            preampGainDB: preampGainDB,
            useTrackNormalizationGain: useTrackNormalizationGain,
            trackNormalizationGainDB: trackNormalizationGainDB
        )
        let range = EqualizerBandDescriptor.effectiveEngineGainRange
        return min(max(raw, range.lowerBound), range.upperBound)
    }

    internal static func bandsEqual(_ lhs: [Double], _ rhs: [Double]) -> Bool {
        guard lhs.count == rhs.count else { return false }
        for index in lhs.indices {
            if abs(lhs[index] - rhs[index]) > 1e-6 {
                return false
            }
        }
        return true
    }
}
