import Accelerate
import AVFAudio
import Foundation

/// Single real `AVAudioEngine` playback path used for local files, direct HTTP streams,
/// and forced server-transcoded streams.
///
/// The player routes through a six-band EQ on mono and stereo graphs and
/// directly to the main mixer on multichannel graphs.
/// Supports real-time playback as well as offline manual rendering for sample-accurate diagnostics.
public final class AudioPlaybackEngine: @unchecked Sendable {
    private struct TrackSegment {
        let trackID: String
        let source: AudioTrackSource
        // The decoder filling the queue may already be on the next song.
        // Retain the audible segment's own decoder until its last frame plays.
        let decoder: any AudioTrackDecoder
        let normalizationGainDB: Double?
        var report: PlaybackDeliveryReport
        let duration: Double
        let startTimelineFrame: AVAudioFramePosition
        let seekBaseSeconds: Double
        var framesScheduledInGraph: AVAudioFramePosition = 0
        var eofReached: Bool = false
        var readFailure: Error?

        var endTimelineFrame: AVAudioFramePosition {
            startTimelineFrame + framesScheduledInGraph
        }

        // A stream's duration can come from an underestimated catalog value.
        // Already decoded audio is a lower bound. Keep unknown lengths seekable.
        func playbackDuration(sampleRate: Double) -> Double {
            guard duration > 0 || eofReached else { return 0 }
            return max(duration, seekBaseSeconds + Double(framesScheduledInGraph) / sampleRate)
        }
    }

    private struct ScheduledPCM {
        let startFrame: AVAudioFramePosition
        let buffer: AVAudioPCMBuffer

        var endFrame: AVAudioFramePosition { startFrame + AVAudioFramePosition(buffer.frameLength) }
    }

    private struct QueuedNextTrack {
        let trackID: String
        let source: AudioTrackSource
        let normalizationGainDB: Double?
    }

    private let engine = AVAudioEngine()
    private let playerNode = AVAudioPlayerNode()
    private let eqNode = AVAudioUnitEQ(numberOfBands: EqualizerConfiguration.bandFrequencies.count)
    // A power-of-two PCM boost covers the full +12 dB preamp range while
    // canceling exactly at 0 dB. Player volume can then control queued audio in 0...1.
    private static let multichannelPCMBoost: Float = 4

    private let transport: any HTTPTransport
    private let recoveryPolicy: StreamRecoveryPolicy
    private let stateLock = NSLock()
    private let decodeQueue = DispatchQueue(label: "app.toccata.audio.decode", qos: .userInitiated)

    private var graphFormat: AVAudioFormat
    private var isOfflineMode = false
    // A read can block on network I/O. Track what the listener has heard independently.
    private let completionQueue = DispatchQueue(label: "app.toccata.audio.completions", qos: .userInitiated)
    private let scheduleAheadSeconds = 4.0
    private let nextTrackOpenLeadSeconds = 20.0
    private let streamPrerollSeconds = 0.5
    private let chunkFrameCapacity: AVAudioFrameCount = 4096

    // Playback state protected by stateLock
    private var state: PlaybackEngineSnapshot.State = .idle
    private var generation: UInt64 = 0
    private var outputEpoch: UInt64 = 0
    private var shouldBePlaying = false
    private var equalizer = EqualizerConfiguration()
    private var normalizeTracks = false
    private var activeNormalizationGainDB: Double?
    private var volume: Float = 1.0
    private var outputRoute: String = "Default"
    private var routeCapabilities: AudioOutputRouteCapabilities = .stereo()
    private var lastErrorMessage: String?
    private var lastFailure: PlaybackFailureInfo?
    private var recoveryState: StreamRecoveryState?

    private var activeTrackID: String?
    private var activeSource: AudioTrackSource?
    private var activeReader: GraphPCMReader?

    private var segments: [TrackSegment] = []
    private var pendingPCM: [ScheduledPCM] = []
    private var completedTimelineFrames: AVAudioFramePosition = 0
    // Stopping a drained node resets its sample clock, but the timeline continues.
    private var playerStartFrame: AVAudioFramePosition = 0
    private var pausedPositionSeconds: Double = 0
    private var queuedNext: QueuedNextTrack?
    private var preopenedNextTrackID: String?
    private var preopenedNextDecoder: (any AudioTrackDecoder)?

    private var loadTask: Task<Void, Never>?
    private var openingNext: Task<Void, Never>?
    private var positionTimer: DispatchSourceTimer?
    private var configObserver: NSObjectProtocol?
    private var eventContinuations: [UUID: AsyncStream<AudioEngineEvent>.Continuation] = [:]

    public init(
        transport: any HTTPTransport = URLSessionHTTPTransport(),
        recoveryPolicy: StreamRecoveryPolicy = .default,
        initialSampleRate: Double = 44_100,
        initialChannels: AVAudioChannelCount = 2
    ) {
        self.transport = transport
        self.recoveryPolicy = recoveryPolicy
        self.graphFormat = PCMFormatFactory.makeFloat32Format(
            sampleRate: initialSampleRate,
            channels: initialChannels
        ) ?? AVAudioFormat(standardFormatWithSampleRate: 44_100, channels: 2)!

        configureGraph()
        applyEqualizerLocked()
        engine.mainMixerNode.outputVolume = volume
        observeConfigurationChanges()
    }

    deinit {
        if let configObserver {
            NotificationCenter.default.removeObserver(configObserver)
        }
        stop()
        stateLock.lock()
        let continuations = Array(eventContinuations.values)
        eventContinuations.removeAll()
        stateLock.unlock()
        for continuation in continuations {
            continuation.finish()
        }
    }

    // MARK: - Public Inspection & Diagnostics API

    var isOutputRunning: Bool {
        stateLock.withLock { engine.isRunning }
    }

    var playerVolume: Float {
        stateLock.withLock { playerNode.volume }
    }

    public var processingFormat: AVAudioFormat {
        stateLock.lock()
        defer { stateLock.unlock() }
        return graphFormat
    }

    public var currentDeliveryReport: PlaybackDeliveryReport? {
        stateLock.lock()
        defer { stateLock.unlock() }
        return segments.first?.report.withUpdatedMetrics(
            outputRoute: outputRoute,
            outputChannels: Int(graphFormat.channelCount)
        )
    }

    public func events() -> AsyncStream<AudioEngineEvent> {
        let id = UUID()
        return AsyncStream(bufferingPolicy: .bufferingNewest(64)) { continuation in
            stateLock.lock()
            eventContinuations[id] = continuation
            stateLock.unlock()
            continuation.onTermination = { [weak self] _ in
                guard let self else { return }
                self.stateLock.lock()
                self.eventContinuations.removeValue(forKey: id)
                self.stateLock.unlock()
            }
        }
    }

    public func currentSnapshot() -> PlaybackEngineSnapshot {
        stateLock.lock()
        let snap = buildSnapshotLocked()
        stateLock.unlock()
        return snap
    }

