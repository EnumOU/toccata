import Foundation

public struct PlaybackQueue: Equatable, Sendable {
    public struct Entry: Identifiable, Equatable, Sendable {
        public let id: UUID
        public let song: Song

        public init(song: Song) {
            self.id = UUID()
            self.song = song
        }

        public init(id: UUID, song: Song) {
            self.id = id
            self.song = song
        }
    }

    public enum RepeatMode: String, CaseIterable, Codable, Hashable, Sendable {
        case off, all, one
    }

    public enum EnqueuePlacement: String, CaseIterable, Codable, Hashable, Sendable {
        case playNext
        case playLater
    }

    public enum TopTracksQueueAction: String, CaseIterable, Codable, Hashable, Sendable {
        case play
        case shuffle
        case playNext
        case playLater
    }

    public private(set) var entries: [Entry]
    public private(set) var index: Int
    public private(set) var position: Double = 0
    private(set) var finishedCurrentEntry = false
    private var decodedDuration: Double?
    public var playbackDuration: Double {
        let duration = decodedDuration ?? current?.duration ?? 0
        return max(position, duration.isFinite ? duration : 0)
    }

    public internal(set) var isPlaying = false
    public var repeatMode = RepeatMode.off
    public internal(set) var sourceContext: PlaybackSourceContext?

    public mutating func cycleRepeat() {
        guard !entries.isEmpty else { return }
        switch repeatMode {
        case .off: repeatMode = .all
        case .all: repeatMode = .one
        case .one: repeatMode = .off
        }
    }
    private var originalOrder: [Entry.ID]?

    public var isShuffled: Bool { originalOrder != nil }
    public var shuffleOriginalOrder: [Entry.ID]? { originalOrder }
    public var currentEntry: Entry? { entries.indices.contains(index) ? entries[index] : nil }
    public var current: Song? { currentEntry?.song }
    public var history: ArraySlice<Entry> { entries.prefix(index) }
    public var upcoming: ArraySlice<Entry> { entries.dropFirst(index + 1) }

    /// `true` when playback has finished at the end of the final entry and is paused.
    public var isAtEnd: Bool {
        finishedCurrentEntry && !isPlaying && upcoming.isEmpty
    }

    /// There is no selection before the listener starts or restores a queue.
    public init(songs: [Song] = [], index: Int = 0, position: Double = 0) {
        precondition(index == 0 || songs.indices.contains(index))
        entries = songs.map { Entry(song: $0) }
        self.index = index
        seek(to: position)
    }

    /// Reconstructs a previously persisted queue.
    ///
    /// Restoration always yields a paused queue (`isPlaying == false`) and never triggers a play.
    public init?(
        restoredEntries entries: [Entry],
        currentIndex index: Int,
        position: Double,
        finishedCurrentEntry: Bool = false,
        repeatMode: RepeatMode = .off,
        shuffleOriginalOrder: [Entry.ID]? = nil
    ) {
        guard !entries.isEmpty, entries.indices.contains(index) else { return nil }
        let entryIDs = entries.map(\.id)
        let uniqueIDs = Set(entryIDs)
        guard uniqueIDs.count == entryIDs.count else { return nil }

        self.entries = entries
        self.index = index
        self.isPlaying = false
        self.repeatMode = repeatMode

        if let shuffleOriginalOrder {
            var seen = Set<Entry.ID>()
            var normalized: [Entry.ID] = []
            normalized.reserveCapacity(entryIDs.count)
            for id in shuffleOriginalOrder where uniqueIDs.contains(id) && seen.insert(id).inserted {
                normalized.append(id)
            }
            for id in entryIDs where seen.insert(id).inserted {
                normalized.append(id)
            }
            self.originalOrder = normalized
        } else {
            self.originalOrder = nil
        }

        seek(to: position)
        self.finishedCurrentEntry = finishedCurrentEntry
    }

    public func entry(withID id: Entry.ID) -> Entry? {
        entries.first { $0.id == id }
    }

    public func indexOfEntry(withID id: Entry.ID) -> Int? {
        entries.firstIndex { $0.id == id }
    }

    public mutating func play(_ songs: [Song], from start: Int = 0, shuffle: Bool = false) {
        var generator = SystemRandomNumberGenerator()
        play(songs, from: start, shuffle: shuffle, using: &generator)
    }

