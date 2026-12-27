import Accelerate
import AudioToolbox
import AVFAudio
import CoreAudio

/// One reader per playback segment. Only the scheduler reads it. A seek or a new
/// track gets a fresh converter even if a previous read is still unwinding.
final class GraphPCMReader {
    let decoder: any AudioTrackDecoder
    private var converter: AVAudioConverter?
    private var decoderEnded = false
    private var stereoMix: StereoMix?

    init(_ decoder: any AudioTrackDecoder) {
        self.decoder = decoder
    }

    func read(frameCapacity: AVAudioFrameCount, targetFormat: AVAudioFormat) throws -> AVAudioPCMBuffer? {
        while !decoderEnded {
            guard let input = try decoder.readNextBuffer(frameCapacity: frameCapacity), input.frameLength > 0 else {
                decoderEnded = true
                break
            }
            let output = try convertToGraphFormat(input, targetFormat: targetFormat)
            // A short read can prime the converter without producing any frames.
            if output.frameLength > 0 { return output }
        }

        // Tell the resampler there are no more samples. Its delayed frames still
        // belong to this track for normalization and gapless boundary accounting.
        guard let converter else { return nil }
        let tail = try convert(nil, using: converter, capacity: frameCapacity)
        return tail.frameLength > 0 ? tail : nil
    }

    private func convertToGraphFormat(
        _ input: AVAudioPCMBuffer,
        targetFormat: AVAudioFormat
    ) throws -> AVAudioPCMBuffer {
        if formatsMatch(input.format, targetFormat) {
            if input.format.channelCount <= 2 || input.format.channelLayout == targetFormat.channelLayout {
                return input
            }
            return try remapChannels(input, to: targetFormat)
        }

        // Handle multichannel (>2ch) fold-down to stereo explicitly when channel counts differ
        // so discrete layouts never drop surround channels.
        var workingInput = input
        if input.format.channelCount > 2 && targetFormat.channelCount == 2 {
            let mix: StereoMix
            if let stereoMix, stereoMix.format == input.format {
                mix = stereoMix
            } else {
                mix = StereoMix(format: input.format)
                stereoMix = mix
            }
            workingInput = try mix.apply(to: input)
            if formatsMatch(workingInput.format, targetFormat) {
                return workingInput
            }
        } else if input.format.channelCount != targetFormat.channelCount && targetFormat.channelCount > 2 {
            // Cleanly adapt mono/stereo/7.1 to a multichannel (>2ch) graph format without layout mismatches.
            if let sameRateTarget = PCMFormatFactory.makeFloat32Format(
                sampleRate: input.format.sampleRate,
                channels: targetFormat.channelCount,
                channelLayout: targetFormat.channelLayout
            ) {
                workingInput = try remapChannels(input, to: sameRateTarget)
                if formatsMatch(workingInput.format, targetFormat) {
                    return workingInput
                }
            }
        }

        let current: AVAudioConverter
        if let converter, converter.inputFormat == workingInput.format, converter.outputFormat == targetFormat {
            current = converter
        } else {
            guard let created = AVAudioConverter(from: workingInput.format, to: targetFormat) else {
                throw AudioPlaybackError.converterFailed(-1, "Unable to create AVAudioConverter")
            }
            created.downmix = true
            if workingInput.format.sampleRate != targetFormat.sampleRate {
                created.sampleRateConverterQuality = AVAudioQuality.max.rawValue
            }
            converter = created
            current = created
        }
        let ratio = targetFormat.sampleRate / workingInput.format.sampleRate
        let capacity = AVAudioFrameCount(ceil(Double(workingInput.frameLength) * ratio) + 64)
        return try convert(workingInput, using: current, capacity: capacity)
    }

    private func convert(
        _ input: AVAudioPCMBuffer?, using converter: AVAudioConverter, capacity: AVAudioFrameCount
    ) throws -> AVAudioPCMBuffer {
        guard let output = AVAudioPCMBuffer(pcmFormat: converter.outputFormat, frameCapacity: capacity) else {
            throw AudioPlaybackError.converterFailed(-1, "Unable to allocate converted PCM buffer")
        }
        var error: NSError?
        var provided = false
        let status = converter.convert(to: output, error: &error) { _, outStatus in
            guard let input else {
                outStatus.pointee = .endOfStream
                return nil
            }
            if provided {
                outStatus.pointee = .noDataNow
                return nil
            }
            provided = true
            outStatus.pointee = .haveData
            return input
        }

        if let error {
            throw AudioPlaybackError.converterFailed(OSStatus(error.code), error.localizedDescription)
        }
        if status == .error {
            throw AudioPlaybackError.converterFailed(-1, "AVAudioConverter returned error")
        }
        return output
    }

