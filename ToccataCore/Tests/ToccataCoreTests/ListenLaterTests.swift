import Foundation
import Testing
import ToccataCore

@Suite("Listen Later")
struct ListenLaterTests {
    @Test func preservesOrderAndSavedChoicesWhenVisibilityChanges() throws {
        let library = SampleLibrary.library
        let first = library.albums[0]
        let second = library.albums[1]
        let downloaded = try #require(first.songs.first)
        let allIDs = Set(library.songs.map(\.id))
        func feed(_ eligible: Set<Song.ID>) -> HomeFeedSnapshot {
            HomeFeedBuilder.build(from: HomeFeedInput(
                library: library, eligibleSongIDs: eligible, downloadedSongIDs: [downloaded.id]
            ))
        }

        var list = ListenLaterList()
        #expect(list.visibleAlbums(in: feed(allIDs)).isEmpty)
        list.add(first.id)
        list.add(second.id)
        list.add(first.id)
        #expect(list.visibleAlbums(in: feed(allIDs)).map(\.id) == [second.id, first.id])

        let excludingFirst = allIDs.subtracting(first.songs.map(\.id))
        #expect(list.visibleAlbums(in: feed(excludingFirst)).map(\.id) == [second.id])
        let offline = list.visibleAlbums(in: feed(allIDs.intersection([downloaded.id])))
        #expect(offline.map(\.id) == [first.id])
        #expect(offline.flatMap(\.songs).map(\.id) == [downloaded.id])
        #expect(list.visibleAlbums(in: feed([])).isEmpty)
        #expect(list.visibleAlbums(in: feed(allIDs)).map(\.id) == [second.id, first.id])

        list.remove(first.id)
        list.add(first.id)
        #expect(list.albumIDs == [first.id, second.id])
        list.remove(first.id)
        list.remove(second.id)
        #expect(list.visibleAlbums(in: feed(allIDs)).isEmpty)
    }

    @Test func persistsAcrossActivationAndPurgesOnlyTheSignedOutScope() async throws {
        let suite = "toccata.test.listen-later.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let root = URL.temporaryDirectory.appending(path: suite)
        let first = AccountScope(serverID: "server", userID: "first")
        let otherUser = AccountScope(serverID: "server", userID: "second")
        let otherServer = AccountScope(serverID: "other", userID: "first")
        let tracker = SessionEpochTracker()
        let storage = AccountStorageIsolator(
            rootDirectory: root,
            keyValueStore: UserDefaultsAccountKeyValueStore(defaults: defaults),
            epochTracker: tracker
        )
        let originalToken = tracker.activate(scope: first)

        var list = ListenLaterList()
        list.add("first album")
        list.add("second album")
        #expect(try list.save(to: storage, token: originalToken))

        let relaunchedTracker = SessionEpochTracker()
        let relaunched = AccountStorageIsolator(
            rootDirectory: root,
            keyValueStore: try #require(UserDefaultsAccountKeyValueStore(suiteName: suite)),
            epochTracker: relaunchedTracker
        )
        #expect(ListenLaterList.load(from: relaunched).albumIDs.isEmpty)
        let departingToken = relaunchedTracker.activate(scope: otherUser)
        #expect(ListenLaterList.load(from: relaunched).albumIDs.isEmpty)
        var anotherList = ListenLaterList()
        anotherList.add("other user's album")
        #expect(try anotherList.save(to: relaunched, token: departingToken))
        _ = relaunchedTracker.activate(scope: otherServer)
        #expect(ListenLaterList.load(from: relaunched).albumIDs.isEmpty)

        let restoredToken = relaunchedTracker.activate(scope: first)
        #expect(ListenLaterList.load(from: relaunched).albumIDs == ["second album", "first album"])
        let coordinator = SignOutCoordinator(epochTracker: relaunchedTracker, storageIsolator: relaunched)
        let report = await coordinator.signOut()
        #expect(report.isLocalCleanupComplete)
        #expect(try !list.save(to: relaunched, token: restoredToken))
        _ = relaunchedTracker.activate(scope: first)
        #expect(ListenLaterList.load(from: relaunched).albumIDs.isEmpty)
        _ = relaunchedTracker.activate(scope: otherUser)
        #expect(ListenLaterList.load(from: relaunched) == anotherList)
    }
}
