import SwiftUI
import ToccataCore

/// Sortable genres browser derived from local synced track, album, and artist metadata.
struct BrowseGenresView: View {
    @Environment(MusicModel.self) private var music

    let title: String

    @State private var sort: BrowseGenreSort = .name
    @State private var direction: BrowseSortDirection = BrowseGenreSort.name.defaultDirection
    @State private var completedKey: ComputeKey?
    @State private var computedGenres: [BrowseGenreItem]?

    private struct ComputeKey: Equatable {
        let sort: BrowseGenreSort
        let direction: BrowseSortDirection
        let libraryRevision: UUID
    }

    private var computeKey: ComputeKey {
        ComputeKey(sort: sort, direction: direction, libraryRevision: music.libraryRevision)
    }

    private func genres(for key: ComputeKey) -> [BrowseGenreItem] {
        if completedKey?.libraryRevision == key.libraryRevision, let computedGenres { return computedGenres }
        if music.library.songs.count <= 400 {
            return BrowseEngine.genres(
                in: music.library,
                metadata: music.makeBrowseMetadataSnapshot(),
                sort: sort,
                direction: direction
            )
        }
        return []
    }

    var body: some View {
        let key = computeKey
        let items = genres(for: key)
        let isLoading = completedKey != key && music.library.songs.count > 400
        let displayedKey = completedKey?.libraryRevision == key.libraryRevision ? completedKey ?? key : key
        let indexed = BrowseIndexedList(
            items: items, direction: displayedKey.direction, indexedBy: displayedKey.sort == .name ? \.name : nil
        )
        BrowseList(indexed: indexed, header: {}) { genre in
            BrowseGenreRow(genre: genre, showPlayCount: sort == .playCount)
        }
        .navigationTitle(title)
        .overlay {
            if items.isEmpty && isLoading {
                ProgressView("Loading genres…")
            } else if items.isEmpty {
                ContentUnavailableView(
                    "No genres",
                    systemImage: "guitars",
                    description: Text("Sync a Jellyfin library with genre tags to browse by genre.")
                )
            }
        }
        .toolbar {
            if !items.isEmpty || isLoading {
                ToolbarItem {
                    BrowseSortMenu(
                        title: String(localized: "Sort genres"),
                        selection: $sort,
                        direction: $direction,
                        defaultDirection: \.defaultDirection
                    )
                }
            }
        }
        .task(id: key) {
            guard !Task.isCancelled, key == computeKey else { return }
            let library = music.library
            let snapshot = music.makeBrowseMetadataSnapshot()
            let currentSort = sort
            let currentDirection = direction
            let result = await Task.detached(priority: .userInitiated) {
                BrowseEngine.genres(in: library, metadata: snapshot, sort: currentSort, direction: currentDirection)
            }.value
            guard !Task.isCancelled, key == computeKey else { return }
            computedGenres = result
            completedKey = key
        }
    }
}

struct BrowseGenreRow: View {
    @Environment(MusicModel.self) private var music
    let genre: BrowseGenreItem
    var showPlayCount: Bool = false
    var onSelect: (() -> Void)? = nil

    private var subtitle: String {
        var parts = [
            BrowseMetadataFormatter.albumCount(genre.albums.count),
            BrowseMetadataFormatter.songCount(genre.songs.count)
        ]
        if showPlayCount && genre.playCount > 0 {
            parts.append(BrowseMetadataFormatter.playCount(genre.playCount))
        }
        return parts.joined(separator: " · ")
    }

    var body: some View {
        NavigationLink {
            BrowseGenreDetailView(genre: genre)
                .onAppear { onSelect?() }
        } label: {
            HStack(spacing: 12) {
                if let artworkAlbum = genre.artworkAlbum {
                    Cover(album: artworkAlbum, radius: 10, pixelSize: 160)
                        .frame(width: 52, height: 52)
                } else {
                    RoundedRectangle(cornerRadius: 10)
                        .fill(Color.accentColor.opacity(0.16))
                        .frame(width: 52, height: 52)
                        .overlay {
                            Image(systemName: "guitars")
                                .foregroundStyle(Color.accentColor)
                        }
                }
                VStack(alignment: .leading, spacing: 3) {
                    Text(genre.name)
                        .font(.body.weight(.medium))
                    Text(subtitle)
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                }
                .lineLimit(1)
            }
            .padding(.vertical, 3)
        }
        .contextMenu {
            if !genre.songs.isEmpty {
                Button("Play Genre", systemImage: "play.fill") {
                    music.play(genre.songs, from: 0, shuffled: false, source: .genre(genre.name))
                }
                Button("Shuffle Genre", systemImage: "shuffle") {
                    music.play(genre.songs, from: 0, shuffled: true, source: .genre(genre.name))
                }
                ShuffleAlbumsButton(albums: genre.albums, source: .genre(genre.name))
                Divider()
                QueueActions(songs: genre.songs)
            }
        }
    }
}

