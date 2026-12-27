import AVFAudio
import Foundation
import Testing
@testable import ToccataCore

private func makeTempDirectory(name: String = #function) throws -> URL {
    let clean = name.replacingOccurrences(of: "[^A-Za-z0-9_-]", with: "_", options: .regularExpression)
    let url = FileManager.default.temporaryDirectory
        .appendingPathComponent("toccata-audio-fixtures-\(clean)-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
    return url
}

/// Reads a frame range from `file` into non-interleaved `[channel][frame]` float arrays.
private func readDecodedChannels(
    from file: AVAudioFile,
    startFrame: AVAudioFramePosition,
    frameCount: AVAudioFrameCount
) throws -> [[Float]] {
    file.framePosition = startFrame
    let format = file.processingFormat
    let channelCount = Int(format.channelCount)
    var channels = Array(repeating: [Float](), count: channelCount)
    for ch in 0 ..< channelCount {
        channels[ch].reserveCapacity(Int(frameCount))
    }

    let chunkSize: AVAudioFrameCount = 16_384
    guard let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: chunkSize) else {
        throw AudioFixtureError.ioFailure("Unable to allocate AVAudioPCMBuffer")
    }

    var remaining = frameCount
    while remaining > 0 {
        let toRead = min(remaining, chunkSize)
        buffer.frameLength = 0
        try file.read(into: buffer, frameCount: toRead)
        let readCount = Int(buffer.frameLength)
        try #require(readCount > 0, "Decoder stopped before the requested frame range ended")
        guard let floatData = buffer.floatChannelData else {
            throw AudioFixtureError.ioFailure("Expected floatChannelData on processingFormat")
        }
        for ch in 0 ..< channelCount {
            let ptr = UnsafeBufferPointer(start: floatData[ch], count: readCount)
            channels[ch].append(contentsOf: ptr)
        }
        remaining -= buffer.frameLength
    }

    return channels
}

private func rms(_ samples: ArraySlice<Float>) -> Double {
    guard !samples.isEmpty else { return 0 }
    var sumSquares = 0.0
    for s in samples {
        let d = Double(s)
        sumSquares += d * d
    }
    return sqrt(sumSquares / Double(samples.count))
}

private func goertzelMagnitude(samples: [Float], sampleRate: Double, targetFrequency: Double) -> Double {
    let n = samples.count
    guard n > 0 else { return 0 }
    let omega = 2.0 * Double.pi * targetFrequency / sampleRate
    let coeff = 2.0 * cos(omega)
    var sPrev = 0.0
    var sPrev2 = 0.0
    for sample in samples {
        let s = Double(sample) + coeff * sPrev - sPrev2
        sPrev2 = sPrev
        sPrev = s
    }
    let power = sPrev2 * sPrev2 + sPrev * sPrev - coeff * sPrev * sPrev2
    return sqrt(max(power, 0.0)) / Double(n)
}

