import SwiftUI
import ToccataCore
#if os(macOS)
import AppKit
#endif

typealias Destination = GallerySection

extension GallerySection {
    var localizedTitle: String {
        switch self {
        case .home: String(localized: "Home")
        case .search: String(localized: "Search")
        case .favorites: String(localized: "Favorites")
        case .downloads: String(localized: "Downloads")
        case .albums: String(localized: "Albums")
        case .artists: String(localized: "Artists")
        case .songs: String(localized: "Songs")
        case .genres: String(localized: "Genres")
        case .playlists: String(localized: "Playlists")
        case .collections: String(localized: "Collections")
        }
    }

    var label: some View { Label(localizedTitle, systemImage: symbol) }
}

@MainActor
private extension MusicModel {
    var galleryPlaylists: [Playlist] {
        libraryEditing.mergedPlaylists(
            syncedPlaylists: library.playlists,
            songsByItemID: catalog?.songsByItemID ?? [:]
        )
    }
}

struct GalleryView: View {
    @Environment(MusicModel.self) private var music
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @ScaledMetric(relativeTo: .body) private var sidebarWidth = 218.0
    @State private var isSearchFieldPresented = false
    @State private var lastAudibleVolume = 0.65
    @FocusState private var searchFocused: Bool

    #if os(iOS)
    @Environment(\.horizontalSizeClass) private var sizeClass
    #endif
    #if os(macOS)
    @Environment(\.openWindow) private var openWindow
    #endif

    private let windowSession: GalleryWindowSession

    init(windowSession: GalleryWindowSession = .shared) {
        self.windowSession = windowSession
    }

    var body: some View {
        let inspectedSongBinding = Binding<Song?>(
            get: { windowSession.inspectedSong },
            set: { windowSession.inspectedSong = $0 }
        )

        Group {
            #if os(iOS)
            if sizeClass == .compact {
                phoneTabs
            } else {
                splitView
            }
            #else
            splitView
            #endif
        }
        .environment(windowSession)
        .environment(\.lastAudibleGalleryVolume, $lastAudibleVolume)
        .onChange(of: music.volume, initial: true) { previous, current in
            if current > 0 {
                lastAudibleVolume = current
            } else if previous > 0 {
                lastAudibleVolume = previous
            }
        }
        .libraryEditingHost(
            enabled: !windowSession.isPlayerPresented
                && !windowSession.isQueuePresented
                && windowSession.inspectedSong == nil
        )
        .onAppear {
            windowSession.handleWindowAppear(
                library: music.library,
                featuredAlbumID: music.featured?.id,
                visiblePlaylistIDs: Set(music.galleryPlaylists.map(\.id))
            )
            activateSearchIfPending()
            #if os(macOS)
            let openAction = openWindow
            GalleryWindowReopenController.shared.register {
                openAction(id: GalleryWindowSceneID.main)
            }
            #endif
        }
        .onDisappear {
            #if os(macOS)
            isSearchFieldPresented = false
            windowSession.handleWindowDisappear()
            #endif
        }
        .onChange(of: music.libraryRevision) {
            windowSession.reconcile(
                library: music.library,
                featuredAlbumID: music.featured?.id,
                visiblePlaylistIDs: Set(music.galleryPlaylists.map(\.id))
            )
        }
        .onChange(of: music.accountGeneration) {
            isSearchFieldPresented = false
            windowSession.handleAccountChanged()
            AlbumArtworkStore.shared.synchronizeAccount(
                session: music.jellyfinSession,
                generation: music.accountGeneration
            )
        }
        .onChange(of: windowSession.searchFocusGeneration) {
            activateSearchIfPending()
        }
        .onChange(of: searchFocused) { _, focused in
            if windowSession.selectedSection == .search {
                windowSession.setTextInputFocused(focused)
            }
        }
        .onChange(of: windowSession.selectedSection) { oldSection, newSection in
            if oldSection == .search && newSection != .search {
                isSearchFieldPresented = false
                windowSession.setTextInputFocused(false)
            } else if newSection == .search {
                activateSearchIfPending()
            }
        }
        // Record routed results after navigation. A tap gesture on a list link
        // can consume the selection before SwiftUI pushes its destination.
        .onChange(of: windowSession.path(for: .search)) { oldPath, newPath in
            if newPath.count > oldPath.count {
                let trimmed = windowSession.searchQuery.trimmingCharacters(in: .whitespacesAndNewlines)
                if !trimmed.isEmpty {
                    music.recordSearch(trimmed)
                }
            }
        }
        .sheet(isPresented: windowSession.isQueuePresentedBinding) {
            QueueView()
                .environment(windowSession)
        }
        .sheet(isPresented: windowSession.isEqualizerPresentedBinding) {
            EqualizerView()
        }
        .sheet(item: inspectedSongBinding) { song in
            TrackInfoSheet(song: song)
        }
        #if os(iOS)
        .fullScreenCover(isPresented: windowSession.isPlayerPresentedBinding) {
            NowPlayingView()
        }
        #else
        .sheet(isPresented: windowSession.isPlayerPresentedBinding) {
            NowPlayingView()
                .frame(minWidth: 680, idealWidth: 760, minHeight: 480, idealHeight: 540)
        }
        #endif
    }