/// Genre detail view featuring Play/Shuffle with `.genre(name)` source attribution,
/// a horizontal Albums shelf, and a sortable Songs section.
struct BrowseGenreDetailView: View {
    @Environment(MusicModel.self) private var music
    let genre: BrowseGenreItem

    @State private var resolvedGenre: BrowseGenreItem?
    @State private var completedKey: GenreKey?
    @State private var songSort: BrowseSongSort = .title
    @State private var songDirection: BrowseSortDirection = BrowseSongSort.title.defaultDirection

    private struct GenreKey: Equatable, Sendable {
        let id: String
        let libraryRevision: UUID
    }

    private var currentKey: GenreKey {
        GenreKey(id: genre.id, libraryRevision: music.libraryRevision)
    }

    private func sortedSongs(in genre: BrowseGenreItem) -> [BrowseSongItem] {
        BrowseEngine.sortSongs(
            genre.songs,
            by: songSort,
            direction: songDirection,
            metadata: music.makeBrowseMetadataSnapshot()
        )
    }

    private func summary(for genre: BrowseGenreItem) -> String {
        let albumPart = BrowseMetadataFormatter.albumCount(genre.albums.count)
        let songPart = BrowseMetadataFormatter.songCount(genre.songs.count)
        let duration = BrowseMetadataFormatter.durationSummary(genre.songs.reduce(0.0) { $0 + $1.duration })
        return duration.isEmpty ? "\(albumPart) · \(songPart)" : "\(albumPart) · \(songPart) · \(duration)"
    }

    var body: some View {
        let key = currentKey
        Group {
            if completedKey != key {
                ProgressView("Loading genre…")
            } else if let resolvedGenre {
                genreContent(resolvedGenre)
            } else {
                ContentUnavailableView("No songs in this genre", systemImage: "guitars")
            }
        }
        .navigationTitle(genre.name)
        #if os(iOS)
        .navigationBarTitleDisplayMode(.inline)
        #endif
        .task(id: key) {
            guard !Task.isCancelled, key == currentKey else { return }
            let library = music.library
            let metadata = music.makeBrowseMetadataSnapshot()
            let result = await Task.detached(priority: .userInitiated) {
                BrowseEngine.genres(in: library, metadata: metadata).first { $0.id == key.id }
            }.value
            guard !Task.isCancelled, key == currentKey else { return }
            resolvedGenre = result
            completedKey = key
        }
    }

    private func genreContent(_ genre: BrowseGenreItem) -> some View {
        let items = sortedSongs(in: genre)
        return List {
            BrowsePlayShuffleHeader(
                songCount: items.count,
                secondarySummary: summary(for: genre),
                onPlay: {
                    music.execute(BrowseEngine.playRequest(
                        for: items,
                        startingAt: 0,
                        shuffled: false,
                        source: .genre(genre.name)
                    ))
                },
                onShuffle: {
                    music.execute(BrowseEngine.playRequest(
                        for: items,
                        startingAt: 0,
                        shuffled: true,
                        source: .genre(genre.name)
                    ))
                },
                shuffleAlbums: ShuffleAlbumsButton(albums: genre.albums, source: .genre(genre.name))
            )
            .listRowSeparator(.hidden, edges: .top)

            if !genre.albums.isEmpty {
                Section {
                    ScrollView(.horizontal) {
                        LazyHStack(alignment: .top, spacing: 14) {
                            ForEach(genre.albums) { album in
                                AlbumTile(album: album)
                                    .frame(width: 152)
                            }
                        }
                        .padding(.vertical, 4)
                    }
                    .scrollIndicators(.hidden)
                    .contentMargins(.horizontal, 20, for: .scrollContent)
                    .listRowInsets(EdgeInsets(top: 4, leading: 0, bottom: 12, trailing: 0))
                    .listRowSeparator(.hidden)
                } header: {
                    HStack {
                        Text("Albums")
                        Spacer()
                        if genre.albums.count > 3 {
                            NavigationLink("See All") {
                                AlbumCollection(
                                    title: "\(genre.name) · Albums",
                                    albums: genre.albums,
                                    defaultSortName: String(localized: "Library order")
                                )
                            }
                            .font(.subheadline.weight(.semibold))
                            .textCase(nil)
                        }
                    }
                }
            }

            if !items.isEmpty {
                Section("Songs") {
                    ForEach(items) { item in
                        BrowseSongRow(
                            item: item,
                            contextualDetail: BrowseMetadataFormatter.contextualDetail(for: item, sort: songSort)
                        ) {
                            music.execute(BrowseEngine.playRequest(
                                for: items,
                                startingAt: item.displayedIndex,
                                shuffled: false,
                                source: .genre(genre.name)
                            ))
                        }
                    }
                }
            }
        }
        .listStyle(.plain)
        .toolbar {
            if !genre.songs.isEmpty {
                ToolbarItem {
                    BrowseSortMenu(
                        title: String(localized: "Sort songs"),
                        selection: $songSort,
                        direction: $songDirection,
                        defaultDirection: \.defaultDirection
                    )
                }
            }
        }
    }
}
