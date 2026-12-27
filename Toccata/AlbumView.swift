import SwiftUI
import ToccataCore

struct AlbumView: View {
    @Environment(MusicModel.self) private var music
    @AppStorage(AlbumMetadataPreferences.groupClassicalMovementsKey)
    private var groupClassicalMovements = AlbumMetadataPreferences.defaultGroupClassicalMovements

    let album: Album

    // Parsing movement titles depends on album metadata and the preference,
    // independently of the playback and layout changes observed by the content.
    var body: some View {
        AlbumDetailContent(
            groupClassicalMovements: $groupClassicalMovements,
            album: album,
            model: music.albumPresentation(for: album, groupClassicalMovements: groupClassicalMovements)
        )
        .modifier(DetailPlaybackModifier())
    }
}

private struct AlbumDetailContent: View {
    @Environment(\.detailCurrentSong) private var currentSong
    @Environment(\.detailIsPlaying) private var isPlaying
    @Environment(MusicModel.self) private var music
    @Environment(GalleryWindowSession.self) private var windowSession: GalleryWindowSession?
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @Binding var groupClassicalMovements: Bool

    @State private var artworkPalette: (id: String, palette: AlbumArtworkColorPalette)?
    @State private var inspectedSong: Song?
    @State private var headerVisible = true
    @State private var mixError: String?
    @State private var containerWidth: CGFloat = 0

    let album: Album
    let model: AlbumPresentation

    private var mixSeed: InstantMixSeed? {
        guard music.canStartInstantMix else { return nil }
        let eligibleIDs = music.eligibleSongIDs
        let songs = album.songs.filter { eligibleIDs.contains($0.id) }
        guard !songs.isEmpty else { return nil }
        return .forAlbum(album, eligibleSongs: songs)
    }

    private var isCurrentAlbum: Bool {
        NowPlayingMatcher.isCurrentAlbum(album, queueCurrent: currentSong)
    }

    private var currentAlbumAccessibilityValue: String {
        guard isCurrentAlbum else { return "" }
        return isPlaying ? String(localized: "Now playing") : String(localized: "Current album, paused")
    }

    private var imageTag: String? {
        music.primaryImageTag(for: album.id)
    }

    private var artworkTaskID: String {
        [
            layoutMetrics.headerStyle == .sideBySide ? "wide" : "stacked",
            album.id, imageTag ?? "", album.tracks.first?.jellyfinID ?? "",
            music.accountGeneration.uuidString, music.libraryRevision.uuidString,
            AlbumArtworkStore.shared.cacheRevision.uuidString
        ].joined(separator: "|")
    }

    private var resolvedPalette: AlbumArtworkColorPalette? {
        guard let artworkPalette, artworkPalette.id == artworkTaskID else { return nil }
        return artworkPalette.palette
    }

    private var layoutMetrics: GalleryDetailLayoutMetrics {
        GalleryLayoutPolicy.albumLayout(
            availableWidth: containerWidth,
            isAccessibilityTextSize: dynamicTypeSize.isAccessibilitySize
        )
    }

