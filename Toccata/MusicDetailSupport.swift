import SwiftUI
import ToccataCore

// MARK: - MusicModel Metadata Lookups

extension MusicModel {
    func syncedAlbum(for album: Album) -> SyncedAlbum? {
        guard let itemID = AlbumArtworkRequestBuilder.jellyfinItemID(from: album.id) else {
            return nil
        }
        return browseMetadata.syncedAlbumsByID[itemID]
            ?? catalog?.browseMetadata.syncedAlbumsByID[itemID]
    }

    func syncedArtist(named artist: String) -> SyncedArtist? {
        let trimmed = artist.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        return librarySync.cachedArtists.first {
            $0.name.localizedCaseInsensitiveCompare(trimmed) == .orderedSame
        }
    }

    func jellyfinTrack(for song: Song) -> JellyfinTrack? {
        if let direct = catalog?.tracksBySongID[song.id] {
            return direct
        }
        if let itemID = song.track.jellyfinID {
            return catalog?.syncedTracksByItemID[itemID]?.track
        }
        return nil
    }

    func syncedTrack(for song: Song) -> SyncedTrack? {
        guard let itemID = song.track.jellyfinID else { return nil }
        return catalog?.syncedTracksByItemID[itemID]
    }

    func albumPresentation(
        for album: Album,
        groupClassicalMovements: Bool
    ) -> AlbumPresentation {
        AlbumPresentationBuilder.build(
            album: album,
            syncedAlbum: syncedAlbum(for: album),
            tracksBySongID: catalog?.tracksBySongID ?? [:],
            syncedTracksByItemID: catalog?.syncedTracksByItemID ?? [:],
            groupClassicalMovements: groupClassicalMovements
        )
    }

    func artistPresentation(
        for artist: String,
        albums: [Album],
        songs: [Song]
    ) -> ArtistPresentation {
        let syncedAlbumsByID = Dictionary(
            librarySync.cachedAlbums.map { ($0.id, $0) },
            uniquingKeysWith: { first, _ in first }
        )
        return ArtistPresentationBuilder.build(
            name: artist,
            syncedArtist: syncedArtist(named: artist),
            albums: albums,
            songs: songs,
            syncedAlbumsByID: syncedAlbumsByID,
            tracksBySongID: catalog?.tracksBySongID ?? [:],
            syncedTracksByItemID: catalog?.syncedTracksByItemID ?? [:]
        )
    }

    func trackInfo(for song: Song) -> TrackInfoDetails {
        TrackInfoBuilder.build(
            song: song,
            jellyfinTrack: jellyfinTrack(for: song),
            syncedTrack: syncedTrack(for: song),
            syncedAlbum: syncedAlbum(for: song.album),
            isFavorite: favorites.contains(song.id)
        )
    }
}

// MARK: - Artwork-Derived Colors & Fallback Visuals

extension FallbackArtworkStyle.RGB {
    var swiftUIColor: Color {
        Color(red: red, green: green, blue: blue)
    }
}

/// Subtle Gallery-style artwork-derived color wash rendered behind Album and Artist headers.
struct MusicDetailHeaderBackdrop: View {
    let palette: AlbumArtworkColorPalette?
    let fallback: FallbackArtworkStyle

    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency

    private var primaryColor: Color {
        palette?.primaryColor ?? fallback.primary.swiftUIColor
    }

    private var secondaryColor: Color {
        palette?.secondaryColor ?? fallback.secondary.swiftUIColor
    }

    var body: some View {
        let isDark = colorScheme == .dark
        let topOpacity = reduceTransparency ? (isDark ? 0.24 : 0.10) : (isDark ? 0.42 : 0.18)
        let midOpacity = reduceTransparency ? (isDark ? 0.10 : 0.04) : (isDark ? 0.18 : 0.07)

        #if os(macOS)
        // List rows are inset from the toolbar and sidebar. Fade before every row edge.
        EllipticalGradient(stops: [
            .init(color: primaryColor.opacity(topOpacity), location: 0),
            .init(color: secondaryColor.opacity(midOpacity), location: 0.62),
            .init(color: .clear, location: 1)
        ])
        .accessibilityHidden(true)
        #else
        LinearGradient(
            stops: [
                .init(color: primaryColor.opacity(topOpacity), location: 0.0),
                .init(color: secondaryColor.opacity(midOpacity), location: 0.58),
                .init(color: Color.clear, location: 1.0)
            ],
            startPoint: .top,
            endPoint: .bottom
        )
        .accessibilityHidden(true)
        #endif
    }
}

