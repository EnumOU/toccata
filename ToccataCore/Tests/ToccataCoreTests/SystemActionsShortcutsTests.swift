import Foundation
import os
import Testing
@testable import ToccataCore

private struct DeterministicRNG: RandomNumberGenerator {
    var state: UInt64 = 0x1234_5678_9ABC_DEF0
    mutating func next() -> UInt64 {
        state = state &* 6364136223846793005 &+ 1442695040888963407
        return state
    }
}

private final class SystemActionsMockTransport: HTTPTransport, @unchecked Sendable {
    typealias Handler = @Sendable (URLRequest) async throws -> (Data, HTTPURLResponse)

    private let lock = OSAllocatedUnfairLock(initialState: [URLRequest]())
    private let handler: Handler

    var requests: [URLRequest] { lock.withLock { $0 } }

    init(handler: @escaping Handler) {
        self.handler = handler
    }

    func data(for request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        lock.withLock { $0.append(request) }
        return try await handler(request)
    }

    func stream(for request: URLRequest) async throws -> HTTPResponseChunkStream {
        let url = request.url ?? URL(string: "https://example.invalid")!
        let response = HTTPURLResponse(url: url, statusCode: 404, httpVersion: nil, headerFields: nil)!
        return HTTPResponseChunkStream(response: response, chunks: AsyncThrowingStream { $0.finish() })
    }
}

@Suite("SystemActions Shortcuts & App Intents")
struct SystemActionsShortcutsTests {

    @Test("Named playback treats contextual keywords as literal titles")
    func namedPlaybackUsesLiteralTitles() throws {
        let base = SystemActionsTestFixture.makeStandardSnapshot().snapshot
        let song = try #require(base.library.songs.first)
        let playlist = Playlist(id: "named-favorites", title: "Favorites", songs: [song])
        let snapshot = SystemActionsLibrarySnapshot(
            library: Library(albums: base.library.albums, playlists: [playlist])
        )
        for kind in [SystemNamedPlayKind.any, .playlist] {
            let plan = SystemQuickPlayPlanner.planNamedPlay(query: playlist.title, kind: kind, in: snapshot)
            guard case let .replaceAndPlay(songs, _, _, source, _, _) = plan else {
                Issue.record("Expected playback of the playlist named Favorites")
                continue
            }
            #expect(songs.map(\.id) == [song.id])
            #expect(source == .playlist(playlist.id))
        }
    }

    @Test("Quick Play plans all modes respecting exclusions and offline downloads")
    func quickPlayModes() {
        let fixture = SystemActionsTestFixture.makeStandardSnapshot(
            ignoredSongIDs: ["jf:t2"],
            favoriteSongIDs: ["jf:t1", "jf:t2"],
            downloadedSongIDs: ["jf:t3"],
            currentSongID: "jf:t1"
        )
        let snapshot = fixture.snapshot

        // Resume
        #expect(SystemQuickPlayPlanner.planQuickPlay(.resume, in: snapshot) == .resumeCurrentQueue)

        // Shuffle All omits ignored jf:t2
        if case let .replaceAndPlay(songs, _, shuffled, _, _, _) = SystemQuickPlayPlanner.planQuickPlay(.shuffleAll, in: snapshot) {
            #expect(shuffled)
            #expect(!songs.map(\.id).contains("jf:t2"))
            #expect(Set(songs.map(\.id)) == Set(["jf:t1", "jf:t3"]))
        } else {
            Issue.record("Expected shuffleAll plan")
        }

        // Shuffle Favorites omits ignored favorite jf:t2
        if case let .replaceAndPlay(songs, _, shuffled, source, _, _) = SystemQuickPlayPlanner.planQuickPlay(.shuffleFavorites, in: snapshot) {
            #expect(source == .favorites)
            #expect(shuffled)
            #expect(songs.map(\.id) == ["jf:t1"])
        } else {
            Issue.record("Expected shuffleFavorites plan")
        }

        // Shuffle Downloads includes only downloaded eligible songs
        if case let .replaceAndPlay(songs, _, shuffled, source, _, _) = SystemQuickPlayPlanner.planQuickPlay(.shuffleDownloads, in: snapshot) {
            #expect(source == .downloads)
            #expect(shuffled)
            #expect(songs.map(\.id) == ["jf:t3"])
        } else {
            Issue.record("Expected shuffleDownloads plan")
        }

        // Random Album uses deterministic RNG
        var rng = DeterministicRNG()
        if case let .replaceAndPlay(songs, _, shuffled, source, _, _) = SystemQuickPlayPlanner.planQuickPlay(.randomAlbum, in: snapshot, using: &rng) {
            #expect(!shuffled)
            #expect(!songs.isEmpty)
            #expect(!songs.map(\.id).contains("jf:t2"))
            #expect(source != nil)
        } else {
            Issue.record("Expected randomAlbum plan")
        }

        // Recently Added puts newest album first
        if case let .replaceAndPlay(songs, _, _, _, _, _) = SystemQuickPlayPlanner.planQuickPlay(.recentlyAdded, in: snapshot) {
            #expect(songs.first?.album.id == "jf:alb-2")
        } else {
            Issue.record("Expected recentlyAdded plan")
        }

        // Most Played orders by playCount descending
        if case let .replaceAndPlay(songs, _, _, _, _, _) = SystemQuickPlayPlanner.planQuickPlay(.mostPlayed, in: snapshot) {
            #expect(songs.first?.id == "jf:t3")
        } else {
            Issue.record("Expected mostPlayed plan")
        }
    }

