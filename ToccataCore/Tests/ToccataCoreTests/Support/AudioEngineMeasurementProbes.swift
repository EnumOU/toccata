import AVFoundation
import AudioToolbox
import Foundation
@testable import ToccataCore

/// Probes real `AudioPlaybackEngine` directly in offline manual rendering mode
/// (`AVAudioPlayerNode -> AVAudioUnitEQ (6 bands + globalGain) -> mainMixerNode`).
public enum AudioEngineMeasurementProbes {
    /// Measures gapless transition across consecutive local files through `AudioPlaybackEngine`
    /// with real non-flat 6-band EQ enabled, comparing against the unsplit continuous source
    /// rendered through the exact same `AudioPlaybackEngine` configuration.
    public static func measureEngineGapless(
        label: String,
        continuousReferenceURL: URL,
        part1URL: URL,
        part2URL: URL,
        sampleRate: Double,
        channels: Int,
        boundaryFrame: Int64,
        totalFrames: Int64,
        eqConfig: EqualizerConfiguration = EqualizerConfiguration(
            enabled: true,
            bands: [4.5, -3.0, 2.5, -4.0, 3.5, -2.0],
            gainDB: -1.5
        ),
        comparisonConfig: BoundaryComparisonConfig = .strictLossless
    ) async throws -> BoundaryComparisonResult {
        // 1. Render unsplit continuous source through AudioPlaybackEngine with non-flat EQ.
        let eqReference = try await renderTracksThroughEngine(
            track1: continuousReferenceURL,
            track2: nil,
            sampleRate: sampleRate,
            channels: channels,
            totalFrames: Int(totalFrames),
            eqConfig: eqConfig
        )

        // 2. Render unsplit continuous source through AudioPlaybackEngine with flat EQ (to prove EQ is active).
        let flatReference = try await renderTracksThroughEngine(
            track1: continuousReferenceURL,
            track2: nil,
            sampleRate: sampleRate,
            channels: channels,
            totalFrames: Int(totalFrames),
            eqConfig: EqualizerConfiguration(enabled: false, bands: [0, 0, 0, 0, 0, 0], gainDB: 0)
        )

        // 3. Render consecutive split tracks (part1 -> part2) through AudioPlaybackEngine with identical non-flat EQ.
        let rendered = try await renderTracksThroughEngine(
            track1: part1URL,
            track2: part2URL,
            sampleRate: sampleRate,
            channels: channels,
            totalFrames: Int(totalFrames),
            eqConfig: eqConfig
        )

        let eqProfile = EqualizerProfile.engineAlignedNonFlat
        let results = GaplessBoundaryAnalyzer.analyze(
            label: label,
            scope: .engineOfflineVerification,
            reference: eqReference,
            rendered: rendered,
            boundaryFrames: [boundaryFrame],
            equalizer: eqProfile,
            flatReference: flatReference,
            config: comparisonConfig
        )
        return results[0]
    }

    public static func renderTracksThroughEngine(
        track1: URL,
        track2: URL?,
        sampleRate: Double,
        channels: Int,
        totalFrames: Int,
        eqConfig: EqualizerConfiguration
    ) async throws -> RenderedPCMBuffer {
        try await renderSourcesThroughEngine(
            first: .localFile(url: track1, title: "Part 1"),
            second: track2.map { .localFile(url: $0, title: "Part 2") },
            sampleRate: sampleRate, channels: channels, totalFrames: totalFrames, eqConfig: eqConfig
        )
    }

    static func renderSourcesThroughEngine(
        first: AudioTrackSource,
        second: AudioTrackSource?,
        sampleRate: Double,
        channels: Int,
        totalFrames: Int,
        eqConfig: EqualizerConfiguration
    ) async throws -> RenderedPCMBuffer {
        let engine = AudioPlaybackEngine(
            initialSampleRate: sampleRate,
            initialChannels: AVAudioChannelCount(channels)
        )
        defer { engine.stop() }

        try engine.enableOfflineRendering(
            sampleRate: sampleRate,
            channels: AVAudioChannelCount(channels),
            maxFramesPerSlice: 4096
        )
        engine.setEqualizer(eqConfig)

        try await engine.loadForOfflineRendering(
            trackID: "measure-track-1",
            source: first,
            nextTrackID: second != nil ? "measure-track-2" : nil,
            nextSource: second
        )

        var planar = Array(repeating: [Float](), count: channels)
        for ch in 0..<channels {
            planar[ch].reserveCapacity(totalFrames)
        }

        var remaining = totalFrames
        while remaining > 0 {
            let slice = AVAudioFrameCount(min(4096, remaining))
            let buf = try engine.renderOffline(frames: slice)
            let got = Int(buf.frameLength)
            guard got > 0, let floatData = buf.floatChannelData else { break }
            for ch in 0..<channels {
                planar[ch].append(contentsOf: UnsafeBufferPointer(start: floatData[ch], count: got))
            }
            remaining -= got
        }

        return RenderedPCMBuffer(sampleRate: sampleRate, channelData: planar)
    }

