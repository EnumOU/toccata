import Foundation

/// Top-level navigation destinations in the Gallery sidebar and compact Library menu.
public enum GallerySection: String, CaseIterable, Identifiable, Hashable, Codable, Sendable {
    case home = "Home"
    case search = "Search"
    case favorites = "Favorites"
    case downloads = "Downloads"
    case albums = "Albums"
    case artists = "Artists"
    case songs = "Songs"
    case genres = "Genres"
    case playlists = "Playlists"
    case collections = "Collections"

    public var id: Self { self }

    public var symbol: String {
        switch self {
        case .home: "house"
        case .search: "magnifyingglass"
        case .favorites: "heart"
        case .downloads: "arrow.down.circle"
        case .albums: "square.stack"
        case .artists: "music.mic"
        case .songs: "music.note"
        case .genres: "guitars"
        case .playlists: "music.note.list"
        case .collections: "rectangle.stack"
        }
    }

    public static let primarySidebarSections: [GallerySection] = [
        .home, .search, .favorites, .downloads
    ]

    public static let librarySidebarSections: [GallerySection] = [
        .albums, .artists, .songs, .genres, .playlists, .collections
    ]

    public static let compactLibrarySections: [GallerySection] = [
        .albums, .artists, .songs, .genres, .playlists, .collections, .favorites
    ]

    /// Maps a sidebar destination to the corresponding compact tab used on narrow iPad/iPhone widths.
    public var compactTab: GalleryCompactTab {
        switch self {
        case .home: .home
        case .downloads: .downloads
        case .search: .search
        case .albums, .artists, .songs, .genres, .playlists, .collections, .favorites:
            .library
        }
    }

    public var isLibraryTabSection: Bool {
        compactTab == .library
    }
}

/// Compact `TabView` tabs used on iPhone and narrow iPad windows (Slide Over / 1/3 Split View).
public enum GalleryCompactTab: String, CaseIterable, Identifiable, Hashable, Codable, Sendable {
    case home = "Home"
    case library = "Library"
    case downloads = "Downloads"
    case search = "Search"

    public var id: Self { self }
}

/// Typed, value-based navigation routes preserved across iPad width changes and Mac window reopen.
public enum GalleryNavigationRoute: Hashable, Codable, Sendable {
    case album(id: Album.ID)
    case playlist(id: Playlist.ID)
    case artist(name: String, fallbackAlbumID: Album.ID?)
}

/// Pure, serializable snapshot of window navigation and search state.
public struct GalleryWindowSnapshot: Equatable, Codable, Sendable {
    public var selectedSection: GallerySection
    public var compactLibrarySection: GallerySection
    public var pathsBySection: [GallerySection: [GalleryNavigationRoute]]
    public var searchQuery: String
    public var searchScope: BrowseSearchScope
    public var songSearchQuery: String

    public init(
        selectedSection: GallerySection = .home,
        compactLibrarySection: GallerySection = .albums,
        pathsBySection: [GallerySection: [GalleryNavigationRoute]] = [:],
        searchQuery: String = "",
        searchScope: BrowseSearchScope = .all,
        songSearchQuery: String = ""
    ) {
        self.selectedSection = selectedSection
        self.compactLibrarySection = compactLibrarySection.isLibraryTabSection ? compactLibrarySection : .albums
        self.pathsBySection = pathsBySection
        self.searchQuery = searchQuery
        self.searchScope = searchScope
        self.songSearchQuery = songSearchQuery
    }
}

extension BrowseSearchScope: Codable {}

/// Pure state machine governing Gallery navigation continuity across iPad width transitions,
/// Mac window close/reopen, search focus commands, queue shortcut toggles, and account changes.
public struct GalleryWindowStateMachine: Equatable, Sendable {
    public private(set) var snapshot: GalleryWindowSnapshot
    public private(set) var isMainWindowVisible: Bool
    public private(set) var isQueuePresented: Bool
    public private(set) var isPlayerPresented: Bool
    public private(set) var isEqualizerPresented: Bool
    public private(set) var isTextInputFocused: Bool
    public private(set) var searchFocusGeneration: Int
    public private(set) var songSearchFocusGeneration: Int

