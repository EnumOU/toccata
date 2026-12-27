import SwiftUI
import ToccataCore

struct HomeAlbumDestination: View {
    let albumID: Album.ID
    var isDownload = false

    var body: some View {
        HomeFeedDestination { feed, _ in
            let albums = isDownload ? feed.downloadedAlbums : feed.eligibleAlbums
            if let album = albums.first(where: { $0.id == albumID }) {
                AlbumView(album: album)
            } else {
                ContentUnavailableView("Album Unavailable", systemImage: "square.stack")
            }
        }
    }
}

// MARK: - Recently Played Sources Full View

struct HomeRecentSourcesDetailView: View {
    let sources: [HomeResolvedSource]
    let canStartInstantMix: Bool
    let onStartInstantMix: (InstantMixSeed) -> Void

    var body: some View {
        Group {
            if sources.isEmpty {
                ContentUnavailableView(
                    "Nothing played yet",
                    systemImage: "clock",
                    description: Text("Albums, playlists, genres, and artists you listen to will appear here.")
                )
            } else {
                ScrollView {
                    LazyVGrid(
                        columns: [GridItem(.adaptive(minimum: 135, maximum: 230), spacing: 16)],
                        alignment: .leading,
                        spacing: 20
                    ) {
                        ForEach(sources) { item in
                            HomeRecentSourceTile(
                                item: item,
                                canStartInstantMix: canStartInstantMix,
                                onStartInstantMix: onStartInstantMix
                            )
                        }
                    }
                    .padding(.horizontal, 20)
                    .padding(.vertical, 12)
                }
            }
        }
        .navigationTitle("Recently Played")
    }
}

// MARK: - Recent Playlists Full View & Playlist Detail

struct HomePlaylistsDetailView: View {
    let playlists: [Playlist]
    let snapshot: HomeFeedSnapshot
    let canStartInstantMix: Bool
    let onStartInstantMix: (InstantMixSeed) -> Void

    var body: some View {
        Group {
            if playlists.isEmpty {
                ContentUnavailableView(
                    "No playlists",
                    systemImage: "music.note.list",
                    description: Text("Sync your Jellyfin library to see your playlists here.")
                )
            } else {
                ScrollView {
                    LazyVGrid(
                        columns: [GridItem(.adaptive(minimum: 135, maximum: 230), spacing: 16)],
                        alignment: .leading,
                        spacing: 20
                    ) {
                        ForEach(playlists) { playlist in
                            HomePlaylistTile(
                                playlist: playlist,
                                canStartInstantMix: canStartInstantMix,
                                instantMixSeed: snapshot.instantMixSeed(for: playlist),
                                onStartInstantMix: onStartInstantMix
                            )
                        }
                    }
                    .padding(.horizontal, 20)
                    .padding(.vertical, 12)
                }
            }
        }
        .navigationTitle("Recent Playlists")
    }
}

struct HomePlaylistDetailView: View {
    let playlist: Playlist
    let onStartInstantMix: (InstantMixSeed) -> Void

    var body: some View {
        HomeFeedDestination { feed, canMix in
            if let current = feed.recentPlaylists.first(where: { $0.id == playlist.id }) {
                content(playlist: current, snapshot: feed, canStartInstantMix: canMix)
            } else {
                ContentUnavailableView("Playlist Unavailable", systemImage: "music.note.list")
            }
        }
    }

    private func content(playlist: Playlist, snapshot: HomeFeedSnapshot, canStartInstantMix: Bool) -> some View {
        List {
            if !playlist.songs.isEmpty {
                VStack(spacing: 14) {
                    HomePlaylistCover(playlist: playlist, radius: 16, pixelSize: 480)
                        .frame(width: 210, height: 210)
                        .shadow(color: .black.opacity(0.16), radius: 14, y: 7)

                    VStack(spacing: 4) {
                        Text(playlist.title)
                            .font(.title2.bold())
                            .multilineTextAlignment(.center)
                        Text("^[\(playlist.songs.count) song](inflect: true)")
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                    }

                    HomeSourcePlayActions(
                        songs: playlist.songs,
                        source: .playlist(playlist.id),
                        instantMixSeed: canStartInstantMix ? snapshot.instantMixSeed(for: playlist) : nil,
                        onStartInstantMix: onStartInstantMix
                    )
                    .frame(maxWidth: 420)
                }
                .padding(.vertical, 12)
                .frame(maxWidth: .infinity)
                .listRowSeparator(.hidden)

                HomeSourceSongRows(
                    songs: playlist.songs,
                    source: .playlist(playlist.id),
                    canStartInstantMix: canStartInstantMix,
                    onStartInstantMix: onStartInstantMix
                )
            }
        }
        .listStyle(.plain)
        .navigationTitle(playlist.title)
        #if os(iOS)
        .navigationBarTitleDisplayMode(.inline)
        #endif
        .overlay {
            if playlist.songs.isEmpty {
                ContentUnavailableView(
                    "Empty playlist",
                    systemImage: "music.note.list",
                    description: Text("This playlist has no eligible songs.")
                )
            }
        }
    }
}

