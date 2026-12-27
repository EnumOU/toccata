import AVFoundation
import Foundation
import Testing
@testable import ToccataCore

@Suite("Gapless AAC in ADTS")
struct ADTSGaplessTests {
    private func temporaryDirectory() throws -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    @Test("The engine aligns independently encoded tracks against the continuous waveform with EQ")
    func engineTransition() async throws {
        let dir = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let result = try await AACBoundaryProbe.measure(in: dir)
        #expect(result.tagged.passed, "\(result.tagged.notes)")
        #expect(result.tagged.detectedLagFrames == 0)
        #expect(result.tagged.lagCorrelation > 0.99)
        #expect(result.tagged.maxSilentRunFrames == 0)
        #expect((result.tagged.eqDeltaVsFlatRMS ?? 0) > 0.02)
        #expect(!result.bare.passed)
        let raw = try AVAudioFile(forReading: dir.appendingPathComponent("bare-0.aac"))
        let data = try Data(contentsOf: dir.appendingPathComponent("timed-1.aac"))
        let info = try #require(ADTSGaplessInfo.read(decodedFrames: nil) { data.prefix($0) })
        let expected = raw.length - result.bare.expectedBoundaryFrame + info.priming
        #expect(result.bare.detectedLagFrames == expected)
        #expect(result.bare.lagCorrelation > 0.99)
    }

    @Test("Local, range and progressive playback honor the same timeline and seek positions")
    func playbackPaths() async throws {
        let dir = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let original = dir.appendingPathComponent("original.m4a")
        let bare = dir.appendingPathComponent("bare.aac")
        let timed = dir.appendingPathComponent("timed.aac")
        let count: Int64 = 79_301
        try DeterministicAudioFileWriter.write(format: .aacM4A, to: original, frameCount: count, sampleRate: 48_000)
        try DeterministicAudioFileWriter.write(format: .aacADTS, to: bare, frameCount: count, sampleRate: 48_000)
        let data = try AACBoundaryProbe.taggedADTS(raw: bare, timingSource: original)
        try data.write(to: timed)
        let format = try DeterministicAudioFileWriter.makeStandardFloatFormat(sampleRate: 48_000, channels: 2)
        let reference = try ReferenceOfflineAudioPipeline.decodeFileToPlanarFloat(url: original, targetFormat: format)
        let server = ThrottledHTTPMediaServer()
        try await server.start()
        defer { server.stop() }
        let url = try server.register(
            id: "aac", data: data, contentType: "audio/aac",
            config: .init(initialBurstBytes: 5, chunkSizeBytes: 4096, chunkIntervalMilliseconds: 5)
        )
        for mode in [DeliveryMethod.localFile, .directStream, .transcoded] {
            let request = AudioStreamRequest(
                url: url, fileTypeHint: kAudioFileAAC_ADTSType, requestedMode: mode,
                negotiatedMethod: mode, sourceContainer: "aac", sourceCodec: "aac"
            )
            let source: AudioTrackSource = mode == .localFile
                ? .localFile(url: timed, title: "Test") : .httpStream(request, title: "Test")
            let decoder = try await AudioDecoderFactory.open(
                source: source, transport: URLSessionHTTPTransport(), outputRoute: "Offline"
            )
            defer { decoder.cancel() }
            #expect(decoder.currentFrame == 0)
            #expect(decoder.totalFrames == count)
            #expect(decoder.duration == Double(count) / 48_000)
            var samples = [[Float](), [Float]()]
            while let buffer = try decoder.readNextBuffer(frameCapacity: 509) {
                for channel in samples.indices {
                    samples[channel] += UnsafeBufferPointer(
                        start: buffer.floatChannelData![channel], count: Int(buffer.frameLength)
                    )
                }
            }
            #expect(decoder.currentFrame == count)
            for channel in samples.indices {
                #expect(samples[channel].count == count)
                let delta = zip(samples[channel], reference[channel]).map { abs($0 - $1) }.max() ?? 1
                #expect(delta < 0.0001, "\(mode) channel \(channel)")
            }
            if decoder.canSeekNatively {
                for frame in [count - 13, 0, 23_897, count] {
                    try decoder.seek(toFrame: frame)
                    #expect(decoder.currentFrame == frame)
                    let buffer = try decoder.readNextBuffer(frameCapacity: 512)
                    if frame == count {
                        #expect(buffer == nil)
                    } else {
                        let pcm = try #require(buffer)
                        #expect(pcm.frameLength == min(512, count - frame))
                        let actual = UnsafeBufferPointer(start: pcm.floatChannelData![0], count: Int(pcm.frameLength))
                        let delta = zip(actual, reference[0].dropFirst(Int(frame))).map { abs($0 - $1) }.max() ?? 1
                        #expect(delta < 0.0001, "\(mode) seek to \(frame)")
                    }
                }
            }
        }
    }

