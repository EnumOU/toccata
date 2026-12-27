import AudioToolbox
import Foundation
import Testing
@testable import ToccataCore

// Keep timed network probes and process-wide memory samples separate from the
// CPU and allocation bursts of the other measurement runs in this suite.
@Suite("Playback Measurement Harness", .serialized)
struct PlaybackMeasurementTests {
    private static func makeTempDir(_ name: String) throws -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("toccata-issue4-\(name)-\(UUID().uuidString.prefix(8))", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    @Test("Gapless boundary on AudioFixtures with real non-flat 6-band EQ")
    func gaplessAudioFixturesWithRealNonFlatEQ() throws {
        let dir = try Self.makeTempDir("fixtures-gapless")
        defer { try? FileManager.default.removeItem(at: dir) }

        let result = try PlaybackMeasurementSuite.measureAudioFixturesGaplessBoundary(
            in: dir,
            equalizer: .toccataMeasurementDefault
        )

        #expect(result.scope == .offlineReferenceHarness)
        #expect(result.equalizerEnabled == true)
        #expect(result.detectedLagFrames == 0)
        #expect(result.anomaly == .none)
        #expect(result.passed == true)
        // Confirm the non-flat 6-band EQ actually altered the signal significantly vs flat bypass.
        let eqDelta = try #require(result.eqDeltaVsFlatRMS)
        #expect(eqDelta > 0.02)
        #expect(result.maxAbsDelta < 1e-4)
    }

    @Test("Gapless boundaries across lossless formats (WAV, FLAC, ALAC-M4A) with non-flat EQ")
    func gaplessLosslessFormatsWithRealNonFlatEQ() throws {
        let dir = try Self.makeTempDir("lossless-gapless")
        defer { try? FileManager.default.removeItem(at: dir) }

        let signal = DeterministicAudioSignal()
        let eq = EqualizerProfile.toccataMeasurementDefault
        let sampleRate = 44_100.0
        let channels = 2
        let splitFrame: Int64 = 66_150 // 1.5 s (intentionally non-1024-aligned)
        let totalFrames = splitFrame * 2

        let outputFormat = try DeterministicAudioFileWriter.makeStandardFloatFormat(sampleRate: sampleRate, channels: channels)
        let rawContinuous = signal.renderBuffer(startFrame: 0, frameCount: Int(totalFrames), sampleRate: sampleRate, channels: channels)
        let eqRef = try ReferenceOfflineAudioPipeline.renderThroughEngine(
            planarInput: rawContinuous.channelData,
            totalFrames: Int(totalFrames),
            outputFormat: outputFormat,
            equalizer: eq
        )
        let flatRef = try ReferenceOfflineAudioPipeline.renderThroughEngine(
            planarInput: rawContinuous.channelData,
            totalFrames: Int(totalFrames),
            outputFormat: outputFormat,
            equalizer: .flat
        )

        for fmt in [MeasurementAudioFormat.wavPCM16, .flac, .alacM4A] {
            let p1 = dir.appendingPathComponent("part1_\(fmt.rawValue).\(fmt.fileExtension)")
            let p2 = dir.appendingPathComponent("part2_\(fmt.rawValue).\(fmt.fileExtension)")
            try DeterministicAudioFileWriter.write(signal: signal, format: fmt, to: p1, startFrame: 0, frameCount: splitFrame, sampleRate: sampleRate, channels: channels)
            try DeterministicAudioFileWriter.write(signal: signal, format: fmt, to: p2, startFrame: splitFrame, frameCount: splitFrame, sampleRate: sampleRate, channels: channels)

            let rendered = try ReferenceOfflineAudioPipeline().renderSequence(
                trackURLs: [p1, p2],
                sampleRate: sampleRate,
                channels: channels,
                equalizer: eq
            )
            let results = GaplessBoundaryAnalyzer.analyze(
                label: "gapless-\(fmt.rawValue)",
                scope: .offlineReferenceHarness,
                reference: eqRef,
                rendered: rendered,
                boundaryFrames: [splitFrame],
                equalizer: eq,
                flatReference: flatRef,
                config: .strictLossless
            )

            let r = try #require(results.first)
            #expect(r.passed == true, "Expected gapless pass for \(fmt.rawValue): \(r.notes)")
            #expect(r.detectedLagFrames == 0)
            #expect(r.anomaly == .none)
            #expect((r.eqDeltaVsFlatRMS ?? 0) > 0.02)
        }
    }

    @Test("Negative controls reliably detect injected gaps, overlaps, and EQ filter resets")
    func negativeControlsDetectGapsOverlapsAndEQReset() throws {
        let dir = try Self.makeTempDir("neg-controls")
        defer { try? FileManager.default.removeItem(at: dir) }

        let signal = DeterministicAudioSignal()
        let eq = EqualizerProfile.toccataMeasurementDefault
        let sampleRate = 44_100.0
        let channels = 2
        let splitFrame: Int64 = 66_150
        let totalFrames = splitFrame * 2

        let p1 = dir.appendingPathComponent("part1.wav")
        let p2 = dir.appendingPathComponent("part2.wav")
        try DeterministicAudioFileWriter.write(signal: signal, format: .wavPCM16, to: p1, startFrame: 0, frameCount: splitFrame, sampleRate: sampleRate, channels: channels)
        try DeterministicAudioFileWriter.write(signal: signal, format: .wavPCM16, to: p2, startFrame: splitFrame, frameCount: splitFrame, sampleRate: sampleRate, channels: channels)

        let outputFormat = try DeterministicAudioFileWriter.makeStandardFloatFormat(sampleRate: sampleRate, channels: channels)
        let rawContinuous = signal.renderBuffer(startFrame: 0, frameCount: Int(totalFrames), sampleRate: sampleRate, channels: channels)
        let eqRef = try ReferenceOfflineAudioPipeline.renderThroughEngine(
            planarInput: rawContinuous.channelData,
            totalFrames: Int(totalFrames),
            outputFormat: outputFormat,
            equalizer: eq
        )

        // 1. Injected 64-frame silence gap.
        let gap64Rendered = try ReferenceOfflineAudioPipeline(faultInjection: .insertSilenceGap(frames: 64))
            .renderSequence(trackURLs: [p1, p2], sampleRate: sampleRate, channels: channels, equalizer: eq)
        let gap64 = try #require(GaplessBoundaryAnalyzer.analyze(
            label: "neg-gap-64",
            scope: .offlineReferenceHarness,
            reference: eqRef,
            rendered: gap64Rendered,
            boundaryFrames: [splitFrame],
            equalizer: eq
        ).first)
        #expect(gap64.passed == false)
        #expect(gap64.detectedLagFrames == 64)
        #expect(gap64.anomaly == .gap(frames: 64))

