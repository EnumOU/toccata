import SwiftUI
import ToccataCore

// MARK: - Recently Played Sources Shelf

struct HomeRecentSourcesShelf: View {
    let sources: [HomeResolvedSource]
    let canStartInstantMix: Bool
    let width: CGFloat
    let gutter: CGFloat
    let onStartInstantMix: (InstantMixSeed) -> Void

    var body: some View {
        HomeShelf(
            title: String(localized: "Recently Played"),
            items: sources.prefix(20),
            width: width,
            gutter: gutter
        ) {
            HomeFeedDestination { feed, canMix in
                HomeRecentSourcesDetailView(
                    sources: feed.recentlyPlayedSources,
                    canStartInstantMix: canMix,
                    onStartInstantMix: onStartInstantMix
                )
            }
        } tile: { _, item in
            HomeRecentSourceTile(
                item: item,
                canStartInstantMix: canStartInstantMix,
                onStartInstantMix: onStartInstantMix
            )
        }
    }
}

struct HomeRecentSourceTile: View {
    @Environment(MusicModel.self) private var music
    let item: HomeResolvedSource
    let canStartInstantMix: Bool
    let onStartInstantMix: (InstantMixSeed) -> Void

    private var isCurrent: Bool {
        guard let current = music.queue.current else { return false }
        switch item.kind {
        case let .favorites(songs), let .downloads(songs):
            let currentID = current.id
            return songs.contains { $0.id == currentID }
        case let .album(album, _):
            return NowPlayingMatcher.isCurrentAlbum(album, queueCurrent: current)
        case let .artist(name, _, _, _):
            return NowPlayingMatcher.isCurrentArtist(name, queueCurrent: current)
        case let .playlist(playlist):
            let currentID = current.id
            return playlist.songs.contains { $0.id == currentID }
        case let .genre(genre):
            let currentID = current.id
            return genre.songs.contains { $0.id == currentID }
        }
    }

    var body: some View {
        let current = isCurrent
        NavigationLink {
            destinationView
        } label: {
            VStack(alignment: .leading, spacing: 0) {
                artwork
                    .padding(.bottom, 8)
                GalleryTileTitle(title: item.title, isCurrent: current)
                Text(item.subtitle)
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
            }
            .lineLimit(1)
            .minimumScaleFactor(0.86)
            .contentShape(.rect)
        }
        .buttonStyle(.plain)
        .accessibilityValue(current ? (music.queue.isPlaying ? String(localized: "Now playing") : String(localized: "Paused")) : "")
        .contextMenu {
            HomeResolvedSourceActions(
                item: item,
                canStartInstantMix: canStartInstantMix,
                onStartInstantMix: onStartInstantMix
            )
        }
    }

    @ViewBuilder
    private var artwork: some View {
        switch item.kind {
        case .favorites:
            HomeSymbolTileCover(symbol: "heart.fill")
        case .downloads:
            HomeSymbolTileCover(symbol: "arrow.down.circle.fill")
        case let .album(album, _):
            Cover(album: album, pixelSize: 360)
                .overlay(alignment: .topTrailing) { ListenLaterBadge(album: album) }
        case let .playlist(playlist):
            HomePlaylistCover(playlist: playlist, pixelSize: 320)
        case let .genre(genre):
            HomeGenreArtwork(genre: genre, radius: 12, pixelSize: 320)
        case let .artist(_, albums, songs, _):
            if let lead = albums.first ?? songs.first?.album {
                Cover(album: lead, radius: 12, pixelSize: 360)
            } else {
                HomeSymbolTileCover(symbol: "music.mic")
            }
        }
    }

