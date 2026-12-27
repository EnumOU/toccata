import SwiftUI
import ToccataCore

/// Browse sections exposed inside `OfflineLibraryView`.
enum OfflineBrowseSection: String, CaseIterable, Identifiable {
    case albums = "Albums"
    case artists = "Artists"
    case songs = "Songs"
    case playlists = "Playlists"

    var id: Self { self }

    var symbol: String {
        switch self {
        case .albums: "square.stack"
        case .artists: "music.mic"
        case .songs: "music.note"
        case .playlists: "music.note.list"
        }
    }
}

/// Detail screens also use this projection so a removal never leaves a stale
/// playable row behind. Sort, palette and playback changes reuse the result.
private struct OfflineProjection<Content: View>: View {
    private struct Input: Equatable {
        let account: UUID
        let library: UUID
        let ids: Set<Song.ID>
    }

    @Environment(MusicModel.self) private var music
    @State private var displayed: Input?
    @State private var snapshot = OfflineLibrarySnapshot.empty
    @ViewBuilder let content: (OfflineLibrarySnapshot) -> Content

    var body: some View {
        let input = Input(account: music.accountGeneration, library: music.libraryRevision, ids: music.downloadedSongIDs)
        Group {
            if let displayed, displayed.account == input.account {
                content(snapshot)
                    .disabled(!displayed.ids.isSubset(of: input.ids))
            } else {
                ProgressView()
            }
        }
        .task(id: input) {
            guard displayed != input else { return }
            let result = await OfflineLibraryEngine.project(
                from: music.library, downloadedSongIDs: input.ids, metadata: music.makeBrowseMetadataSnapshot()
            )
            guard !Task.isCancelled else { return }
            snapshot = result
            displayed = input
        }
    }
}

/// Offline music browser for downloaded songs, albums, artists, and playlists.
///
/// Consumes `@Environment(MusicModel.self)` using parent-supplied `music.downloadedSongIDs`
/// (`Set<Song.ID>` in `jf:<id>` format), `music.library`, and `music.play`.
/// Enforces exact partial membership (undownloaded tracks never appear or play) and
/// preserves intentional duplicate occurrences in offline playlists.
struct OfflineLibraryView: View {
    @Environment(MusicModel.self) private var music

    let title: String
    var streamCache: StreamCacheStore? = nil
    var cacheScope: AccountScope? = nil
    var onClearStreamCache: (() -> Void)? = nil

    @State private var section: OfflineBrowseSection
    @State private var albumSort: BrowseAlbumSort = .title
    @State private var albumDirection: BrowseSortDirection = BrowseAlbumSort.title.defaultDirection
    @State private var artistSort: BrowseArtistSort = .name
    @State private var artistDirection: BrowseSortDirection = BrowseArtistSort.name.defaultDirection
    @State private var songSort: BrowseSongSort = .title
    @State private var songDirection: BrowseSortDirection = BrowseSongSort.title.defaultDirection
    @State private var playlistSort: BrowsePlaylistSort = .name
    @State private var playlistDirection: BrowseSortDirection = BrowsePlaylistSort.name.defaultDirection
    @State private var showCacheSheet = false
    @AppStorage("offlineListAlbums") private var listAlbums = false

    init(
        title: String = String(localized: "Downloads"),
        initialSection: OfflineBrowseSection = .albums,
        streamCache: StreamCacheStore? = nil,
        cacheScope: AccountScope? = nil,
        onClearStreamCache: (() -> Void)? = nil
    ) {
        self.title = title
        self._section = State(initialValue: initialSection)
        self.streamCache = streamCache
        self.cacheScope = cacheScope
        self.onClearStreamCache = onClearStreamCache
    }

    private var metadata: BrowseMetadataSnapshot {
        music.makeBrowseMetadataSnapshot()
    }

    private var resolvedCacheScope: AccountScope? {
        cacheScope
            ?? music.libraryScope.map { AccountScope(serverID: $0.serverID, userID: $0.userID) }
    }

    var body: some View {
        OfflineProjection { snapshot in browser(snapshot) }
    }

