import Darwin
import Foundation

enum AudioFixtureSynthesis {
    enum Spec: Sendable {
        case continuous(startFrame: Int64, frameCount: Int64, totalContinuousFrames: Int64)
        case studio48kHz(frameCount: Int64)
        case hiRes96kHz(frameCount: Int64)
        case surround51(frameCount: Int64)
        case longFormSparse(frameCount: Int64, markers: [AudioFixture.SeekMarker])

        var channels: Int {
            switch self {
            case .continuous, .studio48kHz, .hiRes96kHz: 2
            case .surround51: 6
            case .longFormSparse: 1
            }
        }

        var sampleRate: Double {
            switch self {
            case .continuous: 44_100
            case .studio48kHz, .surround51: 48_000
            case .hiRes96kHz: 96_000
            case .longFormSparse: 8_000
            }
        }
    }

    private static let twoPi = 2.0 * Double.pi
    private static let chunkFrameCount: Int64 = 16_384

    static func spec(for fixture: AudioFixture) -> Spec? {
        switch fixture.id {
        case AudioFixtures.continuousOriginal.id:
            guard matchesMetadata(fixture, expected: AudioFixtures.continuousOriginal) else { return nil }
            return .continuous(
                startFrame: 0,
                frameCount: fixture.frameCount,
                totalContinuousFrames: AudioFixtures.continuousTotalFrames
            )
        case AudioFixtures.continuousPart1.id:
            guard matchesMetadata(fixture, expected: AudioFixtures.continuousPart1) else { return nil }
            return .continuous(
                startFrame: 0,
                frameCount: fixture.frameCount,
                totalContinuousFrames: AudioFixtures.continuousTotalFrames
            )
        case AudioFixtures.continuousPart2.id:
            guard matchesMetadata(fixture, expected: AudioFixtures.continuousPart2) else { return nil }
            return .continuous(
                startFrame: AudioFixtures.continuousSplitFrame,
                frameCount: fixture.frameCount,
                totalContinuousFrames: AudioFixtures.continuousTotalFrames
            )
        case AudioFixtures.studio48kHz.id:
            guard matchesMetadata(fixture, expected: AudioFixtures.studio48kHz) else { return nil }
            return .studio48kHz(frameCount: fixture.frameCount)
        case AudioFixtures.hiRes96kHz.id:
            guard matchesMetadata(fixture, expected: AudioFixtures.hiRes96kHz) else { return nil }
            return .hiRes96kHz(frameCount: fixture.frameCount)
        case AudioFixtures.surround51.id:
            guard matchesMetadata(fixture, expected: AudioFixtures.surround51) else { return nil }
            return .surround51(frameCount: fixture.frameCount)
        case AudioFixtures.longFormTrack.id:
            guard matchesMetadata(fixture, expected: AudioFixtures.longFormTrack) else { return nil }
            return .longFormSparse(frameCount: fixture.frameCount, markers: AudioFixtures.longFormSeekMarkers)
        default:
            return nil
        }
    }

    private static func matchesMetadata(_ candidate: AudioFixture, expected: AudioFixture) -> Bool {
        candidate.sampleRate == expected.sampleRate
            && candidate.channels == expected.channels
            && candidate.frameCount == expected.frameCount
            && candidate.bitDepth == expected.bitDepth
            && candidate.channelLayout == expected.channelLayout
    }

    // MARK: - Materialization

    static func materialize(_ fixture: AudioFixture, spec: Spec, in directory: URL) throws -> URL {
        let fileManager = FileManager.default
        try fileManager.createDirectory(at: directory, withIntermediateDirectories: true)

        let destinationURL = directory.appendingPathComponent(fixture.fileName, isDirectory: false)
        let header = makeWAVHeader(for: fixture)

        if isValidExistingFile(at: destinationURL, expectedHeader: header, expectedSize: fixture.expectedByteCount) {
            return destinationURL
        }

        let tempURL = directory.appendingPathComponent(
            ".\(fixture.id).\(UUID().uuidString).tmp",
            isDirectory: false
        )

        var wroteAndMoved = false
        defer {
            if !wroteAndMoved {
                try? fileManager.removeItem(at: tempURL)
            }
        }

        try writeWAVFile(at: tempURL, fixture: fixture, spec: spec, header: header)

        if Darwin.rename(tempURL.path, destinationURL.path) != 0 {
            let code = errno
            throw AudioFixtureError.ioFailure(
                "Failed to move \(tempURL.lastPathComponent) to \(destinationURL.lastPathComponent) (errno \(code))."
            )
        }
        wroteAndMoved = true
        return destinationURL
    }

