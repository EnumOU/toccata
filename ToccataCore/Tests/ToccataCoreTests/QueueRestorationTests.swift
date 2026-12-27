import Foundation
import os
import Testing
@testable import ToccataCore

private struct SplitMix64: RandomNumberGenerator {
    private var state: UInt64

    init(seed: UInt64) {
        self.state = seed
    }

    mutating func next() -> UInt64 {
        state &+= 0x9E37_79B9_7F4A_7C15
        var z = state
        z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
        z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
        return z ^ (z >> 31)
    }
}

private final class TestClock: Sendable {
    private let box: OSAllocatedUnfairLock<Date>

    init(_ start: Date = Date(timeIntervalSince1970: 1_760_000_000)) {
        box = OSAllocatedUnfairLock(initialState: start)
    }

    var now: Date {
        box.withLock { $0 }
    }

    func advance(by seconds: TimeInterval) {
        box.withLock { $0 = $0.addingTimeInterval(seconds) }
    }
}

private final class CountingStorage: PlaybackQueueStorage, Sendable {
    private struct State: Sendable {
        var backing: [QueuePersistenceScope: Data] = [:]
        var saveCount = 0
        var loadCount = 0
        var clearCount = 0
    }

    private let state = OSAllocatedUnfairLock(initialState: State())

    let failWrites = OSAllocatedUnfairLock(initialState: false)

    var saveCount: Int { state.withLock { $0.saveCount } }
    var loadCount: Int { state.withLock { $0.loadCount } }
    var clearCount: Int { state.withLock { $0.clearCount } }

    func loadData(for scope: QueuePersistenceScope) throws -> Data? {
        state.withLock {
            $0.loadCount += 1
            return $0.backing[scope]
        }
    }

    func saveData(_ data: Data, for scope: QueuePersistenceScope) throws {
        if failWrites.withLock({ $0 }) { throw CocoaError(.fileWriteOutOfSpace) }
        state.withLock {
            $0.saveCount += 1
            $0.backing[scope] = data
        }
    }

    func clear(for scope: QueuePersistenceScope) throws {
        state.withLock {
            $0.clearCount += 1
            _ = $0.backing.removeValue(forKey: scope)
        }
    }

    func clearAll() throws {
        state.withLock {
            $0.clearCount += 1
            $0.backing.removeAll()
        }
    }

    func injectRawData(_ data: Data, for scope: QueuePersistenceScope) {
        state.withLock { $0.backing[scope] = data }
    }
}

@Suite("Queue Operations, Restoration & Account Isolation")
struct QueueRestorationTests {

    private func makeSongs(
        count: Int = 6,
        albumID: String = "album-1",
        artist: String = "Toccata Ensemble"
    ) -> [Song] {
        let tracks = (1...count).map { number in
            Album.Track(
                number: number,
                title: "Track \(number)",
                duration: 180 + number * 10,
                exactDuration: Double(180 + number * 10) + 0.375,
                jellyfinID: "item-\(albumID)-\(number)",
                artist: artist
            )
        }
        let album = Album(id: albumID, artist: artist, title: "Suite \(albumID)", year: "2026", tracks: tracks)
        return album.songs
    }

    private func makeSession(
        serverID: String = "srv-1",
        userID: String = "user-a",
        url: String = "https://music-lan.example.invalid"
    ) throws -> JellyfinSession {
        JellyfinSession(
            serverAddress: try JellyfinServerAddress(rawString: url),
            serverID: serverID,
            serverName: "Test Jellyfin",
            serverVersion: "10.10.0",
            userID: userID,
            userName: userID,
            accessToken: "secret-token-\(userID)",
            deviceID: "device-1",
            deviceName: "Test Device"
        )
    }

