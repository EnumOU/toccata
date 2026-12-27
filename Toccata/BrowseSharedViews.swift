import SwiftUI
import ToccataCore

// MARK: - MusicModel Browse Adapters

extension MusicModel {
    /// Captures a value-type metadata snapshot for off-main-actor sorting, indexing, and search.
    func makeBrowseMetadataSnapshot() -> BrowseMetadataSnapshot {
        var metadata = browseMetadata
        metadata.favoriteSongIDs = favorites
        return metadata
    }
}

extension Color {
    // The dark appearance uses a brighter coral than the light appearance.
    static func onAccent(in scheme: ColorScheme) -> Color {
        scheme == .dark ? .black : .white
    }
}

struct GalleryTileTitle: View {
    @Environment(\.dynamicTypeSize) private var typeSize
    @Environment(MusicModel.self) private var music
    let title: String
    let isCurrent: Bool

    var body: some View {
        HStack(spacing: 4) {
            if isCurrent {
                PlayingIndicator(isPlaying: music.queue.isPlaying, size: 12)
                    .accessibilityHidden(true)
            }
            Text(title)
                .lineLimit(typeSize.isAccessibilitySize ? 2 : 1, reservesSpace: typeSize.isAccessibilitySize)
                .multilineTextAlignment(.leading)
        }
        .font(.subheadline.weight(.medium))
        .foregroundStyle(isCurrent ? Color.accentColor : .primary)
    }
}

/// Compact Library categories share a single menu. Sidebar destinations keep
/// their independent toolbar items, as do views without a favorites filter.
struct BrowseOptionsToolbar<SortMenu: View>: ToolbarContent {
    let hasItems: Bool
    var list: Binding<Bool>?
    var favoritesOnly: Binding<Bool>?
    @ViewBuilder var sortMenu: () -> SortMenu

    var body: some ToolbarContent {
        if let favoritesOnly {
            ToolbarItem {
                Menu("View Options", systemImage: "line.3.horizontal.decrease") {
                    if let list {
                        Picker("View Options", selection: list) {
                            Label("Grid View", systemImage: "square.grid.2x2").tag(false)
                            Label("List View", systemImage: "list.bullet").tag(true)
                        }
                        .pickerStyle(.inline)
                        Divider()
                    }
                    sortMenu()
                    Toggle("Favorites Only", systemImage: "heart", isOn: favoritesOnly)
                }
                .tint(favoritesOnly.wrappedValue ? .accentColor : nil)
            }
        } else if hasItems {
            ToolbarItem { sortMenu() }
            if let list {
                ToolbarItem {
                    Button(list.wrappedValue ? String(localized: "Grid View") : String(localized: "List View"),
                           systemImage: list.wrappedValue ? "square.grid.2x2" : "list.bullet") {
                        list.wrappedValue.toggle()
                    }
                }
            }
        }
    }
}

// MARK: - Reusable Play / Shuffle Header

struct ShuffleAlbumsButton: View {
    @Environment(MusicModel.self) private var music

    let albums: [Album]
    var source: RecentPlaybackSource? = nil
    var downloadsOnly = false

    var body: some View {
        Button {
            music.shuffleAlbums(albums, source: source, downloadsOnly: downloadsOnly)
        } label: {
            Label("Shuffle Albums", systemImage: "square.stack")
            if downloadsOnly || music.isOffline {
                Text("Downloaded tracks only")
            }
        }
        .disabled(music.signingOut || !music.albumShuffle(downloadsOnly: downloadsOnly).isAvailable(in: albums))
    }
}

struct BrowsePlayShuffleHeader: View {
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize

    let songCount: Int
    var secondarySummary: String?
    var stackVertically: Bool? = nil
    let onPlay: () -> Void
    let onShuffle: () -> Void
    var shuffleAlbums: ShuffleAlbumsButton? = nil

    @State private var containerWidth: CGFloat = 0