    /// Check at delivery time, since the main actor may already have requested
    /// a different position in the same occurrence while this update was buffered.
    public func isCurrent(_ snapshot: PlaybackEngineSnapshot) -> Bool {
        stateLock.withLock {
            snapshot.playbackGeneration == generation && snapshot.trackID == activeTrackID
        }
    }

    public func updateOutputRoute(_ routeName: String) {
        stateLock.lock()
        outputRoute = routeName
        routeCapabilities = AudioOutputRouteCapabilities(
            routeName: routeName,
            maxOutputChannels: routeCapabilities.maxOutputChannels,
            preferredSampleRate: routeCapabilities.preferredSampleRate,
            supportsMultichannel: routeCapabilities.supportsMultichannel
        )
        if !segments.isEmpty {
            segments[0].report = segments[0].report.withUpdatedMetrics(
                outputRoute: routeName,
                outputChannels: Int(graphFormat.channelCount)
            )
        }
        let snap = buildSnapshotLocked()
        stateLock.unlock()
        emit(.snapshot(snap))
    }

    public func updateOutputRoute(_ capabilities: AudioOutputRouteCapabilities) {
        stateLock.lock()
        outputRoute = capabilities.routeName
        routeCapabilities = capabilities
        if !segments.isEmpty {
            segments[0].report = segments[0].report.withUpdatedMetrics(
                outputRoute: capabilities.routeName,
                outputChannels: Int(graphFormat.channelCount)
            )
        }
        let snap = buildSnapshotLocked()
        stateLock.unlock()
        emit(.snapshot(snap))
    }

    // MARK: - Offline Manual Rendering (Unit Tests & Diagnostics)

    /// Switches this engine into offline manual rendering mode using the exact same
    /// `AVAudioPlayerNode -> AVAudioUnitEQ -> mainMixerNode` graph without touching hardware output.
    public func enableOfflineRendering(
        sampleRate: Double = 44_100,
        channels: AVAudioChannelCount = 2,
        maxFramesPerSlice: AVAudioFrameCount = 4096
    ) throws {
        stateLock.lock()
        defer { stateLock.unlock() }

        engine.stop()
        if let format = PCMFormatFactory.makeFloat32Format(sampleRate: sampleRate, channels: channels) {
            graphFormat = format
        }
        isOfflineMode = true
        reconnectGraphLocked()
        try engine.enableManualRenderingMode(.offline, format: graphFormat, maximumFrameCount: maxFramesPerSlice)
        try engine.start()
    }

    /// Loads a track synchronously/async in offline mode and starts `playerNode` so `renderOffline`
    /// renders its PCM samples through the live EQ and gain graph.
    public func loadForOfflineRendering(
        trackID: String,
        source: AudioTrackSource,
        nextTrackID: String? = nil,
        nextSource: AudioTrackSource? = nil,
        normalizationGainDB: Double? = nil,
        nextNormalizationGainDB: Double? = nil
    ) async throws {
        let (gen, route): (UInt64, String) = stateLock.withLock {
            generation &+= 1
            let gen = generation
            cancelDecodersLocked()
            playerNode.stop()
            segments.removeAll()
            pendingPCM.removeAll()
            completedTimelineFrames = 0
            playerStartFrame = 0
            pausedPositionSeconds = 0
            queuedNext = nextTrackID.flatMap { id in
                nextSource.map { QueuedNextTrack(trackID: id, source: $0, normalizationGainDB: nextNormalizationGainDB) }
            }
            lastErrorMessage = nil
            lastFailure = nil
            recoveryState = nil
            return (gen, outputRoute)
        }

        let recoveryHandler: @Sendable (StreamRecoveryState) -> Void = { [weak self] event in
            self?.handleRecoveryEvent(event, generation: gen)
        }

        let decoder = try await AudioDecoderFactory.open(
            source: source,
            transport: transport,
            outputRoute: route,
            recoveryPolicy: recoveryPolicy,
            startPositionSeconds: 0,
            onRecoveryEvent: recoveryHandler
        )

        var nextDecoder: (any AudioTrackDecoder)?
        if let nextSource {
            nextDecoder = try await AudioDecoderFactory.open(
                source: nextSource,
                transport: transport,
                outputRoute: route,
                recoveryPolicy: recoveryPolicy,
                startPositionSeconds: 0,
                onRecoveryEvent: recoveryHandler
            )
        }

        let accepted: Bool = stateLock.withLock {
            guard gen == generation else {
                return false
            }
            activeTrackID = trackID
            activeSource = source
            activeNormalizationGainDB = normalizationGainDB
            activeReader = GraphPCMReader(decoder)
            preopenedNextTrackID = nextTrackID
            preopenedNextDecoder = nextDecoder
            segments = [
                TrackSegment(
                    trackID: trackID,
                    source: source,
                    decoder: decoder,
                    normalizationGainDB: normalizationGainDB,
                    report: decoder.deliveryReport,
                    duration: decoder.duration,
                    startTimelineFrame: 0,
                    seekBaseSeconds: 0
                )
            ]
            shouldBePlaying = true
            state = .playing
            return true
        }

        if !accepted {
            decoder.cancel()
            nextDecoder?.cancel()
            return
        }

        try scheduleOfflineBuffersIfNeeded(targetFramesAhead: Int64(chunkFrameCapacity * 4))
        try stateLock.withLock {
            guard gen == generation else { throw AudioPlaybackError.cancelled }
            if !engine.isRunning { try engine.start() }
            playerNode.play()
        }
    }

    /// Renders `frames` PCM frames through the active `AVAudioEngine` graph in offline mode.
    public func renderOffline(frames: AVAudioFrameCount) throws -> AVAudioPCMBuffer {
        try scheduleOfflineBuffersIfNeeded(targetFramesAhead: Int64(frames) + Int64(chunkFrameCapacity * 2))

        guard let buffer = AVAudioPCMBuffer(pcmFormat: graphFormat, frameCapacity: frames) else {
            throw AudioPlaybackError.engineStartFailed("Unable to allocate offline render buffer")
        }
        let status = try engine.renderOffline(frames, to: buffer)
        switch status {
        case .success, .insufficientDataFromInputNode:
            advanceCompletedFrames(by: AVAudioFramePosition(buffer.frameLength))
            return buffer
        case .cannotDoInCurrentContext:
            return buffer
        case .error:
            throw AudioPlaybackError.engineStartFailed("Offline render error")
        @unknown default:
            return buffer
        }
    }

    // MARK: - Live Playback Controls

