import Foundation
import ToccataCore

/// Thin `@MainActor` bridge connecting `MusicModel`, `AudioSessionController`, and
/// `PlaybackReportingCoordinator`.
///
/// Preserves strict FIFO ordering from synchronous `@MainActor` playback callbacks into
/// the background `PlaybackReportingCoordinator` actor, while owning the platform-independent
/// `AudioInterruptionState` policy for interruptions, Bluetooth/AirPlay route changes, and
/// media services resets.
@MainActor
final class PlaybackReportingController {
    let coordinator: PlaybackReportingCoordinator
    private(set) var interruptionState = AudioInterruptionState()

    private let clock: @Sendable () -> Date
    private let commandContinuation: AsyncStream<@Sendable (PlaybackReportingCoordinator) async -> Void>.Continuation
    private let commandTask: Task<Void, Never>

    init(
        client: JellyfinClient,
        configuration: PlaybackReportingConfiguration = .default,
        clock: @escaping @Sendable () -> Date = { Date() }
    ) {
        let coordinator = PlaybackReportingCoordinator(
            client: client,
            configuration: configuration,
            clock: clock
        )
        self.coordinator = coordinator
        self.clock = clock

        let (stream, continuation) = AsyncStream<@Sendable (PlaybackReportingCoordinator) async -> Void>.makeStream()
        self.commandContinuation = continuation
        self.commandTask = Task(priority: .utility) {
            for await work in stream {
                await work(coordinator)
            }
        }
    }

    isolated deinit {
        commandContinuation.finish()
        commandTask.cancel()
    }

    // MARK: - Session Scope

    func updateSession(_ session: JellyfinSession?) {
        enqueue { coordinator in
            await coordinator.updateSession(session)
        }
    }

    /// Sends a best-effort stop report using the outgoing session, invalidates the reporting
    /// epoch, resets interruption state, and awaits completion before server logout.
    func handleSignOut(outgoingSession: JellyfinSession?) async {
        interruptionState.reset()
        await enqueueAndWait { coordinator in
            await coordinator.handleSignOut(outgoingSession: outgoingSession)
        }
    }

    // MARK: - Playback Lifecycle

    func handleSnapshot(
        _ snapshot: PlaybackEngineSnapshot,
        entryID: UUID,
        track: JellyfinTrack,
        deliveryReport: PlaybackDeliveryReport?,
        queue: PlaybackQueue,
        volume: Double
    ) {
        let item = PlaybackReportingItem(
            queueEntryID: entryID,
            track: track,
            deliveryReport: deliveryReport ?? snapshot.deliveryReport,
            overrideDuration: snapshot.duration > 0 ? snapshot.duration : nil
        )
        let controls = PlaybackReportingControls(queue: queue, volume: volume)
        let state = snapshot.state
        let position = snapshot.position
        let duration = snapshot.duration
        let observedAt = clock()
        enqueue { coordinator in
            await coordinator.handleSnapshot(
                item: item,
                state: state,
                position: position,
                duration: duration,
                controls: controls,
                observedAt: observedAt
            )
        }
    }

    func handlePauseWhileLoading(entryID: UUID, position: Double) {
        let observedAt = clock()
        enqueue { coordinator in
            await coordinator.handlePauseWhileLoading(queueEntryID: entryID, position: position, observedAt: observedAt)
        }
    }

    func handleManualSeek(
        to position: Double,
        entryID: UUID,
        queue: PlaybackQueue,
        volume: Double
    ) {
        let controls = PlaybackReportingControls(queue: queue, volume: volume)
        let observedAt = clock()
        enqueue { coordinator in
            await coordinator.handleManualSeek(to: position, queueEntryID: entryID, controls: controls, observedAt: observedAt)
        }
    }

    func handlePlaybackControlsChanged(queue: PlaybackQueue, volume: Double) {
        let controls = PlaybackReportingControls(queue: queue, volume: volume)
        enqueue { coordinator in
            await coordinator.handlePlaybackControlsChanged(controls)
        }
    }