    /// Measures controlled slow-stream startup directly through `AudioPlaybackEngine`
    /// and `AudioDecoderFactory` (either `.directStream` via `HTTPRangeAudioDecoder` or
    /// `.transcoded` via `ProgressiveStreamAudioDecoder`).
    public static func measureEngineSlowStreamStartup(
        label: String,
        payloadData: Data,
        contentType: String,
        container: String,
        codec: String,
        fileTypeHint: AudioFileTypeID?,
        deliveryMode: DeliveryMethod,
        config: ThrottledStreamConfig = ThrottledStreamConfig(
            initialBurstBytes: 32_768,
            chunkSizeBytes: 16_384,
            chunkIntervalMilliseconds: 30.0
        )
    ) async throws -> StreamingStartupMeasurement {
        let server = ThrottledHTTPMediaServer()
        try await server.start()
        defer { server.stop() }

        let streamID = UUID().uuidString.lowercased()
        let url = try server.register(id: streamID, data: payloadData, contentType: contentType, config: config)

        let totalBytes = Int64(payloadData.count)
        let remainingAfterBurst = max(Int64(0), totalBytes - Int64(config.initialBurstBytes))
        let chunkCount = ceil(Double(remainingAfterBurst) / Double(max(1, config.chunkSizeBytes)))
        let expectedFullTransferMS = chunkCount * config.chunkIntervalMilliseconds

        let request = AudioStreamRequest(
            url: url,
            fileTypeHint: fileTypeHint,
            requestedMode: deliveryMode,
            negotiatedMethod: deliveryMode,
            sourceContainer: container,
            sourceCodec: codec,
            expectedContentLength: totalBytes,
            negotiatedTranscodeContainer: deliveryMode == .transcoded ? container : nil,
            negotiatedTranscodeCodec: deliveryMode == .transcoded ? codec : nil
        )

        let clock = ContinuousClock()
        let startInstant = clock.now

        let engine = AudioPlaybackEngine(initialSampleRate: 44_100, initialChannels: 2)
        defer { engine.stop() }
        try engine.enableOfflineRendering(sampleRate: 44_100, channels: 2, maxFramesPerSlice: 4096)
        engine.setEqualizer(EqualizerConfiguration(
            enabled: true,
            bands: [4.5, -3.0, 2.5, -4.0, 3.5, -2.0],
            gainDB: -1.5
        ))

        var firstPCMMS: Double = 0
        var bytesAtPCM: Int64 = 0
        var serverSentAtPCM: Int64 = 0
        var tailRangeStart: Int64?
        var firstBufferPeak: Float?
        var decodedFrames = 0
        var errorDesc: String?

        do {
            try await engine.loadForOfflineRendering(
                trackID: "stream-probe-\(streamID)",
                source: .httpStream(request, title: label)
            )
            let buf = try engine.renderOffline(frames: 4096)
            let firstPCMInstant = clock.now

            decodedFrames = Int(buf.frameLength)
            firstPCMMS = durationMS(from: startInstant, to: firstPCMInstant)
            (serverSentAtPCM, tailRangeStart) = server.transferSnapshot(for: streamID)
            if let samples = buf.floatChannelData {
                firstBufferPeak = (0..<Int(buf.format.channelCount)).reduce(Float.zero) { peak, channel in
                    UnsafeBufferPointer(start: samples[channel], count: decodedFrames)
                        .reduce(peak) { max($0, abs($1)) }
                }
            }
            let reportedBytes = engine.currentDeliveryReport?.bytesReceivedBeforeFirstRender ?? 0
            bytesAtPCM = reportedBytes > 0 ? reportedBytes : serverSentAtPCM
        } catch {
            firstPCMMS = durationMS(from: startInstant, to: clock.now)
            serverSentAtPCM = server.bytesSent(for: streamID)
            bytesAtPCM = serverSentAtPCM
            errorDesc = error.localizedDescription
        }

        let effectiveBytes = max(bytesAtPCM, serverSentAtPCM)
        let percent = totalBytes > 0 ? (Double(effectiveBytes) / Double(totalBytes)) * 100.0 : 100.0
        let headroom = expectedFullTransferMS - firstPCMMS
        let startedBeforeAll = errorDesc == nil
            && decodedFrames > 0
            && serverSentAtPCM < totalBytes
            && percent < 90.0
            && headroom > 50.0

        return StreamingStartupMeasurement(
            label: label,
            probeName: "AudioPlaybackEngine (\(deliveryMode.rawValue))",
            scope: .engineOfflineVerification,
            totalBytes: totalBytes,
            initialBurstBytes: config.initialBurstBytes,
            chunkSizeBytes: config.chunkSizeBytes,
            chunkIntervalMilliseconds: config.chunkIntervalMilliseconds,
            timeToFirstByteMilliseconds: nil,
            timeToFirstPCMFrameMilliseconds: firstPCMMS,
            totalDownloadMilliseconds: expectedFullTransferMS,
            bytesReceivedAtFirstPCM: bytesAtPCM,
            serverBytesSentAtFirstPCM: serverSentAtPCM,
            tailRangeStartAtFirstPCM: tailRangeStart,
            firstBufferPeak: firstBufferPeak,
            percentBytesAtFirstPCM: percent,
            decodedPCMFramesAtStartup: decodedFrames,
            startupHeadroomMilliseconds: headroom,
            startedBeforeAllBytesArrived: startedBeforeAll,
            errorDescription: errorDesc
        )
    }