    private static func isValidExistingFile(
        at url: URL,
        expectedHeader: Data,
        expectedSize: Int64
    ) -> Bool {
        guard let attributes = try? FileManager.default.attributesOfItem(atPath: url.path),
              let fileSize = attributes[.size] as? NSNumber,
              fileSize.int64Value == expectedSize
        else {
            return false
        }

        guard let handle = try? FileHandle(forReadingFrom: url) else {
            return false
        }
        defer { try? handle.close() }

        guard let existingHeader = try? handle.read(upToCount: expectedHeader.count),
              existingHeader == expectedHeader
        else {
            return false
        }
        return true
    }

    private static func writeWAVFile(
        at url: URL,
        fixture: AudioFixture,
        spec: Spec,
        header: Data
    ) throws {
        let fd = Darwin.open(url.path, O_RDWR | O_CREAT | O_TRUNC, 0o644)
        guard fd >= 0 else {
            throw AudioFixtureError.ioFailure("Failed to open \(url.path) for writing (errno \(errno)).")
        }
        var closed = false
        defer {
            if !closed {
                _ = Darwin.close(fd)
            }
        }

        switch spec {
        case .longFormSparse(_, let markers):
            guard Darwin.ftruncate(fd, off_t(fixture.expectedByteCount)) == 0 else {
                throw AudioFixtureError.ioFailure("Failed to set sparse file length to \(fixture.expectedByteCount) (errno \(errno)).")
            }
            try writeAll(header, to: fd)

            let headerLength = Int64(header.count)
            let bytesPerFrame = Int64(fixture.channels * (fixture.bitDepth / 8))
            let sortedMarkers = markers.sorted { $0.startFrame < $1.startFrame }

            var writtenSpans: [Range<Int64>] = [0 ..< headerLength]
            for marker in sortedMarkers {
                let offset = headerLength + marker.startFrame * bytesPerFrame
                let byteLength = marker.frameCount * bytesPerFrame
                guard Darwin.lseek(fd, off_t(offset), SEEK_SET) == off_t(offset) else {
                    throw AudioFixtureError.ioFailure("Failed to seek to byte offset \(offset) (errno \(errno)).")
                }
                try writeSynthesizedRange(
                    spec: spec,
                    frameRange: marker.frameRange,
                    to: fd
                )
                writtenSpans.append(offset ..< (offset + byteLength))
            }

            punchSilentHoles(in: fd, totalBytes: fixture.expectedByteCount, preservedSpans: writtenSpans)

        case .continuous, .studio48kHz, .hiRes96kHz, .surround51:
            try writeAll(header, to: fd)
            try writeSynthesizedRange(
                spec: spec,
                frameRange: 0 ..< fixture.frameCount,
                to: fd
            )
        }

        closed = true
        if Darwin.close(fd) != 0 {
            throw AudioFixtureError.ioFailure("Failed to close \(url.path) (errno \(errno)).")
        }
    }

    /// Best-effort APFS hole punching for silent byte gaps between seek markers.
    ///
    /// Preserves every byte in `preservedSpans` untouched; if the underlying filesystem
    /// does not support `F_PUNCHHOLE`, the file remains a standard zero-filled PCM WAV.
    private static func punchSilentHoles(
        in fd: Int32,
        totalBytes: Int64,
        preservedSpans: [Range<Int64>]
    ) {
        let queriedHoleSize = Int64(Darwin.fpathconf(fd, _PC_MIN_HOLE_SIZE))
        let alignment: Int64 = queriedHoleSize > 0 ? queriedHoleSize : 4_096

        let sorted = preservedSpans.sorted { $0.lowerBound < $1.lowerBound }
        var merged: [Range<Int64>] = []
        for span in sorted {
            if let last = merged.last, span.lowerBound <= last.upperBound {
                merged[merged.count - 1] = last.lowerBound ..< max(last.upperBound, span.upperBound)
            } else {
                merged.append(span)
            }
        }

        var cursor: Int64 = 0
        for span in merged {
            punchAlignedHole(in: fd, from: cursor, to: span.lowerBound, alignment: alignment)
            cursor = max(cursor, span.upperBound)
        }
        punchAlignedHole(in: fd, from: cursor, to: totalBytes, alignment: alignment)
    }

