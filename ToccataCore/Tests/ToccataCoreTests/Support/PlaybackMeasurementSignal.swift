import AVFoundation
import AudioToolbox
import Foundation
@testable import ToccataCore

public enum MeasurementAudioFormat: String, CaseIterable, Sendable {
    case wavPCM16
    case cafFloat32
    case flac
    case alacM4A
    case aacM4A
    case aacADTS

    public var fileExtension: String {
        switch self {
        case .wavPCM16: "wav"
        case .cafFloat32: "caf"
        case .flac: "flac"
        case .alacM4A, .aacM4A: "m4a"
        case .aacADTS: "aac"
        }
    }

    public var audioFileTypeHint: AudioFileTypeID {
        switch self {
        case .wavPCM16: kAudioFileWAVEType
        case .cafFloat32: kAudioFileCAFType
        case .flac: kAudioFileFLACType
        case .alacM4A, .aacM4A: kAudioFileM4AType
        case .aacADTS: kAudioFileAAC_ADTSType
        }
    }
}

/// Deterministic, phase-coherent continuous multi-band signal spanning all six EQ bands.
/// Because each sample is an analytic sum of incommensurate sinusoids `(frame, channel, sampleRate)`,
/// any boundary split is mathematically continuous and any seek timestamp across multi-hour
/// durations has an unambiguous ground-truth waveform.
public struct DeterministicAudioSignal: Sendable {
    public let amplitude: Double

    // Incommensurate carrier frequencies targeting all 6 EQ bands (60, 230, 910, 3600, 8000, 14000 Hz)
    // plus a slow non-integer modulation carrier (37.173 Hz) so the composite period exceeds 10^9 s.
    private static let frequencies: [Double] = [
        37.173,
        83.219,
        241.37,
        919.13,
        3593.07,
        7993.19,
        12497.11,
    ]
    private static let weights: [Double] = [
        0.16,
        0.24,
        0.20,
        0.16,
        0.12,
        0.07,
        0.05,
    ]
    private static let phaseMultipliers: [Double] = [
        0.7,
        1.0,
        1.3,
        1.7,
        2.1,
        2.5,
        2.9,
    ]

    public init(amplitude: Double = 0.42) {
        self.amplitude = amplitude
    }

    @inline(__always)
    public func sample(frame: Int64, channel: Int, sampleRate: Double) -> Float {
        let t = Double(frame) / sampleRate
        let twoPi = 2.0 * Double.pi
        let chOffset = Double(channel) * 0.61803398875

        var sum = 0.0
        for k in 0..<Self.frequencies.count {
            let phase = twoPi * Self.frequencies[k] * t + chOffset * Self.phaseMultipliers[k]
            sum += Self.weights[k] * sin(phase)
        }
        let env = 0.84 + 0.16 * sin(twoPi * 0.431 * t + Double(channel) * 0.5)
        return Float(amplitude * env * sum)
    }

