import Foundation
import Testing
@testable import ToccataCore

struct PlaybackQueueUndoTests {
    private let account = UUID()
    private let now = ContinuousClock.now

    private var songs: [Song] {
        Album(id: "fixture", artist: "Artist", title: "Album", year: "2026", tracks: [
            .init(number: 1, title: "First", duration: 100),
            .init(number: 2, title: "Second", duration: 90),
            .init(number: 3, title: "Third", duration: 80),
        ]).songs
    }

    @Test(arguments: [false, true])
    func replacementRestoresShuffledDuplicateAtFractionalPosition(playing: Bool) throws {
        let songs = songs
        let playlistSongs = [songs[0], songs[0], songs[1], songs[2]]
        var previous = PlaybackQueue(songs: playlistSongs, index: 1, position: 43.375)
        previous.sourceContext = PlaybackSourceContext(
            source: .playlist("fixture"), queue: previous, originalIndices: Array(playlistSongs.indices)
        )
        previous.toggleShuffle()
        previous.repeatMode = .all
        if playing { previous.resume() }

        let offer = try capture(.replace, previous)
        var replacement = previous
        replacement.play([songs[1]])
        let restored = try #require(restore(offer, into: replacement, with: songs))
        #expect(restored == previous)
        #expect(restored.currentEntry?.id != restored.history.last?.id)
        #expect(restored.current?.id == restored.history.last?.song.id)
    }

    @Test(arguments: [false, true])
    func clearRestoresUpcomingWithLiveTransport(playing: Bool) throws {
        let songs = songs
        var previous = PlaybackQueue(songs: [songs[0], songs[0], songs[1], songs[2]], index: 1, position: 43.375)
        previous.toggleShuffle()
        previous.repeatMode = .one
        if playing { previous.resume() }

        let offer = try capture(.clearUpcoming, previous)
        var cleared = previous
        cleared.clearUpcoming()
        if playing { cleared.seek(to: 46.25) }
        let restored = try #require(restore(offer, into: cleared, with: songs))
        #expect(restored.currentEntry?.id == cleared.currentEntry?.id)
        #expect(restored.position == cleared.position)
        #expect(restored.isPlaying == cleared.isPlaying)
        #expect(restored.history == previous.history)
        #expect(restored.upcoming == previous.upcoming)
        #expect(restored.shuffleOriginalOrder == previous.shuffleOriginalOrder)
        #expect(restored.repeatMode == previous.repeatMode)
    }

    @Test
    func missingCurrentUsesFirstSurvivingUpcomingOccurrence() throws {
        let songs = songs
        var previous = PlaybackQueue(songs: [songs[2], songs[0], songs[1], songs[1]], index: 1, position: 48)
        previous.resume()
        let offer = try capture(.replace, previous)

        let restored = try #require(restore(offer, into: PlaybackQueue(), with: [songs[1], songs[2]]))
        #expect(restored.currentEntry?.id == previous.upcoming.first?.id)
        #expect(restored.upcoming.last?.id == previous.upcoming.last?.id)
        #expect(restored.position == 0)
        #expect(restored.isPlaying)
        #expect(restore(offer, into: PlaybackQueue(), with: []) == nil)
    }

    @Test func bulkRemovalPreservesShuffleAndIgnoresInvalidOffsets() {
        var queue = PlaybackQueue(songs: songs + songs + songs, index: 1)
        queue.toggleShuffle()
        let offsets = IndexSet([0, 2, 4, 6, 100])
        var expected = queue
        let upcoming = Array(queue.upcoming)
        for offset in offsets where offset < upcoming.count {
            expected.removeUpcoming(id: upcoming[offset].id)
        }
        queue.removeUpcoming(atOffsets: offsets)
        #expect(queue == expected)
    }

    @Test
    func expiryAccountChangeAndNoOpClear() throws {
        let songs = songs
        let queue = PlaybackQueue(songs: [songs[0]])
        #expect(PlaybackQueueUndo(action: .clearUpcoming, queue: queue, accountGeneration: account) { $0.id } == nil)
        #expect(PlaybackQueueUndo(action: .replace, queue: PlaybackQueue(), accountGeneration: account) { $0.id } == nil)

        let offer = try capture(.replace, queue)
        #expect(offer.restore(into: queue, accountGeneration: account, now: offer.expiresAt) { _ in songs[0] } == nil)
        #expect(offer.restore(into: queue, accountGeneration: UUID(), now: now) { _ in songs[0] } == nil)
        #expect(restore(offer, into: queue, with: songs) == queue)
    }