// MARK: - Recent Genres Full View & Genre Detail

struct HomeGenresDetailView: View {
    let genres: [HomeGenre]
    let snapshot: HomeFeedSnapshot
    let canStartInstantMix: Bool
    let onStartInstantMix: (InstantMixSeed) -> Void

    var body: some View {
        Group {
            if genres.isEmpty {
                ContentUnavailableView(
                    "No genres",
                    systemImage: "guitars",
                    description: Text("Genres from your synced Jellyfin library will appear here.")
                )
            } else {
                ScrollView {
                    LazyVGrid(
                        columns: [GridItem(.adaptive(minimum: 150, maximum: 240), spacing: 16)],
                        alignment: .leading,
                        spacing: 16
                    ) {
                        ForEach(genres) { genre in
                            HomeGenreTile(
                                genre: genre,
                                snapshot: snapshot,
                                canStartInstantMix: canStartInstantMix,
                                onStartInstantMix: onStartInstantMix
                            )
                        }
                    }
                    .padding(.horizontal, 20)
                    .padding(.vertical, 12)
                }
            }
        }
        .navigationTitle("Recent Genres")
    }
}

struct HomeGenreDetailView: View {
    let genre: HomeGenre
    let onStartInstantMix: (InstantMixSeed) -> Void

    var body: some View {
        HomeFeedDestination { feed, canMix in
            if let current = feed.recentGenres.first(where: { $0.id == genre.id }) {
                content(genre: current, snapshot: feed, canStartInstantMix: canMix)
            } else {
                ContentUnavailableView("Genre Unavailable", systemImage: "guitars")
            }
        }
    }

    private func content(genre: HomeGenre, snapshot: HomeFeedSnapshot, canStartInstantMix: Bool) -> some View {
        List {
            if !genre.songs.isEmpty {
                VStack(spacing: 14) {
                    HomeGenreArtwork(genre: genre, radius: 16, pixelSize: 480)
                        .frame(maxWidth: 260)
                        .shadow(color: .black.opacity(0.16), radius: 14, y: 7)

                    VStack(spacing: 4) {
                        Text(genre.name)
                            .font(.title2.bold())
                            .multilineTextAlignment(.center)
                        Text("^[\(genre.albums.count) album](inflect: true) · ^[\(genre.songs.count) song](inflect: true)")
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                    }

                    HomeSourcePlayActions(
                        songs: genre.songs,
                        source: .genre(genre.name),
                        instantMixSeed: canStartInstantMix ? snapshot.instantMixSeed(for: genre) : nil,
                        onStartInstantMix: onStartInstantMix
                    )
                    .frame(maxWidth: 420)
                }
                .padding(.vertical, 12)
                .frame(maxWidth: .infinity)
                .listRowSeparator(.hidden)

                if !genre.albums.isEmpty {
                    Section("Albums") {
                        ScrollView(.horizontal) {
                            LazyHStack(alignment: .top, spacing: 14) {
                                ForEach(genre.albums) { album in
                                    HomeEligibleAlbumTile(
                                        album: album,
                                        eligibleSongs: snapshot.eligibleSongs(for: album),
                                        instantMixSeed: canStartInstantMix ? snapshot.instantMixSeed(for: album) : nil,
                                        onStartInstantMix: onStartInstantMix
                                    )
                                    .frame(width: 148)
                                }
                            }
                            .padding(.vertical, 4)
                        }
                        .scrollIndicators(.hidden)
                        .contentMargins(.horizontal, 20, for: .scrollContent)
                        .listRowInsets(EdgeInsets(top: 4, leading: 0, bottom: 12, trailing: 0))
                        .listRowSeparator(.hidden)
                    }
                }

                Section("Songs") {
                    HomeSourceSongRows(
                        songs: genre.songs,
                        source: .genre(genre.name),
                        canStartInstantMix: canStartInstantMix,
                        onStartInstantMix: onStartInstantMix
                    )
                }
            }
        }
        .listStyle(.plain)
        .navigationTitle(genre.name)
        #if os(iOS)
        .navigationBarTitleDisplayMode(.inline)
        #endif
        .overlay {
            if genre.songs.isEmpty {
                ContentUnavailableView(
                    "No eligible songs",
                    systemImage: "guitars",
                    description: Text("This genre has no eligible songs to play.")
                )
            }
        }
    }
}