    private var shouldStackButtons: Bool {
        stackVertically ?? GalleryLayoutPolicy.shouldStackActionButtons(
            availableWidth: containerWidth,
            isAccessibilityTextSize: dynamicTypeSize.isAccessibilitySize
        )
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Group {
                if shouldStackButtons {
                    VStack(spacing: 10) {
                        playButton
                        shuffleButton
                    }
                } else {
                    HStack(spacing: 12) {
                        playButton
                        shuffleButton
                    }
                }
            }
            .fixedSize(horizontal: false, vertical: true)
            .playbackActionStyle()

            if let secondarySummary, !secondarySummary.isEmpty {
                Text(secondarySummary)
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .padding(.vertical, 6)
        .onGeometryChange(for: CGFloat.self) { proxy in
            proxy.size.width
        } action: { newWidth in
            if abs(newWidth - containerWidth) > 1 {
                containerWidth = newWidth
            }
        }
    }

    private var playButton: some View {
        Button(action: onPlay) {
            Label("Play", systemImage: "play.fill")
                .frame(maxWidth: .infinity)
        }
        .modifier(PrimaryPlaybackAction())
        .disabled(songCount == 0)
    }

    @ViewBuilder private var shuffleButton: some View {
        if let shuffleAlbums {
            // Menus with a primary action require a long press on iOS. Keep the
            // menu independently tappable, just like Quick Shuffle on Home.
            #if os(iOS)
            HStack(spacing: 0) {
                Button(action: onShuffle) {
                    shuffleLabel
                        .padding(.leading, 8)
                        .frame(minHeight: 50, maxHeight: .infinity)
                        .contentShape(.rect)
                }
                Divider().frame(height: 20)
                Menu {
                    shuffleOptions(shuffleAlbums)
                } label: {
                    Label("Quick Shuffle", systemImage: "chevron.down")
                        .labelStyle(.iconOnly)
                        .font(.subheadline.weight(.semibold))
                        .frame(width: 44)
                        .frame(minHeight: 50, maxHeight: .infinity)
                        .contentShape(.rect)
                }
                .menuIndicator(.hidden)
            }
            .buttonStyle(.plain)
            .foregroundStyle(.primary)
            .background(.quaternary, in: .capsule)
            .disabled(songCount == 0)
            #else
            Menu {
                shuffleOptions(shuffleAlbums)
            } label: {
                shuffleLabel
            } primaryAction: {
                onShuffle()
            }
            .menuStyle(.button)
            .buttonSizing(.flexible)
            .disabled(songCount == 0)
            #endif
        } else {
            Button(action: onShuffle) { shuffleLabel }
                .disabled(songCount == 0)
        }
    }

    private var shuffleLabel: some View {
        Label("Shuffle", systemImage: "shuffle")
            .frame(maxWidth: .infinity)
    }

    @ViewBuilder
    private func shuffleOptions(_ albums: ShuffleAlbumsButton) -> some View {
        Button("Shuffle Songs", systemImage: "shuffle", action: onShuffle)
        albums
    }
}

// MARK: - Reusable Sort + Direction Toolbar Menu

struct BrowseSortMenu<Option: CaseIterable & Identifiable & Hashable & RawRepresentable>: View where Option.RawValue == String {
    let title: String
    @Binding var selection: Option
    @Binding var direction: BrowseSortDirection
    var optionLabel: ((Option) -> String)?
    var defaultDirection: (Option) -> BrowseSortDirection
    var allowsDirectionToggle: ((Option) -> Bool)?

    var body: some View {
        Menu(title, systemImage: "arrow.up.arrow.down") {
            ForEach(Array(Option.allCases)) { option in
                Button {
                    if selection == option {
                        if allowsDirectionToggle?(option) ?? true {
                            direction = direction.toggled
                        }
                    } else {
                        selection = option
                        direction = defaultDirection(option)
                    }
                } label: {
                    let label = optionLabel?(option) ?? BrowseMetadataFormatter.sortLabel(option.rawValue)
                    if selection == option {
                        if allowsDirectionToggle?(option) ?? true {
                            Label(label, systemImage: direction.symbolName)
                        } else {
                            Label(label, systemImage: "checkmark")
                        }
                    } else {
                        Text(label)
                    }
                }
            }
            if allowsDirectionToggle?(selection) ?? true {
                Divider()
                Button {
                    direction = direction.toggled
                } label: {
                    Label(
                        direction == .ascending ? String(localized: "Sort Descending") : String(localized: "Sort Ascending"),
                        systemImage: direction.toggled.symbolName
                    )
                }
            }
        }
    }
}

// MARK: - Indexed Library Browsing

struct BrowseList<Item: Identifiable & Sendable, Header: View, Row: View>: View {
    let indexed: BrowseIndexedList<Item>
    var footer: String?
    @ViewBuilder let header: () -> Header
    @ViewBuilder let row: (Item) -> Row

