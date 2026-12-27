import SwiftUI
import ToccataCore

struct GalleryLinkHandling: ViewModifier {
    @Environment(MusicModel.self) private var music
    @State private var detail: SystemNavigationRequest?
    @State private var actions = SystemActionsCoordinator()
    let window: GalleryWindowSession

    func body(content: Content) -> some View {
        content
            .systemActionsHandlers(coordinator: actions)
            .onChange(of: actions.pendingNavigation?.id, initial: true) {
                guard let request = actions.consumePendingNavigation(), !music.signingOut else { return }
                if request.destination == .nowPlaying && !music.hasUserQueue {
                    window.open(.home)
                    return
                }
                window.open(request.destination)
                switch request.destination {
                case .collection, .genre: detail = request
                default: detail = nil
                }
            }
            .onChange(of: music.accountGeneration) { detail = nil }
            .sheet(item: $detail) { request in
                NavigationStack {
                    SystemActionDetailDestinationView(destination: request.destination)
                        .toolbar {
                            ToolbarItem(placement: .confirmationAction) {
                                Button("Done") { detail = nil }
                            }
                        }
                }
                .environment(window)
                .galleryFeedback()
                .libraryEditingHost()
            }
            .alert("Unable to Open", isPresented: Binding(
                get: { actions.lastNavigationNotice != nil },
                set: { if !$0 { actions.dismissNavigationNotice() } }
            )) {
                Button("OK") { actions.dismissNavigationNotice() }
            } message: {
                Text(actions.lastNavigationNotice ?? "")
            }
    }
}

extension GalleryWindowSession {
    /// External links are navigational. The listener chooses whether to play.
    func open(_ destination: SystemResolvedDestination) {
        inspectedSong = nil
        isQueuePresentedBinding.wrappedValue = false
        isEqualizerPresentedBinding.wrappedValue = false
        if destination == .nowPlaying {
            showPlayer()
            return
        }
        isPlayerPresentedBinding.wrappedValue = false
        func root(_ section: GallerySection) {
            selectSection(section)
            popToRoot(in: section)
        }
        switch destination {
        case .nowPlaying: break
        case .home: root(.home)
        case .library: root(compactLibrarySection)
        case .favorites: root(.favorites)
        case .downloads: root(.downloads)
        case .albums: root(.albums)
        case .artists: root(.artists)
        case .songs: root(.songs)
        case .genres: root(.genres)
        case .playlists: root(.playlists)
        case .collections: root(.collections)
        case let .search(query):
            root(.search)
            searchScopeBinding.wrappedValue = .all
            searchQueryBinding.wrappedValue = query ?? ""
            if query == nil { requestSearchFocus() }
        case let .album(album):
            root(.albums)
            openAlbum(album)
        case let .artist(name, album):
            root(.artists)
            openArtist(name, fallbackAlbum: album)
        case let .playlist(playlist):
            root(.playlists)
            openPlaylist(playlist)
        case let .song(song, album):
            root(.albums)
            openAlbum(album)
            inspectSong(song)
        case .genre: root(.genres)
        case .collection: root(.collections)
        }
    }
}