    private func makeIsolatedTempDirectory() throws -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("toccata-issue10-tests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    // MARK: - Duplicate Entries & Independent Deletion with Shuffle

    @Test("Independent duplicate deletion while shuffled keeps surviving occurrences and original order intact")
    func independentDuplicateDeletionWithShuffle() throws {
        let songs = makeSongs(count: 5)
        let dupSong = songs[1]

        // Queue: [S0 (history), S1 (current), S2, S1 (dupA), S3, S1 (dupB), S4]
        var queue = PlaybackQueue(
            songs: [songs[0], dupSong, songs[2], dupSong, songs[3], dupSong, songs[4]],
            index: 1,
            position: 42.5
        )

        let historyEntry = queue.entries[0]
        let currentEntry = queue.entries[1]
        let dupA = queue.entries[3]
        let dupB = queue.entries[5]

        #expect(Set([currentEntry.id, dupA.id, dupB.id]).count == 3)
        #expect(currentEntry.song == dupA.song && dupA.song == dupB.song)

        // Shuffle upcoming with deterministic seed so order changes.
        var rng = SplitMix64(seed: 42)
        queue.toggleShuffle(using: &rng)
        #expect(queue.isShuffled)
        #expect(queue.entries[0].id == historyEntry.id)
        #expect(queue.currentEntry?.id == currentEntry.id)
        #expect(queue.position == 42.5)

        // Removing history or current entry IDs must be rejected safely.
        let removedHistory = queue.removeUpcoming(id: historyEntry.id)
        let removedCurrent = queue.removeUpcoming(id: currentEntry.id)
        #expect(removedHistory == nil)
        #expect(removedCurrent == nil)
        #expect(queue.entries.count == 7)

        // Delete ONLY dupA while shuffled.
        let removedOptional = queue.removeUpcoming(id: dupA.id)
        let removed = try #require(removedOptional)
        #expect(removed.id == dupA.id)
        #expect(queue.entry(withID: dupA.id) == nil)
        #expect(queue.entry(withID: currentEntry.id) != nil)
        #expect(queue.entry(withID: dupB.id) != nil)
        #expect(queue.shuffleOriginalOrder?.contains(dupA.id) == false)
        #expect(queue.shuffleOriginalOrder?.contains(dupB.id) == true)

        // Turn shuffle off: original relative order is restored, dupB survives, dupA stays gone.
        queue.toggleShuffle(using: &rng)
        #expect(!queue.isShuffled)
        #expect(queue.position == 42.5)
        #expect(queue.entries.map(\.id) == [
            historyEntry.id,
            currentEntry.id,
            queue.entries[2].id,
            queue.entries[3].id,
            dupB.id,
            queue.entries[5].id,
        ])
        #expect(queue.upcoming.map(\.song) == [songs[2], songs[3], dupSong, songs[4]])
    }

    @Test("Offset-based deletion and reordering target exact duplicate occurrence while shuffled")
    func offsetDeletionAndReorderingOfDuplicatesWithShuffle() throws {
        let songs = makeSongs(count: 4)
        let dupSong = songs[0]

        var queue = PlaybackQueue(songs: [songs[1], dupSong, songs[2], dupSong, songs[3]])
        let dupFirstID = queue.entries[1].id
        let dupSecondID = queue.entries[3].id

        var rng = SplitMix64(seed: 7)
        queue.toggleShuffle(using: &rng)

        // Move the first duplicate occurrence to top of Up Next.
        let movedFirstDup = queue.moveUpcoming(id: dupFirstID, toUpcomingOffset: 0)
        #expect(movedFirstDup)
        #expect(queue.upcoming.first?.id == dupFirstID)
        #expect(queue.upcoming.contains(where: { $0.id == dupSecondID }))

        // Remove the moved duplicate at upcoming offset 0; the second duplicate must remain.
        queue.removeUpcoming(atOffsets: IndexSet(integer: 0))
        #expect(queue.entry(withID: dupFirstID) == nil)
        #expect(queue.entry(withID: dupSecondID) != nil)

        // Also test direct moveUpcoming(fromOffsets:toOffset:) with valid & out-of-bounds offsets.
        let beforeMove = queue.upcoming.map(\.id)
        let movedToTail = try #require(beforeMove.first)
        var offsets = IndexSet(integer: 0)
        offsets.insert(beforeMove.count)
        queue.moveUpcoming(fromOffsets: offsets, toOffset: beforeMove.count)
        #expect(queue.upcoming.last?.id == movedToTail)

        // Unshuffle restores only surviving occurrences without resurrecting deleted offset.
        queue.toggleShuffle(using: &rng)
        #expect(queue.entry(withID: dupFirstID) == nil)
        #expect(queue.entry(withID: dupSecondID) != nil)
        #expect(queue.upcoming.last?.id == movedToTail)
    }

    @Test("Shuffled moves and enqueue placement survive a paused restore after advancing to a duplicate")
    func shuffledEditsSurvivePausedRestore() throws {
        let songs = makeSongs(count: 4)
        let history = PlaybackQueue.Entry(song: songs[0])
        let first = PlaybackQueue.Entry(song: songs[1])
        let removed = PlaybackQueue.Entry(song: songs[0])
        let current = PlaybackQueue.Entry(song: songs[0])
        let last = PlaybackQueue.Entry(song: songs[2])
        let moved = PlaybackQueue.Entry(song: songs[3])
        // The current duplicate appears after an unplayed entry in the unshuffled order.
        let original = [history, first, removed, current, last, moved]
        var queue = try #require(PlaybackQueue(
            restoredEntries: [history, current, moved, removed, first, last],
            currentIndex: 1,
            position: 23.375,
            repeatMode: .all,
            shuffleOriginalOrder: original.map(\.id)
        ))
        #expect(queue.removeUpcoming(id: removed.id) == removed)
        let movedToMiddle = queue.moveUpcoming(id: moved.id, toUpcomingOffset: 1)
        #expect(movedToMiddle)
        #expect(queue.upcoming.map(\.id) == [first.id, moved.id, last.id])
        let remainingIDs = Set(queue.upcoming.map(\.id))
        #expect(queue.shuffleOriginalOrder?.filter { remainingIDs.contains($0) } == [first.id, moved.id, last.id])
        let movedToTop = queue.moveUpcoming(id: last.id, toUpcomingOffset: 0)
        #expect(movedToTop)
        #expect(queue.upcoming.map(\.id) == [last.id, first.id, moved.id])
        let next = queue.playNext([songs[0]])
        let later = queue.playLater([songs[0]])

        let store = PlaybackQueueStore(storage: InMemoryPlaybackQueueStorage())
        _ = try store.save(queue, for: .local, mediaIDForSong: { $0.id })
        let songsByID = Dictionary(uniqueKeysWithValues: songs.map { ($0.id, $0) })
        let result = store.restore(for: .local) { songsByID[$0] }
        guard case let .restored(restored) = result else {
            Issue.record("Expected edited queue to restore")
            return
        }
        var restoredQueue = restored.queue
        let expected = next + [last.id, first.id, moved.id] + later
        #expect(restoredQueue.upcoming.map(\.id) == expected)
        #expect(restoredQueue.currentEntry?.id == current.id)
        #expect(restoredQueue.history.map(\.id) == [history.id])
        #expect(restoredQueue.position == 23.375)
        #expect(!restoredQueue.isPlaying)
        #expect(restoredQueue.repeatMode == .all)
        var rng = SplitMix64(seed: 40)
        restoredQueue.toggleShuffle(using: &rng)
        #expect(restoredQueue.upcoming.map(\.id) == expected)
        restoredQueue.toggleShuffle(using: &rng)
        restoredQueue.toggleShuffle(using: &rng)
        #expect(restoredQueue.upcoming.map(\.id) == expected)
        restoredQueue.jump(to: history.id)
        #expect(restoredQueue.currentEntry?.id == history.id)
        #expect(restoredQueue.currentEntry?.song == current.song)
        #expect(restoredQueue.isPlaying && restoredQueue.position == 0)
    }

    // MARK: - Play Next & Play Later

    @Test("Play Next stacks ahead of Up Next and Play Later appends to tail across shuffle")
    func playNextAndPlayLaterWithShuffle() {
        let songs = makeSongs(count: 6)
        var queue = PlaybackQueue(songs: [songs[0], songs[1], songs[2]], index: 0, position: 15)

        // Empty enqueue is a no-op.
        let emptyNext = queue.playNext([])
        let emptyLater = queue.playLater([])
        #expect(emptyNext.isEmpty)
        #expect(emptyLater.isEmpty)

        // Play Next batch A, then Play Next batch B: B precedes A, both precede existing upcoming.
        let batchA = queue.playNext([songs[3], songs[4]])
        let batchB = queue.playNext([songs[5]])
        let tail = queue.playLater([songs[0]]) // duplicate of current

        #expect(batchA.count == 2 && batchB.count == 1 && tail.count == 1)
        #expect(queue.position == 15)
        #expect(queue.upcoming.map(\.id) == batchB + batchA + [queue.entries[4].id, queue.entries[5].id] + tail)
        #expect(queue.upcoming.map(\.song) == [songs[5], songs[3], songs[4], songs[1], songs[2], songs[0]])

        // Repeat Play Next & Play Later while shuffled and verify unshuffle preserves placements.
        var rng = SplitMix64(seed: 99)
        queue.toggleShuffle(using: &rng)
        let nextWhileShuffled = queue.playNext([songs[4]])
        let laterWhileShuffled = queue.playLater([songs[3]])

        #expect(queue.upcoming.first?.id == nextWhileShuffled[0])
        #expect(queue.upcoming.last?.id == laterWhileShuffled[0])

        queue.toggleShuffle(using: &rng)
        #expect(queue.upcoming.first?.id == nextWhileShuffled[0])
        #expect(queue.upcoming.last?.id == laterWhileShuffled[0])
    }

    // MARK: - Artist's Top Songs

    @Test("Artist top songs rank by play count and apply all queue actions with limits")
    func artistTopSongsCatalogAndQueueActions() {
        let syncedTracks = [
            SyncedTrack(
                track: JellyfinTrack(id: "t1", title: "Prelude", artist: "Clara", albumID: "a1", albumTitle: "Works", trackNumber: 1, durationSeconds: 120),
                isFavorite: false,
                playCount: 2
            ),
            SyncedTrack(
                track: JellyfinTrack(id: "t2", title: "Nocturne", artist: "Clara", albumID: "a1", albumTitle: "Works", trackNumber: 2, durationSeconds: 210),
                isFavorite: true,
                playCount: 15
            ),
            SyncedTrack(
                track: JellyfinTrack(id: "t3", title: "Etude", artist: "clara", albumID: "a1", albumTitle: "Works", trackNumber: 3, durationSeconds: 165),
                isFavorite: false,
                playCount: 15
            ),
            SyncedTrack(
                track: JellyfinTrack(id: "t4", title: "Coda", artist: "Clara", albumID: "a1", albumTitle: "Works", trackNumber: 4, durationSeconds: 95),
                isFavorite: false,
                playCount: 0
            ),
            SyncedTrack(
                track: JellyfinTrack(id: "other", title: "Unrelated", artist: "Other Artist", albumID: "a2", albumTitle: "Other", trackNumber: 1, durationSeconds: 180),
                isFavorite: false,
                playCount: 99
            ),
        ]
        let catalog = PlaybackCatalog(tracks: syncedTracks, playlists: [])

        // Case-insensitive artist filter; ties preserve library order.
        let topAll = catalog.topSongs(by: "CLARA")
        #expect(topAll.map(\.title) == ["Nocturne", "Etude", "Prelude", "Coda"])
        #expect(catalog.topSongs(by: "Clara", limit: 2).map(\.title) == ["Nocturne", "Etude"])
        #expect(catalog.topSongs(by: "Clara", limit: 0).isEmpty)
        #expect(catalog.topSongs(by: "Unknown").isEmpty)

        // Exercise PlaybackQueue top-track actions.
        let otherSong = catalog.topSongs(by: "Other Artist")[0]
        var queue = PlaybackQueue(songs: [otherSong], position: 30)

        // playNext with limit 2
        let nextIDs = queue.applyTopTracks(topAll, action: .playNext, limit: 2)
        #expect(nextIDs.count == 2)
        #expect(queue.current?.title == "Unrelated")
        #expect(queue.position == 30)
        #expect(queue.upcoming.map(\.song.title) == ["Nocturne", "Etude"])

        // playLater with limit 1
        let laterIDs = queue.applyTopTracks(topAll, action: .playLater, limit: 1)
        #expect(laterIDs.count == 1)
        #expect(queue.upcoming.map(\.song.title) == ["Nocturne", "Etude", "Nocturne"])

        // play replaces queue in ranked order and starts playing
        let playedIDs = queue.applyTopTracks(topAll, action: .play, limit: 3)
        #expect(playedIDs.count == 3)
        #expect(queue.isPlaying)
        #expect(!queue.isShuffled)
        #expect(queue.index == 0 && queue.position == 0)
        #expect(queue.entries.map(\.song.title) == ["Nocturne", "Etude", "Prelude"])

        // shuffle replaces queue deterministically and can unshuffle back to ranked order
        var rng = SplitMix64(seed: 1234)
        let shuffledIDs = queue.applyTopTracks(topAll, action: .shuffle, limit: 4, using: &rng)
        #expect(shuffledIDs.count == 4)
        #expect(queue.isPlaying && queue.isShuffled)
        #expect(Set(queue.entries.map(\.song.title)) == Set(["Nocturne", "Etude", "Prelude", "Coda"]))
        // Unshuffling restores ranked order for remaining upcoming entries.
        let currentTitle = queue.current?.title
        queue.toggleShuffle(using: &rng)
        #expect(!queue.isShuffled)
        #expect(queue.upcoming.map(\.song.title) == ["Nocturne", "Etude", "Prelude", "Coda"].filter { $0 != currentTitle })

        // Limit <= 0 or empty input does not disturb existing queue.
        let snapshotBeforeNoOp = queue
        let zeroLimitIDs = queue.applyTopTracks(topAll, action: .play, limit: 0)
        let emptyTopIDs = queue.applyTopTracks([], action: .playNext)
        #expect(zeroLimitIDs.isEmpty)
        #expect(emptyTopIDs.isEmpty)
        #expect(queue == snapshotBeforeNoOp)
    }

    // MARK: - Clear Upcoming

    @Test("Clear removes all upcoming entries, preserves current/history/position, and keeps shuffle valid")
    func clearUpcomingPreservesCurrentAndShuffleConsistency() throws {
        let songs = makeSongs(count: 5)
        var queue = PlaybackQueue(songs: songs, index: 1, position: 64.25)
        queue.togglePlayback()
        var rng = SplitMix64(seed: 55)
        queue.toggleShuffle(using: &rng)

        let historyID = queue.entries[0].id
        let currentID = try #require(queue.currentEntry).id
        #expect(queue.upcoming.count == 3)

        queue.clearUpcoming()
        #expect(queue.upcoming.isEmpty)
        #expect(queue.entries.map(\.id) == [historyID, currentID])
        #expect(queue.index == 1)
        #expect(queue.position == 64.25)
        #expect(queue.isPlaying)
        #expect(queue.isShuffled)
        #expect(queue.shuffleOriginalOrder == [historyID, currentID])

        // Snapshot of cleared shuffled queue must still validate cleanly.
        let capture = PersistedPlaybackQueueSnapshot.capture(from: queue) { $0.id }
        guard case let .captured(snapshot, _) = capture else {
            Issue.record("Expected valid snapshot after clearUpcoming while shuffled")
            return
        }
        try QueueSnapshotValidator.validate(snapshot)

        // Second clear is a safe no-op.
        queue.clearUpcoming()
        #expect(queue.entries.map(\.id) == [historyID, currentID])
    }

    // MARK: - Replay After End

    @Test("Reaching queue end enters isAtEnd and restarts from index 0 via togglePlayback, resume, or replay")
    func replayAfterQueueEnd() {
        let songs = makeSongs(count: 3)
        var queue = PlaybackQueue(songs: songs)
        queue.togglePlayback()
        #expect(queue.isPlaying && !queue.isAtEnd)

        // Advance to final track and finish via tick().
        queue.next()
        queue.next()
        #expect(queue.index == 2 && queue.upcoming.isEmpty)
        queue.seek(to: songs[2].duration - 0.5)
        queue.tick()

        #expect(!queue.isPlaying)
        #expect(queue.isAtEnd)
        #expect(queue.index == 2)
        #expect(queue.position == songs[2].duration)

        // togglePlayback() replays from index 0 at position 0.
        queue.togglePlayback()
        #expect(queue.isPlaying)
        #expect(!queue.isAtEnd)
        #expect(queue.index == 0)
        #expect(queue.position == 0)

        // Reach end again via next() from final track, then verify resume().
        queue.jump(to: queue.entries[2].id)
        queue.next()
        #expect(queue.isAtEnd && !queue.isPlaying)

        queue.resume()
        #expect(queue.isPlaying && !queue.isAtEnd && queue.index == 0 && queue.position == 0)

        // Explicit replay() restarts from middle of queue.
        queue.jump(to: queue.entries[1].id)
        queue.seek(to: 55)
        queue.pause()
        queue.replay()
        #expect(queue.isPlaying && queue.index == 0 && queue.position == 0)
    }

    @Test("Repeat one keeps the final occurrence and repeat all wraps to the first occurrence")
    func repeatPlaybackAtEndWithDuplicates() {
        let song = makeSongs(count: 1)[0]
        var queue = PlaybackQueue(songs: [song, song])
        let first = queue.entries[0].id
        let last = queue.entries[1].id
        queue.jump(to: last)
        queue.repeatMode = .one
        queue.seek(to: song.duration - 0.375)
        queue.tick()
        #expect(queue.currentEntry?.id == last)
        #expect(queue.isPlaying && !queue.isAtEnd && queue.position == 0)

        queue.repeatMode = .all
        queue.seek(to: song.duration - 0.375)
        queue.tick()
        #expect(queue.currentEntry?.id == first)
        #expect(queue.isPlaying && !queue.isAtEnd && queue.position == 0)
    }

    // MARK: - Snapshot Order, Exact Fractional Position & Resume Paused with No Play

    @Test("File-backed snapshot preserves exact order, duplicates, shuffle, repeat, fractional position, and restores paused")
    func snapshotRoundTripPreservesOrderPositionAndResumesPaused() throws {
        let tempDir = try makeIsolatedTempDirectory()
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let songs = makeSongs(count: 4)
        let dupSong = songs[1]

        // Active queue has duplicate entries and currentEntry is the SECOND occurrence of dupSong.
        var queue = PlaybackQueue(
            songs: [songs[0], dupSong, songs[2], dupSong, songs[3]],
            index: 3,
            position: 123.4567
        )
        queue.repeatMode = .all
        queue.togglePlayback()
        var rng = SplitMix64(seed: 314159)
        queue.toggleShuffle(using: &rng)
        #expect(queue.isPlaying)
        #expect(queue.isShuffled)

        let expectedEntryIDs = queue.entries.map(\.id)
        let expectedCurrentID = try #require(queue.currentEntry).id
        let expectedOriginalOrder = queue.shuffleOriginalOrder

        let session = try makeSession()
        let scope = QueuePersistenceScope(session: session)
        let epochTracker = SessionEpochTracker()
        let token = epochTracker.activate(scope: AccountScope(session: session))
        let storage = FilePlaybackQueueStorage(directory: tempDir)
        let store = PlaybackQueueStore(storage: storage, epochTracker: epochTracker)

        let saveOutcome = try store.save(queue, for: scope, token: token) { song in
            song.track.jellyfinID.map { "jf:\($0)" }
        }
        guard case let .saved(snapshot, skippedCount) = saveOutcome else {
            Issue.record("Expected snapshot to save cleanly")
            return
        }
        #expect(skippedCount == 0)
        #expect(snapshot.entries.count == 5)
        #expect(snapshot.currentEntryID == expectedCurrentID)
        #expect(snapshot.positionSeconds == 123.4567)

        // Verify persisted JSON on disk contains no tokens, server URLs, or credentials.
        let persistedData = try #require(try storage.loadData(for: scope))
        let persistedText = String(decoding: persistedData, as: UTF8.self)
        #expect(!persistedText.contains(session.accessToken))
        #expect(!persistedText.contains("music-lan.example.invalid"))
        #expect(!persistedText.contains("https://"))

        // Simulate app relaunch with a new store instance reading from the same directory.
        let relaunchedTracker = SessionEpochTracker()
        let relaunchedToken = relaunchedTracker.activate(scope: AccountScope(session: session))
        let relaunchedStore = PlaybackQueueStore(
            storage: FilePlaybackQueueStorage(directory: tempDir),
            epochTracker: relaunchedTracker
        )
        let songsByMediaID = Dictionary(uniqueKeysWithValues: songs.compactMap { song in
            song.track.jellyfinID.map { ("jf:\($0)", song) }
        })

        let restoreResult = relaunchedStore.restore(for: scope, token: relaunchedToken) { mediaID in
            songsByMediaID[mediaID]
        }
        guard case let .restored(restored) = restoreResult else {
            Issue.record("Expected restored queue after relaunch, got \(restoreResult)")
            return
        }

        // Critical: restored queue is ALWAYS paused with no play triggered!
        #expect(restored.queue.isPlaying == false)
        #expect(restored.queue.entries.map(\.id) == expectedEntryIDs)
        #expect(restored.queue.currentEntry?.id == expectedCurrentID)
        #expect(restored.queue.index == 3)
        #expect(restored.queue.position == 123.4567)
        #expect(restored.queue.repeatMode == .all)
        #expect(restored.queue.isShuffled == true)
        #expect(restored.queue.shuffleOriginalOrder == expectedOriginalOrder)
        #expect(restored.missingTrackCount == 0)
        #expect(!restored.currentTrackWasMissing)

        // Toggling shuffle off on restored queue recovers the exact pre-shuffle order.
        var restoredQueue = restored.queue
        restoredQueue.toggleShuffle(using: &rng)
        #expect(!restoredQueue.isShuffled)
        #expect(restoredQueue.entries.map(\.song) == [songs[0], dupSong, songs[2], dupSong, songs[3]])
        #expect(restoredQueue.isPlaying == false)
    }

    @Test("Restoring with missing tracks skips deleted items and falls back cleanly when active track is missing")
    func restoreHandlesMissingAndUnpersistableTracks() throws {
        let songs = makeSongs(count: 4)
        var queue = PlaybackQueue(songs: songs, index: 1, position: 77.25)
        queue.togglePlayback()

        let store = PlaybackQueueStore(storage: KeyValuePlaybackQueueStorage(store: InMemoryAccountKeyValueStore()))
        _ = try store.save(queue, for: .local) { song in
            song.track.jellyfinID.map { "jf:\($0)" }
        }

        // Case 1: Upcoming track missing, active track survives -> exact fractional position kept.
        let partialMap: [String: Song] = [
            "jf:item-album-1-1": songs[0],
            "jf:item-album-1-2": songs[1],
            "jf:item-album-1-4": songs[3],
        ]
        if case let .restored(restored) = store.restore(for: .local, resolveSong: { partialMap[$0] }) {
            #expect(!restored.queue.isPlaying)
            #expect(restored.missingTrackCount == 1)
            #expect(!restored.currentTrackWasMissing)
            #expect(restored.queue.current == songs[1])
            #expect(restored.queue.position == 77.25)
            #expect(restored.queue.entries.map(\.song) == [songs[0], songs[1], songs[3]])
        } else {
            Issue.record("Expected partial restore to succeed")
        }

        // Case 2: Active track missing -> falls back to first surviving upcoming track at position 0.
        let activeMissingMap: [String: Song] = [
            "jf:item-album-1-1": songs[0],
            "jf:item-album-1-3": songs[2],
        ]
        if case let .restored(restored) = store.restore(for: .local, resolveSong: { activeMissingMap[$0] }) {
            #expect(!restored.queue.isPlaying)
            #expect(restored.currentTrackWasMissing)
            #expect(restored.missingTrackCount == 2)
            #expect(restored.queue.current == songs[2])
            #expect(restored.queue.position == 0)
        } else {
            Issue.record("Expected fallback restore when active track is missing")
        }

        // Case 3: Active and all upcoming missing -> falls back to last preceding surviving track at position 0.
        let onlyHistoryMap: [String: Song] = ["jf:item-album-1-1": songs[0]]
        if case let .restored(restored) = store.restore(for: .local, resolveSong: { onlyHistoryMap[$0] }) {
            #expect(!restored.queue.isPlaying)
            #expect(restored.currentTrackWasMissing)
            #expect(restored.queue.current == songs[0])
            #expect(restored.queue.position == 0)
        } else {
            Issue.record("Expected fallback to preceding track")
        }

        // Case 4: No tracks resolvable -> .noResolvableTracks.
        let noneResult = store.restore(for: .local) { _ in nil }
        #expect(noneResult == .noResolvableTracks(missingCount: 4))

        // Case 5: Saving non-persistable local-file-only queue with clearIfNotPersistable clears storage.
        let clearOutcome = try store.save(queue, for: .local, clearIfNotPersistable: true) { _ in nil }
        #expect(clearOutcome == .notPersistable(skippedCount: 4))
        #expect(store.loadSnapshot(for: .local) == .empty)
    }

    @Test("Reordered Jellyfin album tracks resolve by opaque server ID without shifting to wrong song")
    func reorderedServerTracksResolveByOpaqueMediaID() throws {
        let original = PlaybackCatalog(
            tracks: [
                SyncedTrack(track: JellyfinTrack(id: "jf-a", title: "Alpha", artist: "A", albumID: "alb", albumTitle: "Alb", trackNumber: 1, durationSeconds: 200)),
                SyncedTrack(track: JellyfinTrack(id: "jf-b", title: "Beta", artist: "A", albumID: "alb", albumTitle: "Alb", trackNumber: 2, durationSeconds: 210)),
            ],
            playlists: []
        )
        let queue = PlaybackQueue(songs: original.library.songs, index: 0, position: 51.5)
        let store = PlaybackQueueStore(storage: InMemoryPlaybackQueueStorage())
        _ = try store.save(queue, for: .local) { song in
            song.track.jellyfinID.map { "jf:\($0)" }
        }

        // Server reorders track numbers before relaunch.
        let reordered = PlaybackCatalog(
            tracks: [
                SyncedTrack(track: JellyfinTrack(id: "jf-b", title: "Beta", artist: "A", albumID: "alb", albumTitle: "Alb", trackNumber: 1, durationSeconds: 210)),
                SyncedTrack(track: JellyfinTrack(id: "jf-a", title: "Alpha", artist: "A", albumID: "alb", albumTitle: "Alb", trackNumber: 2, durationSeconds: 200)),
            ],
            playlists: []
        )

        let result = store.restore(for: .local) { mediaID in
            guard mediaID.hasPrefix("jf:") else { return nil }
            return reordered.songsByItemID[String(mediaID.dropFirst(3))]
        }
        guard case let .restored(restored) = result else {
            Issue.record("Expected restored queue after server reorder")
            return
        }
        #expect(restored.queue.current?.title == "Alpha")
        #expect(restored.queue.position == 51.5)
        #expect(!restored.queue.isPlaying)
    }

    // MARK: - Expired Accounts, Isolation & Address Switching

    @Test("Expired account tokens cannot save, restore, or resurrect state across sign-out and account switch")
    func expiredAccountsAndCrossAccountIsolation() async throws {
        let songsA = makeSongs(count: 3, albumID: "alb-a", artist: "Artist A")
        let songsB = makeSongs(count: 3, albumID: "alb-b", artist: "Artist B")
        let epochTracker = SessionEpochTracker()
        let storage = InMemoryPlaybackQueueStorage()
        let store = PlaybackQueueStore(storage: storage, epochTracker: epochTracker)

        let scopeA = AccountScope(serverID: "srv-1", userID: "alice")
        let scopeB = AccountScope(serverID: "srv-1", userID: "bob")
        let tokenA1 = epochTracker.activate(scope: scopeA)

        // Account A saves its queue.
        let queueA = PlaybackQueue(songs: songsA, index: 1, position: 33.5)
        let savedA = try store.save(queueA, for: scopeA, token: tokenA1) { $0.track.jellyfinID.map { "jf:\($0)" } }
        guard case .saved = savedA else {
            Issue.record("Expected Account A save to succeed")
            return
        }

        // Account A signs out: epoch invalidated.
        epochTracker.invalidateCurrentSession()

        // Expired tokenA1 is rejected for save and all restore overloads.
        let lateSave = try store.save(queueA, for: scopeA, token: tokenA1) { $0.track.jellyfinID.map { "jf:\($0)" } }
        #expect(lateSave == .droppedStaleSession)
        let lateNilTokenSave = try store.save(queueA, for: scopeA, token: nil) { $0.track.jellyfinID.map { "jf:\($0)" } }
        #expect(lateNilTokenSave == .droppedStaleSession)

        #expect(store.restore(for: scopeA, token: tokenA1, resolveSong: { _ in songsA[0] }) == .droppedStaleSession)
        #expect(store.restore(for: scopeA, token: nil, resolveSong: { _ in songsA[0] }) == .droppedStaleSession)

        let asyncSingleDropped = await store.restore(for: scopeA, token: tokenA1) { _ async -> Song? in songsA[0] }
        #expect(asyncSingleDropped == .droppedStaleSession)

        let asyncBatchDropped = await store.restore(for: scopeA, token: tokenA1) { _ async throws -> [String: Song] in [:] }
        #expect(asyncBatchDropped == .droppedStaleSession)

        // Account B signs in: strictly isolated from Account A even if A's data wasn't purged yet.
        let tokenB = epochTracker.activate(scope: scopeB)
        #expect(store.restore(for: scopeB, token: tokenB, resolveSong: { _ in songsB[0] }) == .empty)

        // Cross-scope token mismatches are rejected.
        #expect(try store.save(queueA, for: scopeA, token: tokenB) { $0.id } == .droppedStaleSession)
        #expect(try store.save(queueA, for: .local, token: tokenB) { $0.id } == .droppedStaleSession)
        #expect(store.restore(for: scopeA, token: tokenB, resolveSong: { _ in songsA[0] }) == .droppedStaleSession)

        // In-flight async restore for Account B that expires mid-resolution drops safely.
        let queueB = PlaybackQueue(songs: songsB, index: 0, position: 12)
        _ = try store.save(queueB, for: scopeB, token: tokenB) { $0.track.jellyfinID.map { "jf:\($0)" } }
        let midFlightResult = await store.restore(for: scopeB, token: tokenB) { _ async throws -> [String: Song] in
            epochTracker.invalidateCurrentSession()
            return Dictionary(uniqueKeysWithValues: songsB.compactMap { s in s.track.jellyfinID.map { ("jf:\($0)", s) } })
        }
        #expect(midFlightResult == .droppedStaleSession)

        // Clear Account A on sign-out, then re-activate Account A with a fresh epoch.
        try store.clear(for: scopeA)
        let tokenA2 = epochTracker.activate(scope: scopeA)
        #expect(try store.save(queueA, for: scopeA, token: tokenA1) { $0.id } == .droppedStaleSession) // old epoch stays expired
        #expect(store.restore(for: scopeA, token: tokenA2, resolveSong: { _ in songsA[0] }) == .empty)
    }

    @Test("Alternate server addresses for the same account share one queue scope")
    func alternateServerAddressesShareQueueScope() throws {
        let lan = try makeSession(serverID: "srv-home", userID: "alice", url: "http://192.168.1.50:8096")
        let wan = try makeSession(serverID: "srv-home", userID: "alice", url: "https://music.example.invalid/jf")
        let lanScope = QueuePersistenceScope(session: lan)
        let wanScope = QueuePersistenceScope(session: wan)

        #expect(lanScope == wanScope)
        #expect(lanScope.storageKey == wanScope.storageKey)
        #expect(!lanScope.description.contains("alice"))
        #expect(!lanScope.description.contains("srv-home"))
    }

    // MARK: - Validation, Security & Corruption Resilience

    @Test("Validator rejects unsafe media IDs, tokens, URLs, corrupt payloads, and unsupported versions")
    func validatorSecurityAndCorruptionPurge() throws {
        // Safe opaque IDs
        #expect(QueueSnapshotValidator.isSafeMediaID("jf:0123456789abcdef"))
        #expect(QueueSnapshotValidator.isSafeMediaID("fixture:continuous-part-1"))
        #expect(QueueSnapshotValidator.isSafeMediaID("item_42-A"))

        // Unsafe URLs, paths, credentials, whitespace, control chars
        let unsafeIDs = [
            "",
            " jf:abc",
            "jf:abc\n",
            "https://server.example/Audio/123",
            "http://192.168.1.10/item",
            "file:///Users/test/song.flac",
            "/Users/test/song.flac",
            "~/Music/song.flac",
            "../etc/passwd",
            "jf:123?api_key=secret",
            "jf:123#frag",
            "user@host",
            "x-emby-token-abc",
            "Bearer abcdef",
            "token=12345",
            "password123",
            "abc\u{0000}def",
            String(repeating: "a", count: QueueSnapshotValidator.maxMediaIDLength + 1),
        ]
        for bad in unsafeIDs {
            #expect(!QueueSnapshotValidator.isSafeMediaID(bad), "Expected \(bad.debugDescription) to be rejected")
        }

        // Unsupported schema version returns .unsupportedSchemaVersion and purges corrupt file.
        let storage = CountingStorage()
        let store = PlaybackQueueStore(storage: storage)
        storage.injectRawData(Data(#"{"v":99,"futureField":true}"#.utf8), for: .local)
        let versionResult = store.loadSnapshot(for: .local, purgeCorruptData: true)
        #expect(versionResult == .corrupt(.unsupportedSchemaVersion(99)))
        #expect(store.loadSnapshot(for: .local) == .empty)

        // Malformed JSON purges cleanly without throwing.
        storage.injectRawData(Data("{not-json".utf8), for: .local)
        #expect(store.loadSnapshot(for: .local, purgeCorruptData: true) == .corrupt(.unreadableJSON))
        #expect(store.loadSnapshot(for: .local) == .empty)

        // Inconsistent shuffle state is rejected.
        let id1 = UUID()
        let badShuffle = PersistedPlaybackQueueSnapshot(
            entries: [.init(entryID: id1, mediaID: "jf:1")],
            currentEntryID: id1,
            positionSeconds: 10,
            shuffleOriginalOrder: nil,
            preferences: PlaybackQueuePreferences(repeatMode: .off, isShuffled: true)
        )
        #expect(throws: QueueSnapshotValidationError.inconsistentShuffleState) {
            try QueueSnapshotValidator.validate(badShuffle)
        }
    }

    // MARK: - Coordinator Throttling & Large-Queue Performance

    @Test
    func largeShuffledQueueSurvivesPersistenceAndUndo() throws {
        let song = makeSongs(count: 1)[0]
        var queue = PlaybackQueue(songs: Array(repeating: song, count: 50_001))
        queue.toggleShuffle()
        let store = PlaybackQueueStore(storage: InMemoryPlaybackQueueStorage())
        try store.save(queue, for: .local) { _ in "jf:track" }
        guard case let .restored(result) = store.restore(for: .local, resolveSong: { _ in song }) else {
            Issue.record("Large queue failed to restore")
            return
        }
        let matches = result.queue == queue
        #expect(matches)

        let account = UUID()
        let now = ContinuousClock.now
        let offer = try #require(PlaybackQueueUndo(
            action: .replace, queue: queue, accountGeneration: account, now: now
        ) { _ in "jf:track" })
        let restored = offer.restore(into: PlaybackQueue(songs: [song]), accountGeneration: account, now: now) { _ in song }
        let undoMatches = restored == queue
        #expect(undoMatches)
    }

    @Test("Restoration accepts positions beyond the catalog but rejects unrepresentable offsets")
    func restoredPositionBounds() throws {
        let queue = PlaybackQueue(songs: makeSongs())
        let beyondCatalog = try #require(queue.current).duration + 25
        for position in [beyondCatalog, Double.greatestFiniteMagnitude] {
            let restored = try #require(PlaybackQueue(
                restoredEntries: queue.entries, currentIndex: 0, position: position
            ))
            #expect(restored.position == (position == beyondCatalog ? beyondCatalog : 0))
        }
    }

    @MainActor
    @Test("Serial saves capture off main and persist skips and seeks without rewriting the queue")
    func asynchronousCursorSaves() throws {
        let directory = try makeIsolatedTempDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let storage = FilePlaybackQueueStorage(directory: directory)
        let store = PlaybackQueueStore(storage: storage)
        let coordinator = PlaybackQueuePersistenceCoordinator(store: store)
        var queue = PlaybackQueue(songs: makeSongs())
        let captures = OSAllocatedUnfairLock(initialState: 0)
        let resolve: @Sendable (Song) -> String? = { song in
            #expect(!Thread.isMainThread)
            captures.withLock { $0 += 1 }
            return song.id
        }
        coordinator.enqueue(queue, for: .local, mediaIDForSong: resolve)
        coordinator.waitForPendingWrites()
        let original = try #require(try storage.loadData(for: .local))
        queue.next()
        coordinator.enqueue(queue, for: .local, mediaIDForSong: resolve)
        queue.seek(to: 13.25)
        coordinator.enqueue(queue, for: .local, mediaIDForSong: resolve)
        queue.seek(to: 13.5)
        coordinator.enqueue(queue, for: .local, mediaIDForSong: resolve)
        coordinator.waitForPendingWrites()
        #expect(captures.withLock { $0 } == queue.entries.count)
        #expect(try storage.loadData(for: .local) == original)
        let relaunched = PlaybackQueueStore(storage: FilePlaybackQueueStorage(directory: directory))
        guard case let .loaded(snapshot) = relaunched.loadSnapshot(for: .local) else {
            Issue.record("Missing persisted queue")
            return
        }
        #expect(snapshot.currentEntryID == queue.currentEntry?.id)
        #expect(snapshot.positionSeconds == 13.5)

        queue.remove(queue.entries.last!.id)
        queue.seek(to: 4)
        coordinator.enqueue(queue, for: .local, mediaIDForSong: resolve)
        coordinator.waitForPendingWrites()
        guard case let .loaded(edited) = relaunched.loadSnapshot(for: .local) else {
            Issue.record("Missing edited queue")
            return
        }
        #expect(edited.entries.count == queue.entries.count)
        #expect(edited.positionSeconds == 4)
        queue.seek(to: 9)
        coordinator.enqueue(queue, for: .local, mediaIDForSong: resolve)
        try coordinator.clear(for: .local)
        #expect(try FileManager.default.contentsOfDirectory(atPath: directory.path).isEmpty)
    }

    @Test(arguments: [false, true])
    func replayAfterRelaunch(useCursor: Bool) throws {
        let directory = try makeIsolatedTempDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = PlaybackQueueStore(storage: FilePlaybackQueueStorage(directory: directory))
        let coordinator = PlaybackQueuePersistenceCoordinator(store: store)
        let songs = makeSongs()
        var queue = PlaybackQueue(songs: songs, index: songs.count - 1)
        if useCursor {
            coordinator.enqueue(queue, for: .local, mediaIDForSong: { $0.id })
        }
        queue.next()
        coordinator.enqueue(queue, for: .local, mediaIDForSong: { $0.id })
        coordinator.waitForPendingWrites()
        guard case let .loaded(snapshot) = store.loadSnapshot(for: .local),
              case let .restored(saved) = snapshot.restoreQueue(resolveSong: { id in songs.first { $0.id == id } })
        else {
            Issue.record("Missing finished queue")
            return
        }
        var restored = saved.queue
        #expect(restored.isAtEnd)
        restored.togglePlayback()
        #expect(restored.isPlaying && restored.index == 0 && restored.position == 0)
    }

    @Test("Engine progress is throttled and a changed media lookup invalidates the saved structure")
    func progressAndMediaLookupChanges() throws {
        let directory = try makeIsolatedTempDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let storage = FilePlaybackQueueStorage(directory: directory)
        let store = PlaybackQueueStore(storage: storage)
        let clock = TestClock()
        let coordinator = PlaybackQueuePersistenceCoordinator(store: store, clock: { clock.now })
        var queue = PlaybackQueue(songs: makeSongs())
        queue.resume()
        coordinator.enqueue(queue, for: .local, mediaIDForSong: { $0.id })
        let initial = queue
        queue.seek(to: 0.5)
        coordinator.enqueue(queue, previousEngineValue: initial, for: .local, mediaIDForSong: { $0.id })
        coordinator.waitForPendingWrites()
        guard case let .loaded(throttled) = store.loadSnapshot(for: .local) else {
            Issue.record("Missing initial snapshot")
            return
        }
        #expect(throttled.positionSeconds == 0)
        clock.advance(by: 6)
        let before = queue
        queue.seek(to: 1)
        coordinator.enqueue(queue, previousEngineValue: before, for: .local, mediaIDForSong: { $0.id })
        coordinator.waitForPendingWrites()
        guard case let .loaded(progress) = store.loadSnapshot(for: .local) else {
            Issue.record("Missing progress snapshot")
            return
        }
        #expect(progress.positionSeconds == 1)
        coordinator.enqueue(queue, for: .local, sourceRevision: 1, mediaIDForSong: { "updated-" + $0.id })
        coordinator.waitForPendingWrites()
        guard case let .loaded(updated) = store.loadSnapshot(for: .local) else {
            Issue.record("Missing refreshed snapshot")
            return
        }
        #expect(updated.entries.allSatisfy { $0.mediaID.hasPrefix("updated-") })
    }

    @Test("A session invalidated during capture cannot save its queue or pending position")
    func staleQueuedSavesAreDiscarded() throws {
        let tracker = SessionEpochTracker()
        let account = AccountScope(session: try makeSession())
        let token = tracker.activate(scope: account)
        let storage = CountingStorage()
        let coordinator = PlaybackQueuePersistenceCoordinator(
            store: PlaybackQueueStore(storage: storage, epochTracker: tracker)
        )
        var queue = PlaybackQueue(songs: makeSongs())
        coordinator.enqueue(queue, for: .account(account), token: token, mediaIDForSong: { song in
            tracker.invalidateCurrentSession()
            return song.id
        })
        queue.seek(to: 20)
        coordinator.enqueue(queue, for: .account(account), token: token, mediaIDForSong: { $0.id })
        coordinator.waitForPendingWrites()
        #expect(storage.saveCount == 0)
    }

    @Test
    func failedSaveThrottlesProgressButAllowsImmediateExplicitRetry() throws {
        let clock = TestClock()
        let storage = CountingStorage()
        let coordinator = PlaybackQueuePersistenceCoordinator(
            store: PlaybackQueueStore(storage: storage), positionSaveInterval: 5, clock: { clock.now }
        )
        var queue = PlaybackQueue(songs: makeSongs())
        queue.resume()
        storage.failWrites.withLock { $0 = true }
        #expect(throws: CocoaError.self) {
            try coordinator.flush(queue, for: .local) { $0.id }
        }
        storage.failWrites.withLock { $0 = false }
        for step in 1...5 {
            let old = queue
            clock.advance(by: 0.2)
            queue.seek(to: Double(step) * 0.2)
            let outcome = try coordinator.handleQueueMutation(oldValue: old, newValue: queue, scope: .local) { $0.id }
            #expect(outcome == nil)
        }
        #expect(storage.saveCount == 0)
        clock.advance(by: 4.1)
        let old = queue
        queue.seek(to: 1.2)
        try coordinator.handleQueueMutation(oldValue: old, newValue: queue, scope: .local) { $0.id }
        #expect(storage.saveCount == 1)
        try coordinator.flush(queue, for: .local) { $0.id }
        #expect(storage.saveCount == 2)
    }

    @Test("Coordinator classifies changes, throttles progress ticks, and handles large queues cleanly")
    func coordinatorThrottlingAndLargeQueuePerformance() throws {
        let clock = TestClock()
        let storage = CountingStorage()
        let store = PlaybackQueueStore(storage: storage, clock: { clock.now })
        let coordinator = PlaybackQueuePersistenceCoordinator(
            store: store,
            positionSaveInterval: 5,
            seekJumpThreshold: 1.5,
            clock: { clock.now }
        )

        let songs = makeSongs(count: 100)
        var queue = PlaybackQueue(songs: songs, index: 0, position: 0)
        queue.togglePlayback()

        // Initial structural / playback save
        let first = try coordinator.flush(queue, for: .local) { $0.track.jellyfinID.map { "jf:\($0)" } }
        guard case .saved = first else {
            Issue.record("Expected initial flush to save")
            return
        }
        #expect(storage.saveCount == 1)

        // Small forward ticks within interval are throttled (no extra writes).
        for step in 1...4 {
            let old = queue
            clock.advance(by: 1)
            queue.seek(to: Double(step) * 0.5)
            let kind = coordinator.classifyChange(from: old, to: queue)
            #expect(kind == .positionProgress)
            let outcome = try coordinator.handleQueueMutation(oldValue: old, newValue: queue, scope: .local) {
                $0.track.jellyfinID.map { "jf:\($0)" }
            }
            #expect(outcome == nil)
        }
        #expect(storage.saveCount == 1)

        // At 5s elapsed, progress tick persists.
        do {
            let old = queue
            clock.advance(by: 1)
            queue.seek(to: 2.5)
            let outcome = try coordinator.handleQueueMutation(oldValue: old, newValue: queue, scope: .local) {
                $0.track.jellyfinID.map { "jf:\($0)" }
            }
            #expect(outcome != nil)
            #expect(storage.saveCount == 2)
        }

        // Backward seek or jump >= threshold saves immediately without waiting for interval.
        do {
            let old = queue
            queue.seek(to: 20.0)
            #expect(coordinator.classifyChange(from: old, to: queue) == .positionJump)
            let outcome = try coordinator.handleQueueMutation(oldValue: old, newValue: queue, scope: .local) {
                $0.track.jellyfinID.map { "jf:\($0)" }
            }
            #expect(outcome != nil)
            #expect(storage.saveCount == 3)
        }

        // Pause saves immediately.
        do {
            let old = queue
            queue.pause()
            #expect(coordinator.classifyChange(from: old, to: queue) == .playbackState)
            let outcome = try coordinator.handleQueueMutation(oldValue: old, newValue: queue, scope: .local) {
                $0.track.jellyfinID.map { "jf:\($0)" }
            }
            #expect(outcome != nil)
            #expect(storage.saveCount == 4)
        }

        // Unchanged queue produces .none and zero writes.
        #expect(coordinator.classifyChange(from: queue, to: queue) == .none)

        // Large-queue sanity: 2,000 entries capture, encode, decode, restore, and 1,000 tick classifications.
        let largeSongs = makeSongs(count: 2_000, albumID: "large")
        var largeQueue = PlaybackQueue(songs: largeSongs, index: 500, position: 45.25)
        largeQueue.togglePlayback()

        let tickStart = ContinuousClock.now
        for i in 1...1_000 {
            let old = largeQueue
            largeQueue.seek(to: 45.25 + Double(i) * 0.1)
            #expect(coordinator.classifyChange(from: old, to: largeQueue) == .positionProgress)
        }
        let tickElapsed = tickStart.duration(to: .now)
        #expect(tickElapsed < .seconds(1))

        let roundTripStart = ContinuousClock.now
        let savedLarge = try coordinator.flush(largeQueue, for: .local) { $0.track.jellyfinID.map { "jf:\($0)" } }
        guard case .saved = savedLarge else {
            Issue.record("Expected 2,000-entry queue save to succeed")
            return
        }
        let largeMap = Dictionary(uniqueKeysWithValues: largeSongs.compactMap { s in s.track.jellyfinID.map { ("jf:\($0)", s) } })
        let restoredLarge = coordinator.restore(for: .local) { largeMap[$0] }
        let roundTripElapsed = roundTripStart.duration(to: .now)
        #expect(roundTripElapsed < .seconds(2))

        guard case let .restored(restored) = restoredLarge else {
            Issue.record("Expected 2,000-entry queue restore to succeed")
            return
        }
        #expect(restored.queue.entries.count == 2_000)
        #expect(restored.queue.index == 500)
        #expect(!restored.queue.isPlaying)
    }
}