    public mutating func play<G: RandomNumberGenerator>(
        _ songs: [Song],
        from start: Int = 0,
        shuffle: Bool = false,
        using generator: inout G
    ) {
        guard songs.indices.contains(start) else { return }
        sourceContext = nil
        entries = songs.map { Entry(song: $0) }
        index = shuffle ? 0 : start
        originalOrder = shuffle ? entries.map(\.id) : nil
        if shuffle { entries.shuffle(using: &generator) }
        resetPlayback()
        isPlaying = true
    }

    public mutating func togglePlayback() {
        guard current != nil else { return }
        if !isPlaying, finishedCurrentEntry {
            if upcoming.isEmpty { index = 0 }
            resetPlayback()
        }
        isPlaying.toggle()
    }

    public mutating func pause() {
        isPlaying = false
    }

    public mutating func resume() {
        guard !isPlaying else { return }
        togglePlayback()
    }

    /// Restarts the queue from its first entry at position 0 and begins playback.
    public mutating func replay() {
        guard !entries.isEmpty else { return }
        index = 0
        resetPlayback()
        isPlaying = true
    }

    private mutating func resetPlayback() {
        decodedDuration = nil
        seek(to: 0)
    }

    public mutating func seek(to seconds: Double) {
        finishedCurrentEntry = false
        // Restored positions need not fit the catalog duration, but must be
        // representable as a server seek offset and an audio frame index.
        let ticks = seconds * Double(JellyfinTicks.ticksPerSecond)
        position = current != nil && seconds > 0 && ticks < Double(Int64.max) ? seconds : 0
    }

    /// Engine progress can exceed catalog metadata. The final snapshot can
    /// arrive after trackFinished, so updating progress must preserve completion.
    public mutating func updatePlayback(position seconds: Double, duration: Double) {
        guard current != nil else { return }
        if duration.isFinite && duration > 0 { decodedDuration = duration }
        if seconds.isFinite { position = max(0, seconds) }
    }

    mutating func copyProgress(from other: Self) {
        position = other.position
        decodedDuration = other.decodedDuration
    }

    func differsOutsideProgress(from previous: Self) -> Bool {
        var normalized = self
        normalized.copyProgress(from: previous)
        return normalized != previous
    }

    public mutating func tick() {
        guard isPlaying, current != nil else { return }
        let duration = playbackDuration
        position += 1
        if position >= duration {
            position = duration
            if repeatMode == .one { position = 0 }
            else { next() }
        }
    }

    mutating func finishCurrentEntry() {
        guard current != nil else { return }
        position = playbackDuration
        finishedCurrentEntry = true
        isPlaying = false
    }

    /// Adopt only the occurrence the engine actually started. A buffered transition
    /// can outlive a queue edit, in which case the caller must rebind the engine.
    public mutating func adoptEngineTransition(to id: Entry.ID) -> Bool {
        guard let currentEntry else { return false }
        if currentEntry.id == id {
            seek(to: 0)
        } else if upcoming.first?.id == id {
            next()
        } else if let target = entries.firstIndex(where: { $0.id == id }) {
            index = target
            resetPlayback()
        } else {
            return false
        }
        return true
    }

    public mutating func next() {
        guard current != nil else { return }
        if !upcoming.isEmpty { index += 1 }
        else if repeatMode == .all { index = 0 }
        else {
            finishCurrentEntry()
            return
        }
        resetPlayback()
    }

    public mutating func previous() {
        if position < 3, index > 0 { index -= 1 }
        resetPlayback()
    }

    public mutating func jump(to id: Entry.ID) {
        guard let target = entries.firstIndex(where: { $0.id == id }) else { return }
        index = target
        resetPlayback()
        isPlaying = true
    }

    public mutating func enqueue(_ songs: [Song], next: Bool) {
        _ = enqueue(songs, placement: next ? .playNext : .playLater)
    }

    @discardableResult
    public mutating func enqueue(_ songs: [Song], placement: EnqueuePlacement) -> [Entry.ID] {
        guard !songs.isEmpty else { return [] }
        let items = songs.map { Entry(song: $0) }
        let itemIDs = items.map(\.id)
        let next = placement == .playNext
        if var order = originalOrder {
            var insertionIndex = order.endIndex
            if next {
                let upcomingIDs = Set(upcoming.map(\.id))
                insertionIndex = order.firstIndex(where: { upcomingIDs.contains($0) }) ?? order.endIndex
            }
            order.insert(contentsOf: itemIDs, at: insertionIndex)
            originalOrder = order
        }
        // The first enqueued song becomes the paused selection in an empty queue.
        entries.insert(contentsOf: items, at: next && !entries.isEmpty ? index + 1 : entries.endIndex)
        return itemIDs
    }

