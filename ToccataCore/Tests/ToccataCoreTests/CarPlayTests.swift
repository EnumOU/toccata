import Foundation
import Testing
@testable import ToccataCore

@MainActor
private final class CarPlayLimitsFixture {
    var limits: CarPlayLimits

    init(_ limits: CarPlayLimits = .standard) {
        self.limits = limits
    }
}

@MainActor
private final class PhonePlaybackFixture: CarPlayPlaybackBackend {
    var library: Library
    var recentlyPlayed: [Album]
    var recentSources: [RecentPlaybackSource] = []
    var downloads: Set<Album.ID>
    var favorites: Set<Song.ID>
    var omittedFromShuffle: Set<Song.ID> = []
    var browseMetadata = BrowseMetadataSnapshot.empty
    var carPlayLibraryRevision: UUID?
    var carPlayOfflineSongIDs: Set<Song.ID>?
    var canFavorite = true
    var lastSource: RecentPlaybackSource?
    var shuffleLibrarySongs: [Song] { library.songs.filter { !omittedFromShuffle.contains($0.id) } }

    func execute(_ request: BrowsePlayRequest?) {
        lastSource = request?.source
        request?.apply(to: &queue)
    }

    func carPlayFavoriteAction(for song: Song) -> (@MainActor () -> Void)? {
        guard canFavorite else { return nil }
        return { [weak self] in self?.toggleFavorite(song.id) }
    }

    var queue: PlaybackQueue {
        didSet {
            if queue.isPlaying, let song = queue.current, !oldValue.isPlaying || oldValue.current?.id != song.id {
                let album = song.album
                recentlyPlayed.removeAll { $0.id == album.id }
                recentlyPlayed.insert(album, at: 0)
            }
        }
    }

    var favoriteSongs: [Song] {
        library.songs.filter { favorites.contains($0.id) }
    }

    var partialDownloadIDs: Set<Song.ID>?
    var downloadedAlbums: [Album] {
        if let ids = partialDownloadIDs { return library.albums.compactMap { $0.selectingSongs(in: ids) } }
        return library.albums.filter { downloads.contains($0.id) }
    }

    init(
        library: Library = SampleLibrary.library,
        recentlyPlayed: [Album] = SampleLibrary.recentlyPlayed,
        downloads: Set<Album.ID> = SampleLibrary.downloads,
        favorites: Set<Song.ID> = SampleLibrary.favorites,
        queue: PlaybackQueue = PlaybackQueue(songs: SampleLibrary.queue, position: 84)
    ) {
        self.library = library
        self.recentlyPlayed = recentlyPlayed
        self.downloads = downloads
        self.favorites = favorites
        self.queue = queue
    }

    func toggleFavorite(_ songID: Song.ID) {
        if !favorites.insert(songID).inserted {
            favorites.remove(songID)
        }
    }

    func toggleDownload(_ albumID: Album.ID) {
        if !downloads.insert(albumID).inserted {
            downloads.remove(albumID)
        }
    }
}

@MainActor
@Suite("CarPlay preview browsing and shared queue commands")
struct CarPlayTests {
    @Test func noSelectionBeforeFirstPlayback() {
        let phone = PhonePlaybackFixture(queue: PlaybackQueue())
        let controller = CarPlayController(backend: phone)
        #expect(controller.nowPlaying == nil)
        _ = controller.perform(.play(.album(SampleLibrary.featured.id)))
        #expect(phone.queue.isPlaying)
        #expect(phone.queue.current?.album.id == SampleLibrary.featured.id)
        #expect(controller.nowPlaying != nil)
    }

    @Test func downloadedAlbumRechecksIndividualFilesWhenTapped() throws {
        let phone = PhonePlaybackFixture()
        let controller = CarPlayController(backend: phone, limits: .standard)
        let album = try #require(phone.library.albums.first { $0.songs.count >= 2 })
        let saved = album.songs[1]
        phone.partialDownloadIDs = [saved.id]
        let row = try #require(controller.page(for: .downloads).sections.first?.rows.first)
        guard case let .opened(page) = controller.perform(row.action) else {
            Issue.record("Missing downloaded album")
            return
        }
        let play = try #require(page.sections.first?.rows.first)
        _ = controller.perform(play.action)
        #expect(phone.queue.entries.map(\.song.id) == [saved.id])
        let before = phone.queue.entries
        phone.partialDownloadIDs = []
        _ = controller.perform(play.action)
        #expect(phone.queue.entries == before)
    }

    @Test func shuffleAllResolvesEligibilityWhenTapped() throws {
        let phone = PhonePlaybackFixture()
        let controller = CarPlayController(backend: phone, limits: .standard)
        let row = try #require(controller.page(for: .tab(.home)).sections.first?.rows.first { $0.title == "Shuffle All" })
        let excluded = try #require(phone.library.songs.first)
        phone.omittedFromShuffle = [excluded.id]
        guard case .playbackStarted = controller.perform(row.action) else {
            Issue.record("Expected an eligible queue")
            return
        }
        #expect(phone.queue.entries.map(\.song.id).sorted() == phone.shuffleLibrarySongs.map(\.id).sorted())
        let before = phone.queue.entries
        phone.omittedFromShuffle = Set(phone.library.songs.map(\.id))
        #expect(controller.perform(row.action) == .ignoredStale(.emptySource(.library)))
        #expect(phone.queue.entries == before)
    }