    @ViewBuilder
    private var destinationView: some View {
        switch item.kind {
        case .favorites:
            HomeFeedDestination { feed, canMix in
                HomeFavoritesDetailView(songs: feed.favoriteSongs, canStartInstantMix: canMix, onStartInstantMix: onStartInstantMix)
            }
        case .downloads:
            HomeFeedDestination { feed, canMix in
                HomeDownloadsDetailView(albums: feed.downloadedAlbums, snapshot: feed, canStartInstantMix: canMix,
                                        onStartInstantMix: onStartInstantMix)
            }
        case let .album(album, _):
            HomeAlbumDestination(albumID: album.id)
        case let .playlist(playlist):
            HomePlaylistDetailView(playlist: playlist, onStartInstantMix: onStartInstantMix)
        case let .genre(genre):
            HomeGenreDetailView(genre: genre, onStartInstantMix: onStartInstantMix)
        case let .artist(name, albums, _, _):
            ArtistView(artist: name, fallbackAlbum: albums.first)
        }
    }
}

// MARK: - Album Shelves

struct HomeAlbumsShelf: View {
    enum Kind {
        case recent, downloads, listenLater

        var title: String {
            switch self {
            case .recent: String(localized: "Recent Albums")
            case .downloads: String(localized: "Downloads")
            case .listenLater: String(localized: "Listen Later")
            }
        }
    }

    @Environment(MusicModel.self) private var music
    let kind: Kind
    let albums: [Album]
    let snapshot: HomeFeedSnapshot
    let canStartInstantMix: Bool
    let width: CGFloat
    let gutter: CGFloat
    let onStartInstantMix: (InstantMixSeed) -> Void

    var body: some View {
        HomeShelf(
            title: kind.title,
            items: albums.prefix(20),
            width: width,
            gutter: gutter
        ) {
            switch kind {
            case .downloads:
                HomeFeedDestination { feed, canMix in
                    HomeDownloadsDetailView(
                        albums: feed.downloadedAlbums,
                        snapshot: feed,
                        canStartInstantMix: canMix,
                        onStartInstantMix: onStartInstantMix
                    )
                }
            case .recent:
                HomeFeedDestination { feed, _ in
                    AlbumCollection(
                        title: kind.title,
                        albums: feed.recentAlbums,
                        defaultSortName: String(localized: "Recently added")
                    )
                }
            case .listenLater:
                HomeFeedDestination { feed, _ in
                    AlbumCollection(
                        title: kind.title,
                        albums: music.listenLaterAlbums(in: feed),
                        defaultSortName: String(localized: "Recently added"),
                        emptyDescription: String(localized: "Save albums from Album Actions or an album’s context menu.")
                    )
                }
            }
        } tile: { _, album in
            HomeEligibleAlbumTile(
                album: album,
                isDownload: kind == .downloads,
                eligibleSongs: snapshot.eligibleSongs(for: album),
                instantMixSeed: canStartInstantMix ? snapshot.instantMixSeed(for: album) : nil,
                onStartInstantMix: onStartInstantMix
            )
        }
    }
}

struct HomeEligibleAlbumTile: View {
    @Environment(MusicModel.self) private var music
    let album: Album
    var isDownload = false
    let eligibleSongs: [Song]
    let instantMixSeed: InstantMixSeed?
    let onStartInstantMix: (InstantMixSeed) -> Void

    private var isCurrent: Bool {
        NowPlayingMatcher.isCurrentAlbum(album, queueCurrent: music.queue.current)
    }

    var body: some View {
        let current = isCurrent
        NavigationLink {
            HomeAlbumDestination(albumID: album.id, isDownload: isDownload)
        } label: {
            VStack(alignment: .leading, spacing: 0) {
                Cover(album: album, pixelSize: 360)
                    .overlay(alignment: .topTrailing) { ListenLaterBadge(album: album) }
                    .padding(.bottom, 8)
                GalleryTileTitle(title: album.title, isCurrent: current)
                Text(album.artist)
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
            }
            .lineLimit(1)
            .minimumScaleFactor(0.86)
            .contentShape(.rect)
        }
        .buttonStyle(.plain)
        .accessibilityValue(current ? (music.queue.isPlaying ? "Now playing" : "Current album, paused") : "")
        .contextMenu {
            HomeAlbumContextActions(
                album: album,
                eligibleSongs: eligibleSongs,
                downloadsOnly: isDownload,
                instantMixSeed: instantMixSeed,
                onStartInstantMix: onStartInstantMix
            )
        }
    }
}