    @Test("Malformed or inconsistent timing and bare ADTS never trigger a fixed trim")
    func invalidTiming() throws {
        let dir = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let source = dir.appendingPathComponent("source.m4a")
        let bare = dir.appendingPathComponent("bare.aac")
        let frames: Int64 = 66_150
        try DeterministicAudioFileWriter.write(format: .aacM4A, to: source, frameCount: frames)
        try DeterministicAudioFileWriter.write(format: .aacADTS, to: bare, frameCount: frames)
        let bareData = try Data(contentsOf: bare)
        let original = try LocalFileAudioDecoder(url: bare, expectedDuration: 1.5)
        let padded = try #require(original.totalFrames)
        #expect(padded > frames)
        let valid = try AACBoundaryProbe.taggedADTS(raw: bare, timingSource: source)
        let first = try #require(ADTSGaplessInfo.read(decodedFrames: padded) { valid.prefix($0) })
        #expect(first.validFrames == frames)
        #expect(ADTSGaplessInfo.read(decodedFrames: frames) { valid.prefix($0) } == nil)
        var oversized = valid
        oversized.replaceSubrange(6..<10, with: [127, 127, 127, 127])
        var overflow = valid
        let field = try #require(overflow.firstRange(of: String(format: "%016llX", frames).utf8))
        overflow.replaceSubrange(field, with: "7FFFFFFFFFFFFFFF".utf8)
        for data in [bareData, oversized, overflow, Data(valid.prefix(14)), try Data(contentsOf: source)] {
            #expect(ADTSGaplessInfo.read(decodedFrames: nil) { data.prefix($0) } == nil)
        }
        var inconsistent = valid
        inconsistent.replaceSubrange(field, with: String(format: "%016llX", frames + 1024).utf8)
        let bad = dir.appendingPathComponent("inconsistent.aac")
        try inconsistent.write(to: bad)
        let decoded = try LocalFileAudioDecoder(url: bad)
        #expect(decoded.totalFrames == padded)
        #expect(decoded.currentFrame == 0)
        #expect(try LocalFileAudioDecoder(url: source).totalFrames == frames)
    }

    #if os(macOS)
    @Test("Native FFmpeg ADTS transcodes align using the original track duration over HTTP")
    func serverTranscode() async throws {
        guard let ffmpeg = FormatCompatibilityProbe.findExecutable(named: "ffmpeg") else { return }
        let dir = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let result = try await AACBoundaryProbe.measureTranscode(in: dir, ffmpeg: ffmpeg)
        #expect(result.passed, "\(result.notes)")
        #expect(result.detectedLagFrames == 0)
        #expect(result.lagCorrelation > 0.99)
        #expect(result.maxSilentRunFrames == 0)

        // Reopening at a nonzero StartTimeTicks yields a fresh encoder delay.
        // A stale runtime must not cut off the last half-second of the response.
        let file = dir.appendingPathComponent("transcode-0.aac")
        let data = try Data(contentsOf: file)
        let padded = try AVAudioFile(forReading: file).length
        let server = ThrottledHTTPMediaServer()
        try await server.start()
        defer { server.stop() }
        let url = try server.register(id: "seek", data: data, contentType: "audio/aac")
        for duration in [4.5, 4.0] {
            let request = AudioStreamRequest(
                url: url, fileTypeHint: kAudioFileAAC_ADTSType, expectedDuration: duration,
                requestedMode: .transcoded, negotiatedMethod: .transcoded, sourceCodec: "flac",
                negotiatedTranscodeContainer: "aac", negotiatedTranscodeCodec: "aac"
            )
            let decoder = try await AudioDecoderFactory.open(
                source: .httpStream(request, title: "Test"), transport: URLSessionHTTPTransport(),
                outputRoute: "Offline", startPositionSeconds: 3
            )
            defer { decoder.cancel() }
            var emitted: Int64 = 0
            while let buffer = try decoder.readNextBuffer(frameCapacity: 509) {
                emitted += Int64(buffer.frameLength)
            }
            #expect(emitted == (duration == 4.5 ? 66_150 : padded - 1024))
            #expect(decoder.currentFrame == emitted)
        }
    }
    #endif
}
