import SwiftUI
import ToccataCore

/// Sortable playlists browser with adaptive Grid/List iPad & Mac layouts,
/// Jellyfin playlist creation, custom cover display, and editing controls.
struct BrowsePlaylistsView: View {
    @Environment(MusicModel.self) private var music
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize

    let title: String
    var compactFilter: Binding<Bool>?
    var playlistsOverride: [BrowsePlaylistItem]? = nil
    var emptyTitle = String(localized: "No playlists")
    var emptySymbol: String = "music.note.list"
    var emptyDescription = String(localized: "Sync your Jellyfin library to see your playlists here.")

    @State private var sort: BrowsePlaylistSort = .name
    @State private var direction: BrowseSortDirection = BrowsePlaylistSort.name.defaultDirection
    @AppStorage("listPlaylists") private var showList = false
    @State private var showCreatePlaylist = false
    @State private var editingTarget: Playlist?
    @State private var containerWidth: CGFloat = 0

    private struct ListKey: Equatable, Sendable {
        let account: UUID
        let revision: UUID
        let edits: PlaylistBrowseInput?
        let override: [BrowsePlaylistItem]?
        let sort: BrowsePlaylistSort
        let direction: BrowseSortDirection

        @concurrent func build(library: Library, songsByID: [String: Song], filter: LibraryVisibilityFilter,
                               metadata: BrowseMetadataSnapshot) async -> BrowseIndexedList<BrowsePlaylistItem> {
            let items: [BrowsePlaylistItem]
            if let edits {
                let merged = edits.mergedPlaylists(syncedPlaylists: library.playlists, songsByItemID: songsByID)
                items = BrowseEngine.playlists(filter.filterPlaylists(merged), metadata: metadata, sort: sort, direction: direction)
            } else {
                items = BrowseEngine.sortPlaylists(override ?? [], by: sort, direction: direction)
            }
            return BrowseIndexedList(items: items, direction: direction, indexedBy: sort == .name ? \.sortName : nil)
        }
    }

    @State private var displayed: (key: ListKey, list: BrowseIndexedList<BrowsePlaylistItem>)?

    private var canCreatePlaylist: Bool {
        playlistsOverride == nil && music.libraryEditing.isConnected
    }

    var body: some View {
        let key = ListKey(account: music.accountGeneration, revision: music.libraryRevision,
                          edits: playlistsOverride == nil ? music.libraryEditing.playlistBrowseInput : nil,
                          override: playlistsOverride, sort: sort, direction: direction)
        let indexed = displayed?.key.account == key.account ? displayed?.list ?? .init(items: []) : .init(items: [])
        let currentItems = indexed.items
        let horizontalPadding: CGFloat = containerWidth >= 700 ? 28 : 20
        let minColumnWidth = GalleryLayoutPolicy.gridMinimumColumnWidth(
            availableWidth: containerWidth,
            isAccessibilityTextSize: dynamicTypeSize.isAccessibilitySize
        )

        Group {
            if currentItems.isEmpty && displayed?.key != key {
                ProgressView()
            } else if currentItems.isEmpty {
                ContentUnavailableView {
                    Label(emptyTitle, systemImage: emptySymbol)
                } description: {
                    Text(emptyDescription)
                } actions: {
                    if canCreatePlaylist {
                        Button("New Playlist", systemImage: "plus") {
                            showCreatePlaylist = true
                        }
                        .buttonStyle(.borderedProminent)
                    }
                }
            } else if showList {
                BrowseList(indexed: indexed, header: {}) { item in
                    BrowsePlaylistRow(
                        item: item,
                        showPlayCount: sort == .playCount,
                        onEdit: music.libraryEditing.isConnected ? { editingTarget = item.playlist } : nil
                    )
                }
            } else {
                BrowseGrid(
                    indexed: indexed, minimumWidth: minColumnWidth, maximumWidth: 260,
                    horizontalPadding: horizontalPadding, header: {}
                ) { item in
                    BrowsePlaylistTile(
                        item: item,
                        showPlayCount: sort == .playCount,
                        onEdit: music.libraryEditing.isConnected ? { editingTarget = item.playlist } : nil
                    )
                }
            }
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
            if canCreatePlaylist {
                ToolbarItem {
                    Button("New Playlist", systemImage: "plus") {
                        showCreatePlaylist = true
                    }
                    .help("Create a new Jellyfin playlist")
                }
            }
            BrowseOptionsToolbar(hasItems: !currentItems.isEmpty, list: $showList, favoritesOnly: compactFilter) {
                BrowseSortMenu(
                    title: String(localized: "Sort playlists"),
                    selection: $sort,
                    direction: $direction,
                    defaultDirection: \.defaultDirection
                )
            }
        }
        .sheet(isPresented: $showCreatePlaylist) {
            PlaylistEditorSheet(mode: .create(initialSongs: []))
                .environment(music)
        }
        .sheet(item: $editingTarget) { playlist in
            PlaylistEditorSheet(mode: .edit(playlistID: playlist.id, fallbackTitle: playlist.title))
                .environment(music)
        }
        .task(id: key) {
            guard displayed?.key != key else { return }
            let list = await key.build(library: music.library, songsByID: music.catalog?.songsByItemID ?? [:],
                                       filter: music.libraryPreferences.visibilityFilter, metadata: music.makeBrowseMetadataSnapshot())
            if !Task.isCancelled { displayed = (key, list) }
        }
        .task(id: music.accountGeneration) {
            guard playlistsOverride == nil, music.libraryEditing.isConnected else { return }
            await music.libraryEditing.refreshServerPlaylists()
        }
    }
}