        // 2. Injected 512-frame silence gap.
        let gap512Rendered = try ReferenceOfflineAudioPipeline(faultInjection: .insertSilenceGap(frames: 512))
            .renderSequence(trackURLs: [p1, p2], sampleRate: sampleRate, channels: channels, equalizer: eq)
        let gap512 = try #require(GaplessBoundaryAnalyzer.analyze(
            label: "neg-gap-512",
            scope: .offlineReferenceHarness,
            reference: eqRef,
            rendered: gap512Rendered,
            boundaryFrames: [splitFrame],
            equalizer: eq
        ).first)
        #expect(gap512.passed == false)
        #expect(gap512.detectedLagFrames == 512)
        #expect(gap512.anomaly == .gap(frames: 512))

        // 3. Injected 64-frame incoming sample drop (overlap shift).
        let drop64Rendered = try ReferenceOfflineAudioPipeline(faultInjection: .dropIncomingFrames(frames: 64))
            .renderSequence(trackURLs: [p1, p2], sampleRate: sampleRate, channels: channels, equalizer: eq)
        let drop64 = try #require(GaplessBoundaryAnalyzer.analyze(
            label: "neg-drop-64",
            scope: .offlineReferenceHarness,
            reference: eqRef,
            rendered: drop64Rendered,
            boundaryFrames: [splitFrame],
            equalizer: eq
        ).first)
        #expect(drop64.passed == false)
        #expect(drop64.detectedLagFrames == -64)
        #expect(drop64.anomaly == .overlap(frames: 64))

        // 4. Injected 128-frame additive overlap.
        let overlap128Rendered = try ReferenceOfflineAudioPipeline(faultInjection: .additiveOverlap(frames: 128))
            .renderSequence(trackURLs: [p1, p2], sampleRate: sampleRate, channels: channels, equalizer: eq)
        let overlap128 = try #require(GaplessBoundaryAnalyzer.analyze(
            label: "neg-overlap-128",
            scope: .offlineReferenceHarness,
            reference: eqRef,
            rendered: overlap128Rendered,
            boundaryFrames: [splitFrame],
            equalizer: eq
        ).first)
        #expect(overlap128.passed == false)
        #expect(overlap128.detectedLagFrames == -128)
        #expect(overlap128.anomaly == .overlap(frames: 128))

        // 5. Injected EQ filter-state reset right at the boundary (0 frame lag, must still fail!).
        let eqResetRendered = try ReferenceOfflineAudioPipeline(faultInjection: .resetEQStateAtBoundary)
            .renderSequence(trackURLs: [p1, p2], sampleRate: sampleRate, channels: channels, equalizer: eq)
        let eqReset = try #require(GaplessBoundaryAnalyzer.analyze(
            label: "neg-eq-reset",
            scope: .offlineReferenceHarness,
            reference: eqRef,
            rendered: eqResetRendered,
            boundaryFrames: [splitFrame],
            equalizer: eq
        ).first)
        #expect(eqReset.passed == false)
        #expect(eqReset.detectedLagFrames == 0)
        #expect(eqReset.anomaly == .eqStateTransient)
        #expect(eqReset.postBoundaryRMSDelta > eqReset.preBoundaryRMSDelta * 4.0)
    }

    @Test("Controlled slow stream starts decoding PCM before all bytes arrive (with download-first negative control)")
    func controlledSlowStreamStartsBeforeAllBytesArrive() async throws {
        let dir = try Self.makeTempDir("slow-stream")
        defer { try? FileManager.default.removeItem(at: dir) }

        let signal = DeterministicAudioSignal()

        // 4 seconds of 44.1 kHz stereo WAV (~705 KB): at 16 KB / 25 ms (~640 KB/s), transfer takes > 1.0 s.
        let wavURL = dir.appendingPathComponent("stream.wav")
        try DeterministicAudioFileWriter.write(
            signal: signal,
            format: .wavPCM16,
            to: wavURL,
            startFrame: 0,
            frameCount: Int64(44_100 * 4.0),
            sampleRate: 44_100,
            channels: 2
        )
        let wavData = try Data(contentsOf: wavURL)
        let config = ThrottledStreamConfig(initialBurstBytes: 32_768, chunkSizeBytes: 16_384, chunkIntervalMilliseconds: 25.0)

        let progressiveWAV = try await StreamingStartupHarness.run(
            label: "slow-wav-progressive",
            payloadData: wavData,
            fileTypeHint: kAudioFileWAVEType,
            config: config,
            target: ProgressiveAudioStreamProbe()
        )
        #expect(progressiveWAV.errorDescription == nil)
        #expect(progressiveWAV.startedBeforeAllBytesArrived == true)
        #expect(progressiveWAV.decodedPCMFramesAtStartup > 0)
        #expect(progressiveWAV.percentBytesAtFirstPCM < 25.0)
        #expect(progressiveWAV.startupHeadroomMilliseconds > 300.0)

        // Negative control: buffering the entire HTTP response before decoding must fail the startup gate.
        let downloadFirstWAV = try await StreamingStartupHarness.run(
            label: "slow-wav-download-first-neg-control",
            payloadData: wavData,
            fileTypeHint: kAudioFileWAVEType,
            config: config,
            target: DownloadFirstBaselineProbe()
        )
        #expect(downloadFirstWAV.startedBeforeAllBytesArrived == false)
        #expect(downloadFirstWAV.percentBytesAtFirstPCM == 100.0)

        // Compressed streamable format: AAC-ADTS (~320 KB for 15 s).
        let adtsURL = dir.appendingPathComponent("stream.aac")
        try DeterministicAudioFileWriter.write(
            signal: signal,
            format: .aacADTS,
            to: adtsURL,
            startFrame: 0,
            frameCount: Int64(44_100 * 15.0),
            sampleRate: 44_100,
            channels: 2
        )
        let adtsData = try Data(contentsOf: adtsURL)
        let adtsConfig = ThrottledStreamConfig(initialBurstBytes: 16_384, chunkSizeBytes: 8_192, chunkIntervalMilliseconds: 25.0)
        let progressiveADTS = try await StreamingStartupHarness.run(
            label: "slow-aac-adts-progressive",
            payloadData: adtsData,
            fileTypeHint: kAudioFileAAC_ADTSType,
            config: adtsConfig,
            target: ProgressiveAudioStreamProbe()
        )
        #expect(progressiveADTS.errorDescription == nil)
        #expect(progressiveADTS.startedBeforeAllBytesArrived == true)
        #expect(progressiveADTS.percentBytesAtFirstPCM < 30.0)
        #expect(progressiveADTS.startupHeadroomMilliseconds > 200.0)
    }

    @Test("Resident memory stays bounded during playback and seeks on a track longer than 1 hour")
    func longTrackResidentMemoryAndSeeksOverOneHour() throws {
        let dir = try Self.makeTempDir("long-track")
        defer { try? FileManager.default.removeItem(at: dir) }

        // 1. Real 61-minute (3,660 s) 44.1 kHz stereo FLAC track (645.6 MB Int16 / 1.29 GB Float32 uncompressed PCM).
        let flacURL = dir.appendingPathComponent("endurance_61m.flac")
        let flacReport = try LongTrackMemoryHarness.runGeneratedLongTrack(
            outputURL: flacURL,
            format: .flac,
            durationSeconds: 3_660.0,
            sampleRate: 44_100,
            channels: 2,
            equalizer: .toccataMeasurementDefault,
            memoryBudgetBytes: 64 * 1024 * 1024
        )
        #expect(flacReport.trackDurationSeconds > 3_600.0)
        #expect(flacReport.uncompressedInt16PCMBytes > 600 * 1024 * 1024)
        #expect(flacReport.boundedMemoryPassed == true)
        #expect(flacReport.allSeeksPassed == true)
        #expect(flacReport.seeks.count == LongTrackMemoryHarness.defaultSeekPositionsSeconds.count)

        // 2. AudioFixtures.longFormTrack (61-minute sparse WAV with deterministic seek markers).
        let fixtureURL = try AudioFixtures.materialize(AudioFixtures.longFormTrack, in: dir)
        let fixtureReport = try LongTrackMemoryHarness.runOnFile(
            url: fixtureURL,
            trackFormat: "audio-fixture-sparse-wav",
            expectedSignal: nil,
            equalizer: .toccataMeasurementDefault,
            memoryBudgetBytes: 64 * 1024 * 1024
        )
        #expect(fixtureReport.trackDurationSeconds > 3_600.0)
        #expect(fixtureReport.boundedMemoryPassed == true)
        #expect(fixtureReport.allSeeksPassed == true)
    }

    private func checkEngineStartup(_ measurement: StreamingStartupMeasurement, limit: Double = 50) {
        #expect(measurement.errorDescription == nil)
        #expect(measurement.startedBeforeAllBytesArrived)
        #expect(measurement.decodedPCMFramesAtStartup == 4096)
        #expect((measurement.firstBufferPeak ?? 0) > 0.01)
        #expect(measurement.serverBytesSentAtFirstPCM > 0)
        #expect(measurement.percentBytesAtFirstPCM < limit,
                "\(measurement.label) sent \(measurement.serverBytesSentAtFirstPCM) of \(measurement.totalBytes) bytes by \(measurement.timeToFirstPCMFrameMilliseconds) ms")
    }

    private func checkRangeStartup(_ measurement: StreamingStartupMeasurement) throws {
        checkEngineStartup(measurement, limit: 75)
        let tail = try #require(measurement.tailRangeStartAtFirstPCM)
        #expect(tail > measurement.totalBytes / 2)
        #expect(measurement.serverBytesSentAtFirstPCM >= measurement.totalBytes - tail)
    }

    @Test("M4A with trailing metadata renders audio using a tail range before the body arrives")
    func trailingMetadataStartup() async throws {
        let dir = try Self.makeTempDir("m4a-startup")
        defer { try? FileManager.default.removeItem(at: dir) }
        let result = try await PlaybackMeasurementSuite.measureTrailingMetadataStartup(in: dir)
        try checkRangeStartup(result)
    }

    @Test("Direct-play format compatibility matrix probes decoders and reports failures or fallbacks")
    func directPlayFormatCompatibilityMatrix() async throws {
        let dir = try Self.makeTempDir("format-matrix")
        defer { try? FileManager.default.removeItem(at: dir) }

        let results = try FormatCompatibilityProbe.runFullMatrix(
            workingDirectory: dir,
            includeFFmpegFormats: true,
            equalizer: .toccataMeasurementDefault
        )
        #expect(!results.isEmpty)

        // Verify required lossless & AAC direct-play formats decode and seek via AVAudioFile.
        for requiredID in ["flac-44100-2ch", "alac-m4a-44100-2ch", "aac-m4a-44100-2ch", "aac-adts-44100-2ch"] {
            let entry = try #require(results.first { $0.formatID == requiredID }, "Missing required format \(requiredID)")
            #expect(entry.avAudioFileOpenPassed == true)
            #expect(entry.avAudioFileDecodePassed == true)
            #expect(entry.avAudioFileSeekPassed == true)
        }

        // Verify hi-res 96 kHz and 5.1 multichannel formats decode via AVAudioFile.
        let hiRes = try #require(results.first { $0.formatID == "flac-96000-2ch" })
        #expect(hiRes.avAudioFileDecodePassed == true)
        #expect(hiRes.gaplessPassed == true)

        let surroundCAF = try #require(results.first { $0.formatID == "caf-51-48000-6ch" })
        #expect(surroundCAF.avAudioFileDecodePassed == true)

        #if os(macOS)
        if FormatCompatibilityProbe.findExecutable(named: "ffmpeg") != nil {
            let mp3 = try #require(results.first { $0.formatID == "mp3-lame-44100-2ch" })
            #expect(mp3.avAudioFileDecodePassed == true)
            #expect(mp3.audioFileStreamDecodePassed == true)

            let nonFaststartM4A = try #require(results.first { $0.formatID == "aac-m4a-moov-end-44100-2ch" })
            #expect(nonFaststartM4A.avAudioFileDecodePassed == true)
            #expect(nonFaststartM4A.audioFileStreamDecodePassed == false)
            #expect(nonFaststartM4A.recommendation == .directPlayRequiresFaststartOrRangeBuffering)
            let shortTrack = try await AudioEngineMeasurementProbes.measureEngineSlowStreamStartup(
                label: "short-m4a-moov-end", payloadData: Data(contentsOf: dir.appendingPathComponent(
                    "aac-m4a-moov-end-44100-2ch_single.m4a"
                )), contentType: "audio/mp4", container: "m4a", codec: "aac",
                fileTypeHint: kAudioFileM4AType, deliveryMode: .directStream,
                config: .init(initialBurstBytes: 16_384, chunkSizeBytes: 8_192, chunkIntervalMilliseconds: 30)
            )
            try checkRangeStartup(shortTrack)

            let wma = try #require(results.first { $0.formatID == "wma-wmav2-44100-2ch" })
            #expect(wma.avAudioFileDecodePassed == false)
            #expect(wma.avAudioFileError != nil)
            #expect(wma.recommendation == .transcodeOrIsolatedDecoderRequired)
        }
        #endif

        // On simulator the report travels with the test result, outside the app sandbox.
        #if TOCCATA_MEASUREMENTS
        let reportPath: String? = dir.appendingPathComponent("measurements.json").path
        #else
        let reportPath = ProcessInfo.processInfo.environment["TOCCATA_MEASUREMENT_REPORT_JSON"]
        #endif
        if let reportPath, !reportPath.isEmpty {
            let suiteDir = try Self.makeTempDir("full-report")
            defer { try? FileManager.default.removeItem(at: suiteDir) }
            let report = try await PlaybackMeasurementSuite.runFullOfflineSuite(
                workingDirectory: suiteDir,
                includeFFmpegFormats: true
            )
            let reportURL = URL(fileURLWithPath: reportPath)
            try PlaybackMeasurementSuite.writeJSONReport(report, to: reportURL)
            #if TOCCATA_MEASUREMENTS
            Attachment.record(try Data(contentsOf: reportURL), named: "measurements.json")
            #endif
            #expect(report.boundaryResults.allSatisfy { $0.passed })
            #expect(report.negativeControlBoundaryResults.allSatisfy { !$0.passed })
            for result in report.streamingStartupResults where result.scope == .engineOfflineVerification {
                if result.label.contains("moov-end") {
                    try checkRangeStartup(result)
                } else {
                    checkEngineStartup(result)
                }
            }
            let longTrack = try #require(report.longTrackMemoryReport)
            #expect(longTrack.allSeeksPassed)
            #expect(longTrack.boundedMemoryPassed)
            for result in report.engineLongTrackMemoryReports {
                #expect(result.allSeeksPassed)
                #expect(result.boundedMemoryPassed)
            }
        }
    }

    @Test("AudioPlaybackEngine gapless boundary, slow-stream startup, and >1h memory probes")
    func realAudioPlaybackEngineVerificationProbes() async throws {
        let dir = try Self.makeTempDir("engine-probes")
        defer { try? FileManager.default.removeItem(at: dir) }

        // 1. Gapless transition on AudioFixtures through real AudioPlaybackEngine with non-flat 6-band EQ.
        let part1URL = try AudioFixtures.materialize(AudioFixtures.continuousPart1, in: dir)
        let part2URL = try AudioFixtures.materialize(AudioFixtures.continuousPart2, in: dir)
        let originalURL = try AudioFixtures.materialize(AudioFixtures.continuousOriginal, in: dir)

        let engineGapless = try await AudioEngineMeasurementProbes.measureEngineGapless(
            label: "engine-audio-fixtures-wav-eq",
            continuousReferenceURL: originalURL,
            part1URL: part1URL,
            part2URL: part2URL,
            sampleRate: AudioFixtures.continuousOriginal.sampleRate,
            channels: AudioFixtures.continuousOriginal.channels,
            boundaryFrame: AudioFixtures.continuousSplitFrame,
            totalFrames: AudioFixtures.continuousTotalFrames
        )
        #expect(engineGapless.scope == .engineOfflineVerification)
        #expect(engineGapless.passed == true, "AudioPlaybackEngine gapless check failed: \(engineGapless.notes)")
        #expect(engineGapless.detectedLagFrames == 0)
        #expect((engineGapless.eqDeltaVsFlatRMS ?? 0) > 0.02)

        // 2. Slow-stream startup on real AudioPlaybackEngine (direct stream + transcoded stream).
        let signal = DeterministicAudioSignal()
        let wavURL = dir.appendingPathComponent("engine_slow.wav")
        try DeterministicAudioFileWriter.write(
            signal: signal,
            format: .wavPCM16,
            to: wavURL,
            startFrame: 0,
            frameCount: Int64(44_100 * 4.0),
            sampleRate: 44_100,
            channels: 2
        )
        let wavData = try Data(contentsOf: wavURL)
        let directStartup = try await AudioEngineMeasurementProbes.measureEngineSlowStreamStartup(
            label: "engine-direct-wav",
            payloadData: wavData,
            contentType: "audio/wav",
            container: "wav",
            codec: "lpcm",
            fileTypeHint: kAudioFileWAVEType,
            deliveryMode: .directStream,
            config: ThrottledStreamConfig(initialBurstBytes: 32_768, chunkSizeBytes: 16_384, chunkIntervalMilliseconds: 25.0)
        )
        checkEngineStartup(directStartup)

        let adtsURL = dir.appendingPathComponent("engine_slow.aac")
        try DeterministicAudioFileWriter.write(
            signal: signal,
            format: .aacADTS,
            to: adtsURL,
            startFrame: 0,
            frameCount: Int64(44_100 * 15.0),
            sampleRate: 44_100,
            channels: 2
        )
        let adtsData = try Data(contentsOf: adtsURL)
        let transcodeStartup = try await AudioEngineMeasurementProbes.measureEngineSlowStreamStartup(
            label: "engine-transcoded-aac-adts",
            payloadData: adtsData,
            contentType: "audio/aac",
            container: "aac",
            codec: "aac",
            fileTypeHint: kAudioFileAAC_ADTSType,
            deliveryMode: .transcoded,
            config: ThrottledStreamConfig(initialBurstBytes: 16_384, chunkSizeBytes: 8_192, chunkIntervalMilliseconds: 25.0)
        )
        checkEngineStartup(transcodeStartup)

        // 3. >1 hour resident memory & seeks on real AudioPlaybackEngine using longFormTrack.
        let longFixtureURL = try AudioFixtures.materialize(AudioFixtures.longFormTrack, in: dir)
        let engineLongReport = try await AudioEngineMeasurementProbes.measureEngineLongTrackMemory(
            url: longFixtureURL,
            trackFormat: "audio-fixture-61m-sparse-wav",
            sampleRate: AudioFixtures.longFormTrack.sampleRate,
            channels: AudioFixtures.longFormTrack.channels,
            seekPositionsSeconds: AudioFixtures.longFormTrack.seekMarkers.map(\.startSeconds) + [300],
            memoryBudgetBytes: 64 * 1024 * 1024
        )
        #expect(engineLongReport.trackDurationSeconds > 3_600.0)
        #expect(engineLongReport.boundedMemoryPassed == true)
        #expect(engineLongReport.allSeeksPassed)
        #expect(engineLongReport.seeks.count == AudioFixtures.longFormTrack.seekMarkers.count + 1)
        for seek in engineLongReport.seeks {
            #expect(seek.actualFrame == Int64(seek.targetSeconds * engineLongReport.sampleRate))
            #expect((seek.waveformCorrelation ?? 0) > 0.999)
            #expect((seek.maxAbsError ?? 1) < 0.001)
        }
    }
}