// MARK: - Recent Playlists Shelf

struct HomePlaylistsShelf: View {
    let playlists: [Playlist]
    let snapshot: HomeFeedSnapshot
    let canStartInstantMix: Bool
    let width: CGFloat
    let gutter: CGFloat
    let onStartInstantMix: (InstantMixSeed) -> Void

    var body: some View {
        HomeShelf(
            title: String(localized: "Recent Playlists"),
            items: playlists.prefix(20),
            width: width,
            gutter: gutter
        ) {
            HomeFeedDestination { feed, canMix in
                HomePlaylistsDetailView(
                    playlists: feed.recentPlaylists,
                    snapshot: feed,
                    canStartInstantMix: canMix,
                    onStartInstantMix: onStartInstantMix
                )
            }
        } tile: { _, playlist in
            HomePlaylistTile(
                playlist: playlist,
                canStartInstantMix: canStartInstantMix,
                instantMixSeed: snapshot.instantMixSeed(for: playlist),
                onStartInstantMix: onStartInstantMix
            )
        }
    }
}

struct HomePlaylistTile: View {
    @Environment(MusicModel.self) private var music
    let playlist: Playlist
    let canStartInstantMix: Bool
    let instantMixSeed: InstantMixSeed?
    let onStartInstantMix: (InstantMixSeed) -> Void

    var body: some View {
        NavigationLink {
            HomePlaylistDetailView(playlist: playlist, onStartInstantMix: onStartInstantMix)
        } label: {
            VStack(alignment: .leading, spacing: 0) {
                HomePlaylistCover(playlist: playlist, pixelSize: 320)
                    .padding(.bottom, 8)
                Text(playlist.title)
                    .font(.subheadline.weight(.medium))
                    .foregroundStyle(.primary)
                Text("^[\(playlist.songs.count) song](inflect: true)")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
            }
            .lineLimit(1)
            .minimumScaleFactor(0.86)
            .contentShape(.rect)
        }
        .buttonStyle(.plain)
        .contextMenu {
            HomePlaylistContextActions(
                playlist: playlist,
                canStartInstantMix: canStartInstantMix,
                instantMixSeed: instantMixSeed,
                onStartInstantMix: onStartInstantMix
            )
        }
    }
}

struct HomePlaylistCover: View {
    let playlist: Playlist
    var radius: CGFloat = 12
    var pixelSize: Int = 320

    private var distinctAlbums: [Album] {
        var result: [Album] = []
        var seen = Set<Album.ID>()
        for song in playlist.songs {
            if seen.insert(song.album.id).inserted {
                result.append(song.album)
                if result.count == 4 { break }
            }
        }
        return result
    }

    var body: some View {
        let albums = distinctAlbums
        Color.clear
            .aspectRatio(1, contentMode: .fit)
            .overlay {
                if albums.count >= 4 {
                    VStack(spacing: 1) {
                        HStack(spacing: 1) {
                            CoverArtworkFill(album: albums[0], pixelSize: min(240, pixelSize))
                            CoverArtworkFill(album: albums[1], pixelSize: min(240, pixelSize))
                        }
                        HStack(spacing: 1) {
                            CoverArtworkFill(album: albums[2], pixelSize: min(240, pixelSize))
                            CoverArtworkFill(album: albums[3], pixelSize: min(240, pixelSize))
                        }
                    }
                } else if let first = albums.first {
                    CoverArtworkFill(album: first, pixelSize: pixelSize)
                } else {
                    HomeSymbolTileCover(symbol: "music.note.list")
                }
            }
            .clipped()
            .clipShape(.rect(cornerRadius: radius))
            .overlay {
                RoundedRectangle(cornerRadius: radius)
                    .strokeBorder(.primary.opacity(0.08), lineWidth: 0.5)
            }
            .accessibilityHidden(true)
    }
}