    private func browser(_ snapshot: OfflineLibrarySnapshot) -> some View {
        let currentMetadata = metadata

        return VStack(spacing: 0) {
            if !snapshot.isEmpty {
                BrowseScopePicker(title: "Offline section", options: OfflineBrowseSection.allCases, selection: $section) {
                    Text(LocalizedStringKey($0.rawValue))
                }
                .padding(.horizontal, 20)
                .padding(.vertical, 8)
            }

            if let id = music.downloadTransfers.manifestRecoveryID {
                DownloadManifestUnavailableView(controller: music.downloadTransfers, recoveryID: id)
                    .id(id)
            } else if snapshot.isEmpty {
                ContentUnavailableView(
                    "No Downloaded Music",
                    systemImage: "arrow.down.circle",
                    description: Text("Downloaded songs, albums, artists, and playlists will appear here for offline listening.")
                )
            } else {
                switch section {
                case .albums:
                    OfflineAlbumsContent(
                        snapshot: snapshot,
                        metadata: currentMetadata,
                        sort: albumSort,
                        direction: albumDirection,
                        list: listAlbums
                    )
                case .artists:
                    OfflineArtistsContent(
                        snapshot: snapshot,
                        metadata: currentMetadata,
                        sort: artistSort,
                        direction: artistDirection
                    )
                case .songs:
                    OfflineSongsContent(
                        snapshot: snapshot,
                        metadata: currentMetadata,
                        sort: songSort,
                        direction: songDirection
                    )
                case .playlists:
                    OfflinePlaylistsContent(
                        snapshot: snapshot,
                        metadata: currentMetadata,
                        sort: playlistSort,
                        direction: playlistDirection
                    )
                }
            }
        }
        .navigationTitle(title)
        .toolbar {
            if !snapshot.isEmpty {
                switch section {
                case .albums:
                    ToolbarItem {
                        BrowseSortMenu(
                            title: String(localized: "Sort downloaded albums"),
                            selection: $albumSort,
                            direction: $albumDirection,
                            optionLabel: { $0 == .original ? String(localized: "Library Order") : BrowseMetadataFormatter.sortLabel($0.rawValue) },
                            defaultDirection: \.defaultDirection
                        )
                    }
                    ToolbarItem {
                        Button(
                            listAlbums ? "Grid View" : "List View",
                            systemImage: listAlbums ? "square.grid.2x2" : "list.bullet"
                        ) {
                            listAlbums.toggle()
                        }
                    }
                case .artists:
                    ToolbarItem {
                        BrowseSortMenu(
                            title: String(localized: "Sort downloaded artists"),
                            selection: $artistSort,
                            direction: $artistDirection,
                            defaultDirection: \.defaultDirection
                        )
                    }
                case .songs:
                    ToolbarItem {
                        BrowseSortMenu(
                            title: String(localized: "Sort downloaded songs"),
                            selection: $songSort,
                            direction: $songDirection,
                            defaultDirection: \.defaultDirection
                        )
                    }
                case .playlists:
                    ToolbarItem {
                        BrowseSortMenu(
                            title: String(localized: "Sort downloaded playlists"),
                            selection: $playlistSort,
                            direction: $playlistDirection,
                            defaultDirection: \.defaultDirection
                        )
                    }
                }
            }

            if streamCache != nil {
                ToolbarItem {
                    Button("Stream Cache", systemImage: "internaldrive") {
                        showCacheSheet = true
                    }
                    .help("Manage stream cache")
                }
            }
        }
        .sheet(isPresented: $showCacheSheet) {
            if let streamCache {
                NavigationStack {
                    OfflineStreamCacheControlsView(
                        streamCache: streamCache,
                        scope: resolvedCacheScope,
                        downloadedSongCount: snapshot.songCount,
                        showsDoneButton: true,
                        onCleared: onClearStreamCache
                    )
                }
            }
        }
    }
}

// MARK: - Offline Albums

private struct OfflineAlbumsContent: View {
    @Environment(MusicModel.self) private var music

    let snapshot: OfflineLibrarySnapshot
    let metadata: BrowseMetadataSnapshot
    let sort: BrowseAlbumSort
    let direction: BrowseSortDirection
    let list: Bool

    var body: some View {
        let indexed = OfflineLibraryEngine.indexedAlbums(
            in: snapshot, sort: sort, direction: direction, metadata: metadata
        )
        let albums = indexed.items.map(\.album)
        let allSongs = albums.flatMap(\.songs)
        let header = BrowsePlayShuffleHeader(
            songCount: allSongs.count,
            secondarySummary: summaryText(albumCount: albums.count, songCount: allSongs.count),
            onPlay: { music.playDownloaded(allSongs, from: 0, shuffled: false, source: .downloads) },
            onShuffle: { music.playDownloaded(allSongs, from: 0, shuffled: true, source: .downloads) },
            shuffleAlbums: ShuffleAlbumsButton(albums: albums, source: .downloads, downloadsOnly: true)
        )

        Group {
            if albums.isEmpty {
                ContentUnavailableView(
                    "No Downloaded Albums",
                    systemImage: "square.stack",
                    description: Text("Download tracks or albums to browse them offline.")
                )
            } else if list {
                BrowseList(indexed: indexed) {
                    header.listRowSeparator(.hidden, edges: .top)
                } row: { item in
                    OfflineAlbumRow(item: item, snapshot: snapshot)
                }
            } else {
                BrowseGrid(indexed: indexed, header: { header }) { item in
                    OfflineAlbumTile(item: item, snapshot: snapshot)
                }
            }
        }
    }

    private func summaryText(albumCount: Int, songCount: Int) -> String {
        let albumPart = BrowseMetadataFormatter.albumCount(albumCount)
        let songPart = songCount == 1 ? String(localized: "1 downloaded song") : String(localized: "\(songCount) downloaded songs")
        return "\(albumPart) · \(songPart)"
    }
}

private struct RemoveOfflineDownload: View {
    @Environment(MusicModel.self) private var music
    let itemIDs: [String]
    let label: String

    init(album: OfflineAlbumItem) {
        itemIDs = album.removalItemIDs
        label = String(localized: "Album")
    }

    init(song: Song) {
        itemIDs = [song.track.jellyfinID].compactMap { $0 }
        label = String(localized: "Track")
    }

    var body: some View {
        Button("Remove \(label) Download", systemImage: "trash", role: .destructive) {
            Task { await music.downloadTransfers.removeDownloads(itemIDs: itemIDs) }
        }
    }
}

private struct OfflineAlbumTile: View {
    @Environment(MusicModel.self) private var music
    let item: OfflineAlbumItem
    let snapshot: OfflineLibrarySnapshot

    private var isCurrent: Bool {
        NowPlayingMatcher.isCurrentAlbum(item.album, queueCurrent: music.queue.current)
    }