struct BrowsePlaylistTile: View {
    @Environment(MusicModel.self) private var music
    @Environment(GalleryWindowSession.self) private var windowSession: GalleryWindowSession?
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize

    let item: BrowsePlaylistItem
    var showPlayCount: Bool = false
    var onEdit: (() -> Void)? = nil

    @State private var confirmDelete = false

    private var isPublic: Bool {
        music.libraryEditing.isPublicPlaylist(item.playlist.id) == true
    }

    private var isCurrent: Bool {
        music.queue.current.map { item.songIDs.contains($0.id) } ?? false
    }

    private var fallbackImageTag: String? {
        music.makeBrowseMetadataSnapshot().syncedPlaylist(for: item.playlist)?.primaryImageTag
    }

    private var subtitle: String {
        var parts = [
            BrowseMetadataFormatter.songCount(item.playlist.songs.count)
        ]
        let duration = BrowseMetadataFormatter.durationSummary(item.totalDuration)
        if !duration.isEmpty { parts.append(duration) }
        if showPlayCount && item.playCount > 0 {
            parts.append(BrowseMetadataFormatter.playCount(item.playCount))
        }
        return parts.joined(separator: " · ")
    }

    var body: some View {
        Group {
            if windowSession != nil {
                NavigationLink(value: GalleryNavigationRoute.playlist(id: item.playlist.id)) {
                    tileLabel
                }
            } else {
                NavigationLink {
                    BrowsePlaylistDetailView(playlist: item.playlist)
                } label: {
                    tileLabel
                }
            }
        }
        .buttonStyle(.plain)
        .contextMenu {
            PlaylistItemContextMenu(
                item: item,
                onOpen: windowSession.map { session in
                    { session.openPlaylist(item.playlist) }
                },
                onEdit: onEdit,
                onRequestDelete: { confirmDelete = true }
            )
        }
        .confirmationDialog(
            "Delete \"\(item.playlist.title)\"?",
            isPresented: $confirmDelete,
            titleVisibility: .visible
        ) {
            Button("Delete Playlist", role: .destructive) {
                Task {
                    await music.libraryEditing.deletePlaylist(
                        playlistID: item.playlist.id,
                        title: item.playlist.title
                    )
                }
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("Songs in your Jellyfin library will not be deleted.")
        }
    }

    private var tileLabel: some View {
        let lineLimit = dynamicTypeSize.isAccessibilitySize ? 2 : 1
        return VStack(alignment: .leading, spacing: 0) {
            LibraryItemCoverView(
                itemID: item.playlist.id,
                fallbackKind: .playlist,
                fallbackAlbums: item.playlist.songs.first.map { [$0.album] } ?? [],
                fallbackImageTag: fallbackImageTag,
                radius: 12,
                pixelSize: 360
            )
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
            .overlay(alignment: .topTrailing) {
                if music.browseMetadata.syncedPlaylist(for: item.playlist)?.isFavorite == true {
                    Image(systemName: "heart.fill")
                        .font(.caption.weight(.bold))
                        .foregroundStyle(.white)
                        .padding(6)
                        .background(Color.accentColor.opacity(0.92), in: .circle)
                        .padding(8)
                }
            }
            .padding(.bottom, 8)

            HStack(spacing: 5) {
                Text(item.playlist.title)
                    .font(.subheadline.weight(.medium))
                    .foregroundStyle(isCurrent ? Color.accentColor : .primary)
                    .lineLimit(lineLimit)
                if isPublic {
                    Image(systemName: "globe")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                        .accessibilityLabel("Public playlist")
                }
            }
            Text(subtitle)
                .font(.subheadline)
                .foregroundStyle(.secondary)
                .lineLimit(lineLimit)
        }
        .multilineTextAlignment(.leading)
        .minimumScaleFactor(dynamicTypeSize.isAccessibilitySize ? 1 : 0.86)
        .contentShape(.rect)
    }
}

struct BrowsePlaylistRow: View {
    @Environment(MusicModel.self) private var music
    @Environment(GalleryWindowSession.self) private var windowSession: GalleryWindowSession?
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @ScaledMetric(relativeTo: .body) private var coverSize = 56.0

    let item: BrowsePlaylistItem
    var showPlayCount: Bool = false
    var onEdit: (() -> Void)? = nil

    @State private var confirmDelete = false

