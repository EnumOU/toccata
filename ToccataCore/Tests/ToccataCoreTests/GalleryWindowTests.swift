import Foundation
import Testing
@testable import ToccataCore

@Suite("GalleryWindow")
struct GalleryWindowTests {
    @Test func widthTransitionPreservesOpenAlbumAndPlaylistAcrossCompactAndRegular() {
        var state = GalleryWindowStateMachine()

        // Regular iPad: user opens Albums -> Album detail
        state.selectSection(.albums)
        state.push(.album(id: "fragments"))
        #expect(state.selectedSection == .albums)
        #expect(state.compactTab == .library)
        #expect(state.compactLibrarySection == .albums)
        #expect(state.activePath == [.album(id: "fragments")])

        // Transition to compact (Slide Over): Library tab selects Albums and keeps the exact album route
        state.selectCompactTab(.library)
        #expect(state.selectedSection == .albums)
        #expect(state.path(for: .albums) == [.album(id: "fragments")])

        // Switch compact library section to Playlists and open a playlist
        state.selectCompactLibrarySection(.playlists)
        state.push(.playlist(id: "on-the-road"))
        #expect(state.selectedSection == .playlists)
        #expect(state.compactTab == .library)
        #expect(state.compactLibrarySection == .playlists)
        #expect(state.path(for: .playlists) == [.playlist(id: "on-the-road")])

        // Expand back to regular iPad width: sidebar stays on Playlists with playlist still open,
        // and Albums still remembers its own stack independently.
        #expect(state.selectedSection == .playlists)
        #expect(state.activePath == [.playlist(id: "on-the-road")])
        #expect(state.path(for: .albums) == [.album(id: "fragments")])
    }

    @Test func allSectionsMapToExpectedCompactTabs() {
        #expect(GallerySection.home.compactTab == .home)
        #expect(GalleryCompactTab.allCases == [.home, .library, .downloads, .search])
        #expect(GallerySection.primarySidebarSections == [.home, .search, .favorites, .downloads])
        #expect(GallerySection.compactLibrarySections == GallerySection.librarySidebarSections + [.favorites])
        #expect(GallerySection.downloads.compactTab == .downloads)
        #expect(GallerySection.search.compactTab == .search)

        for section in [
            GallerySection.albums, .artists, .songs, .genres, .playlists, .collections, .favorites
        ] {
            #expect(section.compactTab == .library)
            #expect(section.isLibraryTabSection)
        }
    }

    @Test func macWindowCloseAndReopenPreservesSelectionPathsSearchAndClearsTransientSheets() {
        let library = SampleLibrary.library
        let firstAlbum = library.albums[0]
        let firstPlaylist = library.playlists[0]

        var state = GalleryWindowStateMachine()
        state.selectSection(.albums)
        state.push(.album(id: firstAlbum.id))
        state.selectSection(.playlists)
        state.push(.playlist(id: firstPlaylist.id))
        state.setSearchQuery("Bonobo")
        state.setSearchScope(.songs)
        state.setSongSearchQuery("Rosewood")
        state.toggleQueue()
        state.setTextInputFocused(true)

        #expect(state.isQueuePresented)
        #expect(!state.allowsUnmodifiedSpacePlaybackShortcut)

        // Close Mac window mid-song
        state.handleWindowClosed()
        #expect(!state.isMainWindowVisible)
        #expect(!state.isQueuePresented)
        #expect(!state.isPlayerPresented)
        #expect(!state.isEqualizerPresented)
        #expect(!state.isTextInputFocused)
        #expect(state.allowsUnmodifiedSpacePlaybackShortcut)

        // Selection, routes, and search text stay intact while closed
        #expect(state.selectedSection == .playlists)
        #expect(state.path(for: .playlists) == [.playlist(id: firstPlaylist.id)])
        #expect(state.path(for: .albums) == [.album(id: firstAlbum.id)])
        #expect(state.snapshot.searchQuery == "Bonobo")
        #expect(state.snapshot.searchScope == .songs)
        #expect(state.snapshot.songSearchQuery == "Rosewood")

        // Reopen Mac window
        state.handleWindowReopened(library: library)
        #expect(state.isMainWindowVisible)
        #expect(state.selectedSection == .playlists)
        #expect(state.activePath == [.playlist(id: firstPlaylist.id)])
        #expect(state.snapshot.searchQuery == "Bonobo")
        #expect(state.snapshot.songSearchQuery == "Rosewood")
    }

