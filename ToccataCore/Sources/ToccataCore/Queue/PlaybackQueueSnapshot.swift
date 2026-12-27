import Foundation

/// Persisted playback preferences stored alongside a queue snapshot.
public struct PlaybackQueuePreferences: Equatable, Hashable, Codable, Sendable {
    public var repeatMode: PlaybackQueue.RepeatMode
    public var isShuffled: Bool

    public init(repeatMode: PlaybackQueue.RepeatMode = .off, isShuffled: Bool = false) {
        self.repeatMode = repeatMode
        self.isShuffled = isShuffled
    }

    private enum CodingKeys: String, CodingKey {
        case repeatMode = "repeat"
        case isShuffled = "shuffle"
    }
}

/// Validation and decoding failures for persisted playback queue snapshots.
public enum QueueSnapshotValidationError: Error, Equatable, Hashable, Sendable {
    case unreadableJSON
    case snapshotTooLarge
    case unsupportedSchemaVersion(Int)
    case emptyEntries
    case duplicateEntryIDs
    case unsafeOrEmptyMediaID
    case invalidCurrentEntry
    case invalidPosition
    case inconsistentShuffleState
}

/// Result of capturing a ``PlaybackQueue`` into a compact ``PersistedPlaybackQueueSnapshot``.
public enum QueueSnapshotCaptureResult: Equatable, Sendable {
    case captured(PersistedPlaybackQueueSnapshot, skippedCount: Int)
    case notPersistable(skippedCount: Int)
}

/// Successfully restored queue state.
///
/// ``queue`` is guaranteed to have `isPlaying == false` so launch restoration never
/// triggers playback or creates a spurious play event.
public struct RestoredPlaybackQueue: Equatable, Sendable {
    public let queue: PlaybackQueue
    public let mediaIDsByEntryID: [PlaybackQueue.Entry.ID: String]
    public let preferences: PlaybackQueuePreferences
    public let missingTrackCount: Int
    public let currentTrackWasMissing: Bool
    public let savedAt: Date

    public init(
        queue: PlaybackQueue,
        mediaIDsByEntryID: [PlaybackQueue.Entry.ID: String],
        preferences: PlaybackQueuePreferences,
        missingTrackCount: Int,
        currentTrackWasMissing: Bool,
        savedAt: Date
    ) {
        self.queue = queue
        self.mediaIDsByEntryID = mediaIDsByEntryID
        self.preferences = preferences
        self.missingTrackCount = missingTrackCount
        self.currentTrackWasMissing = currentTrackWasMissing
        self.savedAt = savedAt
    }
}

/// Outcome of restoring a persisted queue for an account or local scope.
public enum QueueRestorationResult: Equatable, Sendable {
    case restored(RestoredPlaybackQueue)
    case empty
    case noResolvableTracks(missingCount: Int)
    case corrupt(QueueSnapshotValidationError)
    case droppedStaleSession
}