    private func remapChannels(_ input: AVAudioPCMBuffer, to targetFormat: AVAudioFormat) throws -> AVAudioPCMBuffer {
        guard let outBuffer = AVAudioPCMBuffer(pcmFormat: targetFormat, frameCapacity: input.frameLength),
              let srcChannels = input.floatChannelData,
              let dstChannels = outBuffer.floatChannelData else {
            throw AudioPlaybackError.converterFailed(-1, "Channel remap allocation failed")
        }
        let frames = Int(input.frameLength)
        let srcCount = Int(input.format.channelCount)
        let dstCount = Int(targetFormat.channelCount)

        for ch in 0..<dstCount {
            if ch < srcCount {
                memcpy(dstChannels[ch], srcChannels[ch], frames * MemoryLayout<Float>.size)
            } else if srcCount == 1 && ch == 1 {
                memcpy(dstChannels[ch], srcChannels[0], frames * MemoryLayout<Float>.size)
            } else {
                memset(dstChannels[ch], 0, frames * MemoryLayout<Float>.size)
            }
        }
        // If folding e.g. 7.1 (8ch) into 5.1 (6ch), fold rear surrounds (6, 7) into Ls/Rs (4, 5).
        if srcCount >= 8 && dstCount == 6 {
            for i in 0..<frames {
                dstChannels[4][i] = (dstChannels[4][i] + srcChannels[6][i] * 0.7071) / 1.7071
                dstChannels[5][i] = (dstChannels[5][i] + srcChannels[7][i] * 0.7071) / 1.7071
            }
        }
        outBuffer.frameLength = input.frameLength
        return outBuffer
    }

    private func formatsMatch(_ a: AVAudioFormat, _ b: AVAudioFormat) -> Bool {
        a.sampleRate == b.sampleRate
            && a.channelCount == b.channelCount
            && a.commonFormat == b.commonFormat
            && a.isInterleaved == b.isInterleaved
    }
}

/// Compute fixed speaker weights once per format. Reserve enough headroom for
/// coincident peaks without clipping or changing the gain between buffers.
private struct StereoMix {
    let format: AVAudioFormat
    private let weights: [SIMD2<Float>]

    init(format: AVAudioFormat) {
        self.format = format
        let count = Int(format.channelCount)
        let labels = format.channelLayout.map(Self.labels) ?? []
        // Unlabeled PCM uses the same default layout as the streaming decoders.
        let fallback = PCMFormatFactory.makeFloat32Format(
            sampleRate: format.sampleRate, channels: format.channelCount
        )?.channelLayout.map(Self.labels) ?? []
        let raw = (0..<count).map { index -> SIMD2<Float> in
            if labels.indices.contains(index), let pair = Self.weight(labels[index]) { return pair }
            if fallback.indices.contains(index), let pair = Self.weight(fallback[index]) { return pair }
            return index.isMultiple(of: 2) ? [1, 0] : [0, 1]
        }
        let sum = raw.reduce(.zero, +)
        let divisor = max(1, sum.x, sum.y)
        weights = raw.map { $0 / divisor }
    }

    private static func weight(_ label: AudioChannelLabel) -> SIMD2<Float>? {
        let surround = Float(0.5).squareRoot()
        switch label {
        case kAudioChannelLabel_Left: return [1, 0]
        case kAudioChannelLabel_Right: return [0, 1]
        case kAudioChannelLabel_Center: return [surround, surround]
        case kAudioChannelLabel_LFEScreen, kAudioChannelLabel_CenterSurround: return [0.5, 0.5]
        case kAudioChannelLabel_LeftSurround, kAudioChannelLabel_RearSurroundLeft,
             kAudioChannelLabel_LeftSurroundDirect, kAudioChannelLabel_LeftCenter: return [surround, 0]
        case kAudioChannelLabel_RightSurround, kAudioChannelLabel_RearSurroundRight,
             kAudioChannelLabel_RightSurroundDirect, kAudioChannelLabel_RightCenter: return [0, surround]
        default: return nil
        }
    }

    private static func labels(_ layout: AVAudioChannelLayout) -> [AudioChannelLabel] {
        if layout.layoutTag == kAudioChannelLayoutTag_UseChannelDescriptions {
            return AudioChannelLayout.UnsafePointer(layout.layout).map(\.mChannelLabel)
        }
        let bitmap = layout.layoutTag == kAudioChannelLayoutTag_UseChannelBitmap
        let property = bitmap ? kAudioFormatProperty_ChannelLayoutForBitmap : kAudioFormatProperty_ChannelLayoutForTag
        var key = bitmap ? layout.layout.pointee.mChannelBitmap.rawValue : layout.layoutTag
        let count = Int(layout.channelCount)
        let buffer = AudioChannelLayout.allocate(maximumDescriptions: count)
        defer { buffer.unsafeMutablePointer.deallocate() }
        var size = UInt32(AudioChannelLayout.sizeInBytes(maximumDescriptions: count))
        let status = AudioFormatGetProperty(
            property, UInt32(MemoryLayout.size(ofValue: key)), &key, &size, buffer.unsafeMutablePointer
        )
        guard status == noErr, buffer.count == count else { return [] }
        return buffer.map(\.mChannelLabel)
    }

    func apply(to input: AVAudioPCMBuffer) throws -> AVAudioPCMBuffer {
        guard let stereo = PCMFormatFactory.makeFloat32Format(sampleRate: format.sampleRate, channels: 2),
              let output = AVAudioPCMBuffer(pcmFormat: stereo, frameCapacity: input.frameLength),
              let source = input.floatChannelData, let dest = output.floatChannelData else {
            throw AudioPlaybackError.converterFailed(-1, "Multichannel downmix allocation failed")
        }
        output.frameLength = input.frameLength
        let frames = vDSP_Length(input.frameLength)
        for side in 0..<2 {
            vDSP_vclr(dest[side], 1, frames)
            for (index, pair) in weights.enumerated() where pair[side] != 0 {
                var gain = pair[side]
                vDSP_vsma(source[index], 1, &gain, dest[side], 1, dest[side], 1, frames)
            }
        }
        return output
    }
}