    public init(
        snapshot: GalleryWindowSnapshot = GalleryWindowSnapshot(),
        isMainWindowVisible: Bool = true,
        isQueuePresented: Bool = false,
        isPlayerPresented: Bool = false,
        isEqualizerPresented: Bool = false,
        isTextInputFocused: Bool = false,
        searchFocusGeneration: Int = 0,
        songSearchFocusGeneration: Int = 0
    ) {
        self.snapshot = snapshot
        self.isMainWindowVisible = isMainWindowVisible
        self.isQueuePresented = isQueuePresented
        self.isPlayerPresented = isPlayerPresented
        self.isEqualizerPresented = isEqualizerPresented
        self.isTextInputFocused = isTextInputFocused
        self.searchFocusGeneration = searchFocusGeneration
        self.songSearchFocusGeneration = songSearchFocusGeneration
    }

    public var selectedSection: GallerySection {
        snapshot.selectedSection
    }

    public var compactTab: GalleryCompactTab {
        snapshot.selectedSection.compactTab
    }

    public var compactLibrarySection: GallerySection {
        snapshot.compactLibrarySection
    }

    public func path(for section: GallerySection) -> [GalleryNavigationRoute] {
        snapshot.pathsBySection[section] ?? []
    }

    public var activePath: [GalleryNavigationRoute] {
        path(for: selectedSection)
    }

    /// Selects a sidebar section while keeping compact tab and library sub-section synchronized.
    public mutating func selectSection(_ section: GallerySection) {
        snapshot.selectedSection = section
        if section.isLibraryTabSection {
            snapshot.compactLibrarySection = section
        }
    }

    /// Selects a compact tab (iPhone / narrow iPad), mapping back to the right sidebar section.
    public mutating func selectCompactTab(_ tab: GalleryCompactTab) {
        switch tab {
        case .home:
            snapshot.selectedSection = .home
        case .library:
            snapshot.selectedSection = snapshot.compactLibrarySection
        case .downloads:
            snapshot.selectedSection = .downloads
        case .search:
            snapshot.selectedSection = .search
        }
    }

    /// Selects a library sub-section inside compact `LibraryView`.
    public mutating func selectCompactLibrarySection(_ section: GallerySection) {
        if section == .downloads {
            snapshot.selectedSection = .downloads
            return
        }
        guard section.isLibraryTabSection else { return }
        snapshot.compactLibrarySection = section
        snapshot.selectedSection = section
    }

    /// Replaces the navigation stack path for a section.
    public mutating func setPath(_ path: [GalleryNavigationRoute], for section: GallerySection) {
        if path.isEmpty {
            snapshot.pathsBySection.removeValue(forKey: section)
        } else {
            snapshot.pathsBySection[section] = path
        }
    }

    /// Pushes a route onto the currently active section's navigation stack, avoiding redundant duplicate tops.
    public mutating func push(_ route: GalleryNavigationRoute, in section: GallerySection? = nil) {
        let targetSection = section ?? selectedSection
        var existing = snapshot.pathsBySection[targetSection] ?? []
        if existing.last == route { return }
        existing.append(route)
        snapshot.pathsBySection[targetSection] = existing
    }

    /// Pops to root for the given or currently selected section.
    public mutating func popToRoot(in section: GallerySection? = nil) {
        let targetSection = section ?? selectedSection
        snapshot.pathsBySection.removeValue(forKey: targetSection)
    }

    /// Updates global search text.
    public mutating func setSearchQuery(_ query: String) {
        snapshot.searchQuery = query
    }

    /// Updates global search scope chip.
    public mutating func setSearchScope(_ scope: BrowseSearchScope) {
        snapshot.searchScope = scope
    }

    /// Updates in-view Songs track filter query.
    public mutating func setSongSearchQuery(_ query: String) {
        snapshot.songSearchQuery = query
    }

    /// Tracks whether a search bar or text input currently owns keyboard focus.
    public mutating func setTextInputFocused(_ focused: Bool) {
        isTextInputFocused = focused
    }