    private static func punchAlignedHole(
        in fd: Int32,
        from gapStart: Int64,
        to gapEnd: Int64,
        alignment: Int64
    ) {
        let alignedStart = ((gapStart + alignment - 1) / alignment) * alignment
        let alignedEnd = (gapEnd / alignment) * alignment
        let holeLength = alignedEnd - alignedStart
        guard holeLength >= alignment else { return }

        var punch = fpunchhole_t(
            fp_flags: 0,
            reserved: 0,
            fp_offset: off_t(alignedStart),
            fp_length: off_t(holeLength)
        )
        _ = Darwin.fcntl(fd, F_PUNCHHOLE, &punch)
    }

    private static func writeSynthesizedRange(
        spec: Spec,
        frameRange: Range<Int64>,
        to fd: Int32
    ) throws {
        var cursor = frameRange.lowerBound
        while cursor < frameRange.upperBound {
            let chunkEnd = min(cursor + chunkFrameCount, frameRange.upperBound)
            let samples = synthesizeInterleavedPCM16(spec: spec, frameRange: cursor ..< chunkEnd)
            let data = encodeLittleEndianPCM16(samples)
            try writeAll(data, to: fd)
            cursor = chunkEnd
        }
    }

    private static func writeAll(_ data: Data, to fd: Int32) throws {
        try data.withUnsafeBytes { rawBuffer in
            guard let baseAddress = rawBuffer.baseAddress else { return }
            var remaining = rawBuffer.count
            var writtenTotal = 0
            while remaining > 0 {
                let result = Darwin.write(fd, baseAddress.advanced(by: writtenTotal), remaining)
                if result < 0 {
                    if errno == EINTR { continue }
                    throw AudioFixtureError.ioFailure("Write failed with errno \(errno).")
                }
                guard result > 0 else {
                    throw AudioFixtureError.ioFailure("Writing the fixture made no progress.")
                }
                writtenTotal += result
                remaining -= result
            }
        }
    }

    // MARK: - WAV Headers

    static func makeWAVHeader(for fixture: AudioFixture) -> Data {
        let channels = UInt16(fixture.channels)
        let sampleRate = UInt32(fixture.sampleRate)
        let bitsPerSample = UInt16(fixture.bitDepth)
        let blockAlign = channels * (bitsPerSample / 8)
        let byteRate = sampleRate * UInt32(blockAlign)
        let dataByteCount = UInt32(fixture.frameCount * Int64(blockAlign))

        var header = Data()
        if let channelMask = fixture.channelLayout.waveChannelMask {
            header.reserveCapacity(68)
            header.append(contentsOf: "RIFF".utf8)
            appendLE(UInt32(60) + dataByteCount, to: &header)
            header.append(contentsOf: "WAVE".utf8)

            header.append(contentsOf: "fmt ".utf8)
            appendLE(UInt32(40), to: &header)
            appendLE(UInt16(0xFFFE), to: &header) // WAVE_FORMAT_EXTENSIBLE
            appendLE(channels, to: &header)
            appendLE(sampleRate, to: &header)
            appendLE(byteRate, to: &header)
            appendLE(blockAlign, to: &header)
            appendLE(bitsPerSample, to: &header)
            appendLE(UInt16(22), to: &header) // cbSize
            appendLE(bitsPerSample, to: &header) // wValidBitsPerSample
            appendLE(channelMask, to: &header) // dwChannelMask
            // KSDATAFORMAT_SUBTYPE_PCM: 00000001-0000-0010-8000-00aa00389b71
            header.append(contentsOf: [
                0x01, 0x00, 0x00, 0x00,
                0x00, 0x00, 0x10, 0x00,
                0x80, 0x00, 0x00, 0xAA,
                0x00, 0x38, 0x9B, 0x71
            ])

            header.append(contentsOf: "data".utf8)
            appendLE(dataByteCount, to: &header)
        } else {
            header.reserveCapacity(44)
            header.append(contentsOf: "RIFF".utf8)
            appendLE(UInt32(36) + dataByteCount, to: &header)
            header.append(contentsOf: "WAVE".utf8)

            header.append(contentsOf: "fmt ".utf8)
            appendLE(UInt32(16), to: &header)
            appendLE(UInt16(1), to: &header) // WAVE_FORMAT_PCM
            appendLE(channels, to: &header)
            appendLE(sampleRate, to: &header)
            appendLE(byteRate, to: &header)
            appendLE(blockAlign, to: &header)
            appendLE(bitsPerSample, to: &header)

            header.append(contentsOf: "data".utf8)
            appendLE(dataByteCount, to: &header)
        }
        return header
    }