/// Versioned, compact, credential-free snapshot of a ``PlaybackQueue``.
///
/// Each occurrence stores its unique `Entry.ID` paired with a caller-supplied opaque
/// media identifier (for example a Jellyfin item ID independent of album track ordering),
/// never URLs, tokens, credentials, or server addresses.
public struct PersistedPlaybackQueueSnapshot: Equatable, Hashable, Codable, Sendable,
    CustomStringConvertible, CustomDebugStringConvertible
{
    public static let currentSchemaVersion = 1

    public struct EntryRecord: Equatable, Hashable, Codable, Sendable {
        public let entryID: UUID
        public let mediaID: String
        public let playlistIndex: Int?

        public init(entryID: UUID, mediaID: String, playlistIndex: Int? = nil) {
            self.entryID = entryID
            self.mediaID = mediaID
            self.playlistIndex = playlistIndex
        }

        private enum CodingKeys: String, CodingKey {
            case entryID = "id"
            case mediaID = "m"
            case playlistIndex = "p"
        }
    }

    public let schemaVersion: Int
    public let entries: [EntryRecord]
    /// Only the opaque ID is saved. The server may have renamed or edited the playlist.
    public let playlistID: String?
    public let currentEntryID: UUID
    public let positionSeconds: Double
    public let finishedCurrentEntry: Bool
    public let shuffleOriginalOrder: [UUID]?
    public let preferences: PlaybackQueuePreferences
    public let savedAt: Date

    public init(
        schemaVersion: Int = PersistedPlaybackQueueSnapshot.currentSchemaVersion,
        entries: [EntryRecord],
        playlistID: String? = nil,
        currentEntryID: UUID,
        positionSeconds: Double,
        finishedCurrentEntry: Bool = false,
        shuffleOriginalOrder: [UUID]?,
        preferences: PlaybackQueuePreferences,
        savedAt: Date = Date()
    ) {
        self.schemaVersion = schemaVersion
        self.entries = entries
        self.playlistID = playlistID
        self.currentEntryID = currentEntryID
        self.positionSeconds = positionSeconds
        self.finishedCurrentEntry = finishedCurrentEntry
        self.shuffleOriginalOrder = shuffleOriginalOrder
        self.preferences = preferences
        self.savedAt = savedAt
    }

    /// Unique opaque media IDs referenced by this snapshot, useful for batch library lookups.
    public var uniqueMediaIDs: Set<String> {
        Set(entries.map(\.mediaID))
    }

    private enum CodingKeys: String, CodingKey {
        case schemaVersion = "v"
        case entries
        case playlistID = "playlist"
        case currentEntryID = "current"
        case positionSeconds = "pos"
        case finishedCurrentEntry = "finished"
        case shuffleOriginalOrder = "orig"
        case preferences = "prefs"
        case savedAt
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        schemaVersion = try container.decode(Int.self, forKey: .schemaVersion)
        entries = try container.decode([EntryRecord].self, forKey: .entries)
        playlistID = try container.decodeIfPresent(String.self, forKey: .playlistID)
        currentEntryID = try container.decode(UUID.self, forKey: .currentEntryID)
        positionSeconds = try container.decode(Double.self, forKey: .positionSeconds)
        finishedCurrentEntry = try container.decodeIfPresent(Bool.self, forKey: .finishedCurrentEntry) ?? false
        shuffleOriginalOrder = try container.decodeIfPresent([UUID].self, forKey: .shuffleOriginalOrder)
        preferences = try container.decode(PlaybackQueuePreferences.self, forKey: .preferences)
        let epochSeconds = try container.decode(Double.self, forKey: .savedAt)
        savedAt = Date(timeIntervalSince1970: epochSeconds)
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(schemaVersion, forKey: .schemaVersion)
        try container.encode(entries, forKey: .entries)
        try container.encodeIfPresent(playlistID, forKey: .playlistID)
        try container.encode(currentEntryID, forKey: .currentEntryID)
        try container.encode(positionSeconds, forKey: .positionSeconds)
        if finishedCurrentEntry { try container.encode(true, forKey: .finishedCurrentEntry) }
        try container.encodeIfPresent(shuffleOriginalOrder, forKey: .shuffleOriginalOrder)
        try container.encode(preferences, forKey: .preferences)
        try container.encode(savedAt.timeIntervalSince1970, forKey: .savedAt)
    }

    public var description: String {
        "PersistedPlaybackQueueSnapshot(v\(schemaVersion), entries: \(entries.count), shuffled: \(preferences.isShuffled), repeat: \(preferences.repeatMode.rawValue))"
    }

    public var debugDescription: String { description }

    /// Captures a live ``PlaybackQueue`` into a compact snapshot using a caller-supplied
    /// mapping from `Song` to a stable opaque media ID.
    ///
    /// Entries whose closure returns `nil` or an unsafe identifier are skipped. If the
    /// active entry is skipped, selection falls back to the nearest surviving neighbor
    /// with position reset to `0`.
    public static func capture(
        from queue: PlaybackQueue,
        savedAt: Date = Date(),
        mediaIDForSong: (Song) -> String?
    ) -> QueueSnapshotCaptureResult {
        var records: [EntryRecord] = []
        records.reserveCapacity(queue.entries.count)
        guard let currentID = queue.currentEntry?.id else { return .notPersistable(skippedCount: 0) }
        var capturedCurrent = false
        var firstUpcomingRecordIndex: Int?
        var skippedCount = 0
        let playlistID: String?
        if case let .playlist(id) = queue.sourceContext?.source, QueueSnapshotValidator.isSafeMediaID(id) {
            playlistID = id
        } else {
            playlistID = nil
        }

        for (offset, entry) in queue.entries.enumerated() {
            if let rawMediaID = mediaIDForSong(entry.song),
               QueueSnapshotValidator.isSafeMediaID(rawMediaID)
            {
                let recordIndex = records.count
                if entry.id == currentID {
                    capturedCurrent = true
                } else if firstUpcomingRecordIndex == nil, offset > queue.index {
                    firstUpcomingRecordIndex = recordIndex
                }
                let position = playlistID == nil ? nil : queue.sourceContext?.positions[entry.id]
                records.append(EntryRecord(entryID: entry.id, mediaID: rawMediaID, playlistIndex: position))
            } else {
                skippedCount += 1
            }
        }

        guard !records.isEmpty else {
            return .notPersistable(skippedCount: skippedCount)
        }

        let selectedCurrentID: UUID
        let selectedPosition: Double

        if capturedCurrent {
            selectedCurrentID = currentID
            selectedPosition = queue.position.isFinite ? max(0, queue.position) : 0
        } else {
            // Prefer the first surviving upcoming entry; otherwise fall back to the last preceding entry.
            let fallbackRecordIndex = firstUpcomingRecordIndex ?? (records.count - 1)
            selectedCurrentID = records[fallbackRecordIndex].entryID
            selectedPosition = 0
        }

        let persistedOriginalOrder: [UUID]?
        let isShuffled: Bool
        if let originalOrder = queue.shuffleOriginalOrder {
            var retainedIDs = Set<UUID>()
            retainedIDs.reserveCapacity(records.count)
            for record in records {
                retainedIDs.insert(record.entryID)
            }
            var seen = Set<UUID>()
            seen.reserveCapacity(records.count)
            var filtered: [UUID] = []
            filtered.reserveCapacity(records.count)
            for id in originalOrder where retainedIDs.contains(id) && seen.insert(id).inserted {
                filtered.append(id)
            }
            for record in records where seen.insert(record.entryID).inserted {
                filtered.append(record.entryID)
            }
            persistedOriginalOrder = filtered
            isShuffled = true
        } else {
            persistedOriginalOrder = nil
            isShuffled = false
        }

        let snapshot = PersistedPlaybackQueueSnapshot(
            schemaVersion: Self.currentSchemaVersion,
            entries: records,
            playlistID: playlistID,
            currentEntryID: selectedCurrentID,
            positionSeconds: selectedPosition,
            finishedCurrentEntry: capturedCurrent && queue.finishedCurrentEntry,
            shuffleOriginalOrder: persistedOriginalOrder,
            preferences: PlaybackQueuePreferences(
                repeatMode: queue.repeatMode,
                isShuffled: isShuffled
            ),
            savedAt: savedAt
        )
        return .captured(snapshot, skippedCount: skippedCount)
    }

    /// Reconstructs a paused ``PlaybackQueue`` from this snapshot using a synchronous media-ID resolver.
    ///
    /// Missing tracks are skipped while preserving exact surviving occurrence IDs, duplicate
    /// occurrences, shuffle order, and exact fractional position whenever the active occurrence survives.
    public func restoreQueue(resolveSong: (String) -> Song?) -> QueueRestorationResult {
        do {
            try QueueSnapshotValidator.validate(self)
        } catch let error as QueueSnapshotValidationError {
            return .corrupt(error)
        } catch {
            return .corrupt(.unreadableJSON)
        }

        guard let originalCurrentOffset = entries.firstIndex(where: { $0.entryID == currentEntryID }) else {
            return .corrupt(.invalidCurrentEntry)
        }

        var resolvedCache: [String: Song?] = [:]
        var resolvedEntries: [PlaybackQueue.Entry] = []
        resolvedEntries.reserveCapacity(entries.count)
        var mediaIDsByEntryID: [PlaybackQueue.Entry.ID: String] = [:]
        mediaIDsByEntryID.reserveCapacity(entries.count)
        var exactCurrentIndex: Int?
        var firstUpcomingRecordIndex: Int?
        var missingCount = 0
        var playlistPositions: [UUID: Int] = [:]

        for (offset, record) in entries.enumerated() {
            let song: Song?
            if let cached = resolvedCache[record.mediaID] {
                song = cached
            } else {
                let fetched = resolveSong(record.mediaID)
                resolvedCache[record.mediaID] = fetched
                song = fetched
            }

            if let song {
                let resolvedIndex = resolvedEntries.count
                if record.entryID == currentEntryID {
                    exactCurrentIndex = resolvedIndex
                } else if firstUpcomingRecordIndex == nil, offset > originalCurrentOffset {
                    firstUpcomingRecordIndex = resolvedIndex
                }
                resolvedEntries.append(PlaybackQueue.Entry(id: record.entryID, song: song))
                if let position = record.playlistIndex, position >= 0 {
                    playlistPositions[record.entryID] = position
                }
                mediaIDsByEntryID[record.entryID] = record.mediaID
            } else {
                missingCount += 1
            }
        }

        guard !resolvedEntries.isEmpty else {
            return .noResolvableTracks(missingCount: missingCount)
        }

        let currentIndex: Int
        let restoredPosition: Double
        let currentTrackWasMissing: Bool

        if let exactCurrentIndex {
            currentIndex = exactCurrentIndex
            restoredPosition = positionSeconds
            currentTrackWasMissing = false
        } else {
            currentIndex = firstUpcomingRecordIndex ?? (resolvedEntries.count - 1)
            restoredPosition = 0
            currentTrackWasMissing = true
        }

        let restoredOriginalOrder: [PlaybackQueue.Entry.ID]? = shuffleOriginalOrder.map { original in
            var survivingIDs = Set<PlaybackQueue.Entry.ID>()
            survivingIDs.reserveCapacity(resolvedEntries.count)
            for entry in resolvedEntries {
                survivingIDs.insert(entry.id)
            }
            return original.filter { survivingIDs.contains($0) }
        }

        guard var queue = PlaybackQueue(
            restoredEntries: resolvedEntries,
            currentIndex: currentIndex,
            position: restoredPosition,
            finishedCurrentEntry: !currentTrackWasMissing && finishedCurrentEntry,
            repeatMode: preferences.repeatMode,
            shuffleOriginalOrder: restoredOriginalOrder
        ) else {
            return .corrupt(.invalidCurrentEntry)
        }

        if let playlistID, !playlistPositions.isEmpty {
            queue.sourceContext = PlaybackSourceContext(playlistID: playlistID, positions: playlistPositions)
        }

        return .restored(
            RestoredPlaybackQueue(
                queue: queue,
                mediaIDsByEntryID: mediaIDsByEntryID,
                preferences: PlaybackQueuePreferences(
                    repeatMode: queue.repeatMode,
                    isShuffled: queue.isShuffled
                ),
                missingTrackCount: missingCount,
                currentTrackWasMissing: currentTrackWasMissing,
                savedAt: savedAt
            )
        )
    }

    /// Reconstructs a paused ``PlaybackQueue`` using a pre-fetched map of `mediaID -> Song`.
    public func restoreQueue(resolvedSongsByMediaID: [String: Song]) -> QueueRestorationResult {
        restoreQueue { resolvedSongsByMediaID[$0] }
    }
}