    @Test func reconcileRemovesDeletedAlbumAndPlaylistOnWindowReopen() {
        let library = SampleLibrary.library
        let validAlbum = library.albums[0]

        var state = GalleryWindowStateMachine()
        state.selectSection(.albums)
        state.push(.album(id: validAlbum.id))
        state.push(.album(id: "deleted-album-id"))
        state.selectSection(.playlists)
        state.push(.playlist(id: "deleted-playlist-id"))
        state.push(.artist(name: "Nonexistent Artist", fallbackAlbumID: nil))

        state.handleWindowClosed()
        state.handleWindowReopened(library: library)

        #expect(state.path(for: .albums) == [.album(id: validAlbum.id)])
        #expect(state.path(for: .playlists).isEmpty)
    }

    @Test func accountChangeClearsAccountScopedSearchAndRoutes() {
        var state = GalleryWindowStateMachine()
        state.selectSection(.search)
        state.setSearchQuery("Khruangbin")
        state.setSearchScope(.albums)
        state.setSongSearchQuery("Maria")
        state.push(.album(id: "con-todo-el-mundo"))
        state.toggleQueue()

        state.handleAccountChanged()

        #expect(state.snapshot.searchQuery.isEmpty)
        #expect(state.snapshot.searchScope == .all)
        #expect(state.snapshot.songSearchQuery.isEmpty)
        #expect(state.snapshot.pathsBySection.isEmpty)
        #expect(!state.isQueuePresented)
        #expect(!state.isTextInputFocused)
    }

    @Test func reopenReconcilesAgainstFeaturedAlbumAndVisiblePlaylists() {
        let library = SampleLibrary.library
        let deletedPlaylist = library.playlists[0].id
        var state = GalleryWindowStateMachine()
        state.push(.playlist(id: deletedPlaylist), in: .home)
        state.push(.album(id: "featured-album"), in: .albums)
        state.push(.playlist(id: "new-playlist"), in: .playlists)

        state.handleWindowClosed()
        state.handleWindowReopened(
            library: library,
            featuredAlbumID: "featured-album",
            visiblePlaylistIDs: ["new-playlist"]
        )

        #expect(state.path(for: .home).isEmpty)
        #expect(state.path(for: .albums) == [.album(id: "featured-album")])
        #expect(state.path(for: .playlists) == [.playlist(id: "new-playlist")])
    }

    @Test func searchShortcutsExposeTheRootSearchFieldsAndPreserveUnrelatedPaths() {
        var state = GalleryWindowStateMachine()
        state.push(.album(id: "home-album"), in: .home)
        state.push(.album(id: "search-result"), in: .search)
        state.push(.artist(name: "An Artist", fallbackAlbumID: nil), in: .songs)
        state.setSearchQuery("album")
        state.setSongSearchQuery("artist")

        state.requestSearchFocus()
        #expect(state.selectedSection == .search)
        #expect(state.activePath.isEmpty)
        #expect(state.searchFocusGeneration == 1)

        state.requestTrackSearchFocus()
        #expect(state.selectedSection == .songs)
        #expect(state.activePath.isEmpty)
        #expect(state.songSearchFocusGeneration == 1)

        state.push(.album(id: "filtered-song-album"))
        state.requestSearchFocus()
        #expect(state.activePath.isEmpty)
        #expect(state.songSearchFocusGeneration == 2)
        #expect(state.path(for: .home) == [.album(id: "home-album")])
        #expect(state.snapshot.searchQuery == "album")
        #expect(state.snapshot.songSearchQuery == "artist")
    }

