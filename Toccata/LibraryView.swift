import SwiftUI
import ToccataCore

struct LibraryView: View {
    @State private var fallbackSection = Destination.albums
    private let externalSection: Binding<Destination>?

    private static let sections: [Destination] = GallerySection.compactLibrarySections

    init(section: Binding<Destination>? = nil) {
        self.externalSection = section
    }

    private var activeSection: Binding<Destination> {
        externalSection ?? $fallbackSection
    }

    var body: some View {
        LibrarySection(section: activeSection.wrappedValue, compact: true)
            #if os(iOS)
            .toolbarTitleDisplayMode(.inline)
            .toolbar(removing: .title)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Menu {
                        Picker("Browse by", selection: activeSection) {
                            ForEach(Self.sections) { page in
                                page.label.tag(page)
                            }
                        }
                    } label: {
                        HStack(spacing: 6) {
                            Text(activeSection.wrappedValue.localizedTitle)
                                .font(.largeTitle.bold())
                                .lineLimit(1)
                                .minimumScaleFactor(0.65)
                            Image(systemName: "chevron.down")
                                .font(.headline.weight(.bold))
                                .foregroundStyle(.secondary)
                                .accessibilityHidden(true)
                        }
                        .frame(minHeight: 44)
                        .contentShape(.rect)
                    }
                    .menuIndicator(.hidden)
                    .accessibilityHint("Browse by")
                }
                .sharedBackgroundVisibility(.hidden)
            }
            #endif
    }
}

struct LibrarySection: View {
    @Environment(MusicModel.self) private var music
    let section: Destination
    var compact = false
    @State private var filteredSections: Set<Destination> = []

    private var favoritesOnly: Binding<Bool> {
        Binding {
            filteredSections.contains(section)
        } set: { enabled in
            if enabled { filteredSections.insert(section) }
            else { filteredSections.remove(section) }
        }
    }

    private var compactFilter: Binding<Bool>? { compact ? favoritesOnly : nil }

    var body: some View {
        let filtered = favoritesOnly.wrappedValue
        FavoritesContent(enabled: filtered) { snapshot in
            content(snapshot)
        }
        .safeAreaInset(edge: .top, spacing: 0) {
            if compact && filtered {
                Button {
                    favoritesOnly.wrappedValue = false
                } label: {
                    HStack {
                        Label("Favorites Only", systemImage: "heart.fill")
                        Image(systemName: "xmark.circle.fill")
                    }
                    .font(.subheadline)
                    .frame(minHeight: 44)
                    .contentShape(.rect)
                }
                .accessibilityLabel("Show All")
            }
        }
        .toolbar {
            if !compact && [.albums, .artists, .songs, .playlists].contains(section) {
                ToolbarItem {
                    Button(filtered ? String(localized: "Show All") : String(localized: "Favorites Only"),
                           systemImage: filtered ? "heart.fill" : "heart") {
                        favoritesOnly.wrappedValue.toggle()
                    }
                    .tint(filtered ? .accentColor : nil)
                    .accessibilityValue(filtered ? String(localized: "On") : String(localized: "Off"))
                }
            }
        }
    }

