import AVFAudio
import Foundation
import Testing
@testable import ToccataCore

// MARK: - Deterministic Signal Synthesis & Spectral Measurement Helpers

private enum EqualizerSignalHelper {
    /// Writes a 32-bit float WAV file containing the sum of equal-amplitude sine tones.
    /// Using 32-bit float PCM eliminates quantization noise even at -18 dB attenuation.
    static func writeMultiToneWAV(
        to url: URL,
        sampleRate: Double = 44_100,
        channels: Int = 2,
        frameCount: Int,
        frequencies: [Double],
        amplitudePerTone: Float = 0.1
    ) throws {
        guard let format = AVAudioFormat(
            commonFormat: .pcmFormatFloat32,
            sampleRate: sampleRate,
            channels: AVAudioChannelCount(channels),
            interleaved: false
        ) else {
            throw AudioPlaybackError.invalidFile("Unable to create float PCM format")
        }

        let settings: [String: Any] = [
            AVFormatIDKey: kAudioFormatLinearPCM,
            AVSampleRateKey: sampleRate,
            AVNumberOfChannelsKey: channels,
            AVLinearPCMBitDepthKey: 32,
            AVLinearPCMIsFloatKey: true,
            AVLinearPCMIsBigEndianKey: false,
            AVLinearPCMIsNonInterleaved: false
        ]

        let file = try AVAudioFile(
            forWriting: url,
            settings: settings,
            commonFormat: .pcmFormatFloat32,
            interleaved: false
        )
        guard let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(frameCount)),
              let channelData = buffer.floatChannelData else {
            throw AudioPlaybackError.invalidFile("Unable to allocate PCM buffer")
        }
        buffer.frameLength = AVAudioFrameCount(frameCount)

        let omega = frequencies.map { 2.0 * Double.pi * $0 / sampleRate }
        for frame in 0..<frameCount {
            var sample = 0.0
            for w in omega {
                sample += sin(w * Double(frame)) * Double(amplitudePerTone)
            }
            let floatSample = Float(sample)
            for ch in 0..<channels {
                channelData[ch][frame] = floatSample
            }
        }
        try file.write(from: buffer)
    }

    static func rms(of samples: [Float]) -> Double {
        guard !samples.isEmpty else { return 0 }
        var sumSq = 0.0
        for s in samples {
            let v = Double(s)
            sumSq += v * v
        }
        return sqrt(sumSq / Double(samples.count))
    }

    /// Computes exact single-frequency DFT magnitude (Hann-windowed) at `targetFrequency` Hz.
    static func toneMagnitude(
        in samples: [Float],
        sampleRate: Double,
        targetFrequency: Double
    ) -> Double {
        let count = samples.count
        guard count > 0 else { return 0 }
        let twoPiOverN = 2.0 * Double.pi / Double(count)
        let omega = 2.0 * Double.pi * targetFrequency / sampleRate
        var real = 0.0
        var imag = 0.0
        var windowSum = 0.0
        for i in 0..<count {
            let w = 0.5 * (1.0 - cos(twoPiOverN * Double(i)))
            let x = Double(samples[i]) * w
            let angle = omega * Double(i)
            real += x * cos(angle)
            imag -= x * sin(angle)
            windowSum += w
        }
        guard windowSum > 0 else { return 0 }
        return 2.0 * hypot(real, imag) / windowSum
    }

    static func ratioToDB(_ ratio: Double) -> Double {
        guard ratio > 1e-12 else { return -240 }
        return 20.0 * log10(ratio)
    }

    static func renderSteadyState(
        engine: AudioPlaybackEngine,
        settleFrames: Int = 8_192,
        measureFrames: Int = 8_192,
        sliceSize: AVAudioFrameCount = 4_096
    ) throws -> [Float] {
        var toSettle = settleFrames
        while toSettle > 0 {
            let chunk = AVAudioFrameCount(min(Int(sliceSize), toSettle))
            let buf = try engine.renderOffline(frames: chunk)
            let got = Int(buf.frameLength)
            if got == 0 { break }
            toSettle -= got
        }

        var samples: [Float] = []
        samples.reserveCapacity(measureFrames)
        var remaining = measureFrames
        while remaining > 0 {
            let chunk = AVAudioFrameCount(min(Int(sliceSize), remaining))
            let buf = try engine.renderOffline(frames: chunk)
            let got = Int(buf.frameLength)
            guard got > 0, let ptr = buf.floatChannelData?[0] else { break }
            samples.append(contentsOf: UnsafeBufferPointer(start: ptr, count: got))
            remaining -= got
        }
        return samples
    }
}

private struct SpectralProbe {
    let rms: Double
    let mag60Hz: Double
    let mag1kHz: Double
    let mag15kHz: Double