    /// High-speed exact phasor-recurrence fill re-anchored every 4096 frames so multi-hour track
    /// synthesis runs in seconds even in debug builds with < 1e-6 error vs `sample(...)`.
    public func fill(
        buffer: AVAudioPCMBuffer,
        startingAtFrame startFrame: Int64,
        frameCount: Int
    ) {
        guard let floatData = buffer.floatChannelData else { return }
        let sampleRate = buffer.format.sampleRate
        let channels = Int(buffer.format.channelCount)
        buffer.frameLength = AVAudioFrameCount(frameCount)

        let twoPi = 2.0 * Double.pi
        let invSR = 1.0 / sampleRate
        let blockSize = 4096

        // Precompute per-sample rotation factors (cos(w), sin(w)) for each carrier + envelope.
        let count = Self.frequencies.count
        var stepCos = [Double](repeating: 0, count: count)
        var stepSin = [Double](repeating: 0, count: count)
        for k in 0..<count {
            let w = twoPi * Self.frequencies[k] * invSR
            stepCos[k] = cos(w)
            stepSin[k] = sin(w)
        }
        let envW = twoPi * 0.431 * invSR
        let envStepCos = cos(envW)
        let envStepSin = sin(envW)

        let amp = amplitude
        let weights = Self.weights

        for ch in 0..<channels {
            let ptr = floatData[ch]
            let chOffset = Double(ch) * 0.61803398875
            let envOffset = Double(ch) * 0.5

            var offset = 0
            while offset < frameCount {
                let len = min(blockSize, frameCount - offset)
                let blockStartFrame = startFrame + Int64(offset)
                let t0 = Double(blockStartFrame) * invSR

                var re0 = cos(twoPi * Self.frequencies[0] * t0 + chOffset * Self.phaseMultipliers[0])
                var im0 = sin(twoPi * Self.frequencies[0] * t0 + chOffset * Self.phaseMultipliers[0])
                var re1 = cos(twoPi * Self.frequencies[1] * t0 + chOffset * Self.phaseMultipliers[1])
                var im1 = sin(twoPi * Self.frequencies[1] * t0 + chOffset * Self.phaseMultipliers[1])
                var re2 = cos(twoPi * Self.frequencies[2] * t0 + chOffset * Self.phaseMultipliers[2])
                var im2 = sin(twoPi * Self.frequencies[2] * t0 + chOffset * Self.phaseMultipliers[2])
                var re3 = cos(twoPi * Self.frequencies[3] * t0 + chOffset * Self.phaseMultipliers[3])
                var im3 = sin(twoPi * Self.frequencies[3] * t0 + chOffset * Self.phaseMultipliers[3])
                var re4 = cos(twoPi * Self.frequencies[4] * t0 + chOffset * Self.phaseMultipliers[4])
                var im4 = sin(twoPi * Self.frequencies[4] * t0 + chOffset * Self.phaseMultipliers[4])
                var re5 = cos(twoPi * Self.frequencies[5] * t0 + chOffset * Self.phaseMultipliers[5])
                var im5 = sin(twoPi * Self.frequencies[5] * t0 + chOffset * Self.phaseMultipliers[5])
                var re6 = cos(twoPi * Self.frequencies[6] * t0 + chOffset * Self.phaseMultipliers[6])
                var im6 = sin(twoPi * Self.frequencies[6] * t0 + chOffset * Self.phaseMultipliers[6])
                var envRe = cos(twoPi * 0.431 * t0 + envOffset)
                var envIm = sin(twoPi * 0.431 * t0 + envOffset)

                let c0 = stepCos[0], s0 = stepSin[0]
                let c1 = stepCos[1], s1 = stepSin[1]
                let c2 = stepCos[2], s2 = stepSin[2]
                let c3 = stepCos[3], s3 = stepSin[3]
                let c4 = stepCos[4], s4 = stepSin[4]
                let c5 = stepCos[5], s5 = stepSin[5]
                let c6 = stepCos[6], s6 = stepSin[6]
                let w0 = weights[0], w1 = weights[1], w2 = weights[2], w3 = weights[3]
                let w4 = weights[4], w5 = weights[5], w6 = weights[6]

                for i in 0..<len {
                    let sum = w0 * im0 + w1 * im1 + w2 * im2 + w3 * im3 + w4 * im4 + w5 * im5 + w6 * im6
                    let env = 0.84 + 0.16 * envIm
                    ptr[offset + i] = Float(amp * env * sum)

                    let nre0 = re0 * c0 - im0 * s0; im0 = re0 * s0 + im0 * c0; re0 = nre0
                    let nre1 = re1 * c1 - im1 * s1; im1 = re1 * s1 + im1 * c1; re1 = nre1
                    let nre2 = re2 * c2 - im2 * s2; im2 = re2 * s2 + im2 * c2; re2 = nre2
                    let nre3 = re3 * c3 - im3 * s3; im3 = re3 * s3 + im3 * c3; re3 = nre3
                    let nre4 = re4 * c4 - im4 * s4; im4 = re4 * s4 + im4 * c4; re4 = nre4
                    let nre5 = re5 * c5 - im5 * s5; im5 = re5 * s5 + im5 * c5; re5 = nre5
                    let nre6 = re6 * c6 - im6 * s6; im6 = re6 * s6 + im6 * c6; re6 = nre6
                    let nEnvRe = envRe * envStepCos - envIm * envStepSin
                    envIm = envRe * envStepSin + envIm * envStepCos
                    envRe = nEnvRe
                }
                offset += len
            }
        }
    }

