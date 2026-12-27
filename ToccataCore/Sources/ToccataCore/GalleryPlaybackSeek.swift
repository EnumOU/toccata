/// A pending slider edit is valid only for the queue occurrence it started on.
public struct GalleryPlaybackSeek: Equatable, Sendable {
    private let entryID: PlaybackQueue.Entry.ID
    public let position: Double

    public init?(entryID: PlaybackQueue.Entry.ID, position: Double, duration: Double) {
        guard position.isFinite, duration.isFinite, duration > 0 else { return nil }
        self.entryID = entryID
        self.position = min(max(position, 0), duration)
    }

    public func target(in queue: PlaybackQueue, duration: Double) -> Double? {
        guard let entry = queue.currentEntry, entry.id == entryID else { return nil }
        guard duration.isFinite, duration > 0 else { return nil }
        return min(position, duration)
    }
}