@Test func fixtureCatalogContractAndMetadata() {
    let tracks = AudioFixtures.tracks
    #expect(tracks.count == 6)
    #expect(Set(tracks.map(\.id)).count == tracks.count)

    // Exact shared API properties & invariants
    for track in tracks {
        #expect(!track.id.isEmpty)
        #expect(!track.title.isEmpty)
        #expect(track.sampleRate > 0)
        #expect(track.channels == track.channelLayout.channelCount)
        #expect(track.frameCount > 0)
        #expect(abs(track.duration - (Double(track.frameCount) / track.sampleRate)) < 1e-12)
        #expect(track.expectedByteCount > track.channelLayout.wavHeaderByteCount)
        #expect(AudioFixtures.fixture(id: track.id) == track)
    }

    // First two tracks are consecutive slices of the continuous original
    #expect(tracks[0] == AudioFixtures.continuousPart1)
    #expect(tracks[1] == AudioFixtures.continuousPart2)
    #expect(tracks[0].continuousSourceFrameOffset == 0)
    #expect(tracks[1].continuousSourceFrameOffset == AudioFixtures.continuousSplitFrame)
    #expect(tracks[0].frameCount + tracks[1].frameCount == AudioFixtures.continuousOriginal.frameCount)
    #expect(tracks[0].sampleRate == AudioFixtures.continuousOriginal.sampleRate)
    #expect(tracks[1].sampleRate == AudioFixtures.continuousOriginal.sampleRate)
    #expect(AudioFixtures.continuousBoundaries.count == 1)
    #expect(AudioFixtures.continuousBoundaries[0].precedingTrackID == tracks[0].id)
    #expect(AudioFixtures.continuousBoundaries[0].followingTrackID == tracks[1].id)
    #expect(AudioFixtures.continuousBoundaries[0].frameOffset == AudioFixtures.continuousSplitFrame)
    #expect(AudioFixtures.continuousBoundaries[0].timeSeconds == 3.75)

    // Multiple sample rates, multichannel (>2), and >1 hour track
    let sampleRates = Set(tracks.map(\.sampleRate))
    #expect(sampleRates == [8_000, 44_100, 48_000, 96_000])
    #expect(tracks.contains { $0.channels == 6 && $0.channelLayout == .surround51 })
    #expect(tracks.contains { $0.duration > 3_600.0 })

    // Verify exact required function signature for AudioFixtures.materialize
    let materializeFn: (AudioFixture, URL) throws -> URL = AudioFixtures.materialize
    _ = materializeFn
}

@Test func materializeAndVerifyDecodedMetadataAndSamplesForShortFixtures() throws {
    let dir = try makeTempDirectory()
    defer { try? FileManager.default.removeItem(at: dir) }

    let shortFixtures = AudioFixtures.tracks.filter { !$0.isSparse } + [AudioFixtures.continuousOriginal]

    for fixture in shortFixtures {
        let url = try AudioFixtures.materialize(fixture, in: dir)
        let attrs = try FileManager.default.attributesOfItem(atPath: url.path)
        let byteSize = try #require((attrs[.size] as? NSNumber)?.int64Value)
        #expect(byteSize == fixture.expectedByteCount)

        let audioFile = try AVAudioFile(forReading: url)
        #expect(audioFile.fileFormat.sampleRate == fixture.sampleRate)
        #expect(Int(audioFile.fileFormat.channelCount) == fixture.channels)
        #expect(audioFile.length == fixture.frameCount)
        #expect(abs(Double(audioFile.length) / audioFile.fileFormat.sampleRate - fixture.duration) < 1e-9)

        if fixture.channelLayout == .surround51 {
            let layout = try #require(audioFile.fileFormat.channelLayout)
            #expect(layout.channelCount == 6)
        }

        let decoded = try readDecodedChannels(
            from: audioFile,
            startFrame: 0,
            frameCount: AVAudioFrameCount(fixture.frameCount)
        )
        #expect(decoded.count == fixture.channels)

        for channel in 0 ..< fixture.channels {
            let expected = try AudioFixtures.referenceSamples(
                for: fixture,
                channel: channel,
                frameRange: 0 ..< fixture.frameCount
            )
            #expect(decoded[channel].count == expected.count)
            var maxAbsError: Float = 0
            for idx in expected.indices {
                let diff = abs(decoded[channel][idx] - expected[idx])
                if diff > maxAbsError { maxAbsError = diff }
            }
            #expect(maxAbsError < 1e-6)
        }
    }
}

