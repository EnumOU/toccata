import Foundation

/// One in-memory undo offer. A monotonic deadline also applies to actions delivered after suspension.
public struct PlaybackQueueUndo: Identifiable, Sendable {
    public enum Action: Sendable {
        case replace
        case clearUpcoming
    }

    public let id = UUID()
    public let action: Action
    public let expiresAt: ContinuousClock.Instant
    private let accountGeneration: UUID
    private let capture: @Sendable () -> QueueSnapshotCaptureResult
    private let sourceContext: PlaybackSourceContext?
    private let wasPlaying: Bool

    public init?(
        action: Action,
        queue: PlaybackQueue,
        accountGeneration: UUID,
        now: ContinuousClock.Instant = .now,
        mediaIDForSong: @escaping @Sendable (Song) -> String?
    ) {
        guard action != .clearUpcoming || !queue.upcoming.isEmpty,
              queue.currentEntry != nil, queue.entries.contains(where: {
                  guard let id = mediaIDForSong($0.song) else { return false }
                  return QueueSnapshotValidator.isSafeMediaID(id)
              }) else { return nil }

        self.action = action
        // Retain the immutable queue and source map by copy-on-write. Only walk
        // all entries when Undo is actually requested within the offer window.
        self.capture = {
            PersistedPlaybackQueueSnapshot.capture(from: queue, mediaIDForSong: mediaIDForSong)
        }
        self.accountGeneration = accountGeneration
        self.sourceContext = queue.sourceContext
        self.wasPlaying = queue.isPlaying
        expiresAt = now.advanced(by: .seconds(10))
    }

    public func restore(
        into current: PlaybackQueue,
        accountGeneration: UUID,
        now: ContinuousClock.Instant = .now,
        resolveSong: (String) -> Song?
    ) -> PlaybackQueue? {
        guard accountGeneration == self.accountGeneration, now < expiresAt,
              case let .captured(snapshot, _) = capture(),
              case let .restored(saved) = snapshot.restoreQueue(resolveSong: resolveSong) else { return nil }

        var restored = saved.queue
        restored.sourceContext = sourceContext
        if action == .clearUpcoming, restored.currentEntry?.id == current.currentEntry?.id,
           !saved.currentTrackWasMissing, current.isPlaying == wasPlaying {
            // Keep the live transport in place so the queue edit does not issue a seek.
            restored.copyProgress(from: current)
        }
        restored.isPlaying = wasPlaying
        return restored
    }

    /// Called only for user mutations. Engine progress and automatic transitions keep the offer.
    public static func isQueueEdit(from old: PlaybackQueue, to new: PlaybackQueue) -> Bool {
        old.index != new.index || old.isShuffled != new.isShuffled || old.repeatMode != new.repeatMode
            || old.entries != new.entries
    }
}