    @discardableResult
    public mutating func playNext(_ songs: [Song]) -> [Entry.ID] {
        enqueue(songs, placement: .playNext)
    }

    @discardableResult
    public mutating func playLater(_ songs: [Song]) -> [Entry.ID] {
        enqueue(songs, placement: .playLater)
    }

    @discardableResult
    public mutating func enqueueTopTracks(
        _ songs: [Song],
        placement: EnqueuePlacement = .playLater,
        limit: Int? = nil
    ) -> [Entry.ID] {
        let selected = Self.sliceTopTracks(songs, limit: limit)
        return enqueue(selected, placement: placement)
    }

    @discardableResult
    public mutating func playTopTracks(
        _ songs: [Song],
        shuffle: Bool = false,
        limit: Int? = nil
    ) -> [Entry.ID] {
        var generator = SystemRandomNumberGenerator()
        return playTopTracks(songs, shuffle: shuffle, limit: limit, using: &generator)
    }

    @discardableResult
    public mutating func playTopTracks<G: RandomNumberGenerator>(
        _ songs: [Song],
        shuffle: Bool = false,
        limit: Int? = nil,
        using generator: inout G
    ) -> [Entry.ID] {
        let selected = Self.sliceTopTracks(songs, limit: limit)
        guard !selected.isEmpty else { return [] }
        play(selected, from: 0, shuffle: shuffle, using: &generator)
        return entries.map(\.id)
    }

    @discardableResult
    public mutating func applyTopTracks(
        _ songs: [Song],
        action: TopTracksQueueAction,
        limit: Int? = nil
    ) -> [Entry.ID] {
        var generator = SystemRandomNumberGenerator()
        return applyTopTracks(songs, action: action, limit: limit, using: &generator)
    }

    @discardableResult
    public mutating func applyTopTracks<G: RandomNumberGenerator>(
        _ songs: [Song],
        action: TopTracksQueueAction,
        limit: Int? = nil,
        using generator: inout G
    ) -> [Entry.ID] {
        switch action {
        case .play:
            return playTopTracks(songs, shuffle: false, limit: limit, using: &generator)
        case .shuffle:
            return playTopTracks(songs, shuffle: true, limit: limit, using: &generator)
        case .playNext:
            return enqueueTopTracks(songs, placement: .playNext, limit: limit)
        case .playLater:
            return enqueueTopTracks(songs, placement: .playLater, limit: limit)
        }
    }

    public mutating func remove(_ id: Entry.ID) {
        _ = removeUpcoming(id: id)
    }

    @discardableResult
    public mutating func removeUpcoming(id: Entry.ID) -> Entry? {
        guard let target = upcoming.firstIndex(where: { $0.id == id }) else { return nil }
        let removed = entries.remove(at: target)
        originalOrder?.removeAll { $0 == id }
        return removed
    }

    public mutating func removeUpcoming(ids: [Entry.ID]) {
        guard !ids.isEmpty else { return }
        let idSet = Set(ids)
        let base = index + 1
        guard base < entries.count else { return }
        var removedIDs = Set<Entry.ID>()
        var writeIndex = base
        for readIndex in base..<entries.count {
            let entry = entries[readIndex]
            if idSet.contains(entry.id) {
                removedIDs.insert(entry.id)
            } else {
                if writeIndex != readIndex {
                    entries[writeIndex] = entry
                }
                writeIndex += 1
            }
        }
        guard !removedIDs.isEmpty else { return }
        entries.removeSubrange(writeIndex..<entries.count)
        originalOrder?.removeAll { removedIDs.contains($0) }
    }

    public mutating func removeUpcoming(atOffsets offsets: IndexSet) {
        let base = index + 1
        let upcomingCount = entries.count - base
        guard upcomingCount > 0 else { return }
        let ids = offsets.compactMap { offset in
            offset < upcomingCount ? entries[base + offset].id : nil
        }
        removeUpcoming(ids: ids)
    }

