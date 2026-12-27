import Foundation
import Testing
@testable import ToccataCore

@Suite("SystemActions CoreSpotlight Indexing & Routing")
struct SystemActionsSpotlightTests {
    @Test("Playlist edits skip catalog work and only replace the playlist checkpoint")
    func playlistCheckpoint() throws {
        let bundle = SystemActionsTestFixture.makeStandardSnapshot()
        let snapshot = bundle.snapshot
        let inputs = SpotlightCheckpoint.Inputs(account: UUID(), revision: UUID(), preferences: .default, membership: .empty)
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let url = directory.appendingPathComponent("index.json")
        defer { try? FileManager.default.removeItem(at: directory) }

        let first = SpotlightCheckpoint.plan(previous: nil, snapshot: snapshot, inputs: inputs)
        #expect(first.rebuild)
        try SpotlightCheckpoint.invalidate(at: url)
        try first.save(at: url)
        let original = try Data(contentsOf: url)
        let restored = try #require(SpotlightCheckpoint.load(at: url))
        let cold = SpotlightCheckpoint.plan(previous: restored, snapshot: snapshot, inputs: inputs)
        #expect(cold.catalogDiff?.isEmpty == true)
        #expect(!cold.needsWrite)
        let warm = SpotlightCheckpoint.plan(previous: cold.next, snapshot: snapshot, inputs: inputs)
        #expect(warm.catalogDiff == nil)
        #expect(!warm.needsWrite)

        let edited = SystemActionsLibrarySnapshot(
            accountScope: bundle.scope, isSignedInOnline: true, isOffline: false,
            library: snapshot.library, resolvePlaylists: { [] },
            browseMetadata: snapshot.browseMetadata, eligibleSongIDs: snapshot.eligibleSongIDs
        )
        let removal = SpotlightCheckpoint.plan(previous: warm.next, snapshot: edited, inputs: inputs)
        #expect(removal.catalogDiff == nil)
        #expect(removal.playlistDiff.deleteUniqueIdentifiers == first.playlistDiff.upsertRecords.map(\.uniqueIdentifier))
        #expect(removal.needsWrite)
        try SpotlightCheckpoint.invalidate(at: url)
        #expect(SpotlightCheckpoint.load(at: url) == nil)
        try removal.save(at: url)
        #expect(try Data(contentsOf: url) == original)
        let reloaded = try #require(SpotlightCheckpoint.load(at: url))
        let addition = SpotlightCheckpoint.plan(previous: reloaded, snapshot: snapshot, inputs: inputs)
        #expect(addition.playlistDiff.upsertRecords == first.playlistDiff.upsertRecords)
        #expect(addition.catalogDiff?.isEmpty == true)

        let replacement = SpotlightCheckpoint.plan(previous: nil, snapshot: snapshot, inputs: inputs)
        try replacement.save(at: url)
        try original.write(to: url)
        #expect(SpotlightCheckpoint.load(at: url) == nil)
    }

    @Test("Visibility, scope, revision and expiry invalidate playlist-only planning")
    func checkpointInvalidation() {
        let snapshot = SystemActionsTestFixture.makeStandardSnapshot().snapshot
        let account = UUID(), revision = UUID()
        let inputs = SpotlightCheckpoint.Inputs(account: account, revision: revision, preferences: .default, membership: .empty)
        let now = Date()
        let prior = SpotlightCheckpoint.plan(previous: nil, snapshot: snapshot, inputs: inputs, now: now).next
        let changed = SpotlightCheckpoint.Inputs(account: account, revision: UUID(), preferences: .default, membership: .empty)
        #expect(SpotlightCheckpoint.plan(previous: prior, snapshot: snapshot, inputs: changed).catalogDiff != nil)
        let hidden = SystemActionsTestFixture.makeStandardSnapshot(ignoredSongIDs: ["jf:t1"]).snapshot
        let visibility = SpotlightCheckpoint.Inputs(account: account, revision: revision,
            preferences: LibraryPreferences(disabledLibraryIDs: ["music"]), membership: .empty)
        let removal = SpotlightCheckpoint.plan(previous: prior, snapshot: hidden, inputs: visibility)
        #expect(removal.catalogDiff?.deleteUniqueIdentifiers.isEmpty == false)
        let other = SystemActionsTestFixture.makeStandardSnapshot(userID: "different").snapshot
        let switched = SpotlightCheckpoint.plan(previous: prior, snapshot: other, inputs: inputs)
        #expect(switched.catalogDiff?.deleteDomainIdentifiers.count == 1)
        let expired = SpotlightCheckpoint.plan(previous: prior, snapshot: snapshot, inputs: inputs,
                                               now: now.addingTimeInterval(14 * 86400))
        #expect(expired.rebuild)
        #expect(expired.catalogDiff?.upsertRecords.isEmpty == false)
    }