    @Test func homeAndBrowseTabsMatchPhoneFixtures() throws {
        let phone = PhonePlaybackFixture()
        let carPlay = CarPlayController(backend: phone, limits: .standard)

        #expect(carPlay.rootTabs() == [.home, .albums, .artists, .playlists])

        let home = carPlay.page(for: .tab(.home))
        #expect(home.title == "Home")
        #expect(home.sections.count == 2)
        #expect(home.sections[0].header == nil)
        #expect(home.sections[0].rows.map(\.title) == ["Shuffle All", "Favorites", "Downloads"])
        #expect(home.sections[1].header == "Recently played")
        #expect(home.sections[1].rows.map(\.title) == phone.recentlyPlayed.map(\.title))
        #expect(home.sections[1].rows.map(\.detail) == phone.recentlyPlayed.map(\.artist))

        let albumsPage = carPlay.page(for: .tab(.albums))
        #expect(albumsPage.sections.count == 1)
        #expect(albumsPage.sections[0].rows.map(\.title) == phone.library.albums.map(\.title))

        let artistsPage = carPlay.page(for: .tab(.artists))
        #expect(artistsPage.sections[0].rows.map(\.title) == phone.library.artists)
        let bonoboRow = try #require(artistsPage.sections[0].rows.first { $0.title == "Bonobo" })
        guard case .opened(let bonoboPage) = carPlay.perform(bonoboRow.action) else {
            Issue.record("Expected opening Bonobo to return an album list page")
            return
        }
        #expect(bonoboPage.title == "Bonobo")
        #expect(bonoboPage.sections[0].rows.map(\.title) == ["Fragments", "Migration"])

        let playlistsPage = carPlay.page(for: .tab(.playlists))
        #expect(playlistsPage.sections[0].rows.map(\.title) == phone.library.playlists.map(\.title))

        let downloadsRow = try #require(home.sections[0].rows.first { $0.title == "Downloads" })
        guard case .opened(let downloadsPage) = carPlay.perform(downloadsRow.action) else {
            Issue.record("Expected opening Downloads to return a page")
            return
        }
        #expect(downloadsPage.sections[0].rows.map(\.title) == phone.downloadedAlbums.map(\.title))
    }

    @Test func openingAlbumShowsTracksInTrackOrder() throws {
        let phone = PhonePlaybackFixture()
        let carPlay = CarPlayController(backend: phone, limits: .standard)

        let albumsPage = carPlay.page(for: .tab(.albums))
        let migrationRow = try #require(albumsPage.sections[0].rows.first { $0.title == "Migration" })
        guard case .opened(let albumPage) = carPlay.perform(migrationRow.action) else {
            Issue.record("Expected opening Migration to return a song list page")
            return
        }

        let migration = try #require(phone.library.albums.first { $0.id == "migration" })
        let rows = try #require(albumPage.sections.first?.rows)
        #expect(albumPage.title == "Migration")
        #expect(rows.prefix(2).map(\.title) == ["Play", "Shuffle"])
        #expect(rows.dropFirst(2).map(\.title) == migration.tracks.map(\.title))
        #expect(rows.dropFirst(2).allSatisfy { !$0.isPlaying })

        // Verify unordered track fixtures are still presented and played in track-number order.
        let unorderedAlbum = Album(
            id: "unordered-test",
            artist: "Fixture Artist",
            title: "Out of Order",
            year: "2026",
            tracks: [
                Album.Track(number: 3, title: "Third", duration: 180),
                Album.Track(number: 1, title: "First", duration: 120),
                Album.Track(number: 2, title: "Second", duration: 150)
            ]
        )
        let customPhone = PhonePlaybackFixture(
            library: Library(albums: [unorderedAlbum], playlists: []),
            recentlyPlayed: [unorderedAlbum],
            downloads: [],
            favorites: [],
            queue: PlaybackQueue(songs: unorderedAlbum.songs)
        )
        let customCarPlay = CarPlayController(backend: customPhone, limits: .standard)
        let unorderedPage = customCarPlay.page(for: .album(unorderedAlbum.id, fallbackTitle: unorderedAlbum.title))
        let unorderedTrackRows = Array(unorderedPage.sections[0].rows.dropFirst(2))
        #expect(unorderedTrackRows.map(\.title) == ["First", "Second", "Third"])

        let playRow = unorderedPage.sections[0].rows[0]
        _ = customCarPlay.perform(playRow.action)
        #expect(customPhone.queue.entries.map(\.song.title) == ["First", "Second", "Third"])
        #expect(customPhone.queue.current?.title == "First")
    }

    @Test func selectingSongUpdatesPhoneSharedQueueBeforeAndAfter() throws {
        let phone = PhonePlaybackFixture()
        let carPlay = CarPlayController(backend: phone, limits: .standard)

        // Before state from the phone's perspective.
        #expect(!phone.queue.isPlaying)
        #expect(phone.queue.current?.id == "fragments/3")
        #expect(phone.queue.current?.title == "Rosewood")
        #expect(phone.queue.position == 84)
        #expect(phone.recentlyPlayed.first?.id == "awake")

        // Browse Albums -> Migration -> select track 8 ("Kerala").
        let albumsPage = carPlay.page(for: .tab(.albums))
        let migrationRow = try #require(albumsPage.sections[0].rows.first { $0.title == "Migration" })
        guard case .opened(let migrationPage) = carPlay.perform(migrationRow.action) else {
            Issue.record("Expected opening Migration")
            return
        }
        let keralaRow = try #require(migrationPage.sections[0].rows.first { $0.title == "Kerala" })
        guard case .playbackStarted(let transition) = carPlay.perform(keralaRow.action) else {
            Issue.record("Expected selecting Kerala to start playback")
            return
        }

        let migration = try #require(phone.library.albums.first { $0.id == "migration" })
        #expect(transition.before.currentSongID == "fragments/3")
        #expect(transition.before.position == 84)
        #expect(!transition.before.isPlaying)
        #expect(transition.before.recentlyPlayedAlbumIDs.first == "awake")

        // After state verified directly on the phone's single shared queue.
        #expect(phone.queue.isPlaying)
        #expect(!phone.queue.isShuffled)
        #expect(phone.queue.index == 7)
        #expect(phone.queue.position == 0)
        #expect(phone.queue.current?.id == "migration/8")
        #expect(phone.queue.current?.title == "Kerala")
        #expect(phone.queue.entries.map(\.song.id) == migration.songs.map(\.id))
        #expect(phone.recentlyPlayed.first?.id == "migration")

        // Transition snapshot matches the live phone queue identically (including Entry UUIDs).
        #expect(transition.after.entryIDs == phone.queue.entries.map(\.id))
        #expect(transition.after.currentSongID == "migration/8")
        #expect(transition.after.index == 7)
        #expect(transition.after.isPlaying)
        #expect(transition.after.recentlyPlayedAlbumIDs.first == "migration")

        // Re-rendered CarPlay pages reflect the new shared state.
        let refreshedAlbum = carPlay.page(for: .album("migration", fallbackTitle: "Migration"))
        let playingTitles = refreshedAlbum.sections[0].rows.filter(\.isPlaying).map(\.title)
        #expect(playingTitles == ["Kerala"])

        let refreshedHome = carPlay.page(for: .tab(.home))
        #expect(refreshedHome.sections[1].rows.first?.title == "Migration")
    }