    public func loadAndPlay(
        trackID: String,
        source: AudioTrackSource,
        startPosition: Double = 0,
        autoplay: Bool = true,
        normalizationGainDB: Double? = nil
    ) {
        stateLock.lock()
        generation &+= 1
        let gen = generation
        loadTask?.cancel()
        cancelDecodersLocked()
        playerNode.stop()
        segments.removeAll()
        pendingPCM.removeAll()
        completedTimelineFrames = 0
        playerStartFrame = 0
        activeTrackID = trackID
        activeSource = source
        activeNormalizationGainDB = normalizationGainDB
        pausedPositionSeconds = max(0, startPosition)
        shouldBePlaying = autoplay
        if !autoplay { pauseOutputLocked() }
        lastErrorMessage = nil
        lastFailure = nil
        recoveryState = nil
        state = .loading
        let route = outputRoute
        let loadingSnap = buildSnapshotLocked()
        stateLock.unlock()

        stopPositionTimer()
        emit(.snapshot(loadingSnap))

        let task = Task { [weak self] in
            guard let self else { return }
            do {
                let effectiveSource = self.sourceAdjustedForStartPosition(source, startPosition: startPosition)
                let decoder = try await AudioDecoderFactory.open(
                    source: effectiveSource.source,
                    transport: self.transport,
                    outputRoute: route,
                    recoveryPolicy: self.recoveryPolicy,
                    startPositionSeconds: effectiveSource.appliedStartOffset,
                    onRecoveryEvent: { [weak self] event in
                        self?.handleRecoveryEvent(event, generation: gen)
                    }
                )
                try Task.checkCancellation()

                var actualSeekBase = effectiveSource.appliedStartOffset
                if startPosition > 0 && actualSeekBase == 0 && decoder.canSeekNatively {
                    let targetFrame = AVAudioFramePosition(startPosition * decoder.sourceFormat.sampleRate)
                    try decoder.seek(toFrame: targetFrame)
                    actualSeekBase = startPosition
                }

                try self.activateDecoder(
                    decoder,
                    trackID: trackID,
                    source: source,
                    seekBaseSeconds: actualSeekBase,
                    generation: gen
                )
            } catch is CancellationError {
                return
            } catch AudioPlaybackError.cancelled {
                return
            } catch {
                self.handleFailure(trackID: trackID, generation: gen, error: error)
            }
        }

        stateLock.lock()
        if gen == generation {
            loadTask = task
        } else {
            task.cancel()
        }
        stateLock.unlock()
    }

    public func setNextTrack(id: String?, source: AudioTrackSource?, normalizationGainDB: Double? = nil) {
        stateLock.lock()
        if segments.count > 1 {
            if segments[1].trackID == id, source != nil {
                stateLock.unlock()
                return
            }
            // Stopping the player is the only way to discard PCM it already
            // accepted. Keep the unplayed part of the current track without
            // reopening a network stream or seeking its decoder.
            queuedNext = id.flatMap { id in
                source.map { QueuedNextTrack(trackID: id, source: $0, normalizationGainDB: normalizationGainDB) }
            }
            discardScheduledSuccessorLocked()
            return
        }
        if queuedNext?.trackID != id || source == nil {
            cancelNextOpenLocked()
        }
        if let id, let source {
            queuedNext = QueuedNextTrack(trackID: id, source: source, normalizationGainDB: normalizationGainDB)
        } else {
            queuedNext = nil
        }
        if !isOfflineMode { openNextIfReadyLocked() }
        stateLock.unlock()
    }

    private func discardScheduledSuccessorLocked() {
        let head = segments[0]
        let playhead = min(head.endTimelineFrame, max(completedTimelineFrames, renderedFrameLocked()))
        generation &+= 1
        let gen = generation
        cancelDecodersLocked()
        playerNode.stop()
        segments.removeSubrange(1...)
        pendingPCM.removeAll { $0.endFrame <= playhead || $0.startFrame >= head.endTimelineFrame }
        completedTimelineFrames = playhead
        playerStartFrame = playhead
        pausedPositionSeconds = head.seekBaseSeconds
            + Double(playhead - head.startTimelineFrame) / graphFormat.sampleRate

        reschedulePCMLocked(from: playhead)
        if shouldBePlaying && !pendingPCM.isEmpty { playerNode.play() }
        if !isOfflineMode { openNextIfReadyLocked() }
        let snapshot = buildSnapshotLocked()
        stateLock.unlock()
        emit(.snapshot(snapshot))
        checkCompletionOrTransition(generation: gen)
    }

    private func reschedulePCMLocked(from playhead: AVAudioFramePosition) {
        let gen = generation
        if let first = pendingPCM.first, first.startFrame < playhead {
            let buffer = first.buffer
            let skip = Int(playhead - first.startFrame)
            let count = Int(buffer.frameLength) - skip
            // Graph PCM is always planar Float32. The stopped node has released
            // the buffers, so only the partially rendered buffer needs a move.
            if let channels = buffer.floatChannelData {
                for channel in 0..<Int(buffer.format.channelCount) {
                    memmove(channels[channel], channels[channel].advanced(by: skip), count * MemoryLayout<Float>.stride)
                }
            }
            buffer.frameLength = AVAudioFrameCount(count)
            pendingPCM[0] = ScheduledPCM(startFrame: playhead, buffer: buffer)
        }
        for item in pendingPCM {
            schedulePCMLocked(item, generation: gen)
        }
    }

    private func schedulePCMLocked(_ item: ScheduledPCM, generation gen: UInt64) {
        let buffer = item.buffer
        if isOfflineMode {
            playerNode.scheduleBuffer(buffer, completionHandler: nil)
        } else {
            let epoch = outputEpoch
            let endFrame = item.endFrame
            // stop() waits for pending completion handlers. Never lock the state on AVFAudio's callback queue.
            playerNode.scheduleBuffer(buffer, completionCallbackType: .dataPlayedBack) { [weak self] _ in
                self?.completionQueue.async { [weak self] in
                    guard let self else { return }
                    self.advanceCompletedFrames(through: endFrame, expectedGeneration: gen, expectedOutput: epoch)
                    self.kickScheduler(generation: gen)
                }
            }
        }
    }

    public func play() {
        stateLock.lock()
        guard activeReader != nil else {
            let source = activeSource
            let trackID = activeTrackID
            let pos = pausedPositionSeconds
            let gain = activeNormalizationGainDB
            stateLock.unlock()
            if let trackID, let source {
                loadAndPlay(trackID: trackID, source: source, startPosition: pos, autoplay: true, normalizationGainDB: gain)
            }
            return
        }
        shouldBePlaying = true
        do {
            if !engine.isRunning {
                try engine.start()
            }
            if isOfflineMode {
                if !playerNode.isPlaying { playerNode.play() }
                state = .playing
            } else {
                startPlayerIfReadyLocked()
            }
            let snap = buildSnapshotLocked()
            let gen = generation
            let drained = !isOfflineMode && scheduledFramesAheadLocked == 0
            stateLock.unlock()
            startPositionTimer()
            emit(.snapshot(snap))
            // A paused seek can reach EOF or fail while the graph is stopped.
            if drained { checkCompletionOrTransition(generation: gen) }
        } catch {
            let gen = generation
            let trackID = activeTrackID
            stateLock.unlock()
            handleFailure(trackID: trackID, generation: gen, error: error)
        }
    }

    // iOS derives the system Play/Pause button from the live audio session.
    // A paused or drained player node still leaves the engine rendering silence.
    private func pauseOutputLocked() {
        if !isOfflineMode && engine.isRunning {
            engine.pause()
        }
    }