    /// Measures resident memory & physical footprint on a >1 hour track directly through
    /// `AudioPlaybackEngine` during playback and forward/backward seeks.
    public static func measureEngineLongTrackMemory(
        url: URL,
        trackFormat: String,
        sampleRate: Double,
        channels: Int,
        seekPositionsSeconds: [Double] = LongTrackMemoryHarness.defaultSeekPositionsSeconds,
        memoryBudgetBytes: UInt64 = 64 * 1024 * 1024
    ) async throws -> LongTrackMemoryReport {
        let attrs = try FileManager.default.attributesOfItem(atPath: url.path)
        let fileSizeBytes = (attrs[.size] as? NSNumber)?.uint64Value ?? 0
        let audioFileProbe = try AVAudioFile(forReading: url)
        let totalFrames = audioFileProbe.length
        let actualSampleRate = audioFileProbe.processingFormat.sampleRate
        let actualChannels = Int(audioFileProbe.processingFormat.channelCount)
        let trackDuration = Double(totalFrames) / actualSampleRate

        let clock = ContinuousClock()
        let startInstant = clock.now
        var snapshots: [MemorySnapshot] = []
        var seeks: [SeekVerificationSample] = []

        func record(_ label: String, position: Double? = nil) {
            snapshots.append(
                MemorySampler.snapshot(
                    label: label,
                    elapsedSeconds: durationSeconds(from: startInstant, to: clock.now),
                    playbackPositionSeconds: position
                )
            )
        }

        record("baseline")
        let baselineFootprint = snapshots[0].physicalFootprintBytes

        do {
            let engine = AudioPlaybackEngine(
                initialSampleRate: actualSampleRate,
                initialChannels: AVAudioChannelCount(actualChannels)
            )
            defer { engine.stop() }

            try engine.enableOfflineRendering(
                sampleRate: actualSampleRate,
                channels: AVAudioChannelCount(actualChannels),
                maxFramesPerSlice: 4096
            )
            engine.setEqualizer(EqualizerConfiguration(
                enabled: true,
                bands: [4.5, -3.0, 2.5, -4.0, 3.5, -2.0],
                gainDB: -1.5
            ))

            try await engine.loadForOfflineRendering(
                trackID: "engine-long-track",
                source: .localFile(url: url, title: trackFormat, expectedDuration: trackDuration)
            )
            record("after_open", position: 0)

            // Render 3 seconds sequentially through AudioPlaybackEngine with non-flat EQ.
            let playFrames = min(Int(actualSampleRate * 3.0), Int(totalFrames))
            var rendered = 0
            while rendered < playFrames {
                let slice = AVAudioFrameCount(min(4096, playFrames - rendered))
                let buf = try engine.renderOffline(frames: slice)
                if buf.frameLength == 0 { break }
                rendered += Int(buf.frameLength)
            }
            record("after_3s_playback", position: Double(rendered) / actualSampleRate)

            // Exercise forward and backward seeks across the >1 hour span via AudioPlaybackEngine.seek(to:).
            // Because `seek(to:)` executes on `decodeQueue` and emits a `.snapshot` event when `playerNode`
            // is re-armed, wait for the post-seek snapshot before rendering the verification slice.
            for targetSeconds in seekPositionsSeconds where targetSeconds >= 0 && targetSeconds < trackDuration - 1.0 {
                let seekStart = clock.now
                let eventStream = engine.events()
                engine.seek(to: targetSeconds)

                let waitTask = Task<Double?, Never> {
                    for await event in eventStream {
                        if case let .snapshot(snap) = event,
                           snap.state == .playing,
                           abs(snap.position - targetSeconds) < 1.0 {
                            return snap.position
                        }
                    }
                    return nil
                }
                // Wait up to 2s for seek snapshot confirmation.
                let timeoutTask = Task {
                    try? await Task.sleep(for: .seconds(2))
                    waitTask.cancel()
                }
                let confirmed = await waitTask.value
                timeoutTask.cancel()
                guard let confirmed else {
                    throw GaplessRenderError.engineManualRenderFailed("Timed out waiting for the seek to complete.")
                }

                let buf = try engine.renderOffline(frames: 4096)
                let seekLatencyMS = durationMS(from: seekStart, to: clock.now)
                let target = AVAudioFramePosition(targetSeconds * actualSampleRate)
                let actual = AVAudioFramePosition((confirmed * actualSampleRate).rounded())
                record("engine_seek_\(Int(targetSeconds))s", position: confirmed)

                // Decode independently at the requested frame. Compare samples after applying the
                // same EQ to the reference, outside the measured seek latency.
                let format = audioFileProbe.processingFormat
                guard let reference = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 4096) else {
                    throw GaplessRenderError.bufferAllocationFailed
                }
                audioFileProbe.framePosition = target
                try audioFileProbe.read(into: reference, frameCount: 4096)
                guard reference.frameLength == 4096, buf.frameLength == reference.frameLength,
                      let input = reference.floatChannelData, let output = buf.floatChannelData else {
                    throw GaplessRenderError.engineManualRenderFailed("Incomplete seek window.")
                }
                let expected = try ReferenceOfflineAudioPipeline.renderThroughEngine(
                    planarInput: (0..<actualChannels).map { Array(UnsafeBufferPointer(start: input[$0], count: 4096)) },
                    totalFrames: 4096, outputFormat: format, equalizer: .engineAlignedNonFlat
                )
                var peak: Float = 0
                var dot = 0.0, referenceEnergy = 0.0, outputEnergy = 0.0
                for channel in 0..<actualChannels {
                    for frame in 0..<4096 {
                        let lhs = expected.channelData[channel][frame]
                        let rhs = output[channel][frame]
                        peak = max(peak, abs(lhs - rhs))
                        dot += Double(lhs) * Double(rhs)
                        referenceEnergy += Double(lhs) * Double(lhs)
                        outputEnergy += Double(rhs) * Double(rhs)
                    }
                }
                let denominator = sqrt(referenceEnergy * outputEnergy)
                let correlation = denominator > 1e-12 ? dot / denominator : nil
                let matches = referenceEnergy < 1e-12 ? outputEnergy < 1e-12 : (correlation ?? 0) > 0.999
                seeks.append(SeekVerificationSample(
                    targetSeconds: targetSeconds, actualFrame: actual, seekLatencyMilliseconds: seekLatencyMS,
                    waveformCorrelation: correlation, maxAbsError: peak,
                    passed: abs(target - actual) <= 1 && matches && peak < 0.001
                ))
            }
        }

