import AVFoundation
import Foundation
@testable import ToccataCore

public enum BoundaryFaultInjection: Equatable, Sendable {
    case none
    /// Inserts `frames` of zeroed silence between consecutive tracks.
    case insertSilenceGap(frames: Int)
    /// Drops the first `frames` samples of the incoming track (simulating sample truncation/overlap shift).
    case dropIncomingFrames(frames: Int)
    /// Overlaps the first `frames` samples of the incoming track additively onto the tail of the outgoing track.
    case additiveOverlap(frames: Int)
    /// Calls `AVAudioUnitEQ.reset()` right at the track boundary, clearing IIR biquad filter state.
    case resetEQStateAtBoundary
}

public enum GaplessRenderError: Error, LocalizedError {
    case noTracksProvided
    case engineManualRenderFailed(String)
    case offlineRenderStatus(AVAudioEngineManualRenderingStatus)
    case bufferAllocationFailed
    case converterCreationFailed

    public var errorDescription: String? {
        switch self {
        case .noTracksProvided: "No tracks provided to render"
        case .engineManualRenderFailed(let msg): "Failed to enable offline manual rendering: \(msg)"
        case .offlineRenderStatus(let status): "Offline render failed with status \(status.rawValue)"
        case .bufferAllocationFailed: "Failed to allocate PCM buffer"
        case .converterCreationFailed: "Failed to create AVAudioConverter"
        }
    }
}

/// Offline reference AVAudioEngine pipeline using AVAudioPlayerNode -> AVAudioUnitEQ (6-band) -> mainMixerNode.
/// Serves both as the ground-truth unsplit reference renderer and as a gapless reference probe with optional
/// fault injection for negative control verification.
public struct ReferenceOfflineAudioPipeline: GaplessRenderProbe, Sendable {
    public let name: String
    public let scope: MeasurementScope
    public let faultInjection: BoundaryFaultInjection

    public init(
        name: String = "ReferenceOfflineAVAudioEngine",
        scope: MeasurementScope = .offlineReferenceHarness,
        faultInjection: BoundaryFaultInjection = .none
    ) {
        self.name = name
        self.scope = scope
        self.faultInjection = faultInjection
    }

    public func renderSequence(
        trackURLs: [URL],
        sampleRate: Double,
        channels: Int,
        equalizer: EqualizerProfile
    ) throws -> RenderedPCMBuffer {
        guard !trackURLs.isEmpty else { throw GaplessRenderError.noTracksProvided }

        let outputFormat = try DeterministicAudioFileWriter.makeStandardFloatFormat(
            sampleRate: sampleRate,
            channels: channels
        )

        // Decode each track into planar float arrays (converted to outputFormat if sample rates differ).
        var decodedTracks: [[[Float]]] = []
        decodedTracks.reserveCapacity(trackURLs.count)
        for url in trackURLs {
            let pcm = try Self.decodeFileToPlanarFloat(url: url, targetFormat: outputFormat)
            decodedTracks.append(pcm)
        }

        // Assemble the input stream with any requested fault injection and record boundary frame indices.
        var combinedChannels = Array(repeating: [Float](), count: channels)
        var boundaryFrames: [Int] = []

        for (index, track) in decodedTracks.enumerated() {
            let trackFrames = track.first?.count ?? 0
            if index == 0 {
                for ch in 0..<channels {
                    combinedChannels[ch].append(contentsOf: track[ch])
                }
                continue
            }

            let boundaryFrame = combinedChannels[0].count
            boundaryFrames.append(boundaryFrame)

            switch faultInjection {
            case .none, .resetEQStateAtBoundary:
                for ch in 0..<channels {
                    combinedChannels[ch].append(contentsOf: track[ch])
                }

            case .insertSilenceGap(let gapFrames):
                let safeGap = max(0, gapFrames)
                let zeros = [Float](repeating: 0, count: safeGap)
                for ch in 0..<channels {
                    combinedChannels[ch].append(contentsOf: zeros)
                    combinedChannels[ch].append(contentsOf: track[ch])
                }

            case .dropIncomingFrames(let dropFrames):
                let skip = min(max(0, dropFrames), trackFrames)
                for ch in 0..<channels {
                    combinedChannels[ch].append(contentsOf: track[ch][skip..<trackFrames])
                }

            case .additiveOverlap(let overlapFrames):
                let overlap = min(max(0, overlapFrames), min(boundaryFrame, trackFrames))
                let overlapStart = boundaryFrame - overlap
                for ch in 0..<channels {
                    for i in 0..<overlap {
                        combinedChannels[ch][overlapStart + i] += track[ch][i]
                    }
                    combinedChannels[ch].append(contentsOf: track[ch][overlap..<trackFrames])
                }
            }
        }

        let totalFrames = combinedChannels[0].count
        let resetSet = faultInjection == .resetEQStateAtBoundary ? Set(boundaryFrames) : []

        return try Self.renderThroughEngine(
            planarInput: combinedChannels,
            totalFrames: totalFrames,
            outputFormat: outputFormat,
            equalizer: equalizer,
            resetEQAtFrames: resetSet
        )
    }