    var body: some View {
        NavigationLink {
            OfflineAlbumDetailView(item: item, snapshot: snapshot)
        } label: {
            VStack(alignment: .leading, spacing: 0) {
                Cover(album: item.album, pixelSize: 360)
                    .overlay(alignment: .topTrailing) { ListenLaterBadge(album: item.album) }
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
                        if item.isPartial {
                            Text("\(item.downloadedTrackCount)/\(item.totalTrackCount)")
                                .font(.caption2.weight(.semibold).monospacedDigit())
                                .foregroundStyle(.white)
                                .padding(.horizontal, 6)
                                .padding(.vertical, 3)
                                .background(.black.opacity(0.65), in: .capsule)
                                .padding(7)
                        }
                    }
                    .padding(.bottom, 8)
                Text(item.album.title)
                    .font(.subheadline.weight(.medium))
                    .foregroundStyle(isCurrent ? Color.accentColor : .primary)
                Text(item.album.artist)
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
            }
            .lineLimit(1)
        }
        .buttonStyle(.plain)
        .contextMenu {
            Button("Play Downloaded", systemImage: "play.fill") {
                music.executeDownloaded(OfflineLibraryEngine.playAlbumRequest(item.album, shuffled: false))
            }
            Button("Shuffle Downloaded", systemImage: "shuffle") {
                music.executeDownloaded(OfflineLibraryEngine.playAlbumRequest(item.album, shuffled: true))
            }
            Divider()
            QueueActions(songs: item.album.songs, downloadsOnly: true)
            ListenLaterAlbumAction(album: item.album)
            Divider()
            RemoveOfflineDownload(album: item)
        }
    }
}

private struct OfflineAlbumRow: View {
    @Environment(MusicModel.self) private var music
    let item: OfflineAlbumItem
    let snapshot: OfflineLibrarySnapshot

    private var isCurrent: Bool {
        NowPlayingMatcher.isCurrentAlbum(item.album, queueCurrent: music.queue.current)
    }

    private var subtitle: String {
        var parts = [item.album.artist]
        if item.isPartial {
            parts.append("\(item.downloadedTrackCount) of \(item.totalTrackCount) songs")
        } else {
            let year = item.album.year.trimmingCharacters(in: .whitespacesAndNewlines)
            if !year.isEmpty { parts.append(year) }
        }
        return parts.joined(separator: " · ")
    }

    var body: some View {
        NavigationLink {
            OfflineAlbumDetailView(item: item, snapshot: snapshot)
        } label: {
            HStack(spacing: 12) {
                Cover(album: item.album, radius: 7, pixelSize: 160)
                    .frame(width: 56, height: 56)
                    .overlay {
                        if isCurrent {
                            RoundedRectangle(cornerRadius: 7)
                                .fill(.black.opacity(0.4))
                            PlayingIndicator(isPlaying: music.queue.isPlaying, size: 15)
                                .foregroundStyle(.white)
                        }
                    }
                    .overlay(alignment: .topTrailing) { ListenLaterBadge(album: item.album, compact: true) }
                VStack(alignment: .leading, spacing: 3) {
                    Text(item.album.title)
                        .fontWeight(isCurrent ? .semibold : .regular)
                        .foregroundStyle(isCurrent ? Color.accentColor : .primary)
                    Text(subtitle)
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                }
                .lineLimit(1)
            }
            .padding(.vertical, 3)
        }
        .contextMenu {
            Button("Play Downloaded", systemImage: "play.fill") {
                music.executeDownloaded(OfflineLibraryEngine.playAlbumRequest(item.album, shuffled: false))
            }
            Button("Shuffle Downloaded", systemImage: "shuffle") {
                music.executeDownloaded(OfflineLibraryEngine.playAlbumRequest(item.album, shuffled: true))
            }
            Divider()
            QueueActions(songs: item.album.songs, downloadsOnly: true)
            ListenLaterAlbumAction(album: item.album)
            Divider()
            RemoveOfflineDownload(album: item)
        }
    }
}

// MARK: - Offline Artists

private struct OfflineArtistsContent: View {
    @Environment(MusicModel.self) private var music

    let snapshot: OfflineLibrarySnapshot
    let metadata: BrowseMetadataSnapshot
    let sort: BrowseArtistSort
    let direction: BrowseSortDirection

    var body: some View {
        let indexedList = OfflineLibraryEngine.indexedArtists(
            in: snapshot, sort: sort, direction: direction, metadata: metadata
        )
        let items = indexedList.items
        let allSongs = snapshot.library.songs

        Group {
            if items.isEmpty {
                ContentUnavailableView(
                    "No Downloaded Artists",
                    systemImage: "music.mic",
                    description: Text("Artists with downloaded music will appear here.")
                )
            } else {
                BrowseList(indexed: indexedList) {
                    BrowsePlayShuffleHeader(
                        songCount: allSongs.count,
                        secondarySummary: summaryText(artistCount: items.count, songCount: allSongs.count),
                        onPlay: {
                            music.executeDownloaded(OfflineLibraryEngine.playAllRequest(in: snapshot, shuffled: false))
                        },
                        onShuffle: {
                            music.executeDownloaded(OfflineLibraryEngine.playAllRequest(in: snapshot, shuffled: true))
                        }
                    )
                    .listRowSeparator(.hidden, edges: .top)
                } row: { artist in
                    OfflineArtistRow(
                        artist: artist,
                        snapshot: snapshot,
                        showPlayCount: sort == .playCount
                    )
                }
            }
        }
    }

    private func summaryText(artistCount: Int, songCount: Int) -> String {
        let artistPart = artistCount == 1 ? String(localized: "1 artist") : String(localized: "\(artistCount) artists")
        let songPart = songCount == 1 ? String(localized: "1 downloaded song") : String(localized: "\(songCount) downloaded songs")
        return "\(artistPart) · \(songPart)"
    }
}