    @Test func playAlbumCommandReplacesPhoneQueueInOrder() throws {
        let phone = PhonePlaybackFixture()
        let carPlay = CarPlayController(backend: phone, limits: .standard)

        let home = carPlay.page(for: .tab(.home))
        let islesRow = try #require(home.sections[1].rows.first { $0.title == "Isles" })
        guard case .opened(let islesPage) = carPlay.perform(islesRow.action) else {
            Issue.record("Expected opening Isles from Home")
            return
        }

        let playRow = try #require(islesPage.sections[0].rows.first { $0.title == "Play" })
        guard case .playbackStarted(let transition) = carPlay.perform(playRow.action) else {
            Issue.record("Expected Play album to start playback")
            return
        }

        let isles = try #require(phone.library.albums.first { $0.id == "isles" })
        #expect(transition.before.currentSongID == "fragments/3")
        #expect(!transition.before.isPlaying)

        #expect(phone.queue.isPlaying)
        #expect(!phone.queue.isShuffled)
        #expect(phone.queue.index == 0)
        #expect(phone.queue.position == 0)
        #expect(phone.queue.current?.id == "isles/1")
        #expect(phone.queue.entries.map(\.song.id) == isles.songs.map(\.id))
        #expect(phone.recentlyPlayed.first?.id == "isles")
        #expect(transition.after.entryIDs == phone.queue.entries.map(\.id))
    }

    @Test func shuffleAlbumAndShuffleAllUpdateSharedQueueDeterministically() throws {
        let phone = PhonePlaybackFixture()
        let carPlay = CarPlayController(backend: phone, limits: .standard)

        // 1. Shuffle an album ("Isles", 10 tracks).
        let isles = try #require(phone.library.albums.first { $0.id == "isles" })
        let islesPage = carPlay.page(for: .album(isles.id, fallbackTitle: isles.title))
        let shuffleAlbumRow = try #require(islesPage.sections[0].rows.first { $0.title == "Shuffle" })

        guard case .playbackStarted(let albumTransition) = carPlay.perform(shuffleAlbumRow.action) else {
            Issue.record("Expected Shuffle album to start playback")
            return
        }

        #expect(!albumTransition.before.isShuffled)
        #expect(phone.queue.isPlaying)
        #expect(phone.queue.isShuffled)
        #expect(phone.queue.index == 0)
        #expect(phone.queue.position == 0)
        #expect(phone.queue.entries.count == isles.songs.count)
        #expect(phone.queue.entries.map(\.song.id).sorted() == isles.songs.map(\.id).sorted())
        let shuffledSong = try #require(phone.queue.current)
        #expect(isles.songs.contains(shuffledSong))
        #expect(phone.queue.upcoming.count == isles.songs.count - 1)
        #expect(phone.recentlyPlayed.first?.id == isles.id)
        #expect(albumTransition.after.entryIDs == phone.queue.entries.map(\.id))

        // Unshuffling from the phone preserves current track at index 0 and restores original relative order.
        let currentSong = try #require(phone.queue.current)
        phone.queue.toggleShuffle()
        #expect(!phone.queue.isShuffled)
        #expect(phone.queue.current == currentSong)
        let expectedRemaining = isles.songs.filter { $0.id != currentSong.id }.map(\.id)
        #expect(phone.queue.upcoming.map(\.song.id) == expectedRemaining)

        // 2. Shuffle All from Home (all 134 fixture tracks).
        let home = carPlay.page(for: .tab(.home))
        let shuffleAllRow = try #require(home.sections[0].rows.first { $0.title == "Shuffle All" })
        guard case .playbackStarted(let allTransition) = carPlay.perform(shuffleAllRow.action) else {
            Issue.record("Expected Shuffle All to start playback")
            return
        }

        #expect(phone.queue.isPlaying)
        #expect(phone.queue.isShuffled)
        #expect(phone.queue.index == 0)
        #expect(phone.queue.position == 0)
        #expect(phone.queue.entries.count == phone.library.songs.count)
        #expect(phone.queue.entries.map(\.song.id).sorted() == phone.library.songs.map(\.id).sorted())
        #expect(allTransition.after.entryIDs == phone.queue.entries.map(\.id))
        #expect(phone.recentlyPlayed.first?.id == phone.queue.current?.album.id)
    }

    @Test func phoneSideChangesReflectImmediatelyInCarPlayViews() throws {
        let phone = PhonePlaybackFixture()
        let carPlay = CarPlayController(backend: phone, limits: .standard)

        // Start playback from CarPlay on Awake.
        let awakePage = carPlay.page(for: .album("awake", fallbackTitle: "Awake"))
        _ = carPlay.perform(awakePage.sections[0].rows[0].action) // Play
        #expect(carPlay.page(for: .album("awake")).sections[0].rows.filter(\.isPlaying).map(\.title) == ["Awake"])

        // Phone skips to track 2 ("Montana").
        phone.queue.next()
        #expect(carPlay.page(for: .album("awake")).sections[0].rows.filter(\.isPlaying).map(\.title) == ["Montana"])

        // Phone pauses playback -> CarPlay clears playing indicator.
        phone.queue.togglePlayback()
        #expect(!phone.queue.isPlaying)
        #expect(carPlay.page(for: .album("awake")).sections[0].rows.filter(\.isPlaying).isEmpty)

        // Phone starts another album ("Moon Safari") -> Home Recently played updates.
        let moonSafari = try #require(phone.library.albums.first { $0.id == "moon-safari" })
        phone.queue.play(moonSafari.songs)
        #expect(carPlay.page(for: .tab(.home)).sections[1].rows.first?.title == "Moon Safari")
        #expect(
            carPlay.page(for: .album("moon-safari")).sections[0].rows.filter(\.isPlaying).map(\.title)
                == ["La Femme d'argent"]
        )