    init(samples: [Float], sampleRate: Double = 44_100) {
        self.rms = EqualizerSignalHelper.rms(of: samples)
        self.mag60Hz = EqualizerSignalHelper.toneMagnitude(in: samples, sampleRate: sampleRate, targetFrequency: 60)
        self.mag1kHz = EqualizerSignalHelper.toneMagnitude(in: samples, sampleRate: sampleRate, targetFrequency: 1_000)
        self.mag15kHz = EqualizerSignalHelper.toneMagnitude(in: samples, sampleRate: sampleRate, targetFrequency: 15_000)
    }
}

// MARK: - Test Suite

@Suite("Equalizer, Jellyfin Gain Normalization & Persistent Presets")
struct EqualizerAndNormalizationTests {

    // MARK: - Model, Band Metadata & Clamping

    @Test("Six band descriptors align with AudioPlaybackEngine and clamp invalid inputs")
    func bandDescriptorsAndSanitization() {
        let descriptors = EqualizerBandDescriptor.allBands
        let reference: [Float] = [60, 150, 400, 1_000, 4_000, 15_000]
        #expect(EqualizerConfiguration.bandFrequencies == reference)
        #expect(EqualizerProfile.engineAlignedNonFlat.bands.map(\.frequency) == reference)
        #expect(descriptors.map(\.frequencyHz) == reference)
        #expect(descriptors.map(\.label) == ["60 Hz", "150 Hz", "400 Hz", "1 kHz", "4 kHz", "15 kHz"])
        #expect(descriptors.map(\.shortLabel) == ["60", "150", "400", "1k", "4k", "15k"])
        #expect(EqualizerBandDescriptor.areReferenceFrequenciesVerified)
        #expect(EqualizerBandDescriptor.bandGainRange == -12.0...12.0)
        #expect(EqualizerBandDescriptor.formatGain(1.5, locale: Locale(identifier: "de_DE")) == "+1,5")
        #expect(EqualizerBandDescriptor.formatGain(-0.02, locale: Locale(identifier: "en_US")) == "+0.0")
        #expect(EqualizerConfiguration.normalizedBands([-13, 13, -12, 12, 0, .nan]) == [-12, 12, -12, 12, 0, 0])

        // Sanitizes out-of-range, short, extra, and non-finite inputs.
        let sanitizedShort = EqualizerBandDescriptor.sanitizeBands([20, -25, .nan, .infinity])
        #expect(sanitizedShort == [12, -12, 0, 0, 0, 0])

        let sanitizedLong = EqualizerBandDescriptor.sanitizeBands([1, 2, 3, 4, 5, 6, 7, 8])
        #expect(sanitizedLong == [1, 2, 3, 4, 5, 6])

        // Effective gain combines preamp and track normalization independently and clamps to [-24, +12].
        let off = EqualizerSettings(bands: [6, 0, 0, 0, 0, 0], eqEnabled: false, gainDB: 2.0, useTrackNormalizationGain: false)
        #expect(off.effectiveGainDB(trackNormalizationGainDB: -5.0) == 2.0)

        let on = EqualizerSettings(bands: [6, 0, 0, 0, 0, 0], eqEnabled: false, gainDB: 2.0, useTrackNormalizationGain: true)
        #expect(on.effectiveGainDB(trackNormalizationGainDB: -5.0) == -3.0)
        #expect(on.effectiveGainDB(trackNormalizationGainDB: nil) == 2.0)
        #expect(on.effectiveGainDB(trackNormalizationGainDB: .nan) == 2.0)
        #expect(on.effectiveGainDB(trackNormalizationGainDB: -.infinity) == 2.0)
        #expect(on.isEffectiveGainClamped(trackNormalizationGainDB: -5.0) == false)

        let highClamped = EqualizerSettings(gainDB: 10.0, useTrackNormalizationGain: true)
        #expect(highClamped.rawEffectiveGainDB(trackNormalizationGainDB: 6.0) == 16.0)
        #expect(highClamped.effectiveGainDB(trackNormalizationGainDB: 6.0) == 12.0)
        #expect(highClamped.isEffectiveGainClamped(trackNormalizationGainDB: 6.0) == true)

        let lowClamped = EqualizerSettings(gainDB: -12.0, useTrackNormalizationGain: true)
        #expect(lowClamped.rawEffectiveGainDB(trackNormalizationGainDB: -18.0) == -30.0)
        #expect(lowClamped.effectiveGainDB(trackNormalizationGainDB: -18.0) == -24.0)
        #expect(lowClamped.isEffectiveGainClamped(trackNormalizationGainDB: -18.0) == true)
    }

    // MARK: - Preset CRUD & Persistence

    @Test("Named presets support save, select, modify, update, rename, delete, and validation")
    @MainActor
    func presetCRUDLifecycle() throws {
        let store = InMemoryEqualizerSettingsStore()
        var currentTime = Date(timeIntervalSince1970: 1_700_000_000)
        let controller = EqualizerSettingsController(store: store, now: { currentTime })

        #expect(controller.settings == .default)
        #expect(controller.presets.isEmpty)

        // Reject empty / whitespace-only names.
        #expect(throws: EqualizerPresetError.emptyName) {
            try controller.saveNewPreset(named: "   ")
        }