private struct OfflineArtistRow: View {
    @Environment(MusicModel.self) private var music
    let artist: BrowseArtistItem
    let snapshot: OfflineLibrarySnapshot
    var showPlayCount: Bool = false

    private var isCurrent: Bool {
        NowPlayingMatcher.isCurrentArtist(artist.name, queueCurrent: music.queue.current)
    }

    private var subtitle: String {
        var parts = [
            BrowseMetadataFormatter.albumCount(artist.albums.count),
            BrowseMetadataFormatter.songCount(artist.songs.count)
        ]
        if showPlayCount && artist.playCount > 0 {
            parts.append(BrowseMetadataFormatter.playCount(artist.playCount))
        }
        return parts.joined(separator: " · ")
    }

    var body: some View {
        NavigationLink {
            OfflineArtistDetailView(artist: artist, snapshot: snapshot)
        } label: {
            HStack(spacing: 14) {
                if let leadAlbum = artist.albums.first ?? artist.songs.first?.album {
                    Cover(album: leadAlbum, radius: 24, pixelSize: 160)
                        .frame(width: 48, height: 48)
                        .overlay {
                            if isCurrent {
                                Circle().fill(.black.opacity(0.4))
                                PlayingIndicator(isPlaying: music.queue.isPlaying, size: 14)
                                    .foregroundStyle(.white)
                            }
                        }
                } else {
                    Circle()
                        .fill(.secondary.opacity(0.16))
                        .frame(width: 48, height: 48)
                        .overlay {
                            Image(systemName: "music.mic")
                                .foregroundStyle(.secondary)
                        }
                }
                VStack(alignment: .leading, spacing: 2) {
                    Text(artist.name)
                        .fontWeight(isCurrent ? .semibold : .regular)
                        .foregroundStyle(isCurrent ? Color.accentColor : .primary)
                    Text(subtitle)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                .lineLimit(1)
                Spacer(minLength: 0)
            }
            .padding(.vertical, 3)
        }
        .contextMenu {
            if !artist.songs.isEmpty {
                Button("Play Artist", systemImage: "play.fill") {
                    music.executeDownloaded(OfflineLibraryEngine.playArtistRequest(artist, shuffled: false))
                }
                Button("Shuffle Artist", systemImage: "shuffle") {
                    music.executeDownloaded(OfflineLibraryEngine.playArtistRequest(artist, shuffled: true))
                }
                ShuffleAlbumsButton(albums: artist.albums, source: .artist(artist.name), downloadsOnly: true)
                Divider()
                QueueActions(songs: artist.songs, downloadsOnly: true)
            }
        }
    }
}

// MARK: - Offline Songs

private struct OfflineSongsContent: View {
    @Environment(MusicModel.self) private var music

    let snapshot: OfflineLibrarySnapshot
    let metadata: BrowseMetadataSnapshot
    let sort: BrowseSongSort
    let direction: BrowseSortDirection

    var body: some View {
        let indexedList = OfflineLibraryEngine.indexedSongs(
            in: snapshot, sort: sort, direction: direction, metadata: metadata
        )
        let currentItems = indexedList.items

        Group {
            if currentItems.isEmpty {
                ContentUnavailableView(
                    "No Downloaded Songs",
                    systemImage: "music.note",
                    description: Text("Downloaded songs will appear here for offline playback.")
                )
            } else {
                BrowseList(indexed: indexedList) {
                    BrowsePlayShuffleHeader(
                        songCount: currentItems.count,
                        secondarySummary: songSummary(items: currentItems),
                        onPlay: {
                            music.executeDownloaded(OfflineLibraryEngine.playSongsRequest(
                                items: currentItems,
                                startingAt: 0,
                                shuffled: false
                            ))
                        },
                        onShuffle: {
                            music.executeDownloaded(OfflineLibraryEngine.playSongsRequest(
                                items: currentItems,
                                startingAt: 0,
                                shuffled: true
                            ))
                        }
                    )
                    .listRowSeparator(.hidden, edges: .top)
                } row: { item in
                    OfflineSongRow(
                        item: item,
                        snapshot: snapshot,
                        contextualDetail: BrowseMetadataFormatter.contextualDetail(for: item, sort: sort)
                    ) {
                        music.executeDownloaded(OfflineLibraryEngine.playSongsRequest(
                            items: currentItems,
                            startingAt: item.displayedIndex,
                            shuffled: false
                        ))
                    }
                }
            }
        }
    }

    private func songSummary(items: [BrowseSongItem]) -> String {
        let countText = items.count == 1 ? String(localized: "1 downloaded song") : String(localized: "\(items.count) downloaded songs")
        let duration = BrowseMetadataFormatter.durationSummary(items.reduce(0.0) { $0 + $1.song.duration })
        return duration.isEmpty ? countText : "\(countText) · \(duration)"
    }
}

// MARK: - Offline Playlists

private struct OfflinePlaylistsContent: View {
    @Environment(MusicModel.self) private var music

    let snapshot: OfflineLibrarySnapshot
    let metadata: BrowseMetadataSnapshot
    let sort: BrowsePlaylistSort
    let direction: BrowseSortDirection

    private var playlists: [OfflinePlaylistItem] {
        OfflineLibraryEngine.playlists(
            in: snapshot,
            sort: sort,
            direction: direction,
            metadata: metadata
        )
    }