        // Phone toggles a favorite and a download -> Favorites & Downloads pages update.
        phone.toggleFavorite("moon-safari/1")
        let favoriteTitles = carPlay.page(for: .favorites).sections[0].rows.dropFirst(2).map(\.title)
        #expect(favoriteTitles.contains("La Femme d'argent"))

        phone.toggleDownload("moon-safari")
        let downloadedTitles = carPlay.page(for: .downloads).sections[0].rows.map(\.title)
        #expect(downloadedTitles.contains("Moon Safari"))
    }

    @Test func enforcesCarPlayTabSectionAndItemLimits() throws {
        let phone = PhonePlaybackFixture()

        // 1. Compact 12-item CarPlay driving cap.
        let compact = CarPlayController(backend: phone, limits: .compact)
        let home = compact.page(for: .tab(.home))
        #expect(home.sections.count == 2)
        #expect(home.sections[0].rows.count == 3)
        #expect(home.sections[1].rows.count == 9)
        #expect(home.totalRowCount == 12)

        // Immunity has 17 tracks. Reserve one row for reaching the remaining tracks.
        let immunityPage = compact.page(for: .album("immunity", fallbackTitle: "Immunity"))
        #expect(immunityPage.totalRowCount == 12)
        #expect(immunityPage.sections[0].rows.prefix(2).map(\.title) == ["Play", "Shuffle"])
        #expect(immunityPage.sections[0].rows.dropFirst(2).dropLast().count == 9)
        #expect(immunityPage.sections[0].rows.last?.title == "More")
        _ = compact.perform(immunityPage.sections[0].rows[0].action)
        #expect(phone.queue.entries.count == 17)

        // 2. Tight caps across tabs, sections, and items.
        let tight = CarPlayController(
            backend: phone,
            limits: CarPlayLimits(maximumTabCount: 2, maximumItemCount: 3, maximumSectionCount: 12)
        )
        #expect(tight.rootTabs() == [.home, .albums])
        let tightHome = tight.page(for: .tab(.home))
        #expect(tightHome.totalRowCount == 3)
        #expect(tightHome.sections.count == 1) // No empty "Recently played" section.
        #expect(tight.page(for: .tab(.albums)).totalRowCount == 3)
        #expect(tight.page(for: .tab(.artists)).totalRowCount == 3)
        #expect(tight.page(for: .tab(.playlists)).totalRowCount == 3)

        let oneSection = CarPlayController(
            backend: phone,
            limits: CarPlayLimits(maximumTabCount: 4, maximumItemCount: 12, maximumSectionCount: 1)
        )
        let flatHome = oneSection.page(for: .tab(.home))
        #expect(flatHome.sections.count == 1)
        #expect(flatHome.totalRowCount == 12)
        #expect(flatHome.sections.first?.rows.dropFirst(3).first?.title == phone.recentlyPlayed.first?.title)

        let twoItems = CarPlayController(
            backend: phone,
            limits: CarPlayLimits(maximumTabCount: 4, maximumItemCount: 2, maximumSectionCount: 12)
        )
        #expect(twoItems.page(for: .tab(.home)).totalRowCount == 2)
        #expect(twoItems.page(for: .album("awake")).totalRowCount == 2)

        let zeroItems = CarPlayController(
            backend: phone,
            limits: CarPlayLimits(maximumTabCount: 0, maximumItemCount: 0, maximumSectionCount: 0)
        )
        #expect(zeroItems.rootTabs().isEmpty)
        #expect(zeroItems.page(for: .tab(.home)).sections.isEmpty)

        // 3. Dynamic limits provider updates without recreating the controller.
        let limitsBox = CarPlayLimitsFixture()
        let dynamic = CarPlayController(backend: phone, limitsProvider: { limitsBox.limits })
        #expect(dynamic.page(for: .album("immunity")).totalRowCount == 19) // Play + Shuffle + 17 tracks
        limitsBox.limits = .compact
        #expect(dynamic.page(for: .album("immunity")).totalRowCount == 12)
    }

    @Test func handlesStaleSelectionsAndRemovedSourcesSafely() throws {
        let phone = PhonePlaybackFixture()
        let carPlay = CarPlayController(backend: phone, limits: .standard)

        // Capture Favorites rows before phone mutates favorites.
        let favoritesBefore = carPlay.page(for: .favorites)
        let playFavoritesAction = favoritesBefore.sections[0].rows[0].action
        let shuffleFavoritesAction = favoritesBefore.sections[0].rows[1].action
        let trackRows = Array(favoritesBefore.sections[0].rows.dropFirst(2))
        #expect(trackRows.count == 3)
        let firstFavoriteAction = trackRows[0].action
        let secondFavoriteAction = trackRows[1].action
        let secondFavoriteTitle = trackRows[1].title

        // Phone removes the first favorite song, shifting the second favorite from index 1 -> 0.
        let removedSongID = phone.favoriteSongs[0].id
        phone.toggleFavorite(removedSongID)

        // Tapping the stale row for the shifted song still plays that exact song at its new live index.
        guard case .playbackStarted(let shifted) = carPlay.perform(secondFavoriteAction) else {
            Issue.record("Expected shifted favorite selection to resolve to the moved song")
            return
        }
        #expect(phone.queue.current?.title == secondFavoriteTitle)
        #expect(phone.queue.index == 0)
        #expect(phone.queue.entries.count == 2)
        #expect(!phone.queue.entries.map(\.song.id).contains(removedSongID))
        #expect(shifted.after.entryIDs == phone.queue.entries.map(\.id))

        // Tapping the stale row for the removed song is safely ignored and leaves the queue untouched.
        let snapshotBeforeIgnored = carPlay.queueSnapshot()
        let removedResult = carPlay.perform(firstFavoriteAction)
        #expect(removedResult == .ignoredStale(.missingSong(source: .favorites, songID: removedSongID)))
        #expect(carPlay.queueSnapshot() == snapshotBeforeIgnored)

        // Removing all favorites makes Play / Shuffle safely ignored.
        for song in phone.favoriteSongs {
            phone.toggleFavorite(song.id)
        }
        #expect(carPlay.page(for: .favorites).sections.isEmpty)
        #expect(carPlay.perform(playFavoritesAction) == .ignoredStale(.emptySource(.favorites)))
        #expect(carPlay.perform(shuffleFavoritesAction) == .ignoredStale(.emptySource(.favorites)))
        #expect(carPlay.queueSnapshot() == snapshotBeforeIgnored)

        // Missing album / playlist commands and routes do not crash or mutate playback.
        #expect(carPlay.perform(.play(.album("missing-album"), shuffle: false)) == .ignoredStale(.missingSource(.album("missing-album"))))
        #expect(
            carPlay.perform(.selectSong(source: .playlist("missing-playlist"), index: 0, songID: "x/1"))
                == .ignoredStale(.missingSource(.playlist("missing-playlist")))
        )
        let missingAlbumPage = carPlay.page(for: .album("missing-album", fallbackTitle: "Old Album"))
        #expect(missingAlbumPage.title == "Old Album")
        #expect(missingAlbumPage.emptyTitle == "No songs")
        #expect(missingAlbumPage.sections.isEmpty)
        #expect(carPlay.queueSnapshot() == snapshotBeforeIgnored)

        // Stale recentlyPlayed album absent from library is filtered out of Home.
        let ghostAlbum = Album(
            id: "ghost-album",
            artist: "Ghost",
            title: "Removed",
            year: "2020",
            tracks: [Album.Track(number: 1, title: "Gone", duration: 60)]
        )
        phone.recentlyPlayed.insert(ghostAlbum, at: 0)
        let homeRecentTitles = carPlay.page(for: .tab(.home)).sections[1].rows.map(\.title)
        #expect(!homeRecentTitles.contains("Removed"))
    }

    @Test func duplicatePlaylistSongsSelectExactOccurrence() throws {
        let album = try #require(SampleLibrary.library.albums.first)
        let songA = album.songs[0]
        let songB = album.songs[1]
        let playlist = Playlist(id: "dup", title: "Duplicates", songs: [songA, songB, songA])
        let phone = PhonePlaybackFixture(
            library: Library(albums: [album], playlists: [playlist]),
            recentlyPlayed: [album],
            downloads: [],
            favorites: [],
            queue: PlaybackQueue(songs: album.songs)
        )
        let carPlay = CarPlayController(backend: phone, limits: .standard)

        let playlistPage = carPlay.page(for: .playlist("dup", fallbackTitle: "Duplicates"))
        let songRows = Array(playlistPage.sections[0].rows.dropFirst(2))
        #expect(songRows.count == 3)

        // Select the second occurrence of songA (index 2).
        guard case .playbackStarted = carPlay.perform(songRows[2].action) else {
            Issue.record("Expected selecting second duplicate occurrence to start playback")
            return
        }
        #expect(phone.queue.index == 2)
        #expect(phone.queue.current?.id == songA.id)
        #expect(phone.queue.upcoming.isEmpty)
        let updatedRows = carPlay.page(for: .playlist("dup")).sections[0].rows.dropFirst(2)
        #expect(updatedRows.map(\.isPlaying) == [false, false, true])

        let order = phone.queue.entries
        phone.queue = try #require(PlaybackQueue(restoredEntries: [order[2], order[0], order[1]],
                                                currentIndex: 0, position: 0, shuffleOriginalOrder: order.map(\.id)))
        phone.queue.jump(to: order[2].id)
        #expect(carPlay.page(for: .playlist("dup")).sections[0].rows.dropFirst(2).map(\.isPlaying) == [false, false, true])

        // The phone starts the second copy from a sorted list, then edits Up Next.
        BrowsePlayRequest(songs: [songB, songA, songA], startIndex: 1, source: .playlist(playlist.id),
                          playlistIndices: [1, 2, 0]).apply(to: &phone.queue)
        phone.queue.enqueue([songB], next: true)
        #expect(carPlay.page(for: .playlist("dup")).sections[0].rows.dropFirst(2).map(\.isPlaying) == [false, false, true])

        // Removing the other track shifts the second copy onto index one.
        // The stale row must still play the second copy, even while offline.
        phone.carPlayOfflineSongIDs = [songA.id]
        guard case .playbackStarted = carPlay.perform(songRows[2].action) else {
            Issue.record("Expected the second downloaded occurrence to remain selectable")
            return
        }
        #expect(phone.queue.index == 1)
        #expect(phone.queue.entries.map(\.song.id) == [songA.id, songA.id])
        let entry = try #require(phone.queue.currentEntry)
        #expect(phone.queue.sourceContext?.playlistIndex(for: entry, in: playlist) == 2)
        phone.queue.toggleShuffle()
        #expect(carPlay.page(for: .playlist("dup")).sections[0].rows.dropFirst(2).map(\.isPlaying) == [false, true])
        phone.carPlayOfflineSongIDs = nil
        #expect(carPlay.page(for: .playlist("dup")).sections[0].rows.dropFirst(2).map(\.isPlaying) == [false, false, true])

        // One occurrence disappears while the old row is still on the car.
        phone.library = Library(albums: [album], playlists: [Playlist(id: "dup", title: "Duplicates", songs: [songA])])
        let before = carPlay.queueSnapshot()
        #expect(carPlay.perform(songRows[2].action) == .ignoredStale(.changedOccurrences(source: .playlist("dup"), songID: songA.id)))
        #expect(carPlay.queueSnapshot() == before)
    }
}