    /// Renders a planar input buffer through AVAudioPlayerNode -> AVAudioUnitEQ -> mainMixerNode
    /// in AVAudioEngine offline manual rendering mode.
    public static func renderThroughEngine(
        planarInput: [[Float]],
        totalFrames: Int,
        outputFormat: AVAudioFormat,
        equalizer: EqualizerProfile,
        resetEQAtFrames: Set<Int> = []
    ) throws -> RenderedPCMBuffer {
        let channels = Int(outputFormat.channelCount)
        let maxRenderFrames: AVAudioFrameCount = 4096

        let engine = AVAudioEngine()
        let playerNode = AVAudioPlayerNode()
        let eqNode = AVAudioUnitEQ(numberOfBands: max(equalizer.bands.count, 1))
        equalizer.apply(to: eqNode)

        engine.attach(playerNode)
        engine.attach(eqNode)
        engine.connect(playerNode, to: eqNode, format: outputFormat)
        engine.connect(eqNode, to: engine.mainMixerNode, format: outputFormat)
        engine.connect(engine.mainMixerNode, to: engine.outputNode, format: outputFormat)

        do {
            try engine.enableManualRenderingMode(.offline, format: outputFormat, maximumFrameCount: maxRenderFrames)
        } catch {
            throw GaplessRenderError.engineManualRenderFailed(error.localizedDescription)
        }

        try engine.start()
        defer {
            playerNode.stop()
            engine.stop()
        }

        // Schedule bounded chunks onto AVAudioPlayerNode ahead of the offline render cursor.
        let scheduleChunkSize = 16_384
        var scheduledCursor = 0

        func scheduleUpTo(targetFrame: Int) throws {
            while scheduledCursor < min(totalFrames, targetFrame) {
                let count = min(scheduleChunkSize, totalFrames - scheduledCursor)
                guard let buf = AVAudioPCMBuffer(
                    pcmFormat: outputFormat,
                    frameCapacity: AVAudioFrameCount(count)
                ), let ptrs = buf.floatChannelData else {
                    throw GaplessRenderError.bufferAllocationFailed
                }
                buf.frameLength = AVAudioFrameCount(count)
                for ch in 0..<channels {
                    planarInput[ch].withUnsafeBufferPointer { src in
                        guard let base = src.baseAddress else { return }
                        ptrs[ch].update(from: base.advanced(by: scheduledCursor), count: count)
                    }
                }
                playerNode.scheduleBuffer(buf)
                scheduledCursor += count
            }
        }

        try scheduleUpTo(targetFrame: scheduleChunkSize * 2)
        playerNode.play()

        guard let renderBuffer = AVAudioPCMBuffer(
            pcmFormat: engine.manualRenderingFormat,
            frameCapacity: maxRenderFrames
        ) else {
            throw GaplessRenderError.bufferAllocationFailed
        }

        var outputChannels = Array(repeating: [Float](), count: channels)
        for ch in 0..<channels {
            outputChannels[ch].reserveCapacity(totalFrames)
        }

        let sortedResets = resetEQAtFrames.sorted()
        var nextResetIndex = 0
        var renderedFrames = 0

        while renderedFrames < totalFrames {
            if scheduledCursor < totalFrames && (scheduledCursor - renderedFrames) < scheduleChunkSize {
                try scheduleUpTo(targetFrame: renderedFrames + scheduleChunkSize * 2)
            }

            if nextResetIndex < sortedResets.count && renderedFrames == sortedResets[nextResetIndex] {
                eqNode.reset()
                nextResetIndex += 1
            }

            var framesToRender = min(Int(maxRenderFrames), totalFrames - renderedFrames)
            if nextResetIndex < sortedResets.count {
                let distanceToReset = sortedResets[nextResetIndex] - renderedFrames
                if distanceToReset > 0 && distanceToReset < framesToRender {
                    framesToRender = distanceToReset
                }
            }

            let status = try engine.renderOffline(AVAudioFrameCount(framesToRender), to: renderBuffer)
            switch status {
            case .success:
                guard let floatData = renderBuffer.floatChannelData else {
                    throw GaplessRenderError.bufferAllocationFailed
                }
                let actual = Int(renderBuffer.frameLength)
                for ch in 0..<channels {
                    let slice = UnsafeBufferPointer(start: floatData[ch], count: actual)
                    outputChannels[ch].append(contentsOf: slice)
                }
                renderedFrames += actual

            case .insufficientDataFromInputNode:
                if scheduledCursor < totalFrames {
                    try scheduleUpTo(targetFrame: renderedFrames + scheduleChunkSize * 2)
                } else {
                    throw GaplessRenderError.offlineRenderStatus(status)
                }

            default:
                throw GaplessRenderError.offlineRenderStatus(status)
            }
        }

        return RenderedPCMBuffer(sampleRate: outputFormat.sampleRate, channelData: outputChannels)
    }