    var body: some View {
        let items = playlists
        Group {
            if items.isEmpty {
                ContentUnavailableView(
                    "No Downloaded Playlists",
                    systemImage: "music.note.list",
                    description: Text("Playlists with at least one downloaded song will appear here.")
                )
            } else {
                let indexed = BrowseIndexedList(
                    items: items, direction: direction, indexedBy: sort == .name ? \.browseItem.sortName : nil
                )
                BrowseList(indexed: indexed, header: {}) { item in
                    OfflinePlaylistRow(
                        item: item,
                        snapshot: snapshot,
                        showPlayCount: sort == .playCount
                    )
                }
            }
        }
    }
}

private struct OfflinePlaylistRow: View {
    @Environment(MusicModel.self) private var music
    let item: OfflinePlaylistItem
    let snapshot: OfflineLibrarySnapshot
    var showPlayCount: Bool = false

    private var subtitle: String {
        var parts: [String] = []
        if item.isPartial {
            parts.append("\(item.downloadedOccurrenceCount) of \(item.totalOccurrenceCount) songs")
        } else {
            parts.append(BrowseMetadataFormatter.songCount(item.downloadedOccurrenceCount))
        }
        let duration = BrowseMetadataFormatter.durationSummary(item.browseItem.totalDuration)
        if !duration.isEmpty { parts.append(duration) }
        if showPlayCount && item.browseItem.playCount > 0 {
            parts.append(BrowseMetadataFormatter.playCount(item.browseItem.playCount))
        }
        return parts.joined(separator: " · ")
    }

    var body: some View {
        NavigationLink {
            OfflinePlaylistDetailView(item: item, snapshot: snapshot)
        } label: {
            HStack(spacing: 12) {
                if let first = item.playlist.songs.first {
                    Cover(album: first.album, radius: 8, pixelSize: 160)
                        .frame(width: 56, height: 56)
                } else {
                    RoundedRectangle(cornerRadius: 8)
                        .fill(.secondary.opacity(0.16))
                        .frame(width: 56, height: 56)
                        .overlay {
                            Image(systemName: "music.note.list")
                                .foregroundStyle(.secondary)
                        }
                }
                VStack(alignment: .leading, spacing: 3) {
                    Text(item.playlist.title)
                        .font(.body.weight(.medium))
                    Text(subtitle)
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                }
                .lineLimit(1)
                Spacer(minLength: 0)
            }
            .padding(.vertical, 3)
        }
        .contextMenu {
            if !item.playlist.songs.isEmpty {
                let tracks = OfflineLibraryEngine.playlistTracks(for: item)
                Button("Play Downloaded", systemImage: "play.fill") {
                    music.executeDownloaded(OfflineLibraryEngine.playPlaylistRequest(items: tracks, playlistID: item.id))
                }
                Button("Shuffle Downloaded", systemImage: "shuffle") {
                    music.executeDownloaded(OfflineLibraryEngine.playPlaylistRequest(items: tracks, playlistID: item.id, shuffled: true))
                }
                Divider()
                QueueActions(songs: item.playlist.songs, downloadsOnly: true)
            }
        }
    }
}

// MARK: - Offline Detail Views (Strictly Scoped to Downloaded Songs)

/// Album detail view scoped strictly to downloaded tracks of an album.
struct OfflineAlbumDetailView: View {
    @Environment(MusicModel.self) private var music
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @AppStorage(AlbumMetadataPreferences.groupClassicalMovementsKey)
    private var groupClassicalMovements = AlbumMetadataPreferences.defaultGroupClassicalMovements

    let item: OfflineAlbumItem
    let snapshot: OfflineLibrarySnapshot

    @State private var artworkPalette: AlbumArtworkColorPalette?
    @State private var showArtist = false

    private func offlineArtist(for album: Album, in latestSnapshot: OfflineLibrarySnapshot) -> BrowseArtistItem? {
        let key = BrowseMetadataSnapshot.normalizedKey(album.artist)
        return OfflineLibraryEngine.artists(
            in: latestSnapshot,
            metadata: music.makeBrowseMetadataSnapshot()
        ).first { BrowseMetadataSnapshot.normalizedKey($0.name) == key }
    }

    var body: some View {
        OfflineProjection { snapshot in
            if let currentItem = snapshot.albumItemsByID[item.id] {
                albumDetail(currentItem, snapshot: snapshot)
            } else {
                ContentUnavailableView("No Downloaded Songs", systemImage: "arrow.down.circle")
                    .navigationTitle(item.album.title)
            }
        }
    }

