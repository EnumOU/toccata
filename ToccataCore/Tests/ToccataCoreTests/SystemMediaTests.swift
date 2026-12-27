import CoreGraphics
import Foundation
import ImageIO
import os
import Testing
@testable import ToccataCore

private final class LockedInt: Sendable {
    private let box = OSAllocatedUnfairLock(initialState: 0)
    var value: Int { box.withLock { $0 } }
    func increment() { box.withLock { $0 += 1 } }
}

@Suite("System Media, Remote Controls & Now Playing Widget")
struct SystemMediaTests {

    private func makeTempDirectory() throws -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("toccata-system-media-tests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    private func makeTestAlbum(
        id: String = "jf:album-1",
        trackCount: Int = 3
    ) -> Album {
        let tracks = (1...trackCount).map { number in
            Album.Track(
                number: number,
                title: "Movement \(number)",
                duration: 180,
                exactDuration: 180.0,
                jellyfinID: "track-\(number)",
                artist: "Toccata Quartet"
            )
        }
        return Album(
            id: id,
            artist: "Toccata Quartet",
            title: "Nocturnes",
            year: "2026",
            tracks: tracks
        )
    }

    private func makeSyntheticPNGData(width: Int, height: Int, r: UInt8 = 230, g: UInt8 = 90, b: UInt8 = 60) throws -> Data {
        let bytesPerRow = width * 4
        var pixels = [UInt8](repeating: 0, count: height * bytesPerRow)
        for idx in stride(from: 0, to: pixels.count, by: 4) {
            pixels[idx] = r
            pixels[idx + 1] = g
            pixels[idx + 2] = b
            pixels[idx + 3] = 255
        }
        let colorSpace = try #require(CGColorSpace(name: CGColorSpace.sRGB))
        let context = try #require(CGContext(
            data: &pixels,
            width: width,
            height: height,
            bitsPerComponent: 8,
            bytesPerRow: bytesPerRow,
            space: colorSpace,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ))
        let cgImage = try #require(context.makeImage())
        let output = NSMutableData()
        let destination = try #require(CGImageDestinationCreateWithData(output, "public.png" as CFString, 1, nil))
        CGImageDestinationAddImage(destination, cgImage, nil)
        #expect(CGImageDestinationFinalize(destination))
        return output as Data
    }

    // MARK: - Deep Link Security

    @Test("Deep link parser accepts only read-only toccata://now-playing URLs and rejects mutating or malformed routes")
    func deepLinkValidation() throws {
        #expect(SystemMediaDeepLink(url: SystemMediaDeepLink.nowPlayingURL) == .nowPlaying)
        #expect(SystemMediaDeepLink(url: try #require(URL(string: "toccata://now-playing"))) == .nowPlaying)
        #expect(SystemMediaDeepLink(url: try #require(URL(string: "TOCCATA://NOW-PLAYING/"))) == .nowPlaying)

        let rejected = [
            "toccata://now-playing?action=signout",
            "toccata://now-playing?favorite=true",
            "toccata://now-playing#fragment",
            "toccata://now-playing/delete",
            "toccata://sign-out",
            "toccata://account/switch",
            "toccata://user:pass@now-playing",
            "toccata://now-playing:8080",
            "https://now-playing",
            "file:///now-playing"
        ]
        for raw in rejected {
            let url = try #require(URL(string: raw))
            #expect(SystemMediaDeepLink(url: url) == nil, "Expected rejection for \(raw)")
        }
    }

    @Test("Snapshot decoding sanitizes tampered deep link URLs back to toccata://now-playing")
    func snapshotDecodeSanitizesTamperedDeepLink() throws {
        let rawJSON = """
        {
          "schemaVersion": 1,
          "accountStorageKey": null,
          "sessionEpoch": 0,
          "trackID": "t1",
          "trackTitle": "Etude",
          "artistName": "Artist",
          "albumTitle": "Album",
          "duration": 200,
          "elapsed": 10,
          "playbackState": "paused",
          "updatedAt": "2026-12-15T00:00:00Z",
          "deepLinkURL": "toccata://sign-out?force=1"
        }
        """
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        let decoded = try decoder.decode(NowPlayingWidgetSnapshot.self, from: Data(rawJSON.utf8))
        #expect(decoded.deepLinkURL == SystemMediaDeepLink.nowPlayingURL)
        let directory = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = NowPlayingWidgetSnapshotStore(directoryURL: directory)
        try Data(rawJSON.utf8).write(to: #require(store.snapshotFileURL))
        #expect(store.loadSnapshot()?.updatedAt == decoded.updatedAt)
    }

    // MARK: - App Group Container Resolution

    @Test("Shared container reads ToccataAppGroupIdentifier from Info.plist and rejects placeholders or traversal")
    func appGroupResolutionFromInfoPlist() {
        let expectedRoot = URL(fileURLWithPath: "/tmp/fake-app-group", isDirectory: true)
        let validInfo: [String: Any] = [
            SystemMediaSharedContainer.appGroupInfoPlistKey: "group.org.example.toccata"
        ]

        let resolved = SystemMediaSharedContainer.sharedDirectoryURL(infoDictionary: validInfo) { id in
            #expect(id == "group.org.example.toccata")
            return expectedRoot
        }
        #expect(resolved == expectedRoot.appendingPathComponent(SystemMediaSharedContainer.sharedDirectoryName, isDirectory: true))

        for invalid in ["", "   ", "$(TOCCATA_APP_GROUP)", "../escape", "group/sub"] {
            let info: [String: Any] = [SystemMediaSharedContainer.appGroupInfoPlistKey: invalid]
            #expect(SystemMediaSharedContainer.appGroupIdentifier(from: info) == nil)
            let url = SystemMediaSharedContainer.sharedDirectoryURL(infoDictionary: info) { _ in expectedRoot }
            #expect(url == nil)
        }

        let missing = SystemMediaSharedContainer.sharedDirectoryURL(infoDictionary: validInfo) { _ in nil }
        #expect(missing == nil)
    }

    // MARK: - Now Playing Real State, Favorite, Capabilities & Queue-End Replay

    @Test("Real playback state handles active playback, buffering rate 0, failed pause, and queue-end replay")
    func realStateAndQueueEndReplay() throws {
        let album = makeTestAlbum(trackCount: 2)
        let scope = AccountScope(serverID: "srv-1", userID: "user-1")

        // 1. Buffering on track 1: playbackState is playing, effectivePlaybackRate is 0.0 so Lock Screen does not drift.
        var queue = PlaybackQueue(songs: album.songs)
        queue.play(album.songs, from: 0)
        let bufferingState = try #require(NowPlayingTrackState.from(
            queue: queue,
            engineState: .loading,
            favoriteState: .notFavorite,
            imageTag: "tag-v1",
            accountScope: scope,
            sessionEpoch: 1
        ))
        #expect(bufferingState.playbackState == .playing)
        #expect(bufferingState.isBuffering)
        #expect(bufferingState.effectivePlaybackRate == 0.0)
        #expect(bufferingState.canAdvanceNext)
        #expect(!bufferingState.canGoPrevious) // track 0 at position 0

        let bufferingCaps = bufferingState.capabilities(hasFavoriteHandler: true)
        #expect(bufferingCaps.canNextTrack)
        #expect(!bufferingCaps.canPreviousTrack)
        #expect(bufferingCaps.canFavorite)
        #expect(!bufferingCaps.isFavoriteActive)

        // 2. Actively playing mid-track: previous enabled, rate 1.0.
        queue.seek(to: 42)
        let playingState = try #require(NowPlayingTrackState.from(
            queue: queue,
            engineState: .playing,
            favoriteState: .favorite,
            imageTag: "tag-v1",
            accountScope: scope,
            sessionEpoch: 1
        ))
        #expect(playingState.playbackState == .playing)
        #expect(!playingState.isBuffering)
        #expect(playingState.effectivePlaybackRate == 1.0)
        #expect(playingState.canGoPrevious)
        #expect(playingState.queueEntryID == queue.currentEntry?.id)

        for engineState in [PlaybackEngineSnapshot.State.idle, .paused, .ended] {
            let waiting = try #require(NowPlayingTrackState.from(queue: queue, engineState: engineState))
            #expect(waiting.isBuffering)
            #expect(waiting.effectivePlaybackRate == 0)
        }

        let playingDescriptor = NowPlayingInfoDescriptor(state: playingState)
        #expect(playingDescriptor.centerPlaybackState == .playing)
        #expect(playingDescriptor.playbackRate == 1.0)
        #expect(playingDescriptor.queueIndex == 0)
        #expect(playingDescriptor.queueCount == 2)
        #expect(!playingDescriptor.externalContentIdentifier.contains("srv-1"))
        #expect(!playingDescriptor.externalContentIdentifier.contains("user-1"))

        // Artwork key remains identical across buffering -> playing -> seek so Lock Screen artwork does not flicker.
        #expect(bufferingState.artworkKey == playingState.artworkKey)

        // 3. Advance to final track and reach queue end.
        queue.next() // now index 1
        queue.next() // repeat off -> marks isAtEnd = true, isPlaying = false, position = duration
        #expect(queue.isAtEnd)

        let endedState = try #require(NowPlayingTrackState.from(
            queue: queue,
            engineState: .ended,
            favoriteState: .favorite,
            imageTag: "tag-v1",
            accountScope: scope,
            sessionEpoch: 1
        ))
        #expect(endedState.playbackState == .ended)
        #expect(endedState.isAtQueueEnd)
        #expect(endedState.effectivePlaybackRate == 0.0)
        #expect(!endedState.canAdvanceNext)
        #expect(endedState.canGoPrevious)

        // Center reports `.paused` at queue end so Lock Screen / Mac Control Center keeps the item alive for replay.
        let endedDescriptor = NowPlayingInfoDescriptor(state: endedState)
        #expect(endedDescriptor.centerPlaybackState == .paused)
        #expect(endedDescriptor.elapsedTime == endedDescriptor.duration)

        let endedCaps = endedState.capabilities(hasFavoriteHandler: true)
        #expect(endedCaps.canPlay)
        #expect(endedCaps.canReplayAtQueueEnd)
        #expect(!endedCaps.canNextTrack)
        #expect(endedCaps.canPreviousTrack)

        // Both Play and TogglePlayPause at queue end resolve to `.replayQueue`.
        #expect(SystemRemoteCommandResolver.resolve(.play, state: endedState, capabilities: endedCaps) == .execute(.replayQueue))
        #expect(SystemRemoteCommandResolver.resolve(.togglePlayPause, state: endedState, capabilities: endedCaps) == .execute(.replayQueue))
        #expect(SystemRemoteCommandResolver.resolve(.nextTrack, state: endedState, capabilities: endedCaps) == .commandFailed)
    }

    @Test("Remote command resolver enforces favorite availability, pending lock, seek bounds, and cleared lifetime")
    func remoteCommandResolutionAndFavoriteStates() throws {
        let album = makeTestAlbum(trackCount: 1)
        var queue = PlaybackQueue(songs: album.songs)
        queue.play(album.songs, from: 0)

        // Cleared / signed-out state returns noActionableNowPlayingItem for every command.
        #expect(SystemRemoteCommandResolver.resolve(.play, state: nil, capabilities: .disabled) == .noActionableNowPlayingItem)
        #expect(SystemRemoteCommandResolver.resolve(.like(isNegative: false), state: nil, capabilities: .disabled) == .noActionableNowPlayingItem)

        // Offline / unavailable favorite disables like command.
        let unavailableState = try #require(NowPlayingTrackState.from(queue: queue, engineState: .playing, favoriteState: .unavailable))
        let unavailableCaps = unavailableState.capabilities(hasFavoriteHandler: true)
        #expect(!unavailableCaps.canFavorite)
        #expect(!unavailableCaps.isFavoriteActive)
        #expect(SystemRemoteCommandResolver.resolve(.like(isNegative: false), state: unavailableState, capabilities: unavailableCaps) == .commandFailed)

        // Pending favorite preserves active heart state while blocking duplicate toggles.
        let pendingState = try #require(NowPlayingTrackState.from(queue: queue, engineState: .playing, favoriteState: .pending(currentlyFavorite: true)))
        let pendingCaps = pendingState.capabilities(hasFavoriteHandler: true)
        #expect(!pendingCaps.canFavorite)
        #expect(pendingCaps.isFavoriteActive)
        #expect(SystemRemoteCommandResolver.resolve(.like(isNegative: true), state: pendingState, capabilities: pendingCaps) == .commandFailed)

        // Active favorite maps isNegative == false -> setFavorite(true) and isNegative == true -> setFavorite(false).
        let notFavState = try #require(NowPlayingTrackState.from(queue: queue, engineState: .playing, favoriteState: .notFavorite))
        let notFavCaps = notFavState.capabilities(hasFavoriteHandler: true)
        #expect(SystemRemoteCommandResolver.resolve(.like(isNegative: false), state: notFavState, capabilities: notFavCaps) == .execute(.setFavorite(true)))

        let favState = try #require(NowPlayingTrackState.from(queue: queue, engineState: .playing, favoriteState: .favorite))
        let favCaps = favState.capabilities(hasFavoriteHandler: true)
        #expect(favCaps.isFavoriteActive)
        #expect(SystemRemoteCommandResolver.resolve(.like(isNegative: true), state: favState, capabilities: favCaps) == .execute(.setFavorite(false)))

        // Seek clamps out-of-range values and rejects NaN.
        #expect(SystemRemoteCommandResolver.resolve(.seek(-10), state: favState, capabilities: favCaps) == .execute(.seek(0)))
        #expect(SystemRemoteCommandResolver.resolve(.seek(999), state: favState, capabilities: favCaps) == .execute(.seek(180)))
        #expect(SystemRemoteCommandResolver.resolve(.seek(.nan), state: favState, capabilities: favCaps) == .commandFailed)
    }

    @Test("Artwork key invalidates on account change or imageTag refresh without flickering on playback updates")
    func artworkKeyScoping() {
        let scopeA = AccountScope(serverID: "srv-1", userID: "alice")
        let scopeB = AccountScope(serverID: "srv-1", userID: "bob")

        let keyA1 = NowPlayingArtworkKey(accountStorageKey: scopeA.storageKey, albumID: "jf:alb-1", imageTag: "tag-1")
        let keyA2 = NowPlayingArtworkKey(accountStorageKey: scopeA.storageKey, albumID: "jf:alb-1", imageTag: "tag-2")
        let keyB1 = NowPlayingArtworkKey(accountStorageKey: scopeB.storageKey, albumID: "jf:alb-1", imageTag: "tag-1")

        #expect(keyA1 != keyA2)
        #expect(keyA1.opaqueDigest != keyA2.opaqueDigest)
        #expect(keyA1 != keyB1)
        #expect(keyA1.opaqueDigest != keyB1.opaqueDigest)
    }

    // MARK: - Shared Widget Storage, Artwork Bounding & Stale-Account Safety

    @Test("Widget store persists bounded downscaled artwork, prunes orphans, and rejects invalid image bytes")
    func widgetArtworkStorageAndPruning() throws {
        let tempDir = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let tracker = SessionEpochTracker()
        let scope = AccountScope(serverID: "srv-a", userID: "alice")
        let token = tracker.activate(scope: scope)
        let reloads = LockedInt()

        let store = NowPlayingWidgetSnapshotStore(
            directoryURL: tempDir,
            epochTracker: tracker,
            onTimelineReloadNeeded: { reloads.increment() }
        )

        let oversizedPNG = try makeSyntheticPNGData(width: 900, height: 900, r: 220, g: 80, b: 50)
        let palette = WidgetArtworkProcessor.extractPalette(from: oversizedPNG)
        #expect(palette != nil)

        let snap1 = NowPlayingWidgetSnapshot(
            accountStorageKey: scope.storageKey,
            sessionEpoch: token.epoch,
            trackID: "jf:t1",
            trackTitle: "Opening",
            artistName: "Artist",
            albumTitle: "Album 1",
            duration: 210,
            elapsed: 15,
            playbackState: .playing,
            artworkKey: "art-key-1",
            palette: palette
        )

        #expect(store.publish(snap1, artworkData: oversizedPNG, writeGuard: .authenticated(token)))
        let loaded1 = try #require(store.loadSnapshot())
        let artFilename1 = try #require(loaded1.artworkFilename)
        let loadedArtBytes1 = try #require(store.loadArtworkData(for: loaded1))
        #expect(loadedArtBytes1.count <= WidgetArtworkProcessor.defaultMaxByteCount)

        // Verify downscaled dimensions <= 400px.
        let source = try #require(CGImageSourceCreateWithData(loadedArtBytes1 as CFData, nil))
        let cgImage = try #require(CGImageSourceCreateImageAtIndex(source, 0, nil))
        #expect(max(cgImage.width, cgImage.height) <= WidgetArtworkProcessor.defaultMaxPixelDimension)

        // Updating position without artworkData retains existing artwork file.
        let snap1Paused = NowPlayingWidgetSnapshot(
            accountStorageKey: scope.storageKey,
            sessionEpoch: token.epoch,
            trackID: "jf:t1",
            trackTitle: "Opening",
            artistName: "Artist",
            albumTitle: "Album 1",
            duration: 210,
            elapsed: 25,
            playbackState: .paused,
            artworkKey: "art-key-1"
        )
        #expect(store.publish(snap1Paused, artworkData: nil, writeGuard: .authenticated(token)))
        let loadedPaused = try #require(store.loadSnapshot())
        #expect(loadedPaused.artworkFilename == artFilename1)
        #expect(loadedPaused.palette == palette)
        #expect(store.loadArtworkData(for: loadedPaused) != nil)

        let singleEncode = try #require(WidgetArtworkProcessor.prepareWidgetArtworkData(from: cgImage))
        #expect(store.attachArtwork(cgImage, forArtworkKey: "art-key-1", writeGuard: .authenticated(token)))
        #expect(store.loadArtworkData(for: loadedPaused) == singleEncode)

        // Switching to track 2 with new artwork writes cover 2 and prunes cover 1.
        let secondPNG = try makeSyntheticPNGData(width: 256, height: 256, r: 40, g: 120, b: 210)
        let snap2 = NowPlayingWidgetSnapshot(
            accountStorageKey: scope.storageKey,
            sessionEpoch: token.epoch,
            trackID: "jf:t2",
            trackTitle: "Finale",
            artistName: "Artist",
            albumTitle: "Album 2",
            duration: 190,
            elapsed: 0,
            playbackState: .playing,
            artworkKey: "art-key-2"
        )
        #expect(store.publish(snap2, artworkData: secondPNG, writeGuard: .authenticated(token)))
        let loaded2 = try #require(store.loadSnapshot())
        let artFilename2 = try #require(loaded2.artworkFilename)
        #expect(artFilename2 != artFilename1)
        #expect(!store.attachArtwork(oversizedPNG, forArtworkKey: "art-key-1", writeGuard: .authenticated(token)))
        #expect(store.loadSnapshot()?.trackID == "jf:t2")

        let artDir = try #require(store.artworkDirectoryURL)
        let files = try FileManager.default.contentsOfDirectory(atPath: artDir.path)
        #expect(files == [artFilename2])

        // Corrupted artwork bytes are rejected safely without crashing.
        #expect(WidgetArtworkProcessor.prepareWidgetArtworkData(from: Data("not-an-image".utf8)) == nil)
        #expect(reloads.value >= 3)
    }

    @Test func sameAlbumSharesCover() throws {
        let songs = makeTestAlbum().songs
        let keys = try songs.map { song in
            let queue = PlaybackQueue(songs: [song])
            return try #require(NowPlayingTrackState.from(queue: queue, engineState: .playing)).artworkKey
        }
        #expect(Set(keys).count == 1)
        #expect(keys.first?.fallbackTrackID == "track-1")
    }

    @Test("Widget snapshots project regular ticks and persist new positions and favorite availability")
    func widgetProgressAndFavoriteAvailability() throws {
        let directory = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let reloads = LockedInt()
        let store = NowPlayingWidgetSnapshotStore(directoryURL: directory, onTimelineReloadNeeded: { reloads.increment() })
        let start = Date(timeIntervalSince1970: 1_800_000_000.75)
        func snapshot(_ elapsed: Double, after seconds: Double, online: Bool = false) -> NowPlayingWidgetSnapshot {
            let favorite: NowPlayingFavoriteState = online ? .favorite : .readOnly(currentlyFavorite: true)
            return NowPlayingWidgetSnapshot(
                accountStorageKey: nil, sessionEpoch: 0, trackID: "one", trackTitle: "One",
                artistName: "Artist", albumTitle: "Album", duration: 180, elapsed: elapsed,
                playbackState: .playing, isFavorite: favorite.isFavorite, canFavorite: favorite.isToggleable,
                updatedAt: start.addingTimeInterval(seconds)
            )
        }
        let guardToken = SystemMediaWriteGuard.signedOut(epoch: 0)
        #expect(store.publish(snapshot(7, after: 0), writeGuard: guardToken))
        for tick in 1...25 {
            #expect(store.publish(snapshot(7 + Double(tick), after: Double(tick)), writeGuard: guardToken))
        }
        let first = try #require(store.loadSnapshot())
        #expect(first.updatedAt == start)
        #expect(first.projectedElapsed(at: start.addingTimeInterval(25)) == 32)
        #expect(first.isFavorite && !first.canFavorite)
        #expect(reloads.value == 1)
        #expect(store.publish(snapshot(60, after: 26), writeGuard: guardToken))
        #expect(store.loadSnapshot()?.elapsed == 60)
        #expect(store.publish(snapshot(61, after: 27, online: true), writeGuard: guardToken))
        #expect(store.loadSnapshot()?.canFavorite == true)
        #expect(reloads.value == 3)
    }

    @Test("Sign-out and account switch purge widget artifacts and reject stale in-flight writes")
    func staleAccountSafetyAcrossSignOutAndAccountSwitch() throws {
        let tempDir = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let tracker = SessionEpochTracker()
        let reloads = LockedInt()
        let store = NowPlayingWidgetSnapshotStore(
            directoryURL: tempDir,
            epochTracker: tracker,
            onTimelineReloadNeeded: { reloads.increment() }
        )

        // Signed-out local playback writes under epoch 0.
        let localSnap = NowPlayingWidgetSnapshot(
            accountStorageKey: nil,
            sessionEpoch: 0,
            trackID: "fixture:1",
            trackTitle: "Fixture Track",
            artistName: "Local",
            albumTitle: "Fixtures",
            duration: 60,
            elapsed: 5,
            playbackState: .playing,
            artworkKey: "local-art"
        )
        #expect(store.publish(localSnap, writeGuard: .signedOut(epoch: 0)))
        #expect(store.loadSnapshot()?.trackTitle == "Fixture Track")

        // Account A signs in (epoch 1) — stale signed-out write at epoch 0 is rejected.
        let scopeA = AccountScope(serverID: "srv-1", userID: "alice")
        let tokenA = tracker.activate(scope: scopeA)
        store.purgeStaleArtifacts(forActiveAccountStorageKey: scopeA.storageKey, epoch: tokenA.epoch)
        #expect(!store.hasPersistedArtifacts())
        #expect(!store.publish(localSnap, writeGuard: .signedOut(epoch: 0)))

        // Account A publishes track + artwork.
        let artA = try makeSyntheticPNGData(width: 200, height: 200)
        let snapA = NowPlayingWidgetSnapshot(
            accountStorageKey: scopeA.storageKey,
            sessionEpoch: tokenA.epoch,
            trackID: "jf:alice-secret",
            trackTitle: "Alice Secret Track",
            artistName: "Alice Artist",
            albumTitle: "Alice Album",
            duration: 240,
            elapsed: 30,
            playbackState: .playing,
            artworkKey: "alice-art"
        )
        #expect(store.publish(snapA, artworkData: artA, writeGuard: .authenticated(tokenA)))
        #expect(store.hasPersistedArtifacts())

        // Account A signs out (epoch 2).
        _ = tracker.invalidateCurrentSession()
        store.clearAll()
        #expect(!store.hasPersistedArtifacts())
        #expect(store.loadSnapshot() == nil)

        // Late async callback from Account A attempts to publish snapshot and attach artwork -> BOTH rejected.
        #expect(!store.publish(snapA, artworkData: artA, writeGuard: .authenticated(tokenA)))
        #expect(!store.attachArtwork(artA, forArtworkKey: "alice-art", writeGuard: .authenticated(tokenA)))
        #expect(!store.hasPersistedArtifacts())

        // Simulate Account A crash residue on disk before Account B signs in.
        let rawStoreNoTracker = NowPlayingWidgetSnapshotStore(directoryURL: tempDir)
        let residue = NowPlayingWidgetSnapshot(
            accountStorageKey: scopeA.storageKey,
            sessionEpoch: tokenA.epoch,
            trackID: "jf:residue",
            trackTitle: "Stale Residue",
            artistName: "Alice",
            albumTitle: "Residue",
            duration: 120,
            elapsed: 10,
            playbackState: .paused,
            artworkKey: "residue"
        )
        #expect(rawStoreNoTracker.publish(residue, artworkData: artA, writeGuard: .authenticated(tokenA)))
        #expect(rawStoreNoTracker.hasPersistedArtifacts())

        // Account B activates (epoch 3): separate reader checking Account B never sees Account A's residue,
        // and purgeStaleArtifacts wipes disk cleanly.
        let scopeB = AccountScope(serverID: "srv-1", userID: "bob")
        let tokenB = tracker.activate(scope: scopeB)
        #expect(rawStoreNoTracker.loadSnapshot(expectedAccountStorageKey: scopeB.storageKey, requireMatchingAccountKey: true) == nil)
        #expect(store.loadSnapshot() == nil)

        store.purgeStaleArtifacts(forActiveAccountStorageKey: scopeB.storageKey, epoch: tokenB.epoch)
        #expect(!store.hasPersistedArtifacts())
        #expect(rawStoreNoTracker.loadSnapshot() == nil)
    }

    @Test("Path traversal artwork filenames and unknown schema versions are rejected safely")
    func pathTraversalAndUnknownSchemaRejected() throws {
        let tempDir = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: tempDir) }

        #expect(NowPlayingWidgetSnapshot.validatedSafeFilename("../secret.jpg") == nil)
        #expect(NowPlayingWidgetSnapshot.validatedSafeFilename("dir/cover.jpg") == nil)
        #expect(NowPlayingWidgetSnapshot.validatedSafeFilename("..") == nil)
        #expect(NowPlayingWidgetSnapshot.validatedSafeFilename("cover-abc123.jpg") == "cover-abc123.jpg")

        let futureJSON = """
        {
          "schemaVersion": 999,
          "accountStorageKey": null,
          "sessionEpoch": 0,
          "trackID": "t1",
          "trackTitle": "Future",
          "artistName": "Artist",
          "albumTitle": "Album",
          "duration": 100,
          "elapsed": 10,
          "playbackState": "paused",
          "updatedAt": "2026-12-15T00:00:00Z"
        }
        """
        let store = NowPlayingWidgetSnapshotStore(directoryURL: tempDir)
        let snapshotURL = try #require(store.snapshotFileURL)
        try Data(futureJSON.utf8).write(to: snapshotURL, options: [.atomic])
        #expect(store.loadSnapshot() == nil)
    }

    // MARK: - Reload Policy & Timeline Planner

    @Test("Reload policy skips routine playback progress ticks and reloads on seeks or state changes")
    func reloadBudgetPolicy() {
        let t0 = Date(timeIntervalSince1970: 1_760_000_000)
        let base = NowPlayingWidgetSnapshot(
            accountStorageKey: nil,
            sessionEpoch: 0,
            trackID: "t1",
            trackTitle: "Track 1",
            artistName: "Artist",
            albumTitle: "Album",
            duration: 240,
            elapsed: 30,
            playbackState: .playing,
            isFavorite: false,
            artworkKey: "art-1",
            updatedAt: t0
        )

        // Routine 1-second progress tick -> no reload needed.
        let tick1s = NowPlayingWidgetSnapshot(
            accountStorageKey: nil,
            sessionEpoch: 0,
            trackID: "t1",
            trackTitle: "Track 1",
            artistName: "Artist",
            albumTitle: "Album",
            duration: 240,
            elapsed: 31,
            playbackState: .playing,
            isFavorite: false,
            artworkKey: "art-1",
            updatedAt: t0.addingTimeInterval(1)
        )
        #expect(!NowPlayingWidgetReloadPolicy.shouldReloadTimeline(previous: base, next: tick1s))

        // Manual seek forward by 30s -> reload needed.
        let sought = NowPlayingWidgetSnapshot(
            accountStorageKey: nil,
            sessionEpoch: 0,
            trackID: "t1",
            trackTitle: "Track 1",
            artistName: "Artist",
            albumTitle: "Album",
            duration: 240,
            elapsed: 60,
            playbackState: .playing,
            isFavorite: false,
            artworkKey: "art-1",
            updatedAt: t0.addingTimeInterval(1)
        )
        #expect(NowPlayingWidgetReloadPolicy.shouldReloadTimeline(previous: base, next: sought))

        // Favorite toggle -> reload needed.
        let favorited = NowPlayingWidgetSnapshot(
            accountStorageKey: nil,
            sessionEpoch: 0,
            trackID: "t1",
            trackTitle: "Track 1",
            artistName: "Artist",
            albumTitle: "Album",
            duration: 240,
            elapsed: 31,
            playbackState: .playing,
            isFavorite: true,
            artworkKey: "art-1",
            updatedAt: t0.addingTimeInterval(1)
        )
        #expect(NowPlayingWidgetReloadPolicy.shouldReloadTimeline(previous: base, next: favorited))

        // Clear to nil -> reload needed.
        #expect(NowPlayingWidgetReloadPolicy.shouldReloadTimeline(previous: base, next: nil))
    }

    @Test("Timeline planner schedules track-end transition while playing and downgrades stale playing snapshots")
    func timelinePlanningAndStalenessDowngrade() {
        let t0 = Date(timeIntervalSince1970: 1_760_000_000)

        // Idle / empty snapshot -> single nil entry, .never.
        let idlePlan = NowPlayingWidgetTimelinePlanner.makePlan(snapshot: nil, now: t0)
        #expect(idlePlan.entries.count == 1)
        #expect(idlePlan.entries[0].snapshot == nil)
        #expect(idlePlan.refreshPolicy == .never)

        // Playing last track in queue with 60s left -> 2 entries (playing at t0, ended at t0+60s), .atEnd.
        let playingLastTrack = NowPlayingWidgetSnapshot(
            accountStorageKey: nil,
            sessionEpoch: 0,
            trackID: "t-last",
            trackTitle: "Outro",
            artistName: "Artist",
            albumTitle: "Album",
            duration: 100,
            elapsed: 40,
            playbackState: .playing,
            queueIndex: 2,
            queueCount: 3,
            updatedAt: t0
        )
        let activePlan = NowPlayingWidgetTimelinePlanner.makePlan(snapshot: playingLastTrack, now: t0)
        #expect(activePlan.entries.count == 2)
        #expect(activePlan.refreshPolicy == .atEnd)
        #expect(activePlan.entries[0].snapshot?.playbackState == .playing)
        #expect(activePlan.entries[1].date == t0.addingTimeInterval(60))
        #expect(activePlan.entries[1].snapshot?.playbackState == .ended)
        #expect(activePlan.entries[1].snapshot?.isAtQueueEnd == true)

        // Stale playing snapshot read 5 minutes after track should have ended -> immediately downgraded.
        let stalePlan = NowPlayingWidgetTimelinePlanner.makePlan(
            snapshot: playingLastTrack,
            now: t0.addingTimeInterval(360)
        )
        #expect(stalePlan.entries.count == 1)
        #expect(stalePlan.refreshPolicy == .never)
        #expect(stalePlan.entries[0].snapshot?.playbackState == .ended)
        #expect(stalePlan.entries[0].snapshot?.isAtQueueEnd == true)
    }

    @Test("Repeat survives widget snapshot storage and prevents a predicted queue end")
    func repeatingTimelineDoesNotPredictQueueEnd() throws {
        let directory = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = NowPlayingWidgetSnapshotStore(directoryURL: directory)
        let start = Date(timeIntervalSince1970: 1_760_000_000)
        let songs = makeTestAlbum(trackCount: 1).songs
        var queue = PlaybackQueue(songs: songs)
        queue.resume()
        queue.seek(to: 40)

        for mode in [PlaybackQueue.RepeatMode.one, .all] {
            queue.repeatMode = mode
            let state = try #require(NowPlayingTrackState.from(queue: queue, engineState: .playing))
            let snapshot = NowPlayingWidgetSnapshot(state: state, updatedAt: start)
            #expect(store.publish(snapshot, writeGuard: .signedOut(epoch: 0)))
            let published = try #require(store.loadSnapshot())
            #expect(published.repeatMode == mode)
            let plan = NowPlayingWidgetTimelinePlanner.makePlan(snapshot: published, now: start)
            let projectedEnd = try #require(plan.entries.last?.snapshot)
            #expect(projectedEnd.playbackState == .paused)
            #expect(!projectedEnd.isAtQueueEnd)
        }
    }

    @Test("A short paused seek reloads the widget timeline")
    func pausedSeekReloadsTimeline() throws {
        let start = Date(timeIntervalSince1970: 1_760_000_000)
        let songs = makeTestAlbum(trackCount: 1).songs
        var queue = PlaybackQueue(songs: songs, position: 40)
        let previous = NowPlayingWidgetSnapshot(
            state: try #require(NowPlayingTrackState.from(queue: queue, engineState: .paused)), updatedAt: start
        )
        queue.seek(to: 41)
        let sought = NowPlayingWidgetSnapshot(
            state: try #require(NowPlayingTrackState.from(queue: queue, engineState: .paused)), updatedAt: start.addingTimeInterval(1)
        )
        #expect(NowPlayingWidgetReloadPolicy.shouldReloadTimeline(previous: previous, next: sought))
    }
}