    public static func decodeFileToPlanarFloat(url: URL, targetFormat: AVAudioFormat) throws -> [[Float]] {
        let file = try AVAudioFile(forReading: url)
        let sourceFormat = file.processingFormat
        let targetChannels = Int(targetFormat.channelCount)
        let chunkFrames: AVAudioFrameCount = 16_384

        var result = Array(repeating: [Float](), count: targetChannels)

        let needsConversion = sourceFormat.sampleRate != targetFormat.sampleRate
            || sourceFormat.channelCount != targetFormat.channelCount
            || sourceFormat.commonFormat != .pcmFormatFloat32
            || sourceFormat.isInterleaved

        if !needsConversion {
            guard let buf = AVAudioPCMBuffer(pcmFormat: sourceFormat, frameCapacity: chunkFrames) else {
                throw GaplessRenderError.bufferAllocationFailed
            }
            while file.framePosition < file.length {
                let remaining = file.length - file.framePosition
                let toRead = AVAudioFrameCount(min(Int64(chunkFrames), remaining))
                if toRead == 0 { break }
                buf.frameLength = 0
                do {
                    try file.read(into: buf, frameCount: toRead)
                } catch let nsError as NSError where nsError.domain == NSOSStatusErrorDomain && nsError.code == -39 {
                    break
                }
                let readCount = Int(buf.frameLength)
                if readCount == 0 { break }
                guard let floatData = buf.floatChannelData else { break }
                for ch in 0..<targetChannels {
                    let slice = UnsafeBufferPointer(start: floatData[ch], count: readCount)
                    result[ch].append(contentsOf: slice)
                }
            }
            return result
        }

        guard let converter = AVAudioConverter(from: sourceFormat, to: targetFormat) else {
            throw GaplessRenderError.converterCreationFailed
        }
        let ratio = targetFormat.sampleRate / sourceFormat.sampleRate
        let outCapacity = AVAudioFrameCount(ceil(Double(chunkFrames) * ratio)) + 1024
        guard let inBuf = AVAudioPCMBuffer(pcmFormat: sourceFormat, frameCapacity: chunkFrames),
              let outBuf = AVAudioPCMBuffer(pcmFormat: targetFormat, frameCapacity: outCapacity) else {
            throw GaplessRenderError.bufferAllocationFailed
        }

        var reachedEOF = false
        while true {
            outBuf.frameLength = 0
            var conversionError: NSError?
            let status = converter.convert(to: outBuf, error: &conversionError) { _, outStatus in
                if reachedEOF {
                    outStatus.pointee = .endOfStream
                    return nil
                }
                inBuf.frameLength = 0
                do {
                    try file.read(into: inBuf, frameCount: chunkFrames)
                } catch {
                    reachedEOF = true
                    outStatus.pointee = .endOfStream
                    return nil
                }
                if inBuf.frameLength == 0 {
                    reachedEOF = true
                    outStatus.pointee = .endOfStream
                    return nil
                }
                outStatus.pointee = .haveData
                return inBuf
            }

            if let conversionError {
                throw conversionError
            }

            let outCount = Int(outBuf.frameLength)
            if outCount > 0, let floatData = outBuf.floatChannelData {
                for ch in 0..<targetChannels {
                    let slice = UnsafeBufferPointer(start: floatData[ch], count: outCount)
                    result[ch].append(contentsOf: slice)
                }
            }

            if status == .endOfStream || (reachedEOF && outCount == 0) {
                break
            }
        }

        return result
    }
}

