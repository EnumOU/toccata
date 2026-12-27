import AVFoundation
import AudioToolbox
import Foundation
@testable import ToccataCore

public enum FormatCompatibilityProbe {
    public struct FormatTestCase: Sendable {
        public let formatID: String
        public let container: String
        public let codec: String
        public let sampleRate: Double
        public let channels: Int
        public let requiredDirectPlay: Bool
        public let fileTypeHint: AudioFileTypeID?
        public let singleFileURL: URL
        public let splitTrackURLs: [URL]?
        public let boundaryFrame: Int64?
    }

    public static func runFullMatrix(
        workingDirectory: URL,
        includeFFmpegFormats: Bool = true,
        equalizer: EqualizerProfile = .toccataMeasurementDefault
    ) throws -> [FormatProbeResult] {
        try FileManager.default.createDirectory(at: workingDirectory, withIntermediateDirectories: true)
        let signal = DeterministicAudioSignal()
        let cases = try generateTestCases(
            in: workingDirectory,
            signal: signal,
            includeFFmpegFormats: includeFFmpegFormats
        )

        var results: [FormatProbeResult] = []
        results.reserveCapacity(cases.count)

        for testCase in cases {
            let result = probe(testCase: testCase, signal: signal, equalizer: equalizer)
            results.append(result)
        }
        return results
    }