    @Test("Spotlight covers the full active library including tracks beyond the first 2,500")
    func largeCatalog() {
        let tracks = (1...2501).map { number in
            Album.Track(number: number, title: "Track \(number)", duration: 100, jellyfinID: "t\(number)")
        }
        let album = Album(id: "jf:disc", artist: "Performer", title: "Concert", year: "2026", tracks: tracks)
        let snapshot = SystemActionsLibrarySnapshot(
            accountScope: AccountScope(serverID: "server", userID: "user"),
            isSignedInOnline: true, isOffline: false,
            library: Library(albums: [album], playlists: []),
            favoriteSongIDs: ["jf:t2501"]
        )
        let records = SpotlightIndexPlanner.buildRecords(from: snapshot)
        #expect(records.filter { $0.kind == .song }.count == tracks.count)
        let limited = SpotlightIndexPlanner.buildRecords(from: snapshot, maxSongs: 1)
        #expect(limited.filter { $0.kind == .song }.map(\.title) == ["Track 2501"])
    }

    @Test("Encodes and decodes account-scoped Spotlight identifiers without exposing raw server/user IDs")
    func scopedIdentifierCodecAndRedaction() {
        let scope = AccountScope(serverID: "secret-server-id", userID: "secret-user-id")
        let id = SpotlightItemIdentifier(scope: scope, kind: .album, rawID: "jf:alb-1")

        #expect(!id.uniqueIdentifier.contains("secret-server-id"))
        #expect(!id.uniqueIdentifier.contains("secret-user-id"))
        #expect(!id.domainIdentifier.contains("secret-server-id"))
        #expect(!id.domainIdentifier.contains("secret-user-id"))

        let decoded = SpotlightItemIdentifier.decode(id.uniqueIdentifier)
        #expect(decoded == id)
        #expect(SpotlightItemIdentifier.decode("invalid.identifier") == nil)
    }

    @Test("Builds exclusion-respecting Spotlight records and computes incremental diffs, account switch, and sign-out cleanup")
    func spotlightDiffAndCleanupLifecycle() {
        // 1. Initial index for Account A
        let initialA = SystemActionsTestFixture.makeStandardSnapshot(userID: "user-a")
        let diff1 = SpotlightIndexPlanner.diff(previousState: .empty, snapshot: initialA.snapshot)

        #expect(!diff1.deleteAllItems)
        #expect(diff1.deleteDomainIdentifiers.isEmpty)
        #expect(diff1.deleteUniqueIdentifiers.isEmpty)
        #expect(diff1.upsertRecords.contains(where: { $0.kind == .album && $0.rawID == "jf:alb-1" }))
        #expect(diff1.upsertRecords.contains(where: { $0.kind == .artist && $0.rawID == "Aurora" }))
        #expect(diff1.upsertRecords.contains(where: { $0.kind == .playlist && $0.rawID == "pl-1" }))
        #expect(diff1.upsertRecords.contains(where: { $0.kind == .song && $0.rawID == "jf:t2" }))

        // 2. No-op sync produces empty diff
        let diffNoOp = SpotlightIndexPlanner.diff(previousState: diff1.nextState, snapshot: initialA.snapshot)
        #expect(diffNoOp.isEmpty)

        // 3. Ignoring jf:t2 removes that song record incrementally and updates album record
        let ignoredA = SystemActionsTestFixture.makeStandardSnapshot(userID: "user-a", ignoredSongIDs: ["jf:t2"])
        let diffIgnored = SpotlightIndexPlanner.diff(previousState: diff1.nextState, snapshot: ignoredA.snapshot)
        let ignoredSongIdentifier = SpotlightItemIdentifier(
            scope: initialA.scope,
            kind: .song,
            rawID: "jf:t2"
        ).uniqueIdentifier
        #expect(diffIgnored.deleteUniqueIdentifiers.contains(ignoredSongIdentifier))
        #expect(!diffIgnored.upsertRecords.contains(where: { $0.rawID == "jf:t2" }))

        // 4. Switching to Account B deletes Account A's domain and indexes Account B
        let accountB = SystemActionsTestFixture.makeStandardSnapshot(userID: "user-b")
        let diffSwitch = SpotlightIndexPlanner.diff(previousState: diffIgnored.nextState, snapshot: accountB.snapshot)
        #expect(diffSwitch.deleteDomainIdentifiers == [SpotlightItemIdentifier.domainIdentifier(for: initialA.scope)])
        #expect(!diffSwitch.upsertRecords.isEmpty)
        #expect(diffSwitch.upsertRecords.allSatisfy { $0.domainIdentifier == SpotlightItemIdentifier.domainIdentifier(for: accountB.scope) })

        // 5. Signing out triggers deleteAllItems and clears state
        let signedOut = SystemActionsLibrarySnapshot(
            accountScope: nil,
            isSignedInOnline: false,
            isOffline: false,
            library: Library(albums: [PlaybackCatalog.fixtureAlbum], playlists: [])
        )
        let diffSignOut = SpotlightIndexPlanner.diff(previousState: diffSwitch.nextState, snapshot: signedOut)
        #expect(diffSignOut.deleteAllItems == true)
        #expect(diffSignOut.deleteDomainIdentifiers == [SpotlightItemIdentifier.domainIdentifier(for: accountB.scope)])
        #expect(diffSignOut.upsertRecords.isEmpty)
        #expect(diffSignOut.nextState == .empty)
    }

