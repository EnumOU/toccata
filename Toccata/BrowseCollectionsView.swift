import SwiftUI
import ToccataCore

/// Sortable album collections browser backed by `music.albumCollections` and live Jellyfin collection edits.
struct BrowseCollectionsView: View {
    @Environment(MusicModel.self) private var music

    let title: String

    @State private var sort: BrowseCollectionSort = .name
    @State private var direction: BrowseSortDirection = BrowseCollectionSort.name.defaultDirection
    @State private var showCreateCollection = false
    @State private var editingTarget: LibraryAlbumCollection?
    @State private var addAlbumsTarget: LibraryAlbumCollection?

    private struct ListKey: Equatable, Sendable {
        let account: UUID
        let revision: UUID
        let edits: CollectionBrowseInput
        let sort: BrowseCollectionSort
        let direction: BrowseSortDirection

        @concurrent func build(collections: [LibraryAlbumCollection], albums: [Album],
                               metadata: BrowseMetadataSnapshot) async -> BrowseIndexedList<BrowseCollectionItem> {
            let merged = edits.mergedCollections(syncedCollections: collections, libraryAlbums: albums)
            let items = BrowseEngine.collections(merged, metadata: metadata, sort: sort, direction: direction)
            return BrowseIndexedList(items: items, direction: direction, indexedBy: sort == .name ? \.collection.title : nil)
        }
    }

    @State private var displayed: (key: ListKey, list: BrowseIndexedList<BrowseCollectionItem>)?

    var body: some View {
        let key = ListKey(account: music.accountGeneration, revision: music.libraryRevision, edits: music.libraryEditing.collectionBrowseInput,
                          sort: sort, direction: direction)
        let indexed = displayed?.key.account == key.account ? displayed?.list ?? .init(items: []) : .init(items: [])
        let currentItems = indexed.items
        BrowseList(indexed: indexed, header: {}) { item in
            BrowseCollectionRow(
                item: item,
                showPlayCount: sort == .playCount,
                onEdit: music.libraryEditing.isConnected ? { editingTarget = item.collection } : nil,
                onAddAlbums: music.libraryEditing.isConnected ? { addAlbumsTarget = item.collection } : nil
            )
        }
        .navigationTitle(title)
        .overlay {
            if currentItems.isEmpty && displayed?.key != key {
                ProgressView()
            } else if currentItems.isEmpty {
                ContentUnavailableView {
                    Label("No album collections", systemImage: "rectangle.stack")
                } description: {
                    Text("Album collections synced from Jellyfin will appear here.")
                } actions: {
                    if music.libraryEditing.isConnected {
                        Button("New Collection", systemImage: "plus") {
                            showCreateCollection = true
                        }
                        .buttonStyle(.borderedProminent)
                    }
                }
            }
        }
        .toolbar {
            if music.libraryEditing.isConnected {
                ToolbarItem {
                    Button("New Collection", systemImage: "plus") {
                        showCreateCollection = true
                    }
                    .help("Create a new Jellyfin album collection")
                }
            }
            if !currentItems.isEmpty {
                ToolbarItem {
                    BrowseSortMenu(
                        title: String(localized: "Sort collections"),
                        selection: $sort,
                        direction: $direction,
                        defaultDirection: \.defaultDirection
                    )
                }
            }
        }
        .sheet(isPresented: $showCreateCollection) {
            CollectionEditorSheet(mode: .create(initialAlbums: []))
                .environment(music)
        }
        .sheet(item: $editingTarget) { collection in
            CollectionEditorSheet(mode: .edit(collectionID: collection.id, fallbackTitle: collection.title))
                .environment(music)
        }
        .sheet(item: $addAlbumsTarget) { collection in
            CollectionAlbumPickerSheet(collectionID: collection.id, collectionTitle: collection.title)
                .environment(music)
        }
        .task(id: key) {
            guard displayed?.key != key else { return }
            let list = await key.build(collections: music.albumCollections, albums: music.library.albums,
                                       metadata: music.makeBrowseMetadataSnapshot())
            if !Task.isCancelled { displayed = (key, list) }
        }
        .task(id: music.accountGeneration) {
            guard music.libraryEditing.isConnected else { return }
            await music.libraryEditing.refreshServerCollections()
        }
    }
}

