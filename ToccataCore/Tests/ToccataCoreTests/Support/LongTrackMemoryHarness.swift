import AVFoundation
import Darwin
import Foundation
@testable import ToccataCore

public enum MemorySampler {
    public struct RawMemoryInfo: Sendable {
        public let physicalFootprintBytes: UInt64
        public let residentBytes: UInt64
        public let peakResidentBytes: UInt64
    }

    public static func current() -> RawMemoryInfo {
        var info = task_vm_info_data_t()
        var count = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.size)
            / mach_msg_type_number_t(MemoryLayout<natural_t>.size)
        let kerr: kern_return_t = withUnsafeMutablePointer(to: &info) { ptr in
            ptr.withMemoryRebound(to: integer_t.self, capacity: Int(count)) { intPtr in
                task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), intPtr, &count)
            }
        }
        guard kerr == KERN_SUCCESS else {
            return RawMemoryInfo(physicalFootprintBytes: 0, residentBytes: 0, peakResidentBytes: 0)
        }
        return RawMemoryInfo(
            physicalFootprintBytes: UInt64(info.phys_footprint),
            residentBytes: UInt64(info.resident_size),
            peakResidentBytes: UInt64(info.resident_size_peak)
        )
    }

    public static func snapshot(
        label: String,
        elapsedSeconds: Double,
        playbackPositionSeconds: Double? = nil
    ) -> MemorySnapshot {
        let info = current()
        return MemorySnapshot(
            label: label,
            elapsedSeconds: elapsedSeconds,
            playbackPositionSeconds: playbackPositionSeconds,
            physicalFootprintBytes: info.physicalFootprintBytes,
            residentBytes: info.residentBytes,
            peakResidentBytes: info.peakResidentBytes
        )
    }
}

/// Reusable protocol allowing playback engine to be plugged into the >1 hour
/// memory and seek harness without duplicating Mach memory sampling or report generation.
public protocol LongTrackPlaybackTarget: Sendable {
    var name: String { get }
    var scope: MeasurementScope { get }
    func open(url: URL, equalizer: EqualizerProfile) async throws
    func renderPlaybackWindow(seconds: Double) async throws
    func seekAndVerify(toSeconds targetSeconds: Double) async throws -> (actualFrame: Int64, decodedWindow: RenderedPCMBuffer)
    func close() async
}

public enum LongTrackMemoryHarness {
    public static let defaultSeekPositionsSeconds: [Double] = [
        0.0,
        900.0,   // 15:00
        1800.0,  // 30:00
        2700.0,  // 45:00
        3595.0,  // 59:55
        120.0,   // backward seek to 02:00
        3655.0,  // 60:55 (past 1 hour)
    ]

    /// Generates a real >1 hour audio track to `outputURL` in bounded chunks, plays windows through
    /// AVAudioEngine with real non-flat 6-band EQ, seeks across the full duration, verifies decoded
    /// waveform accuracy at every seek target, and measures resident & physical footprint memory.
    public static func runGeneratedLongTrack(
        outputURL: URL,
        format: MeasurementAudioFormat = .flac,
        durationSeconds: Double = 3660.0,
        sampleRate: Double = 44_100,
        channels: Int = 2,
        equalizer: EqualizerProfile = .toccataMeasurementDefault,
        seekPositionsSeconds: [Double] = defaultSeekPositionsSeconds,
        memoryBudgetBytes: UInt64 = 64 * 1024 * 1024
    ) throws -> LongTrackMemoryReport {
        precondition(durationSeconds > 3600.0, "Long-track measurement must exceed 1 hour (> 3600 s)")
        let signal = DeterministicAudioSignal()
        let totalFrames = Int64(durationSeconds * sampleRate)

        let clock = ContinuousClock()
        let genStart = clock.now
        try DeterministicAudioFileWriter.write(
            signal: signal,
            format: format,
            to: outputURL,
            startFrame: 0,
            frameCount: totalFrames,
            sampleRate: sampleRate,
            channels: channels,
            chunkFrames: 65_536
        )
        let genElapsed = durationSecondsBetween(genStart, clock.now)

        return try runOnFile(
            url: outputURL,
            trackFormat: format.rawValue,
            expectedSignal: signal,
            generationDurationSeconds: genElapsed,
            equalizer: equalizer,
            seekPositionsSeconds: seekPositionsSeconds,
            memoryBudgetBytes: memoryBudgetBytes
        )
    }

