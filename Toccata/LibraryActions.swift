import SwiftUI
import ToccataCore

/// Shared actions for detail screens, search results and the player.
struct SaveMusicAction: View {
    @Environment(MusicModel.self) private var music
    let songs: [Song]
    let label: String

    var body: some View {
        let tracks = songs.compactMap { music.catalog?.tracksBySongID[$0.id] }
        if !tracks.isEmpty {
            DownloadTransferActionButton(controller: music.downloadTransfers, tracks: tracks, itemLabel: label)
        }
    }
}

struct SongLibraryActions: View {
    let song: Song
    var current = false

    var body: some View {
        if song.track.jellyfinID != nil {
            if current { LibraryEditingCurrentTrackMenuSection(song: song) }
            else { LibraryEditingSongMenuSection(song: song) }
            SaveMusicAction(songs: [song], label: String(localized: "Track"))
            IgnoreSongAction(song: song)
        }
    }
}

struct IgnoreSongAction: View {
    @Environment(MusicModel.self) private var music
    let song: Song

    var body: some View {
        if song.track.jellyfinID != nil, music.libraryPreferences.activeScope != nil {
            let ignored = music.libraryPreferences.isSongIgnored(song)
            IgnoreTrackMenuAction(isIgnored: ignored) {
                if ignored {
                    _ = music.libraryPreferences.restoreTrack(song.id)
                } else {
                    music.libraryPreferences.ignoreTrack(song)
                }
            }
        }
    }
}

private struct EntityFavoriteAction: View {
    @Environment(MusicModel.self) private var music
    let target: LibraryFavoriteTarget?
    let selected: Bool

    var body: some View {
        if let target, music.jellyfinSession != nil {
            FavoriteMenuAction(isFavorite: selected, itemLabel: target.kind.displayName) {
                music.toggleFavorite(target, isFavorite: selected)
            }
            .disabled(music.libraryPreferences.isPendingFavorite(target))
        }
    }
}

struct AlbumLibraryActions: View {
    @Environment(MusicModel.self) private var music
    let album: Album

    var body: some View {
        ListenLaterAlbumAction(album: album)
        LibraryEditingAlbumMenuSection(album: album)
        if let synced = music.browseMetadata.syncedAlbum(for: album) {
            EntityFavoriteAction(target: .album(synced), selected: synced.isFavorite)
        }
    }
}

struct ListenLaterAlbumAction: View {
    @Environment(MusicModel.self) private var music
    let album: Album

    var body: some View {
        if let isSaved = music.listenLaterState(for: album) {
            let generation = music.accountGeneration
            if isSaved {
                Button("Remove from Listen Later", systemImage: "bookmark.slash") {
                    music.setListenLater(false, for: album, generation: generation)
                }
            } else {
                Button("Add to Listen Later", systemImage: "bookmark") {
                    music.setListenLater(true, for: album, generation: generation)
                }
            }
        }
    }
}

/// Only mark albums, never individual tracks or the player's artwork.
struct ListenLaterBadge: View {
    @Environment(MusicModel.self) private var music
    let album: Album
    var compact = false

    var body: some View {
        if music.listenLaterState(for: album) == true {
            Image(systemName: "bookmark.fill")
                .font(.system(size: compact ? 9 : 12, weight: .semibold))
                .foregroundStyle(.white)
                .frame(width: compact ? 16 : 24, height: compact ? 16 : 24)
                .background(.black.opacity(0.65), in: .circle)
                .padding(compact ? 2 : 6)
                .accessibilityLabel("Listen Later")
                .allowsHitTesting(false)
        }
    }
}

struct ArtistFavoriteAction: View {
    @Environment(MusicModel.self) private var music
    let artist: String

    var body: some View {
        if let synced = music.browseMetadata.syncedArtist(named: artist) {
            EntityFavoriteAction(target: .artist(synced), selected: synced.isFavorite)
        }
    }
}

struct PlaylistLibraryActions: View {
    @Environment(MusicModel.self) private var music
    let playlist: Playlist

    var body: some View {
        if let synced = music.browseMetadata.syncedPlaylist(for: playlist) {
            EntityFavoriteAction(target: .playlist(synced), selected: synced.isFavorite)
        }
        SaveMusicAction(songs: playlist.songs, label: String(localized: "Playlist"))
    }
}

struct StartInstantMixButton: View {
    @Environment(MusicModel.self) private var music
    let seed: InstantMixSeed
    @Binding var error: String?

    var body: some View {
        Button("Start Instant Mix", systemImage: "sparkles") {
            music.startInstantMix(seed: seed) { error = $0 }
        }
        .disabled(music.isLoadingInstantMix)
    }
}

extension View {
    func instantMixFeedback(error: Binding<String?>) -> some View {
        modifier(InstantMixFeedback(error: error))
    }
}

private struct InstantMixFeedback: ViewModifier {
    @Environment(MusicModel.self) private var music
    @Binding var error: String?

    func body(content: Content) -> some View {
        content
            .overlay {
                if music.isLoadingInstantMix {
                    ProgressView("Instant Mix")
                        .padding()
                        .background(.regularMaterial, in: .rect(cornerRadius: 16))
                        .allowsHitTesting(false)
                }
            }
            .alert("Instant Mix", isPresented: Binding(
                get: { error != nil }, set: { if !$0 { error = nil } }
            )) {
                Button("OK") { error = nil }
            } message: {
                Text(error ?? "")
            }
    }
}