    public func pause() {
        stateLock.lock()
        shouldBePlaying = false
        pausedPositionSeconds = currentPositionLocked()
        if playerNode.isPlaying {
            playerNode.pause()
        }
        pauseOutputLocked()
        if state == .playing || state == .loading {
            state = .paused
        }
        let snap = buildSnapshotLocked()
        stateLock.unlock()
        stopPositionTimer()
        emit(.snapshot(snap))
    }

    public func stop() {
        stateLock.lock()
        generation &+= 1
        loadTask?.cancel()
        loadTask = nil
        shouldBePlaying = false
        cancelDecodersLocked()
        playerNode.stop()
        pauseOutputLocked()
        segments.removeAll()
        pendingPCM.removeAll()
        completedTimelineFrames = 0
        playerStartFrame = 0
        activeTrackID = nil
        activeSource = nil
        activeNormalizationGainDB = nil
        queuedNext = nil
        pausedPositionSeconds = 0
        state = .idle
        lastErrorMessage = nil
        lastFailure = nil
        recoveryState = nil
        let snap = buildSnapshotLocked()
        stateLock.unlock()
        stopPositionTimer()
        emit(.snapshot(snap))
    }

    public func seek(to seconds: Double) {
        stateLock.lock()
        seekLocked(to: seconds)
    }

    /// Called with stateLock held. Releases it before decoding or re-opening a stream.
    private func seekLocked(to seconds: Double) {
        let target = seconds.isFinite ? max(0, seconds) : 0
        guard let trackID = activeTrackID, let source = activeSource else {
            stateLock.unlock()
            return
        }
        let resume = shouldBePlaying
        let gain = activeNormalizationGainDB
        let existingDecoder = segments.first?.decoder
        let duration = segments.first?.playbackDuration(sampleRate: graphFormat.sampleRate) ?? 0
        let clamped = duration > 0 ? min(target, duration) : target
        let canSeekNatively = existingDecoder?.canSeekNatively == true
        // An unsupported seek must leave the scheduled successor intact.
        // During initial open, a replacement load can still apply the position.
        if !canSeekNatively && state != .loading {
            guard case let .httpStream(request, _) = source, request.seekURLBuilder != nil else {
                stateLock.unlock()
                return
            }
        }
        if segments.count > 1 {
            let successor = segments[1]
            queuedNext = QueuedNextTrack(trackID: successor.trackID, source: successor.source,
                                         normalizationGainDB: successor.normalizationGainDB)
            successor.decoder.cancel()
        }

        if let existingDecoder, canSeekNatively {
            generation &+= 1
            let gen = generation
            let offline = isOfflineMode
            loadTask?.cancel()
            cancelNextOpenLocked()
            if offline { engine.stop() }
            playerNode.stop()
            pendingPCM.removeAll()
            eqNode.reset()
            completedTimelineFrames = 0
            playerStartFrame = 0
            pausedPositionSeconds = clamped
            activeReader = GraphPCMReader(existingDecoder)
            // The decoder may be blocked in a range read. Its latest report is already here.
            let report = segments[0].report.withUpdatedMetrics(outputRoute: outputRoute)
            segments = [
                TrackSegment(
                    trackID: trackID,
                    source: source,
                    decoder: existingDecoder,
                    normalizationGainDB: gain,
                    report: report,
                    duration: existingDecoder.duration,
                    startTimelineFrame: 0,
                    seekBaseSeconds: clamped
                )
            ]
            stateLock.unlock()

            decodeQueue.async { [weak self] in
                guard let self else { return }
                guard self.stateLock.withLock({ gen == self.generation }) else { return }
                do {
                    let frame = AVAudioFramePosition(clamped * existingDecoder.sourceFormat.sampleRate)
                    try existingDecoder.seek(toFrame: frame)
                    if offline {
                        // Queue the first frames before starting the manual rendering clock.
                        try self.scheduleOfflineBuffersIfNeeded(targetFramesAhead: Int64(self.chunkFrameCapacity * 3))
                    }
                    let result = try self.stateLock.withLock { () -> PlaybackEngineSnapshot? in
                        guard gen == self.generation else { return nil }
                        if self.shouldBePlaying {
                            if !self.engine.isRunning {
                                try self.engine.start()
                            }
                            if offline { self.playerNode.play() }
                            self.state = offline ? .playing : .loading
                        } else {
                            self.state = .paused
                        }
                        return self.buildSnapshotLocked()
                    }
                    guard let snap = result else { return }
                    self.emit(.snapshot(snap))
                    // Manual rendering schedules its own buffers. Two schedulers can consume
                    // adjacent blocks of the same decoder and enqueue them in the wrong order.
                    if !offline { self.fillScheduleQueue(generation: gen) }
                } catch {
                    self.handleFailure(trackID: trackID, generation: gen, error: error)
                }
            }
            return
        }
        stateLock.unlock()

        loadAndPlay(trackID: trackID, source: source, startPosition: clamped, autoplay: resume,
                    normalizationGainDB: gain)
    }

    // MARK: - Audio Processing Controls (Volume, 6-Band EQ, Gain)

    public func setVolume(_ newVolume: Float) {
        let clamped = min(max(newVolume, 0), 1)
        stateLock.lock()
        volume = clamped
        engine.mainMixerNode.outputVolume = clamped
        let snap = buildSnapshotLocked()
        stateLock.unlock()
        emit(.snapshot(snap))
    }

    /// With per-track normalization the graph gain is the live preamp. The level
    /// adjustment for each recording is applied to its own decoded samples.
    public func setEqualizer(_ config: EqualizerConfiguration, normalizeTracks: Bool = false) {
        stateLock.lock()
        self.normalizeTracks = normalizeTracks
        equalizer = EqualizerConfiguration(enabled: config.enabled, bands: config.bands, gainDB: config.gainDB)
        applyEqualizerLocked()
        let snap = buildSnapshotLocked()
        stateLock.unlock()
        emit(.snapshot(snap))
    }

    public func setEQBands(_ bands: [Double]) {
        stateLock.lock()
        equalizer.bands = EqualizerConfiguration.normalizedBands(bands)
        applyEqualizerLocked()
        let snap = buildSnapshotLocked()
        stateLock.unlock()
        emit(.snapshot(snap))
    }

    public func setEQEnabled(_ enabled: Bool) {
        stateLock.lock()
        equalizer.enabled = enabled
        applyEqualizerLocked()
        let snap = buildSnapshotLocked()
        stateLock.unlock()
        emit(.snapshot(snap))
    }

    public func setGainDB(_ gainDB: Double) {
        stateLock.lock()
        equalizer.gainDB = min(max(gainDB, -24), 12)
        applyEqualizerLocked()
        let snap = buildSnapshotLocked()
        stateLock.unlock()
        emit(.snapshot(snap))
    }

    // MARK: - Internal Graph & Scheduler

