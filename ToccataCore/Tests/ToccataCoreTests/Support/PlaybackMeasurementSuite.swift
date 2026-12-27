import AVFoundation
import AudioToolbox
import Foundation
@testable import ToccataCore

/// High-level coordinator that runs the full offline/reference playback measurement suite
/// and supports reusable probe injection for live playback engine integration.
public enum PlaybackMeasurementSuite {
    /// Measures gapless boundary continuity on materialized `AudioFixtures`
    /// (`continuousPart1` + `continuousPart2` against `continuousOriginal`) with real non-flat 6-band EQ.
    public static func measureAudioFixturesGaplessBoundary(
        in workingDirectory: URL,
        probe: any GaplessRenderProbe = ReferenceOfflineAudioPipeline(),
        equalizer: EqualizerProfile = .toccataMeasurementDefault,
        config: BoundaryComparisonConfig = .strictLossless
    ) throws -> BoundaryComparisonResult {
        try FileManager.default.createDirectory(at: workingDirectory, withIntermediateDirectories: true)

        let consecutiveTracks = Array(AudioFixtures.tracks.prefix(2))
        precondition(consecutiveTracks.count == 2, "AudioFixtures.tracks must contain at least two consecutive tracks")
        let part1 = consecutiveTracks[0]
        let part2 = consecutiveTracks[1]
        let boundaryFrame = part1.frameCount

        let part1URL = try AudioFixtures.materialize(part1, in: workingDirectory)
        let part2URL = try AudioFixtures.materialize(part2, in: workingDirectory)
        let originalURL = try AudioFixtures.materialize(AudioFixtures.continuousOriginal, in: workingDirectory)

        let referencePipeline = ReferenceOfflineAudioPipeline(
            name: "UnsplitContinuousReference",
            scope: .offlineReferenceHarness
        )
        let eqReference = try referencePipeline.renderSequence(
            trackURLs: [originalURL],
            sampleRate: part1.sampleRate,
            channels: part1.channels,
            equalizer: equalizer
        )
        let flatReference = try referencePipeline.renderSequence(
            trackURLs: [originalURL],
            sampleRate: part1.sampleRate,
            channels: part1.channels,
            equalizer: .flat
        )

        let rendered = try probe.renderSequence(
            trackURLs: [part1URL, part2URL],
            sampleRate: part1.sampleRate,
            channels: part1.channels,
            equalizer: equalizer
        )

        let results = GaplessBoundaryAnalyzer.analyze(
            label: "audio-fixtures-continuous-wav (\(probe.name))",
            scope: probe.scope,
            reference: eqReference,
            rendered: rendered,
            boundaryFrames: [boundaryFrame],
            equalizer: equalizer,
            flatReference: flatReference,
            config: config
        )
        return results[0]
    }

    /// Generates AAC on-device so the same trailing-metadata test runs without FFmpeg on iOS.
    static func measureTrailingMetadataStartup(in directory: URL) async throws -> StreamingStartupMeasurement {
        let url = directory.appendingPathComponent("native-aac.m4a")
        try DeterministicAudioFileWriter.write(
            signal: .init(), format: .aacM4A, to: url, startFrame: 0,
            frameCount: 60 * 44_100, sampleRate: 44_100, channels: 2
        )
        var data = try Data(contentsOf: url)
        // Walk only top-level boxes in this small, locally generated file. Leave mdat
        // at its original offset so the sample table and AAC edit list stay intact.
        var moov: Range<Int>?
        var mediaEnd: Int?
        var offset = 0
        while offset + 8 <= data.count {
            let size = data[offset..<offset + 4].reduce(0) { ($0 << 8) | Int($1) }
            guard size >= 8, size <= data.count - offset else { break }
            let type = String(decoding: data[offset + 4..<offset + 8], as: UTF8.self)
            if type == "moov" { moov = offset..<offset + size }
            if type == "mdat" { mediaEnd = offset + size }
            offset += size
        }
        guard let moov, let mediaEnd, offset == data.count else {
            throw MeasurementFileError.audioFileWriteError("Unexpected M4A layout in startup fixture.")
        }
        if moov.lowerBound < mediaEnd {
            data.append(data[moov])
            data.replaceSubrange(moov.lowerBound + 4..<moov.lowerBound + 8, with: "free".utf8)
        }
        return try await AudioEngineMeasurementProbes.measureEngineSlowStreamStartup(
            label: "engine-native-m4a-moov-end-direct-range", payloadData: data,
            contentType: "audio/mp4", container: "m4a", codec: "aac",
            fileTypeHint: kAudioFileM4AType, deliveryMode: .directStream,
            config: .init(initialBurstBytes: 16_384, chunkSizeBytes: 8_192, chunkIntervalMilliseconds: 30)
        )
    }