    @Test("Named Play supports entity filtering, shuffle, and queue placement")
    func namedPlayShortcutPlanning() {
        let fixture = SystemActionsTestFixture.makeStandardSnapshot()
        let snapshot = fixture.snapshot

        let plan = SystemQuickPlayPlanner.planNamedPlay(
            query: "Evening Focus",
            kind: .playlist,
            shuffled: true,
            placement: .playNow,
            in: snapshot
        )
        if case let .replaceAndPlay(songs, _, shuffled, source, _, _) = plan {
            #expect(songs.count == 3)
            #expect(shuffled)
            #expect(source == .playlist("pl-1"))
        } else {
            Issue.record("Expected named playlist plan, got \(plan)")
        }

        let enqueuePlan = SystemQuickPlayPlanner.planNamedPlay(
            query: "Sunburst",
            kind: .song,
            shuffled: false,
            placement: .playNext,
            in: snapshot
        )
        if case let .enqueue(songs, placement, _) = enqueuePlan {
            #expect(songs.map(\.id) == ["jf:t1"])
            #expect(placement == .playNext)
        } else {
            Issue.record("Expected named playNext enqueue plan, got \(enqueuePlan)")
        }
    }

    @Test("Current Track Info produces redacted metadata and toccata://now-playing link")
    func currentTrackInfoSnapshot() {
        let fixture = SystemActionsTestFixture.makeStandardSnapshot(
            favoriteSongIDs: ["jf:t1"],
            downloadedSongIDs: ["jf:t1"],
            currentSongID: "jf:t1",
            isPlaying: true,
            position: 42.5,
            formatSummary: "FLAC · 44.1 kHz"
        )
        let info = SystemCurrentTrackInfo.from(snapshot: fixture.snapshot)
        #expect(info != nil)
        #expect(info?.title == "Sunburst")
        #expect(info?.artist == "Aurora")
        #expect(info?.albumTitle == "Northern Light")
        #expect(info?.isPlaying == true)
        #expect(info?.isFavorite == true)
        #expect(info?.isDownloaded == true)
        #expect(info?.positionSeconds == 42.5)
        #expect(info?.formatSummary == "FLAC · 44.1 kHz")
        #expect(info?.nowPlayingURL == URL(string: "toccata://now-playing")!)
        #expect(info?.spokenSummary == "Playing \"Sunburst\" by Aurora from Northern Light.")
    }