public enum GaplessBoundaryAnalyzer {
    /// Compares a rendered multi-track sequence against the unsplit continuous reference at each known
    /// track boundary frame, detecting gaps (positive lag), overlaps/drops (negative lag), silence insertions,
    /// and EQ state transients.
    public static func analyze(
        label: String,
        scope: MeasurementScope,
        reference: RenderedPCMBuffer,
        rendered: RenderedPCMBuffer,
        boundaryFrames: [Int64],
        equalizer: EqualizerProfile,
        flatReference: RenderedPCMBuffer? = nil,
        config: BoundaryComparisonConfig = .strictLossless
    ) -> [BoundaryComparisonResult] {
        let eqDeltaVsFlat: Float? = flatReference.map { flat in
            computeRMSDelta(a: reference, b: flat, range: 0..<min(reference.frameCount, flat.frameCount))
        }

        return boundaryFrames.enumerated().map { index, boundary64 in
            let boundary = Int(boundary64)
            let sampleRate = reference.sampleRate
            let channels = min(reference.channels, rendered.channels)

            let neededAfter = boundary + 64 + config.correlationWindowFrames
            guard channels > 0,
                  boundary >= config.windowRadiusFrames,
                  reference.frameCount >= neededAfter,
                  rendered.frameCount >= boundary + 64 + min(1024, config.correlationWindowFrames) else {
                return BoundaryComparisonResult(
                    label: label,
                    scope: scope,
                    boundaryIndex: index,
                    expectedBoundaryFrame: boundary64,
                    sampleRate: sampleRate,
                    equalizerName: equalizer.name,
                    equalizerEnabled: equalizer.isEnabled,
                    detectedLagFrames: 0,
                    detectedLagMilliseconds: 0,
                    lagCorrelation: 0,
                    maxAbsDelta: .infinity,
                    rmsDelta: .infinity,
                    preBoundaryRMSDelta: .infinity,
                    postBoundaryRMSDelta: .infinity,
                    referenceRMS: 0,
                    snrDB: -.infinity,
                    maxSilentRunFrames: 0,
                    boundaryMaxStepDelta: 0,
                    referenceMaxStepDelta: 0,
                    eqDeltaVsFlatRMS: eqDeltaVsFlat,
                    anomaly: .insufficientFrames,
                    passed: false,
                    notes: "Insufficient rendered frames (\(rendered.frameCount)) for boundary at \(boundary64)."
                )
            }

            // 1. Cross-correlation lag search on post-boundary window.
            // lag > 0: rendered[i + lag] aligns with reference[i] => gap of `lag` frames inserted.
            // lag < 0: rendered[i + lag] aligns with reference[i] => overlap/drop of `|lag|` frames.
            let corrStart = boundary + 64
            let corrLen = min(config.correlationWindowFrames, reference.frameCount - corrStart)
            let (bestLag, bestCorr) = findBestLag(
                reference: reference,
                rendered: rendered,
                refStart: corrStart,
                windowLength: corrLen,
                maxLag: config.maxSearchLagFrames
            )

            // 2. Direct sample-for-sample error metrics around the boundary (zero-lag comparison).
            let winStart = max(0, boundary - config.windowRadiusFrames)
            let winEnd = min(min(reference.frameCount, rendered.frameCount), boundary + config.windowRadiusFrames)
            let (maxAbsDelta, rmsDelta, refRMS) = computeDeltaMetrics(
                reference: reference,
                rendered: rendered,
                range: winStart..<winEnd
            )

            let preStart = max(0, boundary - 512)
            let preRMSDelta = computeRMSDelta(a: reference, b: rendered, range: preStart..<boundary)
            let postEnd = min(min(reference.frameCount, rendered.frameCount), boundary + 512)
            let postRMSDelta = computeRMSDelta(a: reference, b: rendered, range: boundary..<postEnd)

            let snrDB: Double
            if rmsDelta <= 1e-12 {
                snrDB = 240.0
            } else if refRMS > 0 {
                snrDB = 20.0 * log10(Double(refRMS) / Double(rmsDelta))
            } else {
                snrDB = 0
            }

            // 3. Silence run check right around the boundary (±512 frames).
            let silenceStart = max(0, boundary - 512)
            let silenceEnd = min(rendered.frameCount, boundary + 512)
            let maxSilentRun = longestSilentRun(
                buffer: rendered,
                range: silenceStart..<silenceEnd,
                threshold: config.silenceThreshold
            )

            // 4. Local derivative/click check across boundary.
            let stepStart = max(1, boundary - 4)
            let stepEnd = min(min(reference.frameCount, rendered.frameCount), boundary + 4)
            let boundaryMaxStep = maxSampleStep(buffer: rendered, range: stepStart..<stepEnd)
            let refMaxStep = maxSampleStep(buffer: reference, range: stepStart..<stepEnd)

            // 5. Classify anomaly and verdict.
            let anomaly: BoundaryAnomalyKind
            let passed: Bool
            var notes: [String] = []

            if bestLag > config.maxAllowedLagFrames {
                anomaly = .gap(frames: bestLag)
                passed = false
                notes.append("Detected gap of +\(bestLag) frames (\(String(format: "%.3f", Double(bestLag) / sampleRate * 1000)) ms).")
            } else if bestLag < -config.maxAllowedLagFrames {
                anomaly = .overlap(frames: -bestLag)
                passed = false
                notes.append("Detected overlap/drop of \(bestLag) frames (\(String(format: "%.3f", Double(bestLag) / sampleRate * 1000)) ms).")
            } else if maxSilentRun > config.maxAllowedSilentRunFrames {
                anomaly = .gap(frames: maxSilentRun)
                passed = false
                notes.append("Detected silent run of \(maxSilentRun) frames near boundary.")
            } else if maxAbsDelta > config.maxAllowedPeakDelta || rmsDelta > config.maxAllowedRMSDelta {
                if preRMSDelta < postRMSDelta * 0.25 && postRMSDelta > config.maxAllowedRMSDelta {
                    anomaly = .eqStateTransient
                    notes.append("Zero sample lag, but post-boundary transient (pre RMS \(String(format: "%.6f", preRMSDelta)) vs post RMS \(String(format: "%.6f", postRMSDelta))) indicates EQ/filter state reset or discontinuity.")
                } else {
                    anomaly = .waveformDiscontinuity
                    notes.append("Zero sample lag, but boundary delta exceeds threshold (peak \(String(format: "%.6f", maxAbsDelta)), RMS \(String(format: "%.6f", rmsDelta))).")
                }
                passed = false
            } else {
                anomaly = .none
                passed = true
                notes.append("Aligned within tolerance (lag=\(bestLag) frames, peakDelta=\(String(format: "%.2e", maxAbsDelta)), SNR=\(String(format: "%.1f", snrDB)) dB).")
            }

            if let eqDeltaVsFlat {
                notes.append("EQ vs flat RMS delta=\(String(format: "%.4f", eqDeltaVsFlat)).")
            }

            return BoundaryComparisonResult(
                label: label,
                scope: scope,
                boundaryIndex: index,
                expectedBoundaryFrame: boundary64,
                sampleRate: sampleRate,
                equalizerName: equalizer.name,
                equalizerEnabled: equalizer.isEnabled,
                detectedLagFrames: bestLag,
                detectedLagMilliseconds: Double(bestLag) / sampleRate * 1000.0,
                lagCorrelation: bestCorr,
                maxAbsDelta: maxAbsDelta,
                rmsDelta: rmsDelta,
                preBoundaryRMSDelta: preRMSDelta,
                postBoundaryRMSDelta: postRMSDelta,
                referenceRMS: refRMS,
                snrDB: snrDB,
                maxSilentRunFrames: maxSilentRun,
                boundaryMaxStepDelta: boundaryMaxStep,
                referenceMaxStepDelta: refMaxStep,
                eqDeltaVsFlatRMS: eqDeltaVsFlat,
                anomaly: anomaly,
                passed: passed,
                notes: notes.joined(separator: " ")
            )
        }
    }