// MARK: - Downloads & Favorites Shelf Detail Views

struct HomeDownloadsDetailView: View {
    @Environment(MusicModel.self) private var music
    @State private var sort: BrowseAlbumSort = .original
    @State private var direction: BrowseSortDirection = .ascending
    let albums: [Album]
    let snapshot: HomeFeedSnapshot
    let canStartInstantMix: Bool
    let onStartInstantMix: (InstantMixSeed) -> Void

    var body: some View {
        let displayed = BrowseEngine.sortAlbums(
            albums, by: sort, direction: direction, metadata: music.makeBrowseMetadataSnapshot()
        )
        Group {
            if albums.isEmpty {
                ContentUnavailableView(
                    "No downloaded albums",
                    systemImage: "arrow.down.circle",
                    description: Text("Use the download button on an album to keep it here.")
                )
            } else {
                ScrollView {
                    LazyVGrid(
                        columns: [GridItem(.adaptive(minimum: 135, maximum: 230), spacing: 16)],
                        alignment: .leading,
                        spacing: 20
                    ) {
                        ForEach(displayed) { album in
                            HomeEligibleAlbumTile(
                                album: album,
                                isDownload: true,
                                eligibleSongs: snapshot.eligibleSongs(for: album),
                                instantMixSeed: canStartInstantMix ? snapshot.instantMixSeed(for: album) : nil,
                                onStartInstantMix: onStartInstantMix
                            )
                        }
                    }
                    .padding(.horizontal, 20)
                    .padding(.vertical, 12)
                }
            }
        }
        .navigationTitle("Downloads")
        .toolbar {
            if snapshot.quickShuffleDownloads.isAvailable {
                ToolbarItem {
                    BrowseSortMenu(title: String(localized: "Sort downloads"), selection: $sort, direction: $direction,
                                   defaultDirection: \.defaultDirection)
                }
                ToolbarItem(placement: .primaryAction) {
                    Button("Shuffle Downloads", systemImage: "shuffle") {
                        music.play(displayed.flatMap(\.songs), shuffled: true, source: .downloads)
                    }
                }
            }
        }
    }
}

struct HomeFavoritesDetailView: View {
    @Environment(MusicModel.self) private var music
    @State private var sort: BrowseSongSort = .title
    @State private var direction: BrowseSortDirection = .ascending
    let songs: [Song]
    let canStartInstantMix: Bool
    let onStartInstantMix: (InstantMixSeed) -> Void

    var body: some View {
        let displayed = BrowseEngine.sortSongs(
            songs, by: sort, direction: direction, metadata: music.makeBrowseMetadataSnapshot()
        ).map(\.song)
        List {
            if !songs.isEmpty {
                HomeSourcePlayActions(
                    songs: displayed,
                    source: .favorites,
                    instantMixSeed: nil,
                    onStartInstantMix: onStartInstantMix
                )
                .padding(.vertical, 8)
                .listRowSeparator(.hidden, edges: .top)

                HomeSourceSongRows(
                    songs: displayed,
                    source: .favorites,
                    canStartInstantMix: canStartInstantMix,
                    onStartInstantMix: onStartInstantMix
                )
            }
        }
        .listStyle(.plain)
        .navigationTitle("Favorites")
        .toolbar {
            if !songs.isEmpty {
                ToolbarItem {
                    BrowseSortMenu(title: String(localized: "Sort favorites"), selection: $sort, direction: $direction,
                                   defaultDirection: \.defaultDirection)
                }
            }
        }
        .overlay {
            if songs.isEmpty {
                ContentUnavailableView(
                    "No favorite songs",
                    systemImage: "heart",
                    description: Text("Tap the heart in Now Playing to save a song.")
                )
            }
        }
    }
}

// MARK: - Shared Source Play Controls & Song Rows

struct HomeSourcePlayActions: View {
    @Environment(MusicModel.self) private var music
    let songs: [Song]
    let source: RecentPlaybackSource?
    let instantMixSeed: InstantMixSeed?
    let onStartInstantMix: (InstantMixSeed) -> Void

    var body: some View {
        VStack(spacing: 10) {
            BrowsePlayShuffleHeader(
                songCount: songs.count,
                onPlay: { music.play(songs, from: 0, shuffled: false, source: source) },
                onShuffle: { music.play(songs, from: 0, shuffled: true, source: source) }
            )

            if let instantMixSeed {
                Button {
                    onStartInstantMix(instantMixSeed)
                } label: {
                    Label("Instant Mix", systemImage: "sparkles")
                        .frame(maxWidth: .infinity)
                }
                .playbackActionStyle()
            }
        }
    }
}

