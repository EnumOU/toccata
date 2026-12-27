import Foundation
import Observation

/// Persistence interface for device-owned equalizer settings and named user presets.
public protocol EqualizerSettingsPersisting: Sendable {
    func load() -> EqualizerSettings?
    func save(_ settings: EqualizerSettings) throws
    func reset()
}

/// `UserDefaults`-backed equalizer settings and preset store.
/// Device preferences (including EQ presets) stay local to the device per `IMPLEMENTATION_PLAN.md`.
public final class UserDefaultsEqualizerSettingsStore: EqualizerSettingsPersisting, @unchecked Sendable {
    public static let defaultStorageKey = "app.toccata.audio.equalizerSettings.v1"
    public static let shared = UserDefaultsEqualizerSettingsStore()

    private let defaults: UserDefaults
    private let storageKey: String
    private let lock = NSLock()

    public init(
        userDefaults: UserDefaults = .standard,
        storageKey: String = UserDefaultsEqualizerSettingsStore.defaultStorageKey
    ) {
        self.defaults = userDefaults
        self.storageKey = storageKey
    }

    public init?(
        suiteName: String,
        storageKey: String = UserDefaultsEqualizerSettingsStore.defaultStorageKey
    ) {
        guard let suite = UserDefaults(suiteName: suiteName) else { return nil }
        self.defaults = suite
        self.storageKey = storageKey
    }

    public func load() -> EqualizerSettings? {
        lock.withLock {
            guard let data = defaults.data(forKey: storageKey) else { return nil }
            let decoder = JSONDecoder()
            decoder.dateDecodingStrategy = .iso8601
            guard let decoded = try? decoder.decode(EqualizerSettings.self, from: data) else {
                return nil
            }
            return decoded
        }
    }

    public func save(_ settings: EqualizerSettings) throws {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        let data: Data
        do {
            data = try encoder.encode(settings)
        } catch {
            throw EqualizerPresetError.persistenceFailed(error.localizedDescription)
        }
        lock.withLock {
            defaults.set(data, forKey: storageKey)
        }
    }

    public func reset() {
        lock.withLock {
            defaults.removeObject(forKey: storageKey)
        }
    }
}

/// Thread-safe in-memory equalizer settings store for isolated unit tests and SwiftUI previews.
public final class InMemoryEqualizerSettingsStore: EqualizerSettingsPersisting, @unchecked Sendable {
    private let lock = NSLock()
    private var stored: EqualizerSettings?

    public init(initial: EqualizerSettings? = nil) {
        self.stored = initial
    }

    public func load() -> EqualizerSettings? {
        lock.withLock { stored }
    }

    public func save(_ settings: EqualizerSettings) throws {
        lock.withLock {
            stored = settings
        }
    }

    public func reset() {
        lock.withLock {
            stored = nil
        }
    }
}

/// Main-actor coordinator for persistent six-band EQ settings, Jellyfin track gain normalization,
/// named presets, and runtime application to `AudioPlaybackEngine`.
///
/// Owned by `MusicModel.equalizer` as the single source of truth for views and playback:
/// 1. Restores persisted settings on init via `EqualizerSettingsController(store:)`.
/// 2. Notifies `onSettingsChanged` on every control or preset mutation so `MusicModel` applies
///    the updated `EqualizerConfiguration` (combined with the active track's normalization gain)
///    to `AudioPlaybackEngine`.
@MainActor @Observable
public final class EqualizerSettingsController {
    @ObservationIgnored public let store: any EqualizerSettingsPersisting
    @ObservationIgnored private let nowProvider: @MainActor () -> Date

    /// Current persisted snapshot of all EQ controls and named presets.
    public private(set) var settings: EqualizerSettings

    /// Non-fatal persistence error surfaced for UI display when a write fails.
    public private(set) var lastPersistenceError: String?

    /// Invoked on the main actor whenever `settings` changes (control edit, preset select/save/update/delete, reset).
    @ObservationIgnored public var onSettingsChanged: (@MainActor (EqualizerSettings) -> Void)?

    public init(
        store: any EqualizerSettingsPersisting = UserDefaultsEqualizerSettingsStore.shared,
        now: @escaping @MainActor () -> Date = Date.init
    ) {
        self.store = store
        self.nowProvider = now
        self.settings = store.load() ?? .default
    }

    // MARK: - Convenience Accessors (aligned with MusicModel property names & types)

    public var bands: [Double] { settings.bands }
    public var eqEnabled: Bool { settings.eqEnabled }
    public var gainDB: Double { settings.gainDB }
    public var useTrackNormalizationGain: Bool { settings.useTrackNormalizationGain }
    public var presets: [EqualizerPreset] { settings.presets }
    public var selectedPresetID: UUID? { settings.selectedPresetID }
    public var selectedPreset: EqualizerPreset? { settings.selectedPreset }
    public var isSelectedPresetModified: Bool { settings.isSelectedPresetModified }