    private static func findBestLag(
        reference: RenderedPCMBuffer,
        rendered: RenderedPCMBuffer,
        refStart: Int,
        windowLength: Int,
        maxLag: Int
    ) -> (lag: Int, correlation: Double) {
        let channels = min(reference.channels, rendered.channels)
        let ref0 = reference.channelData[0]

        // Precompute reference energy on channel 0 for fast coarse+fine scan, then verify across all channels.
        var refEnergy: Double = 0
        for i in 0..<windowLength {
            let v = Double(ref0[refStart + i])
            refEnergy += v * v
        }
        guard refEnergy > 1e-12 else { return (0, 0) }

        let minValidLag = max(-maxLag, -refStart)
        let maxValidLag = min(maxLag, rendered.frameCount - (refStart + windowLength))
        guard minValidLag <= maxValidLag else { return (0, 0) }

        func score(lag: Int, stride: Int, allChannels: Bool) -> Double {
            let chCount = allChannels ? channels : 1
            var dot: Double = 0
            var rE: Double = 0
            var xE: Double = 0
            for ch in 0..<chCount {
                let r = reference.channelData[ch]
                let x = rendered.channelData[ch]
                var i = 0
                while i < windowLength {
                    let rv = Double(r[refStart + i])
                    let xv = Double(x[refStart + lag + i])
                    dot += rv * xv
                    rE += rv * rv
                    xE += xv * xv
                    i += stride
                }
            }
            let denom = sqrt(rE * xE)
            return denom > 1e-12 ? dot / denom : -1.0
        }

        // Fast check lag 0 first; if near-exact match, still scan neighborhood to confirm global optimum.
        let bestLag = 0
        let bestScore = score(lag: 0, stride: 1, allChannels: true)
        if bestScore > 0.99999 {
            return (0, bestScore)
        }

        // Coarse scan across [-maxLag, +maxLag] using decimated stride 4 for speed, tracking top candidates.
        var topCandidates: [(lag: Int, score: Double)] = [(0, bestScore)]
        var lag = minValidLag
        while lag <= maxValidLag {
            let s = score(lag: lag, stride: 4, allChannels: false)
            if s > 0.5 {
                topCandidates.append((lag, s))
            }
            lag += 1
        }
        // Sort descending and refine top 24 lags at full resolution across all channels.
        topCandidates.sort { $0.score > $1.score }
        var refinedBestLag = bestLag
        var refinedBestScore = bestScore
        var evaluated = Set<Int>([0])

        for candidate in topCandidates.prefix(24) {
            for delta in -2...2 {
                let l = candidate.lag + delta
                guard l >= minValidLag, l <= maxValidLag, !evaluated.contains(l) else { continue }
                evaluated.insert(l)
                let s = score(lag: l, stride: 1, allChannels: true)
                if s > refinedBestScore {
                    refinedBestScore = s
                    refinedBestLag = l
                }
            }
        }

        return (refinedBestLag, refinedBestScore)
    }