    public func renderBuffer(
        startFrame: Int64,
        frameCount: Int,
        sampleRate: Double,
        channels: Int
    ) -> RenderedPCMBuffer {
        var planar = Array(repeating: [Float](repeating: 0, count: frameCount), count: channels)
        for ch in 0..<channels {
            for i in 0..<frameCount {
                planar[ch][i] = sample(frame: startFrame + Int64(i), channel: ch, sampleRate: sampleRate)
            }
        }
        return RenderedPCMBuffer(sampleRate: sampleRate, channelData: planar)
    }
}

public enum MeasurementFileError: Error, LocalizedError {
    case invalidAudioFormat(sampleRate: Double, channels: Int)
    case bufferAllocationFailed
    case extAudioFileError(operation: String, status: OSStatus)
    case audioFileWriteError(String)

    public var errorDescription: String? {
        switch self {
        case .invalidAudioFormat(let sampleRate, let channels):
            "Invalid audio format: \(sampleRate) Hz, \(channels) ch"
        case .bufferAllocationFailed:
            "Failed to allocate AVAudioPCMBuffer"
        case .extAudioFileError(let op, let status):
            "ExtAudioFile \(op) failed: \(formatOSStatus(status))"
        case .audioFileWriteError(let msg):
            "Audio file write error: \(msg)"
        }
    }
}

public enum DeterministicAudioFileWriter {
    public static func makeStandardFloatFormat(sampleRate: Double, channels: Int) throws -> AVAudioFormat {
        if channels <= 2 {
            guard let format = AVAudioFormat(
                commonFormat: .pcmFormatFloat32,
                sampleRate: sampleRate,
                channels: AVAudioChannelCount(channels),
                interleaved: false
            ) else {
                throw MeasurementFileError.invalidAudioFormat(sampleRate: sampleRate, channels: channels)
            }
            return format
        }
        let layoutTag: AudioChannelLayoutTag = switch channels {
        case 6: kAudioChannelLayoutTag_MPEG_5_1_A
        case 8: kAudioChannelLayoutTag_MPEG_7_1_A
        default: kAudioChannelLayoutTag_DiscreteInOrder | AudioChannelLayoutTag(channels)
        }
        guard let layout = AVAudioChannelLayout(layoutTag: layoutTag) else {
            throw MeasurementFileError.invalidAudioFormat(sampleRate: sampleRate, channels: channels)
        }
        return AVAudioFormat(
            commonFormat: .pcmFormatFloat32,
            sampleRate: sampleRate,
            interleaved: false,
            channelLayout: layout
        )
    }