@Test func continuousBoundaryMatchesOriginalAndDetectsSingleSampleShifts() throws {
    let dir = try makeTempDirectory()
    defer { try? FileManager.default.removeItem(at: dir) }

    let part1URL = try AudioFixtures.materialize(AudioFixtures.tracks[0], in: dir)
    let part2URL = try AudioFixtures.materialize(AudioFixtures.tracks[1], in: dir)
    let origURL = try AudioFixtures.materialize(AudioFixtures.continuousOriginal, in: dir)

    let part1File = try AVAudioFile(forReading: part1URL)
    let part2File = try AVAudioFile(forReading: part2URL)
    let origFile = try AVAudioFile(forReading: origURL)

    let part1Decoded = try readDecodedChannels(
        from: part1File,
        startFrame: 0,
        frameCount: AVAudioFrameCount(part1File.length)
    )
    let part2Decoded = try readDecodedChannels(
        from: part2File,
        startFrame: 0,
        frameCount: AVAudioFrameCount(part2File.length)
    )
    let origDecoded = try readDecodedChannels(
        from: origFile,
        startFrame: 0,
        frameCount: AVAudioFrameCount(origFile.length)
    )

    let split = Int(AudioFixtures.continuousSplitFrame)
    #expect(part1Decoded[0].count == split)
    #expect(part1Decoded[0].count + part2Decoded[0].count == origDecoded[0].count)

    // Sample-for-sample identity across the entire concatenated recording on both channels
    for ch in 0 ..< 2 {
        let stitched = part1Decoded[ch] + part2Decoded[ch]
        var maxDiff: Float = 0
        for i in stitched.indices {
            let d = abs(stitched[i] - origDecoded[ch][i])
            if d > maxDiff { maxDiff = d }
        }
        #expect(maxDiff == 0)
    }

    // Verify active non-silent audio and smooth derivative across the exact cut boundary
    let halfWindow = 512
    for ch in 0 ..< 2 {
        let window = origDecoded[ch][(split - halfWindow) ..< (split + halfWindow)]
        #expect(rms(window) > 0.20)

        let beforeDelta = abs(part1Decoded[ch][split - 1] - part1Decoded[ch][split - 2])
        let boundaryDelta = abs(part2Decoded[ch][0] - part1Decoded[ch][split - 1])
        let afterDelta = abs(part2Decoded[ch][1] - part2Decoded[ch][0])
        let localScale = max(beforeDelta, afterDelta, 0.05)
        #expect(boundaryDelta <= localScale * 2.5)
    }

    // Verify non-periodicity / sensitivity: any gap or overlap in [-128...128] \ {0} produces clear error
    let compareLength = 1_024
    let refSlice = Array(origDecoded[0][(split - 512) ..< (split - 512 + compareLength)])
    for shift in [-128, -64, -17, -4, -1, 1, 4, 17, 64, 128] {
        let start = split - 512 + shift
        let shiftedSlice = Array(origDecoded[0][start ..< (start + compareLength)])
        var sumSq = 0.0
        for i in 0 ..< compareLength {
            let d = Double(shiftedSlice[i] - refSlice[i])
            sumSq += d * d
        }
        let errorRMS = sqrt(sumSq / Double(compareLength))
        #expect(errorRMS > 0.01)
    }
}

@Test func surround51ChannelIsolationAndEnsemble() throws {
    let dir = try makeTempDirectory()
    defer { try? FileManager.default.removeItem(at: dir) }

    let fixture = AudioFixtures.surround51
    let url = try AudioFixtures.materialize(fixture, in: dir)
    let audioFile = try AVAudioFile(forReading: url)
    let decoded = try readDecodedChannels(
        from: audioFile,
        startFrame: 0,
        frameCount: AVAudioFrameCount(audioFile.length)
    )

    #expect(decoded.count == 6)

    // Verify 6 consecutive 0.5 s (24,000-frame) solo windows
    let windowFrames = 24_000
    for activeChannel in 0 ..< 6 {
        let start = activeChannel * windowFrames
        let end = start + windowFrames
        let activeRMS = rms(decoded[activeChannel][start ..< end])
        #expect(activeRMS > 0.25)

        for otherChannel in 0 ..< 6 where otherChannel != activeChannel {
            let peak = decoded[otherChannel][start ..< end].map(abs).max() ?? 0
            #expect(peak == 0)
        }
    }

    // Verify 1.5 s (72,000-frame) full 5.1 ensemble window at the end
    let ensembleStart = 6 * windowFrames
    let ensembleEnd = Int(fixture.frameCount)
    for channel in 0 ..< 6 {
        #expect(rms(decoded[channel][ensembleStart ..< ensembleEnd]) > 0.15)
    }
}