    private var showsFeedback: Bool {
        !windowSession.isQueuePresented && !windowSession.isPlayerPresented
    }

    #if os(iOS)
    @ViewBuilder private var phoneTabs: some View {
        let librarySection = windowSession.compactLibrarySection
        let tabs = TabView(selection: windowSession.compactTabBinding) {
            Tab("Home", systemImage: "house", value: GalleryCompactTab.home) {
                NavigationStack(path: windowSession.pathBinding(for: .home)) {
                    HomeView()
                        .galleryNavigationDestinations()
                }
                .galleryFeedback(enabled: showsFeedback && windowSession.compactTab == .home)
            }
            Tab("Library", systemImage: "books.vertical", value: GalleryCompactTab.library) {
                NavigationStack(path: windowSession.pathBinding(for: librarySection)) {
                    LibraryView(section: windowSession.compactLibrarySectionBinding)
                        .galleryNavigationDestinations()
                }
                .id(librarySection)
                .galleryFeedback(enabled: showsFeedback && windowSession.compactTab == .library)
            }
            Tab("Downloads", systemImage: "arrow.down.circle", value: GalleryCompactTab.downloads) {
                NavigationStack(path: windowSession.pathBinding(for: .downloads)) {
                    LibrarySection(section: .downloads)
                        .galleryNavigationDestinations()
                }
                .galleryFeedback(enabled: showsFeedback && windowSession.compactTab == .downloads)
            }
            Tab(value: GalleryCompactTab.search, role: .search) {
                NavigationStack(path: windowSession.pathBinding(for: .search)) {
                    SearchView(
                        query: windowSession.searchQueryBinding,
                        scope: windowSession.searchScopeBinding
                    )
                    .galleryNavigationDestinations()
                }
                .searchable(
                    text: windowSession.searchQueryBinding,
                    isPresented: $isSearchFieldPresented,
                    prompt: "Artists, albums, songs, genres, playlists"
                )
                .searchFocused($searchFocused)
                .onSubmit(of: .search) {
                    music.recordSearch(windowSession.searchQuery)
                }
                .galleryFeedback(enabled: showsFeedback && windowSession.compactTab == .search)
            }
        }
        .tabViewSearchActivation(.searchTabSelection)
        if #available(iOS 26.1, *) {
            tabs.tabViewBottomAccessory(isEnabled: music.hasUserQueue) {
                MiniPlayer { windowSession.showPlayer() }
            }
        } else if music.hasUserQueue {
            tabs.tabViewBottomAccessory { MiniPlayer { windowSession.showPlayer() } }
        } else {
            tabs
        }
    }
    #endif

    private var splitView: some View {
        let activeSection = windowSession.selectedSection
        let sidebarMetrics = GalleryLayoutPolicy.sidebarMetrics(
            scaledBaseWidth: sidebarWidth,
            isAccessibilityTextSize: dynamicTypeSize.isAccessibilitySize
        )

        let navigation = NavigationSplitView {
            List(selection: windowSession.sidebarSelectionBinding) {
                ForEach(GallerySection.primarySidebarSections) { item in
                    item.label
                        .tag(item)
                        .contextMenu { sidebarContextMenu(for: item) }
                }
                Section("Library") {
                    ForEach(GallerySection.librarySidebarSections) { item in
                        item.label
                            .tag(item)
                            .contextMenu { sidebarContextMenu(for: item) }
                    }
                }
            }
            .lineLimit(sidebarMetrics.labelLineLimit)
            .minimumScaleFactor(dynamicTypeSize.isAccessibilitySize ? 1 : 0.8)
            #if os(iOS)
            .navigationTitle("Music")
            .toolbarTitleDisplayMode(.inlineLarge)
            #else
            .navigationTitle("Toccata")
            #endif
            .navigationSplitViewColumnWidth(
                min: sidebarMetrics.minWidth,
                ideal: sidebarMetrics.idealWidth,
                max: sidebarMetrics.maxWidth
            )
        } detail: {
            NavigationStack(path: windowSession.pathBinding(for: activeSection)) {
                detailContent(for: activeSection)
                    .galleryNavigationDestinations()
            }
            .id(activeSection)
        }
        .galleryFeedback(enabled: showsFeedback)

        // On Mac, the split view's scroll views can extend under a bottom safe-area inset.
        return VStack(spacing: 0) {
            navigation
            if music.hasUserQueue {
                PlayerBar(
                    showPlayer: { windowSession.showPlayer() },
                    showQueue: { windowSession.toggleQueue() }
                )
            }
        }
    }

    private func activateSearchIfPending() {
        guard windowSession.consumePendingSearchFocus() else { return }
        isSearchFieldPresented = true
        Task { @MainActor in
            await Task.yield()
            if windowSession.isMainWindowVisible, windowSession.selectedSection == .search {
                searchFocused = true
            }
        }
    }

    @ViewBuilder
    private func detailContent(for section: GallerySection) -> some View {
        switch section {
        case .home:
            HomeView()
        case .search:
            SearchView(
                query: windowSession.searchQueryBinding,
                scope: windowSession.searchScopeBinding
            )
            #if os(macOS)
            .searchable(
                text: windowSession.searchQueryBinding,
                isPresented: $isSearchFieldPresented,
                placement: .toolbar,
                prompt: "Artists, albums, songs, genres, playlists"
            )
            .background(SearchToolbarStyle())
            #else
            .searchable(
                text: windowSession.searchQueryBinding,
                isPresented: $isSearchFieldPresented,
                prompt: "Artists, albums, songs, genres, playlists"
            )
            #endif
            .searchFocused($searchFocused)
            .onSubmit(of: .search) {
                music.recordSearch(windowSession.searchQuery)
            }
        default:
            LibrarySection(section: section)
        }
    }

    @ViewBuilder
    private func sidebarContextMenu(for item: GallerySection) -> some View {
        Button("Open \(item.localizedTitle)", systemImage: item.symbol) {
            windowSession.selectSection(item)
        }
        switch item {
        case .songs:
            if !music.library.songs.isEmpty {
                Divider()
                Button("Play All Songs", systemImage: "play.fill") {
                    music.play(music.library.songs, from: 0, shuffled: false)
                }
                Button("Shuffle All Songs", systemImage: "shuffle") {
                    music.play(music.library.songs, from: 0, shuffled: true)
                }
            }
            Divider()
            Button("Search Songs…", systemImage: "magnifyingglass") {
                windowSession.requestTrackSearchFocus()
            }
        case .albums:
            if !music.library.songs.isEmpty {
                Divider()
                Button("Shuffle Library", systemImage: "shuffle") {
                    music.play(music.shuffleLibrarySongs, shuffled: true)
                }
            }
        case .favorites:
            if !music.eligibleSongIDs.isDisjoint(with: music.favorites) {
                Divider()
                Button("Play Favorites", systemImage: "play.fill") {
                    music.play(music.favoriteSongs, from: 0, shuffled: false)
                }
                Button("Shuffle Favorites", systemImage: "shuffle") {
                    music.play(music.favoriteSongs, from: 0, shuffled: true)
                }
            }
        case .downloads:
            if !music.eligibleSongIDs.isDisjoint(with: music.downloadedSongIDs) {
                Divider()
                Button("Play Downloads", systemImage: "play.fill") {
                    let ids = music.downloadedSongIDs
                    music.play(music.library.songs.filter { ids.contains($0.id) }, from: 0, shuffled: false)
                }
                Button("Shuffle Downloads", systemImage: "shuffle") {
                    let ids = music.downloadedSongIDs
                    music.play(music.library.songs.filter { ids.contains($0.id) }, from: 0, shuffled: true)
                }
            }
        case .search:
            Divider()
            Button("Focus Search", systemImage: "magnifyingglass") {
                windowSession.selectSection(.search)
                windowSession.requestSearchFocus()
            }
            if !windowSession.searchQuery.isEmpty {
                Button("Clear Search", systemImage: "xmark.circle") {
                    windowSession.searchQueryBinding.wrappedValue = ""
                }
            }
        default:
            EmptyView()
        }
    }
}