    private var isPublic: Bool {
        music.libraryEditing.isPublicPlaylist(item.playlist.id) == true
    }

    private var fallbackImageTag: String? {
        music.makeBrowseMetadataSnapshot().syncedPlaylist(for: item.playlist)?.primaryImageTag
    }

    private var subtitle: String {
        var parts = [
            BrowseMetadataFormatter.songCount(item.playlist.songs.count)
        ]
        let duration = BrowseMetadataFormatter.durationSummary(item.totalDuration)
        if !duration.isEmpty { parts.append(duration) }
        if showPlayCount && item.playCount > 0 {
            parts.append(BrowseMetadataFormatter.playCount(item.playCount))
        }
        return parts.joined(separator: " · ")
    }

    var body: some View {
        Group {
            if windowSession != nil {
                NavigationLink(value: GalleryNavigationRoute.playlist(id: item.playlist.id)) {
                    rowLabel
                }
            } else {
                NavigationLink {
                    BrowsePlaylistDetailView(playlist: item.playlist)
                } label: {
                    rowLabel
                }
            }
        }
        .contextMenu {
            PlaylistItemContextMenu(
                item: item,
                onOpen: windowSession.map { session in
                    { session.openPlaylist(item.playlist) }
                },
                onEdit: onEdit,
                onRequestDelete: { confirmDelete = true }
            )
        }
        .confirmationDialog(
            "Delete \"\(item.playlist.title)\"?",
            isPresented: $confirmDelete,
            titleVisibility: .visible
        ) {
            Button("Delete Playlist", role: .destructive) {
                Task {
                    await music.libraryEditing.deletePlaylist(
                        playlistID: item.playlist.id,
                        title: item.playlist.title
                    )
                }
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("Songs in your Jellyfin library will not be deleted.")
        }
    }

    private var rowLabel: some View {
        let edge = min(74, max(52, coverSize))
        let isAccessible = dynamicTypeSize.isAccessibilitySize

        return HStack(alignment: isAccessible ? .top : .center, spacing: 12) {
            LibraryItemCoverView(
                itemID: item.playlist.id,
                fallbackKind: .playlist,
                fallbackAlbums: item.playlist.songs.first.map { [$0.album] } ?? [],
                fallbackImageTag: fallbackImageTag,
                radius: 8,
                pixelSize: 160
            )
            .frame(width: edge, height: edge)

            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 6) {
                    Text(item.playlist.title)
                        .font(.body.weight(.medium))
                        .lineLimit(isAccessible ? nil : 1)
                    if isPublic {
                        Image(systemName: "globe")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .accessibilityLabel("Public playlist")
                    }
                }
                Text(subtitle)
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                    .lineLimit(isAccessible ? nil : 1)
            }
            Spacer(minLength: 0)
            if music.browseMetadata.syncedPlaylist(for: item.playlist)?.isFavorite == true {
                Image(systemName: "heart.fill")
                    .font(.caption)
                    .foregroundStyle(Color.accentColor)
            }
        }
        .padding(.vertical, 3)
    }
}

private struct PlaylistItemContextMenu: View {
    @Environment(MusicModel.self) private var music
    let item: BrowsePlaylistItem
    var onOpen: (() -> Void)?
    var onEdit: (() -> Void)?
    let onRequestDelete: () -> Void

    var body: some View {
        if let onOpen {
            Button("Open Playlist", systemImage: "music.note.list", action: onOpen)
            Divider()
        }
        if !item.playlist.songs.isEmpty {
            Button("Play Playlist", systemImage: "play.fill") {
                music.play(item.playlist.songs, from: 0, shuffled: false, source: .playlist(item.playlist.id))
            }
            Button("Shuffle Playlist", systemImage: "shuffle") {
                music.play(item.playlist.songs, from: 0, shuffled: true, source: .playlist(item.playlist.id))
            }
            Divider()
            QueueActions(songs: item.playlist.songs)
        }
        PlaylistLibraryActions(playlist: item.playlist)
        if music.libraryEditing.isConnected {
            if !item.playlist.songs.isEmpty {
                Divider()
            }
            Button("Edit Playlist & Cover…", systemImage: "pencil") {
                if let onEdit {
                    onEdit()
                } else {
                    music.libraryEditing.presentEditPlaylist(
                        playlistID: item.playlist.id,
                        fallbackTitle: item.playlist.title
                    )
                }
            }
            Button("Delete Playlist…", systemImage: "trash", role: .destructive, action: onRequestDelete)
        }
    }
}

/// Adaptive iPad/Mac/iPhone playlist detail view supporting Playlist Order plus per-track sorts while
/// preserving exact displayed order and duplicate occurrences for playback, removal, and drag reordering.
struct BrowsePlaylistDetailView: View {
    @Environment(MusicModel.self) private var music
    @Environment(\.dismiss) private var dismiss
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    let playlist: Playlist