    /// Handles `⌘F`: focuses inline track search if currently in Songs, otherwise navigates to Search and focuses it.
    public mutating func requestSearchFocus() {
        if selectedSection == .songs {
            requestTrackSearchFocus()
        } else {
            selectSection(.search)
            popToRoot()
            searchFocusGeneration &+= 1
        }
    }

    /// Handles `⌥⌘F`: navigates directly to Songs and focuses inline track search.
    public mutating func requestTrackSearchFocus() {
        selectSection(.songs)
        popToRoot()
        songSearchFocusGeneration &+= 1
    }

    /// Toggles the Queue sheet (used by `⌥⌘U` and player bar).
    public mutating func toggleQueue() {
        isQueuePresented.toggle()
        if isQueuePresented {
            isEqualizerPresented = false
        }
    }

    public mutating func setQueuePresented(_ presented: Bool) {
        isQueuePresented = presented
    }

    public mutating func togglePlayer() {
        isPlayerPresented.toggle()
    }

    public mutating func setPlayerPresented(_ presented: Bool) {
        isPlayerPresented = presented
    }

    public mutating func toggleEqualizer() {
        isEqualizerPresented.toggle()
        if isEqualizerPresented {
            isQueuePresented = false
        }
    }

    public mutating func setEqualizerPresented(_ presented: Bool) {
        isEqualizerPresented = presented
    }

    /// Called when the Mac main window closes. Preserves selection, navigation paths, and search queries
    /// while clearing transient sheets and keyboard text-input focus. Playback in `MusicModel` continues uninterrupted.
    public mutating func handleWindowClosed() {
        isMainWindowVisible = false
        isQueuePresented = false
        isPlayerPresented = false
        isEqualizerPresented = false
        isTextInputFocused = false
    }

    /// Called when the main window opens or reopens. Marks the window visible and reconciles any stale
    /// album/playlist routes against the current library without resetting valid selections.
    public mutating func handleWindowReopened(
        library: Library,
        featuredAlbumID: Album.ID? = nil,
        visiblePlaylistIDs: Set<Playlist.ID>? = nil
    ) {
        isMainWindowVisible = true
        reconcile(with: library, featuredAlbumID: featuredAlbumID, visiblePlaylistIDs: visiblePlaylistIDs)
    }

    /// Removes navigation routes whose backing album, playlist, or artist no longer exist in `library`.
    public mutating func reconcile(
        with library: Library,
        featuredAlbumID: Album.ID? = nil,
        visiblePlaylistIDs: Set<Playlist.ID>? = nil
    ) {
        var albumIDs = Set(library.albums.map(\.id))
        if let featuredAlbumID { albumIDs.insert(featuredAlbumID) }
        let playlistIDs = visiblePlaylistIDs ?? Set(library.playlists.map(\.id))
        let artistNames = Set(
            library.artists.map { $0.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() }
                + library.songs.map { $0.artist.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() }
        )

        var reconciled: [GallerySection: [GalleryNavigationRoute]] = [:]
        for (section, routes) in snapshot.pathsBySection {
            let valid = routes.filter { route in
                switch route {
                case let .album(id):
                    return albumIDs.contains(id)
                case let .playlist(id):
                    return playlistIDs.contains(id)
                case let .artist(name, fallbackAlbumID):
                    let normalized = name.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
                    if artistNames.contains(normalized) { return true }
                    if let fallbackAlbumID { return albumIDs.contains(fallbackAlbumID) }
                    return false
                }
            }
            if !valid.isEmpty {
                reconciled[section] = valid
            }
        }
        snapshot.pathsBySection = reconciled
    }

    /// Resets account-scoped search queries, navigation stacks, and transient sheets when switching or signing out of an account.
    public mutating func handleAccountChanged() {
        snapshot.pathsBySection = [:]
        snapshot.searchQuery = ""
        snapshot.searchScope = .all
        snapshot.songSearchQuery = ""
        isQueuePresented = false
        isPlayerPresented = false
        isEqualizerPresented = false
        isTextInputFocused = false
    }

    /// Prevents unmodified Space from hijacking playback while typing in a search field or text input.
    public var allowsUnmodifiedSpacePlaybackShortcut: Bool {
        !isTextInputFocused
    }
}
