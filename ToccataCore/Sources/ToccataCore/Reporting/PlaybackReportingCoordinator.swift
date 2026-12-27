import Foundation

/// Serial, session-scoped, bounded playback reporting state machine for Jellyfin.
///
/// Design invariants:
/// - **Single session per occurrence**: Backgrounding, pauses, audio interruptions, Bluetooth/AirPlay
///   route changes, and verified server-address or quality rebinds reuse the same `PlaySessionId`
///   and report via `POST /Sessions/Playing/Progress` rather than sending a duplicate `POST /Sessions/Playing`.
/// - **Strict FIFO ordering**: All outgoing Jellyfin requests drain sequentially through a single
///   loop so `Start` always precedes `Progress`, and `Stopped` for an outgoing occurrence always
///   precedes `Start` for the next occurrence (including Repeat One and duplicate queue entries).
/// - **50% listened threshold**: Jellyfin counts music when it receives Playing. Hold all
///   reports locally until listened time reaches the threshold, excluding seeks and pauses.
/// - **Paused restoration safety**: Restoring a paused queue or seeking while paused before playback
///   begins sends zero reporting requests.
/// - **Session isolation & bounded memory**: Account switches and sign-out advance a monotonic epoch,
///   drop stale pending work, and cap queued reports to `configuration.maxQueuedReports`.
public actor PlaybackReportingCoordinator {
    private struct ActiveOccurrence {
        let id: UUID
        let queueEntryID: UUID
        let itemID: String
        let mediaSourceID: String?
        let playSessionID: String
        var durationSeconds: Double
        var playMethod: JellyfinPlayMethod
        var canSeek: Bool
        var controls: PlaybackReportingControls

        var isPaused: Bool
        var isRebinding: Bool
        var positionSeconds: Double
        var listenedSeconds: Double
        // Keep the high-water mark across pauses and buffering. Only an explicit seek resets it.
        var lastPlayingPosition: Double
        var lastPlayingWallTime: Date?
        var lastProgressSentAt: Date?
        var reconnectWhileStarting = false

        var start: StartState = .waiting
        var hasReachedPlayedThreshold = false
        var isReporting: Bool { start == .queued || start == .delivered }
    }

    private enum StartState {
        case waiting, queued, delivered, offline, rejected
    }

    private enum ReportPayload: Sendable {
        case start(JellyfinPlaybackStartPayload)
        case progress(JellyfinPlaybackProgressPayload)
        case stop(JellyfinPlaybackStopPayload)

        var isCoalescableTimeUpdate: Bool {
            if case let .progress(payload) = self {
                return payload.eventName == .timeUpdate
            }
            return false
        }

        var isProgress: Bool {
            if case .progress = self {
                return true
            }
            return false
        }
    }

    private struct QueuedReport: Sendable {
        let occurrenceID: UUID
        let sessionEpoch: UInt64
        let pinnedSession: JellyfinSession?
        let payload: ReportPayload
    }

    private let service: any JellyfinPlaybackReportingService
    private let configuration: PlaybackReportingConfiguration
    private let clock: @Sendable () -> Date
    private let playSessionIDGenerator: @Sendable () -> String

    private var currentSession: JellyfinSession?
    private var currentScope: AccountScope?
    private var sessionEpoch: UInt64 = 0
    private var activeOccurrence: ActiveOccurrence?

    private var pendingQueue: [QueuedReport] = []
    // A single FIFO drain means only the latest accepted start may receive progress or a stop.
    private var deliveredOccurrenceID: UUID?
    private var inFlightStartOccurrenceID: UUID?
    private var droppedProgressCount: Int = 0
    private var lastError: PlaybackReportingError?

    private var pendingVolume: (id: UUID, payload: JellyfinPlaybackProgressPayload)?
    private var volumeTask: Task<Void, Never>?
    private var drainTask: Task<Void, Never>?
    private var flushWaiters: [CheckedContinuation<Void, Never>] = []

    public init(
        service: any JellyfinPlaybackReportingService,
        configuration: PlaybackReportingConfiguration = .default,
        clock: @escaping @Sendable () -> Date = { Date() },
        playSessionIDGenerator: @escaping @Sendable () -> String = { UUID().uuidString }
    ) {
        self.service = service
        self.configuration = configuration
        self.clock = clock
        self.playSessionIDGenerator = playSessionIDGenerator
    }

    public init(
        client: JellyfinClient,
        configuration: PlaybackReportingConfiguration = .default,
        clock: @escaping @Sendable () -> Date = { Date() },
        playSessionIDGenerator: @escaping @Sendable () -> String = { UUID().uuidString }
    ) {
        self.init(
            service: client,
            configuration: configuration,
            clock: clock,
            playSessionIDGenerator: playSessionIDGenerator
        )
    }

    // MARK: - Inspection

    public func status() -> PlaybackReportingStatus {
        guard let active = activeOccurrence else {
            return PlaybackReportingStatus(
                activeQueueEntryID: nil,
                activeItemID: nil,
                playSessionID: nil,
                isPaused: false,
                positionSeconds: 0,
                durationSeconds: 0,
                listenedSeconds: 0,
                hasDeliveredStart: false,
                hasReachedPlayedThreshold: false,
                hasMarkedPlayed: false,
                pendingReportCount: pendingQueue.count,
                droppedProgressCount: droppedProgressCount,
                lastError: lastError
            )
        }
        return PlaybackReportingStatus(
            activeQueueEntryID: active.queueEntryID,
            activeItemID: active.itemID,
            playSessionID: active.playSessionID,
            isPaused: active.isPaused,
            positionSeconds: active.positionSeconds,
            durationSeconds: active.durationSeconds,
            listenedSeconds: active.listenedSeconds,
            hasDeliveredStart: active.start == .delivered,
            hasReachedPlayedThreshold: active.hasReachedPlayedThreshold,
            hasMarkedPlayed: active.start == .delivered,
            pendingReportCount: pendingQueue.count,
            droppedProgressCount: droppedProgressCount,
            lastError: lastError
        )
    }

    /// Waits until all currently queued reporting calls finish draining in FIFO order.
    public func flush() async {
        sendPendingVolume()
        guard drainTask != nil || !pendingQueue.isEmpty else { return }
        ensureDrainRunning()
        await withCheckedContinuation { continuation in
            if drainTask == nil && pendingQueue.isEmpty {
                continuation.resume()
            } else {
                flushWaiters.append(continuation)
            }
        }
    }

    // MARK: - Session Scope Management

    /// Binds or updates the active Jellyfin session.
    ///
    /// Switching to a verified alternate address for the same `(serverID, userID)` preserves the
    /// active playback reporting session and `PlaySessionId`. Switching accounts or clearing the
    /// session invalidates the epoch and drops stale pending work.
    public func updateSession(_ session: JellyfinSession?) {
        guard let session else {
            invalidateSessionState()
            return
        }

        let scope = AccountScope(session: session)
        if currentScope == scope {
            currentSession = session
            return
        }

        endSession(outgoingSession: currentSession)
        currentSession = session
        currentScope = scope
    }

    /// Performs a best-effort stop report for any active occurrence using the outgoing session,
    /// invalidates the session epoch so no further events can fire, and awaits delivery.
    public func handleSignOut(outgoingSession: JellyfinSession? = nil) async {
        endSession(outgoingSession: outgoingSession ?? currentSession)
        await flush()
    }

    private func endSession(outgoingSession sessionToUse: JellyfinSession?) {
        discardPendingVolume()
        if let session = sessionToUse, AccountScope(session: session) == currentScope {
            // A skip may already have queued the only stop for a start on the wire.
            pendingQueue = pendingQueue.compactMap { report in
                if report.pinnedSession != nil { return report }
                guard report.sessionEpoch == sessionEpoch,
                      startWasAttempted(report.occurrenceID),
                      case .stop = report.payload else { return nil }
                return QueuedReport(
                    occurrenceID: report.occurrenceID,
                    sessionEpoch: report.sessionEpoch,
                    pinnedSession: session,
                    payload: report.payload
                )
            }
            if let active = activeOccurrence, startWasAttempted(active.id) {
                enqueue(occurrenceID: active.id, pinnedSession: session, payload: .stop(makeStopPayload(active)))
            }
        } else {
            pendingQueue.removeAll { $0.pinnedSession == nil }
        }

        activeOccurrence = nil
        currentSession = nil
        currentScope = nil
        sessionEpoch &+= 1
        lastError = nil
    }

    // MARK: - Playback Lifecycle Events

    /// Processes an engine snapshot for a Jellyfin track occurrence.
    public func handleSnapshot(
        item: PlaybackReportingItem,
        state: PlaybackEngineSnapshot.State,
        position: Double,
        duration: Double = 0,
        controls: PlaybackReportingControls = .default,
        observedAt: Date? = nil
    ) {
        guard currentSession != nil else { return }

        let now = observedAt ?? clock()
        let resolvedDuration = resolveDuration(preferred: duration, fallback: item.durationSeconds)
        let clampedPosition = clampPosition(position, duration: resolvedDuration)

        if var active = activeOccurrence {
            if active.queueEntryID != item.queueEntryID || active.itemID != item.itemID {
                closeActiveOccurrence(reason: .skipped, finalPosition: nil, now: now)
                if state == .playing {
                    startNewOccurrence(
                        item: item,
                        position: clampedPosition,
                        duration: resolvedDuration,
                        controls: controls,
                        now: now
                    )
                }
                return
            }

            active.durationSeconds = resolveDuration(
                preferred: duration,
                fallback: active.durationSeconds > 0 ? active.durationSeconds : item.durationSeconds
            )
            let clampedPosition = clampPosition(position, duration: active.durationSeconds)
            active.playMethod = item.playMethod
            active.canSeek = item.canSeek
            active.controls = controls

            switch state {
            case .playing:
                let wasPaused = active.isPaused
                let wasRebinding = active.isRebinding
                if wasPaused || wasRebinding {
                    active.isPaused = false
                    active.isRebinding = false
                    // The first player timestamp on resume can lag the paused timestamp by
                    // one render buffer. Manual seeks already update positionSeconds.
                    active.lastPlayingPosition = max(active.lastPlayingPosition, clampedPosition)
                    active.positionSeconds = clampedPosition
                    active.lastPlayingWallTime = now
                    active.lastProgressSentAt = now

                    if active.isReporting {
                        let event: JellyfinProgressEventName = wasPaused ? .unpause : .timeUpdate
                        enqueue(occurrenceID: active.id, payload: .progress(makeProgressPayload(active, eventName: event)))
                    } else if active.start == .offline {
                        reportStart(&active, now: now)
                    }
                } else {
                    accumulateBoundedSlice(&active, targetPosition: clampedPosition, now: now)
                    active.positionSeconds = clampedPosition
                    active.lastPlayingPosition = max(active.lastPlayingPosition, clampedPosition)
                    active.lastPlayingWallTime = now
                    evaluatePlayedThreshold(&active, now: now)

                    if let last = active.lastProgressSentAt,
                       now.timeIntervalSince(last) >= configuration.progressIntervalSeconds {
                        if active.start == .offline {
                            reportStart(&active, now: now)
                        } else if active.isReporting {
                            active.lastProgressSentAt = now
                            enqueue(occurrenceID: active.id, payload: .progress(makeProgressPayload(active, eventName: .timeUpdate)))
                        }
                    }
                }
                activeOccurrence = active

            case .paused:
                pause(&active, position: clampedPosition, now: now)

            case .loading:
                // Stream recovery, buffering, or rebinding on the same occurrence:
                // preserve PlaySessionId and pause listened-time accumulation until audio resumes.
                active.lastPlayingWallTime = nil
                activeOccurrence = active

            case .ended:
                activeOccurrence = active
                closeActiveOccurrence(
                    reason: .finished,
                    finalPosition: active.durationSeconds > 0 ? active.durationSeconds : clampedPosition,
                    now: now
                )

            case .failed:
                activeOccurrence = active
                closeActiveOccurrence(reason: .failed, finalPosition: clampedPosition, now: now)

            case .idle:
                if active.isRebinding {
                    active.lastPlayingWallTime = nil
                    activeOccurrence = active
                } else {
                    activeOccurrence = active
                    // Idle snapshots may reset the engine position to zero.
                    closeActiveOccurrence(reason: .stopped, finalPosition: nil, now: now)
                }
            }
            return
        }

        // No active occurrence yet: only begin reporting when real playback enters `.playing`.
        // Paused restoration (`.idle`/`.paused`) and `.loading`/`.failed` emit zero requests.
        guard state == .playing else { return }
        startNewOccurrence(
            item: item,
            position: clampedPosition,
            duration: resolvedDuration,
            controls: controls,
            now: now
        )
    }

    /// Rebinding can stop the engine before a pause snapshot exists.
    public func handlePauseWhileLoading(queueEntryID: UUID, position: Double, observedAt: Date? = nil) {
        guard var active = activeOccurrence, active.queueEntryID == queueEntryID else { return }
        let position = clampPosition(position, duration: active.durationSeconds)
        pause(&active, position: position, now: observedAt ?? clock())
    }

    private func pause(_ active: inout ActiveOccurrence, position: Double, now: Date) {
        active.positionSeconds = position
        defer { activeOccurrence = active }
        guard !active.isPaused else { return }
        active.isPaused = true
        if !active.isRebinding {
            accumulateBoundedSlice(&active, targetPosition: position, now: now)
            evaluatePlayedThreshold(&active, now: now)
        }
        active.isRebinding = false
        active.lastPlayingPosition = max(active.lastPlayingPosition, position)
        active.lastPlayingWallTime = nil
        active.lastProgressSentAt = now
        if active.isReporting {
            enqueue(occurrenceID: active.id, payload: .progress(makeProgressPayload(active, eventName: .pause)))
        }
    }

    /// Records a manual seek on the active occurrence without crediting jumped time as listened time.
    public func handleManualSeek(
        to position: Double,
        queueEntryID: UUID,
        controls: PlaybackReportingControls? = nil,
        observedAt: Date? = nil
    ) {
        guard currentSession != nil,
              var active = activeOccurrence,
              active.queueEntryID == queueEntryID else {
            return
        }

        let now = observedAt ?? clock()
        let clampedPosition = clampPosition(position, duration: active.durationSeconds)
        active.positionSeconds = clampedPosition
        active.lastPlayingPosition = clampedPosition
        if active.lastPlayingWallTime != nil {
            active.lastPlayingWallTime = now
        }
        if let controls {
            active.controls = controls
        }
        active.lastProgressSentAt = now
        activeOccurrence = active

        if active.isReporting {
            enqueue(occurrenceID: active.id, payload: .progress(makeProgressPayload(active, eventName: .timeUpdate)))
        }
    }

    /// Reports changes to repeat mode, shuffle order, or volume for the active occurrence.
    public func handlePlaybackControlsChanged(_ controls: PlaybackReportingControls) {
        guard currentSession != nil, var active = activeOccurrence else { return }
        let old = active.controls
        guard old != controls else { return }

        let eventName: JellyfinProgressEventName
        if old.repeatMode != controls.repeatMode {
            eventName = .repeatModeChange
        } else if old.playbackOrder != controls.playbackOrder {
            eventName = .shuffleChange
        } else {
            eventName = .volumeChange
        }

        let now = clock()
        active.controls = controls
        active.lastProgressSentAt = now
        activeOccurrence = active

        if active.isReporting {
            let payload = makeProgressPayload(active, eventName: eventName)
            if eventName == .volumeChange {
                pendingVolume = (active.id, payload)
                // Bound drag reports even when the network is faster than the slider.
                if volumeTask == nil {
                    volumeTask = Task { [weak self] in
                        try? await Task.sleep(for: .milliseconds(250))
                        guard !Task.isCancelled else { return }
                        await self?.sendPendingVolume()
                    }
                }
            } else {
                enqueue(occurrenceID: active.id, payload: .progress(payload))
            }
        }
    }

    /// Marks the active occurrence as rebinding its audio stream (e.g., verified alternate server
    /// address switch, streaming quality change, or `mediaServicesWereReset`) so the existing
    /// `PlaySessionId` and listened time remain intact across stream reload.
    public func handleRebind(queueEntryID: UUID, playMethod: JellyfinPlayMethod? = nil) {
        guard var active = activeOccurrence, active.queueEntryID == queueEntryID else { return }
        active.isRebinding = true
        active.lastPlayingWallTime = nil
        if let playMethod {
            active.playMethod = playMethod
        }
        activeOccurrence = active
    }

    /// Handles a gapless track transition (`AudioEngineEvent.trackTransitioned`), including Repeat One
    /// where `fromQueueEntryID == toItem?.queueEntryID`.
    ///
    /// Guarantees `Stopped` for the outgoing occurrence is queued strictly before `Start` for the
    /// incoming occurrence, with a fresh `PlaySessionId` and reset listened time.
    public func handleTrackTransition(
        fromQueueEntryID: UUID,
        toItem: PlaybackReportingItem?,
        controls: PlaybackReportingControls = .default,
        observedAt: Date? = nil
    ) {
        let now = observedAt ?? clock()
        if let active = activeOccurrence, active.queueEntryID == fromQueueEntryID {
            let finalPosition = active.durationSeconds > 0 ? active.durationSeconds : active.positionSeconds
            closeActiveOccurrence(reason: .finished, finalPosition: finalPosition, now: now)
        }

        guard currentSession != nil, let toItem else { return }
        startNewOccurrence(
            item: toItem,
            position: 0,
            duration: toItem.durationSeconds,
            controls: controls,
            now: now
        )
    }

    /// Handles natural track completion (`AudioEngineEvent.trackFinished`).
    public func handleTrackFinished(queueEntryID: UUID, finalDuration: Double? = nil, observedAt: Date? = nil) {
        let now = observedAt ?? clock()
        guard var active = activeOccurrence, active.queueEntryID == queueEntryID else { return }
        if let finalDuration, finalDuration.isFinite, finalDuration > 0 {
            active.durationSeconds = finalDuration
        }
        let finalPosition = active.durationSeconds > 0 ? active.durationSeconds : active.positionSeconds
        activeOccurrence = active
        closeActiveOccurrence(reason: .finished, finalPosition: finalPosition, now: now)
    }

    /// Handles fatal playback failure (`AudioEngineEvent.playbackFailed` or stream preparation failure).
    ///
    /// If playback never started (`activeOccurrence == nil`), sends zero requests.
    /// Closes a previously reported occurrence with `Failed = true`.
    public func handlePlaybackFailed(queueEntryID: UUID, position: Double? = nil) {
        let now = clock()
        guard let active = activeOccurrence, active.queueEntryID == queueEntryID else { return }
        let finalPos = position.map { clampPosition($0, duration: active.durationSeconds) } ?? active.positionSeconds
        closeActiveOccurrence(reason: .failed, finalPosition: finalPos, now: now)
    }

    /// Explicitly stops the active reporting occurrence (e.g., track skip, queue stop, or switch to a local file).
    /// Calling `handleStop` when no occurrence is active is a no-op.
    public func handleStop(reason: PlaybackStopReason = .stopped, position: Double? = nil, observedAt: Date? = nil) {
        let now = observedAt ?? clock()
        guard let active = activeOccurrence else { return }
        let finalPos = position.map { clampPosition($0, duration: active.durationSeconds) } ?? active.positionSeconds
        closeActiveOccurrence(reason: reason, finalPosition: finalPos, now: now)
    }

    /// Recovers reporting after transient network loss without creating a second playback session.
    public func handleReconnect() {
        guard currentSession != nil, var active = activeOccurrence else { return }
        let now = clock()

        if active.start == .offline {
            reportStart(&active, now: now)
        } else if inFlightStartOccurrenceID == active.id {
            active.reconnectWhileStarting = true
        } else if active.start == .delivered {
            active.lastProgressSentAt = now
            let eventName: JellyfinProgressEventName = active.isPaused ? .pause : .timeUpdate
            enqueue(occurrenceID: active.id, payload: .progress(makeProgressPayload(active, eventName: eventName)))
        }
        activeOccurrence = active
    }

    // MARK: - Internal State Machine Helpers

    private func invalidateSessionState() {
        discardPendingVolume()
        sessionEpoch &+= 1
        currentSession = nil
        currentScope = nil
        activeOccurrence = nil
        pendingQueue.removeAll { $0.pinnedSession == nil }
        lastError = nil
    }

    private func startNewOccurrence(
        item: PlaybackReportingItem,
        position: Double,
        duration: Double,
        controls: PlaybackReportingControls,
        now: Date
    ) {
        let resolvedDuration = resolveDuration(preferred: duration, fallback: item.durationSeconds)
        let clampedPosition = clampPosition(position, duration: resolvedDuration)

        activeOccurrence = ActiveOccurrence(
            id: UUID(),
            queueEntryID: item.queueEntryID,
            itemID: item.itemID,
            mediaSourceID: item.mediaSourceID,
            playSessionID: playSessionIDGenerator(),
            durationSeconds: resolvedDuration,
            playMethod: item.playMethod,
            canSeek: item.canSeek,
            controls: controls,
            isPaused: false,
            isRebinding: false,
            positionSeconds: clampedPosition,
            listenedSeconds: 0,
            lastPlayingPosition: clampedPosition,
            lastPlayingWallTime: now,
            lastProgressSentAt: nil
        )
    }

    private func closeActiveOccurrence(
        reason: PlaybackStopReason,
        finalPosition: Double?,
        now: Date
    ) {
        guard var active = activeOccurrence else { return }
        let clampedFinal = finalPosition.map { clampPosition($0, duration: active.durationSeconds) } ?? active.positionSeconds

        active.positionSeconds = clampedFinal
        if reason != .failed, !active.isPaused, !active.isRebinding {
            accumulateBoundedSlice(&active, targetPosition: clampedFinal, now: now)
            evaluatePlayedThreshold(&active, now: now)
        }
        activeOccurrence = nil
        guard currentSession != nil, active.isReporting else { return }

        enqueue(occurrenceID: active.id, payload: .stop(makeStopPayload(active, failed: reason == .failed)))
    }

    private func makeStopPayload(_ active: ActiveOccurrence, failed: Bool = false) -> JellyfinPlaybackStopPayload {
        JellyfinPlaybackStopPayload(
            itemID: active.itemID,
            mediaSourceID: active.mediaSourceID,
            playSessionID: active.playSessionID,
            positionTicks: JellyfinTicks.fromSeconds(
                active.positionSeconds,
                maxDurationSeconds: active.durationSeconds > 0 ? active.durationSeconds : nil
            ),
            failed: failed
        )
    }

    /// Accumulates genuine continuous playback time while rejecting forward seeks or backward jumps.
    private func accumulateBoundedSlice(
        _ active: inout ActiveOccurrence,
        targetPosition: Double,
        now: Date
    ) {
        guard let prevWall = active.lastPlayingWallTime else {
            return
        }
        let positionDelta = targetPosition - active.lastPlayingPosition
        guard positionDelta > 0 else { return }
        let wallDelta = max(0, now.timeIntervalSince(prevWall))
        let maxAllowedForward = max(configuration.maxContinuousStepToleranceSeconds, wallDelta * 1.5 + 0.5)
        if positionDelta <= maxAllowedForward {
            active.listenedSeconds += positionDelta
        }
    }

    private func evaluatePlayedThreshold(_ active: inout ActiveOccurrence, now: Date) {
        guard active.start == .waiting, active.durationSeconds > 0,
              active.listenedSeconds + 1e-9 >= active.durationSeconds * configuration.playedThresholdFraction
        else { return }
        active.hasReachedPlayedThreshold = true
        reportStart(&active, now: now)
    }

    // Jellyfin increments PlayCount on Playing. Even a progress-only request can set Played.
    // Send the current position when the listen qualifies, with no second history mutation.
    private func reportStart(_ active: inout ActiveOccurrence, now: Date) {
        active.start = .queued
        active.reconnectWhileStarting = false
        active.lastProgressSentAt = now
        enqueue(occurrenceID: active.id, payload: .start(makeStartPayload(active)))
        enqueue(occurrenceID: active.id, payload: .progress(makeProgressPayload(active, eventName: .timeUpdate)))
    }

    private func makeStartPayload(_ active: ActiveOccurrence) -> JellyfinPlaybackStartPayload {
        JellyfinPlaybackStartPayload(
            itemID: active.itemID,
            mediaSourceID: active.mediaSourceID,
            playSessionID: active.playSessionID,
            positionTicks: JellyfinTicks.fromSeconds(
                active.positionSeconds,
                maxDurationSeconds: active.durationSeconds > 0 ? active.durationSeconds : nil
            ),
            isPaused: active.isPaused,
            isMuted: active.controls.isMuted,
            volumeLevel: active.controls.volumeLevel,
            canSeek: active.canSeek,
            playMethod: active.playMethod,
            repeatMode: active.controls.repeatMode,
            playbackOrder: active.controls.playbackOrder
        )
    }

    private func makeProgressPayload(
        _ active: ActiveOccurrence,
        eventName: JellyfinProgressEventName
    ) -> JellyfinPlaybackProgressPayload {
        JellyfinPlaybackProgressPayload(
            itemID: active.itemID,
            mediaSourceID: active.mediaSourceID,
            playSessionID: active.playSessionID,
            positionTicks: JellyfinTicks.fromSeconds(
                active.positionSeconds,
                maxDurationSeconds: active.durationSeconds > 0 ? active.durationSeconds : nil
            ),
            isPaused: active.isPaused,
            isMuted: active.controls.isMuted,
            volumeLevel: active.controls.volumeLevel,
            canSeek: active.canSeek,
            playMethod: active.playMethod,
            repeatMode: active.controls.repeatMode,
            playbackOrder: active.controls.playbackOrder,
            eventName: eventName
        )
    }

    private func resolveDuration(preferred: Double, fallback: Double) -> Double {
        if preferred.isFinite, preferred > 0 { return preferred }
        if fallback.isFinite, fallback > 0 { return fallback }
        return 0
    }

    private func clampPosition(_ position: Double, duration: Double) -> Double {
        guard position.isFinite, position > 0 else { return 0 }
        if duration.isFinite, duration > 0 {
            return min(position, duration)
        }
        return position
    }

    // MARK: - Bounded FIFO Drain Queue

    private func startWasAttempted(_ occurrenceID: UUID) -> Bool {
        deliveredOccurrenceID == occurrenceID || inFlightStartOccurrenceID == occurrenceID
    }

    private func discardPendingVolume() {
        volumeTask?.cancel()
        volumeTask = nil
        pendingVolume = nil
    }

    private func sendPendingVolume() {
        guard let change = pendingVolume else { return }
        discardPendingVolume()
        enqueue(occurrenceID: change.id, payload: .progress(change.payload))
    }

    private func enqueue(
        occurrenceID: UUID,
        pinnedSession: JellyfinSession? = nil,
        payload: ReportPayload
    ) {
        // A pause, seek or stop must never overtake the final slider value.
        sendPendingVolume()
        let report = QueuedReport(
            occurrenceID: occurrenceID,
            sessionEpoch: sessionEpoch,
            pinnedSession: pinnedSession,
            payload: payload
        )

        // Coalesce only adjacent updates of the same kind on a slow connection.
        if case let .progress(next) = payload, next.eventName == .timeUpdate || next.eventName == .volumeChange,
           let last = pendingQueue.last, last.occurrenceID == occurrenceID, last.sessionEpoch == sessionEpoch,
           case let .progress(previous) = last.payload, previous.eventName == next.eventName {
            pendingQueue[pendingQueue.count - 1] = report
            return
        }

        // Enforce strict upper bound on pending reports.
        while pendingQueue.count >= configuration.maxQueuedReports {
            if let timeUpdateIdx = pendingQueue.firstIndex(where: { $0.payload.isCoalescableTimeUpdate }) {
                pendingQueue.remove(at: timeUpdateIdx)
                droppedProgressCount += 1
            } else if let progressIdx = pendingQueue.firstIndex(where: { $0.payload.isProgress }) {
                pendingQueue.remove(at: progressIdx)
                droppedProgressCount += 1
            } else if let unsentStart = pendingQueue.first(where: { report in
                if case .start = report.payload { return true }
                return false
            }) {
                // Discard the whole unsent occurrence so its stop cannot oust the stop
                // for a play Jellyfin may have already counted.
                pendingQueue.removeAll { $0.occurrenceID == unsentStart.occurrenceID }
            } else {
                return
            }
        }

        pendingQueue.append(report)
        ensureDrainRunning()
    }

    private func ensureDrainRunning() {
        guard drainTask == nil, !pendingQueue.isEmpty else { return }
        drainTask = Task { [weak self] in
            await self?.drainLoop()
        }
    }

    private func drainLoop() async {
        while !pendingQueue.isEmpty {
            let queued = pendingQueue.removeFirst()
            await deliver(queued)
        }
        drainTask = nil
        let waiters = flushWaiters
        flushWaiters.removeAll()
        for waiter in waiters {
            waiter.resume()
        }
    }

    private func deliver(_ queued: QueuedReport) async {
        let session: JellyfinSession?
        if let pinned = queued.pinnedSession {
            session = pinned
        } else if queued.sessionEpoch == sessionEpoch {
            session = currentSession
        } else {
            session = nil
        }

        guard let session else { return }

        do {
            switch queued.payload {
            case let .start(payload):
                inFlightStartOccurrenceID = queued.occurrenceID
                defer { inFlightStartOccurrenceID = nil }
                try await service.reportPlaybackStart(session: session, payload: payload)
                deliveredOccurrenceID = queued.occurrenceID
                if activeOccurrence?.id == queued.occurrenceID {
                    activeOccurrence?.start = .delivered
                }
            case let .progress(payload):
                guard deliveredOccurrenceID == queued.occurrenceID else { return }
                try await service.reportPlaybackProgress(session: session, payload: payload)
            case let .stop(payload):
                guard deliveredOccurrenceID == queued.occurrenceID else { return }
                deliveredOccurrenceID = nil
                try await service.reportPlaybackStopped(session: session, payload: payload)
            }
            if queued.sessionEpoch == sessionEpoch { lastError = nil }
        } catch {
            guard queued.sessionEpoch == sessionEpoch else { return }
            let sanitized = Self.sanitizeError(error)
            lastError = sanitized
            if case .start = queued.payload, var active = activeOccurrence, active.id == queued.occurrenceID {
                // A timeout or dropped response can follow a successful, non-idempotent POST.
                // Only repeat starts when the transport could not connect at all.
                active.start = sanitized == .networkUnavailable ? .offline : .rejected
                if active.start == .offline, active.reconnectWhileStarting {
                    reportStart(&active, now: clock())
                }
                activeOccurrence = active
            }
        }
    }

    private static func sanitizeError(_ error: Error) -> PlaybackReportingError {
        if let reportingError = error as? PlaybackReportingError {
            return reportingError
        }
        if error is CancellationError {
            return .cancelled
        }
        if let urlError = error as? URLError, urlError.code == .cancelled {
            return .cancelled
        }
        return .deliveryUnconfirmed
    }
}