    @Test("Equalizer preset selector resolves by ID or name and preserves normalization independence")
    @MainActor
    func equalizerPresetSelection() throws {
        let store = InMemoryEqualizerSettingsStore()
        let controller = EqualizerSettingsController(store: store)
        controller.setUseTrackNormalizationGain(true)
        controller.setEQEnabled(false)

        let bassBoost = try controller.saveNewPreset(
            named: "Warm Bass",
            bands: [4.5, 2.5, 0, -0.5, 1.0, 2.0],
            gainDB: -1.5
        )
        _ = try controller.saveNewPreset(
            named: "Vocal Clarity",
            bands: [-1.0, 0, 2.5, 3.0, 1.5, 0],
            gainDB: 0
        )

        // Select by case-insensitive name and enable EQ
        let selected = try SystemEqualizerPresetSelector.applyPreset(
            name: "warm bass",
            enableEqualizer: true,
            on: controller
        )
        #expect(selected.id == bassBoost.id)
        #expect(controller.selectedPresetID == bassBoost.id)
        #expect(controller.bands == bassBoost.bands)
        #expect(controller.gainDB == -1.5)
        #expect(controller.eqEnabled == true)
        #expect(controller.useTrackNormalizationGain == true)

        // Unknown preset throws actionable error and keeps active preset intact
        #expect(throws: SystemEqualizerActionError.presetNotFound("Nonexistent")) {
            _ = try SystemEqualizerPresetSelector.applyPreset(name: "Nonexistent", on: controller)
        }
        #expect(controller.selectedPresetID == bassBoost.id)
    }

    @Test("Server address switcher verifies public server identity before switching and preserves account identity")
    func verifiedPrimaryAlternateAddressSwitch() async throws {
        let primaryAddress = try JellyfinServerAddress(rawString: "https://home.example.test:8920")
        let alternateAddress = try JellyfinServerAddress(rawString: "https://remote.example.test/jellyfin")
        let session = JellyfinSession(
            serverAddress: primaryAddress,
            serverID: "srv-abc-123",
            serverName: "Home Jellyfin",
            serverVersion: "10.10.0",
            userID: "usr-001",
            userName: "Listener",
            accessToken: "secret-token-xyz",
            deviceID: "dev-1",
            deviceName: "Toccata"
        )

        let addressStore = InMemoryJellyfinServerAddressStore()
        let manager = JellyfinServerAddressManager(store: addressStore)
        try manager.saveAlternateAddress(alternateAddress.displayString, for: session)

        // Case 1: Verified server ID matches -> switches cleanly without sending credentials to /System/Info/Public
        let transport = SystemActionsMockTransport { request in
            #expect(request.value(forHTTPHeaderField: "Authorization") == nil)
            #expect(request.value(forHTTPHeaderField: "X-Emby-Token") == nil)
            let url = request.url!
            let payload = #"{"Id":"srv-abc-123","ServerName":"Home Jellyfin","Version":"10.10.1"}"#
            let response = HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil)!
            return (Data(payload.utf8), response)
        }
        let client = JellyfinClient(transport: transport)
        let committedSession = OSAllocatedUnfairLock<JellyfinSession?>(initialState: nil)

        let summary = try await SystemServerAddressSwitcher.switchAddress(
            to: .alternate,
            session: session,
            client: client,
            manager: manager
        ) { updated in
            committedSession.withLock { $0 = updated }
        }

        #expect(summary.activeSlot == .alternate)
        #expect(summary.didSwitch == true)
        let updated = committedSession.withLock { $0 }
        #expect(updated?.serverAddress.isEquivalent(to: alternateAddress) == true)
        #expect(updated?.serverID == session.serverID)
        #expect(updated?.userID == session.userID)
        #expect(updated?.accessToken == session.accessToken)

        // Toggle back to primary
        let backSummary = try await SystemServerAddressSwitcher.switchAddress(
            to: .toggle,
            session: updated,
            client: client,
            manager: manager
        ) { next in
            committedSession.withLock { $0 = next }
        }
        #expect(backSummary.activeSlot == .primary)
        #expect(backSummary.didSwitch == true)

        // Case 2: Server ID mismatch is rejected and never commits credentials
        let mismatchTransport = SystemActionsMockTransport { request in
            let url = request.url!
            let payload = #"{"Id":"other-server-999","ServerName":"Other Server","Version":"10.10.0"}"#
            let response = HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil)!
            return (Data(payload.utf8), response)
        }
        let mismatchClient = JellyfinClient(transport: mismatchTransport)
        let mismatchCommitted = OSAllocatedUnfairLock(initialState: false)

        await #expect(throws: SystemAddressSwitchActionError.addressSwitchFailed(
            .serverIdentityMismatch(expectedServerName: "Home Jellyfin", actualServerName: "Other Server")
        )) {
            _ = try await SystemServerAddressSwitcher.switchAddress(
                to: .alternate,
                session: session,
                client: mismatchClient,
                manager: manager
            ) { _ in
                mismatchCommitted.withLock { $0 = true }
            }
        }
        #expect(mismatchCommitted.withLock { $0 } == false)
    }
}