@Test func longFormTrackIsOverOneHourSparseAndSeekAccurate() throws {
    let dir = try makeTempDirectory()
    defer { try? FileManager.default.removeItem(at: dir) }

    let fixture = AudioFixtures.longFormTrack
    #expect(fixture.duration == 3_660.0)
    #expect(fixture.duration > 3_600.0)
    #expect(fixture.seekMarkers.count == 14)

    let url = try AudioFixtures.materialize(fixture, in: dir)
    let resourceValues = try url.resourceValues(forKeys: [.fileSizeKey, .fileAllocatedSizeKey])
    let logicalSize = try #require(resourceValues.fileSize)
    #expect(Int64(logicalSize) == fixture.expectedByteCount)

    // On APFS, sparse holes keep physical disk usage small (~1 MB vs ~55.8 MB logical size)
    if let allocatedSize = resourceValues.fileAllocatedSize {
        #expect(allocatedSize < 4 * 1024 * 1024)
    }

    let audioFile = try AVAudioFile(forReading: url)
    #expect(audioFile.fileFormat.sampleRate == 8_000)
    #expect(audioFile.fileFormat.channelCount == 1)
    #expect(audioFile.length == 29_280_000)

    for marker in fixture.seekMarkers {
        // Read 1.0 s (8,000 frames) inside the steady plateau of the 4.0 s marker
        let readStart = marker.startFrame + 8_000
        let readLength: Int64 = 8_000
        let decoded = try readDecodedChannels(
            from: audioFile,
            startFrame: AVAudioFramePosition(readStart),
            frameCount: AVAudioFrameCount(readLength)
        )[0]
        let expected = try AudioFixtures.referenceSamples(
            for: fixture,
            channel: 0,
            frameRange: readStart ..< (readStart + readLength)
        )

        #expect(rms(decoded[...]) > 0.25)
        var maxDiff: Float = 0
        for i in expected.indices {
            let d = abs(decoded[i] - expected[i])
            if d > maxDiff { maxDiff = d }
        }
        #expect(maxDiff < 1e-6)

        // Confirm frequency identity via Goertzel DFT vs an adjacent marker's frequency
        let targetMag = goertzelMagnitude(
            samples: decoded,
            sampleRate: fixture.sampleRate,
            targetFrequency: marker.frequencyHz
        )
        let neighborFrequency = marker.frequencyHz + 85.0
        let neighborMag = goertzelMagnitude(
            samples: decoded,
            sampleRate: fixture.sampleRate,
            targetFrequency: neighborFrequency
        )
        #expect(targetMag > 0.15)
        #expect(targetMag > neighborMag * 20.0)
    }

    // Confirm sparse gaps between markers decode to exact digital silence
    let silentFrames: [Int64] = [150 * 8_000, 1_950 * 8_000, 3_630 * 8_000]
    for startFrame in silentFrames {
        let decoded = try readDecodedChannels(
            from: audioFile,
            startFrame: AVAudioFramePosition(startFrame),
            frameCount: 4_000
        )[0]
        let peak = decoded.map(abs).max() ?? 1
        #expect(peak == 0)
    }
}