// MARK: - Recent Genres Shelf

struct HomeGenresShelf: View {
    let genres: [HomeGenre]
    let snapshot: HomeFeedSnapshot
    let canStartInstantMix: Bool
    let width: CGFloat
    let gutter: CGFloat
    let onStartInstantMix: (InstantMixSeed) -> Void

    var body: some View {
        HomeShelf(
            title: String(localized: "Recent Genres"),
            items: genres.prefix(16),
            width: width,
            gutter: gutter
        ) {
            HomeFeedDestination { feed, canMix in
                HomeGenresDetailView(
                    genres: feed.recentGenres,
                    snapshot: feed,
                    canStartInstantMix: canMix,
                    onStartInstantMix: onStartInstantMix
                )
            }
        } tile: { _, genre in
            HomeGenreTile(
                genre: genre,
                snapshot: snapshot,
                canStartInstantMix: canStartInstantMix,
                onStartInstantMix: onStartInstantMix
            )
        }
    }
}

struct HomeGenreTile: View {
    @Environment(MusicModel.self) private var music
    let genre: HomeGenre
    let snapshot: HomeFeedSnapshot
    let canStartInstantMix: Bool
    let onStartInstantMix: (InstantMixSeed) -> Void

    var body: some View {
        NavigationLink {
            HomeGenreDetailView(genre: genre, onStartInstantMix: onStartInstantMix)
        } label: {
            HomeGenreArtwork(genre: genre, radius: 14, pixelSize: 320)
                .overlay(alignment: .bottomLeading) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(genre.name)
                            .font(.headline.bold())
                            .foregroundStyle(.white)
                            .lineLimit(2)
                        Text("^[\(genre.songs.count) song](inflect: true)")
                            .font(.caption.weight(.medium))
                            .foregroundStyle(.white.opacity(0.85))
                            .lineLimit(1)
                    }
                    .padding(12)
                }
                .contentShape(.rect(cornerRadius: 14))
        }
        .buttonStyle(.plain)
        .contextMenu {
            HomeGenreContextActions(
                genre: genre,
                canStartInstantMix: canStartInstantMix,
                instantMixSeed: snapshot.instantMixSeed(for: genre),
                onStartInstantMix: onStartInstantMix
            )
        }
    }
}

struct HomeGenreArtwork: View {
    let genre: HomeGenre
    var radius: CGFloat = 14
    var pixelSize: Int = 320

    var body: some View {
        Color.clear
            .aspectRatio(1.25, contentMode: .fit)
            .overlay {
                if let lead = genre.leadAlbum {
                    CoverArtworkFill(album: lead, pixelSize: pixelSize)
                } else {
                    LinearGradient(
                        colors: [Color.accentColor.opacity(0.9), Color.accentColor.opacity(0.45)],
                        startPoint: .topLeading,
                        endPoint: .bottomTrailing
                    )
                }
            }
            .overlay {
                LinearGradient(
                    stops: [
                        .init(color: .black.opacity(0.15), location: 0),
                        .init(color: .black.opacity(0.72), location: 1)
                    ],
                    startPoint: .top,
                    endPoint: .bottom
                )
            }
            .clipped()
            .clipShape(.rect(cornerRadius: radius))
            .overlay {
                RoundedRectangle(cornerRadius: radius)
                    .strokeBorder(.primary.opacity(0.1), lineWidth: 0.5)
            }
            .accessibilityHidden(true)
    }
}

// MARK: - Favorites Shelf

struct HomeFavoritesShelf: View {
    @Environment(MusicModel.self) private var music
    let songs: [Song]
    let snapshot: HomeFeedSnapshot
    let canStartInstantMix: Bool
    let width: CGFloat
    let gutter: CGFloat
    let onStartInstantMix: (InstantMixSeed) -> Void