    private static func appendLE<T: FixedWidthInteger>(_ value: T, to data: inout Data) {
        var little = value.littleEndian
        withUnsafeBytes(of: &little) { data.append(contentsOf: $0) }
    }

    private static func encodeLittleEndianPCM16(_ samples: [Int16]) -> Data {
        var data = Data(count: samples.count * MemoryLayout<Int16>.size)
        data.withUnsafeMutableBytes { rawBuffer in
            let destination = rawBuffer.bindMemory(to: Int16.self)
            for index in samples.indices {
                destination[index] = samples[index].littleEndian
            }
        }
        return data
    }

    // MARK: - Deterministic PCM16 Synthesis

    static func synthesizeInterleavedPCM16(spec: Spec, frameRange: Range<Int64>) -> [Int16] {
        let count = Int(frameRange.upperBound - frameRange.lowerBound)
        guard count > 0 else { return [] }

        let channels = spec.channels
        var output = [Int16](repeating: 0, count: count * channels)

        switch spec {
        case .continuous(let startFrame, _, let totalContinuousFrames):
            let sampleRate = spec.sampleRate
            let fadeFrames: Int64 = 441 // 10 ms on outer endpoints only; never at internal splice
            for localOffset in 0 ..< count {
                let globalFrame = startFrame + frameRange.lowerBound + Int64(localOffset)
                let t = Double(globalFrame) / sampleRate
                let env = edgeEnvelope(frame: globalFrame, totalFrames: totalContinuousFrames, fadeFrames: fadeFrames)
                let mod = 1.0 + 0.06 * sin(twoPi * 0.37 * t)
                let glideTime = t + 0.0075 * t * t

                let left = (
                    0.22 * sin(twoPi * 110.0 * glideTime)
                    + 0.24 * sin(twoPi * 220.0 * glideTime + 0.3)
                    + 0.18 * sin(twoPi * 329.6275569 * glideTime + 0.7)
                    + 0.12 * sin(twoPi * 659.2551138 * glideTime + 1.1)
                    + 0.06 * sin(twoPi * 1760.0 * glideTime + 1.5)
                ) * mod * env

                let right = (
                    0.20 * sin(twoPi * 110.0 * glideTime + 0.25)
                    + 0.24 * sin(twoPi * 277.1826310 * glideTime + 0.5)
                    + 0.18 * sin(twoPi * 440.0 * glideTime + 0.9)
                    + 0.12 * sin(twoPi * 880.0 * glideTime + 1.3)
                    + 0.06 * sin(twoPi * 2637.0204553 * glideTime + 1.7)
                ) * (2.0 - mod) * env

                let base = localOffset * 2
                output[base] = quantize(left)
                output[base + 1] = quantize(right)
            }

        case .studio48kHz(let totalFrames):
            let sampleRate = spec.sampleRate
            let fadeFrames: Int64 = 480 // 10 ms
            for localOffset in 0 ..< count {
                let frame = frameRange.lowerBound + Int64(localOffset)
                let t = Double(frame) / sampleRate
                let env = edgeEnvelope(frame: frame, totalFrames: totalFrames, fadeFrames: fadeFrames)

                let left = (
                    0.32 * sin(twoPi * 293.6647679 * t)
                    + 0.22 * sin(twoPi * 587.3295358 * t)
                    + 0.12 * sin(twoPi * 1174.6590717 * t)
                ) * env

                let right = (
                    0.32 * sin(twoPi * 369.9944227 * t)
                    + 0.22 * sin(twoPi * 440.0 * t)
                    + 0.12 * sin(twoPi * 1479.9776908 * t)
                ) * env

                let base = localOffset * 2
                output[base] = quantize(left)
                output[base + 1] = quantize(right)
            }

        case .hiRes96kHz(let totalFrames):
            let sampleRate = spec.sampleRate
            let fadeFrames: Int64 = 960 // 10 ms
            for localOffset in 0 ..< count {
                let frame = frameRange.lowerBound + Int64(localOffset)
                let t = Double(frame) / sampleRate
                let env = edgeEnvelope(frame: frame, totalFrames: totalFrames, fadeFrames: fadeFrames)

                let left = (
                    0.30 * sin(twoPi * 392.0 * t)
                    + 0.20 * sin(twoPi * 783.9908720 * t)
                    + 0.10 * sin(twoPi * 24_000.0 * t)
                ) * env

                let right = (
                    0.30 * sin(twoPi * 493.8833013 * t)
                    + 0.20 * sin(twoPi * 987.7666025 * t)
                    + 0.10 * sin(twoPi * 28_000.0 * t)
                ) * env

                let base = localOffset * 2
                output[base] = quantize(left)
                output[base + 1] = quantize(right)
            }

        case .surround51(let totalFrames):
            let sampleRate = spec.sampleRate
            let soloWindowFrames: Int64 = 24_000 // 0.5 s per channel
            let soloRegionEnd: Int64 = soloWindowFrames * 6 // 3.0 s
            let ensembleFrames = totalFrames - soloRegionEnd // 1.5 s (72,000 frames)
            let fadeFrames: Int64 = 480 // 10 ms
            // FL, FR, FC, LFE, BL, BR
            let channelFrequencies: [Double] = [
                261.6255653, // C4
                329.6275569, // E4
                391.9954360, // G4
                80.0,        // LFE sub-bass
                440.0,       // A4
                523.2511306  // C5
            ]

            for localOffset in 0 ..< count {
                let frame = frameRange.lowerBound + Int64(localOffset)
                let base = localOffset * 6
                if frame < soloRegionEnd {
                    let activeChannel = Int(frame / soloWindowFrames)
                    let windowFrame = frame % soloWindowFrames
                    let t = Double(windowFrame) / sampleRate
                    let env = edgeEnvelope(frame: windowFrame, totalFrames: soloWindowFrames, fadeFrames: fadeFrames)
                    let sample = 0.45 * sin(twoPi * channelFrequencies[activeChannel] * t) * env
                    output[base + activeChannel] = quantize(sample)
                } else {
                    let ensembleFrame = frame - soloRegionEnd
                    let t = Double(ensembleFrame) / sampleRate
                    let env = edgeEnvelope(frame: ensembleFrame, totalFrames: ensembleFrames, fadeFrames: fadeFrames)
                    for channel in 0 ..< 6 {
                        let sample = 0.30 * sin(twoPi * channelFrequencies[channel] * t) * env
                        output[base + channel] = quantize(sample)
                    }
                }
            }

        case .longFormSparse(_, let markers):
            let sampleRate = spec.sampleRate
            let fadeFrames: Int64 = 160 // 20 ms
            for marker in markers {
                let overlapStart = max(frameRange.lowerBound, marker.startFrame)
                let overlapEnd = min(frameRange.upperBound, marker.startFrame + marker.frameCount)
                guard overlapStart < overlapEnd else { continue }

                let f = marker.frequencyHz
                for frame in overlapStart ..< overlapEnd {
                    let markerFrame = frame - marker.startFrame
                    let t = Double(markerFrame) / sampleRate
                    let env = edgeEnvelope(frame: markerFrame, totalFrames: marker.frameCount, fadeFrames: fadeFrames)
                    let sample = (0.45 * sin(twoPi * f * t) + 0.15 * sin(twoPi * 2.0 * f * t)) * env
                    output[Int(frame - frameRange.lowerBound)] = quantize(sample)
                }
            }
        }

        return output
    }

    @inline(__always)
    private static func edgeEnvelope(frame: Int64, totalFrames: Int64, fadeFrames: Int64) -> Double {
        guard fadeFrames > 0, totalFrames > 0 else { return 1.0 }
        let clampedFade = min(fadeFrames, totalFrames / 2)
        guard clampedFade > 0 else { return 1.0 }
        if frame < clampedFade {
            let x = Double(frame) / Double(clampedFade)
            return 0.5 * (1.0 - cos(Double.pi * x))
        }
        let fromEnd = totalFrames - 1 - frame
        if fromEnd < clampedFade {
            let x = Double(fromEnd) / Double(clampedFade)
            return 0.5 * (1.0 - cos(Double.pi * x))
        }
        return 1.0
    }

    @inline(__always)
    private static func quantize(_ sample: Double) -> Int16 {
        let clamped = min(max(sample, -1.0), 1.0)
        let scaled = (clamped * 32767.0).rounded(.toNearestOrAwayFromZero)
        return Int16(clamping: Int(scaled))
    }
}