@Test func hiRes96kHzPreservesAbove48kHzNyquistContent() throws {
    let dir = try makeTempDirectory()
    defer { try? FileManager.default.removeItem(at: dir) }

    let fixture = AudioFixtures.hiRes96kHz
    let url = try AudioFixtures.materialize(fixture, in: dir)
    let audioFile = try AVAudioFile(forReading: url)
    // Read 4,096 frames from the steady interior
    let decoded = try readDecodedChannels(
        from: audioFile,
        startFrame: 48_000,
        frameCount: 4_096
    )

    let left24k = goertzelMagnitude(samples: decoded[0], sampleRate: 96_000, targetFrequency: 24_000)
    let right28k = goertzelMagnitude(samples: decoded[1], sampleRate: 96_000, targetFrequency: 28_000)
    let left28k = goertzelMagnitude(samples: decoded[0], sampleRate: 96_000, targetFrequency: 28_000)
    #expect(left24k > 0.04)
    #expect(right28k > 0.04)
    #expect(left28k < 0.002)
}

@Test func reproducibilityIdempotencyCorruptionRecoveryAndErrors() throws {
    let dirA = try makeTempDirectory(name: "reproA")
    let dirB = try makeTempDirectory(name: "reproB")
    defer {
        try? FileManager.default.removeItem(at: dirA)
        try? FileManager.default.removeItem(at: dirB)
    }

    // Byte-for-byte reproducibility across independent materializations
    for fixture in AudioFixtures.tracks where !fixture.isSparse {
        let urlA = try AudioFixtures.materialize(fixture, in: dirA)
        let urlB = try AudioFixtures.materialize(fixture, in: dirB)
        #expect(try Data(contentsOf: urlA) == Data(contentsOf: urlB))
    }

    // Re-materializing in place returns the exact same URL and intact bytes
    let firstURL = try AudioFixtures.materialize(AudioFixtures.studio48kHz, in: dirA)
    let secondURL = try AudioFixtures.materialize(AudioFixtures.studio48kHz, in: dirA)
    #expect(firstURL == secondURL)

    // Corrupting the file (truncation) triggers clean regeneration
    try Data([0x00, 0x01, 0x02]).write(to: firstURL)
    let healedFromTruncation = try AudioFixtures.materialize(AudioFixtures.studio48kHz, in: dirA)
    let expectedBytes = try Data(contentsOf: dirB.appendingPathComponent(AudioFixtures.studio48kHz.fileName))
    #expect(try Data(contentsOf: healedFromTruncation) == expectedBytes)

    // Corrupting a header byte while keeping file length intact also triggers clean regeneration
    var corrupted = expectedBytes
    corrupted[0] = 0x58 // 'X' instead of 'R'
    try corrupted.write(to: firstURL)
    let healedFromHeaderCorruption = try AudioFixtures.materialize(AudioFixtures.studio48kHz, in: dirA)
    #expect(try Data(contentsOf: healedFromHeaderCorruption) == expectedBytes)

    // materializeAll creates every track in AudioFixtures.tracks
    let dirAll = try makeTempDirectory(name: "all")
    defer { try? FileManager.default.removeItem(at: dirAll) }
    let allURLs = try AudioFixtures.materializeAll(in: dirAll)
    #expect(Set(allURLs.keys) == Set(AudioFixtures.tracks.map(\.id)))

    // Error handling
    let bogus = AudioFixture(
        id: "does-not-exist",
        title: "Bogus",
        sampleRate: 44_100,
        channels: 2,
        frameCount: 100,
        duration: 100.0 / 44_100.0,
        channelLayout: .stereo
    )
    #expect(throws: AudioFixtureError.unknownFixture("does-not-exist")) {
        _ = try AudioFixtures.materialize(bogus, in: dirA)
    }
    #expect(throws: AudioFixtureError.self) {
        _ = try AudioFixtures.referenceSamples(
            for: AudioFixtures.studio48kHz,
            frameRange: 0 ..< (AudioFixtures.studio48kHz.frameCount + 1)
        )
    }
    #expect(throws: AudioFixtureError.self) {
        _ = try AudioFixtures.referenceSamples(
            for: AudioFixtures.studio48kHz,
            channel: 2,
            frameRange: 0 ..< 10
        )
    }
}