    var body: some View {
        BrowseIndexContainer(indexed: indexed, hasSectionHeaders: true) {
            List {
                header()
                if indexed.sections.count > 1 {
                    ForEach(indexed.sections) { section in
                        Section {
                            ForEach(section.items, content: row)
                        } header: {
                            Text(section.letter)
                                .font(.subheadline.bold())
                        }
                    }
                } else {
                    ForEach(indexed.items, content: row)
                }
                if let footer { BrowseCountLabel(summary: footer).listRowSeparator(.hidden) }
            }
            .listStyle(.plain)
        }
    }
}

struct BrowseGrid<Item: Identifiable & Sendable, Header: View, Tile: View>: View {
    let indexed: BrowseIndexedList<Item>
    var minimumWidth: CGFloat = 135
    var maximumWidth: CGFloat = 230
    var horizontalPadding: CGFloat = 20
    var footer: String?
    @ViewBuilder let header: () -> Header
    @ViewBuilder let tile: (Item) -> Tile

    var body: some View {
        BrowseIndexContainer(indexed: indexed, hasSectionHeaders: false) {
            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    header()
                    LazyVGrid(
                        columns: [GridItem(.adaptive(minimum: minimumWidth, maximum: maximumWidth), spacing: 16)],
                        alignment: .leading,
                        spacing: 20
                    ) {
                        ForEach(indexed.items, content: tile)
                    }
                    if let footer { BrowseCountLabel(summary: footer) }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, horizontalPadding)
                .padding(.vertical, 12)
            }
        }
    }
}

private struct BrowseCountLabel: View {
    let summary: String

    var body: some View {
        Text(summary)
            .font(.footnote)
            .foregroundStyle(.secondary)
            .frame(maxWidth: .infinity)
            .padding(.vertical, 8)
    }
}

private struct BrowseIndexContainer<Item: Identifiable & Sendable, Content: View>: View {
    let indexed: BrowseIndexedList<Item>
    let hasSectionHeaders: Bool
    @ViewBuilder let content: () -> Content

    var body: some View {
        ScrollViewReader { proxy in
            HStack(spacing: 0) {
                content()
                    .frame(maxWidth: .infinity)
                if indexed.sections.count > 1 {
                    BrowseLetterIndexBar(letters: indexed.indexTitles) { letter in
                        #if os(macOS)
                        // Mac lists pin the section header over a row scrolled to the top.
                        if hasSectionHeaders {
                            proxy.scrollTo(letter, anchor: .top)
                            return
                        }
                        #endif
                        if let index = indexed.firstItemIndex(for: letter) {
                            proxy.scrollTo(indexed.items[index].id, anchor: .top)
                        }
                    }
                }
            }
        }
    }
}

private struct BrowseLetterIndexBar: View {
    let letters: [String]
    let onSelect: (String) -> Void

    @State private var hoveredLetter: String?
    @GestureState private var draggedLetter: String?

    #if os(iOS)
    private let width: CGFloat = 36
    private let fontSize: CGFloat = 13
    #else
    private let width: CGFloat = 26
    private let fontSize: CGFloat = 11
    #endif