    /// Runs the bounded-buffer playback + seek + Mach memory measurement on any existing >1 hour audio file
    /// (such as a materialized AudioFixture).
    public static func runOnFile(
        url: URL,
        trackFormat: String,
        expectedSignal: DeterministicAudioSignal? = nil,
        generationDurationSeconds: Double = 0,
        equalizer: EqualizerProfile = .toccataMeasurementDefault,
        seekPositionsSeconds: [Double] = defaultSeekPositionsSeconds,
        memoryBudgetBytes: UInt64 = 64 * 1024 * 1024
    ) throws -> LongTrackMemoryReport {
        let attrs = try FileManager.default.attributesOfItem(atPath: url.path)
        let fileSizeBytes = (attrs[.size] as? NSNumber)?.uint64Value ?? 0

        let clock = ContinuousClock()
        let measureStart = clock.now
        var snapshots: [MemorySnapshot] = []
        var seeks: [SeekVerificationSample] = []

        func record(_ label: String, position: Double? = nil) {
            snapshots.append(
                MemorySampler.snapshot(
                    label: label,
                    elapsedSeconds: durationSecondsBetween(measureStart, clock.now),
                    playbackPositionSeconds: position
                )
            )
        }

        record("baseline")
        let baselineFootprint = snapshots[0].physicalFootprintBytes

        let trackDuration: Double
        let sampleRate: Double
        let channels: Int
        let totalFrames: Int64

        do {
            let audioFile = try AVAudioFile(forReading: url)
            let format = audioFile.processingFormat
            sampleRate = format.sampleRate
            channels = Int(format.channelCount)
            totalFrames = audioFile.length
            trackDuration = Double(totalFrames) / sampleRate

            let maxRenderFrames: AVAudioFrameCount = 4096
            let engine = AVAudioEngine()
            let playerNode = AVAudioPlayerNode()
            let eqNode = AVAudioUnitEQ(numberOfBands: max(equalizer.bands.count, 1))
            equalizer.apply(to: eqNode)

            engine.attach(playerNode)
            engine.attach(eqNode)
            engine.connect(playerNode, to: eqNode, format: format)
            engine.connect(eqNode, to: engine.mainMixerNode, format: format)
            engine.connect(engine.mainMixerNode, to: engine.outputNode, format: format)
            try engine.enableManualRenderingMode(.offline, format: format, maximumFrameCount: maxRenderFrames)
            try engine.start()

            defer {
                playerNode.stop()
                engine.stop()
            }

            guard let readBuffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: maxRenderFrames),
                  let renderBuffer = AVAudioPCMBuffer(pcmFormat: engine.manualRenderingFormat, frameCapacity: maxRenderFrames) else {
                throw GaplessRenderError.bufferAllocationFailed
            }

            record("after_open", position: 0)

            // Play 5 seconds sequentially in bounded 4096-frame chunks with real non-flat 6-band EQ active.
            let sequentialFrames = min(Int(sampleRate * 5.0), Int(totalFrames))
            var rendered = 0
            playerNode.play()
            while rendered < sequentialFrames {
                let count = AVAudioFrameCount(min(Int(maxRenderFrames), sequentialFrames - rendered))
                readBuffer.frameLength = 0
                try audioFile.read(into: readBuffer, frameCount: count)
                if readBuffer.frameLength == 0 { break }

                guard let copyBuf = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: readBuffer.frameLength),
                      let src = readBuffer.floatChannelData,
                      let dst = copyBuf.floatChannelData else {
                    throw GaplessRenderError.bufferAllocationFailed
                }
                copyBuf.frameLength = readBuffer.frameLength
                for ch in 0..<channels {
                    dst[ch].update(from: src[ch], count: Int(readBuffer.frameLength))
                }
                playerNode.scheduleBuffer(copyBuf)

                let status = try engine.renderOffline(readBuffer.frameLength, to: renderBuffer)
                if status != .success {
                    throw GaplessRenderError.offlineRenderStatus(status)
                }
                rendered += Int(renderBuffer.frameLength)
            }
            record("after_5s_playback", position: Double(rendered) / sampleRate)