    /// Preserves the active `PlaySessionId` and listened time when reloading the current
    /// Jellyfin entry across a verified server address change, streaming quality change,
    /// or `mediaServicesWereReset`.
    func handleRebind(
        entryID: UUID,
        deliveryReport: PlaybackDeliveryReport? = nil
    ) {
        let method = deliveryReport.map {
            JellyfinPlayMethod(deliveryMethod: $0.actualMethod)
        }
        enqueue { coordinator in
            await coordinator.handleRebind(queueEntryID: entryID, playMethod: method)
        }
    }

    func handleTrackTransition(
        fromEntryID: UUID,
        toEntryID: UUID,
        toTrack: JellyfinTrack?,
        deliveryReport: PlaybackDeliveryReport?,
        queue: PlaybackQueue,
        volume: Double
    ) {
        let nextItem = toTrack.map { track in
            PlaybackReportingItem(
                queueEntryID: toEntryID,
                track: track,
                deliveryReport: deliveryReport
            )
        }
        let controls = PlaybackReportingControls(queue: queue, volume: volume)
        let observedAt = clock()
        enqueue { coordinator in
            await coordinator.handleTrackTransition(
                fromQueueEntryID: fromEntryID,
                toItem: nextItem,
                controls: controls,
                observedAt: observedAt
            )
        }
    }

    func handleTrackFinished(entryID: UUID, duration: Double? = nil) {
        let observedAt = clock()
        enqueue { coordinator in
            await coordinator.handleTrackFinished(queueEntryID: entryID, finalDuration: duration, observedAt: observedAt)
        }
    }

    func handlePlaybackFailed(entryID: UUID, position: Double? = nil) {
        enqueue { coordinator in
            await coordinator.handlePlaybackFailed(queueEntryID: entryID, position: position)
        }
    }

    func handleStop(reason: PlaybackStopReason = .stopped, position: Double? = nil) {
        let observedAt = clock()
        enqueue { coordinator in
            await coordinator.handleStop(reason: reason, position: position, observedAt: observedAt)
        }
    }

    func handleReconnect() {
        enqueue { coordinator in
            await coordinator.handleReconnect()
        }
    }

    func flush() async {
        await enqueueAndWait { coordinator in
            await coordinator.flush()
        }
    }

    func status() async -> PlaybackReportingStatus {
        await withCheckedContinuation { continuation in
            commandContinuation.yield { coordinator in
                let current = await coordinator.status()
                continuation.resume(returning: current)
            }
        }
    }

    // MARK: - Interruptions & Route Changes

    func handleInterruptionBegan(isCurrentlyPlaying: Bool) -> AudioSessionAction {
        interruptionState.handleInterruptionBegan(isCurrentlyPlaying: isCurrentlyPlaying)
    }

    func handleInterruptionEnded(shouldResume: Bool, isCurrentlyPlaying: Bool) -> AudioSessionAction {
        interruptionState.handleInterruptionEnded(
            systemSuggestsResume: shouldResume,
            isCurrentlyPlaying: isCurrentlyPlaying
        )
    }

    func handleRouteChange(_ event: AudioRouteChangeEvent, isCurrentlyPlaying: Bool) -> AudioSessionAction {
        interruptionState.handleRouteChange(event, isCurrentlyPlaying: isCurrentlyPlaying)
    }

    func handleMediaServicesLost(isCurrentlyPlaying: Bool) -> AudioSessionAction {
        interruptionState.handleMediaServicesLost(isCurrentlyPlaying: isCurrentlyPlaying)
    }

    func handleMediaServicesReset(isCurrentlyPlaying: Bool) -> AudioSessionAction {
        interruptionState.handleMediaServicesReset(isCurrentlyPlaying: isCurrentlyPlaying)
    }

    func noteUserPlaybackInteraction(startsPlayback: Bool = false) {
        interruptionState.noteUserPlaybackInteraction(startsPlayback: startsPlayback)
    }

    // MARK: - Private Serial Dispatch

    private func enqueue(_ work: @escaping @Sendable (PlaybackReportingCoordinator) async -> Void) {
        commandContinuation.yield(work)
    }

    private func enqueueAndWait(_ work: @escaping @Sendable (PlaybackReportingCoordinator) async -> Void) async {
        await withCheckedContinuation { continuation in
            commandContinuation.yield { coordinator in
                await work(coordinator)
                continuation.resume()
            }
        }
    }
}