    private static func computeDeltaMetrics(
        reference: RenderedPCMBuffer,
        rendered: RenderedPCMBuffer,
        range: Range<Int>
    ) -> (maxAbs: Float, rms: Float, refRMS: Float) {
        let channels = min(reference.channels, rendered.channels)
        guard channels > 0, !range.isEmpty else { return (0, 0, 0) }
        var maxAbs: Float = 0
        var sumSqDelta: Double = 0
        var sumSqRef: Double = 0
        var count = 0

        for ch in 0..<channels {
            let r = reference.channelData[ch]
            let x = rendered.channelData[ch]
            for i in range {
                let rv = r[i]
                let d = abs(x[i] - rv)
                if d > maxAbs { maxAbs = d }
                sumSqDelta += Double(d) * Double(d)
                sumSqRef += Double(rv) * Double(rv)
                count += 1
            }
        }
        let rms = count > 0 ? Float(sqrt(sumSqDelta / Double(count))) : 0
        let refRMS = count > 0 ? Float(sqrt(sumSqRef / Double(count))) : 0
        return (maxAbs, rms, refRMS)
    }

    private static func computeRMSDelta(
        a: RenderedPCMBuffer,
        b: RenderedPCMBuffer,
        range: Range<Int>
    ) -> Float {
        let channels = min(a.channels, b.channels)
        guard channels > 0, !range.isEmpty else { return 0 }
        var sumSq: Double = 0
        var count = 0
        for ch in 0..<channels {
            let ca = a.channelData[ch]
            let cb = b.channelData[ch]
            for i in range {
                let d = Double(ca[i] - cb[i])
                sumSq += d * d
                count += 1
            }
        }
        return count > 0 ? Float(sqrt(sumSq / Double(count))) : 0
    }

    private static func longestSilentRun(
        buffer: RenderedPCMBuffer,
        range: Range<Int>,
        threshold: Float
    ) -> Int {
        guard buffer.channels > 0, !range.isEmpty else { return 0 }
        var longest = 0
        var current = 0
        for i in range {
            var frameMax: Float = 0
            for ch in 0..<buffer.channels {
                let v = abs(buffer.channelData[ch][i])
                if v > frameMax { frameMax = v }
            }
            if frameMax < threshold {
                current += 1
                if current > longest { longest = current }
            } else {
                current = 0
            }
        }
        return longest
    }

    private static func maxSampleStep(buffer: RenderedPCMBuffer, range: Range<Int>) -> Float {
        guard buffer.channels > 0, range.lowerBound >= 1, !range.isEmpty else { return 0 }
        var maxStep: Float = 0
        for ch in 0..<buffer.channels {
            let samples = buffer.channelData[ch]
            for i in range {
                let step = abs(samples[i] - samples[i - 1])
                if step > maxStep { maxStep = step }
            }
        }
        return maxStep
    }
}