            // Perform forward & backward seeks across the entire >1 hour duration.
            let verifyFrames = 4096
            for targetSeconds in seekPositionsSeconds where targetSeconds >= 0 && targetSeconds < trackDuration - 0.5 {
                let targetFrame = Int64((targetSeconds * sampleRate).rounded())
                let seekStart = clock.now

                playerNode.stop()
                audioFile.framePosition = targetFrame
                let actualFrame = audioFile.framePosition

                readBuffer.frameLength = 0
                try audioFile.read(into: readBuffer, frameCount: AVAudioFrameCount(verifyFrames))
                let readCount = Int(readBuffer.frameLength)

                // Feed the post-seek buffer through the active EQ engine.
                if readCount > 0,
                   let copyBuf = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(readCount)),
                   let src = readBuffer.floatChannelData,
                   let dst = copyBuf.floatChannelData {
                    copyBuf.frameLength = AVAudioFrameCount(readCount)
                    for ch in 0..<channels {
                        dst[ch].update(from: src[ch], count: readCount)
                    }
                    playerNode.play()
                    playerNode.scheduleBuffer(copyBuf)
                    _ = try engine.renderOffline(AVAudioFrameCount(readCount), to: renderBuffer)
                }

                let seekLatencyMS = durationSecondsBetween(seekStart, clock.now) * 1000.0

                // Verify seek accuracy against the analytic ground-truth signal when available.
                let correlation: Double?
                let maxErr: Float?
                let seekPassed: Bool
                if let signal = expectedSignal, readCount >= 1024, let src = readBuffer.floatChannelData {
                    var dot: Double = 0
                    var refE: Double = 0
                    var decE: Double = 0
                    var maxAbs: Float = 0
                    for ch in 0..<channels {
                        for i in 0..<readCount {
                            let expected = signal.sample(frame: actualFrame + Int64(i), channel: ch, sampleRate: sampleRate)
                            let actual = src[ch][i]
                            let d = abs(actual - expected)
                            if d > maxAbs { maxAbs = d }
                            dot += Double(expected) * Double(actual)
                            refE += Double(expected) * Double(expected)
                            decE += Double(actual) * Double(actual)
                        }
                    }
                    let denom = sqrt(refE * decE)
                    let measured = denom > 1e-12 ? dot / denom : 0
                    correlation = measured
                    maxErr = maxAbs
                    seekPassed = abs(actualFrame - targetFrame) <= 2 && measured > 0.999 && maxAbs < 1e-3
                } else {
                    // No reference was provided for this decoder-only position check.
                    correlation = nil
                    maxErr = nil
                    seekPassed = readCount > 0 && abs(actualFrame - targetFrame) <= 2
                }

                seeks.append(
                    SeekVerificationSample(
                        targetSeconds: targetSeconds,
                        actualFrame: actualFrame,
                        seekLatencyMilliseconds: seekLatencyMS,
                        waveformCorrelation: correlation,
                        maxAbsError: maxErr,
                        passed: seekPassed
                    )
                )
                record("seek_\(Int(targetSeconds))s", position: targetSeconds)
            }
        }

        record("after_close")

        let peakFootprint = snapshots.map(\.physicalFootprintBytes).max() ?? baselineFootprint
        let finalFootprint = snapshots.last?.physicalFootprintBytes ?? baselineFootprint
        let peakResident = snapshots.map(\.residentBytes).max() ?? 0
        let peakDelta = Int64(peakFootprint) - Int64(baselineFootprint)

        let uncompressedInt16 = UInt64(totalFrames) * UInt64(channels) * 2
        let uncompressedFloat32 = UInt64(totalFrames) * UInt64(channels) * 4

        let boundedMemoryPassed = peakDelta <= Int64(memoryBudgetBytes)
        let allSeeksPassed = !seeks.isEmpty && seeks.allSatisfy(\.passed)

        return LongTrackMemoryReport(
            scope: .offlineReferenceHarness,
            trackFormat: trackFormat,
            trackDurationSeconds: trackDuration,
            sampleRate: sampleRate,
            channels: channels,
            encodedFileSizeBytes: fileSizeBytes,
            uncompressedInt16PCMBytes: uncompressedInt16,
            uncompressedFloat32PCMBytes: uncompressedFloat32,
            generationDurationSeconds: generationDurationSeconds,
            baselinePhysicalFootprintBytes: baselineFootprint,
            peakPhysicalFootprintBytes: peakFootprint,
            finalPhysicalFootprintBytes: finalFootprint,
            peakDeltaPhysicalFootprintBytes: peakDelta,
            peakResidentBytes: peakResident,
            memoryBudgetBytes: memoryBudgetBytes,
            snapshots: snapshots,
            seeks: seeks,
            boundedMemoryPassed: boundedMemoryPassed,
            allSeeksPassed: allSeeksPassed
        )
    }
}

private func durationSecondsBetween(_ start: ContinuousClock.Instant, _ end: ContinuousClock.Instant) -> Double {
    let d = start.duration(to: end)
    return Double(d.components.seconds) + Double(d.components.attoseconds) / 1e18
}