    public static func probe(
        testCase: FormatTestCase,
        signal: DeterministicAudioSignal = DeterministicAudioSignal(),
        equalizer: EqualizerProfile = .toccataMeasurementDefault
    ) -> FormatProbeResult {
        let fileSizeBytes = ((try? FileManager.default.attributesOfItem(atPath: testCase.singleFileURL.path)[.size]) as? NSNumber)?.uint64Value ?? 0

        // 1. AVAudioFile open + decode + seek probe.
        var avOpen = false
        var avDecode = false
        var avSeek = false
        var avFrames: Int64?
        var avError: String?

        do {
            let file = try AVAudioFile(forReading: testCase.singleFileURL)
            avOpen = true
            avFrames = file.length
            let fmt = file.processingFormat
            guard let buf = AVAudioPCMBuffer(pcmFormat: fmt, frameCapacity: 8192) else {
                throw GaplessRenderError.bufferAllocationFailed
            }
            try file.read(into: buf, frameCount: 8192)
            avDecode = buf.frameLength > 0

            if file.length > 16_384 {
                let targetFrame = file.length / 2
                file.framePosition = targetFrame
                buf.frameLength = 0
                try file.read(into: buf, frameCount: 4096)
                avSeek = buf.frameLength > 0
            } else {
                avSeek = avDecode
            }
        } catch {
            avError = describeError(error)
        }

        // 2. AudioFileStream + AudioConverter chunk-by-chunk streaming probe.
        var streamParse = false
        var streamDecode = false
        var streamBeforeEOF = false
        var streamError: String?

        do {
            let data = try Data(contentsOf: testCase.singleFileURL)
            let session = try AudioFileStreamDecoderSession(fileTypeHint: testCase.fileTypeHint)
            defer { session.close() }

            let chunkSize = 16_384
            var offset = 0
            var parseStatus: OSStatus = noErr
            while offset < data.count {
                let end = min(data.count, offset + chunkSize)
                let chunk = data.subdata(in: offset..<end)
                parseStatus = session.parse(chunk: chunk)
                if parseStatus != noErr {
                    break
                }
                offset = end
            }

            if parseStatus == noErr && session.totalPacketsParsed > 0 {
                streamParse = true
            } else if parseStatus != noErr {
                streamError = "AudioFileStreamParseBytes: \(formatOSStatus(parseStatus))"
            } else {
                streamError = "No packets parsed (ready=\(session.readyToProducePackets))"
            }

            if session.totalPCMFramesDecoded > 0 {
                streamDecode = true
                if let firstOffset = session.firstPacketByteOffset, firstOffset < Int64(data.count) {
                    streamBeforeEOF = true
                }
            } else if streamError == nil {
                streamError = "No PCM decoded (convertStatus=\(formatOSStatus(session.lastConvertStatus)))"
            }
        } catch {
            streamError = describeError(error)
        }

        // 3. Optional 2-track gapless boundary probe with real non-flat 6-band EQ.
        var gaplessLag: Int?
        var gaplessMaxAbs: Float?
        var gaplessPassed: Bool?
        var extraNotes: [String] = []

        if avDecode,
           let splitURLs = testCase.splitTrackURLs,
           splitURLs.count == 2,
           let boundaryFrame = testCase.boundaryFrame,
           testCase.channels == 2 {
            do {
                let totalFrames = Int(boundaryFrame * 2)
                let outputFormat = try DeterministicAudioFileWriter.makeStandardFloatFormat(
                    sampleRate: testCase.sampleRate,
                    channels: testCase.channels
                )
                let rawRef = signal.renderBuffer(
                    startFrame: 0,
                    frameCount: totalFrames,
                    sampleRate: testCase.sampleRate,
                    channels: testCase.channels
                )
                let eqReference = try ReferenceOfflineAudioPipeline.renderThroughEngine(
                    planarInput: rawRef.channelData,
                    totalFrames: totalFrames,
                    outputFormat: outputFormat,
                    equalizer: equalizer
                )
                let pipeline = ReferenceOfflineAudioPipeline()
                let rendered = try pipeline.renderSequence(
                    trackURLs: splitURLs,
                    sampleRate: testCase.sampleRate,
                    channels: testCase.channels,
                    equalizer: equalizer
                )
                let results = GaplessBoundaryAnalyzer.analyze(
                    label: testCase.formatID,
                    scope: .offlineReferenceHarness,
                    reference: eqReference,
                    rendered: rendered,
                    boundaryFrames: [boundaryFrame],
                    equalizer: equalizer,
                    config: testCase.fileTypeHint == kAudioFileAAC_ADTSType
                        ? BoundaryComparisonConfig(maxSearchLagFrames: 8192) : .strictLossless
                )
                if let r = results.first {
                    gaplessLag = r.detectedLagFrames
                    gaplessMaxAbs = r.maxAbsDelta
                    gaplessPassed = r.passed
                    if !r.passed {
                        extraNotes.append("Boundary: lag=\(r.detectedLagFrames) frames (\(String(format: "%.2f", r.detectedLagMilliseconds)) ms), peakDelta=\(String(format: "%.4f", r.maxAbsDelta)).")
                    }
                }
            } catch {
                extraNotes.append("Boundary check error: \(describeError(error)).")
            }
        }

        // 4. Determine recommendation.
        let recommendation: FormatDirectPlayRecommendation
        if !avOpen || !avDecode {
            recommendation = .transcodeOrIsolatedDecoderRequired
            extraNotes.append("Native AVAudioFile decode failed; negotiate Jellyfin transcode (e.g. FLAC/ALAC/AAC) or use an isolated decoder.")
        } else if !streamDecode || !streamBeforeEOF {
            recommendation = .directPlayRequiresFaststartOrRangeBuffering
            if !streamDecode {
                extraNotes.append("AVAudioFile decodes locally, but AudioFileStream failed (\(streamError ?? "unknown")); stream via HTTP Range / local file cache or AudioFileOpenWithCallbacks.")
            } else {
                extraNotes.append("Packets arrived only at EOF (e.g. trailing moov atom); requires faststart container, HTTP Range reads, or local buffering before play.")
            }
        } else if let lag = gaplessLag, lag != 0 {
            recommendation = .directPlayWithEncoderPaddingCompensation
            extraNotes.append("Raw decoder output has a \(lag)-frame shift against the original timeline. Gapless playback requires encoder timing information.")
        } else {
            recommendation = .directPlayEligible
            extraNotes.append("Direct-play eligible via native CoreAudio (AVAudioFile + progressive AudioFileStream).")
        }

        return FormatProbeResult(
            formatID: testCase.formatID,
            container: testCase.container,
            codec: testCase.codec,
            sampleRate: testCase.sampleRate,
            channels: testCase.channels,
            requiredDirectPlay: testCase.requiredDirectPlay,
            fileSizeBytes: fileSizeBytes,
            avAudioFileOpenPassed: avOpen,
            avAudioFileDecodePassed: avDecode,
            avAudioFileSeekPassed: avSeek,
            avAudioFileReportedFrames: avFrames,
            avAudioFileError: avError,
            audioFileStreamParsePassed: streamParse,
            audioFileStreamDecodePassed: streamDecode,
            audioFileStreamPacketsBeforeEOF: streamBeforeEOF,
            audioFileStreamError: streamError,
            gaplessLagFrames: gaplessLag,
            gaplessMaxAbsDelta: gaplessMaxAbs,
            gaplessPassed: gaplessPassed,
            recommendation: recommendation,
            notes: extraNotes.joined(separator: " ")
        )
    }

