import Foundation
import Synchronization
import Testing
@testable import ToccataCore

@Suite("SystemActions feature controller regressions")
struct SystemActionsReviewTests {
    @Test("Song-only reads skip the playlist overlay and concurrent readers share one merge")
    func lazyPlaylists() async {
        let input = SystemActionsTestFixture.makeStandardSnapshot().snapshot
        let calls = Mutex(0)
        let snapshot = SystemActionsLibrarySnapshot(
            library: input.library,
            resolvePlaylists: {
                calls.withLock { $0 += 1 }
                return [Playlist(id: "new", title: "Test", songs: input.library.songs)]
            },
            eligibleSongIDs: ["jf:t1"]
        )
        #expect(snapshot.eligibleSongs.map(\.id) == ["jf:t1"])
        #expect(snapshot.eligibleAlbums.flatMap(\.songs).map(\.id) == ["jf:t1"])
        #expect(snapshot.eligibleSong(id: "jf:t2") == nil)
        #expect(snapshot.eligibleSong(id: "jf:t1")?.title == "Sunburst")
        #expect(snapshot.eligibleArtists.contains { $0.name == "Aurora" })
        #expect(snapshot.eligibleArtists.allSatisfy { $0.topSongs.isEmpty })
        #expect(calls.withLock { $0 } == 0)
        await withTaskGroup(of: [String].self) { group in
            for _ in 0..<8 {
                group.addTask { snapshot.eligiblePlaylists.flatMap(\.songs).map(\.id) }
            }
            for await ids in group { #expect(ids == ["jf:t1"]) }
        }
        #expect(snapshot.library.playlists.map(\.id) == ["new"])
        #expect(snapshot.library.artists == input.library.artists)
        #expect(calls.withLock { $0 } == 1)
    }

    @Test("URL-free Spotlight indexing preserves the checkpoint and continuation IDs")
    func spotlightCheckpoint() {
        let snapshot = SystemActionsTestFixture.makeStandardSnapshot().snapshot
        let original = SpotlightIndexPlanner.diff(previousState: .empty, snapshot: snapshot)
        let lean = SpotlightIndexPlanner.diff(previousState: .empty, snapshot: snapshot, includeNavigationURLs: false)
        #expect(!lean.upsertRecords.isEmpty)
        #expect(original.upsertRecords.contains { $0.navigationURL != nil })
        #expect(lean.upsertRecords.allSatisfy { $0.navigationURL == nil })
        #expect(original.nextState == lean.nextState)
        #expect(lean.nextState.fingerprintsByID.values.allSatisfy {
            $0.count == 32 && $0.allSatisfy { $0.isHexDigit && !$0.isUppercase }
        })
    }

    @Test("Edited playlists preserve duplicate entries on catalog misses and normalized deletions")
    func playlistFallback() {
        let library = SystemActionsTestFixture.makeStandardSnapshot().snapshot.library
        let metadata = ServerPlaylistMetadata(id: "AB-CD", name: "Edited")
        let entries = ["t1", "unknown", "t1"].enumerated().map {
            ServerPlaylistEntry(playlistItemID: String($0.offset), trackID: $0.element, position: $0.offset)
        }
        let input = PlaylistBrowseInput(
            snapshots: [metadata.id: ServerPlaylistSnapshot(metadata: metadata, entries: entries)],
            server: [metadata, ServerPlaylistMetadata(id: "DE-AD", name: "Deleted")],
            deleted: ["dead"]
        )
        let result = input.mergedPlaylists(
            syncedPlaylists: [Playlist(id: metadata.id, title: "Original", songs: library.songs)],
            songsByItemID: [:]
        )
        #expect(result.map(\.title) == ["Edited"])
        #expect(result.first?.songs.map(\.id) == ["jf:t1", "jf:t1"])
    }
}