/// Validates and serializes ``PersistedPlaybackQueueSnapshot`` payloads without allowing
/// tokens, credentials, URLs, or malformed state into persisted storage.
public enum QueueSnapshotValidator: Sendable {
    // Bound serialized data on both read and write. In-memory undo has no file size limit.
    public static let maxSnapshotByteCount = 16 * 1024 * 1024
    public static let maxMediaIDLength = 512

    private static let forbiddenSubstrings = [
        "://",
        "api_key",
        "apikey",
        "access_token",
        "x-emby-token",
        "x-mediabrowser-token",
        "authorization",
        "password",
        "passwd",
        "secret",
        "bearer ",
        "token=",
    ]

    private static let forbiddenPrefixes = [
        "http:",
        "https:",
        "file:",
        "ftp:",
        "data:",
        "/",
        "\\",
        "~/",
    ]

    private struct VersionEnvelope: Decodable {
        let v: Int
    }

    private static func isWhitespaceOrNewline(_ scalar: UnicodeScalar) -> Bool {
        let v = scalar.value
        if v < 0x80 {
            return v == 0x20 || (v >= 0x09 && v <= 0x0D)
        }
        return CharacterSet.whitespacesAndNewlines.contains(scalar)
    }

    /// Returns `true` only when `id` is a non-empty, compact, opaque media identifier
    /// containing no URLs, absolute filesystem paths, query strings, credentials, or tokens.
    public static func isSafeMediaID(_ id: String) -> Bool {
        guard !id.isEmpty, id.count <= maxMediaIDLength else { return false }

        let scalars = id.unicodeScalars
        if let first = scalars.first, isWhitespaceOrNewline(first) { return false }
        if let last = scalars.last, isWhitespaceOrNewline(last) { return false }

        var previousWasDot = false
        var needsLowercasing = false
        for scalar in scalars {
            let v = scalar.value
            if v < 0x80 {
                if v < 0x20 || v == 0x7F { return false }
                // Reject backslash, '?', '#', '@'
                if v == 0x5C || v == 0x3F || v == 0x23 || v == 0x40 { return false }
                if v == 0x2E { // '.'
                    if previousWasDot { return false }
                    previousWasDot = true
                } else {
                    previousWasDot = false
                }
                if v >= 0x41 && v <= 0x5A { needsLowercasing = true }
            } else {
                previousWasDot = false
                needsLowercasing = true
                if CharacterSet.controlCharacters.contains(scalar) || CharacterSet.newlines.contains(scalar) {
                    return false
                }
            }
        }

        let lower = needsLowercasing ? id.lowercased() : id
        for prefix in forbiddenPrefixes where lower.hasPrefix(prefix) {
            return false
        }
        for substring in forbiddenSubstrings where lower.contains(substring) {
            return false
        }

        return true
    }