    private func configureGraph() {
        engine.attach(playerNode)
        engine.attach(eqNode)

        for (index, freq) in EqualizerConfiguration.bandFrequencies.enumerated() {
            let band = eqNode.bands[index]
            band.filterType = .parametric
            band.frequency = freq
            band.bandwidth = 1.0
            band.gain = 0
            band.bypass = false
        }
        eqNode.bypass = false
        reconnectGraphLocked()
    }

    private func reconnectGraphLocked() {
        engine.disconnectNodeOutput(playerNode)
        engine.disconnectNodeOutput(eqNode)
        engine.disconnectNodeOutput(engine.mainMixerNode)
        if graphFormat.channelCount > 2 {
            // Apple's AUNBandEQ (AVAudioUnitEQ) is stereo-limited (returns -10874 on >2ch layouts).
            // Route multichannel (>2ch) directly to mainMixerNode so native 5.1/7.1 channels pass intact.
            engine.connect(playerNode, to: engine.mainMixerNode, format: graphFormat)
        } else {
            engine.connect(playerNode, to: eqNode, format: graphFormat)
            engine.connect(eqNode, to: engine.mainMixerNode, format: graphFormat)
        }
        Self.connectMixerOutput(in: engine, format: isOfflineMode ? graphFormat : nil)
        applyEqualizerLocked()
    }