#if os(macOS)
private struct SearchToolbarStyle: NSViewRepresentable {
    func makeNSView(context: Context) -> NSView { NSView() }

    func updateNSView(_ view: NSView, context: Context) {
        // SwiftUI installs the native search item after updating the detail view.
        DispatchQueue.main.async { [weak view] in
            for case let item as NSSearchToolbarItem in view?.window?.toolbar?.items ?? [] {
                item.searchField.focusRingType = .none
            }
        }
    }
}
#endif

private struct GalleryNavigationDestinationsModifier: ViewModifier {
    @Environment(MusicModel.self) private var music

    func body(content: Content) -> some View {
        content.navigationDestination(for: GalleryNavigationRoute.self) { route in
            switch route {
            case let .album(id):
                if let album = resolveAlbum(id: id) {
                    AlbumView(album: album)
                } else {
                    ContentUnavailableView(
                        "Album unavailable",
                        systemImage: "square.stack",
                        description: Text("This album is no longer in the active library.")
                    )
                }
            case let .playlist(id):
                if let playlist = resolvePlaylist(id: id) {
                    BrowsePlaylistDetailView(playlist: playlist)
                } else {
                    ContentUnavailableView(
                        "Playlist unavailable",
                        systemImage: "music.note.list",
                        description: Text("This playlist is no longer in the active library.")
                    )
                }
            case let .artist(name, fallbackAlbumID):
                ArtistView(
                    artist: name,
                    fallbackAlbum: fallbackAlbumID.flatMap(resolveAlbum(id:))
                )
            }
        }
    }

    private func resolveAlbum(id: Album.ID) -> Album? {
        // The lookup itself is observation-ignored and replaced on each library revision.
        _ = music.libraryRevision
        if let match = music.albumsByID[id] {
            return match
        }
        if music.featured?.id == id {
            return music.featured
        }
        return nil
    }

    private func resolvePlaylist(id: Playlist.ID) -> Playlist? {
        music.galleryPlaylists.first(where: { $0.id == id })
    }
}

extension View {
    func galleryNavigationDestinations() -> some View {
        modifier(GalleryNavigationDestinationsModifier())
    }
}
