import AVFoundation
import AudioToolbox
import Foundation
@testable import ToccataCore

/// Measures the same AAC packets with and without a presentation timeline.
/// Only the fixture writer consults a second encode. Playback sees one file.
enum AACBoundaryProbe {
    static func taggedADTS(raw: URL, timingSource: URL) throws -> Data {
        var audioFile: AudioFileID?
        let open = AudioFileOpenURL(timingSource as CFURL, .readPermission, kAudioFileM4AType, &audioFile)
        guard open == noErr, let audioFile else {
            throw MeasurementFileError.extAudioFileError(operation: "Open AAC timing source", status: open)
        }
        defer { AudioFileClose(audioFile) }
        var table = AudioFilePacketTableInfo()
        var size = UInt32(MemoryLayout.size(ofValue: table))
        let status = AudioFileGetProperty(audioFile, kAudioFilePropertyPacketTableInfo, &size, &table)
        guard status == noErr, table.mNumberValidFrames > 0 else {
            throw MeasurementFileError.extAudioFileError(operation: "Read AAC timing", status: status)
        }
        let value = String(
            format: " 00000000 %08X %08X %016llX", table.mPrimingFrames,
            table.mRemainderFrames, table.mNumberValidFrames
        )
        let comment = Data(("\0engiTunSMPB\0" + value + "\0").utf8)
        // ID3v2.3 uses big-endian frame sizes and a syncsafe tag size.
        precondition(comment.count + 10 < 128)
        var result = Data([0x49, 0x44, 0x33, 3, 0, 0, 0, 0, 0, UInt8(comment.count + 10)])
        result.append(contentsOf: "COMM".utf8)
        result.append(contentsOf: [0, 0, 0, UInt8(comment.count), 0, 0])
        result.append(comment)
        result.append(try Data(contentsOf: raw))
        return result
    }

    static func measure(in directory: URL) async throws -> (tagged: BoundaryComparisonResult, bare: BoundaryComparisonResult) {
        let cut: Int64 = 66_150
        let reference = directory.appendingPathComponent("aac-reference.wav")
        try DeterministicAudioFileWriter.write(format: .wavPCM16, to: reference, frameCount: cut * 2)
        var raw: [URL] = []
        var tagged: [URL] = []
        for index in 0..<2 {
            let start = Int64(index) * cut
            let source = directory.appendingPathComponent("aac-\(index).m4a")
            let bare = directory.appendingPathComponent("bare-\(index).aac")
            let timed = directory.appendingPathComponent("timed-\(index).aac")
            try DeterministicAudioFileWriter.write(format: .aacM4A, to: source, startFrame: start, frameCount: cut)
            try DeterministicAudioFileWriter.write(format: .aacADTS, to: bare, startFrame: start, frameCount: cut)
            try taggedADTS(raw: bare, timingSource: source).write(to: timed)
            raw.append(bare)
            tagged.append(timed)
        }
        func compare(_ files: [URL], label: String) async throws -> BoundaryComparisonResult {
            try await AudioEngineMeasurementProbes.measureEngineGapless(
                label: label, continuousReferenceURL: reference, part1URL: files[0], part2URL: files[1],
                sampleRate: 44_100, channels: 2, boundaryFrame: cut, totalFrames: cut * 2,
                comparisonConfig: .aacTiming
            )
        }
        return (
            try await compare(tagged, label: "engine-aac-adts-itunsmpb-eq"),
            try await compare(raw, label: "engine-aac-adts-no-timing-control")
        )
    }

    #if os(macOS)
    /// Two actual, untagged server-style AAC responses. The only timeline
    /// supplied by the client is the original WAV runtime, as in PlaybackInfo.
    static func measureTranscode(in directory: URL, ffmpeg: String) async throws -> BoundaryComparisonResult {
        let cut: Int64 = 66_150
        let server = ThrottledHTTPMediaServer()
        try await server.start()
        defer { server.stop() }

        func source(_ index: Int64) throws -> AudioTrackSource {
            let wav = directory.appendingPathComponent("source-\(index).wav")
            let aac = directory.appendingPathComponent("transcode-\(index).aac")
            try DeterministicAudioFileWriter.write(format: .wavPCM16, to: wav, startFrame: index * cut, frameCount: cut)
            guard FormatCompatibilityProbe.runFFmpeg(
                ffmpegPath: ffmpeg, input: wav, output: aac, args: ["-c:a", "aac", "-b:a", "192k", "-f", "adts"]
            ) else { throw MeasurementFileError.audioFileWriteError("FFmpeg AAC transcode failed.") }
            let url = try server.register(
                id: "aac-\(index)", data: Data(contentsOf: aac), contentType: "audio/aac",
                config: .init(initialBurstBytes: 5, chunkSizeBytes: 8192, chunkIntervalMilliseconds: 10)
            )
            let request = AudioStreamRequest(
                url: url, fileTypeHint: kAudioFileAAC_ADTSType, expectedDuration: Double(cut) / 44_100,
                requestedMode: .transcoded, negotiatedMethod: .transcoded, sourceContainer: "wav",
                sourceCodec: "pcm_s16le", negotiatedTranscodeContainer: "aac", negotiatedTranscodeCodec: "aac"
            )
            return .httpStream(request, title: "AAC \(index)")
        }

        let eq = EqualizerProfile.engineAlignedNonFlat
        let rendered = try await AudioEngineMeasurementProbes.renderSourcesThroughEngine(
            first: source(0), second: source(1), sampleRate: 44_100, channels: 2, totalFrames: Int(2 * cut),
            eqConfig: .init(enabled: true, bands: eq.bands.map { Double($0.gainDB) }, gainDB: Double(eq.globalGainDB))
        )
        let continuous = directory.appendingPathComponent("transcode-reference.wav")
        try DeterministicAudioFileWriter.write(format: .wavPCM16, to: continuous, frameCount: cut * 2)
        let reference = try ReferenceOfflineAudioPipeline().renderSequence(
            trackURLs: [continuous], sampleRate: 44_100, channels: 2, equalizer: eq
        )
        return GaplessBoundaryAnalyzer.analyze(
            label: "engine-ffmpeg-aac-adts-transcoded-eq", scope: .engineOfflineVerification,
            reference: reference, rendered: rendered, boundaryFrames: [cut], equalizer: eq, config: .aacTiming
        )[0]
    }
    #endif
}
