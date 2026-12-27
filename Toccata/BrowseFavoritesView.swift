import SwiftUI
import ToccataCore

private struct FavoritesKey: Equatable, Sendable {
    let generation: UUID
    let revision: UUID
    let preferences: UUID
    let songs: Set<Song.ID>

    @concurrent func build(library: Library, metadata: BrowseMetadataSnapshot) async -> BrowseFavoritesSnapshot {
        BrowseEngine.favorites(in: library, metadata: metadata)
    }
}

/// Keep the current scope mounted while a favorite change is being projected.
struct FavoritesContent<Content: View>: View {
    @Environment(MusicModel.self) private var music
    var enabled = true
    @ViewBuilder let content: (BrowseFavoritesSnapshot?) -> Content
    @State private var displayed: (key: FavoritesKey, value: BrowseFavoritesSnapshot)?

    var body: some View {
        let key = FavoritesKey(generation: music.accountGeneration, revision: music.libraryRevision,
                      preferences: music.libraryPreferences.preferencesRevision, songs: music.favorites)
        let current = displayed?.key.generation == key.generation ? displayed?.value : nil
        content(enabled ? current : nil)
        .task(id: enabled ? key : nil) {
            guard enabled, displayed?.key != key else { return }
            let value = await key.build(library: music.library, metadata: music.makeBrowseMetadataSnapshot())
            if !Task.isCancelled { displayed = (key, value) }
        }
    }
}

/// Favorites browser supporting Songs, Albums, Artists, and Playlists with full
/// per-view sorting, index jumps, and Play/Shuffle actions.
struct BrowseFavoritesView: View {
    enum Scope: String, CaseIterable, Identifiable {
        case songs = "Songs"
        case albums = "Albums"
        case artists = "Artists"
        case playlists = "Playlists"

        var id: Self { self }
    }

    let title: String

    @State private var scope: Scope = .songs

    var body: some View {
        FavoritesContent { snapshot in
            if let snapshot { favorites(snapshot) } else { ProgressView() }
        }
    }

    private func favorites(_ snapshot: BrowseFavoritesSnapshot) -> some View {
        let hasNonSongFavorites = !snapshot.albums.isEmpty || !snapshot.artists.isEmpty || !snapshot.playlists.isEmpty
        return VStack(spacing: 0) {
            if hasNonSongFavorites {
                BrowseScopePicker(title: "Favorites", options: Scope.allCases, selection: $scope) {
                    Text(LocalizedStringKey($0.rawValue))
                }
                .padding(.horizontal, 20)
                .padding(.vertical, 8)
            }

            Group {
                switch hasNonSongFavorites ? scope : .songs {
                case .songs:
                    BrowseSongsView(
                        title: title,
                        songs: snapshot.songs,
                        source: .favorites,
                        emptyTitle: String(localized: "No favorite songs"),
                        emptySymbol: "heart",
                        emptyDescription: String(localized: "Tap the heart in Now Playing or swipe a song to save favorites.")
                    )
                case .albums:
                    AlbumCollection(
                        title: title,
                        albums: snapshot.albums,
                        defaultSortName: String(localized: "Library order"),
                        emptyTitle: String(localized: "No favorite albums"),
                        emptySymbol: "heart",
                        emptyDescription: String(localized: "Favorite albums synced from Jellyfin will appear here."),
                        sort: .title
                    )
                case .artists:
                    BrowseArtistsView(
                        title: title,
                        artistsOverride: snapshot.artists,
                        emptyTitle: String(localized: "No favorite artists"),
                        emptySymbol: "heart",
                        emptyDescription: String(localized: "Favorite artists synced from Jellyfin will appear here.")
                    )
                case .playlists:
                    BrowsePlaylistsView(
                        title: title,
                        playlistsOverride: snapshot.playlists,
                        emptyTitle: String(localized: "No favorite playlists"),
                        emptySymbol: "heart",
                        emptyDescription: String(localized: "Favorite playlists synced from Jellyfin will appear here.")
                    )
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .navigationTitle(title)
    }
}