/// Deterministic fallback artwork badge for artists or items without remote/bundled imagery.
struct FallbackArtworkPlaceholder: View {
    let style: FallbackArtworkStyle
    var isCircular: Bool = false
    var cornerRadius: CGFloat = 12

    var body: some View {
        ZStack {
            LinearGradient(
                colors: [style.primary.swiftUIColor, style.secondary.swiftUIColor],
                startPoint: .topLeading,
                endPoint: .bottomTrailing
            )
            if !style.monogram.isEmpty {
                Text(style.monogram)
                    .font(.system(size: 36, weight: .bold, design: .rounded))
                    .foregroundStyle(.white.opacity(0.92))
                    .minimumScaleFactor(0.4)
                    .lineLimit(1)
                    .padding(10)
            } else {
                Image(systemName: style.symbolName)
                    .font(.title.weight(.semibold))
                    .foregroundStyle(.white.opacity(0.92))
            }
        }
        .aspectRatio(1, contentMode: .fit)
        .clipShape(shape)
        .overlay {
            shape.strokeBorder(.primary.opacity(0.08), lineWidth: 0.5)
        }
        .accessibilityHidden(true)
    }

    private var shape: AnyInsettableShape {
        isCircular ? AnyInsettableShape(Circle()) : AnyInsettableShape(RoundedRectangle(cornerRadius: cornerRadius))
    }
}

private struct AnyInsettableShape: InsettableShape, @unchecked Sendable {
    private let pathBuilder: (CGRect) -> Path
    private let insetBuilder: (CGFloat) -> AnyInsettableShape

    init<S: InsettableShape>(_ shape: S) {
        self.pathBuilder = { shape.path(in: $0) }
        self.insetBuilder = { AnyInsettableShape(shape.inset(by: $0)) }
    }

    func path(in rect: CGRect) -> Path { pathBuilder(rect) }
    func inset(by amount: CGFloat) -> AnyInsettableShape { insetBuilder(amount) }
}

/// Loads real Jellyfin artist artwork (with lead-album fallback) via `AlbumArtworkStore`
/// and displays a deterministic fallback badge when no artwork is available.
struct ArtistHeaderArtwork: View {
    @Environment(MusicModel.self) private var music
    let presentation: ArtistPresentation
    let leadAlbum: Album?
    let onPaletteLoaded: (AlbumArtworkColorPalette?) -> Void

    @State private var loadedArtwork: (id: String, image: PlatformImage)?

    private var artistArtworkID: String? {
        presentation.syncedArtistID.map { "jf:\($0)" }
    }

    private var resolvedImage: PlatformImage? {
        if let loadedArtwork, loadedArtwork.id == taskID {
            return loadedArtwork.image
        }
        if let artistArtworkID,
           let cached = AlbumArtworkStore.shared.cachedImage(
               for: artistArtworkID,
               session: music.jellyfinSession,
               imageTag: presentation.primaryImageTag,
               pixelSize: 360
           ) {
            return cached
        }
        if let leadAlbum {
            if let bundled = AlbumArtworkStore.shared.bundledImage(for: leadAlbum.id) {
                return bundled
            }
            if let cached = AlbumArtworkStore.shared.cachedImage(
                for: leadAlbum.id,
                session: music.jellyfinSession,
                imageTag: music.primaryImageTag(for: leadAlbum.id),
                pixelSize: 360
            ) {
                return cached
            }
        }
        return nil
    }

    private var taskID: String {
        let leadID = leadAlbum?.id ?? ""
        let leadTag = leadAlbum.flatMap { music.primaryImageTag(for: $0.id) } ?? ""
        let leadTrackID = leadAlbum?.tracks.first?.jellyfinID ?? ""
        return [
            artistArtworkID ?? "", presentation.primaryImageTag ?? "",
            leadID, leadTag, leadTrackID,
            music.accountGeneration.uuidString, music.libraryRevision.uuidString,
            AlbumArtworkStore.shared.cacheRevision.uuidString
        ].joined(separator: "|")
    }