    var body: some View {
        GeometryReader { proxy in
            let height = proxy.size.height / CGFloat(letters.count)
            VStack(spacing: 0) {
                ForEach(letters, id: \.self) { letter in
                    Button {
                        onSelect(letter)
                    } label: {
                        Text(letter)
                            .font(.system(size: min(fontSize, height * 0.76), weight: .semibold))
                            .foregroundStyle(Color.accentColor)
                            .frame(maxWidth: .infinity)
                            .frame(height: height)
                            .background {
                                if (draggedLetter ?? hoveredLetter) == letter {
                                    Circle().fill(Color.accentColor.opacity(0.16))
                                }
                            }
                            .contentShape(.rect)
                    }
                    .buttonStyle(.plain)
                    .onHover { hovering in
                        hoveredLetter = hovering ? letter : nil
                    }
                    .accessibilityLabel(letter == "#" ? Text("Jump to numbers and symbols") : Text("Jump to \(letter)"))
                }
            }
            .contentShape(.rect)
            .highPriorityGesture(
                DragGesture(minimumDistance: 3)
                    .updating($draggedLetter) { value, selection, _ in
                        selection = letter(at: value.location.y, rowHeight: height)
                    }
                    .onEnded { value in
                        // A quick drag can finish before SwiftUI renders its last update.
                        if let target = letter(at: value.location.y, rowHeight: height) {
                            onSelect(target)
                        }
                    }
            )
            .onChange(of: draggedLetter) {
                if let draggedLetter { onSelect(draggedLetter) }
            }
            #if os(iOS)
            .sensoryFeedback(.selection, trigger: draggedLetter) { _, letter in letter != nil }
            .overlay(alignment: .leading) {
                if let draggedLetter {
                    Text(draggedLetter)
                        .font(.title.bold())
                        .lineLimit(1)
                        .minimumScaleFactor(0.5)
                        .frame(width: 56, height: 56)
                        .background(.regularMaterial, in: .circle)
                        .offset(x: -72)
                        .allowsHitTesting(false)
                        .accessibilityHidden(true)
                }
            }
            #endif
        }
        .frame(width: width)
        .frame(maxHeight: CGFloat(letters.count) * 24)
        .padding(.vertical, 8)
    }

    private func letter(at y: CGFloat, rowHeight: CGFloat) -> String? {
        guard rowHeight > 0, !letters.isEmpty else { return nil }
        return letters[min(letters.count - 1, max(0, Int(y / rowHeight)))]
    }
}

// MARK: - Occurrence-Aware Song Row

struct BrowseSongRow: View {
    @Environment(MusicModel.self) private var music
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @ScaledMetric(relativeTo: .body) private var artworkSize = 44.0
    @ScaledMetric(relativeTo: .subheadline) private var positionWidth = 26.0

    let item: BrowseSongItem
    var showTrackPosition: Int? = nil
    var contextualDetail: String? = nil
    let onPlay: () -> Void

    private var isCurrent: Bool {
        NowPlayingMatcher.isCurrentSong(item.song, queueCurrent: music.queue.current)
    }