    static func connectMixerOutput(in engine: AVAudioEngine, format: AVAudioFormat?) {
        let mixer = engine.mainMixerNode
        engine.connect(mixer, to: engine.outputNode, format: format)
        // The mixer handles the final conversion to the route's sample rate,
        // independently of any conversion between tracks in GraphPCMReader.
        if #available(macOS 27, iOS 27, *) {
            mixer.withAUAudioUnit { $0.renderQuality = AVAudioQuality.max.rawValue }
        } else {
            mixer.auAudioUnit.renderQuality = AVAudioQuality.max.rawValue
        }
    }

    private func applyEqualizerLocked() {
        if graphFormat.channelCount > 2 {
            let linearGain = pow(10.0, Float(equalizer.gainDB) / 20.0)
            playerNode.volume = min(1, max(0, linearGain / Self.multichannelPCMBoost))
            return
        }
        playerNode.volume = 1.0
        // Keep eqNode.bypass = false so globalGain applies independently of EQ band bypass.
        eqNode.bypass = false
        eqNode.globalGain = Float(equalizer.gainDB)
        for index in 0..<eqNode.bands.count {
            let band = eqNode.bands[index]
            let db = index < equalizer.bands.count ? Float(equalizer.bands[index]) : 0
            band.gain = db
            band.bypass = !equalizer.enabled || db == 0
        }
    }

    private func gainLocked(for trackGain: Double?) -> Double {
        guard normalizeTracks, let trackGain else { return equalizer.gainDB }
        return EqualizerSettings.effectiveGainDB(
            preampGainDB: equalizer.gainDB, useTrackNormalizationGain: true, trackNormalizationGainDB: trackGain
        )
    }

    // Both sides of a gapless join are queued before the UI sees the transition.
    // Scale each PCM buffer using the metadata of the segment that produced it.
    // Prepare each buffer once so rescheduling queued PCM keeps its original gain.
    private func applyDecodedGainLocked(_ buffer: AVAudioPCMBuffer) {
        var factor: Float = buffer.format.channelCount > 2 ? Self.multichannelPCMBoost : 1
        if normalizeTracks, let gain = segments.last?.normalizationGainDB {
            let adjustment = gainLocked(for: gain) - equalizer.gainDB
            factor *= Float(pow(10, adjustment / 20))
        }
        guard factor != 1, let channels = buffer.floatChannelData else { return }
        let count = vDSP_Length(buffer.frameLength)
        let stride = vDSP_Stride(buffer.stride)
        for channel in 0..<Int(buffer.format.channelCount) {
            vDSP_vsmul(channels[channel], stride, &factor, channels[channel], stride, count)
        }
    }

    private func sourceAdjustedForStartPosition(
        _ source: AudioTrackSource,
        startPosition: Double
    ) -> (source: AudioTrackSource, appliedStartOffset: Double) {
        guard startPosition > 0 else { return (source, 0) }
        if case let .httpStream(request, title) = source, let builder = request.seekURLBuilder {
            let seekURL = builder(startPosition)
            return (.httpStream(request.withURL(seekURL), title: title), startPosition)
        }
        return (source, 0)
    }

    private func activateDecoder(
        _ decoder: any AudioTrackDecoder,
        trackID: String,
        source: AudioTrackSource,
        seekBaseSeconds: Double,
        generation gen: UInt64
    ) throws {
        stateLock.lock()
        guard gen == self.generation else {
            stateLock.unlock()
            decoder.cancel()
            return
        }

        // Adopt track's sample rate (and compatible multichannel count when supported by the output route)
        // for fresh live starts so continuous pairs play with zero unnecessary resampling.
        if !isOfflineMode {
            let sourceChannels = Int(decoder.sourceFormat.channelCount)
            let hwChannels = Int(engine.outputNode.outputFormat(forBus: 0).channelCount)
            let requestedTargetChannels: Int? = {
                if case let .httpStream(req, _) = source { return req.targetOutputChannels }
                return nil
            }()
            let allowMulti = sourceChannels > 2
                && hwChannels > 2
                && (routeCapabilities.supportsMultichannel || (requestedTargetChannels ?? 2) > 2)
            let desiredChannels: AVAudioChannelCount = allowMulti
                ? AVAudioChannelCount(min(sourceChannels, min(hwChannels, 8)))
                : 2
            let desiredRate = decoder.sourceFormat.sampleRate > 0 ? decoder.sourceFormat.sampleRate : 44_100
            if graphFormat.sampleRate != desiredRate || graphFormat.channelCount != desiredChannels,
               let newFormat = PCMFormatFactory.makeFloat32Format(sampleRate: desiredRate, channels: desiredChannels) {
                let wasRunning = engine.isRunning
                if wasRunning { engine.stop() }
                graphFormat = newFormat
                reconnectGraphLocked()
            }
        }

        activeReader = GraphPCMReader(decoder)
        pausedPositionSeconds = seekBaseSeconds
        completedTimelineFrames = 0
        playerStartFrame = 0
        let initialReport = decoder.deliveryReport.withUpdatedMetrics(
            outputRoute: outputRoute,
            outputChannels: Int(graphFormat.channelCount)
        )
        segments = [
            TrackSegment(
                trackID: trackID,
                source: source,
                decoder: decoder,
                normalizationGainDB: activeNormalizationGainDB,
                report: initialReport,
                duration: decoder.duration,
                startTimelineFrame: 0,
                seekBaseSeconds: seekBaseSeconds
            )
        ]

        if (shouldBePlaying || isOfflineMode) && !engine.isRunning {
            do {
                try engine.start()
            } catch {
                // If multichannel graph start fails on the active hardware output, fall back cleanly to stereo.
                if !isOfflineMode, graphFormat.channelCount > 2,
                   let stereoFormat = PCMFormatFactory.makeFloat32Format(sampleRate: graphFormat.sampleRate, channels: 2) {
                    engine.stop()
                    graphFormat = stereoFormat
                    reconnectGraphLocked()
                    if !segments.isEmpty {
                        segments[0].report = segments[0].report.withUpdatedMetrics(outputChannels: 2)
                    }
                    do {
                        try engine.start()
                    } catch {
                        stateLock.unlock()
                        throw error
                    }
                } else {
                    stateLock.unlock()
                    throw error
                }
            }
        }
        state = shouldBePlaying ? .loading : .paused
        let snap = buildSnapshotLocked()
        stateLock.unlock()

        emit(.snapshot(snap))
        kickScheduler(generation: gen)
    }

    private func kickScheduler(generation gen: UInt64) {
        decodeQueue.async { [weak self] in
            self?.fillScheduleQueue(generation: gen)
        }
    }

    private var scheduledFramesAheadLocked: AVAudioFramePosition {
        (segments.last?.endTimelineFrame ?? 0) - completedTimelineFrames
    }

    @discardableResult
    private func startPlayerIfReadyLocked() -> Bool {
        guard shouldBePlaying, !playerNode.isPlaying, let head = segments.first else { return false }
        let frames = scheduledFramesAheadLocked
        // Local audio and the last short fragment of a stream can start immediately.
        guard frames > 0 else {
            state = .loading
            return false
        }
        if case .httpStream = head.source, !head.eofReached, head.readFailure == nil,
           Double(frames) < graphFormat.sampleRate * streamPrerollSeconds {
            state = .loading
            return false
        }
        playerNode.play()
        state = .playing
        return true
    }

    private func fillScheduleQueue(generation gen: UInt64) {
        while true {
            stateLock.lock()
            guard gen == self.generation, state != .failed, state != .ended,
                  Double(scheduledFramesAheadLocked) < graphFormat.sampleRate * scheduleAheadSeconds,
                  segments.last?.eofReached != true, segments.last?.readFailure == nil else {
                stateLock.unlock()
                return
            }
            guard let reader = activeReader else {
                stateLock.unlock()
                return
            }
            let targetGraphFormat = graphFormat
            stateLock.unlock()

            let read = Result { () -> (AVAudioPCMBuffer, PlaybackDeliveryReport)? in
                guard let buffer = try reader.read(frameCapacity: chunkFrameCapacity, targetFormat: targetGraphFormat)
                else { return nil }
                return (buffer, reader.decoder.deliveryReport)
            }

            stateLock.lock()
            guard gen == generation, state != .failed, let tail = segments.last else {
                stateLock.unlock()
                return
            }
            let tailIndex = segments.count - 1
            switch read {
            case let .success(.some((scheduleBuffer, updatedReport))):
                let frameCount = AVAudioFramePosition(scheduleBuffer.frameLength)
                segments[tailIndex].framesScheduledInGraph += frameCount
                segments[tailIndex].report = updatedReport.withUpdatedMetrics(
                    outputRoute: outputRoute,
                    outputChannels: Int(graphFormat.channelCount)
                )
                applyDecodedGainLocked(scheduleBuffer)
                let item = ScheduledPCM(startFrame: tail.endTimelineFrame, buffer: scheduleBuffer)
                pendingPCM.append(item)
                schedulePCMLocked(item, generation: gen)
                openNextIfReadyLocked()
            case .success(nil):
                segments[tailIndex].eofReached = true
                openNextIfReadyLocked()
            case let .failure(error):
                if segments.count > 1, tail.framesScheduledInGraph == 0 {
                    // Let the current song finish. The queue will retry its successor normally.
                    segments.removeLast()
                    activeReader?.decoder.cancel()
                    activeReader = nil
                } else {
                    // Reading ahead must not cut off seconds of already scheduled music.
                    segments[tailIndex].readFailure = error
                }
            }

            let started = startPlayerIfReadyLocked() ? buildSnapshotLocked() : nil
            let reachedEnd = segments.last?.eofReached == true || segments.last?.readFailure != nil
            stateLock.unlock()
            if let started {
                startPositionTimer()
                emit(.snapshot(started))
            }
            if reachedEnd {
                checkCompletionOrTransition(generation: gen)
                return
            }
        }
    }

    /// Open ahead of the PCM scheduling window, but switch readers only at actual EOF.
    private func openNextIfReadyLocked() {
        guard openingNext == nil, let next = queuedNext, let tail = segments.last,
              state != .ended, state != .failed, tail.readFailure == nil else { return }
        if let decoder = preopenedNextDecoder {
            guard tail.eofReached, preopenedNextTrackID == next.trackID else { return }
            preopenedNextDecoder = nil
            preopenedNextTrackID = nil
            queuedNext = nil
            appendNextLocked(next, decoder: decoder)
            return
        }
        if !tail.eofReached {
            let decoded = tail.seekBaseSeconds + Double(tail.framesScheduledInGraph) / graphFormat.sampleRate
            guard tail.duration > 0, tail.duration - decoded <= nextTrackOpenLeadSeconds else { return }
        }
        let gen = generation
        let route = outputRoute
        openingNext = Task.detached(priority: .userInitiated) { [weak self, transport, recoveryPolicy] in
            let decoder = try? await AudioDecoderFactory.open(
                source: next.source, transport: transport, outputRoute: route, recoveryPolicy: recoveryPolicy
            )
            guard let self else {
                decoder?.cancel()
                return
            }
            let accepted = self.stateLock.withLock {
                guard !Task.isCancelled, self.generation == gen, self.queuedNext?.trackID == next.trackID else {
                    return false
                }
                self.openingNext = nil
                // If opening failed, let the queue retry on normal playback advancement.
                guard let decoder, self.state != .ended, self.state != .failed else {
                    self.queuedNext = nil
                    return false
                }
                self.preopenedNextTrackID = next.trackID
                self.preopenedNextDecoder = decoder
                self.openNextIfReadyLocked()
                return true
            }
            if accepted { self.kickScheduler(generation: gen) }
            else { decoder?.cancel() }
        }
    }

    private func appendNextLocked(_ next: QueuedNextTrack, decoder: any AudioTrackDecoder) {
        let start = segments.last?.endTimelineFrame ?? 0
        activeReader = GraphPCMReader(decoder)
        segments.append(TrackSegment(
            trackID: next.trackID, source: next.source, decoder: decoder,
            normalizationGainDB: next.normalizationGainDB,
            report: decoder.deliveryReport.withUpdatedMetrics(outputRoute: outputRoute),
            duration: decoder.duration, startTimelineFrame: start, seekBaseSeconds: 0
        ))
    }

    private func scheduleOfflineBuffersIfNeeded(targetFramesAhead: AVAudioFramePosition) throws {
        while true {
            stateLock.lock()
            let totalScheduled = segments.last?.endTimelineFrame ?? 0
            let framesAhead = totalScheduled - completedTimelineFrames
            let reader = activeReader
            let reachedEOF = segments.last?.eofReached == true
            let targetGraphFormat = graphFormat
            stateLock.unlock()

            if framesAhead >= targetFramesAhead { return }
            if !reachedEOF, let reader,
               let converted = try reader.read(frameCapacity: chunkFrameCapacity, targetFormat: targetGraphFormat) {
                let frameCount = AVAudioFramePosition(converted.frameLength)
                let updatedReport = reader.decoder.deliveryReport

                stateLock.lock()
                let item = ScheduledPCM(startFrame: segments.last?.endTimelineFrame ?? 0, buffer: converted)
                if !segments.isEmpty {
                    let tailIndex = segments.count - 1
                    pendingPCM.append(item)
                    segments[tailIndex].framesScheduledInGraph += frameCount
                    segments[tailIndex].report = updatedReport.withUpdatedMetrics(
                        outputRoute: outputRoute,
                        outputChannels: Int(graphFormat.channelCount)
                    )
                }
                applyDecodedGainLocked(converted)
                schedulePCMLocked(item, generation: generation)
                stateLock.unlock()
            } else {
                stateLock.lock()
                if !segments.isEmpty {
                    segments[segments.count - 1].eofReached = true
                }
                let nextToChain = queuedNext
                let preopenedID = preopenedNextTrackID
                let preopened = preopenedNextDecoder
                preopenedNextTrackID = nil
                preopenedNextDecoder = nil
                let route = outputRoute
                let gen = generation
                stateLock.unlock()

                guard let nextToChain else {
                    stateLock.lock()
                    activeReader = nil
                    stateLock.unlock()
                    return
                }
                let successor: any AudioTrackDecoder
                if preopenedID == nextToChain.trackID, let preopened {
                    successor = preopened
                } else if let reopened = openOfflineSuccessor(source: nextToChain.source, route: route, generation: gen) {
                    successor = reopened
                } else {
                    throw AudioPlaybackError.streamOpenFailed(-1, "Opening the next track for offline rendering")
                }

                stateLock.lock()
                guard generation == gen, queuedNext?.trackID == nextToChain.trackID else {
                    stateLock.unlock()
                    successor.cancel()
                    return
                }
                queuedNext = nil
                appendNextLocked(nextToChain, decoder: successor)
                stateLock.unlock()
            }
        }
    }

    private func openOfflineSuccessor(
        source: AudioTrackSource,
        route: String,
        generation gen: UInt64
    ) -> (any AudioTrackDecoder)? {
        final class Box: @unchecked Sendable {
            var decoder: (any AudioTrackDecoder)?
        }
        let box = Box()
        let sem = DispatchSemaphore(value: 0)
        let transport = self.transport
        let policy = self.recoveryPolicy
        let task = Task.detached(priority: .userInitiated) { [weak self] in
            defer { sem.signal() }
            box.decoder = try? await AudioDecoderFactory.open(
                source: source,
                transport: transport,
                outputRoute: route,
                recoveryPolicy: policy,
                startPositionSeconds: 0,
                onRecoveryEvent: { [weak self] event in
                    self?.handleRecoveryEvent(event, generation: gen)
                }
            )
        }
        guard sem.wait(timeout: .now() + max(20, policy.streamOpenTimeoutSeconds + 5)) == .success else {
            task.cancel()
            return nil
        }
        return box.decoder
    }

    private func advanceCompletedFrames(by frames: AVAudioFramePosition = 0, through endFrame: AVAudioFramePosition? = nil,
                                        expectedGeneration: UInt64? = nil, expectedOutput: UInt64? = nil) {
        var eventsToEmit: [AudioEngineEvent] = []

        stateLock.lock()
        guard expectedOutput == nil || expectedOutput == outputEpoch,
              state != .ended, state != .failed, expectedGeneration == nil || expectedGeneration == generation else {
            stateLock.unlock()
            return
        }
        // Stopping the graph can flush completion callbacks for unplayed buffers
        // before AVAudioEngineConfigurationChange arrives.
        guard isOfflineMode || engine.isRunning else {
            stateLock.unlock()
            return
        }
        // An ordinary pause can also delay or suppress a completion. Absolute
        // live buffer positions catch up when the next buffer finishes.
        completedTimelineFrames = max(completedTimelineFrames + frames, endFrame ?? 0)
        if let firstPending = pendingPCM.firstIndex(where: { $0.endFrame > completedTimelineFrames }) {
            if firstPending > 0 { pendingPCM.removeFirst(firstPending) }
        } else {
            pendingPCM.removeAll(keepingCapacity: true)
        }

        while let head = segments.first, head.eofReached && completedTimelineFrames >= head.endTimelineFrame {
            if segments.count > 1 {
                let finished = segments.removeFirst()
                let next = segments[0]
                activeTrackID = next.trackID
                activeSource = next.source
                activeNormalizationGainDB = next.normalizationGainDB
                pausedPositionSeconds = next.seekBaseSeconds
                eventsToEmit.append(
                    .trackTransitioned(
                        fromTrackID: finished.trackID,
                        toTrackID: next.trackID,
                        report: next.report.withUpdatedMetrics(outputRoute: outputRoute)
                    )
                )
                eventsToEmit.append(.snapshot(buildSnapshotLocked()))
            } else {
                // Final track finished playing all scheduled frames.
                let finished = segments[0]
                shouldBePlaying = false
                state = .ended
                cancelNextOpenLocked()
                pausedPositionSeconds = finished.playbackDuration(sampleRate: graphFormat.sampleRate)
                if playerNode.isPlaying {
                    playerNode.stop()
                }
                pauseOutputLocked()
                eventsToEmit.append(.trackFinished(trackID: finished.trackID))
                eventsToEmit.append(.snapshot(buildSnapshotLocked()))
                break
            }
        }
        if let head = segments.first, let error = head.readFailure, scheduledFramesAheadLocked == 0 {
            pausedPositionSeconds = head.seekBaseSeconds + Double(head.framesScheduledInGraph) / graphFormat.sampleRate
            let gen = generation
            stateLock.unlock()
            for event in eventsToEmit { emit(event) }
            handleFailure(trackID: head.trackID, generation: gen, error: error)
            return
        }
        // A drained player node otherwise keeps counting silence as song time.
        // Re-anchor only after the last scheduled frame has actually played.
        if !isOfflineMode, state != .ended, scheduledFramesAheadLocked == 0,
           let head = segments.first, !head.eofReached {
            playerNode.stop()
            playerStartFrame = completedTimelineFrames
            pausedPositionSeconds = head.seekBaseSeconds
                + Double(completedTimelineFrames - head.startTimelineFrame) / graphFormat.sampleRate
            state = shouldBePlaying ? .loading : .paused
            eventsToEmit.append(.snapshot(buildSnapshotLocked()))
        }
        let ended = state == .ended
        stateLock.unlock()

        if ended {
            stopPositionTimer()
        }
        for event in eventsToEmit {
            emit(event)
        }
    }

    private func checkCompletionOrTransition(generation gen: UInt64) {
        completionQueue.async { [weak self] in
            self?.advanceCompletedFrames(by: 0, expectedGeneration: gen)
        }
    }

    private func renderedFrameLocked() -> AVAudioFramePosition {
        if !isOfflineMode, playerNode.isPlaying,
           let nodeTime = playerNode.lastRenderTime,
           nodeTime.isSampleTimeValid,
           let playerTime = playerNode.playerTime(forNodeTime: nodeTime) {
            return playerStartFrame + max(0, playerTime.sampleTime)
        }
        return completedTimelineFrames
    }

    private func currentPositionLocked() -> Double {
        guard let active = segments.first, isOfflineMode || state == .playing else {
            return pausedPositionSeconds
        }
        // A hardware change stops the render clock before its notification.
        // renderedFrameLocked falls back to completed buffers on the same timeline.
        let frame = min(renderedFrameLocked(), active.endTimelineFrame)
        let framesInSegment = max(0, frame - active.startTimelineFrame)
        return active.seekBaseSeconds + Double(framesInSegment) / graphFormat.sampleRate
    }

    private func buildSnapshotLocked() -> PlaybackEngineSnapshot {
        let active = segments.first
        var effective = equalizer
        effective.gainDB = gainLocked(for: activeNormalizationGainDB)
        var snapshot = PlaybackEngineSnapshot(
            state: state,
            trackID: activeTrackID,
            position: currentPositionLocked(),
            duration: active?.playbackDuration(sampleRate: graphFormat.sampleRate) ?? 0,
            equalizer: effective,
            volume: volume,
            deliveryReport: active?.report.withUpdatedMetrics(
                outputRoute: outputRoute,
                outputChannels: Int(graphFormat.channelCount)
            ),
            errorMessage: lastErrorMessage,
            recoveryState: recoveryState,
            failure: lastFailure
        )
        snapshot.playbackGeneration = generation
        return snapshot
    }

    private func handleRecoveryEvent(_ event: StreamRecoveryState, generation gen: UInt64) {
        let snap: PlaybackEngineSnapshot? = stateLock.withLock {
            guard gen == self.generation else { return nil }
            let effectiveEvent: StreamRecoveryState
            if case let .recovering(attempt, maxAttempts, resumePosition) = event,
               resumePosition == 0,
               pausedPositionSeconds > 0,
               segments.isEmpty {
                effectiveEvent = .recovering(attempt: attempt, maxAttempts: maxAttempts, resumePosition: pausedPositionSeconds)
            } else {
                effectiveEvent = event
            }
            self.recoveryState = effectiveEvent
            if case let .recovered(attempts) = effectiveEvent, !segments.isEmpty {
                let tailIndex = segments.count - 1
                segments[tailIndex].report = segments[tailIndex].report.withUpdatedMetrics(
                    outputRoute: outputRoute,
                    outputChannels: Int(graphFormat.channelCount),
                    recoveryAttempts: attempts
                )
            }
            return buildSnapshotLocked()
        }
        if let snap {
            emit(.snapshot(snap))
        }
    }

    private func cancelNextOpenLocked() {
        openingNext?.cancel()
        openingNext = nil
        preopenedNextDecoder?.cancel()
        preopenedNextDecoder = nil
        preopenedNextTrackID = nil
    }

    private func cancelDecodersLocked() {
        cancelNextOpenLocked()
        activeReader?.decoder.cancel()
        activeReader = nil
    }

    private func handleFailure(trackID: String?, generation gen: UInt64, error: Error) {
        let snapAndMessage: (PlaybackEngineSnapshot, String)? = stateLock.withLock {
            guard gen == self.generation else { return nil }
            let resumePos = max(pausedPositionSeconds, currentPositionLocked())
            pausedPositionSeconds = resumePos
            shouldBePlaying = false
            cancelDecodersLocked()
            playerNode.stop()
            pauseOutputLocked()
            state = .failed
            recoveryState = nil
            let mapped = PlaybackErrorMapper.map(error: error, resumePosition: resumePos)
            lastFailure = mapped
            lastErrorMessage = mapped.message
            return (buildSnapshotLocked(), mapped.message)
        }

        guard let (snap, message) = snapAndMessage else { return }
        stopPositionTimer()
        emit(.playbackFailed(trackID: trackID, message: message))
        emit(.snapshot(snap))
    }

    private func emit(_ event: AudioEngineEvent) {
        stateLock.lock()
        let continuations = Array(eventContinuations.values)
        stateLock.unlock()
        for continuation in continuations {
            continuation.yield(event)
        }
    }

    private func startPositionTimer() {
        guard !isOfflineMode else { return }
        stopPositionTimer()
        let timer = DispatchSource.makeTimerSource(queue: DispatchQueue.global(qos: .utility))
        timer.schedule(deadline: .now() + .milliseconds(200), repeating: .milliseconds(200))
        timer.setEventHandler { [weak self] in
            guard let self else { return }
            self.stateLock.lock()
            let playing = self.state == .playing
            let snap = self.buildSnapshotLocked()
            self.stateLock.unlock()
            if playing {
                self.emit(.snapshot(snap))
            }
        }
        stateLock.lock()
        positionTimer = timer
        stateLock.unlock()
        timer.resume()
    }

    private func stopPositionTimer() {
        stateLock.lock()
        let timer = positionTimer
        positionTimer = nil
        stateLock.unlock()
        timer?.cancel()
    }

    private func observeConfigurationChanges() {
        configObserver = NotificationCenter.default.addObserver(
            forName: .AVAudioEngineConfigurationChange,
            object: engine,
            queue: nil
        ) { [weak self] _ in
            self?.handleConfigurationChange()
        }
    }

    private func handleConfigurationChange() {
        stateLock.lock()
        guard !isOfflineMode, let head = segments.first, state != .ended, state != .failed else {
            stateLock.unlock()
            return
        }
        // Keep decoder reads in flight. A flushed output graph only invalidates
        // buffer callbacks, including when the decoder has already reached EOF.
        let gen = generation
        let position = currentPositionLocked()
        let offset = AVAudioFramePosition((max(0, position - head.seekBaseSeconds) * graphFormat.sampleRate).rounded())
        let playhead = min(head.endTimelineFrame, max(completedTimelineFrames, head.startTimelineFrame + offset))
        outputEpoch &+= 1
        playerNode.stop()
        if !engine.isRunning { reconnectGraphLocked() }
        pendingPCM.removeAll { $0.endFrame <= playhead }
        completedTimelineFrames = playhead
        playerStartFrame = playhead
        pausedPositionSeconds = position
        reschedulePCMLocked(from: playhead)
        if shouldBePlaying {
            do {
                if !engine.isRunning { try engine.start() }
                startPlayerIfReadyLocked()
            } catch {
                stateLock.unlock()
                handleFailure(trackID: head.trackID, generation: gen, error: error)
                return
            }
        }
        let snapshot = buildSnapshotLocked()
        stateLock.unlock()
        emit(.snapshot(snapshot))
        checkCompletionOrTransition(generation: gen)
        kickScheduler(generation: gen)
    }
}