    @ViewBuilder private func content(_ favorites: BrowseFavoritesSnapshot?) -> some View {
        let heading = section.localizedTitle
        switch section {
        case .artists:
            BrowseArtistsView(
                title: heading,
                compactFilter: compactFilter,
                artistsOverride: favorites?.artists,
                emptyTitle: favorites == nil ? String(localized: "No artists") : String(localized: "No favorite artists"),
                emptyDescription: favorites == nil
                    ? String(localized: "Sync your Jellyfin library to browse artists.")
                    : String(localized: "Favorite artists synced from Jellyfin will appear here.")
            )
        case .playlists:
            BrowsePlaylistsView(
                title: heading,
                compactFilter: compactFilter,
                playlistsOverride: favorites?.playlists,
                emptyTitle: favorites == nil ? String(localized: "No playlists") : String(localized: "No favorite playlists"),
                emptyDescription: favorites == nil
                    ? String(localized: "Sync your Jellyfin library to see your playlists here.")
                    : String(localized: "Favorite playlists synced from Jellyfin will appear here.")
            )
        case .genres:
            BrowseGenresView(title: heading)
        case .collections:
            BrowseCollectionsView(title: heading)
        case .songs:
            BrowseSongsView(
                title: heading,
                compactFilter: compactFilter,
                songs: favorites?.songs ?? music.library.songs,
                emptyTitle: favorites == nil ? String(localized: "No songs") : String(localized: "No favorite songs"),
                emptySymbol: "music.note",
                emptyDescription: favorites == nil
                    ? String(localized: "Sync your Jellyfin library to browse songs.")
                    : String(localized: "Tap the heart in Now Playing or swipe a song to save favorites."),
                enableTrackSearch: true, usesWindowSearch: true
            )
        case .favorites:
            BrowseFavoritesView(title: heading)
        case .downloads:
            OfflineLibraryView(title: heading, streamCache: music.streamCache)
                .toolbar {
                    ToolbarItem {
                        NavigationLink {
                            DownloadTransferView(controller: music.downloadTransfers)
                        } label: {
                            Label("Transfers", systemImage: "list.bullet.below.rectangle")
                        }
                        .badge(music.downloadTransfers.pendingCount)
                    }
                }
        case .albums:
            AlbumCollection(
                title: heading,
                compactFilter: compactFilter,
                albums: favorites?.albums ?? music.library.albums,
                defaultSortName: String(localized: "Library order"),
                emptyTitle: favorites == nil ? String(localized: "No albums") : String(localized: "No favorite albums"),
                emptySymbol: "square.stack",
                emptyDescription: favorites == nil
                    ? String(localized: "Sync your Jellyfin library to browse albums.")
                    : String(localized: "Favorite albums synced from Jellyfin will appear here."),
                sort: .title
            )
        case .home, .search:
            EmptyView()
        }
    }
}

struct AlbumBrowseOrder: Sendable {
    let indexed: BrowseIndexedList<Album>
    let songCount: Int

    init(albums: [Album], sort: BrowseAlbumSort, direction: BrowseSortDirection, metadata: BrowseMetadataSnapshot) {
        indexed = BrowseEngine.indexedAlbums(albums, by: sort, direction: direction, metadata: metadata)
        songCount = albums.reduce(0) { $0 + $1.tracks.count }
    }
}

struct AlbumCollection: View {
    @Environment(MusicModel.self) private var music
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize

    let title: String
    var compactFilter: Binding<Bool>?
    let albums: [Album]
    var defaultSortName = String(localized: "Default order")
    var emptyTitle = String(localized: "No albums")
    var emptySymbol = "square.stack"
    var emptyDescription = String(localized: "Sync your Jellyfin library to browse albums.")

    @State var sort: BrowseAlbumSort = .original
    @State private var direction: BrowseSortDirection = BrowseAlbumSort.original.defaultDirection
    @AppStorage("listAlbums") private var list = false
    @State private var containerWidth: CGFloat = 0

    private struct Key: Equatable, Sendable {
        let account: UUID
        let revision: UUID
        let albums: [Album]
        let sort: BrowseAlbumSort
        let direction: BrowseSortDirection

        @concurrent func build(metadata: BrowseMetadataSnapshot) async -> AlbumBrowseOrder {
            AlbumBrowseOrder(albums: albums, sort: sort, direction: direction, metadata: metadata)
        }
    }

    @State private var displayed: (key: Key, order: AlbumBrowseOrder)?