    /// Runs the full offline/reference measurement suite (gapless with non-flat EQ, negative controls,
    /// controlled slow-stream startup + download-first negative control, >1 hour resident memory + seeks,
    /// and direct-play format/container compatibility matrix).
    public static func runFullOfflineSuite(
        workingDirectory: URL,
        includeFFmpegFormats: Bool = true,
        longTrackFormat: MeasurementAudioFormat = .flac,
        longTrackDurationSeconds: Double = 3660.0
    ) async throws -> PlaybackMeasurementReport {
        try FileManager.default.createDirectory(at: workingDirectory, withIntermediateDirectories: true)
        let eq = EqualizerProfile.toccataMeasurementDefault
        let signal = DeterministicAudioSignal()

        // 1. Gapless boundaries with real non-flat 6-band EQ enabled (Offline Reference + AudioPlaybackEngine).
        var boundaryResults: [BoundaryComparisonResult] = []
        let fixturesDir = workingDirectory.appendingPathComponent("fixtures", isDirectory: true)
        boundaryResults.append(
            try measureAudioFixturesGaplessBoundary(in: fixturesDir, equalizer: eq)
        )

        // Real AudioPlaybackEngine gapless boundary check on AudioFixtures.
        let fxPart1URL = try AudioFixtures.materialize(AudioFixtures.continuousPart1, in: fixturesDir)
        let fxPart2URL = try AudioFixtures.materialize(AudioFixtures.continuousPart2, in: fixturesDir)
        let fxOriginalURL = try AudioFixtures.materialize(AudioFixtures.continuousOriginal, in: fixturesDir)
        boundaryResults.append(
            try await AudioEngineMeasurementProbes.measureEngineGapless(
                label: "audio-fixtures-continuous-wav (AudioPlaybackEngine)",
                continuousReferenceURL: fxOriginalURL,
                part1URL: fxPart1URL,
                part2URL: fxPart2URL,
                sampleRate: AudioFixtures.continuousOriginal.sampleRate,
                channels: AudioFixtures.continuousOriginal.channels,
                boundaryFrame: AudioFixtures.continuousSplitFrame,
                totalFrames: AudioFixtures.continuousTotalFrames
            )
        )

        // Also test deterministic multi-band signal split at a non-1024-aligned frame (66,150 frames = 1.5s)
        // across WAV, FLAC, and ALAC-M4A.
        let sampleRate = 44_100.0
        let channels = 2
        let splitFrame: Int64 = 66_150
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

        let gaplessFormats: [(String, MeasurementAudioFormat)] = [
            ("deterministic-wav-pcm16-eq", .wavPCM16),
            ("deterministic-flac-eq", .flac),
            ("deterministic-alac-m4a-eq", .alacM4A),
        ]

        let splitDir = workingDirectory.appendingPathComponent("gapless", isDirectory: true)
        var wavPartsForNegControls: [URL] = []

        for (label, fmt) in gaplessFormats {
            let p1 = splitDir.appendingPathComponent("\(label)_1.\(fmt.fileExtension)")
            let p2 = splitDir.appendingPathComponent("\(label)_2.\(fmt.fileExtension)")
            try DeterministicAudioFileWriter.write(signal: signal, format: fmt, to: p1, startFrame: 0, frameCount: splitFrame, sampleRate: sampleRate, channels: channels)
            try DeterministicAudioFileWriter.write(signal: signal, format: fmt, to: p2, startFrame: splitFrame, frameCount: splitFrame, sampleRate: sampleRate, channels: channels)
            if fmt == .wavPCM16 {
                wavPartsForNegControls = [p1, p2]
            }
            let rendered = try ReferenceOfflineAudioPipeline().renderSequence(
                trackURLs: [p1, p2],
                sampleRate: sampleRate,
                channels: channels,
                equalizer: eq
            )
            let res = GaplessBoundaryAnalyzer.analyze(
                label: label,
                scope: .offlineReferenceHarness,
                reference: eqRef,
                rendered: rendered,
                boundaryFrames: [splitFrame],
                equalizer: eq,
                flatReference: flatRef,
                config: .strictLossless
            )
            boundaryResults.append(contentsOf: res)
        }

        // 2. Negative control boundary tests (must detect injected gaps, overlaps, and EQ resets!).
        let negativeFaults: [(String, BoundaryFaultInjection)] = [
            ("neg-control-gap-64-frames", .insertSilenceGap(frames: 64)),
            ("neg-control-gap-512-frames", .insertSilenceGap(frames: 512)),
            ("neg-control-drop-overlap-64-frames", .dropIncomingFrames(frames: 64)),
            ("neg-control-additive-overlap-128-frames", .additiveOverlap(frames: 128)),
            ("neg-control-eq-state-reset", .resetEQStateAtBoundary),
        ]
        var negativeResults: [BoundaryComparisonResult] = []
        for (label, fault) in negativeFaults {
            let probe = ReferenceOfflineAudioPipeline(name: label, faultInjection: fault)
            let rendered = try probe.renderSequence(
                trackURLs: wavPartsForNegControls,
                sampleRate: sampleRate,
                channels: channels,
                equalizer: eq
            )
            let res = GaplessBoundaryAnalyzer.analyze(
                label: label,
                scope: .offlineReferenceHarness,
                reference: eqRef,
                rendered: rendered,
                boundaryFrames: [splitFrame],
                equalizer: eq,
                flatReference: flatRef,
                config: .strictLossless
            )
            negativeResults.append(contentsOf: res)
        }

        // 3. Controlled slow-stream startup measurements (progressive vs download-first negative control).
        let streamDir = workingDirectory.appendingPathComponent("streaming", isDirectory: true)
        var streamingResults: [StreamingStartupMeasurement] = []
        let slowConfig = ThrottledStreamConfig(
            initialBurstBytes: 32_768,
            chunkSizeBytes: 16_384,
            chunkIntervalMilliseconds: 30.0
        )

        // Generate 6-second streams (~1 MB WAV, ~100 KB ADTS AAC, ~220 KB FLAC) for slow-stream testing.
        let wavStreamURL = streamDir.appendingPathComponent("slow_stream.wav")
        try DeterministicAudioFileWriter.write(
            signal: signal,
            format: .wavPCM16,
            to: wavStreamURL,
            startFrame: 0,
            frameCount: Int64(44_100 * 5.0),
            sampleRate: 44_100,
            channels: 2
        )
        let wavStreamData = try Data(contentsOf: wavStreamURL)
        streamingResults.append(
            try await StreamingStartupHarness.run(
                label: "slow-stream-wav-progressive",
                payloadData: wavStreamData,
                fileTypeHint: kAudioFileWAVEType,
                config: slowConfig,
                target: ProgressiveAudioStreamProbe()
            )
        )
        streamingResults.append(
            try await StreamingStartupHarness.run(
                label: "slow-stream-wav-neg-control-download-first",
                payloadData: wavStreamData,
                fileTypeHint: kAudioFileWAVEType,
                config: slowConfig,
                target: DownloadFirstBaselineProbe()
            )
        )

        let adtsStreamURL = streamDir.appendingPathComponent("slow_stream.aac")
        try DeterministicAudioFileWriter.write(
            signal: signal,
            format: .aacADTS,
            to: adtsStreamURL,
            startFrame: 0,
            frameCount: Int64(44_100 * 20.0),
            sampleRate: 44_100,
            channels: 2
        )
        let adtsStreamData = try Data(contentsOf: adtsStreamURL)
        let adtsConfig = ThrottledStreamConfig(
            initialBurstBytes: 16_384,
            chunkSizeBytes: 8_192,
            chunkIntervalMilliseconds: 30.0
        )
        streamingResults.append(
            try await StreamingStartupHarness.run(
                label: "slow-stream-aac-adts-progressive",
                payloadData: adtsStreamData,
                fileTypeHint: kAudioFileAAC_ADTSType,
                config: adtsConfig,
                target: ProgressiveAudioStreamProbe()
            )
        )

        let flacStreamURL = streamDir.appendingPathComponent("slow_stream.flac")
        try DeterministicAudioFileWriter.write(
            signal: signal,
            format: .flac,
            to: flacStreamURL,
            startFrame: 0,
            frameCount: Int64(44_100 * 12.0),
            sampleRate: 44_100,
            channels: 2
        )
        let flacStreamData = try Data(contentsOf: flacStreamURL)
        streamingResults.append(
            try await StreamingStartupHarness.run(
                label: "slow-stream-flac-progressive",
                payloadData: flacStreamData,
                fileTypeHint: kAudioFileFLACType,
                config: adtsConfig,
                target: ProgressiveAudioStreamProbe()
            )
        )

        // Real AudioPlaybackEngine slow-stream startup checks (direct stream + transcoded stream).
        streamingResults.append(
            try await AudioEngineMeasurementProbes.measureEngineSlowStreamStartup(
                label: "engine-slow-stream-wav-direct",
                payloadData: wavStreamData,
                contentType: "audio/wav",
                container: "wav",
                codec: "lpcm",
                fileTypeHint: kAudioFileWAVEType,
                deliveryMode: .directStream,
                config: slowConfig
            )
        )
        streamingResults.append(
            try await AudioEngineMeasurementProbes.measureEngineSlowStreamStartup(
                label: "engine-slow-stream-aac-adts-transcoded",
                payloadData: adtsStreamData,
                contentType: "audio/aac",
                container: "aac",
                codec: "aac",
                fileTypeHint: kAudioFileAAC_ADTSType,
                deliveryMode: .transcoded,
                config: adtsConfig
            )
        )
        streamingResults.append(
            try await AudioEngineMeasurementProbes.measureEngineSlowStreamStartup(
                label: "engine-slow-stream-flac-direct",
                payloadData: flacStreamData,
                contentType: "audio/flac",
                container: "flac",
                codec: "flac",
                fileTypeHint: kAudioFileFLACType,
                deliveryMode: .directStream,
                config: adtsConfig
            )
        )

        // 4. Resident memory during playback and seeks on a track longer than 1 hour (>3600s).
        let longTrackDir = workingDirectory.appendingPathComponent("longtrack", isDirectory: true)
        let longTrackURL = longTrackDir.appendingPathComponent("long_track_61m.\(longTrackFormat.fileExtension)")
        let longTrackReport = try LongTrackMemoryHarness.runGeneratedLongTrack(
            outputURL: longTrackURL,
            format: longTrackFormat,
            durationSeconds: longTrackDurationSeconds,
            sampleRate: 44_100,
            channels: 2,
            equalizer: eq
        )

        // Reuse the generated 61-minute stereo FLAC and 61-minute AudioFixture through AudioPlaybackEngine.
        let engineFLACMemory = try await AudioEngineMeasurementProbes.measureEngineLongTrackMemory(
            url: longTrackURL,
            trackFormat: "engine-61m-44100-2ch-\(longTrackFormat.rawValue)",
            sampleRate: 44_100,
            channels: 2
        )
        let longFixtureURL = try AudioFixtures.materialize(AudioFixtures.longFormTrack, in: longTrackDir)
        let engineFixtureMemory = try await AudioEngineMeasurementProbes.measureEngineLongTrackMemory(
            url: longFixtureURL,
            trackFormat: "engine-audio-fixture-61m-sparse-wav",
            sampleRate: AudioFixtures.longFormTrack.sampleRate,
            channels: AudioFixtures.longFormTrack.channels,
            seekPositionsSeconds: AudioFixtures.longFormTrack.seekMarkers.map(\.startSeconds) + [300]
        )

        // 5. Eligible direct-play format & container compatibility matrix.
        let formatsDir = workingDirectory.appendingPathComponent("formats", isDirectory: true)
        let formatResults = try FormatCompatibilityProbe.runFullMatrix(
            workingDirectory: formatsDir,
            includeFFmpegFormats: includeFFmpegFormats,
            equalizer: eq
        )

        let aac = try await AACBoundaryProbe.measure(in: splitDir)
        boundaryResults.append(aac.tagged)
        negativeResults.append(aac.bare)
        #if os(macOS)
        if includeFFmpegFormats, let ffmpeg = FormatCompatibilityProbe.findExecutable(named: "ffmpeg") {
            boundaryResults.append(try await AACBoundaryProbe.measureTranscode(in: splitDir, ffmpeg: ffmpeg))
        }
        #endif
        streamingResults.append(try await measureTrailingMetadataStartup(in: streamDir))

        // 6. Rerun the non-faststart M4A case (which fails progressive AudioFileStream with 'optm')
        // through AudioPlaybackEngine's HTTPRangeAudioDecoder to verify direct-play preservation via byte ranges.
        let nonFaststartURL = formatsDir.appendingPathComponent("aac-m4a-moov-end-44100-2ch_single.m4a")
        if FileManager.default.fileExists(atPath: nonFaststartURL.path),
           let nonFaststartData = try? Data(contentsOf: nonFaststartURL) {
            streamingResults.append(
                try await StreamingStartupHarness.run(
                    label: "slow-stream-m4a-moov-end-progressive-expected-optm-fail",
                    payloadData: nonFaststartData,
                    fileTypeHint: kAudioFileM4AType,
                    config: adtsConfig,
                    target: ProgressiveAudioStreamProbe()
                )
            )
            streamingResults.append(
                try await AudioEngineMeasurementProbes.measureEngineSlowStreamStartup(
                    label: "engine-slow-stream-m4a-moov-end-direct-range-recovery",
                    payloadData: nonFaststartData,
                    contentType: "audio/mp4",
                    container: "m4a",
                    codec: "aac",
                    fileTypeHint: kAudioFileM4AType,
                    deliveryMode: .directStream,
                    config: adtsConfig
                )
            )
        }

        return PlaybackMeasurementReport(
            environment: PlaybackMeasurementEnvironment(scope: .offlineReferenceHarness),
            boundaryResults: boundaryResults,
            negativeControlBoundaryResults: negativeResults,
            streamingStartupResults: streamingResults,
            longTrackMemoryReport: longTrackReport,
            engineLongTrackMemoryReports: [engineFLACMemory, engineFixtureMemory],
            formatProbeResults: formatResults
        )
    }

    public static func writeJSONReport(_ report: PlaybackMeasurementReport, to url: URL) throws {
        try FileManager.default.createDirectory(
            at: url.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        let data = try encoder.encode(report)
        try data.write(to: url, options: .atomic)
    }
}