    @Test("Spotlight continuation resolves only active account's eligible items to safe navigation routes")
    func spotlightContinuationRoutingAndIsolation() {
        let accountA = SystemActionsTestFixture.makeStandardSnapshot(userID: "user-a", ignoredSongIDs: ["jf:t2"])
        let accountB = SystemActionsTestFixture.makeStandardSnapshot(userID: "user-b")

        let albumID = SpotlightItemIdentifier(scope: accountA.scope, kind: .album, rawID: "jf:alb-1").uniqueIdentifier
        let ignoredSongID = SpotlightItemIdentifier(scope: accountA.scope, kind: .song, rawID: "jf:t2").uniqueIdentifier
        let artistID = SpotlightItemIdentifier(scope: accountA.scope, kind: .artist, rawID: "Aurora").uniqueIdentifier
        let playlistID = SpotlightItemIdentifier(scope: accountA.scope, kind: .playlist, rawID: "pl-1").uniqueIdentifier

        // Valid eligible items resolve to safe navigational routes
        #expect(SpotlightIndexPlanner.resolveContinuation(uniqueIdentifier: albumID, in: accountA.snapshot) == .navigate(.album(id: "jf:alb-1")))
        #expect(SpotlightIndexPlanner.resolveContinuation(uniqueIdentifier: artistID, in: accountA.snapshot) == .navigate(.artist(name: "Aurora")))
        #expect(SpotlightIndexPlanner.resolveContinuation(uniqueIdentifier: playlistID, in: accountA.snapshot) == .navigate(.playlist(id: "pl-1")))

        // Excluded song is unavailable
        #expect(SpotlightIndexPlanner.resolveContinuation(uniqueIdentifier: ignoredSongID, in: accountA.snapshot) == .itemUnavailable)

        // Account A's Spotlight item tapped while Account B is signed in returns staleAccountScope
        #expect(
            SpotlightIndexPlanner.resolveContinuation(uniqueIdentifier: albumID, in: accountB.snapshot)
                == .staleAccountScope(scopeStorageKey: accountA.scope.storageKey)
        )

        // Malformed identifier is rejected
        #expect(SpotlightIndexPlanner.resolveContinuation(uniqueIdentifier: "bogus", in: accountA.snapshot) == .invalidIdentifier)
    }
}

// MARK: - Shared Test Fixture Builder

enum SystemActionsTestFixture {
    struct Bundle {
        let scope: AccountScope
        let snapshot: SystemActionsLibrarySnapshot
    }