    var body: some View {
        let key = Key(account: music.accountGeneration, revision: music.libraryRevision, albums: albums, sort: sort, direction: direction)
        let order = displayed?.key.account == key.account ? displayed?.order : nil
        let indexed = order?.indexed ?? BrowseIndexedList(items: [])
        let orderedAlbums = indexed.items
        let songCount = order?.songCount ?? 0
        let horizontalPadding: CGFloat = containerWidth >= 700 ? 28 : 20
        let summary = albumSummary(albums: orderedAlbums, songCount: songCount)
        let wide = containerWidth >= 620 && !dynamicTypeSize.isAccessibilitySize
        let minColumnWidth = GalleryLayoutPolicy.gridMinimumColumnWidth(
            availableWidth: containerWidth,
            isAccessibilityTextSize: dynamicTypeSize.isAccessibilitySize
        )

        Group {
            if albums.isEmpty {
                ContentUnavailableView(
                    emptyTitle,
                    systemImage: emptySymbol,
                    description: Text(emptyDescription)
                )
            } else if order == nil {
                ProgressView()
            } else if list {
                BrowseList(indexed: indexed, footer: wide ? nil : summary) {
                    if songCount > 0 {
                        playHeader(albums: orderedAlbums, songCount: songCount, summary: wide ? summary : nil)
                            .listRowSeparator(.hidden, edges: .top)
                    }
                } row: { album in
                    BrowseAlbumRow(album: album)
                }
            } else {
                BrowseGrid(
                    indexed: indexed, minimumWidth: minColumnWidth, maximumWidth: 260,
                    horizontalPadding: horizontalPadding, footer: wide ? nil : summary
                ) {
                    if songCount > 0 {
                        playHeader(albums: orderedAlbums, songCount: songCount, summary: wide ? summary : nil)
                    }
                } tile: { album in
                    BrowseAlbumTile(album: album)
                }
            }
        }
        .task(id: key) {
            guard displayed?.key != key else { return }
            let value = await key.build(metadata: music.makeBrowseMetadataSnapshot())
            if !Task.isCancelled { displayed = (key, value) }
        }
        .onGeometryChange(for: CGFloat.self) { proxy in
            proxy.size.width
        } action: { newWidth in
            if abs(newWidth - containerWidth) > 1 {
                containerWidth = newWidth
            }
        }
        .navigationTitle(title)
        .toolbar {
            BrowseOptionsToolbar(hasItems: !albums.isEmpty, list: $list, favoritesOnly: compactFilter) {
                BrowseSortMenu(
                    title: String(localized: "Sort albums"),
                    selection: $sort,
                    direction: $direction,
                    optionLabel: { option in
                        option == .original ? defaultSortName : BrowseMetadataFormatter.sortLabel(option.rawValue)
                    },
                    defaultDirection: \.defaultDirection
                )
            }
        }
    }

    private func playHeader(albums: [Album], songCount: Int, summary: String?) -> some View {
        HStack(spacing: 16) {
            BrowsePlayShuffleHeader(
                songCount: songCount,
                onPlay: { playDisplayed(albums: albums, shuffled: false) },
                onShuffle: { playDisplayed(albums: albums, shuffled: true) },
                shuffleAlbums: ShuffleAlbumsButton(albums: albums)
            )
            .frame(maxWidth: summary == nil ? .infinity : 340)
            if let summary {
                Spacer(minLength: 0)
                Text(summary).font(.subheadline).foregroundStyle(.secondary)
            }
        }
    }

    private func playDisplayed(albums: [Album], shuffled: Bool) {
        let source: RecentPlaybackSource? = albums.count == 1 ? .album(albums[0].id) : nil
        music.play(albums.flatMap(\.songs), from: 0, shuffled: shuffled, source: source)
    }

    private func albumSummary(albums: [Album], songCount: Int) -> String {
        let albumPart = albums.count == 1 ? String(localized: "1 album") : String(localized: "\(albums.count) albums")
        let songPart = BrowseMetadataFormatter.songCount(songCount)
        return "\(albumPart) · \(songPart)"
    }
}

private extension BrowseSearchScope {
    var localizedTitle: String {
        switch self {
        case .all: String(localized: "All")
        case .songs: GallerySection.songs.localizedTitle
        case .albums: GallerySection.albums.localizedTitle
        case .artists: GallerySection.artists.localizedTitle
        case .genres: GallerySection.genres.localizedTitle
        case .playlists: GallerySection.playlists.localizedTitle
        case .collections: GallerySection.collections.localizedTitle
        }
    }
}

struct SearchView: View {
    @Environment(MusicModel.self) private var music
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @Binding var query: String
    private let externalScope: Binding<BrowseSearchScope>?