struct BrowseCollectionRow: View {
    @Environment(MusicModel.self) private var music
    let item: BrowseCollectionItem
    var showPlayCount: Bool = false
    var onSelect: (() -> Void)? = nil
    var onEdit: (() -> Void)? = nil
    var onAddAlbums: (() -> Void)? = nil

    @State private var confirmDelete = false

    private var subtitle: String {
        var parts = [
            BrowseMetadataFormatter.albumCount(item.collection.albums.count),
            BrowseMetadataFormatter.songCount(item.songs.count)
        ]
        if showPlayCount && item.playCount > 0 {
            parts.append(BrowseMetadataFormatter.playCount(item.playCount))
        }
        return parts.joined(separator: " · ")
    }

    var body: some View {
        NavigationLink {
            BrowseCollectionDetailView(collection: item.collection)
                .onAppear { onSelect?() }
        } label: {
            HStack(spacing: 12) {
                LibraryItemCoverView(
                    itemID: item.collection.id,
                    fallbackKind: .collection,
                    fallbackAlbums: item.collection.albums,
                    radius: 8,
                    pixelSize: 160
                )
                .frame(width: 56, height: 56)

                VStack(alignment: .leading, spacing: 3) {
                    Text(item.collection.title)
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
            if !item.songs.isEmpty {
                Button("Play Collection", systemImage: "play.fill") {
                    music.play(item.songs, from: 0, shuffled: false)
                }
                Button("Shuffle Collection", systemImage: "shuffle") {
                    music.play(item.songs, from: 0, shuffled: true)
                }
                ShuffleAlbumsButton(albums: item.collection.albums)
                Divider()
                QueueActions(songs: item.songs)
                SaveMusicAction(songs: item.songs, label: String(localized: "Collection"))
            }
            if music.libraryEditing.isConnected {
                if !item.songs.isEmpty {
                    Divider()
                }
                Button("Add Albums…", systemImage: "plus.rectangle.on.rectangle") {
                    if let onAddAlbums {
                        onAddAlbums()
                    } else {
                        music.libraryEditing.presentAddAlbumsToCollection(
                            collectionID: item.collection.id,
                            collectionTitle: item.collection.title
                        )
                    }
                }
                Button("Edit Collection & Cover…", systemImage: "pencil") {
                    if let onEdit {
                        onEdit()
                    } else {
                        music.libraryEditing.presentEditCollection(
                            collectionID: item.collection.id,
                            fallbackTitle: item.collection.title
                        )
                    }
                }
                Button("Delete Collection…", systemImage: "trash", role: .destructive) {
                    confirmDelete = true
                }
            }
        }
        .confirmationDialog(
            "Delete \"\(item.collection.title)\"?",
            isPresented: $confirmDelete,
            titleVisibility: .visible
        ) {
            Button("Delete Collection", role: .destructive) {
                Task {
                    await music.libraryEditing.deleteCollection(
                        collectionID: item.collection.id,
                        title: item.collection.title
                    )
                }
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("Albums in your Jellyfin library will not be deleted.")
        }
    }
}

/// Album collection detail view preserving sorted playback alongside custom cover display,
/// metadata editing, and safe album membership management (never deleting library albums).
struct BrowseCollectionDetailView: View {
    @Environment(MusicModel.self) private var music
    @Environment(\.dismiss) private var dismiss

    let collection: LibraryAlbumCollection

    @State private var sort: BrowseAlbumSort = .original
    @State private var direction: BrowseSortDirection = BrowseAlbumSort.original.defaultDirection
    @AppStorage("listAlbums") private var list = false
    @State private var showEditSheet = false
    @State private var showAddAlbumsSheet = false
    @State private var confirmDelete = false

    private struct DetailKey: Equatable, Sendable {
        let account: UUID
        let revision: UUID
        let edits: CollectionBrowseInput
        let fallback: LibraryAlbumCollection
        let sort: BrowseAlbumSort
        let direction: BrowseSortDirection

        @concurrent func build(collections: [LibraryAlbumCollection], albums: [Album],
                               metadata: BrowseMetadataSnapshot) async -> (LibraryAlbumCollection, AlbumBrowseOrder) {
            let merged = edits.mergedCollections(syncedCollections: collections, libraryAlbums: albums)
            let active = merged.first { LibraryEditingIDResolver.idsMatch($0.id, fallback.id) } ?? fallback
            return (active, AlbumBrowseOrder(albums: active.albums, sort: sort, direction: direction, metadata: metadata))
        }
    }

    @State private var prepared: (key: DetailKey, collection: LibraryAlbumCollection, order: AlbumBrowseOrder)?

    private var overview: String? {
        let raw = music.libraryEditing.collectionSnapshots[collection.id]?.metadata.overview
        let trimmed = raw?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return trimmed.isEmpty ? nil : trimmed
    }

    private var loadTaskID: String {
        "\(collection.id)|\(music.accountGeneration.uuidString)|\(music.libraryRevision.uuidString)"
    }

    var body: some View {
        let key = DetailKey(account: music.accountGeneration, revision: music.libraryRevision, edits: music.libraryEditing.collectionBrowseInput,
                            fallback: collection, sort: sort, direction: direction)
        let value = prepared?.key.account == key.account && prepared?.key.fallback.id == collection.id ? prepared : nil
        let activeCollection = value?.collection ?? collection
        let indexed = value?.order.indexed ?? BrowseIndexedList(items: [])
        let orderedAlbums = indexed.items
        let songCount = value?.order.songCount ?? 0

        Group {
            if value == nil {
                ProgressView()
            } else if orderedAlbums.isEmpty {
                ContentUnavailableView {
                    Label("Empty collection", systemImage: "rectangle.stack")
                } description: {
                    Text("This album collection does not have any synced albums yet.")
                } actions: {
                    if music.libraryEditing.isConnected {
                        Button("Add Albums", systemImage: "plus") {
                            showAddAlbumsSheet = true
                        }
                        .buttonStyle(.borderedProminent)
                    }
                }
            } else if list {
                BrowseList(indexed: indexed) {
                    collectionHeader(collection: activeCollection, orderedAlbums: orderedAlbums, songCount: songCount)
                        .listRowSeparator(.hidden, edges: .top)
                } row: { album in
                    collectionAlbumRow(album: album, collection: activeCollection)
                        .swipeActions(edge: .trailing, allowsFullSwipe: false) {
                            if music.libraryEditing.isConnected {
                                Button("Remove", systemImage: "minus.circle", role: .destructive) {
                                    Task {
                                        await music.libraryEditing.removeAlbum(
                                            album,
                                            fromCollectionID: activeCollection.id,
                                            collectionTitle: activeCollection.title
                                        )
                                    }
                                }
                            }
                        }
                        .contextMenu {
                            collectionAlbumMenu(album: album, collection: activeCollection)
                        }
                }
            } else {
                BrowseGrid(indexed: indexed) {
                    collectionHeader(collection: activeCollection, orderedAlbums: orderedAlbums, songCount: songCount)
                } tile: { album in
                    collectionAlbumTile(album: album, collection: activeCollection)
                        .contextMenu {
                            collectionAlbumMenu(album: album, collection: activeCollection)
                        }
                }
            }
        }
        .navigationTitle(activeCollection.title)
        #if os(iOS)
        .navigationBarTitleDisplayMode(.inline)
        #endif
        .toolbar {
            if !orderedAlbums.isEmpty {
                ToolbarItem {
                    BrowseSortMenu(
                        title: String(localized: "Sort albums"),
                        selection: $sort,
                        direction: $direction,
                        optionLabel: { option in
                            option == .original ? String(localized: "Collection order") : option.rawValue
                        },
                        defaultDirection: \.defaultDirection
                    )
                }
                ToolbarItem {
                    Button(list ? "Grid View" : "List View", systemImage: list ? "square.grid.2x2" : "list.bullet") {
                        list.toggle()
                    }
                }
            }
            if music.libraryEditing.isConnected {
                ToolbarItem {
                    Menu("Collection Actions", systemImage: "ellipsis.circle") {
                        Button("Add Albums…", systemImage: "plus.rectangle.on.rectangle") {
                            showAddAlbumsSheet = true
                        }
                        Button("Edit Collection & Cover…", systemImage: "pencil") {
                            showEditSheet = true
                        }
                        Divider()
                        Button("Delete Collection…", systemImage: "trash", role: .destructive) {
                            confirmDelete = true
                        }
                    }
                }
            }
        }
        .sheet(isPresented: $showEditSheet) {
            CollectionEditorSheet(
                mode: .edit(collectionID: activeCollection.id, fallbackTitle: activeCollection.title),
                onDeleted: { dismiss() }
            )
            .environment(music)
        }
        .sheet(isPresented: $showAddAlbumsSheet) {
            CollectionAlbumPickerSheet(
                collectionID: activeCollection.id,
                collectionTitle: activeCollection.title
            )
            .environment(music)
        }
        .confirmationDialog(
            "Delete \"\(activeCollection.title)\"?",
            isPresented: $confirmDelete,
            titleVisibility: .visible
        ) {
            Button("Delete Collection", role: .destructive) {
                Task {
                    let deleted = await music.libraryEditing.deleteCollection(
                        collectionID: activeCollection.id,
                        title: activeCollection.title
                    )
                    if deleted != nil {
                        dismiss()
                    }
                }
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("Albums in your Jellyfin library will not be deleted.")
        }
        .task(id: key) {
            guard prepared?.key != key else { return }
            let (active, order) = await key.build(collections: music.albumCollections, albums: music.library.albums,
                                                  metadata: music.makeBrowseMetadataSnapshot())
            if !Task.isCancelled { prepared = (key, active, order) }
        }
        .task(id: loadTaskID) {
            guard music.libraryEditing.isConnected else { return }
            _ = await music.libraryEditing.loadCollectionSnapshot(collectionID: collection.id)
        }
    }

    @ViewBuilder
    private func collectionHeader(
        collection: LibraryAlbumCollection,
        orderedAlbums: [Album],
        songCount: Int
    ) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 14) {
                LibraryItemCoverView(
                    itemID: collection.id,
                    fallbackKind: .collection,
                    fallbackAlbums: orderedAlbums,
                    radius: 10,
                    pixelSize: 280
                )
                .frame(width: 76, height: 76)

                VStack(alignment: .leading, spacing: 4) {
                    Text(collection.title)
                        .font(.title3.weight(.semibold))
                        .lineLimit(2)
                    Text(albumSummary(albums: orderedAlbums, songCount: songCount))
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                    if let overview {
                        Text(overview)
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                            .lineLimit(2)
                    }
                }
                Spacer(minLength: 0)
            }

            if songCount > 0 {
                BrowsePlayShuffleHeader(
                    songCount: songCount,
                    secondarySummary: nil,
                    onPlay: { playDisplayed(albums: orderedAlbums, songs: orderedAlbums.flatMap(\.songs), shuffled: false) },
                    onShuffle: { playDisplayed(albums: orderedAlbums, songs: orderedAlbums.flatMap(\.songs), shuffled: true) },
                    shuffleAlbums: ShuffleAlbumsButton(albums: orderedAlbums)
                )
            }
        }
        .padding(.vertical, 6)
    }

    @ViewBuilder
    private func collectionAlbumRow(album: Album, collection: LibraryAlbumCollection) -> some View {
        let isCurrent = NowPlayingMatcher.isCurrentAlbum(album, queueCurrent: music.queue.current)
        let year = album.year.trimmingCharacters(in: .whitespacesAndNewlines)
        let subtitle = year.isEmpty ? album.artist : "\(album.artist) · \(year)"
        NavigationLink {
            AlbumView(album: album)
        } label: {
            HStack(spacing: 12) {
                Cover(album: album, radius: 7, pixelSize: 160)
                    .frame(width: 56, height: 56)
                    .overlay {
                        if isCurrent {
                            RoundedRectangle(cornerRadius: 7)
                                .fill(.black.opacity(0.4))
                            PlayingIndicator(isPlaying: music.queue.isPlaying, size: 15)
                                .foregroundStyle(.white)
                        }
                    }
                VStack(alignment: .leading, spacing: 3) {
                    Text(album.title)
                        .fontWeight(isCurrent ? .semibold : .regular)
                        .foregroundStyle(isCurrent ? Color.accentColor : .primary)
                    Text(subtitle)
                        .foregroundStyle(.secondary)
                        .font(.subheadline)
                }
                .lineLimit(1)
            }
            .padding(.vertical, 3)
        }
        .accessibilityValue(isCurrent ? (music.queue.isPlaying ? "Now playing" : "Current album, paused") : "")
    }

    @ViewBuilder
    private func collectionAlbumTile(album: Album, collection: LibraryAlbumCollection) -> some View {
        let isCurrent = NowPlayingMatcher.isCurrentAlbum(album, queueCurrent: music.queue.current)
        NavigationLink {
            AlbumView(album: album)
        } label: {
            VStack(alignment: .leading, spacing: 0) {
                Cover(album: album, pixelSize: 360)
                    .overlay(alignment: .bottomTrailing) {
                        if isCurrent {
                            PlayingIndicator(isPlaying: music.queue.isPlaying, size: 12)
                                .foregroundStyle(.white)
                                .padding(6)
                                .background(Color.accentColor, in: .circle)
                                .shadow(color: .black.opacity(0.22), radius: 4, y: 2)
                                .padding(8)
                        }
                    }
                    .padding(.bottom, 8)
                Text(album.title)
                    .font(.subheadline.weight(.medium))
                    .foregroundStyle(isCurrent ? Color.accentColor : .primary)
                Text(album.artist)
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
            }
            .lineLimit(1)
            .minimumScaleFactor(0.86)
            .contentShape(.rect)
        }
        .buttonStyle(.plain)
        .accessibilityValue(isCurrent ? (music.queue.isPlaying ? "Now playing" : "Current album, paused") : "")
    }

    @ViewBuilder
    private func collectionAlbumMenu(album: Album, collection: LibraryAlbumCollection) -> some View {
        Button("Play Album", systemImage: "play.fill") {
            music.play(album.songs, from: 0, shuffled: false, source: .album(album.id))
        }
        Button("Shuffle Album", systemImage: "shuffle") {
            music.play(album.songs, from: 0, shuffled: true, source: .album(album.id))
        }
        Divider()
        QueueActions(songs: album.songs)
        AlbumLibraryActions(album: album)
        DownloadButton(album: album)
        Divider()
        DownloadButton(album: album)
        if music.libraryEditing.isConnected {
            Divider()
            Button("Remove from Collection", systemImage: "minus.circle", role: .destructive) {
                Task {
                    await music.libraryEditing.removeAlbum(
                        album,
                        fromCollectionID: collection.id,
                        collectionTitle: collection.title
                    )
                }
            }
        }
    }

    private func playDisplayed(albums: [Album], songs: [Song], shuffled: Bool) {
        let source: RecentPlaybackSource? = albums.count == 1 ? .album(albums[0].id) : nil
        music.play(songs, from: 0, shuffled: shuffled, source: source)
    }

    private func albumSummary(albums: [Album], songCount: Int) -> String {
        let albumPart = BrowseMetadataFormatter.albumCount(albums.count)
        let songPart = BrowseMetadataFormatter.songCount(songCount)
        return "\(albumPart) · \(songPart)"
    }
}
