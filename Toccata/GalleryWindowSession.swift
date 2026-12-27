import SwiftUI
import ToccataCore
#if os(macOS)
import AppKit
#endif

/// Scene identifiers for the native Gallery windows.
enum GalleryWindowSceneID {
    static let main = "toccata.main"
}

/// One navigation session per iPad scene. The Mac reuses its session across reopen cycles.
@MainActor @Observable
final class GalleryWindowSession {
    static let shared = GalleryWindowSession()

    private var state: GalleryWindowStateMachine

    // Text edits do not change navigation. Observe them separately from the stacks and sheets.
    private(set) var searchQuery: String
    private(set) var songSearchQuery: String
    private(set) var isTextInputFocused: Bool

    func path(for section: GallerySection) -> [GalleryNavigationRoute] {
        state.path(for: section)
    }

    /// Active song displayed in the window-level Track Info sheet (opened from context menus).
    var inspectedSong: Song?

    @ObservationIgnored private var pendingSearchFocus = false
    @ObservationIgnored private var pendingSongSearchFocus = false

    init(state: GalleryWindowStateMachine = GalleryWindowStateMachine()) {
        self.state = state
        searchQuery = state.snapshot.searchQuery
        songSearchQuery = state.snapshot.songSearchQuery
        isTextInputFocused = state.isTextInputFocused
    }

    var selectedSection: GallerySection {
        state.selectedSection
    }

    var compactTab: GalleryCompactTab {
        state.compactTab
    }

    var compactLibrarySection: GallerySection {
        state.compactLibrarySection
    }

    var searchScope: BrowseSearchScope {
        state.snapshot.searchScope
    }

    var isMainWindowVisible: Bool {
        state.isMainWindowVisible
    }

    var isQueuePresented: Bool {
        state.isQueuePresented
    }

    var isPlayerPresented: Bool {
        state.isPlayerPresented
    }

    var isEqualizerPresented: Bool {
        state.isEqualizerPresented
    }

    var searchFocusGeneration: Int {
        state.searchFocusGeneration
    }

    var songSearchFocusGeneration: Int {
        state.songSearchFocusGeneration
    }

    /// True when Space can safely toggle playback without hijacking typing in a search or text field.
    var allowsUnmodifiedSpacePlaybackShortcut: Bool {
        guard !isTextInputFocused else { return false }
        #if os(macOS)
        if let responder = NSApp.keyWindow?.firstResponder, responder is NSTextView {
            return false
        }
        #endif
        return true
    }

    // MARK: - SwiftUI Bindings

    var sidebarSelectionBinding: Binding<GallerySection?> {
        Binding(
            get: { self.state.selectedSection },
            set: { newValue in
                guard let newValue else { return }
                self.selectSection(newValue)
            }
        )
    }

    var compactTabBinding: Binding<GalleryCompactTab> {
        Binding(
            get: { self.state.compactTab },
            set: { newValue in
                self.state.selectCompactTab(newValue)
            }
        )
    }

    var compactLibrarySectionBinding: Binding<GallerySection> {
        Binding(
            get: { self.state.compactLibrarySection },
            set: { newValue in
                self.state.selectCompactLibrarySection(newValue)
            }
        )
    }

    var searchQueryBinding: Binding<String> {
        Binding(
            get: { self.searchQuery },
            set: { self.searchQuery = $0 }
        )
    }

    var searchScopeBinding: Binding<BrowseSearchScope> {
        Binding(
            get: { self.state.snapshot.searchScope },
            set: { self.state.setSearchScope($0) }
        )
    }

    var songSearchQueryBinding: Binding<String> {
        Binding(
            get: { self.songSearchQuery },
            set: { self.songSearchQuery = $0 }
        )
    }

    var isQueuePresentedBinding: Binding<Bool> {
        Binding(
            get: { self.state.isQueuePresented },
            set: { self.state.setQueuePresented($0) }
        )
    }

    var isPlayerPresentedBinding: Binding<Bool> {
        Binding(
            get: { self.state.isPlayerPresented },
            set: { self.state.setPlayerPresented($0) }
        )
    }

    var isEqualizerPresentedBinding: Binding<Bool> {
        Binding(
            get: { self.state.isEqualizerPresented },
            set: { self.state.setEqualizerPresented($0) }
        )
    }

    func pathBinding(for section: GallerySection) -> Binding<[GalleryNavigationRoute]> {
        Binding(
            get: { self.state.path(for: section) },
            set: { self.state.setPath($0, for: section) }
        )
    }

    // MARK: - Navigation & Command Actions

    func selectSection(_ section: GallerySection) {
        state.selectSection(section)
    }

    func push(_ route: GalleryNavigationRoute, in section: GallerySection? = nil) {
        state.push(route, in: section)
    }

    func openAlbum(_ album: Album) {
        state.push(.album(id: album.id))
    }

    func openPlaylist(_ playlist: Playlist) {
        state.push(.playlist(id: playlist.id))
    }

    func openArtist(_ artist: String, fallbackAlbum: Album?) {
        state.push(.artist(name: artist, fallbackAlbumID: fallbackAlbum?.id))
    }

    func inspectSong(_ song: Song) {
        inspectedSong = song
    }

    func popToRoot(in section: GallerySection? = nil) {
        state.popToRoot(in: section)
    }

    func toggleQueue() {
        state.toggleQueue()
    }

    func showQueue() {
        state.setQueuePresented(true)
    }

    func togglePlayer() {
        state.togglePlayer()
    }

    func showPlayer() {
        state.setPlayerPresented(true)
    }

    func toggleEqualizer() {
        state.toggleEqualizer()
    }

    func showEqualizer() {
        state.setEqualizerPresented(true)
    }

    func requestSearchFocus() {
        let wasSongs = state.selectedSection == .songs
        pendingSongSearchFocus = wasSongs
        pendingSearchFocus = !wasSongs
        state.requestSearchFocus()
    }

    func requestTrackSearchFocus() {
        pendingSearchFocus = false
        pendingSongSearchFocus = true
        state.requestTrackSearchFocus()
    }

    func consumePendingSearchFocus() -> Bool {
        guard pendingSearchFocus, state.selectedSection == .search else { return false }
        pendingSearchFocus = false
        return true
    }

    func consumePendingSongSearchFocus() -> Bool {
        guard pendingSongSearchFocus, state.selectedSection == .songs else { return false }
        pendingSongSearchFocus = false
        return true
    }

    func setTextInputFocused(_ focused: Bool) {
        isTextInputFocused = focused
    }

    func handleWindowAppear(library: Library, featuredAlbumID: Album.ID? = nil, visiblePlaylistIDs: Set<Playlist.ID>? = nil) {
        state.handleWindowReopened(
            library: library,
            featuredAlbumID: featuredAlbumID,
            visiblePlaylistIDs: visiblePlaylistIDs
        )
    }

    func handleWindowDisappear() {
        pendingSearchFocus = false
        pendingSongSearchFocus = false
        inspectedSong = nil
        isTextInputFocused = false
        state.handleWindowClosed()
    }

    func reconcile(library: Library, featuredAlbumID: Album.ID? = nil, visiblePlaylistIDs: Set<Playlist.ID>? = nil) {
        state.reconcile(
            with: library,
            featuredAlbumID: featuredAlbumID,
            visiblePlaylistIDs: visiblePlaylistIDs
        )
    }

    func handleAccountChanged() {
        pendingSearchFocus = false
        pendingSongSearchFocus = false
        inspectedSong = nil
        isTextInputFocused = false
        searchQuery = ""
        songSearchQuery = ""
        state.handleAccountChanged()
    }
}