    static func makeStandardSnapshot(
        serverID: String = "srv-1",
        userID: String = "user-1",
        isSignedInOnline: Bool = true,
        isOffline: Bool = false,
        ignoredSongIDs: Set<Song.ID> = [],
        favoriteSongIDs: Set<Song.ID> = [],
        downloadedSongIDs: Set<Song.ID> = [],
        currentSongID: Song.ID? = nil,
        isPlaying: Bool = false,
        position: Double = 0,
        formatSummary: String? = nil
    ) -> Bundle {
        let scope = AccountScope(serverID: serverID, userID: userID)

        let track1 = JellyfinTrack(
            id: "t1",
            title: "Sunburst",
            artist: "Aurora",
            albumID: "alb-1",
            albumTitle: "Northern Light",
            productionYear: 2024,
            discNumber: 1,
            trackNumber: 1,
            durationSeconds: 210
        )
        let track2 = JellyfinTrack(
            id: "t2",
            title: "Frost",
            artist: "Aurora",
            albumID: "alb-1",
            albumTitle: "Northern Light",
            productionYear: 2024,
            discNumber: 1,
            trackNumber: 2,
            durationSeconds: 185
        )
        let track3 = JellyfinTrack(
            id: "t3",
            title: "Echoes",
            artist: "Solstice",
            albumID: "alb-2",
            albumTitle: "Deep Drift",
            productionYear: 2025,
            discNumber: 1,
            trackNumber: 1,
            durationSeconds: 240
        )

        let syncedTracks = [
            SyncedTrack(
                track: track1,
                genres: ["Ambient"],
                isFavorite: favoriteSongIDs.contains("jf:t1"),
                playCount: 5,
                lastPlayedDate: "2026-12-01T10:00:00Z",
                releaseDate: "2024-03-10T00:00:00Z",
                dateCreated: "2024-03-11T00:00:00Z"
            ),
            SyncedTrack(
                track: track2,
                genres: ["Ambient"],
                isFavorite: favoriteSongIDs.contains("jf:t2"),
                playCount: 18,
                lastPlayedDate: "2026-12-10T10:00:00Z",
                releaseDate: "2024-03-10T00:00:00Z",
                dateCreated: "2024-03-11T00:00:00Z"
            ),
            SyncedTrack(
                track: track3,
                genres: ["Electronic"],
                isFavorite: favoriteSongIDs.contains("jf:t3"),
                playCount: 12,
                lastPlayedDate: "2026-12-12T10:00:00Z",
                releaseDate: "2025-09-01T00:00:00Z",
                dateCreated: "2025-09-02T00:00:00Z"
            )
        ]

        let syncedAlbums = [
            SyncedAlbum(
                id: "alb-1",
                title: "Northern Light",
                artistID: "art-1",
                artistName: "Aurora",
                productionYear: 2024,
                genres: ["Ambient"],
                dateCreated: "2024-03-11T00:00:00Z"
            ),
            SyncedAlbum(
                id: "alb-2",
                title: "Deep Drift",
                artistID: "art-2",
                artistName: "Solstice",
                productionYear: 2025,
                genres: ["Electronic"],
                dateCreated: "2025-09-02T00:00:00Z"
            )
        ]

        let syncedArtists = [
            SyncedArtist(id: "art-1", name: "Aurora", genres: ["Ambient"]),
            SyncedArtist(id: "art-2", name: "Solstice", genres: ["Electronic"])
        ]

        let syncedPlaylists = [
            SyncedPlaylist(
                id: "pl-1",
                title: "Evening Focus",
                itemCount: 3,
                trackIDs: ["t3", "t1", "t3"]
            )
        ]

        let catalog = PlaybackCatalog(
            tracks: syncedTracks,
            playlists: syncedPlaylists,
            collections: [],
            albums: syncedAlbums,
            artists: syncedArtists
        )

        let ignoredRecords = ignoredSongIDs.map { id in
            IgnoredTrackRecord(
                songID: id,
                jellyfinItemID: id.hasPrefix("jf:") ? String(id.dropFirst(3)) : nil,
                title: id,
                artist: "",
                albumTitle: ""
            )
        }
        let filter = LibraryVisibilityFilter(
            preferences: LibraryPreferences(ignoredTracks: ignoredRecords)
        )
        let projected = filter.project(catalog: catalog)
        var currentSong: Song?
        if let currentSongID {
            currentSong = projected.library.songs.first { $0.id == currentSongID }
            if currentSong == nil {
                currentSong = catalog.library.songs.first { $0.id == currentSongID }
            }
        }

        let snapshot = SystemActionsLibrarySnapshot(
            accountScope: scope,
            isSignedInOnline: isSignedInOnline,
            isOffline: isOffline,
            library: projected.library,
            browseMetadata: projected.browseMetadata,
            albumCollections: projected.albumCollections,
            eligibleSongIDs: projected.eligibleSongIDs,
            favoriteSongIDs: projected.favoriteSongIDs,
            downloadedSongIDs: downloadedSongIDs,
            recentlyPlayed: [],
            recentSources: [],
            currentSong: currentSong,
            isPlaying: isPlaying,
            currentPosition: position,
            currentDuration: currentSong?.duration ?? 0,
            repeatMode: .off,
            isShuffled: false,
            hasQueueEntries: currentSong != nil,
            currentTrackFormatSummary: formatSummary
        )
        return Bundle(scope: scope, snapshot: snapshot)
    }
}