    @State private var sort: BrowsePlaylistTrackSort = .playlistOrder
    @State private var direction: BrowseSortDirection = BrowsePlaylistTrackSort.playlistOrder.defaultDirection
    @State private var optimisticEntries: [ServerPlaylistEntry]?
    @State private var showEditSheet = false
    @State private var confirmDeletePlaylist = false
    @State private var isReordering = false
    @State private var containerWidth: CGFloat = 0
    @State private var artworkPalette: AlbumArtworkColorPalette?
    @State private var inspectedSong: Song?
    #if os(iOS)
    @State private var editMode: EditMode = .inactive
    #endif

    private typealias ResolvedEntryRow = BrowsePlaylistPresentation.Row

    private struct DetailKey: Equatable, Sendable {
        let account: UUID
        let revision: UUID
        let playlist: Playlist
        let snapshot: ServerPlaylistSnapshot?
        let optimistic: [ServerPlaylistEntry]?
        let sort: BrowsePlaylistTrackSort
        let direction: BrowseSortDirection

        @concurrent func build(library: Library, songsByID: [String: Song], eligible: Set<Song.ID>,
                               metadata: BrowseMetadataSnapshot) async -> BrowsePlaylistPresentation {
            let base = library.playlists.first { $0.id == playlist.id } ?? playlist
            return BrowsePlaylistPresentation(
                base: base, snapshot: snapshot, optimisticEntries: optimistic, songsByItemID: songsByID,
                eligibleSongIDs: eligible, metadata: metadata, sort: sort, direction: direction
            )
        }
    }

    @State private var prepared: (key: DetailKey, value: BrowsePlaylistPresentation)?

    private var authoritativeSnapshot: ServerPlaylistSnapshot? {
        music.libraryEditing.playlistSnapshots[playlist.id]
    }

    private var detailKey: DetailKey {
        DetailKey(account: music.accountGeneration, revision: music.libraryRevision, playlist: playlist, snapshot: authoritativeSnapshot,
                  optimistic: optimisticEntries, sort: sort, direction: direction)
    }

    private var presentation: BrowsePlaylistPresentation? {
        guard prepared?.key.playlist.id == playlist.id, prepared?.key.account == music.accountGeneration else { return nil }
        return prepared?.value
    }

    private var currentPlaylist: Playlist { presentation?.playlist ?? playlist }

    private var canEditOccurrences: Bool {
        music.libraryEditing.isConnected && optimisticEntries == nil && !music.libraryEditing.isBusy
            && prepared?.key == detailKey && prepared?.value.canEdit == true
    }

    private var isInEditableServerOrder: Bool {
        sort == .playlistOrder && direction == .ascending && canEditOccurrences
    }

    private var isPublic: Bool {
        authoritativeSnapshot?.metadata.isPublic ?? (music.libraryEditing.isPublicPlaylist(playlist.id) ?? false)
    }

    private var overview: String? {
        let raw = authoritativeSnapshot?.metadata.overview
            ?? music.makeBrowseMetadataSnapshot().syncedPlaylist(for: currentPlaylist)?.overview
        let trimmed = raw?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return trimmed.isEmpty ? nil : trimmed
    }

    private var summary: String {
        let countText = BrowseMetadataFormatter.songCount(currentPlaylist.songs.count)
        let duration = BrowseMetadataFormatter.durationSummary(presentation?.duration ?? 0)
        var parts = [countText]
        if !duration.isEmpty { parts.append(duration) }
        if isPublic { parts.append(String(localized: "Public")) }
        return parts.joined(separator: " · ")
    }

    private var leadAlbum: Album? {
        currentPlaylist.songs.first?.album
    }

    private var resolvedPalette: AlbumArtworkColorPalette? {
        if let leadAlbum,
           let cached = AlbumArtworkStore.shared.cachedPalette(for: leadAlbum.id, session: music.jellyfinSession) {
            return cached
        }
        return artworkPalette
    }

    private var fallbackBackdropStyle: FallbackArtworkStyle {
        FallbackArtworkStyle.forAlbum(id: currentPlaylist.id, title: currentPlaylist.title, artist: "Playlist")
    }

    private var layoutMetrics: GalleryDetailLayoutMetrics {
        GalleryLayoutPolicy.playlistLayout(
            availableWidth: containerWidth,
            isAccessibilityTextSize: dynamicTypeSize.isAccessibilitySize
        )
    }

    private var loadTaskID: String {
        "\(playlist.id)|\(music.accountGeneration.uuidString)|\(music.libraryEditing.isConnected)"
    }

    private var paletteTaskID: String {
        "\(playlist.id)|\(leadAlbum?.id ?? "")|\(music.accountGeneration.uuidString)|\(music.libraryRevision.uuidString)"
    }

    private var currentTrackToAdd: Song? {
        guard music.libraryEditing.isConnected, let song = music.queue.current,
              LibraryEditingIDResolver.jellyfinTrackID(for: song) != nil else { return nil }
        return song
    }