@MainActor
@Suite("CarPlay synced library, paging and Now Playing")
struct SyncedCarPlayTests {
    @Test func discOrderSurvivesCarPlayPlayback() {
        let tracks = [21, 12, 22, 11].map { number in
            SyncedTrack(track: JellyfinTrack(id: "\(number)", title: "\(number)", artist: "Artist",
                albumID: "box", albumTitle: "Box", discNumber: number / 10, trackNumber: number % 10, durationSeconds: 100))
        }
        let library = PlaybackCatalog(tracks: tracks, playlists: []).library
        let backend = PhonePlaybackFixture(library: library, recentlyPlayed: [], downloads: [], favorites: [],
                                           queue: PlaybackQueue(songs: []))
        let controller = CarPlayController(backend: backend, limits: .standard)
        _ = controller.perform(.play(.album(library.albums[0].id)))
        #expect(backend.queue.entries.map(\.song.title) == ["11", "12", "21", "22"])
    }


    private func phone(albumCount: Int = 6, playlistCount: Int = 4) -> PhonePlaybackFixture {
        let tracks: [SyncedTrack] = (0..<(albumCount * 8)).map { i in
            let album = i / 8
            return SyncedTrack(
                track: JellyfinTrack(id: "t\(i)", title: "Recording \(i)", artist: "Artist \(album / 2)",
                                     albumID: "a\(album)", albumTitle: "Album \(album)",
                                     trackNumber: 1 + i % 8, durationSeconds: 100),
                genres: [i.isMultiple(of: 2) ? "Choral" : "Jazz", i.isMultiple(of: 3) ? "Live" : "live"],
                isFavorite: i < 4
            )
        }
        let playlists = (0..<playlistCount).map { i in
            SyncedPlaylist(id: "p\(i)", title: "List \(i)",
                           trackIDs: i == 0 ? tracks.prefix(35).map(\.id) + ["t0"] : ["t1", "t0", "t1"])
        }
        let catalog = PlaybackCatalog(tracks: tracks, playlists: playlists)
        let phone = PhonePlaybackFixture(library: catalog.library, recentlyPlayed: [catalog.library.albums[0]],
                                         downloads: [], favorites: catalog.favorites,
                                         queue: PlaybackQueue(songs: catalog.library.songs))
        phone.browseMetadata = catalog.browseMetadata
        phone.carPlayLibraryRevision = UUID()
        return phone
    }