    var body: some View {
        let layout = layoutMetrics

        List {
            headerSection(model, layout: layout)
                #if os(iOS)
                .onScrollVisibilityChange(threshold: 0.1) { headerVisible = $0 }
                #endif
                .listRowInsets(EdgeInsets())
                .listRowSeparator(.hidden)
                .listRowBackground(Color.clear)

            if let description = model.description {
                ExpandableDescriptionView(text: description)
                    .padding(.vertical, 6)
                    .listRowSeparator(.hidden)
            }

            if model.showsDiscHeaders {
                ForEach(model.discSections) { disc in
                    Section {
                        discContentRows(disc.content, orderedSongs: model.orderedSongs, layout: layout)
                    } header: {
                        discHeader(disc, orderedSongs: model.orderedSongs, layout: layout)
                    }
                }
            } else if let onlyDisc = model.discSections.first {
                discContentRows(onlyDisc.content, orderedSongs: model.orderedSongs, layout: layout)
            }

            footerSection(model, layout: layout)
                .listRowSeparator(.hidden)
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
        .navigationTitle(headerVisible ? "" : album.title)
        .navigationBarTitleDisplayMode(.inline)
        #else
        .navigationTitle(album.title)
        #endif
        .instantMixFeedback(error: $mixError)
        .sheet(item: $inspectedSong) { song in
            TrackInfoSheet(song: song)
        }
        .toolbar {
            ToolbarItem {
                DownloadButton(album: album)
            }
            ToolbarItem {
                Menu("Album Actions", systemImage: "ellipsis") {
                    QueueActions(songs: model.orderedSongs)
                    if let mixSeed {
                        StartInstantMixButton(seed: mixSeed, error: $mixError)
                    }
                    Divider()
                    AlbumLibraryActions(album: album)
                    if model.hasDetectableClassicalWorks {
                        Divider()
                        Toggle(isOn: $groupClassicalMovements) {
                            Label("Group Classical Movements", systemImage: "list.bullet.indent")
                        }
                    }
                }
            }
        }
        .task(id: artworkTaskID) { [artworkTaskID] in
            guard layout.headerStyle == .sideBySide else { return }
            let loaded = await AlbumArtworkStore.shared.loadImage(
                for: album.id,
                session: music.jellyfinSession,
                client: music.jellyfinClient,
                generation: music.accountGeneration,
                libraryRevision: music.libraryRevision,
                imageTag: imageTag,
                fallbackItemID: album.tracks.first?.jellyfinID,
                pixelSize: 600
            )
            guard !Task.isCancelled, let loaded else { return }
            let extracted = await AlbumArtworkStore.shared.loadPalette(
                for: album.id,
                image: loaded,
                session: music.jellyfinSession
            )
            guard !Task.isCancelled else { return }
            withAnimation(reduceMotion ? nil : .easeInOut(duration: 0.3)) {
                artworkPalette = extracted.map { (id: artworkTaskID, palette: $0) }
            }
        }
    }

    @ViewBuilder
    private func artistLink<Label: View>(@ViewBuilder label: () -> Label) -> some View {
        if let windowSession {
            Button {
                windowSession.openArtist(album.artist, fallbackAlbum: album)
            } label: { label() }
        } else {
            // Standalone album sheets own their navigation stack.
            NavigationLink {
                ArtistView(artist: album.artist, fallbackAlbum: album)
            } label: { label() }
        }
    }

    private func headerSection(_ model: AlbumPresentation, layout: GalleryDetailLayoutMetrics) -> some View {
        Group {
            if layout.headerStyle == .sideBySide {
                HStack(alignment: .center, spacing: 24) {
                    albumHeaderCover
                        .frame(width: layout.coverSize, height: layout.coverSize)

                    VStack(alignment: .leading, spacing: 10) {
                        VStack(alignment: .leading, spacing: 4) {
                            Text(album.title)
                                .font(.title.bold())
                                .accessibilityValue(currentAlbumAccessibilityValue)
                                .multilineTextAlignment(.leading)
                                .fixedSize(horizontal: false, vertical: true)
                            artistLink {
                                Text(album.artist)
                                    .font(.title3.weight(.medium))
                                    .foregroundStyle(Color.accentColor)
                                    .multilineTextAlignment(.leading)
                            }
                            .buttonStyle(.plain)
                            Text(model.headerSummary)
                                .font(.subheadline)
                                .foregroundStyle(.secondary)
                                .multilineTextAlignment(.leading)
                            if !model.genres.isEmpty {
                                Text(model.genres.prefix(4).joined(separator: " · "))
                                    .font(.caption.weight(.medium))
                                    .foregroundStyle(.secondary)
                                    .multilineTextAlignment(.leading)
                                    .lineLimit(layout.usesAccessibilityRowLayout ? 2 : 1)
                                    .padding(.top, 2)
                            }
                        }

                        PlayActions(
                            songs: model.orderedSongs,
                            source: .album(album.id),
                            stackVertically: layout.stacksActionButtons
                        )
                        .frame(maxWidth: layout.usesAccessibilityRowLayout ? nil : 340, alignment: .leading)
                        .padding(.top, 4)
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
            } else {
                VStack(spacing: 16) {
                    albumHeaderCover
                        .frame(maxWidth: layout.coverSize)
                    VStack(spacing: 4) {
                        Text(album.title)
                            .font(.title2.bold())
                            .accessibilityValue(currentAlbumAccessibilityValue)
                            .multilineTextAlignment(.center)
                            .fixedSize(horizontal: false, vertical: true)
                        artistLink {
                            HStack(spacing: 4) {
                                Text(album.artist)
                                    .font(.headline.weight(.medium))
                                    .multilineTextAlignment(.center)
                                Image(systemName: "chevron.forward")
                                    .font(.caption.bold())
                                    .accessibilityHidden(true)
                            }
                            .foregroundStyle(Color.accentColor)
                            .frame(minHeight: 44)
                            .contentShape(.rect)
                        }
                        .buttonStyle(.plain)
                        Text(model.headerSummary)
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                            .multilineTextAlignment(.center)
                    }
                    PlayActions(
                        songs: model.orderedSongs,
                        source: .album(album.id),
                        stackVertically: layout.stacksActionButtons
                    )
                    .frame(maxWidth: 420)
                }
            }
        }
        .padding(.horizontal, layout.horizontalPadding)
        .padding(.top, 20)
        .padding(.bottom, 18)
        .frame(maxWidth: .infinity)
        .background {
            if layout.headerStyle == .sideBySide {
                MusicDetailHeaderBackdrop(palette: resolvedPalette, fallback: model.fallbackArtwork)
            }
        }
        .contextMenu {
            AlbumActions(album: album)
            if let windowSession {
                Divider()
                Button("Go to Artist", systemImage: "music.mic") {
                    windowSession.openArtist(album.artist, fallbackAlbum: album)
                }
            }
        }
    }

    private var albumHeaderCover: some View {
        Cover(album: album, radius: 16, pixelSize: 600)
            .overlay(alignment: .topTrailing) { ListenLaterBadge(album: album) }
            .shadow(color: .black.opacity(0.18), radius: 14, y: 7)
    }

    private func discHeader(
        _ disc: AlbumDiscSection,
        orderedSongs: [Song],
        layout: GalleryDetailLayoutMetrics
    ) -> some View {
        let discSongs = disc.items.map(\.song)

        return HStack(spacing: 8) {
            if layout.usesAccessibilityRowLayout {
                VStack(alignment: .leading, spacing: 2) {
                    Text(disc.title)
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(.primary)
                    Text(disc.summaryLine)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            } else {
                Text(disc.title)
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(.primary)
                Text(disc.summaryLine)
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            Spacer(minLength: 0)
            if let first = disc.items.first {
                Button {
                    music.play(orderedSongs, from: first.playbackIndex, source: .album(album.id))
                } label: {
                    Label("Play \(disc.title)", systemImage: "play.fill")
                        .labelStyle(.iconOnly)
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(Color.accentColor)
                        .frame(width: 44, height: 44)
                        .contentShape(.rect)
                }
                .buttonStyle(.plain)
                .help("Play from \(disc.title)")
            }
        }
        .textCase(nil)
        .contextMenu {
            if let first = disc.items.first {
                Button("Play \(disc.title)", systemImage: "play.fill") {
                    music.play(orderedSongs, from: first.playbackIndex, source: .album(album.id))
                }
                Divider()
                QueueActions(songs: discSongs)
            }
        }
    }

    @ViewBuilder
    private func discContentRows(
        _ content: [AlbumDiscContent],
        orderedSongs: [Song],
        layout: GalleryDetailLayoutMetrics
    ) -> some View {
        ForEach(content) { element in
            switch element {
            case let .track(item):
                albumTrackRow(item, orderedSongs: orderedSongs, isMovement: false, layout: layout)
            case let .work(work):
                classicalWorkHeader(work, orderedSongs: orderedSongs)
                ForEach(work.items) { movement in
                    albumTrackRow(movement, orderedSongs: orderedSongs, isMovement: true, layout: layout)
                }
            }
        }
    }

    private func classicalWorkHeader(_ work: ClassicalWorkGroup, orderedSongs: [Song]) -> some View {
        let workSongs = work.items.map(\.song)

        return HStack(alignment: .firstTextBaseline, spacing: 10) {
            VStack(alignment: .leading, spacing: 2) {
                Text(work.title)
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(.primary)
                    .lineLimit(dynamicTypeSize.isAccessibilitySize ? 3 : 2)
                HStack(spacing: 6) {
                    Text("^[\(work.items.count) movement](inflect: true)")
                    if let duration = work.durationSummary {
                        Text("· \(duration)")
                    }
                }
                .font(.caption)
                .foregroundStyle(.secondary)
            }
            Spacer(minLength: 0)
            Button {
                music.play(orderedSongs, from: work.firstPlaybackIndex, source: .album(album.id))
            } label: {
                Image(systemName: "play.circle.fill")
                    .font(.title3)
                    .foregroundStyle(Color.accentColor)
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Play \(work.title)")
            .help("Play \(work.title)")
        }
        .padding(.top, 8)
        .padding(.bottom, 2)
        .listRowSeparator(.hidden, edges: .bottom)
        .contextMenu {
            Button("Play Work", systemImage: "play.fill") {
                music.play(orderedSongs, from: work.firstPlaybackIndex, source: .album(album.id))
            }
            Divider()
            QueueActions(songs: workSongs)
        }
    }

    private func albumTrackRow(
        _ item: AlbumTrackItem,
        orderedSongs: [Song],
        isMovement: Bool,
        layout: GalleryDetailLayoutMetrics
    ) -> some View {
        let song = item.song
        let current = NowPlayingMatcher.isCurrentSong(song, queueCurrent: currentSong)
        let showTrackArtist = song.artist.localizedCaseInsensitiveCompare(album.artist) != .orderedSame
        let isAccessible = layout.usesAccessibilityRowLayout
        let playAction: () -> Void = {
            music.play(orderedSongs, from: item.playbackIndex, source: .album(album.id))
        }

        return HStack(spacing: 10) {
            Button(action: playAction) {
                HStack(alignment: isAccessible ? .top : .center, spacing: 12) {
                    Group {
                        if current {
                            PlayingIndicator(isPlaying: isPlaying, size: 13)
                                .foregroundStyle(Color.accentColor)
                        } else {
                            Text(item.formattedTrackNumber)
                                .foregroundStyle(.secondary)
                                .monospacedDigit()
                        }
                    }
                    .font(.subheadline)
                    .frame(width: layout.trackNumberColumnWidth, alignment: .center)

                    VStack(alignment: .leading, spacing: 2) {
                        Text(item.displayTitle)
                            .fontWeight(current ? .semibold : .regular)
                            .foregroundStyle(current ? Color.accentColor : .primary)
                            .lineLimit(isAccessible ? nil : (isMovement ? 2 : 1))
                        if showTrackArtist {
                            Text(song.artist)
                                .font(.caption)
                                .foregroundStyle(.secondary)
                                .lineLimit(isAccessible ? nil : 1)
                        }
                        if isAccessible {
                            HStack(spacing: 6) {
                                if music.favorites.contains(song.id) {
                                    Image(systemName: "heart.fill")
                                        .font(.caption)
                                        .foregroundStyle(Color.accentColor)
                                }
                                Text(MetadataDurationFormatter.formatTrack(item.duration))
                                    .font(.subheadline.monospacedDigit())
                                    .foregroundStyle(.secondary)
                            }
                            .padding(.top, 2)
                        }
                    }

                    Spacer(minLength: 0)

                    if !isAccessible {
                        if music.favorites.contains(song.id) {
                            Image(systemName: "heart.fill")
                                .font(.caption)
                                .foregroundStyle(Color.accentColor)
                        }
                        Text(MetadataDurationFormatter.formatTrack(item.duration))
                            .font(.subheadline.monospacedDigit())
                            .foregroundStyle(.secondary)
                    }
                }
                .padding(.leading, isMovement ? 14 : 0)
                .padding(.vertical, isAccessible ? 4 : 0)
                .frame(minHeight: 44)
                .contentShape(.rect)
            }
            .buttonStyle(.plain)
            .accessibilityValue(current ? (isPlaying ? String(localized: "Now playing") : String(localized: "Current song, paused")) : "")

            Menu {
                SongActions(
                    song: song,
                    showAlbum: false,
                    onPlay: playAction,
                    onShowInfo: { inspectedSong = song }
                )
            } label: {
                Image(systemName: "ellipsis").frame(width: 44, height: 44)
            }
            .menuStyle(.borderlessButton)
            .menuIndicator(.hidden)
            .fixedSize()
            .accessibilityLabel("More options for \(song.title)")
        }
        .contentShape(.rect)
        .listRowInsets(.vertical, 4)
        .contextMenu {
            SongActions(
                song: song,
                showAlbum: false,
                onPlay: playAction,
                onShowInfo: { inspectedSong = song }
            )
        }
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
        .swipeActions { FavoriteButton(song: song).tint(.accentColor) }
    }

    @ViewBuilder private func footerSection(_ model: AlbumPresentation, layout: GalleryDetailLayoutMetrics) -> some View {
        let releaseDate = model.releaseDateDisplay == model.releaseYear ? nil : model.releaseDateDisplay
        let genres = layout.headerStyle == .stacked ? model.genres : []
        if releaseDate != nil || !genres.isEmpty {
            VStack(alignment: .leading, spacing: 3) {
                if let releaseDate { Text("Released \(releaseDate)") }
                if !genres.isEmpty { Text(genres.joined(separator: " · ")) }
            }
            .font(.footnote)
            .foregroundStyle(.secondary)
            .padding(.vertical, 12)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }
}

struct TrackList: View {
    @Environment(MusicModel.self) private var music
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @State private var inspectedSong: Song?
    @State private var containerWidth: CGFloat = 0

    let title: String
    let songs: [Song]
    var emptyTitle = String(localized: "No songs")
    var emptySymbol = "music.note"
    var emptyDescription = String(localized: "Sync your Jellyfin library to browse songs here.")
    var playbackSource: RecentPlaybackSource? = nil

    private var resolvedPlaybackSource: RecentPlaybackSource? {
        if let playbackSource { return playbackSource }
        if let matched = music.library.playlists.first(where: {
            $0.title == title && $0.songs.map(\.id) == songs.map(\.id)
        }) {
            return .playlist(matched.id)
        }
        return nil
    }

    private var summaryLine: String {
        let count = BrowseMetadataFormatter.songCount(songs.count)
        let total = songs.reduce(0.0) { $0 + max(0, $1.duration) }
        if let duration = MetadataDurationFormatter.formatSummary(total) {
            return "\(count) · \(duration)"
        }
        return count
    }

    var body: some View {
        let source = resolvedPlaybackSource
        let stackActions = GalleryLayoutPolicy.shouldStackActionButtons(
            availableWidth: containerWidth,
            isAccessibilityTextSize: dynamicTypeSize.isAccessibilitySize
        )

        List {
            if !songs.isEmpty {
                VStack(alignment: .leading, spacing: 10) {
                    Text(summaryLine)
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                    PlayActions(songs: songs, source: source, stackVertically: stackActions)
                }
                .padding(.vertical, 8)
                .listRowSeparator(.hidden, edges: .top)

                SongRows(
                    songs: songs,
                    playbackSource: source,
                    onShowInfo: { inspectedSong = $0 }
                )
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
        .navigationTitle(title)
        .sheet(item: $inspectedSong) { song in
            TrackInfoSheet(song: song)
        }
        .overlay {
            if songs.isEmpty {
                ContentUnavailableView(
                    emptyTitle,
                    systemImage: emptySymbol,
                    description: Text(emptyDescription)
                )
            }
        }
    }
}

private struct PlayActions: View {
    @Environment(MusicModel.self) private var music
    let songs: [Song]
    var source: RecentPlaybackSource? = nil
    var stackVertically: Bool = false

    var body: some View {
        BrowsePlayShuffleHeader(
            songCount: songs.count,
            stackVertically: stackVertically,
            onPlay: { music.play(songs, source: source) },
            onShuffle: { music.play(songs, shuffled: true, source: source) }
        )
    }
}

struct SongRows: View {
    @Environment(MusicModel.self) private var music
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @ScaledMetric(relativeTo: .body) private var artworkSize = 44.0

    let songs: [Song]
    var numbered = false
    var playbackSource: RecentPlaybackSource? = nil
    var onShowInfo: ((Song) -> Void)? = nil

    private func displayNumber(for song: Song) -> String {
        if let track = music.jellyfinTrack(for: song) {
            return track.trackNumber > 0 ? "\(track.trackNumber)" : "–"
        }
        return song.track.number > 0 ? "\(song.track.number)" : "–"
    }

    var body: some View {
        let isAccessible = dynamicTypeSize.isAccessibilitySize
        let coverEdge = min(60, max(44, artworkSize))

        ForEach(Array(songs.enumerated()), id: \.element.id) { index, song in
            let current = NowPlayingMatcher.isCurrentSong(song, queueCurrent: music.queue.current)
            let playAction: () -> Void = {
                music.play(songs, from: index, source: playbackSource)
            }

            HStack(spacing: 10) {
                Button(action: playAction) {
                    HStack(alignment: isAccessible ? .top : .center, spacing: 12) {
                        if numbered {
                            Group {
                                if current {
                                    PlayingIndicator(isPlaying: music.queue.isPlaying, size: 13)
                                        .foregroundStyle(Color.accentColor)
                                } else {
                                    Text(displayNumber(for: song))
                                        .foregroundStyle(.secondary)
                                        .monospacedDigit()
                                }
                            }
                            .font(.subheadline)
                            .frame(width: isAccessible ? 38 : 24)
                        } else {
                            Cover(album: song.album, radius: 6, pixelSize: 160)
                                .frame(width: coverEdge, height: coverEdge)
                                .overlay {
                                    if current {
                                        RoundedRectangle(cornerRadius: 6)
                                            .fill(.black.opacity(0.42))
                                        PlayingIndicator(isPlaying: music.queue.isPlaying, size: 14)
                                            .foregroundStyle(.white)
                                    }
                                }
                        }
                        VStack(alignment: .leading, spacing: 2) {
                            Text(song.title)
                                .fontWeight(current ? .semibold : .regular)
                                .foregroundStyle(current ? Color.accentColor : .primary)
                                .lineLimit(isAccessible ? nil : 1)
                            if !numbered {
                                Text(song.artist)
                                    .font(.subheadline)
                                    .foregroundStyle(.secondary)
                                    .lineLimit(isAccessible ? nil : 1)
                            }
                            if isAccessible {
                                HStack(spacing: 6) {
                                    if music.favorites.contains(song.id) {
                                        Image(systemName: "heart.fill")
                                            .font(.caption)
                                            .foregroundStyle(Color.accentColor)
                                    }
                                    Text(MetadataDurationFormatter.formatTrack(song.duration))
                                        .font(.subheadline.monospacedDigit())
                                        .foregroundStyle(.secondary)
                                }
                                .padding(.top, 2)
                            }
                        }
                        Spacer(minLength: 0)
                        if !isAccessible {
                            if music.favorites.contains(song.id) {
                                Image(systemName: "heart.fill").font(.caption).foregroundStyle(Color.accentColor)
                            }
                            Text(MetadataDurationFormatter.formatTrack(song.duration))
                                .font(.subheadline.monospacedDigit())
                                .foregroundStyle(.secondary)
                        }
                    }
                    .padding(.vertical, isAccessible ? 4 : 0)
                    .frame(minHeight: 44)
                    .contentShape(.rect)
                }
                .buttonStyle(.plain)
                .accessibilityValue(current ? (music.queue.isPlaying ? String(localized: "Now playing") : String(localized: "Current song, paused")) : "")

                Menu {
                    SongActions(
                        song: song,
                        showAlbum: !numbered,
                        onPlay: playAction,
                        onShowInfo: onShowInfo.map { handler in { handler(song) } }
                    )
                } label: {
                    Image(systemName: "ellipsis").frame(width: 44, height: 44)
                }
                .menuStyle(.borderlessButton)
                .menuIndicator(.hidden)
                .fixedSize()
                .accessibilityLabel("More options for \(song.title)")
            }
            .contextMenu {
                SongActions(
                    song: song,
                    showAlbum: !numbered,
                    onPlay: playAction,
                    onShowInfo: onShowInfo.map { handler in { handler(song) } }
                )
            }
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
            .swipeActions { FavoriteButton(song: song).tint(.accentColor) }
        }
    }
}

struct FavoriteButton: View {
    @Environment(MusicModel.self) private var music
    let song: Song
    var iconButton = false

    var body: some View {
        let liked = music.favorites.contains(song.id)
        Button {
            music.toggleFavorite(song)
        } label: {
            Label(liked ? "Remove from Favorites" : "Add to Favorites", systemImage: liked ? "heart.fill" : "heart")
                .frame(minWidth: iconButton ? 44 : nil, minHeight: iconButton ? 44 : nil)
                .contentShape(.rect)
        }
        .disabled(song.track.jellyfinID != nil && (music.jellyfinSession == nil ||
            LibraryFavoriteTarget.song(song).map(music.libraryPreferences.isPendingFavorite) == true))
        .symbolEffect(.bounce, value: liked)
    }
}

struct DownloadButton: View {
    @Environment(MusicModel.self) private var music
    let album: Album

    var body: some View {
        SaveMusicAction(songs: album.songs, label: String(localized: "Album"))
    }
}

struct QueueActions: View {
    @Environment(MusicModel.self) private var music
    let songs: [Song]
    var downloadsOnly = false

    private func enqueue(next: Bool, scope: LibraryScope?) {
        if downloadsOnly {
            music.enqueueDownloaded(songs, next: next, scope: scope)
        } else {
            music.queue.enqueue(songs, next: next)
        }
    }

    var body: some View {
        let scope = music.libraryScope
        Button("Play Next", systemImage: "text.line.first.and.arrowtriangle.forward") {
            enqueue(next: true, scope: scope)
        }
        Button("Play Later", systemImage: "text.line.last.and.arrowtriangle.forward") {
            enqueue(next: false, scope: scope)
        }
    }
}

struct AlbumActions: View {
    @Environment(MusicModel.self) private var music
    let album: Album

    private var orderedSongs: [Song] {
        AlbumPresentationBuilder.orderSongs(
            album.songs,
            tracksBySongID: music.catalog?.tracksBySongID ?? [:]
        )
    }

    var body: some View {
        let songs = orderedSongs
        Button("Play Album", systemImage: "play.fill") {
            music.play(songs, source: .album(album.id))
        }
        Button("Shuffle Album", systemImage: "shuffle") {
            music.play(songs, shuffled: true, source: .album(album.id))
        }
        Divider()
        QueueActions(songs: songs)
        Divider()
        AlbumLibraryActions(album: album)
        DownloadButton(album: album)
    }
}

private struct SongActions: View {
    let song: Song
    let showAlbum: Bool
    var onPlay: (() -> Void)? = nil
    var onShowInfo: (() -> Void)? = nil

    var body: some View {
        BrowseSongContextMenu(
            song: song,
            showAlbum: showAlbum,
            onPlay: onPlay,
            onShowInfo: onShowInfo
        )
    }
}