    var body: some View {
        Group {
            if let image = resolvedImage {
                Image(platformImage: image)
                    .resizable()
                    .scaledToFill()
                    .frame(width: 120, height: 120)
                    .clipShape(.circle)
                    .overlay {
                        Circle()
                            .strokeBorder(.primary.opacity(0.08), lineWidth: 0.5)
                    }
            } else {
                FallbackArtworkPlaceholder(style: presentation.fallbackArtwork, isCircular: true)
                    .frame(width: 120, height: 120)
            }
        }
        .accessibilityHidden(true)
        .task(id: taskID) { [taskID] in
            onPaletteLoaded(nil)
            var image: PlatformImage?
            var paletteTargetID: String?

            if let artistArtworkID {
                paletteTargetID = artistArtworkID
                image = await AlbumArtworkStore.shared.loadImage(
                    for: artistArtworkID,
                    session: music.jellyfinSession,
                    client: music.jellyfinClient,
                    generation: music.accountGeneration,
                    libraryRevision: music.libraryRevision,
                    imageTag: presentation.primaryImageTag,
                    pixelSize: 360,
                    kind: .artist
                )
            }

            if image == nil, !Task.isCancelled, let leadAlbum {
                paletteTargetID = leadAlbum.id
                image = await AlbumArtworkStore.shared.loadImage(
                    for: leadAlbum.id,
                    session: music.jellyfinSession,
                    client: music.jellyfinClient,
                    generation: music.accountGeneration,
                    libraryRevision: music.libraryRevision,
                    imageTag: music.primaryImageTag(for: leadAlbum.id),
                    fallbackItemID: leadAlbum.tracks.first?.jellyfinID,
                    pixelSize: 360
                )
            }

            guard !Task.isCancelled else { return }
            loadedArtwork = image.map { (id: taskID, image: $0) }

            if let image, let paletteTargetID {
                let palette = await AlbumArtworkStore.shared.loadPalette(
                    for: paletteTargetID,
                    image: image,
                    session: music.jellyfinSession
                )
                guard !Task.isCancelled else { return }
                onPaletteLoaded(palette)
            }
        }
    }
}

// MARK: - Descriptions & Genres

/// Expandable description card used for album liner notes and artist biographies.
struct ExpandableDescriptionView: View {
    let text: String
    var collapsedLineLimit: Int = 3

    @State private var isExpanded = false
    @State private var visibleHeight: CGFloat = 0
    @State private var fullHeight: CGFloat = 0

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            descriptionText
                .lineLimit(isExpanded ? nil : collapsedLineLimit)
                .frame(maxWidth: .infinity, alignment: .leading)
                .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { visibleHeight = $0 }
                .background {
                    descriptionText
                        .fixedSize(horizontal: false, vertical: true)
                        .hidden()
                        .accessibilityHidden(true)
                        .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { fullHeight = $0 }
                }

            if isExpanded || fullHeight > visibleHeight + 1 {
                Button(isExpanded ? "Less" : "More") {
                    withAnimation(.easeInOut(duration: 0.2)) {
                        isExpanded.toggle()
                    }
                }
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(Color.accentColor)
                .buttonStyle(.plain)
            }
        }
    }

    private var descriptionText: some View {
        Text(text)
            .font(.subheadline)
            .foregroundStyle(.secondary)
            .multilineTextAlignment(.leading)
    }
}

/// Subtle genre tags displayed in album and artist detail headers.
struct MetadataGenresLine: View {
    let genres: [String]

    var body: some View {
        if !genres.isEmpty {
            Text(genres.prefix(4).joined(separator: " · "))
                .font(.caption.weight(.medium))
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
                .lineLimit(1)
        }
    }
}

// MARK: - Track Info Sheet & Inspector View

struct TrackInfoSheet: View {
    @Environment(\.dismiss) private var dismiss
    let song: Song

    var body: some View {
        NavigationStack {
            TrackInfoView(song: song)
                .toolbar {
                    ToolbarItem(placement: .confirmationAction) {
                        Button("Done") { dismiss() }
                    }
                }
        }
        #if os(macOS)
        .frame(minWidth: 420, idealWidth: 460, minHeight: 420, idealHeight: 540)
        #endif
    }
}

struct TrackInfoView: View {
    @Environment(MusicModel.self) private var music
    let song: Song