    public static func validate(_ snapshot: PersistedPlaybackQueueSnapshot) throws {
        guard snapshot.schemaVersion == PersistedPlaybackQueueSnapshot.currentSchemaVersion else {
            throw QueueSnapshotValidationError.unsupportedSchemaVersion(snapshot.schemaVersion)
        }
        guard !snapshot.entries.isEmpty else {
            throw QueueSnapshotValidationError.emptyEntries
        }
        guard snapshot.positionSeconds.isFinite, snapshot.positionSeconds >= 0 else {
            throw QueueSnapshotValidationError.invalidPosition
        }
        guard snapshot.savedAt.timeIntervalSince1970.isFinite else {
            throw QueueSnapshotValidationError.unreadableJSON
        }

        var entryIDSet = Set<UUID>()
        if let id = snapshot.playlistID, !isSafeMediaID(id) {
            throw QueueSnapshotValidationError.unsafeOrEmptyMediaID
        }
        entryIDSet.reserveCapacity(snapshot.entries.count)
        for record in snapshot.entries {
            guard entryIDSet.insert(record.entryID).inserted else {
                throw QueueSnapshotValidationError.duplicateEntryIDs
            }
            guard isSafeMediaID(record.mediaID) else {
                throw QueueSnapshotValidationError.unsafeOrEmptyMediaID
            }
        }

        guard entryIDSet.contains(snapshot.currentEntryID) else {
            throw QueueSnapshotValidationError.invalidCurrentEntry
        }

        if snapshot.preferences.isShuffled {
            guard let order = snapshot.shuffleOriginalOrder,
                  order.count == snapshot.entries.count,
                  Set(order) == entryIDSet
            else {
                throw QueueSnapshotValidationError.inconsistentShuffleState
            }
        } else {
            guard snapshot.shuffleOriginalOrder == nil else {
                throw QueueSnapshotValidationError.inconsistentShuffleState
            }
        }
    }

    public static func encode(_ snapshot: PersistedPlaybackQueueSnapshot) throws -> Data {
        try validate(snapshot)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        let data = try encoder.encode(snapshot)
        guard data.count <= maxSnapshotByteCount else {
            throw QueueSnapshotValidationError.snapshotTooLarge
        }
        return data
    }

    public static func decode(from data: Data) throws -> PersistedPlaybackQueueSnapshot {
        guard data.count <= maxSnapshotByteCount else {
            throw QueueSnapshotValidationError.snapshotTooLarge
        }

        let decoder = JSONDecoder()
        let snapshot: PersistedPlaybackQueueSnapshot
        do {
            snapshot = try decoder.decode(PersistedPlaybackQueueSnapshot.self, from: data)
        } catch {
            if let envelope = try? decoder.decode(VersionEnvelope.self, from: data),
               envelope.v != PersistedPlaybackQueueSnapshot.currentSchemaVersion
            {
                throw QueueSnapshotValidationError.unsupportedSchemaVersion(envelope.v)
            }
            throw QueueSnapshotValidationError.unreadableJSON
        }

        try validate(snapshot)
        return snapshot
    }
}