    @Test
    func deliberateEditsDifferFromProgressAndNoOps() {
        let songs = songs
        let queue = PlaybackQueue(songs: songs)
        var edited = queue
        edited.seek(to: 42.375)
        edited.resume()
        edited.removeUpcoming(atOffsets: IndexSet(integer: 90))
        edited.moveUpcoming(fromOffsets: IndexSet(integer: 0), toOffset: 1)
        #expect(!PlaybackQueueUndo.isQueueEdit(from: queue, to: edited))
        edited.enqueue([songs[0]], next: false)
        #expect(PlaybackQueueUndo.isQueueEdit(from: queue, to: edited))

        edited = queue
        edited.toggleShuffle()
        #expect(PlaybackQueueUndo.isQueueEdit(from: queue, to: edited))

        edited = queue
        edited.repeatMode = .all
        #expect(PlaybackQueueUndo.isQueueEdit(from: queue, to: edited))
    }

    @Test
    func removeUpcomingByIDsIgnoresCurrentEntryAfterQueueAdvance() {
        let fourSongs = Album(id: "fixture4", artist: "Artist", title: "Album", year: "2026", tracks: [
            .init(number: 1, title: "One", duration: 100),
            .init(number: 2, title: "Two", duration: 100),
            .init(number: 3, title: "Three", duration: 100),
            .init(number: 4, title: "Four", duration: 100),
        ]).songs
        var queue = PlaybackQueue(songs: fourSongs)
        let firstUpcomingID = queue.upcoming.first!.id
        let thirdUpcomingID = queue.upcoming.last!.id

        // Queue advances before the swipe-delete callback fires: firstUpcomingID is now current.
        queue.next()
        #expect(queue.currentEntry?.id == firstUpcomingID)

        queue.removeUpcoming(ids: [firstUpcomingID, thirdUpcomingID])
        #expect(queue.currentEntry?.id == firstUpcomingID)
        #expect(queue.upcoming.map(\.song.title) == ["Three"])
    }

    @Test
    func moveUpcomingByIDsHandlesQueueAdvanceMidDrag() {
        let fourSongs = Album(id: "fixture4", artist: "Artist", title: "Album", year: "2026", tracks: [
            .init(number: 1, title: "One", duration: 100),
            .init(number: 2, title: "Two", duration: 100),
            .init(number: 3, title: "Three", duration: 100),
            .init(number: 4, title: "Four", duration: 100),
        ]).songs
        var queue = PlaybackQueue(songs: fourSongs)
        let upcomingSnapshot = Array(queue.upcoming)
        let anchorID = upcomingSnapshot[0].id // "Two"
        let movingID = upcomingSnapshot[2].id // "Four"

        // Queue advances mid-drag so "Two" becomes current; moving "Four" before "Two" places it at front of upcoming.
        queue.next()
        #expect(queue.currentEntry?.id == anchorID)

        let moved = queue.moveUpcoming(ids: [movingID], before: anchorID)
        #expect(moved)
        #expect(queue.upcoming.map(\.song.title) == ["Four", "Three"])

        // Moving "Four" to the end (anchorID == nil) puts it after "Three".
        let movedToEnd = queue.moveUpcoming(ids: [movingID], before: nil)
        #expect(movedToEnd)
        #expect(queue.upcoming.map(\.song.title) == ["Three", "Four"])
    }

    private func capture(_ action: PlaybackQueueUndo.Action, _ queue: PlaybackQueue) throws -> PlaybackQueueUndo {
        try #require(PlaybackQueueUndo(action: action, queue: queue, accountGeneration: account, now: now) { $0.id })
    }

    private func restore(_ offer: PlaybackQueueUndo, into queue: PlaybackQueue, with songs: [Song]) -> PlaybackQueue? {
        offer.restore(into: queue, accountGeneration: account, now: now) { id in
            songs.first { $0.id == id }
        }
    }
}