    var body: some View {
        HomeShelf(
            title: String(localized: "Favorites"),
            items: songs.prefix(20),
            width: width,
            gutter: gutter
        ) {
            HomeFeedDestination { feed, canMix in
                HomeFavoritesDetailView(
                    songs: feed.favoriteSongs,
                    canStartInstantMix: canMix,
                    onStartInstantMix: onStartInstantMix
                )
            }
        } tile: { index, song in
            HomeFavoriteSongTile(
                song: song,
                index: index,
                allFavoriteSongs: songs,
                instantMixSeed: canStartInstantMix ? snapshot.instantMixSeed(for: song) : nil,
                onStartInstantMix: onStartInstantMix
            )
        }
    }
}

struct HomeFavoriteSongTile: View {
    @Environment(MusicModel.self) private var music
    let song: Song
    let index: Int
    let allFavoriteSongs: [Song]
    let instantMixSeed: InstantMixSeed?
    let onStartInstantMix: (InstantMixSeed) -> Void

    private var isCurrent: Bool {
        NowPlayingMatcher.isCurrentSong(song, queueCurrent: music.queue.current)
    }

    var body: some View {
        let current = isCurrent
        Button {
            music.play(allFavoriteSongs, from: index, shuffled: false, source: .favorites)
        } label: {
            VStack(alignment: .leading, spacing: 0) {
                Cover(album: song.album, pixelSize: 320)
                    .padding(.bottom, 8)
                GalleryTileTitle(title: song.title, isCurrent: current)
                Text(song.artist)
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
            }
            .lineLimit(1)
            .minimumScaleFactor(0.86)
            .contentShape(.rect)
        }
        .buttonStyle(.plain)
        .accessibilityLabel("Play favorite \(song.title) by \(song.artist)")
        .accessibilityValue(current ? (music.queue.isPlaying ? String(localized: "Now playing") : String(localized: "Current song, paused")) : "")
        .contextMenu {
            Button("Play from Favorites", systemImage: "play.fill") {
                music.play(allFavoriteSongs, from: index, shuffled: false, source: .favorites)
            }
            Button("Shuffle Favorites", systemImage: "shuffle") {
                music.play(allFavoriteSongs, from: 0, shuffled: true, source: .favorites)
            }
            if let instantMixSeed {
                Button("Start Instant Mix", systemImage: "sparkles") {
                    onStartInstantMix(instantMixSeed)
                }
            }
            Divider()
            QueueActions(songs: [song])
            Divider()
            FavoriteButton(song: song)
            SongLibraryActions(song: song)
            NavigationLink {
                AlbumView(album: music.resolveAlbum(for: song))
            } label: {
                Label("Go to Album", systemImage: "square.stack")
            }
            NavigationLink {
                ArtistView(artist: song.artist, fallbackAlbum: song.album)
            } label: {
                Label("Go to Artist", systemImage: "music.mic")
            }
        }
    }
}

// MARK: - Reusable Context Menus & Artwork Placeholders

struct HomeSymbolTileCover: View {
    let symbol: String

    var body: some View {
        ZStack {
            LinearGradient(
                colors: [Color.accentColor.opacity(0.82), Color.accentColor.opacity(0.35)],
                startPoint: .topLeading,
                endPoint: .bottomTrailing
            )
            Image(systemName: symbol)
                .font(.title2.weight(.semibold))
                .foregroundStyle(.white.opacity(0.92))
        }
    }
}

struct HomeAlbumContextActions: View {
    @Environment(MusicModel.self) private var music
    let album: Album
    let eligibleSongs: [Song]
    var downloadsOnly = false
    let instantMixSeed: InstantMixSeed?
    let onStartInstantMix: (InstantMixSeed) -> Void

    private func startAlbum(shuffled: Bool) {
        if downloadsOnly || music.isOffline {
            music.playDownloaded(eligibleSongs, shuffled: shuffled, source: .album(album.id))
        } else {
            music.play(eligibleSongs, shuffled: shuffled, source: .album(album.id))
        }
    }

