import AVFAudio
import Foundation
import Testing
@testable import ToccataCore

struct StereoOutputTests {
    private func stereoSignal(rate: Double, left: Double, right: Double) throws -> AVAudioPCMBuffer {
        let format = try #require(AVAudioFormat(standardFormatWithSampleRate: rate, channels: 2))
        let signal = try #require(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 32_768))
        signal.frameLength = signal.frameCapacity
        let channels = try #require(signal.floatChannelData)
        for (index, frequency) in [left, right].enumerated() {
            for frame in 0..<Int(signal.frameLength) {
                channels[index][frame] = Float(0.5 * sin(2 * .pi * frequency * Double(frame) / rate))
            }
        }
        return signal
    }

    @Test("Flat stereo preserves both channels sample for sample at unity gain",
          arguments: [44_100.0, 48_000.0, 96_000.0])
    func matchingRate(rate: Double) async throws {
        let signal = try stereoSignal(rate: rate, left: 997, right: 12_345)
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID()).caf")
        defer { try? FileManager.default.removeItem(at: url) }
        var settings = signal.format.settings
        settings[AVLinearPCMIsNonInterleaved] = false
        try AVAudioFile(forWriting: url, settings: settings).write(from: signal)

        let engine = AudioPlaybackEngine()
        try engine.enableOfflineRendering(sampleRate: rate)
        try await engine.loadForOfflineRendering(trackID: "stereo", source: .localFile(url: url, title: "Stereo"))
        defer { withExtendedLifetime(signal) {} }
        let source = try #require(signal.floatChannelData)
        for block in 0..<4 {
            if block == 2 { engine.setEQEnabled(false) }
            let output = try engine.renderOffline(frames: 4096)
            try #require(output.frameLength == 4096)
            defer { withExtendedLifetime(output) {} }
            let rendered = try #require(output.floatChannelData)
            for channel in 0..<2 {
                let expected = UnsafeBufferPointer(start: source[channel] + block * 4096, count: 4096)
                let actual = UnsafeBufferPointer(start: rendered[channel], count: 4096)
                #expect(actual.elementsEqual(expected))
            }
        }
    }

    // Feed the main mixer directly. The usual offline engine fixes the output
    // rate to the player rate and would test the decoder converter instead.
    @Test("Stereo output preserves upper treble and rejects ultrasonic aliases",
          arguments: [(44_100, 48_000), (48_000, 44_100), (96_000, 48_000)])
    func outputRateConversion(rates: (Int, Int)) throws {
        let (sourceRate, outputRate) = rates
        let downsampleHiRes = sourceRate == 96_000
        let input = try stereoSignal(rate: Double(sourceRate), left: 18_000, right: downsampleHiRes ? 28_000 : 1000)
        let output = try #require(AVAudioFormat(standardFormatWithSampleRate: Double(outputRate), channels: 2))
        let engine = AVAudioEngine()
        let player = AVAudioPlayerNode()
        engine.attach(player)
        engine.connect(player, to: engine.mainMixerNode, format: input.format)
        AudioPlaybackEngine.connectMixerOutput(in: engine, format: output)
        try engine.enableManualRenderingMode(.offline, format: output, maximumFrameCount: 4096)
        try engine.start()
        defer { engine.stop() }
        player.scheduleBuffer(input)
        player.play()

        // Discard startup and measure 80 ms (whole cycles at all test frequencies).
        let buffer = try #require(AVAudioPCMBuffer(pcmFormat: output, frameCapacity: 4096))
        let frames = AVAudioFrameCount(outputRate * 80 / 1000)
        for _ in 0..<2 {
            let status = try engine.renderOffline(frames, to: buffer)
            try #require(status == .success && buffer.frameLength == frames)
        }
        defer { withExtendedLifetime(buffer) {} }
        let channels = try #require(buffer.floatChannelData)
        func gainDB(_ side: Int) -> Double {
            let samples = UnsafeBufferPointer(start: channels[side], count: Int(frames))
            let energy = samples.reduce(0.0) { $0 + Double($1) * Double($1) }
            return 10 * log10(energy / Double(frames) / 0.125)
        }
        #expect(abs(gainDB(0)) < 0.1)
        if downsampleHiRes {
            #expect(gainDB(1) < -85)
        } else {
            #expect(abs(gainDB(1)) < 0.1)
        }
    }
}