    private func albumDetail(_ activeItem: OfflineAlbumItem, snapshot: OfflineLibrarySnapshot) -> some View {
        let model = music.albumPresentation(for: activeItem.album, groupClassicalMovements: groupClassicalMovements)
        let offlineArtist = offlineArtist(for: activeItem.album, in: snapshot)
        let orderedSongs = model.orderedSongs

        return List {
            VStack(spacing: 14) {
                Cover(album: activeItem.album, radius: 16, pixelSize: 600)
                    .overlay(alignment: .topTrailing) { ListenLaterBadge(album: activeItem.album) }
                    .frame(maxWidth: 220)
                    .shadow(color: .black.opacity(0.18), radius: 12, y: 6)

                VStack(spacing: 4) {
                    Text(activeItem.album.title)
                        .font(.title2.bold())
                        .multilineTextAlignment(.center)
                    if offlineArtist != nil {
                        Button(activeItem.album.artist) { showArtist = true }
                            .buttonStyle(.plain)
                            .foregroundStyle(Color.accentColor)
                    } else {
                        Text(activeItem.album.artist)
                            .foregroundStyle(.secondary)
                    }

                    Text(headerSummary(item: activeItem, model: model))
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                        .multilineTextAlignment(.center)
                }

                BrowsePlayShuffleHeader(
                    songCount: orderedSongs.count,
                    onPlay: {
                        music.playDownloaded(orderedSongs, from: 0, shuffled: false, source: .album(activeItem.album.id))
                    },
                    onShuffle: {
                        music.playDownloaded(orderedSongs, from: 0, shuffled: true, source: .album(activeItem.album.id))
                    }
                )
                .frame(maxWidth: 420)
            }
            .padding(.horizontal, 20)
            .padding(.vertical, 18)
            .frame(maxWidth: .infinity)
            .background {
                MusicDetailHeaderBackdrop(palette: artworkPalette, fallback: model.fallbackArtwork)
            }
            .listRowInsets(EdgeInsets())
            .listRowSeparator(.hidden)
            .listRowBackground(Color.clear)

            ForEach(orderedSongs.indices, id: \.self) { index in
                let song = orderedSongs[index]
                let songItem = BrowseSongItem(
                    originalIndex: index,
                    displayedIndex: index,
                    song: song,
                    sortName: song.title
                )
                OfflineSongRow(
                    item: songItem,
                    snapshot: snapshot,
                    showTrackPosition: song.track.number > 0 ? song.track.number : (index + 1),
                    showCover: false
                ) {
                    music.playDownloaded(orderedSongs, from: index, shuffled: false, source: .album(activeItem.album.id))
                }
            }
        }
        .listStyle(.plain)
        .navigationTitle(activeItem.album.title)
        #if os(iOS)
        .navigationBarTitleDisplayMode(.inline)
        #endif
        .toolbar {
            ToolbarItem {
                Menu("Album Actions", systemImage: "ellipsis") {
                    RemoveOfflineDownload(album: activeItem)
                }
            }
            if music.listenLaterState(for: activeItem.album) != nil {
                ToolbarItem {
                    ListenLaterAlbumAction(album: activeItem.album)
                        .labelStyle(.iconOnly)
                }
            }
        }
        .navigationDestination(isPresented: $showArtist) {
            if let artist = offlineArtist {
                OfflineArtistDetailView(artist: artist, snapshot: snapshot)
            }
        }
        .task(id: "\(activeItem.album.id)|\(music.accountGeneration)|\(AlbumArtworkStore.shared.cacheRevision)") {
            artworkPalette = AlbumArtworkStore.shared.cachedPalette(
                for: activeItem.album.id,
                session: music.jellyfinSession
            )
            let loaded = await AlbumArtworkStore.shared.loadImage(
                for: activeItem.album.id,
                session: music.jellyfinSession,
                client: music.jellyfinClient,
                generation: music.accountGeneration,
                libraryRevision: music.libraryRevision,
                imageTag: music.primaryImageTag(for: activeItem.album.id),
                fallbackItemID: activeItem.album.tracks.first?.jellyfinID,
                pixelSize: 600
            )
            guard !Task.isCancelled, let loaded else { return }
            let extracted = await AlbumArtworkStore.shared.loadPalette(
                for: activeItem.album.id,
                image: loaded,
                session: music.jellyfinSession
            )
            guard !Task.isCancelled else { return }
            withAnimation(reduceMotion ? nil : .easeInOut(duration: 0.25)) {
                artworkPalette = extracted
            }
        }
    }

    private func headerSummary(item: OfflineAlbumItem, model: AlbumPresentation) -> String {
        if item.isPartial {
            return String(localized: "\(item.downloadedTrackCount) of \(item.totalTrackCount) songs downloaded")
        }
        return model.headerSummary
    }
}

/// Artist detail view scoped strictly to the artist's downloaded albums and downloaded songs.
struct OfflineArtistDetailView: View {
    @Environment(MusicModel.self) private var music
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    let artist: BrowseArtistItem
    let snapshot: OfflineLibrarySnapshot

    @State private var artworkPalette: AlbumArtworkColorPalette?

    private func currentArtist(in snapshot: OfflineLibrarySnapshot) -> BrowseArtistItem? {
        let key = BrowseMetadataSnapshot.normalizedKey(artist.name)
        return OfflineLibraryEngine.artists(
            in: snapshot,
            metadata: music.makeBrowseMetadataSnapshot()
        ).first { BrowseMetadataSnapshot.normalizedKey($0.name) == key }
    }

    var body: some View {
        OfflineProjection { snapshot in
            if let artist = currentArtist(in: snapshot) {
                artistDetail(artist, snapshot: snapshot)
            } else {
                ContentUnavailableView("No Downloaded Songs", systemImage: "arrow.down.circle")
                    .navigationTitle(artist.name)
            }
        }
    }