    @ViewBuilder private var addCurrentSongButton: some View {
        if currentTrackToAdd != nil {
            Button("Add Current Song", systemImage: "plus") {
                guard let current = currentTrackToAdd else { return }
                let destination = currentPlaylist
                Task {
                    await music.libraryEditing.addSongs(
                        [current],
                        toPlaylistID: destination.id,
                        playlistTitle: destination.title,
                        sourceTitle: current.title
                    )
                }
            }
        }
    }

    var body: some View {
        let key = detailKey
        let value = presentation
        let items = value?.items ?? []
        let rows = value?.rows ?? []
        let playingIndex = value?.playingIndex(in: music.queue)
        let visibleEntries = value?.visibleEntries ?? []
        let layout = layoutMetrics

        List {
            headerSection(items: items, layout: layout)
                .listRowInsets(EdgeInsets())
                .listRowSeparator(.hidden)
                .listRowBackground(Color.clear)
                .moveDisabled(true)
                .deleteDisabled(true)

            if isReordering && (sort != .playlistOrder || direction != .ascending) {
                Section {
                    let arrangement = layout.stacksActionButtons
                        ? AnyLayout(VStackLayout(alignment: .leading, spacing: 10))
                        : AnyLayout(HStackLayout(spacing: 10))
                    arrangement {
                        Label("Switch to Playlist Order (Ascending) to drag-reorder tracks.",
                              systemImage: "arrow.up.arrow.down")
                            .font(.subheadline)
                            .fixedSize(horizontal: false, vertical: true)
                        if !layout.stacksActionButtons { Spacer(minLength: 8) }
                        Button("Switch") {
                            sort = .playlistOrder
                            direction = .ascending
                        }
                        .buttonStyle(.borderedProminent)
                        .controlSize(.small)
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.vertical, 4)
                }
            }

            if !rows.isEmpty {
                ForEach(rows) { row in
                    playlistTrackRow(row: row, allItems: items, visibleEntries: visibleEntries,
                                     isCurrent: row.browseItem.originalIndex == playingIndex, layout: layout)
                }
                .onMove { offsets, destination in
                    guard isInEditableServerOrder else { return }
                    guard offsets.count == 1, let source = offsets.first,
                          let move = PlaylistMoveCalculator.resolveVisibleMove(
                            entries: visibleEntries, from: source, toSwiftUIDestination: destination
                          ) else { return }
                    Task { await moveOccurrence(entryID: move.entryID, toIndex: move.toIndex) }
                }
                .moveDisabled(!isInEditableServerOrder)
            }
        }
        .listStyle(.plain)
        .onGeometryChange(for: CGFloat.self) { proxy in
            proxy.size.width
        } action: { newWidth in
            if abs(newWidth - containerWidth) > 1 {
                containerWidth = newWidth
            }
        }
        #if os(iOS)
        .environment(\.editMode, $editMode)
        #endif
        .navigationTitle(currentPlaylist.title)
        #if os(iOS)
        .navigationBarTitleDisplayMode(.inline)
        #endif
        .sheet(item: $inspectedSong) { song in
            TrackInfoSheet(song: song)
        }
        .overlay {
            if value == nil {
                ProgressView()
            } else if rows.isEmpty {
                ContentUnavailableView {
                    Label("Empty playlist", systemImage: "music.note.list")
                } description: {
                    Text("This playlist has no playable songs yet.")
                } actions: {
                    addCurrentSongButton
                        .buttonStyle(.borderedProminent)
                }
            }
        }
        .toolbar {
            if isReordering || (canEditOccurrences && value?.canReorder == true) {
                ToolbarItem {
                    Button(isReordering ? String(localized: "Done") : String(localized: "Reorder")) {
                        toggleReorderMode()
                    }
                    .help("Drag tracks to change server playlist order")
                }
            }
            if !rows.isEmpty {
                ToolbarItem {
                    BrowseSortMenu(
                        title: String(localized: "Sort playlist"),
                        selection: $sort,
                        direction: $direction,
                        defaultDirection: \.defaultDirection
                    )
                }
            }
            if music.libraryEditing.isConnected {
                ToolbarItem {
                    Menu("Playlist Actions", systemImage: "ellipsis.circle") {
                        PlaylistLibraryActions(playlist: currentPlaylist)
                        Button("Edit Playlist & Cover…", systemImage: "pencil") {
                            showEditSheet = true
                        }
                        addCurrentSongButton
                        Divider()
                        Button("Delete Playlist…", systemImage: "trash", role: .destructive) {
                            confirmDeletePlaylist = true
                        }
                    }
                }
            }
        }
        .sheet(isPresented: $showEditSheet) {
            PlaylistEditorSheet(
                mode: .edit(playlistID: currentPlaylist.id, fallbackTitle: currentPlaylist.title),
                onDeleted: { dismiss() }
            )
            .environment(music)
        }
        .confirmationDialog(
            "Delete \"\(currentPlaylist.title)\"?",
            isPresented: $confirmDeletePlaylist,
            titleVisibility: .visible
        ) {
            Button("Delete Playlist", role: .destructive) {
                Task {
                    let deleted = await music.libraryEditing.deletePlaylist(
                        playlistID: currentPlaylist.id,
                        title: currentPlaylist.title
                    )
                    if deleted != nil {
                        dismiss()
                    }
                }
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("Songs in your Jellyfin library will not be deleted.")
        }
        .task(id: key) {
            guard prepared?.key != key else { return }
            let result = await key.build(library: music.library, songsByID: music.catalog?.songsByItemID ?? [:],
                                         eligible: music.eligibleSongIDs, metadata: music.makeBrowseMetadataSnapshot())
            guard !Task.isCancelled, key == detailKey else { return }
            prepared = (key, result)
            if isReordering && !result.canReorder { toggleReorderMode() }
        }
        .onChange(of: music.libraryEditing.isConnected) { _, connected in
            if !connected && isReordering { toggleReorderMode() }
        }
        .task(id: loadTaskID) {
            guard music.libraryEditing.isConnected else { return }
            _ = await music.libraryEditing.loadPlaylistSnapshot(playlistID: playlist.id)
        }
        .onChange(of: music.librarySync.typeMetadata[.playlists]?.lastCompletedSyncID) {
            // Local edits already installed the authoritative response. A remote
            // membership or metadata change still needs fresh server entry IDs.
            guard music.libraryEditing.isConnected else { return }
            if let snapshot = authoritativeSnapshot,
               let synced = music.browseMetadata.syncedPlaylistsByID[playlist.id],
               snapshot.metadata.name == synced.title, snapshot.metadata.overview == synced.overview,
               snapshot.entries.elementsEqual(synced.trackIDs, by: { $0.trackID == $1 }) { return }
            Task { _ = await music.libraryEditing.loadPlaylistSnapshot(playlistID: playlist.id) }
        }
        .task(id: paletteTaskID) {
            guard let leadAlbum else {
                artworkPalette = nil
                return
            }
            artworkPalette = AlbumArtworkStore.shared.cachedPalette(for: leadAlbum.id, session: music.jellyfinSession)
            let loaded = await AlbumArtworkStore.shared.loadImage(
                for: leadAlbum.id,
                session: music.jellyfinSession,
                client: music.jellyfinClient,
                generation: music.accountGeneration,
                libraryRevision: music.libraryRevision,
                imageTag: music.primaryImageTag(for: leadAlbum.id),
                fallbackItemID: leadAlbum.tracks.first?.jellyfinID,
                pixelSize: 420
            )
            guard !Task.isCancelled, let loaded else { return }
            let extracted = await AlbumArtworkStore.shared.loadPalette(
                for: leadAlbum.id,
                image: loaded,
                session: music.jellyfinSession
            )
            guard !Task.isCancelled else { return }
            withAnimation(reduceMotion ? nil : .easeInOut(duration: 0.3)) {
                artworkPalette = extracted
            }
        }
    }

    @ViewBuilder
    private func headerSection(items: [BrowseSongItem], layout: GalleryDetailLayoutMetrics) -> some View {
        let fallbackImageTag = music.makeBrowseMetadataSnapshot().syncedPlaylist(for: currentPlaylist)?.primaryImageTag

        Group {
            if layout.headerStyle == .sideBySide {
                HStack(alignment: .center, spacing: 24) {
                    LibraryItemCoverView(
                        itemID: currentPlaylist.id,
                        fallbackKind: .playlist,
                        fallbackAlbums: leadAlbum.map { [$0] } ?? [],
                        fallbackImageTag: fallbackImageTag,
                        radius: 16,
                        pixelSize: 480
                    )
                    .frame(width: layout.coverSize, height: layout.coverSize)
                    .shadow(color: .black.opacity(0.16), radius: 12, y: 6)

                    VStack(alignment: .leading, spacing: 10) {
                        VStack(alignment: .leading, spacing: 4) {
                            Text(currentPlaylist.title)
                                .font(.title.bold())
                                .multilineTextAlignment(.leading)
                                .fixedSize(horizontal: false, vertical: true)
                            Text(summary)
                                .font(.subheadline)
                                .foregroundStyle(.secondary)
                                .multilineTextAlignment(.leading)
                        }

                        if let overview {
                            ExpandableDescriptionView(text: overview, collapsedLineLimit: 3)
                        }

                        if !items.isEmpty {
                            BrowsePlayShuffleHeader(
                                songCount: items.count,
                                secondarySummary: nil,
                                stackVertically: layout.stacksActionButtons,
                                onPlay: { playPlaylist(items: items, shuffled: false) },
                                onShuffle: { playPlaylist(items: items, shuffled: true) }
                            )
                            .frame(maxWidth: layout.usesAccessibilityRowLayout ? nil : 340, alignment: .leading)
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
            } else {
                VStack(spacing: 14) {
                    LibraryItemCoverView(
                        itemID: currentPlaylist.id,
                        fallbackKind: .playlist,
                        fallbackAlbums: leadAlbum.map { [$0] } ?? [],
                        fallbackImageTag: fallbackImageTag,
                        radius: 14,
                        pixelSize: 420
                    )
                    .frame(maxWidth: layout.coverSize)
                    .shadow(color: .black.opacity(0.16), radius: 10, y: 5)

                    VStack(spacing: 4) {
                        Text(currentPlaylist.title)
                            .font(.title2.bold())
                            .multilineTextAlignment(.center)
                            .fixedSize(horizontal: false, vertical: true)
                        Text(summary)
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                            .multilineTextAlignment(.center)
                    }

                    if let overview {
                        ExpandableDescriptionView(text: overview, collapsedLineLimit: 3)
                    }

                    if !items.isEmpty {
                        BrowsePlayShuffleHeader(
                            songCount: items.count,
                            secondarySummary: nil,
                            stackVertically: layout.stacksActionButtons,
                            onPlay: { playPlaylist(items: items, shuffled: false) },
                            onShuffle: { playPlaylist(items: items, shuffled: true) }
                        )
                        .frame(maxWidth: 420)
                    }
                }
            }
        }
        .padding(.horizontal, layout.horizontalPadding)
        .padding(.top, 20)
        .padding(.bottom, 16)
        .frame(maxWidth: .infinity)
        .background {
            MusicDetailHeaderBackdrop(palette: resolvedPalette, fallback: fallbackBackdropStyle)
        }
        .contextMenu {
            if !items.isEmpty {
                Button("Play Playlist", systemImage: "play.fill") {
                    playPlaylist(items: items, shuffled: false)
                }
                Button("Shuffle Playlist", systemImage: "shuffle") {
                    playPlaylist(items: items, shuffled: true)
                }
                Divider()
                QueueActions(songs: items.map(\.song))
            }
            PlaylistLibraryActions(playlist: currentPlaylist)
            if music.libraryEditing.isConnected {
                Divider()
                Button("Edit Playlist & Cover…", systemImage: "pencil") {
                    showEditSheet = true
                }
                Button("Delete Playlist…", systemImage: "trash", role: .destructive) {
                    confirmDeletePlaylist = true
                }
            }
        }
    }

    private func playPlaylist(items: [BrowseSongItem], shuffled: Bool) {
        music.execute(BrowseEngine.playRequest(
            for: items,
            startingAt: 0,
            shuffled: shuffled,
            source: .playlist(currentPlaylist.id)
        ))
    }

    @ViewBuilder
    private func playlistTrackRow(
        row: ResolvedEntryRow,
        allItems: [BrowseSongItem],
        visibleEntries: [ServerPlaylistEntry],
        isCurrent: Bool,
        layout: GalleryDetailLayoutMetrics
    ) -> some View {
        let item = row.browseItem
        let isAccessible = layout.usesAccessibilityRowLayout
        let contextualDetail = BrowseMetadataFormatter.contextualDetail(for: item, sort: sort)
        let subtitle: String = {
            var parts: [String] = [item.song.artist]
            if let contextualDetail, !contextualDetail.isEmpty {
                parts.append(contextualDetail)
            } else if !item.song.album.title.isEmpty {
                parts.append(item.song.album.title)
            }
            return parts.joined(separator: " · ")
        }()
        let playAction: () -> Void = {
            music.execute(BrowseEngine.playRequest(
                for: allItems,
                startingAt: item.displayedIndex,
                shuffled: false,
                source: .playlist(currentPlaylist.id)
            ))
        }

        HStack(spacing: 10) {
            Button(action: playAction) {
                HStack(alignment: isAccessible ? .top : .center, spacing: 12) {
                    if sort == .playlistOrder {
                        Group {
                            if isCurrent {
                                PlayingIndicator(isPlaying: music.queue.isPlaying, size: 13)
                                    .foregroundStyle(Color.accentColor)
                            } else {
                                Text("\(item.originalIndex + 1)")
                                    .foregroundStyle(.secondary)
                                    .monospacedDigit()
                            }
                        }
                        .font(.subheadline)
                        .frame(width: layout.trackNumberColumnWidth, alignment: .trailing)
                    }
                    Cover(album: item.song.album, radius: 6, pixelSize: 160)
                        .frame(width: isAccessible ? 52 : 44, height: isAccessible ? 52 : 44)
                        .overlay {
                            if isCurrent && sort != .playlistOrder {
                                RoundedRectangle(cornerRadius: 6)
                                    .fill(.black.opacity(0.42))
                                PlayingIndicator(isPlaying: music.queue.isPlaying, size: 14)
                                    .foregroundStyle(.white)
                            }
                        }
                    VStack(alignment: .leading, spacing: 2) {
                        Text(item.song.title)
                            .fontWeight(isCurrent ? .semibold : .regular)
                            .foregroundStyle(isCurrent ? Color.accentColor : .primary)
                            .lineLimit(isAccessible ? nil : 1)
                        Text(subtitle)
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                            .lineLimit(isAccessible ? nil : 1)
                        if isAccessible {
                            HStack(spacing: 6) {
                                if music.favorites.contains(item.song.id) {
                                    Image(systemName: "heart.fill")
                                        .font(.caption)
                                        .foregroundStyle(Color.accentColor)
                                }
                                Text(PlaybackTimeFormatter.format(item.song.duration))
                                    .font(.subheadline.monospacedDigit())
                                    .foregroundStyle(.secondary)
                            }
                            .padding(.top, 2)
                        }
                    }
                    Spacer(minLength: 0)
                    if !isAccessible {
                        if music.favorites.contains(item.song.id) {
                            Image(systemName: "heart.fill")
                                .font(.caption)
                                .foregroundStyle(Color.accentColor)
                        }
                        Text(PlaybackTimeFormatter.format(item.song.duration))
                            .font(.subheadline.monospacedDigit())
                            .foregroundStyle(.secondary)
                    }
                }
                .padding(.vertical, isAccessible ? 4 : 0)
                .frame(minHeight: 44)
                .contentShape(.rect)
            }
            .buttonStyle(.plain)
            .accessibilityValue(isCurrent ? (music.queue.isPlaying ? String(localized: "Now playing") : String(localized: "Current song, paused")) : "")

            Menu {
                rowMenuContent(row: row, visibleEntries: visibleEntries, onPlay: playAction)
            } label: {
                Image(systemName: "ellipsis")
                    .frame(width: 32, height: 40)
            }
            .menuStyle(.borderlessButton)
            .menuIndicator(.hidden)
            .fixedSize()
            .accessibilityLabel("More options for \(item.song.title)")
        }
        .contentShape(.rect)
        .contextMenu {
            rowMenuContent(row: row, visibleEntries: visibleEntries, onPlay: playAction)
        }
        .swipeActions(edge: .leading) {
            Button("Play Next", systemImage: "text.line.first.and.arrowtriangle.forward") {
                music.queue.enqueue([item.song], next: true)
            }
            .tint(.orange)
            Button("Play Later", systemImage: "text.line.last.and.arrowtriangle.forward") {
                music.queue.enqueue([item.song], next: false)
            }
            .tint(.blue)
        }
        .swipeActions(edge: .trailing, allowsFullSwipe: false) {
            if let entryID = row.entry?.id, canEditOccurrences {
                Button("Remove", systemImage: "minus.circle", role: .destructive) {
                    Task {
                        await removeOccurrence(entryID: entryID, songTitle: item.song.title)
                    }
                }
            }
            FavoriteButton(song: item.song).tint(.accentColor)
        }
    }

    @ViewBuilder
    private func rowMenuContent(
        row: ResolvedEntryRow,
        visibleEntries: [ServerPlaylistEntry],
        onPlay: @escaping () -> Void
    ) -> some View {
        let item = row.browseItem
        BrowseSongContextMenu(
            song: item.song,
            onPlay: onPlay,
            onShowInfo: { inspectedSong = item.song }
        )
        if let entryID = row.entry?.id, canEditOccurrences {
            Divider()
            if isInEditableServerOrder {
                if item.originalIndex > 0 {
                    Button("Move Up", systemImage: "arrow.up") {
                        Task { await moveOccurrence(entryID: entryID, toIndex: visibleEntries[item.originalIndex - 1].position) }
                    }
                }
                if item.originalIndex + 1 < visibleEntries.count {
                    Button("Move Down", systemImage: "arrow.down") {
                        Task { await moveOccurrence(entryID: entryID, toIndex: visibleEntries[item.originalIndex + 1].position) }
                    }
                }
            }
            Button("Remove from Playlist", systemImage: "minus.circle", role: .destructive) {
                Task {
                    await removeOccurrence(entryID: entryID, songTitle: item.song.title)
                }
            }
        }
    }

    private func toggleReorderMode() {
        let next = !isReordering
        if next && (sort != .playlistOrder || direction != .ascending) {
            sort = .playlistOrder
            direction = .ascending
        }
        isReordering = next
        #if os(iOS)
        editMode = next ? .active : .inactive
        #endif
    }

    private func moveOccurrence(entryID: String, toIndex targetIndex: Int) async {
        guard optimisticEntries == nil, !music.libraryEditing.isBusy,
              let entries = authoritativeSnapshot?.entries else { return }
        if let updated = PlaylistMoveCalculator.applyingMove(to: entries, entryID: entryID, toIndex: targetIndex) {
            optimisticEntries = updated
        }
        defer { optimisticEntries = nil }
        _ = await music.libraryEditing.movePlaylistEntry(
            playlistID: currentPlaylist.id,
            entryID: entryID,
            toIndex: targetIndex
        )
    }

    private func removeOccurrence(entryID: String, songTitle: String) async {
        guard optimisticEntries == nil, !music.libraryEditing.isBusy,
              let entries = authoritativeSnapshot?.entries else { return }
        optimisticEntries = entries.filter { $0.id != entryID }
        defer { optimisticEntries = nil }
        _ = await music.libraryEditing.removePlaylistEntry(
            playlistID: currentPlaylist.id,
            entryID: entryID,
            songTitle: songTitle
        )
    }
}