    /// Drive the same row and bar actions as the scene. The depth counts pushed
    /// templates, including the root and a reserved slot for Now Playing.
    private func visit(_ car: CarPlayController, _ inspect: (CarPlayListPage, CarPlayRow) -> Void) throws {
        var stack = car.rootTabs().map { (car.page(for: .tab($0)), 1) }
        var seen = Set<CarPlayRoute>()
        while let (page, depth) = stack.popLast() {
            if !seen.insert(page.route).inserted { continue }
            try #require(seen.count < 12_000)
            try #require(page.totalRowCount <= car.limits.maximumItemCount)
            try #require(page.sections.count <= car.limits.maximumSectionCount)
            try #require(page.barActions.count <= 2)
            try #require(depth + 1 <= 5)
            for row in page.sections.flatMap(\.rows) + page.barActions {
                inspect(page, row)
                guard case let .open(route) = row.action, !seen.contains(route) else { continue }
                guard case let .opened(next) = car.perform(row.action) else {
                    Issue.record("Could not navigate from \(page.title) to \(row.title)")
                    continue
                }
                stack.append((next, depth + (page.route.list == next.route.list ? 0 : 1)))
            }
        }
    }

    @Test(arguments: [1, 2, 3, 12, 100])
    func allSourcesReachableUnderVehicleLimits(cap: Int) throws {
        let large = cap == 12
        let phone = phone(albumCount: large ? 1_250 : 6, playlistCount: large ? 350 : 4)
        let limits = CarPlayLimits(maximumTabCount: large ? 4 : 1, maximumItemCount: cap, maximumSectionCount: 1)
        let car = CarPlayController(backend: phone, limits: limits)
        var artists = Set<String>(), albums = Set<Album.ID>(), albumTracks = Set<Song.ID>()
        var lists = Set<Playlist.ID>(), playlistIndices: [Playlist.ID: Set<Int>] = [:]
        var genreTracks: [String: Set<Song.ID>] = [:]
        var lastCopy: CarPlayAction?
        try visit(car) { page, row in
            switch row.action {
            case .open(.artist(let name)): artists.insert(name)
            case .open(.album(let id, _)): albums.insert(id)
            case .open(.playlist(let id, _)): lists.insert(id)
            case .selectSong(.album, _, let id, _): albumTracks.insert(id)
            case .selectSong(.playlist(let id), let index, _, _):
                playlistIndices[id, default: []].insert(index)
                if id == "p0", index == 35 { lastCopy = row.action }
            case .selectSong(.genre(let name), _, let id, _): genreTracks[name.lowercased(), default: []].insert(id)
            default: break
            }
        }
        let allIDs = Set(phone.library.songs.map(\.id))
        #expect(artists == Set(phone.library.artists))
        #expect(albums == Set(phone.library.albums.map(\.id)))
        #expect(albumTracks == allIDs)
        #expect(lists == Set(phone.library.playlists.map(\.id)))
        for playlist in phone.library.playlists {
            #expect(playlistIndices[playlist.id] == Set(playlist.songs.indices))
        }
        #expect(genreTracks["live"] == allIDs)
        #expect(genreTracks["choral"]?.count == allIDs.count / 2)
        #expect(genreTracks["jazz"]?.count == allIDs.count / 2)
        if large {
            #expect(artists.count == 625 && albums.count == 1_250)
            #expect(allIDs.count == 10_000 && lists.count == 350)
            #expect(playlistIndices.values.reduce(0) { $0 + $1.count } == 1_083)
            let homeShuffle = try #require(car.page(for: .tab(.home)).sections.first?.rows.first)
            car.perform(homeShuffle.action)
            #expect(phone.queue.isShuffled)
            #expect(Set(phone.queue.entries.map(\.song.id)) == allIDs)
            let current = try #require(phone.queue.currentEntry)
            let wasFavorite = phone.favorites.contains(current.song.id)
            #expect(car.perform(.favorite, for: current.id))
            #expect(phone.favorites.contains(current.song.id) != wasFavorite)
            #expect(car.perform(.repeatMode, for: current.id))
            #expect(phone.queue.repeatMode == .all)
            #expect(car.perform(.shuffle, for: current.id))
            #expect(!phone.queue.isShuffled)
            #expect(phone.queue.currentEntry?.id == current.id)
        }
        car.perform(try #require(lastCopy))
        #expect(phone.queue.index == 35)
        #expect(phone.queue.current?.id == "jf:t0")
        #expect(phone.queue.entries.map(\.song.id) == phone.library.playlists[0].songs.map(\.id))
        #expect(phone.lastSource == .playlist("p0"))
    }

    @Test func genreMembershipRecheckedAfterExclusionsAndOfflineChanges() throws {
        let phone = phone()
        let car = CarPlayController(backend: phone, limits: .compact)
        let genrePage = car.page(for: .genre("Choral"))
        let rows = genrePage.sections.flatMap(\.rows)
        let excluded = try #require(rows.first { $0.title == "Recording 2" })
        let play = try #require(rows.first { $0.title == "Play" })
        let shuffle = try #require(rows.first { $0.title == "Shuffle" })
        // Simulate the app's actual post-sync projection, retaining metadata for hidden items.
        let membership = LibraryMembershipSnapshot(libraries: [.init(id: "hidden", name: "Disabled")],
                                                    trackIDsByLibraryID: ["hidden": ["t4"]])
        let preferences = LibraryPreferences(disabledLibraryIDs: ["hidden"], ignoredTracks: [
            .init(songID: "jf:t2", jellyfinItemID: "t2", title: "Recording 2", artist: "Artist 0", albumTitle: "Album 0")
        ])
        phone.library = LibraryVisibilityFilter(preferences: preferences, membership: membership).filterLibrary(phone.library)
        phone.carPlayLibraryRevision = UUID()
        let paused = car.queueSnapshot()
        car.perform(excluded.action)
        #expect(car.queueSnapshot() == paused)
        car.perform(play.action)
        let expected = phone.library.songs.filter { $0.track.number % 2 == 1 }.map(\.id)
        #expect(phone.queue.entries.map(\.song.id) == expected)
        #expect(phone.lastSource == .genre("Choral"))
        #expect(!expected.contains("jf:t2") && !expected.contains("jf:t4"))
        car.perform(shuffle.action)
        #expect(phone.queue.isShuffled)
        #expect(phone.queue.entries.map(\.song.id).sorted() == expected.sorted())

        phone.carPlayOfflineSongIDs = ["jf:t0", "jf:t1", "jf:t6"]
        car.perform(play.action)
        #expect(phone.queue.entries.map(\.song.id) == ["jf:t0", "jf:t6"])
        car.perform(.play(.playlist("p0")))
        #expect(phone.queue.entries.map(\.song.id) == ["jf:t0", "jf:t1", "jf:t6", "jf:t0"])
        car.perform(.play(.favorites))
        #expect(phone.queue.entries.map(\.song.id) == ["jf:t0", "jf:t1"])
        phone.carPlayOfflineSongIDs = []
        let before = car.queueSnapshot()
        car.perform(play.action)
        car.perform(.play(.library, shuffle: true))
        #expect(car.queueSnapshot() == before)
        #expect(car.page(for: .tab(.albums)).sections.isEmpty)
    }

    @Test func restoredNamesAndOfflineSelectionsUseTheVisibleCatalog() throws {
        let phone = phone()
        phone.recentSources = [.artist(" ARTIST 1 "), .genre(" JAZZ ")]
        let car = CarPlayController(backend: phone)
        let home = try #require(car.page(for: .tab(.home)).sections.last)
        #expect(home.rows.prefix(2).map(\.title) == ["Artist 1", "Jazz"])
        let albums = car.page(for: .artist(" artist 1 ")).sections.flatMap(\.rows)
        #expect(albums.map(\.title) == ["Album 2", "Album 3"])
        car.perform(.play(.genre(" jazz ")))
        #expect(phone.queue.entries.count == 24)

        // The Downloads list may still contain the whole album from before
        // a file was removed. Use the same offline projection as the album tab.
        let album = try #require(phone.library.albums.first)
        phone.downloads = [album.id]
        let play = try #require(car.page(for: .downloadedAlbum(album.id)).sections.first?.rows.first)
        phone.carPlayOfflineSongIDs = ["jf:t1"]
        #expect(car.albumForArtwork(album.id)?.songs.map(\.id) == ["jf:t1"])
        car.perform(play.action)
        #expect(phone.queue.entries.map(\.song.id) == ["jf:t1"])
        phone.carPlayOfflineSongIDs = []
        #expect(car.page(for: .downloads).sections.isEmpty)
        let before = car.queueSnapshot()
        car.perform(play.action)
        #expect(car.queueSnapshot() == before)
    }

    @Test func restoredHomeUsesOnlyCurrentSourcesAndRecentEligibleAlbums() throws {
        let phone = phone()
        phone.recentlyPlayed = []
        phone.recentSources = [.playlist("missing"), .playlist("p1"), .artist("Artist 1"), .genre("JAZZ"), .playlist("p1")]
        var metadata = phone.browseMetadata.syncedTracksByItemID
        for (id, day) in [("t1", "02"), ("t2", "04"), ("t8", "03")] {
            let original = try #require(metadata[id])
            metadata[id] = SyncedTrack(track: original.track, genres: original.genres,
                                       lastPlayedDate: "2026-03-\(day)T12:00:00Z")
        }
        phone.browseMetadata = BrowseMetadataSnapshot(syncedTracksByItemID: metadata)
        let car = CarPlayController(backend: phone)
        let restored = try #require(car.page(for: .tab(.home)).sections.last)
        #expect(restored.header == "Recently played")
        #expect(restored.rows.map(\.title) == ["List 1", "Artist 1", "Jazz", "Album 0", "Album 1"])
        phone.carPlayOfflineSongIDs = ["jf:t8"]
        let offline = try #require(car.page(for: .tab(.home)).sections.last)
        #expect(offline.rows.map(\.title) == ["Album 1"])
        let action = try #require(offline.rows.first?.action)
        guard case let .opened(album) = car.perform(action), let play = album.sections.first?.rows.first else {
            Issue.record("Expected to open the saved album from Home")
            return
        }
        car.perform(play.action)
        #expect(phone.queue.entries.map(\.song.id) == ["jf:t8"])
    }

    @Test func buttonsAndPhoneShareOneEntryAndRespectRemoteAvailability() throws {
        let phone = phone()
        let car = CarPlayController(backend: phone)
        let entry = try #require(phone.queue.currentEntry)
        phone.queue.seek(to: 43.25)
        let original = phone.queue.entries.map(\.id)
        #expect(car.nowPlaying?.isFavorite == true)
        #expect(car.perform(.favorite, for: entry.id))
        #expect(!phone.favorites.contains(entry.song.id))
        phone.toggleFavorite(entry.song.id)
        #expect(car.nowPlaying?.isFavorite == true)
        phone.canFavorite = false
        #expect(car.nowPlaying?.canFavorite == false)
        #expect(!car.perform(.favorite, for: entry.id))
        #expect(phone.favorites.contains(entry.song.id))
        for mode in [PlaybackQueue.RepeatMode.all, .one, .off] {
            #expect(car.perform(.repeatMode, for: entry.id))
            #expect(phone.queue.repeatMode == mode)
        }
        phone.queue.repeatMode = .one
        #expect(car.nowPlaying?.repeatMode == .one)
        #expect(car.perform(.shuffle, for: entry.id))
        #expect(phone.queue.isShuffled)
        phone.queue.toggleShuffle()
        #expect(car.nowPlaying?.isShuffled == false)
        #expect(phone.queue.entries.map(\.id) == original)
        #expect(phone.queue.position == 43.25 && !phone.queue.isPlaying)
        phone.queue.play([entry.song, entry.song])
        phone.canFavorite = true
        let before = car.nowPlaying
        #expect(!car.perform(.favorite, for: entry.id))
        #expect(!car.perform(.repeatMode, for: entry.id))
        #expect(!car.perform(.shuffle, for: entry.id))
        #expect(car.nowPlaying == before)
    }

    @Test func rangesReturnToParentAndRecoverFromShrinkingLibrary() throws {
        let phone = phone(albumCount: 34)
        let car = CarPlayController(backend: phone, limits: .compact)
        let albums = car.page(for: .tab(.albums))
        let more = try #require(albums.sections.first?.rows.last)
        guard case let .opened(ranges) = car.perform(more.action) else {
            Issue.record("Missing album ranges")
            return
        }
        let previous = try #require(ranges.sections.first?.rows.first)
        #expect(car.perform(previous.action) == .opened(albums))
        let oldRange = ranges.route
        let saved = try #require(phone.library.songs.last)
        phone.carPlayOfflineSongIDs = [saved.id]
        let smaller = car.page(for: oldRange)
        #expect(smaller.route == .tab(.albums))
        #expect(smaller.sections.first?.rows.map(\.title) == [saved.album.title])
        let onlyAlbum = try #require(smaller.sections.first?.rows.first)
        guard case let .opened(detail) = car.perform(onlyAlbum.action) else {
            Issue.record("Missing downloaded track")
            return
        }
        let play = try #require(detail.sections.first?.rows.first)
        car.perform(play.action)
        #expect(phone.queue.entries.map(\.song.id) == [saved.id])
        #expect(phone.lastSource == .album(saved.album.id))
    }

    @Test func openRangeAdaptsToChangedItemAndTabLimits() throws {
        let phone = phone(albumCount: 34)
        let vehicle = CarPlayLimitsFixture(.compact)
        let car = CarPlayController(backend: phone, limitsProvider: { vehicle.limits })
        let initial = car.page(for: .tab(.albums))
        let more = try #require(initial.sections.first?.rows.last)
        let range = try #require(openedPage(car.perform(more.action)))

        vehicle.limits = CarPlayLimits(maximumTabCount: 1, maximumItemCount: 2, maximumSectionCount: 1)
        let compactRange = car.page(for: range.route)
        #expect(compactRange.totalRowCount == 2)
        #expect(compactRange.barActions.map(\.title) == ["Previous", "Next"])
        let previous = try #require(compactRange.barActions.first)
        let earlier = try #require(openedPage(car.perform(previous.action)))
        #expect(earlier.sections.first?.rows.map(\.title) == phone.library.albums[9..<11].map(\.title))
        #expect(car.rootTabs() == [.home])
        var fallbackTabs = Set<CarPlayTab>()
        try visit(car) { page, row in
            if page.route.list == .tab(.home), case .open(.tab(let tab)) = row.action, tab != .home {
                fallbackTabs.insert(tab)
            }
        }
        #expect(fallbackTabs == [.albums, .artists, .playlists, .genres])

        vehicle.limits = .standard
        let expanded = car.page(for: earlier.route)
        #expect(expanded.route == .tab(.albums))
        #expect(expanded.totalRowCount == phone.library.albums.count)
    }

    private func openedPage(_ result: CarPlayCommandResult) -> CarPlayListPage? {
        if case let .opened(page) = result { return page }
        return nil
    }
}