        // Configure live state and save first preset.
        controller.setEQEnabled(true)
        controller.setUseTrackNormalizationGain(true)
        controller.setBands([5, 3, 0, -1, 2, 4])
        controller.setGainDB(-1.5)

        let warm = try controller.saveNewPreset(named: "  Warm Headphones  ")
        #expect(warm.name == "Warm Headphones")
        #expect(warm.bands == [5, 3, 0, -1, 2, 4])
        #expect(warm.gainDB == -1.5)
        #expect(controller.selectedPresetID == warm.id)
        #expect(controller.isSelectedPresetModified == false)

        // Reject case-insensitive duplicates.
        #expect(throws: EqualizerPresetError.duplicateName("warm headphones")) {
            try controller.saveNewPreset(named: "warm headphones")
        }

        // Save second preset.
        currentTime = currentTime.addingTimeInterval(60)
        let vocal = try controller.saveNewPreset(
            named: "Vocal Clarity",
            bands: [-2, 0, 2, 4, 3, 1],
            gainDB: -0.5
        )
        #expect(controller.presets.count == 2)
        #expect(controller.selectedPresetID == vocal.id)
        #expect(controller.bands == [-2, 0, 2, 4, 3, 1])
        #expect(controller.gainDB == -0.5)
        // Normalization toggle stays independent of preset saves/selections.
        #expect(controller.useTrackNormalizationGain == true)

        // Select first preset while EQ is disabled -> keeps EQ disabled and normalization unchanged.
        controller.setEQEnabled(false)
        let reselected = try controller.selectPreset(id: warm.id)
        #expect(reselected.id == warm.id)
        #expect(controller.selectedPresetID == warm.id)
        #expect(controller.bands == warm.bands)
        #expect(controller.gainDB == warm.gainDB)
        #expect(controller.eqEnabled == false)
        #expect(controller.useTrackNormalizationGain == true)

        // Modifying a band flags the selected preset as modified.
        controller.setBand(at: 0, gainDB: 7.0)
        #expect(controller.isSelectedPresetModified == true)

        // Updating the preset saves the new levels and clears the modified flag.
        currentTime = currentTime.addingTimeInterval(60)
        let updatedWarm = try controller.updatePreset(id: warm.id, captureCurrentControls: true)
        #expect(updatedWarm.bands[0] == 7.0)
        #expect(updatedWarm.updatedAt == currentTime)
        #expect(controller.isSelectedPresetModified == false)

        // Renaming allows case change on the same preset, but rejects collisions with other presets.
        let renamedWarm = try controller.updatePreset(id: warm.id, name: "WARM HEADPHONES")
        #expect(renamedWarm.name == "WARM HEADPHONES")
        #expect(throws: EqualizerPresetError.duplicateName("Vocal Clarity")) {
            try controller.updatePreset(id: warm.id, name: "Vocal Clarity")
        }

        // Deleting a non-selected preset keeps current selection intact.
        try controller.deletePreset(id: vocal.id)
        #expect(controller.presets.count == 1)
        #expect(controller.selectedPresetID == warm.id)

        // Deleting the selected preset clears selectedPresetID while keeping active controls intact.
        let bandsBeforeDelete = controller.bands
        let gainBeforeDelete = controller.gainDB
        try controller.deletePreset(id: warm.id)
        #expect(controller.presets.isEmpty)
        #expect(controller.selectedPresetID == nil)
        #expect(controller.bands == bandsBeforeDelete)
        #expect(controller.gainDB == gainBeforeDelete)
        #expect(controller.useTrackNormalizationGain == true)

        // Reset to flat zeroes bands & preamp while keeping normalization and saved presets intact.
        _ = try controller.saveNewPreset(named: "Keep Me", bands: [1, 2, 3, 4, 5, 6], gainDB: -2)
        controller.resetToFlat(disableEqualizer: false, preserveNormalizationSetting: true)
        #expect(controller.bands == EqualizerConfiguration.defaultBands)
        #expect(controller.gainDB == 0)
        #expect(controller.selectedPresetID == nil)
        #expect(controller.presets.count == 1)
        #expect(controller.useTrackNormalizationGain == true)
    }

    @Test("Renaming the selected preset preserves modified live bands and preamp across relaunch")
    @MainActor
    func renamePreservesLiveEdits() throws {
        let suiteName = "app.toccata.tests.eq.rename.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let controller = EqualizerSettingsController(store: UserDefaultsEqualizerSettingsStore(userDefaults: defaults))
        controller.setEQEnabled(true)
        controller.setUseTrackNormalizationGain(true)
        let saved = try controller.saveNewPreset(named: "Studio", bands: [2, 1, 0, 0, 0, 0], gainDB: -1)
        controller.setBand(at: 0, gainDB: 5.5)
        controller.setGainDB(-3.5)
        let configuration = controller.engineConfiguration(trackNormalizationGainDB: -6)

        var notifiedConfiguration: EqualizerConfiguration?
        controller.onSettingsChanged = {
            notifiedConfiguration = $0.engineConfiguration(trackNormalizationGainDB: -6)
        }
        try controller.updatePreset(id: saved.id, name: "Headphones")
        #expect(notifiedConfiguration == configuration)

        let restored = EqualizerSettingsController(store: UserDefaultsEqualizerSettingsStore(userDefaults: defaults))
        #expect(restored.selectedPresetID == saved.id)
        #expect(restored.selectedPreset?.name == "Headphones")
        #expect(restored.selectedPreset?.bands == saved.bands)
        #expect(restored.selectedPreset?.gainDB == saved.gainDB)
        #expect(restored.isSelectedPresetModified)
        #expect(restored.engineConfiguration(trackNormalizationGainDB: -6) == configuration)

        try restored.selectPreset(id: saved.id)
        #expect(restored.bands == saved.bands)
        #expect(restored.gainDB == saved.gainDB)
        #expect(!restored.isSelectedPresetModified)
    }

    @Test("UserDefaults store persists settings, presets, and selected preset across relaunches and recovers from corrupt data")
    @MainActor
    func userDefaultsPersistenceAndRecovery() throws {
        let suiteName = "app.toccata.tests.eq.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suiteName))
        defaults.removePersistentDomain(forName: suiteName)
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let storeA = UserDefaultsEqualizerSettingsStore(userDefaults: defaults)
        let controllerA = EqualizerSettingsController(store: storeA)
        controllerA.setEQEnabled(true)
        controllerA.setUseTrackNormalizationGain(true)
        let p1 = try controllerA.saveNewPreset(named: "Studio", bands: [2, 1, 0, -1, 1, 2], gainDB: -1.0)
        let p2 = try controllerA.saveNewPreset(named: "Late Night", bands: [-4, -2, 0, 2, 1, -2], gainDB: -3.0)
        try controllerA.selectPreset(id: p1.id)

        // Simulate relaunch with a brand-new store & controller reading the same UserDefaults suite.
        let storeB = UserDefaultsEqualizerSettingsStore(userDefaults: defaults)
        let controllerB = EqualizerSettingsController(store: storeB)
        #expect(controllerB.eqEnabled == true)
        #expect(controllerB.useTrackNormalizationGain == true)
        #expect(controllerB.bands == [2, 1, 0, -1, 1, 2])
        #expect(controllerB.gainDB == -1.0)
        #expect(controllerB.selectedPresetID == p1.id)
        #expect(controllerB.presets.map(\.id) == [p1.id, p2.id])
        #expect(controllerB.presets.map(\.name) == ["Studio", "Late Night"])

        // Corrupt JSON payload gracefully falls back to `.default`.
        defaults.set(Data("{not valid json".utf8), forKey: UserDefaultsEqualizerSettingsStore.defaultStorageKey)
        let controllerC = EqualizerSettingsController(store: UserDefaultsEqualizerSettingsStore(userDefaults: defaults))
        #expect(controllerC.settings == .default)

        // Dangling selectedPresetID and out-of-range values are sanitized on load.
        let messyJSON = """
        {
          "schemaVersion": 1,
          "bands": [99, -99, 1.5],
          "eqEnabled": true,
          "gainDB": 50,
          "useTrackNormalizationGain": true,
          "presets": [],
          "selectedPresetID": "\(UUID().uuidString)"
        }
        """
        defaults.set(Data(messyJSON.utf8), forKey: UserDefaultsEqualizerSettingsStore.defaultStorageKey)
        let controllerD = EqualizerSettingsController(store: UserDefaultsEqualizerSettingsStore(userDefaults: defaults))
        #expect(controllerD.bands == [12, -12, 1.5, 0, 0, 0])
        #expect(controllerD.gainDB == 12)
        #expect(controllerD.eqEnabled == true)
        #expect(controllerD.useTrackNormalizationGain == true)
        #expect(controllerD.selectedPresetID == nil)
    }

    @Test("Missing live levels restore from a valid selected preset")
    func partialSettingsRestore() throws {
        let id = UUID()
        let payload = """
        {
          "bands": [0, 0, 0, 0, 0, 0],
          "selectedPresetID": "\(id.uuidString)",
          "presets": [{
            "id": "\(id.uuidString)",
            "name": "Studio",
            "bands": [2, 1, 0, 0, 0, 0],
            "gainDB": -3.5
          }]
        }
        """
        let settings = try JSONDecoder().decode(EqualizerSettings.self, from: Data(payload.utf8))
        #expect(settings.selectedPresetID == id)
        #expect(settings.bands == EqualizerConfiguration.defaultBands)
        #expect(settings.gainDB == -3.5)
        #expect(settings.isSelectedPresetModified)
    }

    // MARK: - Actual AudioPlaybackEngine Offline Rendering Verification

    @Test("Offline AudioPlaybackEngine verifies known signal with Jellyfin gain metadata: both off, gain alone (EQ disabled), EQ alone, and both together")
    @MainActor
    func engineOfflineMatrixWithJellyfinGainMetadata() async throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("toccata-issue12-matrix-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let signalURL = dir.appendingPathComponent("multitone.wav")
        try EqualizerSignalHelper.writeMultiToneWAV(
            to: signalURL,
            sampleRate: 44_100,
            channels: 2,
            frameCount: 32_768,
            frequencies: [60, 1_000, 15_000],
            amplitudePerTone: 0.1
        )

        // Known track carrying Jellyfin NormalizationGain metadata (-6.0 dB).
        let track = JellyfinTrack(
            id: "jf-norm-1",
            title: "Multi-Tone Calibration",
            artist: "Toccata Tests",
            albumID: "alb-cal",
            albumTitle: "Calibration",
            durationSeconds: 32_768.0 / 44_100.0,
            normalizationGainDB: -6.0
        )

        func measure(settings: EqualizerSettings, trackGain: Double?) async throws -> SpectralProbe {
            let engine = AudioPlaybackEngine(initialSampleRate: 44_100, initialChannels: 2)
            defer { engine.stop() }
            try engine.enableOfflineRendering(sampleRate: 44_100, channels: 2, maxFramesPerSlice: 4_096)
            engine.setVolume(1.0)
            EqualizerSettingsController.apply(settings, to: engine, trackNormalizationGainDB: trackGain)

            try await engine.loadForOfflineRendering(
                trackID: track.id,
                source: .localFile(url: signalURL, title: track.title)
            )
            let samples = try EqualizerSignalHelper.renderSteadyState(engine: engine)
            return SpectralProbe(samples: samples, sampleRate: 44_100)
        }

        let nonFlatBands: [Double] = [6, 0, 0, -6, 0, 6]

        // 0. True flat unity reference (all zero bands, EQ disabled, normalization off).
        let unity = try await measure(
            settings: EqualizerSettings(bands: [0, 0, 0, 0, 0, 0], eqEnabled: false, gainDB: 0, useTrackNormalizationGain: false),
            trackGain: track.normalizationGainDB
        )
        #expect(unity.mag60Hz > 0.08 && unity.mag60Hz < 0.12)
        #expect(unity.mag1kHz > 0.08 && unity.mag1kHz < 0.12)
        #expect(unity.mag15kHz > 0.08 && unity.mag15kHz < 0.12)

        // 1. Both effects OFF — even with non-zero bands stored AND Jellyfin gain metadata present.
        let bothOff = try await measure(
            settings: EqualizerSettings(bands: nonFlatBands, eqEnabled: false, gainDB: 0, useTrackNormalizationGain: false),
            trackGain: track.normalizationGainDB
        )
        #expect(abs(EqualizerSignalHelper.ratioToDB(bothOff.mag60Hz / unity.mag60Hz)) < 0.2)
        #expect(abs(EqualizerSignalHelper.ratioToDB(bothOff.mag1kHz / unity.mag1kHz)) < 0.2)
        #expect(abs(EqualizerSignalHelper.ratioToDB(bothOff.mag15kHz / unity.mag15kHz)) < 0.2)
        #expect(abs(EqualizerSignalHelper.ratioToDB(bothOff.rms / unity.rms)) < 0.2)

        // 2. Jellyfin gain normalization ALONE (EQ disabled, non-zero bands stored).
        // Explicitly verifies that AudioPlaybackEngine still applies globalGain when EQ bands are bypassed.
        let gainOnlyNeg = try await measure(
            settings: EqualizerSettings(bands: nonFlatBands, eqEnabled: false, gainDB: 0, useTrackNormalizationGain: true),
            trackGain: track.normalizationGainDB // -6.0 dB
        )
        let neg60DB = EqualizerSignalHelper.ratioToDB(gainOnlyNeg.mag60Hz / unity.mag60Hz)
        let neg1kDB = EqualizerSignalHelper.ratioToDB(gainOnlyNeg.mag1kHz / unity.mag1kHz)
        let neg15kDB = EqualizerSignalHelper.ratioToDB(gainOnlyNeg.mag15kHz / unity.mag15kHz)
        let negRMSDB = EqualizerSignalHelper.ratioToDB(gainOnlyNeg.rms / unity.rms)
        #expect(abs(neg60DB - (-6.0)) < 0.4)
        #expect(abs(neg1kDB - (-6.0)) < 0.4)
        #expect(abs(neg15kDB - (-6.0)) < 0.4)
        #expect(abs(negRMSDB - (-6.0)) < 0.4)
        // Flat across frequencies (proving non-zero EQ bands remained bypassed).
        #expect(abs(neg60DB - neg1kDB) < 0.25)
        #expect(abs(neg15kDB - neg1kDB) < 0.25)

        // Also verify positive track normalization gain (+4.0 dB) with EQ disabled and non-zero bands.
        let gainOnlyPos = try await measure(
            settings: EqualizerSettings(bands: nonFlatBands, eqEnabled: false, gainDB: 0, useTrackNormalizationGain: true),
            trackGain: 4.0
        )
        #expect(abs(EqualizerSignalHelper.ratioToDB(gainOnlyPos.rms / unity.rms) - 4.0) < 0.4)
        #expect(abs(EqualizerSignalHelper.ratioToDB(gainOnlyPos.mag60Hz / unity.mag60Hz) - 4.0) < 0.4)
        #expect(abs(EqualizerSignalHelper.ratioToDB(gainOnlyPos.mag15kHz / unity.mag15kHz) - 4.0) < 0.4)

        // Also verify preamp (-2 dB) + track normalization (-4 dB) = -6 dB with EQ disabled.
        let preampPlusNorm = try await measure(
            settings: EqualizerSettings(bands: nonFlatBands, eqEnabled: false, gainDB: -2.0, useTrackNormalizationGain: true),
            trackGain: -4.0
        )
        #expect(abs(EqualizerSignalHelper.ratioToDB(preampPlusNorm.rms / unity.rms) - (-6.0)) < 0.4)

        // 3. EQ ALONE (normalization OFF even though track has -6.0 dB metadata).
        let eqOnly = try await measure(
            settings: EqualizerSettings(bands: nonFlatBands, eqEnabled: true, gainDB: 0, useTrackNormalizationGain: false),
            trackGain: track.normalizationGainDB
        )
        let eq60DB = EqualizerSignalHelper.ratioToDB(eqOnly.mag60Hz / unity.mag60Hz)
        let eq1kDB = EqualizerSignalHelper.ratioToDB(eqOnly.mag1kHz / unity.mag1kHz)
        let eq15kDB = EqualizerSignalHelper.ratioToDB(eqOnly.mag15kHz / unity.mag15kHz)
        #expect(abs(eq60DB - 6.0) < 1.0)
        #expect(abs(eq1kDB - (-6.0)) < 1.0)
        #expect(abs(eq15kDB - 6.0) < 1.0)

        // 4. BOTH EQ AND Jellyfin track normalization enabled together.
        let bothOn = try await measure(
            settings: EqualizerSettings(bands: nonFlatBands, eqEnabled: true, gainDB: 0, useTrackNormalizationGain: true),
            trackGain: track.normalizationGainDB
        )
        let both60DB = EqualizerSignalHelper.ratioToDB(bothOn.mag60Hz / unity.mag60Hz)
        let both1kDB = EqualizerSignalHelper.ratioToDB(bothOn.mag1kHz / unity.mag1kHz)
        let both15kDB = EqualizerSignalHelper.ratioToDB(bothOn.mag15kHz / unity.mag15kHz)
        #expect(abs(both60DB - 0.0) < 1.0)
        #expect(abs(both1kDB - (-12.0)) < 1.0)
        #expect(abs(both15kDB - 0.0) < 1.0)

        // Relative to EQ-alone, enabling -6.0 dB track normalization shifts all tones down by -6.0 dB.
        #expect(abs(EqualizerSignalHelper.ratioToDB(bothOn.mag60Hz / eqOnly.mag60Hz) - (-6.0)) < 0.4)
        #expect(abs(EqualizerSignalHelper.ratioToDB(bothOn.mag1kHz / eqOnly.mag1kHz) - (-6.0)) < 0.4)
        #expect(abs(EqualizerSignalHelper.ratioToDB(bothOn.mag15kHz / eqOnly.mag15kHz) - (-6.0)) < 0.4)
    }

    @Test("All six EQ bands apply the requested gain at their centers, including both slider limits",
          arguments: [44_100.0, 48_000.0])
    @MainActor
    func allSixBandsIndividuallyVerified(sampleRate: Double) async throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("toccata-issue12-sixbands-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        for band in EqualizerBandDescriptor.allBands {
            let freq = Double(band.frequencyHz)
            let url = dir.appendingPathComponent("tone-\(Int(freq)).wav")
            try EqualizerSignalHelper.writeMultiToneWAV(
                to: url,
                sampleRate: sampleRate,
                channels: 2,
                frameCount: 32_768,
                frequencies: [freq],
                amplitudePerTone: 0.15
            )

            func renderTone(gain: Double) async throws -> Double {
                var bands = EqualizerConfiguration.defaultBands
                bands[band.index] = gain
                let engine = AudioPlaybackEngine(initialSampleRate: sampleRate, initialChannels: 2)
                defer { engine.stop() }
                try engine.enableOfflineRendering(sampleRate: sampleRate, channels: 2, maxFramesPerSlice: 4_096)
                engine.setVolume(1.0)
                EqualizerSettingsController.apply(
                    EqualizerSettings(bands: bands, eqEnabled: true, gainDB: 0, useTrackNormalizationGain: false),
                    to: engine,
                    trackNormalizationGainDB: nil
                )
                try await engine.loadForOfflineRendering(
                    trackID: "band-\(band.index)",
                    source: .localFile(url: url, title: band.label)
                )
                let samples = try EqualizerSignalHelper.renderSteadyState(engine: engine)
                return EqualizerSignalHelper.toneMagnitude(in: samples, sampleRate: sampleRate, targetFrequency: freq)
            }

            let flatMag = try await renderTone(gain: 0)
            try #require(flatMag > 0.14)
            for gain in [-12.0, 6.0, 12.0] {
                let adjusted = try await renderTone(gain: gain)
                let deltaDB = EqualizerSignalHelper.ratioToDB(adjusted / flatMag)
                #expect(abs(deltaDB - gain) < 1.2, "Band \(band.label) expected \(gain) dB, measured \(deltaDB) dB")
            }
        }
    }

    @Test("Switching presets during active playback and relaunching restores settings and identical rendered audio")
    @MainActor
    func livePresetSwitchAndRelaunchAudioVerification() async throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("toccata-issue12-relaunch-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let signalURL = dir.appendingPathComponent("continuous-multitone.wav")
        // 3 seconds at 44.1 kHz gives ample room to switch presets mid-stream on one active engine.
        try EqualizerSignalHelper.writeMultiToneWAV(
            to: signalURL,
            sampleRate: 44_100,
            channels: 2,
            frameCount: 132_300,
            frequencies: [60, 1_000, 15_000],
            amplitudePerTone: 0.1
        )

        let suiteName = "app.toccata.tests.eq.relaunch.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suiteName))
        defaults.removePersistentDomain(forName: suiteName)
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let trackNormalizationDB = -3.0

        // Launch 1: create two presets, enable EQ + Jellyfin track normalization, and switch mid-playback.
        let controller1 = EqualizerSettingsController(store: UserDefaultsEqualizerSettingsStore(userDefaults: defaults))
        controller1.setEQEnabled(true)
        controller1.setUseTrackNormalizationGain(true)

        let bassBoost = try controller1.saveNewPreset(
            named: "Bass Boost",
            bands: [6, 3, 0, 0, 0, -3],
            gainDB: -1.5
        )
        let trebleLift = try controller1.saveNewPreset(
            named: "Treble Lift",
            bands: [-6, 0, 0, 0, 3, 6],
            gainDB: 1.5
        )

        try controller1.selectPreset(id: bassBoost.id)

        let preRelaunchPresetBProbe: SpectralProbe
        do {
            let engine1 = AudioPlaybackEngine(initialSampleRate: 44_100, initialChannels: 2)
            defer { engine1.stop() }
            try engine1.enableOfflineRendering(sampleRate: 44_100, channels: 2, maxFramesPerSlice: 4_096)
            engine1.setVolume(1.0)
            controller1.apply(to: engine1, trackNormalizationGainDB: trackNormalizationDB)
            controller1.onSettingsChanged = {
                EqualizerSettingsController.apply($0, to: engine1, trackNormalizationGainDB: trackNormalizationDB)
            }
            defer { controller1.onSettingsChanged = nil }

            try await engine1.loadForOfflineRendering(
                trackID: "live-switch-track",
                source: .localFile(url: signalURL, title: "Live Switch Signal")
            )

            // Render under Preset A ("Bass Boost").
            let presetASamples = try EqualizerSignalHelper.renderSteadyState(engine: engine1)
            let probeA = SpectralProbe(samples: presetASamples, sampleRate: 44_100)

            // Switch to Preset B ("Treble Lift") mid-playback without reloading the track.
            try controller1.selectPreset(id: trebleLift.id)
            #expect(controller1.useTrackNormalizationGain)
            #expect(engine1.currentSnapshot().state == .playing)
            #expect(engine1.currentSnapshot().trackID == "live-switch-track")

            let presetBSamples = try EqualizerSignalHelper.renderSteadyState(engine: engine1)
            let probeB = SpectralProbe(samples: presetBSamples, sampleRate: 44_100)
            preRelaunchPresetBProbe = probeB

            // Preset B vs Preset A:
            // - 60 Hz band delta = -12 dB, preamp delta = +3 dB -> expected ~ -9 dB.
            // - 15 kHz band delta = +9 dB, preamp delta = +3 dB -> expected ~ +12 dB.
            let delta60DB = EqualizerSignalHelper.ratioToDB(probeB.mag60Hz / probeA.mag60Hz)
            let delta15kDB = EqualizerSignalHelper.ratioToDB(probeB.mag15kHz / probeA.mag15kHz)
            #expect(abs(delta60DB - (-9.0)) < 1.5)
            #expect(abs(delta15kDB - 12.0) < 1.5)
        }

        // Launch 2: fresh store, fresh controller, fresh engine -> verify restored settings and rendered output.
        let controller2 = EqualizerSettingsController(store: UserDefaultsEqualizerSettingsStore(userDefaults: defaults))
        #expect(controller2.selectedPresetID == trebleLift.id)
        #expect(controller2.selectedPreset?.name == "Treble Lift")
        #expect(controller2.presets.map(\.id) == [bassBoost.id, trebleLift.id])
        #expect(controller2.eqEnabled == true)
        #expect(controller2.useTrackNormalizationGain == true)
        #expect(controller2.bands == [-6, 0, 0, 0, 3, 6])
        #expect(controller2.gainDB == 1.5)

        let engine2 = AudioPlaybackEngine(initialSampleRate: 44_100, initialChannels: 2)
        defer { engine2.stop() }
        try engine2.enableOfflineRendering(sampleRate: 44_100, channels: 2, maxFramesPerSlice: 4_096)
        engine2.setVolume(1.0)
        controller2.apply(to: engine2, trackNormalizationGainDB: trackNormalizationDB)

        try await engine2.loadForOfflineRendering(
            trackID: "post-relaunch-track",
            source: .localFile(url: signalURL, title: "Post Relaunch Signal")
        )
        let relaunchedSamples = try EqualizerSignalHelper.renderSteadyState(engine: engine2)
        let postRelaunchProbe = SpectralProbe(samples: relaunchedSamples, sampleRate: 44_100)

        #expect(abs(EqualizerSignalHelper.ratioToDB(postRelaunchProbe.mag60Hz / preRelaunchPresetBProbe.mag60Hz)) < 0.1)
        #expect(abs(EqualizerSignalHelper.ratioToDB(postRelaunchProbe.mag1kHz / preRelaunchPresetBProbe.mag1kHz)) < 0.1)
        #expect(abs(EqualizerSignalHelper.ratioToDB(postRelaunchProbe.mag15kHz / preRelaunchPresetBProbe.mag15kHz)) < 0.1)
        #expect(abs(EqualizerSignalHelper.ratioToDB(postRelaunchProbe.rms / preRelaunchPresetBProbe.rms)) < 0.1)

        // A subsequent source without gain metadata must drop the previous source's -3 dB offset.
        controller2.apply(to: engine2, trackNormalizationGainDB: nil)
        try await engine2.loadForOfflineRendering(
            trackID: "track-without-normalization",
            source: .localFile(url: signalURL, title: "Signal Without Gain Metadata")
        )
        let fallbackSamples = try EqualizerSignalHelper.renderSteadyState(engine: engine2)
        let fallbackProbe = SpectralProbe(samples: fallbackSamples, sampleRate: 44_100)
        #expect(engine2.currentSnapshot().equalizer.gainDB == trebleLift.gainDB)
        #expect(abs(EqualizerSignalHelper.ratioToDB(fallbackProbe.rms / postRelaunchProbe.rms) - 3.0) < 0.1)
    }

    @Test("onSettingsChanged drives AudioPlaybackEngine and store write failures surface cleanly")
    @MainActor
    func onSettingsChangedAndPersistenceFailure() throws {
        final class ToggleableFailingStore: EqualizerSettingsPersisting, @unchecked Sendable {
            private let lock = NSLock()
            private var stored: EqualizerSettings?
            var shouldFailWrites = false

            func load() -> EqualizerSettings? { lock.withLock { stored } }
            func save(_ settings: EqualizerSettings) throws {
                try lock.withLock {
                    if shouldFailWrites {
                        throw EqualizerPresetError.persistenceFailed("Simulated disk error")
                    }
                    stored = settings
                }
            }
            func reset() { lock.withLock { stored = nil } }
        }

        let store = ToggleableFailingStore()
        let controller = EqualizerSettingsController(store: store)
        let engine = AudioPlaybackEngine(initialSampleRate: 44_100, initialChannels: 2)
        defer { engine.stop() }

        let activeTrackGain: Double? = -4.5
        var changeCount = 0
        controller.onSettingsChanged = { [weak controller] _ in
            guard let controller else { return }
            changeCount += 1
            controller.apply(to: engine, trackNormalizationGainDB: activeTrackGain)
        }

        // Control and preset mutations propagate via onSettingsChanged into AudioPlaybackEngine.
        controller.setUseTrackNormalizationGain(true)
        #expect(changeCount == 1)
        #expect(engine.currentSnapshot().equalizer == EqualizerConfiguration(enabled: false, bands: EqualizerConfiguration.defaultBands, gainDB: -4.5))

        let preset = try controller.saveNewPreset(named: "Acoustic", bands: [2, 1, 0, 1, 2, 1], gainDB: 1.5)
        controller.setEQEnabled(true)
        #expect(engine.currentSnapshot().equalizer == EqualizerConfiguration(enabled: true, bands: [2, 1, 0, 1, 2, 1], gainDB: -3.0))

        // Throwing preset mutations do not mutate state when persistence fails.
        store.shouldFailWrites = true
        #expect(throws: EqualizerPresetError.persistenceFailed("Simulated disk error")) {
            try controller.saveNewPreset(named: "Should Not Save")
        }
        #expect(controller.presets.map(\.id) == [preset.id])

        // Best-effort control edits still update live playback and expose lastPersistenceError.
        controller.setGainDB(-2.0)
        #expect(controller.gainDB == -2.0)
        #expect(controller.lastPersistenceError != nil)
        #expect(engine.currentSnapshot().equalizer.gainDB == -6.5)

        // Recovery clears lastPersistenceError.
        store.shouldFailWrites = false
        controller.setGainDB(-1.0)
        #expect(controller.lastPersistenceError == nil)
        #expect(store.load()?.gainDB == -1.0)
    }
}