    private var isAccessibilityLayout: Bool {
        dynamicTypeSize.isAccessibilitySize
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
        let coverEdge = min(60, max(44, artworkSize))
        let numberWidth = min(46, max(26, positionWidth))

        HStack(spacing: 10) {
            Button(action: onPlay) {
                HStack(alignment: isAccessibilityLayout ? .top : .center, spacing: 12) {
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
                        .frame(width: numberWidth, alignment: .trailing)
                    }
                    Cover(album: item.song.album, radius: 6, pixelSize: 160)
                        .frame(width: coverEdge, height: coverEdge)
                        .overlay {
                            if isCurrent && showTrackPosition == nil {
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
                            .lineLimit(isAccessibilityLayout ? 3 : 1)
                        Text(subtitle)
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                            .lineLimit(isAccessibilityLayout ? 2 : 1)
                        if isAccessibilityLayout {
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
                    if !isAccessibilityLayout {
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
                .padding(.vertical, isAccessibilityLayout ? 4 : 0)
                .frame(minHeight: 44)
                .contentShape(.rect)
            }
            .buttonStyle(.plain)
            .accessibilityValue(isCurrent ? (music.queue.isPlaying ? String(localized: "Now playing") : String(localized: "Current song, paused")) : "")

            Menu {
                BrowseSongContextMenu(song: item.song, onPlay: onPlay)
            } label: {
                Image(systemName: "ellipsis")
                    .frame(width: 44, height: 44)
            }
            .menuStyle(.borderlessButton)
            .menuIndicator(.hidden)
            .fixedSize()
            .accessibilityLabel("More options for \(item.song.title)")
        }
        .contextMenu { BrowseSongContextMenu(song: item.song, onPlay: onPlay) }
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
        .swipeActions {
            FavoriteButton(song: item.song).tint(.accentColor)
        }
    }
}

struct BrowseSongContextMenu: View {
    @Environment(MusicModel.self) private var music
    @Environment(GalleryWindowSession.self) private var windowSession: GalleryWindowSession?

    let song: Song
    var showAlbum: Bool = true
    var onPlay: (() -> Void)? = nil
    var onShowInfo: (() -> Void)? = nil

    var body: some View {
        let resolvedAlbum = music.resolveAlbum(for: song)
        if let onPlay {
            Button("Play Now", systemImage: "play.fill", action: onPlay)
            Divider()
        }
        FavoriteButton(song: song)
        SongLibraryActions(song: song)
        QueueActions(songs: [song])
        Divider()
        if let onShowInfo {
            Button("Track Info", systemImage: "info.circle", action: onShowInfo)
        } else if let windowSession {
            Button("Track Info", systemImage: "info.circle") {
                windowSession.inspectSong(song)
            }
        } else {
            NavigationLink {
                TrackInfoView(song: song)
            } label: {
                Label("Track Info", systemImage: "info.circle")
            }
        }
        if showAlbum {
            if let windowSession {
                Button("Go to Album", systemImage: "square.stack") {
                    windowSession.openAlbum(resolvedAlbum)
                }
            } else {
                NavigationLink {
                    AlbumView(album: resolvedAlbum)
                } label: {
                    Label("Go to Album", systemImage: "square.stack")
                }
            }
        }
        if let windowSession {
            Button("Go to Artist", systemImage: "music.mic") {
                windowSession.openArtist(song.artist, fallbackAlbum: resolvedAlbum)
            }
        } else {
            NavigationLink {
                ArtistView(artist: song.artist, fallbackAlbum: resolvedAlbum)
            } label: {
                Label("Go to Artist", systemImage: "music.mic")
            }
        }
        DownloadButton(album: resolvedAlbum)
    }
}

// MARK: - Shared Row & Tile Components (Album, Artist, Collection Collage)

struct BrowseAlbumTile: View {
    @Environment(MusicModel.self) private var music
    @Environment(GalleryWindowSession.self) private var windowSession: GalleryWindowSession?
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize

    let album: Album

    private var isCurrent: Bool {
        NowPlayingMatcher.isCurrentAlbum(album, queueCurrent: music.queue.current)
    }

    private var lineLimit: Int {
        dynamicTypeSize.isAccessibilitySize ? 2 : 1
    }

    var body: some View {
        Group {
            if windowSession != nil {
                NavigationLink(value: GalleryNavigationRoute.album(id: album.id)) {
                    tileLabel
                }
            } else {
                NavigationLink {
                    AlbumView(album: album)
                } label: {
                    tileLabel
                }
            }
        }
        .buttonStyle(.plain)
        .accessibilityValue(isCurrent ? (music.queue.isPlaying ? String(localized: "Now playing") : String(localized: "Current album, paused")) : "")
        .contextMenu {
            if let windowSession {
                Button("Open Album", systemImage: "square.stack") {
                    windowSession.openAlbum(album)
                }
                Divider()
            }
            AlbumActions(album: album)
            if let windowSession {
                Divider()
                Button("Go to Artist", systemImage: "music.mic") {
                    windowSession.openArtist(album.artist, fallbackAlbum: album)
                }
            }
        }
    }

    private var tileLabel: some View {
        VStack(alignment: .leading, spacing: 0) {
            Cover(album: album, pixelSize: 360)
                .overlay(alignment: .topTrailing) { ListenLaterBadge(album: album) }
                .padding(.bottom, 8)
            GalleryTileTitle(title: album.title, isCurrent: isCurrent)
                .lineLimit(lineLimit)
            Text(album.artist)
                .font(.subheadline)
                .foregroundStyle(.secondary)
                .lineLimit(lineLimit)
        }
        .multilineTextAlignment(.leading)
        .minimumScaleFactor(dynamicTypeSize.isAccessibilitySize ? 1 : 0.86)
        .contentShape(.rect)
    }
}

struct BrowseAlbumRow: View {
    @Environment(MusicModel.self) private var music
    @Environment(GalleryWindowSession.self) private var windowSession: GalleryWindowSession?
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @ScaledMetric(relativeTo: .body) private var coverSize = 56.0

    let album: Album

    private var isCurrent: Bool {
        NowPlayingMatcher.isCurrentAlbum(album, queueCurrent: music.queue.current)
    }

    private var subtitle: String {
        let year = album.year.trimmingCharacters(in: .whitespacesAndNewlines)
        return year.isEmpty ? album.artist : "\(album.artist) · \(year)"
    }

    var body: some View {
        Group {
            if windowSession != nil {
                NavigationLink(value: GalleryNavigationRoute.album(id: album.id)) {
                    rowLabel
                }
            } else {
                NavigationLink {
                    AlbumView(album: album)
                } label: {
                    rowLabel
                }
            }
        }
        .accessibilityValue(isCurrent ? (music.queue.isPlaying ? String(localized: "Now playing") : String(localized: "Current album, paused")) : "")
        .contextMenu {
            if let windowSession {
                Button("Open Album", systemImage: "square.stack") {
                    windowSession.openAlbum(album)
                }
                Divider()
            }
            Button("Play Album", systemImage: "play.fill") {
                music.play(album.songs, from: 0, shuffled: false, source: .album(album.id))
            }
            Button("Shuffle Album", systemImage: "shuffle") {
                music.play(album.songs, from: 0, shuffled: true, source: .album(album.id))
            }
            Divider()
            QueueActions(songs: album.songs)
            Divider()
            if let windowSession {
                Button("Go to Artist", systemImage: "music.mic") {
                    windowSession.openArtist(album.artist, fallbackAlbum: album)
                }
            }
            AlbumLibraryActions(album: album)
            DownloadButton(album: album)
        }
    }

    private var rowLabel: some View {
        let edge = min(74, max(52, coverSize))
        let isAccessible = dynamicTypeSize.isAccessibilitySize

        return HStack(alignment: isAccessible ? .top : .center, spacing: 12) {
            Cover(album: album, radius: 7, pixelSize: 160)
                .frame(width: edge, height: edge)
                .overlay {
                    if isCurrent {
                        RoundedRectangle(cornerRadius: 7)
                            .fill(.black.opacity(0.4))
                        PlayingIndicator(isPlaying: music.queue.isPlaying, size: 15)
                            .foregroundStyle(.white)
                    }
                }
                .overlay(alignment: .topTrailing) { ListenLaterBadge(album: album, compact: true) }
            VStack(alignment: .leading, spacing: 3) {
                Text(album.title)
                    .fontWeight(isCurrent ? .semibold : .regular)
                    .foregroundStyle(isCurrent ? Color.accentColor : .primary)
                    .lineLimit(isAccessible ? 2 : 1)
                Text(subtitle)
                    .foregroundStyle(.secondary)
                    .font(.subheadline)
                    .lineLimit(isAccessible ? 2 : 1)
            }
        }
        .padding(.vertical, 3)
    }
}

struct BrowseArtistRow: View {
    @Environment(MusicModel.self) private var music
    @Environment(GalleryWindowSession.self) private var windowSession: GalleryWindowSession?
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @ScaledMetric(relativeTo: .body) private var avatarSize = 48.0

    let artist: BrowseArtistItem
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
        Group {
            if windowSession != nil {
                NavigationLink(
                    value: GalleryNavigationRoute.artist(
                        name: artist.name,
                        fallbackAlbumID: artist.albums.first?.id
                    )
                ) {
                    rowLabel
                }
            } else {
                NavigationLink {
                    ArtistView(artist: artist.name, fallbackAlbum: artist.albums.first)
                } label: {
                    rowLabel
                }
            }
        }
        .accessibilityValue(isCurrent ? (music.queue.isPlaying ? "Now playing" : "Current artist, paused") : "")
        .contextMenu {
            if let windowSession {
                Button("Open Artist", systemImage: "music.mic") {
                    windowSession.openArtist(artist.name, fallbackAlbum: artist.albums.first)
                }
                Divider()
            }
            ArtistFavoriteAction(artist: artist.name)
            if !artist.songs.isEmpty {
                Button("Play Artist", systemImage: "play.fill") {
                    music.play(artist.songs, from: 0, shuffled: false, source: .artist(artist.name))
                }
                Button("Shuffle Artist", systemImage: "shuffle") {
                    music.play(artist.songs, from: 0, shuffled: true, source: .artist(artist.name))
                }
                ShuffleAlbumsButton(albums: artist.albums, source: .artist(artist.name))
            }
            if !artist.topSongs.isEmpty {
                Divider()
                Button("Play Top Tracks", systemImage: "flame.fill") {
                    music.play(artist.topSongs, from: 0, shuffled: false, source: .artist(artist.name))
                }
                Button("Shuffle Top Tracks", systemImage: "shuffle") {
                    music.play(artist.topSongs, from: 0, shuffled: true, source: .artist(artist.name))
                }
                Button("Top Tracks Next", systemImage: "text.line.first.and.arrowtriangle.forward") {
                    music.queue.enqueue(artist.topSongs, next: true)
                }
                Button("Top Tracks Later", systemImage: "text.line.last.and.arrowtriangle.forward") {
                    music.queue.enqueue(artist.topSongs, next: false)
                }
            }
            if !artist.songs.isEmpty {
                Divider()
                QueueActions(songs: artist.songs)
            }
        }
    }

    private var rowLabel: some View {
        let edge = min(66, max(44, avatarSize))
        let isAccessible = dynamicTypeSize.isAccessibilitySize

        return HStack(alignment: isAccessible ? .top : .center, spacing: 14) {
            if let leadAlbum = artist.albums.first ?? artist.songs.first?.album {
                Cover(album: leadAlbum, radius: edge / 2, pixelSize: 160)
                    .frame(width: edge, height: edge)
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
                    .frame(width: edge, height: edge)
                    .overlay {
                        Image(systemName: "music.mic")
                            .foregroundStyle(.secondary)
                    }
            }
            VStack(alignment: .leading, spacing: 2) {
                Text(artist.name)
                    .fontWeight(isCurrent ? .semibold : .regular)
                    .foregroundStyle(isCurrent ? Color.accentColor : .primary)
                    .lineLimit(isAccessible ? 2 : 1)
                Text(subtitle)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(isAccessible ? 2 : 1)
            }
            Spacer(minLength: 0)
            if music.browseMetadata.syncedArtist(named: artist.name)?.isFavorite == true {
                Image(systemName: "heart.fill")
                    .font(.caption)
                    .foregroundStyle(Color.accentColor)
            }
        }
        .padding(.vertical, 3)
    }
}

struct BrowseCollectionArtwork: View {
    let albums: [Album]
    var radius: CGFloat = 10
    var pixelSize: Int = 200

    var body: some View {
        let preview = Array(albums.prefix(4))
        Group {
            if preview.isEmpty {
                RoundedRectangle(cornerRadius: radius)
                    .fill(.secondary.opacity(0.16))
                    .overlay {
                        Image(systemName: "rectangle.stack")
                            .font(.title3)
                            .foregroundStyle(.secondary)
                    }
            } else if preview.count == 1 {
                Cover(album: preview[0], radius: radius, pixelSize: pixelSize)
            } else {
                Color.clear
                    .aspectRatio(1, contentMode: .fit)
                    .overlay {
                        Grid(horizontalSpacing: 1.5, verticalSpacing: 1.5) {
                            GridRow {
                                CoverArtworkFill(album: preview[0], pixelSize: pixelSize / 2)
                                    .clipped()
                                CoverArtworkFill(album: preview[1], pixelSize: pixelSize / 2)
                                    .clipped()
                            }
                            GridRow {
                                CoverArtworkFill(album: preview[preview.count > 2 ? 2 : 1], pixelSize: pixelSize / 2)
                                    .clipped()
                                CoverArtworkFill(album: preview[preview.count > 3 ? 3 : 0], pixelSize: pixelSize / 2)
                                    .clipped()
                            }
                        }
                    }
                    .clipShape(.rect(cornerRadius: radius))
                    .overlay {
                        RoundedRectangle(cornerRadius: radius)
                            .strokeBorder(.primary.opacity(0.08), lineWidth: 0.5)
                    }
            }
        }
        .aspectRatio(1, contentMode: .fit)
        .accessibilityHidden(true)
    }
}

// MARK: - Formatting Helpers

enum BrowseMetadataFormatter {
    static func sortLabel(_ rawValue: String) -> String {
        switch rawValue {
        case "Title": String(localized: "Title")
        case "Artist": String(localized: "Artist")
        case "Album": String(localized: "Album")
        case "Release Date": String(localized: "Release Date")
        case "Recently Added": String(localized: "Recently Added")
        case "Most Played": String(localized: "Most Played")
        case "Recently Played": String(localized: "Recently Played")
        case "Duration": String(localized: "Duration")
        case "Playlist Order": String(localized: "Playlist Order")
        case "Default Order": String(localized: "Default Order")
        case "Name": String(localized: "Name")
        case "Most Albums": String(localized: "Most Albums")
        case "Most Songs": String(localized: "Most Songs")
        default: rawValue
        }
    }

    static func songCount(_ count: Int) -> String {
        MetadataCountFormatter.songs(count)
    }

    static func albumCount(_ count: Int) -> String {
        MetadataCountFormatter.albums(count)
    }

    static func playCount(_ count: Int) -> String {
        count == 1 ? String(localized: "1 play") : String(localized: "\(count) plays")
    }

    static func contextualDetail(for item: BrowseSongItem, sort: BrowseSongSort) -> String? {
        switch sort {
        case .playCount:
            return playCount(item.playCount)
        case .releaseDate:
            if let year = item.releaseYear { return String(year) }
            return nil
        case .lastPlayed:
            if let date = item.lastPlayedDate {
                return shortDate(date)
            }
            return String(localized: "Unplayed")
        case .dateAdded:
            if let date = item.dateCreated {
                return String(localized: "Added \(shortDate(date))")
            }
            return nil
        default:
            return nil
        }
    }

    static func contextualDetail(for item: BrowseSongItem, sort: BrowsePlaylistTrackSort) -> String? {
        switch sort {
        case .playCount:
            return playCount(item.playCount)
        case .releaseDate:
            if let year = item.releaseYear { return String(year) }
            return nil
        case .lastPlayed:
            if let date = item.lastPlayedDate {
                return shortDate(date)
            }
            return String(localized: "Unplayed")
        default:
            return nil
        }
    }

    static func durationSummary(_ seconds: Double) -> String {
        guard seconds > 0, seconds.isFinite else { return "" }
        let totalMinutes = Int((seconds / 60.0).rounded())
        if totalMinutes < 1 { return String(localized: "< 1 min") }
        let hours = totalMinutes / 60
        let mins = totalMinutes % 60
        if hours > 0 {
            return mins == 0 ? String(localized: "\(hours) hr") : String(localized: "\(hours) hr \(mins) min")
        }
        return String(localized: "\(mins) min")
    }

    private static func shortDate(_ iso: String) -> String {
        if let ts = BrowseDateParser.parseTimestamp(iso) {
            return Date(timeIntervalSince1970: ts).formatted(date: .abbreviated, time: .omitted)
        }
        return String(iso.prefix(10))
    }
}