        record("after_close")

        let peakFootprint = snapshots.map(\.physicalFootprintBytes).max() ?? baselineFootprint
        let finalFootprint = snapshots.last?.physicalFootprintBytes ?? baselineFootprint
        let peakResident = snapshots.map(\.residentBytes).max() ?? 0
        let peakDelta = Int64(peakFootprint) - Int64(baselineFootprint)
        let uncompressedInt16 = UInt64(totalFrames) * UInt64(actualChannels) * 2
        let uncompressedFloat32 = UInt64(totalFrames) * UInt64(actualChannels) * 4

        return LongTrackMemoryReport(
            scope: .engineOfflineVerification,
            trackFormat: trackFormat,
            trackDurationSeconds: trackDuration,
            sampleRate: actualSampleRate,
            channels: actualChannels,
            encodedFileSizeBytes: fileSizeBytes,
            uncompressedInt16PCMBytes: uncompressedInt16,
            uncompressedFloat32PCMBytes: uncompressedFloat32,
            generationDurationSeconds: 0,
            baselinePhysicalFootprintBytes: baselineFootprint,
            peakPhysicalFootprintBytes: peakFootprint,
            finalPhysicalFootprintBytes: finalFootprint,
            peakDeltaPhysicalFootprintBytes: peakDelta,
            peakResidentBytes: peakResident,
            memoryBudgetBytes: memoryBudgetBytes,
            snapshots: snapshots,
            seeks: seeks,
            boundedMemoryPassed: peakDelta <= Int64(memoryBudgetBytes),
            allSeeksPassed: !seeks.isEmpty && seeks.allSatisfy(\.passed)
        )
    }
}

private func durationMS(from start: ContinuousClock.Instant, to end: ContinuousClock.Instant) -> Double {
    let d = start.duration(to: end)
    return Double(d.components.seconds) * 1000.0 + Double(d.components.attoseconds) / 1e15
}

private func durationSeconds(from start: ContinuousClock.Instant, to end: ContinuousClock.Instant) -> Double {
    durationMS(from: start, to: end) / 1000.0
}