    private var info: TrackInfoDetails {
        music.trackInfo(for: song)
    }

    var body: some View {
        List {
            Section {
                HStack(spacing: 14) {
                    Cover(album: song.album, radius: 10, pixelSize: 240)
                        .frame(width: 68, height: 68)
                        .shadow(color: .black.opacity(0.14), radius: 6, y: 3)

                    VStack(alignment: .leading, spacing: 3) {
                        Text(info.title)
                            .font(.headline)
                            .lineLimit(2)
                        Text(info.artist)
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                        Text(info.albumTitle)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                        if let formatSummary = info.formatSummary {
                            Text(formatSummary)
                                .font(.caption2.weight(.semibold))
                                .foregroundStyle(Color.accentColor)
                                .padding(.top, 2)
                        }
                    }
                }
                .padding(.vertical, 4)
            }

            Section("Track Details") {
                LabeledContent("Title", value: info.title)
                LabeledContent("Artist", value: info.artist)
                LabeledContent("Album", value: info.albumTitle)
                if info.showsAlbumArtist {
                    LabeledContent("Album Artist", value: info.albumArtist)
                }
                LabeledContent("Track", value: info.trackNumberDisplay)
                if let disc = info.discNumber {
                    LabeledContent("Disc", value: "\(disc)")
                }
                LabeledContent("Duration", value: info.durationDisplay)
                if let releaseDate = info.releaseDateDisplay {
                    LabeledContent("Release Date", value: releaseDate)
                }
                if !info.genres.isEmpty {
                    LabeledContent("Genres", value: info.genres.joined(separator: ", "))
                }
            }

            if info.playCount != nil || info.lastPlayedDisplay != nil || info.dateAddedDisplay != nil || info.isFavorite {
                Section("Library") {
                    if let playCount = info.playCount {
                        LabeledContent("Plays", value: "\(playCount)")
                    }
                    if let lastPlayed = info.lastPlayedDisplay {
                        LabeledContent("Last Played", value: lastPlayed)
                    }
                    if let dateAdded = info.dateAddedDisplay {
                        LabeledContent("Date Added", value: dateAdded)
                    }
                    LabeledContent("Favorite", value: info.isFavorite ? String(localized: "Yes") : String(localized: "No"))
                }
            }

            if info.hasAudioDetails {
                Section("Audio") {
                    if let container = info.container {
                        LabeledContent("Format", value: container)
                    }
                    if let codec = info.codec, codec != info.container {
                        LabeledContent("Codec", value: codec)
                    }
                    if let sampleRate = info.sampleRateDisplay {
                        LabeledContent("Sample Rate", value: sampleRate)
                    }
                    if let channels = info.channelsDisplay {
                        LabeledContent("Channels", value: channels)
                    }
                    if let bitrate = info.bitrateDisplay {
                        LabeledContent("Bitrate", value: bitrate)
                    }
                    if let fileSize = info.fileSizeDisplay {
                        LabeledContent("File Size", value: fileSize)
                    }
                    if let gain = info.normalizationGainDisplay {
                        LabeledContent("Track Gain", value: gain)
                    }
                }
            }

            Section("Source") {
                LabeledContent("Library", value: info.sourceLabel)
                if let itemID = info.jellyfinItemID {
                    LabeledContent("Item ID") {
                        Text(itemID)
                            .font(.caption.monospaced())
                            .foregroundStyle(.secondary)
                            .textSelection(.enabled)
                    }
                }
            }
        }
        #if os(macOS)
        .listStyle(.inset)
        #else
        .listStyle(.insetGrouped)
        #endif
        .navigationTitle("Track Info")
        #if os(iOS)
        .navigationBarTitleDisplayMode(.inline)
        #endif
    }
}

// Observe the queue in a separate modifier so progress ticks supply unchanged
// environment values to the detail views. Track changes and pause still propagate.
extension EnvironmentValues {
    @Entry var detailCurrentSong: Song? = nil
    @Entry var detailIsPlaying = false
}

struct DetailPlaybackModifier: ViewModifier {
    @Environment(MusicModel.self) private var music

    func body(content: Content) -> some View {
        content
            .environment(\.detailCurrentSong, music.queue.current)
            .environment(\.detailIsPlaying, music.queue.isPlaying)
    }
}