    public mutating func moveUpcoming(fromOffsets source: IndexSet, toOffset destination: Int) {
        let base = index + 1
        guard base < entries.count else { return }
        var upcomingEntries = Array(entries[base...])
        let validSource = source.filter { $0 >= 0 && $0 < upcomingEntries.count }.sorted()
        guard !validSource.isEmpty else { return }
        let clampedDestination = min(max(destination, 0), upcomingEntries.count)
        let moving = validSource.map { upcomingEntries[$0] }
        let removedBeforeDestination = validSource.filter { $0 < clampedDestination }.count
        let targetIndex = clampedDestination - removedBeforeDestination
        for offset in validSource.reversed() {
            upcomingEntries.remove(at: offset)
        }
        let nextID = targetIndex < upcomingEntries.count ? upcomingEntries[targetIndex].id : nil
        upcomingEntries.insert(contentsOf: moving, at: targetIndex)
        guard !entries[base...].elementsEqual(upcomingEntries) else { return }
        entries.replaceSubrange(base..., with: upcomingEntries)

        // Keep the relative order of untouched entries when shuffle is switched off.
        if var order = originalOrder {
            let movingIDs = moving.map(\.id)
            let movingIDSet = Set(movingIDs)
            order.removeAll { movingIDSet.contains($0) }
            let insertionIndex: Int
            if targetIndex == 0 {
                let upcomingIDs = Set(upcomingEntries.map(\.id))
                insertionIndex = order.firstIndex(where: { upcomingIDs.contains($0) }) ?? order.endIndex
            } else if let nextID {
                insertionIndex = order.firstIndex(of: nextID) ?? order.endIndex
            } else {
                insertionIndex = order.endIndex
            }
            order.insert(contentsOf: movingIDs, at: insertionIndex)
            originalOrder = order
        }
    }

    @discardableResult
    public mutating func moveUpcoming(ids: [Entry.ID], before anchorID: Entry.ID?) -> Bool {
        let base = index + 1
        guard base < entries.count, !ids.isEmpty else { return false }
        let movingIDSet = Set(ids)
        let upcomingSlice = entries[base...]
        var sourceOffsets = IndexSet()
        for (offset, entry) in upcomingSlice.enumerated() where movingIDSet.contains(entry.id) {
            sourceOffsets.insert(offset)
        }
        guard !sourceOffsets.isEmpty else { return false }
        let destination: Int
        if let anchorID {
            if let anchorAbsolute = upcomingSlice.firstIndex(where: { $0.id == anchorID }) {
                destination = anchorAbsolute - base
            } else if entries[..<base].contains(where: { $0.id == anchorID }) {
                destination = 0
            } else {
                return false
            }
        } else {
            destination = upcomingSlice.count
        }
        moveUpcoming(fromOffsets: sourceOffsets, toOffset: destination)
        return true
    }

    @discardableResult
    public mutating func moveUpcoming(id: Entry.ID, toUpcomingOffset destination: Int) -> Bool {
        let base = index + 1
        guard let absoluteIndex = upcoming.firstIndex(where: { $0.id == id }) else { return false }
        let sourceOffset = absoluteIndex - base
        let upcomingCount = entries.count - base
        let clampedDestination = min(max(destination, 0), upcomingCount)
        let adjustedDestination = clampedDestination > sourceOffset ? min(clampedDestination + 1, upcomingCount) : clampedDestination
        moveUpcoming(fromOffsets: IndexSet(integer: sourceOffset), toOffset: adjustedDestination)
        return true
    }

    public mutating func clearUpcoming() {
        guard !upcoming.isEmpty else { return }
        let removedIDs = Set(upcoming.map(\.id))
        entries.removeSubrange(upcoming.indices)
        originalOrder?.removeAll { removedIDs.contains($0) }
    }

    public mutating func toggleShuffle() {
        var generator = SystemRandomNumberGenerator()
        toggleShuffle(using: &generator)
    }

    public mutating func toggleShuffle<G: RandomNumberGenerator>(using generator: inout G) {
        guard !entries.isEmpty else { return }
        // Keep played entries and the current occurrence in place, even for duplicates.
        let remaining = upcoming.indices
        if let originalOrder {
            let byID = Dictionary(uniqueKeysWithValues: upcoming.map { ($0.id, $0) })
            var restored = originalOrder.compactMap { byID[$0] }
            if restored.count < upcoming.count {
                let restoredIDs = Set(restored.map(\.id))
                restored.append(contentsOf: upcoming.filter { !restoredIDs.contains($0.id) })
            }
            entries.replaceSubrange(remaining, with: restored)
            self.originalOrder = nil
        } else {
            originalOrder = entries.map(\.id)
            entries[remaining].shuffle(using: &generator)
        }
    }

    private static func sliceTopTracks(_ songs: [Song], limit: Int?) -> [Song] {
        guard !songs.isEmpty else { return [] }
        guard let limit else { return songs }
        guard limit > 0 else { return [] }
        return Array(songs.prefix(limit))
    }
}