    /// Streams deterministic frames to disk in bounded chunks (never buffering the full file in RAM).
    public static func write(
        signal: DeterministicAudioSignal = DeterministicAudioSignal(),
        format: MeasurementAudioFormat,
        to url: URL,
        startFrame: Int64 = 0,
        frameCount: Int64,
        sampleRate: Double = 44_100,
        channels: Int = 2,
        chunkFrames: Int = 65_536
    ) throws {
        try FileManager.default.createDirectory(
            at: url.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        if FileManager.default.fileExists(atPath: url.path) {
            try FileManager.default.removeItem(at: url)
        }

        let processingFormat = try makeStandardFloatFormat(sampleRate: sampleRate, channels: channels)
        guard let chunkBuffer = AVAudioPCMBuffer(
            pcmFormat: processingFormat,
            frameCapacity: AVAudioFrameCount(chunkFrames)
        ) else {
            throw MeasurementFileError.bufferAllocationFailed
        }

        switch format {
        case .wavPCM16:
            var settings: [String: Any] = [
                AVFormatIDKey: kAudioFormatLinearPCM,
                AVSampleRateKey: sampleRate,
                AVNumberOfChannelsKey: channels,
                AVLinearPCMBitDepthKey: 16,
                AVLinearPCMIsFloatKey: false,
                AVLinearPCMIsBigEndianKey: false,
                AVLinearPCMIsNonInterleaved: false,
            ]
            if channels > 2, let layoutData = channelLayoutData(for: processingFormat) {
                settings[AVChannelLayoutKey] = layoutData
            }
            let file = try AVAudioFile(
                forWriting: url,
                settings: settings,
                commonFormat: .pcmFormatFloat32,
                interleaved: false
            )
            try streamChunks(signal: signal, into: file, buffer: chunkBuffer, startFrame: startFrame, frameCount: frameCount, chunkFrames: chunkFrames)

        case .cafFloat32:
            var settings: [String: Any] = [
                AVFormatIDKey: kAudioFormatLinearPCM,
                AVSampleRateKey: sampleRate,
                AVNumberOfChannelsKey: channels,
                AVLinearPCMBitDepthKey: 32,
                AVLinearPCMIsFloatKey: true,
                AVLinearPCMIsBigEndianKey: false,
                AVLinearPCMIsNonInterleaved: false,
            ]
            if channels > 2, let layoutData = channelLayoutData(for: processingFormat) {
                settings[AVChannelLayoutKey] = layoutData
            }
            let file = try AVAudioFile(
                forWriting: url,
                settings: settings,
                commonFormat: .pcmFormatFloat32,
                interleaved: false
            )
            try streamChunks(signal: signal, into: file, buffer: chunkBuffer, startFrame: startFrame, frameCount: frameCount, chunkFrames: chunkFrames)

        case .flac:
            try writeViaExtAudioFile(
                signal: signal,
                url: url,
                fileType: kAudioFileFLACType,
                formatID: kAudioFormatFLAC,
                processingFormat: processingFormat,
                chunkBuffer: chunkBuffer,
                startFrame: startFrame,
                frameCount: frameCount,
                chunkFrames: chunkFrames,
                bitsPerChannel: 16
            )

        case .alacM4A:
            try writeViaExtAudioFile(
                signal: signal,
                url: url,
                fileType: kAudioFileM4AType,
                formatID: kAudioFormatAppleLossless,
                processingFormat: processingFormat,
                chunkBuffer: chunkBuffer,
                startFrame: startFrame,
                frameCount: frameCount,
                chunkFrames: chunkFrames,
                bitsPerChannel: 16
            )

        case .aacM4A:
            try writeViaExtAudioFile(
                signal: signal,
                url: url,
                fileType: kAudioFileM4AType,
                formatID: kAudioFormatMPEG4AAC,
                processingFormat: processingFormat,
                chunkBuffer: chunkBuffer,
                startFrame: startFrame,
                frameCount: frameCount,
                chunkFrames: chunkFrames,
                bitsPerChannel: 0
            )

        case .aacADTS:
            try writeViaExtAudioFile(
                signal: signal,
                url: url,
                fileType: kAudioFileAAC_ADTSType,
                formatID: kAudioFormatMPEG4AAC,
                processingFormat: processingFormat,
                chunkBuffer: chunkBuffer,
                startFrame: startFrame,
                frameCount: frameCount,
                chunkFrames: chunkFrames,
                bitsPerChannel: 0
            )
        }
    }

    private static func channelLayoutData(for format: AVAudioFormat) -> Data? {
        guard let layout = format.channelLayout else { return nil }
        let ptr = layout.layout
        return Data(bytes: ptr, count: MemoryLayout<AudioChannelLayout>.size)
    }

    private static func streamChunks(
        signal: DeterministicAudioSignal,
        into file: AVAudioFile,
        buffer: AVAudioPCMBuffer,
        startFrame: Int64,
        frameCount: Int64,
        chunkFrames: Int
    ) throws {
        var remaining = frameCount
        var cursor = startFrame
        while remaining > 0 {
            let count = Int(min(Int64(chunkFrames), remaining))
            signal.fill(buffer: buffer, startingAtFrame: cursor, frameCount: count)
            try file.write(from: buffer)
            cursor += Int64(count)
            remaining -= Int64(count)
        }
    }

    private static func writeViaExtAudioFile(
        signal: DeterministicAudioSignal,
        url: URL,
        fileType: AudioFileTypeID,
        formatID: AudioFormatID,
        processingFormat: AVAudioFormat,
        chunkBuffer: AVAudioPCMBuffer,
        startFrame: Int64,
        frameCount: Int64,
        chunkFrames: Int,
        bitsPerChannel: UInt32
    ) throws {
        var outputASBD = AudioStreamBasicDescription()
        outputASBD.mSampleRate = processingFormat.sampleRate
        outputASBD.mFormatID = formatID
        outputASBD.mChannelsPerFrame = processingFormat.channelCount
        if formatID == kAudioFormatAppleLossless {
            outputASBD.mFormatFlags = kAppleLosslessFormatFlag_16BitSourceData
        } else if formatID == kAudioFormatFLAC {
            outputASBD.mFormatFlags = kAppleLosslessFormatFlag_16BitSourceData
            outputASBD.mBitsPerChannel = 0
        } else {
            outputASBD.mBitsPerChannel = bitsPerChannel
        }

        var extFile: ExtAudioFileRef?
        let createStatus: OSStatus
        if let layout = processingFormat.channelLayout, processingFormat.channelCount > 2 {
            createStatus = ExtAudioFileCreateWithURL(
                url as CFURL,
                fileType,
                &outputASBD,
                layout.layout,
                AudioFileFlags.eraseFile.rawValue,
                &extFile
            )
        } else {
            createStatus = ExtAudioFileCreateWithURL(
                url as CFURL,
                fileType,
                &outputASBD,
                nil,
                AudioFileFlags.eraseFile.rawValue,
                &extFile
            )
        }
        guard createStatus == noErr, let file = extFile else {
            throw MeasurementFileError.extAudioFileError(operation: "ExtAudioFileCreateWithURL", status: createStatus)
        }
        defer { ExtAudioFileDispose(file) }

        var clientASBD = processingFormat.streamDescription.pointee
        let clientStatus = ExtAudioFileSetProperty(
            file,
            kExtAudioFileProperty_ClientDataFormat,
            UInt32(MemoryLayout<AudioStreamBasicDescription>.size),
            &clientASBD
        )
        guard clientStatus == noErr else {
            throw MeasurementFileError.extAudioFileError(operation: "SetClientDataFormat", status: clientStatus)
        }

        if let layout = processingFormat.channelLayout, processingFormat.channelCount > 2 {
            let layoutStatus = ExtAudioFileSetProperty(
                file,
                kExtAudioFileProperty_ClientChannelLayout,
                UInt32(MemoryLayout<AudioChannelLayout>.size),
                layout.layout
            )
            if layoutStatus != noErr {
                throw MeasurementFileError.extAudioFileError(operation: "SetClientChannelLayout", status: layoutStatus)
            }
        }

        var remaining = frameCount
        var cursor = startFrame
        while remaining > 0 {
            let count = Int(min(Int64(chunkFrames), remaining))
            signal.fill(buffer: chunkBuffer, startingAtFrame: cursor, frameCount: count)
            let writeStatus = ExtAudioFileWrite(file, UInt32(count), chunkBuffer.audioBufferList)
            guard writeStatus == noErr else {
                throw MeasurementFileError.extAudioFileError(operation: "ExtAudioFileWrite", status: writeStatus)
            }
            cursor += Int64(count)
            remaining -= Int64(count)
        }
    }
}