    // MARK: - Reload & Persistence Sync

    /// Reloads persisted settings from `store` (falling back to `.default` if nothing is saved).
    @discardableResult
    public func reloadFromStore() -> EqualizerSettings {
        let loaded = store.load() ?? .default
        settings = loaded
        lastPersistenceError = nil
        onSettingsChanged?(loaded)
        return loaded
    }

    public func setBands(_ bands: [Double]) {
        let sanitized = EqualizerBandDescriptor.sanitizeBands(bands)
        guard !EqualizerSettings.bandsEqual(settings.bands, sanitized) else { return }
        var next = settings
        next.bands = sanitized
        commitBestEffort(next)
    }

    public func setBand(at index: Int, gainDB: Double) {
        guard settings.bands.indices.contains(index) else { return }
        let sanitized = EqualizerBandDescriptor.sanitizeBandGain(gainDB)
        guard abs(settings.bands[index] - sanitized) > 1e-6 else { return }
        var next = settings
        next.bands[index] = sanitized
        commitBestEffort(next)
    }

    public func setEQEnabled(_ enabled: Bool) {
        guard settings.eqEnabled != enabled else { return }
        var next = settings
        next.eqEnabled = enabled
        commitBestEffort(next)
    }

    public func setGainDB(_ gainDB: Double) {
        let sanitized = EqualizerBandDescriptor.sanitizePreampGain(gainDB)
        guard abs(settings.gainDB - sanitized) > 1e-6 else { return }
        var next = settings
        next.gainDB = sanitized
        commitBestEffort(next)
    }

    public func setUseTrackNormalizationGain(_ enabled: Bool) {
        guard settings.useTrackNormalizationGain != enabled else { return }
        var next = settings
        next.useTrackNormalizationGain = enabled
        commitBestEffort(next)
    }

    /// Resets the six EQ bands and preamp to 0 dB and clears the active preset selection.
    /// Saved presets remain intact, and track normalization / EQ enablement remain independent unless requested.
    public func resetToFlat(
        disableEqualizer: Bool = false,
        preserveNormalizationSetting: Bool = true
    ) {
        var next = settings
        next.bands = EqualizerConfiguration.defaultBands
        next.gainDB = 0
        next.selectedPresetID = nil
        if disableEqualizer {
            next.eqEnabled = false
        }
        if !preserveNormalizationSetting {
            next.useTrackNormalizationGain = false
        }
        commitBestEffort(next)
    }

    /// Clears persisted storage and returns in-memory state to `.default`.
    public func resetAllPersistedData() {
        store.reset()
        settings = .default
        lastPersistenceError = nil
        onSettingsChanged?(settings)
    }

    // MARK: - Named Presets CRUD

    /// Saves a new named preset using `bands`/`gainDB` (or current active values if omitted),
    /// selects it, and persists immediately.
    @discardableResult
    public func saveNewPreset(
        named rawName: String,
        bands overrideBands: [Double]? = nil,
        gainDB overrideGainDB: Double? = nil
    ) throws -> EqualizerPreset {
        let name = try validatedPresetName(rawName, excludingID: nil)
        let timestamp = nowProvider()
        let preset = EqualizerPreset(
            id: UUID(),
            name: name,
            bands: overrideBands ?? settings.bands,
            gainDB: overrideGainDB ?? settings.gainDB,
            createdAt: timestamp,
            updatedAt: timestamp
        )

        var next = settings
        next.presets.append(preset)
        next.selectedPresetID = preset.id
        next.bands = preset.bands
        next.gainDB = preset.gainDB
        try commitThrowing(next)
        return preset
    }

    /// Selects an existing named preset, applying its bands and preamp gain while keeping
    /// `eqEnabled` (unless `enableEqualizer` is `true`) and `useTrackNormalizationGain` independent.
    @discardableResult
    public func selectPreset(
        id: UUID,
        enableEqualizer: Bool = false
    ) throws -> EqualizerPreset {
        guard let preset = settings.presets.first(where: { $0.id == id }) else {
            throw EqualizerPresetError.presetNotFound(id)
        }
        var next = settings
        next.selectedPresetID = preset.id
        next.bands = preset.bands
        next.gainDB = preset.gainDB
        if enableEqualizer {
            next.eqEnabled = true
        }
        try commitThrowing(next)
        return preset
    }