    @Test func keyboardShortcutsSearchFocusQueueToggleAndSpaceGuard() {
        var state = GalleryWindowStateMachine()

        // Cmd+F from Home switches to Search and increments search focus generation
        state.selectSection(.home)
        state.requestSearchFocus()
        #expect(state.selectedSection == .search)
        #expect(state.searchFocusGeneration == 1)
        #expect(state.songSearchFocusGeneration == 0)

        // Option+Cmd+F switches to Songs and focuses inline track search
        state.requestTrackSearchFocus()
        #expect(state.selectedSection == .songs)
        #expect(state.songSearchFocusGeneration == 1)

        // Cmd+F while already in Songs focuses inline song search instead of jumping away
        state.requestSearchFocus()
        #expect(state.selectedSection == .songs)
        #expect(state.songSearchFocusGeneration == 2)
        #expect(state.searchFocusGeneration == 1)

        // Option+Cmd+U toggles queue and dismisses mutually exclusive equalizer sheet
        state.toggleEqualizer()
        #expect(state.isEqualizerPresented)
        state.toggleQueue()
        #expect(state.isQueuePresented)
        #expect(!state.isEqualizerPresented)
        state.toggleQueue()
        #expect(!state.isQueuePresented)

        // Spacebar shortcut is disabled while typing in search field
        #expect(state.allowsUnmodifiedSpacePlaybackShortcut)
        state.setTextInputFocused(true)
        #expect(!state.allowsUnmodifiedSpacePlaybackShortcut)
        state.setTextInputFocused(false)
        #expect(state.allowsUnmodifiedSpacePlaybackShortcut)
    }

    @Test func duplicateTopRoutePushIsIgnored() {
        var state = GalleryWindowStateMachine()
        state.selectSection(.albums)
        state.push(.album(id: "awake"))
        state.push(.album(id: "awake"))
        #expect(state.path(for: .albums) == [.album(id: "awake")])
    }

    @Test func snapshotRoundTripsThroughCodable() throws {
        let snapshot = GalleryWindowSnapshot(
            selectedSection: .playlists,
            compactLibrarySection: .playlists,
            pathsBySection: [
                .albums: [.album(id: "fragments")],
                .playlists: [.playlist(id: "on-the-road")]
            ],
            searchQuery: "bonobo",
            searchScope: .songs,
            songSearchQuery: "rose"
        )
        let data = try JSONEncoder().encode(snapshot)
        let decoded = try JSONDecoder().decode(GalleryWindowSnapshot.self, from: data)
        #expect(decoded == snapshot)
    }