    var body: some View {
        if !eligibleSongs.isEmpty {
            Button("Play Album", systemImage: "play.fill") {
                startAlbum(shuffled: false)
            }
            Button("Shuffle Album", systemImage: "shuffle") {
                startAlbum(shuffled: true)
            }
        }
        if let instantMixSeed {
            Button("Start Instant Mix", systemImage: "sparkles") {
                onStartInstantMix(instantMixSeed)
            }
        }
        if !eligibleSongs.isEmpty {
            Divider()
            QueueActions(songs: eligibleSongs, downloadsOnly: downloadsOnly || music.isOffline)
        }
        Divider()
        AlbumLibraryActions(album: album)
        DownloadButton(album: album)
    }
}

struct HomePlaylistContextActions: View {
    @Environment(MusicModel.self) private var music
    let playlist: Playlist
    let canStartInstantMix: Bool
    let instantMixSeed: InstantMixSeed?
    let onStartInstantMix: (InstantMixSeed) -> Void

    var body: some View {
        if !playlist.songs.isEmpty {
            Button("Play Playlist", systemImage: "play.fill") {
                music.play(playlist.songs, from: 0, shuffled: false, source: .playlist(playlist.id))
            }
            Button("Shuffle Playlist", systemImage: "shuffle") {
                music.play(playlist.songs, from: 0, shuffled: true, source: .playlist(playlist.id))
            }
        }
        if canStartInstantMix, let instantMixSeed {
            Button("Start Instant Mix", systemImage: "sparkles") {
                onStartInstantMix(instantMixSeed)
            }
        }
        if !playlist.songs.isEmpty {
            Divider()
            QueueActions(songs: playlist.songs)
        }
        PlaylistLibraryActions(playlist: playlist)
    }
}

struct HomeGenreContextActions: View {
    @Environment(MusicModel.self) private var music
    let genre: HomeGenre
    let canStartInstantMix: Bool
    let instantMixSeed: InstantMixSeed?
    let onStartInstantMix: (InstantMixSeed) -> Void

    var body: some View {
        if !genre.songs.isEmpty {
            Button("Play Genre", systemImage: "play.fill") {
                music.play(genre.songs, from: 0, shuffled: false, source: .genre(genre.name))
            }
            Button("Shuffle Genre", systemImage: "shuffle") {
                music.play(genre.songs, from: 0, shuffled: true, source: .genre(genre.name))
            }
        }
        if canStartInstantMix, let instantMixSeed {
            Button("Start Instant Mix", systemImage: "sparkles") {
                onStartInstantMix(instantMixSeed)
            }
        }
        if !genre.songs.isEmpty {
            Divider()
            QueueActions(songs: genre.songs)
        }
    }
}

struct HomeResolvedSourceActions: View {
    @Environment(MusicModel.self) private var music
    let item: HomeResolvedSource
    let canStartInstantMix: Bool
    let onStartInstantMix: (InstantMixSeed) -> Void

    var body: some View {
        let songs = item.playableSongs
        if !songs.isEmpty {
            Button("Play \(item.kindLabel)", systemImage: "play.fill") {
                music.play(songs, from: 0, shuffled: false, source: item.source)
            }
            Button("Shuffle \(item.kindLabel)", systemImage: "shuffle") {
                music.play(songs, from: 0, shuffled: true, source: item.source)
            }
        }
        if canStartInstantMix, let seed = item.instantMixSeed {
            Button("Start Instant Mix", systemImage: "sparkles") {
                onStartInstantMix(seed)
            }
        }
        if !songs.isEmpty {
            Divider()
            QueueActions(songs: songs)
        }
        if case let .album(album, _) = item.kind {
            Divider()
            AlbumLibraryActions(album: album)
            DownloadButton(album: album)
        }
    }
}