    /// Updates an existing preset's name, bands, and/or preamp gain.
    /// For the selected preset, only explicitly updated or captured levels are applied live.
    @discardableResult
    public func updatePreset(
        id: UUID,
        name rawName: String? = nil,
        bands overrideBands: [Double]? = nil,
        gainDB overrideGainDB: Double? = nil,
        captureCurrentControls: Bool = false
    ) throws -> EqualizerPreset {
        guard let index = settings.presets.firstIndex(where: { $0.id == id }) else {
            throw EqualizerPresetError.presetNotFound(id)
        }

        var updated = settings.presets[index]
        if let rawName {
            updated.name = try validatedPresetName(rawName, excludingID: id)
        }
        if let overrideBands {
            updated.bands = EqualizerBandDescriptor.sanitizeBands(overrideBands)
        } else if captureCurrentControls {
            updated.bands = settings.bands
        }
        if let overrideGainDB {
            updated.gainDB = EqualizerBandDescriptor.sanitizePreampGain(overrideGainDB)
        } else if captureCurrentControls {
            updated.gainDB = settings.gainDB
        }
        updated.updatedAt = nowProvider()

        var next = settings
        next.presets[index] = updated
        if next.selectedPresetID == id {
            if overrideBands != nil || captureCurrentControls {
                next.bands = updated.bands
            }
            if overrideGainDB != nil || captureCurrentControls {
                next.gainDB = updated.gainDB
            }
        }
        try commitThrowing(next)
        return updated
    }

    /// Deletes a saved preset. If it was currently selected, `selectedPresetID` becomes `nil`
    /// while live `bands`, `gainDB`, `eqEnabled`, and `useTrackNormalizationGain` remain unchanged.
    public func deletePreset(id: UUID) throws {
        guard let index = settings.presets.firstIndex(where: { $0.id == id }) else {
            throw EqualizerPresetError.presetNotFound(id)
        }
        var next = settings
        next.presets.remove(at: index)
        if next.selectedPresetID == id {
            next.selectedPresetID = nil
        }
        try commitThrowing(next)
    }

    /// Detaches the active preset selection without changing live bands or gain.
    public func clearSelectedPreset() {
        guard settings.selectedPresetID != nil else { return }
        var next = settings
        next.selectedPresetID = nil
        commitBestEffort(next)
    }

    // MARK: - Runtime Audio Engine Application

    /// Computes the engine configuration for the current settings and active track's Jellyfin gain metadata.
    public func engineConfiguration(trackNormalizationGainDB: Double?) -> EqualizerConfiguration {
        settings.engineConfiguration(trackNormalizationGainDB: trackNormalizationGainDB)
    }

    /// Computes the effective gain (preamp + optional Jellyfin track normalization, clamped to engine bounds).
    public func effectiveGainDB(trackNormalizationGainDB: Double?) -> Double {
        settings.effectiveGainDB(trackNormalizationGainDB: trackNormalizationGainDB)
    }

    /// `true` when `preamp + trackNormalization` exceeds the engine's `[-24, +12]` dB clamp.
    public func isEffectiveGainClamped(trackNormalizationGainDB: Double?) -> Bool {
        settings.isEffectiveGainClamped(trackNormalizationGainDB: trackNormalizationGainDB)
    }

    /// Applies the current EQ and gain normalization state to `engine` atomically.
    public func apply(to engine: AudioPlaybackEngine, trackNormalizationGainDB: Double?) {
        Self.apply(settings, to: engine, trackNormalizationGainDB: trackNormalizationGainDB)
    }

    /// Pure static helper to apply any `EqualizerSettings` snapshot to `AudioPlaybackEngine`.
    public static func apply(
        _ settings: EqualizerSettings,
        to engine: AudioPlaybackEngine,
        trackNormalizationGainDB: Double?
    ) {
        engine.setEqualizer(settings.engineConfiguration(trackNormalizationGainDB: trackNormalizationGainDB))
    }

    // MARK: - Internal Helpers

    private func validatedPresetName(_ rawName: String, excludingID: UUID?) throws -> String {
        let trimmed = rawName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            throw EqualizerPresetError.emptyName
        }
        let duplicate = settings.presets.first { existing in
            if let excludingID, existing.id == excludingID { return false }
            return existing.name.compare(trimmed, options: [.caseInsensitive, .diacriticInsensitive]) == .orderedSame
        }
        if duplicate != nil {
            throw EqualizerPresetError.duplicateName(trimmed)
        }
        return trimmed
    }

    private func commitThrowing(_ next: EqualizerSettings) throws {
        try store.save(next)
        settings = next
        lastPersistenceError = nil
        onSettingsChanged?(next)
    }

    private func commitBestEffort(_ next: EqualizerSettings) {
        settings = next
        do {
            try store.save(next)
            lastPersistenceError = nil
        } catch {
            lastPersistenceError = error.localizedDescription
        }
        onSettingsChanged?(next)
    }
}