    @State private var localScope: BrowseSearchScope = .all
    @State private var result: BrowseSearchResult = .empty()
    @State private var completedKey: SearchKey?

    init(query: Binding<String>, scope: Binding<BrowseSearchScope>? = nil) {
        self._query = query
        self.externalScope = scope
    }

    private var scopeBinding: Binding<BrowseSearchScope> {
        externalScope ?? $localScope
    }

    @State private var prepared: (revision: Revision, index: BrowseSearchEngine.Index)?

    private struct SearchKey: Equatable {
        let query: String
        let revision: Revision
        let ready: Bool
    }

    private struct Revision: Equatable {
        let generation: UUID
        let libraryRevision: UUID
    }

    private var trimmedQuery: String {
        query.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private var currentKey: SearchKey {
        let revision = Revision(
            generation: music.accountGeneration,
            libraryRevision: music.libraryRevision
        )
        return SearchKey(query: trimmedQuery, revision: revision, ready: prepared?.revision == revision)
    }

    private var activeResult: BrowseSearchResult {
        completedKey == currentKey ? result : .empty(query: trimmedQuery)
    }

    private var populatedScopes: [BrowseSearchScope] {
        let current = activeResult
        let available = BrowseSearchScope.allCases.filter { candidate in
            switch candidate {
            case .all: return true
            default: return current.count(for: candidate) > 0
            }
        }
        return available.count > 2 ? available : []
    }

    var body: some View {
        let key = currentKey
        let term = key.query
        let current = activeResult
        let selectedScope = scopeBinding.wrappedValue
        let effectiveScope = populatedScopes.contains(selectedScope) ? selectedScope : .all
        let hasResults = !current.isEmpty
        let isAccessible = dynamicTypeSize.isAccessibilitySize

        List {
            if term.isEmpty {
                if !music.recentSearches.isEmpty {
                    Section {
                        ForEach(music.recentSearches, id: \.self) { recent in
                            Button {
                                scopeBinding.wrappedValue = .all
                                query = recent
                                music.recordSearch(recent)
                            } label: {
                                HStack(spacing: 12) {
                                    Image(systemName: "clock.arrow.circlepath")
                                        .foregroundStyle(.secondary)
                                    Text(recent)
                                        .foregroundStyle(.primary)
                                        .lineLimit(isAccessible ? 2 : 1)
                                    Spacer(minLength: 0)
                                    Image(systemName: "arrow.up.left")
                                        .font(.caption)
                                        .foregroundStyle(.tertiary)
                                }
                                .frame(minHeight: 44)
                                .contentShape(.rect)
                            }
                            .buttonStyle(.plain)
                        }
                    } header: {
                        HStack {
                            Text("Recent Searches")
                            Spacer()
                            Button("Clear") {
                                music.clearRecentSearches()
                            }
                            .font(.subheadline)
                            .textCase(nil)
                        }
                    }
                }

                if !music.recentlyPlayed.isEmpty {
                    Section("Recently played") {
                        ForEach(music.recentlyPlayed) { BrowseAlbumRow(album: $0) }
                    }
                }
            } else {
                if !populatedScopes.isEmpty {
                    BrowseScopePicker(
                        title: "Search",
                        options: populatedScopes,
                        selection: Binding(get: { effectiveScope }, set: { scopeBinding.wrappedValue = $0 })
                    ) { Text($0.localizedTitle) }
                    .padding(.vertical, 4)
                    .listRowSeparator(.hidden)
                }

                if (effectiveScope == .all || effectiveScope == .artists) && !current.artists.isEmpty {
                    Section("Artists") {
                        ForEach(current.artists) { artist in
                            BrowseArtistRow(artist: artist)
                        }
                    }
                }

                if (effectiveScope == .all || effectiveScope == .albums) && !current.albums.isEmpty {
                    Section("Albums") {
                        ForEach(current.albums) { album in
                            BrowseAlbumRow(album: album)
                        }
                    }
                }

                if (effectiveScope == .all || effectiveScope == .collections) && !current.collections.isEmpty {
                    Section("Collections") {
                        ForEach(current.collections) { item in
                            BrowseCollectionRow(item: item) {
                                music.recordSearch(term)
                            }
                        }
                    }
                }

                if (effectiveScope == .all || effectiveScope == .genres) && !current.genres.isEmpty {
                    Section("Genres") {
                        ForEach(current.genres) { genre in
                            BrowseGenreRow(genre: genre) {
                                music.recordSearch(term)
                            }
                        }
                    }
                }

                if (effectiveScope == .all || effectiveScope == .playlists) && !current.playlists.isEmpty {
                    Section("Playlists") {
                        ForEach(current.playlists) { playlist in
                            BrowsePlaylistRow(item: playlist)
                        }
                    }
                }

                if (effectiveScope == .all || effectiveScope == .songs) && !current.songs.isEmpty {
                    Section {
                        ForEach(current.songs) { item in
                            BrowseSongRow(item: item) {
                                music.recordSearch(term)
                                music.execute(BrowseEngine.playRequest(
                                    for: current.songs,
                                    startingAt: item.displayedIndex,
                                    shuffled: false
                                ))
                            }
                        }
                    } header: {
                        HStack {
                            Text("Songs")
                            Spacer()
                            Menu {
                                Button("Play", systemImage: "play.fill") {
                                    playResults(current, term: term, shuffled: false)
                                }
                                Button("Shuffle", systemImage: "shuffle") {
                                    playResults(current, term: term, shuffled: true)
                                }
                            } label: {
                                Label("Song Actions", systemImage: "ellipsis.circle")
                                    .labelStyle(.iconOnly)
                                    .font(.title3)
                                    .frame(width: 44, height: 44)
                                    .contentShape(.rect)
                            }
                            .textCase(nil)
                        }
                    }
                }

                if !hasResults && completedKey == key {
                    ContentUnavailableView.search(text: query)
                        .listRowSeparator(.hidden)
                }
            }
        }
        .listStyle(.plain)
        .navigationTitle("Search")
        #if os(iOS)
        .toolbarTitleDisplayMode(.inlineLarge)
        #endif
        .overlay {
            if term.isEmpty && music.recentSearches.isEmpty && music.recentlyPlayed.isEmpty {
                ContentUnavailableView(
                    "Search your library",
                    systemImage: "magnifyingglass",
                    description: Text("Search artists, albums, songs, genres, playlists, and collections — even offline.")
                )
            } else if !term.isEmpty && completedKey != key {
                ProgressView("Searching library…")
            }
        }
        .task(id: key.query.isEmpty ? nil : key.revision) {
            guard !key.query.isEmpty, prepared?.revision != key.revision else { return }
            prepared = nil
            guard let index = try? await BrowseSearchEngine.Index.prepare(
                library: music.library,
                metadata: music.makeBrowseMetadataSnapshot(),
                collections: music.albumCollections
            ), !Task.isCancelled, key.revision == currentKey.revision else { return }
            prepared = (key.revision, index)
        }
        .task(id: key) {
            guard !Task.isCancelled, key == currentKey else { return }
            guard !key.query.isEmpty else {
                if prepared?.revision != key.revision { prepared = nil }
                result = .empty()
                completedKey = nil
                scopeBinding.wrappedValue = .all
                return
            }

            guard key.ready, let index = prepared?.index else { return }
            if music.library.songs.count > 400 {
                do { try await Task.sleep(for: .milliseconds(90)) } catch { return }
            }
            guard !Task.isCancelled, key == currentKey else { return }
            let indexedTracks = music.jellyfinSession != nil ? await music.searchJellyfin(key.query) : []
            guard !Task.isCancelled, key == currentKey else { return }
            guard let localResult = try? await BrowseSearchEngine.search(
                key.query, in: index, indexedTrackIDs: indexedTracks.map(\.id)
            ), !Task.isCancelled, key == currentKey else { return }

            result = localResult
            completedKey = key
        }
    }

    private func playResults(_ result: BrowseSearchResult, term: String, shuffled: Bool) {
        music.recordSearch(term)
        music.execute(BrowseEngine.playRequest(for: result.songs, startingAt: 0, shuffled: shuffled))
    }
}