    private static func generateTestCases(
        in dir: URL,
        signal: DeterministicAudioSignal,
        includeFFmpegFormats: Bool
    ) throws -> [FormatTestCase] {
        var cases: [FormatTestCase] = []
        let stereoSeconds = 3.0

        func makeNativePair(
            id: String,
            container: String,
            codec: String,
            format: MeasurementAudioFormat,
            sampleRate: Double,
            channels: Int,
            requiredDirectPlay: Bool,
            includeSplit: Bool
        ) throws {
            let singleFrames = Int64(sampleRate * stereoSeconds)
            let singleURL = dir.appendingPathComponent("\(id)_single.\(format.fileExtension)")
            try DeterministicAudioFileWriter.write(
                signal: signal,
                format: format,
                to: singleURL,
                startFrame: 0,
                frameCount: singleFrames,
                sampleRate: sampleRate,
                channels: channels
            )

            var splitURLs: [URL]?
            var boundaryFrame: Int64?
            if includeSplit {
                let half = Int64(sampleRate * 1.5)
                let t1 = dir.appendingPathComponent("\(id)_part1.\(format.fileExtension)")
                let t2 = dir.appendingPathComponent("\(id)_part2.\(format.fileExtension)")
                try DeterministicAudioFileWriter.write(
                    signal: signal,
                    format: format,
                    to: t1,
                    startFrame: 0,
                    frameCount: half,
                    sampleRate: sampleRate,
                    channels: channels
                )
                try DeterministicAudioFileWriter.write(
                    signal: signal,
                    format: format,
                    to: t2,
                    startFrame: half,
                    frameCount: half,
                    sampleRate: sampleRate,
                    channels: channels
                )
                splitURLs = [t1, t2]
                boundaryFrame = half
            }

            cases.append(
                FormatTestCase(
                    formatID: id,
                    container: container,
                    codec: codec,
                    sampleRate: sampleRate,
                    channels: channels,
                    requiredDirectPlay: requiredDirectPlay,
                    fileTypeHint: format.audioFileTypeHint,
                    singleFileURL: singleURL,
                    splitTrackURLs: splitURLs,
                    boundaryFrame: boundaryFrame
                )
            )
        }

        // CoreAudio-native matrix (works on macOS & iOS without external binaries).
        try makeNativePair(id: "wav-pcm16-44100-2ch", container: "WAV", codec: "PCM 16-bit", format: .wavPCM16, sampleRate: 44_100, channels: 2, requiredDirectPlay: false, includeSplit: true)
        try makeNativePair(id: "caf-float32-48000-2ch", container: "CAF", codec: "PCM Float32", format: .cafFloat32, sampleRate: 48_000, channels: 2, requiredDirectPlay: false, includeSplit: true)
        try makeNativePair(id: "flac-44100-2ch", container: "FLAC", codec: "FLAC", format: .flac, sampleRate: 44_100, channels: 2, requiredDirectPlay: true, includeSplit: true)
        try makeNativePair(id: "flac-96000-2ch", container: "FLAC", codec: "FLAC 96kHz", format: .flac, sampleRate: 96_000, channels: 2, requiredDirectPlay: true, includeSplit: true)
        try makeNativePair(id: "alac-m4a-44100-2ch", container: "M4A", codec: "ALAC", format: .alacM4A, sampleRate: 44_100, channels: 2, requiredDirectPlay: true, includeSplit: true)
        try makeNativePair(id: "aac-m4a-44100-2ch", container: "M4A", codec: "AAC-LC", format: .aacM4A, sampleRate: 44_100, channels: 2, requiredDirectPlay: true, includeSplit: true)
        try makeNativePair(id: "aac-adts-44100-2ch", container: "ADTS", codec: "AAC-LC", format: .aacADTS, sampleRate: 44_100, channels: 2, requiredDirectPlay: true, includeSplit: true)
        try makeNativePair(id: "caf-51-48000-6ch", container: "CAF", codec: "PCM Float32 5.1", format: .cafFloat32, sampleRate: 48_000, channels: 6, requiredDirectPlay: false, includeSplit: false)
        try makeNativePair(id: "flac-51-48000-6ch", container: "FLAC", codec: "FLAC 5.1", format: .flac, sampleRate: 48_000, channels: 6, requiredDirectPlay: true, includeSplit: false)

        #if os(macOS)
        if includeFFmpegFormats, let ffmpegPath = findExecutable(named: "ffmpeg") {
            let wav44 = dir.appendingPathComponent("wav-pcm16-44100-2ch_single.wav")
            let wav44Part1 = dir.appendingPathComponent("wav-pcm16-44100-2ch_part1.wav")
            let wav44Part2 = dir.appendingPathComponent("wav-pcm16-44100-2ch_part2.wav")

            let wav48 = dir.appendingPathComponent("src_48000_2ch.wav")
            try DeterministicAudioFileWriter.write(
                signal: signal,
                format: .wavPCM16,
                to: wav48,
                startFrame: 0,
                frameCount: Int64(48_000 * stereoSeconds),
                sampleRate: 48_000,
                channels: 2
            )

            func addFFmpegCase(
                id: String,
                container: String,
                codec: String,
                ext: String,
                sampleRate: Double,
                channels: Int,
                requiredDirectPlay: Bool,
                hint: AudioFileTypeID?,
                sourceSingle: URL,
                sourceParts: (URL, URL, Int64)?,
                encodeArgs: [String]
            ) {
                let singleOut = dir.appendingPathComponent("\(id)_single.\(ext)")
                guard runFFmpeg(ffmpegPath: ffmpegPath, input: sourceSingle, output: singleOut, args: encodeArgs) else {
                    return
                }
                var splitOut: [URL]?
                var boundary: Int64?
                if let parts = sourceParts {
                    let p1 = dir.appendingPathComponent("\(id)_part1.\(ext)")
                    let p2 = dir.appendingPathComponent("\(id)_part2.\(ext)")
                    if runFFmpeg(ffmpegPath: ffmpegPath, input: parts.0, output: p1, args: encodeArgs),
                       runFFmpeg(ffmpegPath: ffmpegPath, input: parts.1, output: p2, args: encodeArgs) {
                        splitOut = [p1, p2]
                        boundary = parts.2
                    }
                }
                cases.append(
                    FormatTestCase(
                        formatID: id,
                        container: container,
                        codec: codec,
                        sampleRate: sampleRate,
                        channels: channels,
                        requiredDirectPlay: requiredDirectPlay,
                        fileTypeHint: hint,
                        singleFileURL: singleOut,
                        splitTrackURLs: splitOut,
                        boundaryFrame: boundary
                    )
                )
            }

            let half44 = Int64(44_100 * 1.5)
            // Required direct-play: MP3 (LAME 192k).
            addFFmpegCase(
                id: "mp3-lame-44100-2ch",
                container: "MP3",
                codec: "MP3 (LAME 192k)",
                ext: "mp3",
                sampleRate: 44_100,
                channels: 2,
                requiredDirectPlay: true,
                hint: kAudioFileMP3Type,
                sourceSingle: wav44,
                sourceParts: (wav44Part1, wav44Part2, half44),
                encodeArgs: ["-c:a", "libmp3lame", "-b:a", "192k"]
            )
            // Faststart M4A (AAC & ALAC) vs non-faststart M4A (moov at EOF).
            addFFmpegCase(
                id: "aac-m4a-faststart-44100-2ch",
                container: "M4A (faststart)",
                codec: "AAC-LC",
                ext: "m4a",
                sampleRate: 44_100,
                channels: 2,
                requiredDirectPlay: true,
                hint: kAudioFileM4AType,
                sourceSingle: wav44,
                sourceParts: (wav44Part1, wav44Part2, half44),
                encodeArgs: ["-c:a", "aac", "-b:a", "192k", "-movflags", "+faststart"]
            )
            addFFmpegCase(
                id: "aac-m4a-moov-end-44100-2ch",
                container: "M4A (moov at EOF)",
                codec: "AAC-LC",
                ext: "m4a",
                sampleRate: 44_100,
                channels: 2,
                requiredDirectPlay: true,
                hint: kAudioFileM4AType,
                sourceSingle: wav44,
                sourceParts: nil,
                encodeArgs: ["-c:a", "aac", "-b:a", "192k"]
            )
            addFFmpegCase(
                id: "alac-m4a-faststart-44100-2ch",
                container: "M4A (faststart)",
                codec: "ALAC",
                ext: "m4a",
                sampleRate: 44_100,
                channels: 2,
                requiredDirectPlay: true,
                hint: kAudioFileM4AType,
                sourceSingle: wav44,
                sourceParts: (wav44Part1, wav44Part2, half44),
                encodeArgs: ["-c:a", "alac", "-movflags", "+faststart"]
            )
            // Non-Apple containers to test native decoder failure / fallback behavior.
            addFFmpegCase(
                id: "ogg-opus-48000-2ch",
                container: "Ogg",
                codec: "Opus",
                ext: "opus",
                sampleRate: 48_000,
                channels: 2,
                requiredDirectPlay: false,
                hint: nil,
                sourceSingle: wav48,
                sourceParts: nil,
                encodeArgs: ["-c:a", "libopus", "-b:a", "128k"]
            )
            addFFmpegCase(
                id: "ogg-vorbis-44100-2ch",
                container: "Ogg",
                codec: "Vorbis",
                ext: "ogg",
                sampleRate: 44_100,
                channels: 2,
                requiredDirectPlay: false,
                hint: nil,
                sourceSingle: wav44,
                sourceParts: nil,
                encodeArgs: ["-c:a", "vorbis", "-strict", "-2", "-b:a", "128k"]
            )
            addFFmpegCase(
                id: "wma-wmav2-44100-2ch",
                container: "ASF/WMA",
                codec: "WMAv2",
                ext: "wma",
                sampleRate: 44_100,
                channels: 2,
                requiredDirectPlay: false,
                hint: nil,
                sourceSingle: wav44,
                sourceParts: nil,
                encodeArgs: ["-c:a", "wmav2", "-b:a", "128k"]
            )
        }
        #endif

        return cases
    }

    private static func describeError(_ error: Error) -> String {
        let ns = error as NSError
        if ns.domain == NSOSStatusErrorDomain {
            return "\(ns.domain): \(formatOSStatus(OSStatus(ns.code)))"
        }
        return "\(ns.domain) (\(ns.code)): \(error.localizedDescription)"
    }

    #if os(macOS)
    public static func findExecutable(named name: String) -> String? {
        let candidates = [
            "/opt/homebrew/bin/\(name)",
            "/usr/local/bin/\(name)",
            "/usr/bin/\(name)",
        ]
        for path in candidates where FileManager.default.isExecutableFile(atPath: path) {
            return path
        }
        return nil
    }

    static func runFFmpeg(ffmpegPath: String, input: URL, output: URL, args: [String]) -> Bool {
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: ffmpegPath)
        proc.arguments = ["-y", "-v", "error", "-i", input.path] + args + [output.path]
        proc.standardOutput = FileHandle.nullDevice
        proc.standardError = FileHandle.nullDevice
        do {
            try proc.run()
            proc.waitUntilExit()
            return proc.terminationStatus == 0 && FileManager.default.fileExists(atPath: output.path)
        } catch {
            return false
        }
    }
    #endif
}