struct HomeSourceSongRows: View {
    private struct RowID: Hashable {
        let songID: Song.ID
        let occurrence: Int
    }

    private struct SongRow: Identifiable {
        let id: RowID
        let index: Int
        let song: Song
    }

    @Environment(MusicModel.self) private var music
    let songs: [Song]
    let source: RecentPlaybackSource?
    let canStartInstantMix: Bool
    let onStartInstantMix: (InstantMixSeed) -> Void

    private var currentIndex: Int? {
        if case let .playlist(id) = source {
            return music.currentPlaylistIndex(in: Playlist(id: id, title: "", songs: songs))
        }
        guard let currentID = music.queue.current?.id else { return nil }
        return songs.firstIndex { $0.id == currentID }
    }

    private var rows: [SongRow] {
        var counts: [Song.ID: Int] = [:]
        counts.reserveCapacity(songs.count)
        return songs.enumerated().map { index, song in
            let occurrence = counts[song.id, default: 0]
            counts[song.id] = occurrence + 1
            return SongRow(id: RowID(songID: song.id, occurrence: occurrence), index: index, song: song)
        }
    }

    var body: some View {
        let playing = currentIndex
        ForEach(rows) { row in
            let index = row.index
            let song = row.song
            let current = index == playing
            HStack(spacing: 10) {
                Button {
                    music.play(songs, from: index, shuffled: false, source: source)
                } label: {
                    HStack(spacing: 12) {
                        Cover(album: song.album, radius: 6, pixelSize: 160)
                            .frame(width: 44, height: 44)
                            .overlay {
                                if current {
                                    RoundedRectangle(cornerRadius: 6)
                                        .fill(.black.opacity(0.42))
                                    PlayingIndicator(isPlaying: music.queue.isPlaying, size: 14)
                                        .foregroundStyle(.white)
                                }
                            }
                        VStack(alignment: .leading, spacing: 2) {
                            Text(song.title)
                                .fontWeight(current ? .semibold : .regular)
                                .foregroundStyle(current ? Color.accentColor : .primary)
                            Text(song.artist)
                                .font(.subheadline)
                                .foregroundStyle(.secondary)
                        }
                        .lineLimit(1)
                        Spacer(minLength: 0)
                        if music.favorites.contains(song.id) {
                            Image(systemName: "heart.fill")
                                .font(.caption)
                                .foregroundStyle(Color.accentColor)
                        }
                        Text(PlaybackTimeFormatter.format(song.duration))
                            .font(.subheadline.monospacedDigit())
                            .foregroundStyle(.secondary)
                    }
                    .frame(minHeight: 40)
                    .contentShape(.rect)
                }
                .buttonStyle(.plain)
                .accessibilityValue(current ? (music.queue.isPlaying ? "Now playing" : "Current song, paused") : "")

                Menu {
                    songMenu(for: song)
                } label: {
                    Image(systemName: "ellipsis")
                        .frame(width: 32, height: 40)
                }
                .menuStyle(.borderlessButton)
                .menuIndicator(.hidden)
                .fixedSize()
                .accessibilityLabel("More options for \(song.title)")
            }
            .contextMenu { songMenu(for: song) }
            .swipeActions(edge: .leading) {
                Button("Play Next", systemImage: "text.line.first.and.arrowtriangle.forward") {
                    music.queue.enqueue([song], next: true)
                }
                .tint(.orange)
                Button("Play Later", systemImage: "text.line.last.and.arrowtriangle.forward") {
                    music.queue.enqueue([song], next: false)
                }
                .tint(.blue)
            }
            .swipeActions {
                FavoriteButton(song: song).tint(.accentColor)
            }
        }
    }

    @ViewBuilder
    private func songMenu(for song: Song) -> some View {
        let resolvedAlbum = music.resolveAlbum(for: song)
        FavoriteButton(song: song)
        SongLibraryActions(song: song)
        if canStartInstantMix, let seed = InstantMixSeed.forSong(song) {
            Button("Start Instant Mix", systemImage: "sparkles") {
                onStartInstantMix(seed)
            }
        }
        QueueActions(songs: [song])
        Divider()
        NavigationLink {
            AlbumView(album: resolvedAlbum)
        } label: {
            Label("Go to Album", systemImage: "square.stack")
        }
        NavigationLink {
            ArtistView(artist: song.artist, fallbackAlbum: resolvedAlbum)
        } label: {
            Label("Go to Artist", systemImage: "music.mic")
        }
        DownloadButton(album: resolvedAlbum)
    }
}