    @Test func albumAndPlaylistLayoutAdaptAcrossWidthsAndAccessibilityTextSizes() {
        // iPad Slide Over (320pt) & iPhone (390pt) -> stacked
        let slideOverAlbum = GalleryLayoutPolicy.albumLayout(availableWidth: 320, isAccessibilityTextSize: false)
        #expect(slideOverAlbum.headerStyle == .stacked)
        #expect(!slideOverAlbum.usesAccessibilityRowLayout)
        let phoneAlbum = GalleryLayoutPolicy.albumLayout(availableWidth: 390, isAccessibilityTextSize: false)
        #expect(phoneAlbum.headerStyle == .stacked)
        #expect(phoneAlbum.coverSize == 218)

        // iPad 1/2 Split View (500pt) -> stacked
        let halfSplitPlaylist = GalleryLayoutPolicy.playlistLayout(availableWidth: 500, isAccessibilityTextSize: false)
        #expect(halfSplitPlaylist.headerStyle == .stacked)

        // iPad Portrait / Mac detail pane (760pt) at standard text -> sideBySide
        let wideAlbum = GalleryLayoutPolicy.albumLayout(availableWidth: 760, isAccessibilityTextSize: false)
        #expect(wideAlbum.headerStyle == .sideBySide)
        #expect(!wideAlbum.stacksActionButtons)
        #expect(wideAlbum.coverSize >= 176 && wideAlbum.coverSize <= 240)

        let widePlaylist = GalleryLayoutPolicy.playlistLayout(availableWidth: 760, isAccessibilityTextSize: false)
        #expect(widePlaylist.headerStyle == .sideBySide)
        #expect(!widePlaylist.stacksActionButtons)
        #expect(widePlaylist.coverSize >= 160 && widePlaylist.coverSize <= 220)

        // Same 760pt width at accessibility Dynamic Type -> falls back to stacked so large text never cramps
        let accessibleMediumAlbum = GalleryLayoutPolicy.albumLayout(availableWidth: 760, isAccessibilityTextSize: true)
        #expect(accessibleMediumAlbum.headerStyle == .stacked)
        #expect(accessibleMediumAlbum.usesAccessibilityRowLayout)
        #expect(accessibleMediumAlbum.trackNumberColumnWidth > wideAlbum.trackNumberColumnWidth)

        // Narrow width at accessibility Dynamic Type -> stacks Play & Shuffle vertically so labels never clip
        let accessibleNarrowPlaylist = GalleryLayoutPolicy.playlistLayout(availableWidth: 390, isAccessibilityTextSize: true)
        #expect(accessibleNarrowPlaylist.headerStyle == .stacked)
        #expect(accessibleNarrowPlaylist.stacksActionButtons)

        // Wide landscape iPad / Mac (1020pt) at accessibility text -> sideBySide has plenty of space
        let accessibleWideAlbum = GalleryLayoutPolicy.albumLayout(availableWidth: 1020, isAccessibilityTextSize: true)
        #expect(accessibleWideAlbum.headerStyle == .sideBySide)
        #expect(accessibleWideAlbum.stacksActionButtons)

        // Sidebar widens cleanly at accessibility text sizes
        let standardSidebar = GalleryLayoutPolicy.sidebarMetrics(scaledBaseWidth: 218, isAccessibilityTextSize: false)
        let accessibleSidebar = GalleryLayoutPolicy.sidebarMetrics(scaledBaseWidth: 310, isAccessibilityTextSize: true)
        #expect(standardSidebar.labelLineLimit == 1)
        #expect(accessibleSidebar.labelLineLimit == 2)
        #expect(accessibleSidebar.maxWidth > standardSidebar.maxWidth)
    }

    @Test func trackSearchFilterMatchesMultiTokenDiacriticsAndReindexesDisplayedIndex() {
        let albumA = Album(
            id: "a1",
            artist: "Björk",
            title: "Homogenic",
            year: "1997",
            tracks: [
                .init(number: 1, title: "Jóga", duration: 305),
                .init(number: 2, title: "Hunter", duration: 255)
            ]
        )
        let albumB = Album(
            id: "a2",
            artist: "Bonobo",
            title: "Fragments",
            year: "2022",
            tracks: [
                .init(number: 1, title: "Rosewood", duration: 242),
                .init(number: 2, title: "Shadows", duration: 290)
            ]
        )
        let library = Library(albums: [albumA, albumB], playlists: [])
        let sorted = BrowseEngine.sortSongs(library.songs, by: .title, direction: .ascending, metadata: .empty)

        // Empty / whitespace query preserves original list unchanged
        #expect(GalleryTrackSearchFilter.filter(sorted, query: "   ") == sorted)

        // Case- and diacritic-insensitive match
        let joga = GalleryTrackSearchFilter.filter(sorted, query: "bjork joga")
        #expect(joga.map(\.song.title) == ["Jóga"])
        #expect(joga.first?.displayedIndex == 0)

        // Multi-token across artist + year
        let bonobo2022 = GalleryTrackSearchFilter.filter(sorted, query: "bonobo 2022")
        #expect(bonobo2022.map(\.song.title) == ["Rosewood", "Shadows"])
        #expect(bonobo2022.map(\.displayedIndex) == [0, 1])

        // Play request starts at contiguous displayedIndex within filtered tracks
        let request = BrowseEngine.playRequest(for: bonobo2022, startingAt: 1, shuffled: false)
        #expect(request?.songs.map(\.title) == ["Rosewood", "Shadows"])
        #expect(request?.startIndex == 1)
    }
}