    private func artistDetail(_ activeArtist: BrowseArtistItem, snapshot activeSnapshot: OfflineLibrarySnapshot) -> some View {
        let presentation = music.artistPresentation(
            for: activeArtist.name,
            albums: activeArtist.albums,
            songs: activeArtist.songs
        )
        let leadAlbum = activeArtist.albums.first ?? activeArtist.songs.first?.album

        return List {
            VStack(spacing: 14) {
                ArtistHeaderArtwork(
                    presentation: presentation,
                    leadAlbum: leadAlbum,
                    onPaletteLoaded: { palette in
                        withAnimation(reduceMotion ? nil : .easeInOut(duration: 0.25)) {
                            artworkPalette = palette
                        }
                    }
                )
                .shadow(color: .black.opacity(0.16), radius: 12, y: 6)

                VStack(spacing: 4) {
                    Text(activeArtist.name)
                        .font(.title2.bold())
                        .multilineTextAlignment(.center)
                    Text(presentation.summaryLine)
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                        .multilineTextAlignment(.center)
                }

                BrowsePlayShuffleHeader(
                    songCount: activeArtist.songs.count,
                    onPlay: {
                        music.executeDownloaded(OfflineLibraryEngine.playArtistRequest(activeArtist, shuffled: false))
                    },
                    onShuffle: {
                        music.executeDownloaded(OfflineLibraryEngine.playArtistRequest(activeArtist, shuffled: true))
                    },
                    shuffleAlbums: ShuffleAlbumsButton(
                        albums: activeArtist.albums, source: .artist(activeArtist.name), downloadsOnly: true
                    )
                )
                .frame(maxWidth: 420)
            }
            .padding(.horizontal, 20)
            .padding(.vertical, 18)
            .frame(maxWidth: .infinity)
            .background {
                MusicDetailHeaderBackdrop(palette: artworkPalette, fallback: presentation.fallbackArtwork)
            }
            .listRowInsets(EdgeInsets())
            .listRowSeparator(.hidden)
            .listRowBackground(Color.clear)

            if !activeArtist.albums.isEmpty {
                Section("Downloaded Albums") {
                    ScrollView(.horizontal) {
                        LazyHStack(alignment: .top, spacing: 14) {
                            ForEach(activeArtist.albums) { album in
                                let albumItem = activeSnapshot.albumItemsByID[album.id] ?? OfflineAlbumItem(
                                    album: album,
                                    downloadedTrackCount: album.tracks.count,
                                    totalTrackCount: album.tracks.count
                                )
                                OfflineAlbumTile(item: albumItem, snapshot: activeSnapshot)
                                    .frame(width: 152)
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

            if !activeArtist.songs.isEmpty {
                let songItems = activeArtist.songs.enumerated().map { idx, song in
                    BrowseSongItem(originalIndex: idx, displayedIndex: idx, song: song, sortName: song.title)
                }
                Section("Downloaded Songs") {
                    ForEach(songItems) { item in
                        OfflineSongRow(item: item, snapshot: activeSnapshot) {
                            music.executeDownloaded(OfflineLibraryEngine.playArtistRequest(
                                activeArtist,
                                startingAt: item.displayedIndex,
                                shuffled: false
                            ))
                        }
                    }
                }
            }
        }
        .listStyle(.plain)
        .navigationTitle(activeArtist.name)
        #if os(iOS)
        .navigationBarTitleDisplayMode(.inline)
        #endif
    }
}

/// Playlist detail view scoped strictly to downloaded occurrences while preserving
/// exact playlist order and intentional duplicate tracks.
struct OfflinePlaylistDetailView: View {
    @Environment(MusicModel.self) private var music

    let item: OfflinePlaylistItem
    let snapshot: OfflineLibrarySnapshot

    @State private var sort: BrowsePlaylistTrackSort = .playlistOrder
    @State private var direction: BrowseSortDirection = BrowsePlaylistTrackSort.playlistOrder.defaultDirection

    private func currentItem(in latestSnapshot: OfflineLibrarySnapshot) -> OfflinePlaylistItem? {
        let metadata = music.makeBrowseMetadataSnapshot()
        return OfflineLibraryEngine.playlists(
            in: latestSnapshot,
            metadata: metadata
        ).first(where: { $0.id == item.id })
    }

    var body: some View {
        OfflineProjection { snapshot in
            if let currentItem = currentItem(in: snapshot) {
                playlistDetail(currentItem)
            } else {
                ContentUnavailableView("No Downloaded Songs", systemImage: "music.note.list")
                    .navigationTitle(item.playlist.title)
            }
        }
    }

    private func playlistDetail(_ activeItem: OfflinePlaylistItem) -> some View {
        // Offline rows retain the positions in the full visible playlist.
        // Matching by song ID alone marks every copy of a repeated recording.
        let playlist = music.library.playlists.first { $0.id == activeItem.playlist.id }
        let items = OfflineLibraryEngine.playlistTracks(
            for: activeItem,
            sort: sort,
            direction: direction,
            metadata: music.makeBrowseMetadataSnapshot()
        )

        return List {
            if !items.isEmpty {
                BrowsePlayShuffleHeader(
                    songCount: items.count,
                    secondarySummary: summaryText(for: activeItem),
                    onPlay: {
                        music.executeDownloaded(OfflineLibraryEngine.playPlaylistRequest(
                            items: items,
                            playlistID: activeItem.playlist.id,
                            startingAt: 0,
                            shuffled: false
                        ))
                    },
                    onShuffle: {
                        music.executeDownloaded(OfflineLibraryEngine.playPlaylistRequest(
                            items: items,
                            playlistID: activeItem.playlist.id,
                            startingAt: 0,
                            shuffled: true
                        ))
                    }
                )
                .listRowSeparator(.hidden, edges: .top)

                ForEach(items) { songItem in
                    OfflineSongRow(
                        item: songItem,
                        snapshot: snapshot,
                        playlist: playlist,
                        showTrackPosition: sort == .playlistOrder ? (songItem.originalIndex + 1) : nil,
                        contextualDetail: BrowseMetadataFormatter.contextualDetail(for: songItem, sort: sort)
                    ) {
                        music.executeDownloaded(OfflineLibraryEngine.playPlaylistRequest(
                            items: items,
                            playlistID: activeItem.playlist.id,
                            startingAt: songItem.displayedIndex,
                            shuffled: false
                        ))
                    }
                }
            }
        }
        .listStyle(.plain)
        .navigationTitle(activeItem.playlist.title)
        #if os(iOS)
        .navigationBarTitleDisplayMode(.inline)
        #endif
        .toolbar {
            if !items.isEmpty {
                ToolbarItem {
                    BrowseSortMenu(
                        title: String(localized: "Sort downloaded playlist"),
                        selection: $sort,
                        direction: $direction,
                        defaultDirection: \.defaultDirection
                    )
                }
            }
        }
    }

    private func summaryText(for item: OfflinePlaylistItem) -> String {
        var parts: [String] = []
        if item.isPartial {
            parts.append("\(item.downloadedOccurrenceCount) of \(item.totalOccurrenceCount) songs downloaded")
        } else {
            parts.append(BrowseMetadataFormatter.songCount(item.downloadedOccurrenceCount))
        }
        let duration = BrowseMetadataFormatter.durationSummary(item.browseItem.totalDuration)
        if !duration.isEmpty { parts.append(duration) }
        return parts.joined(separator: " · ")
    }
}

// MARK: - Offline Song Row

private struct OfflineSongRow: View {
    @Environment(MusicModel.self) private var music
    let item: BrowseSongItem
    let snapshot: OfflineLibrarySnapshot
    var playlist: Playlist? = nil
    var showTrackPosition: Int? = nil
    var showCover: Bool = true
    var contextualDetail: String? = nil
    let onPlay: () -> Void

    private var isCurrent: Bool {
        guard NowPlayingMatcher.isCurrentSong(item.song, queueCurrent: music.queue.current) else { return false }
        guard let playlist else { return true }
        return music.currentPlaylistIndex(in: playlist) == item.originalIndex
    }

    private var subtitle: String {
        var parts: [String] = [item.song.artist]
        if let contextualDetail, !contextualDetail.isEmpty {
            parts.append(contextualDetail)
        } else if !item.song.album.title.isEmpty {
            parts.append(item.song.album.title)
        }
        return parts.joined(separator: " · ")
    }

    var body: some View {
        let scope = music.libraryScope
        HStack(spacing: 10) {
            Button(action: onPlay) {
                HStack(spacing: 12) {
                    if let position = showTrackPosition {
                        Group {
                            if isCurrent {
                                PlayingIndicator(isPlaying: music.queue.isPlaying, size: 13)
                                    .foregroundStyle(Color.accentColor)
                            } else {
                                Text("\(position)")
                                    .foregroundStyle(.secondary)
                                    .monospacedDigit()
                            }
                        }
                        .font(.subheadline)
                        .frame(width: 26, alignment: .trailing)
                    }
                    if showCover {
                        Cover(album: item.song.album, radius: 6, pixelSize: 160)
                            .frame(width: 44, height: 44)
                            .overlay {
                                if isCurrent && showTrackPosition == nil {
                                    RoundedRectangle(cornerRadius: 6)
                                        .fill(.black.opacity(0.42))
                                    PlayingIndicator(isPlaying: music.queue.isPlaying, size: 14)
                                        .foregroundStyle(.white)
                                }
                            }
                    }
                    VStack(alignment: .leading, spacing: 2) {
                        Text(item.song.title)
                            .fontWeight(isCurrent ? .semibold : .regular)
                            .foregroundStyle(isCurrent ? Color.accentColor : .primary)
                        Text(subtitle)
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                    }
                    .lineLimit(1)
                    Spacer(minLength: 0)
                    if music.favorites.contains(item.song.id) {
                        Image(systemName: "heart.fill")
                            .font(.caption)
                            .foregroundStyle(Color.accentColor)
                    }
                    Text(PlaybackTimeFormatter.format(item.song.duration))
                        .font(.subheadline.monospacedDigit())
                        .foregroundStyle(.secondary)
                }
                .frame(minHeight: 44)
                .contentShape(.rect)
            }
            .buttonStyle(.plain)
            .accessibilityValue(isCurrent ? (music.queue.isPlaying ? "Now playing" : "Current song, paused") : "")

            Menu {
                offlineSongActions
            } label: {
                Image(systemName: "ellipsis")
                    .frame(width: 32, height: 40)
            }
            .menuStyle(.borderlessButton)
            .menuIndicator(.hidden)
            .fixedSize()
            .accessibilityLabel("More options for \(item.song.title)")
        }
        .contextMenu { offlineSongActions }
        .swipeActions(edge: .leading) {
            Button("Play Next", systemImage: "text.line.first.and.arrowtriangle.forward") {
                music.enqueueDownloaded([item.song], next: true, scope: scope)
            }
            .tint(.orange)
            Button("Play Later", systemImage: "text.line.last.and.arrowtriangle.forward") {
                music.enqueueDownloaded([item.song], next: false, scope: scope)
            }
            .tint(.blue)
        }
        .swipeActions {
            FavoriteButton(song: item.song).tint(.accentColor)
            RemoveOfflineDownload(song: item.song)
        }
    }

    @ViewBuilder
    private var offlineSongActions: some View {
        FavoriteButton(song: item.song)
        QueueActions(songs: [item.song], downloadsOnly: true)
        Divider()
        NavigationLink {
            TrackInfoView(song: item.song)
        } label: {
            Label("Track Info", systemImage: "info.circle")
        }
        if let albumItem = snapshot.albumItemsByID[item.song.album.id] {
            NavigationLink {
                OfflineAlbumDetailView(item: albumItem, snapshot: snapshot)
            } label: {
                Label("Go to Album", systemImage: "square.stack")
            }
        }
        Divider()
        RemoveOfflineDownload(song: item.song)
    }
}
