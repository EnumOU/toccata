import CoreGraphics
import ImageIO
import PhotosUI
import SwiftUI
import ToccataCore
import UniformTypeIdentifiers
#if os(iOS)
import UIKit
#elseif os(macOS)
import AppKit
#endif

// MARK: - App-Wide Host Modifier & Reusable Menu Entry Points

extension View {
    /// Hosts app-wide library editing sheets for song, Now Playing,
    /// and album menu entry points. Attach once near the root navigation container (`GalleryView`).
    func libraryEditingHost(enabled: Bool = true) -> some View {
        modifier(LibraryEditingHostModifier(enabled: enabled))
    }
}

private struct LibraryEditingHostModifier: ViewModifier {
    let enabled: Bool
    @Environment(MusicModel.self) private var music

    func body(content: Content) -> some View {
        let editing = music.libraryEditing
        let sheet = Binding<LibraryEditingSheet?>(
            get: { enabled ? editing.activeSheet : nil },
            set: { if enabled { editing.activeSheet = $0 } }
        )
        content
            .sheet(item: sheet) { sheet in
                LibraryEditingSheetContent(sheet: sheet)
                    .environment(music)
            }
    }
}

private struct LibraryEditingSheetContent: View {
    let sheet: LibraryEditingSheet

    var body: some View {
        switch sheet {
        case let .addSongsToPlaylist(songs, sourceTitle):
            PlaylistDestinationPickerSheet(songs: songs, sourceTitle: sourceTitle)
        case let .addAlbumToCollection(album):
            CollectionDestinationPickerSheet(album: album)
        case let .createPlaylist(initialSongs):
            PlaylistEditorSheet(mode: .create(initialSongs: initialSongs))
        case let .editPlaylist(playlistID, fallbackTitle):
            PlaylistEditorSheet(mode: .edit(playlistID: playlistID, fallbackTitle: fallbackTitle))
        case let .createCollection(initialAlbums):
            CollectionEditorSheet(mode: .create(initialAlbums: initialAlbums))
        case let .editCollection(collectionID, fallbackTitle):
            CollectionEditorSheet(mode: .edit(collectionID: collectionID, fallbackTitle: fallbackTitle))
        case let .addAlbumsToCollection(collectionID, collectionTitle):
            CollectionAlbumPickerSheet(collectionID: collectionID, collectionTitle: collectionTitle)
        }
    }
}

/// Reusable menu actions for any song row or context menu.
struct LibraryEditingSongMenuSection: View {
    @Environment(MusicModel.self) private var music
    let song: Song

    private var canEdit: Bool {
        music.libraryEditing.isConnected && LibraryEditingIDResolver.jellyfinTrackID(for: song) != nil
    }

    var body: some View {
        if canEdit {
            Button("Add to Playlist…", systemImage: "text.badge.plus") {
                music.libraryEditing.presentAddSongToPlaylist(song)
            }
            if let lastUsed = music.libraryEditing.lastUsedPlaylist {
                Button("Add to \"\(lastUsed.playlistTitle)\"", systemImage: "clock.arrow.circlepath") {
                    Task {
                        await music.libraryEditing.addSongToLastUsedPlaylist(song)
                    }
                }
                .disabled(music.libraryEditing.isBusy)
            }
        }
    }
}

/// Reusable menu actions for Now Playing (adds current track or its whole album).
struct LibraryEditingCurrentTrackMenuSection: View {
    @Environment(MusicModel.self) private var music
    let song: Song

    private var canEditTrack: Bool {
        music.libraryEditing.isConnected && LibraryEditingIDResolver.jellyfinTrackID(for: song) != nil
    }

    private var resolvedAlbum: Album {
        music.resolveAlbum(for: song)
    }

    private var canEditAlbum: Bool {
        music.libraryEditing.isConnected && LibraryEditingIDResolver.jellyfinAlbumID(for: resolvedAlbum) != nil
    }

    var body: some View {
        if canEditTrack {
            Button("Add Current Song to Playlist…", systemImage: "text.badge.plus") {
                music.libraryEditing.presentAddCurrentSongToPlaylist(song)
            }
            if let lastUsed = music.libraryEditing.lastUsedPlaylist {
                Button("Add Current Song to \"\(lastUsed.playlistTitle)\"", systemImage: "clock.arrow.circlepath") {
                    Task {
                        await music.libraryEditing.addCurrentSongToLastUsedPlaylist(song)
                    }
                }
                .disabled(music.libraryEditing.isBusy)
            }
        }
        if canEditAlbum {
            Button("Add Album to Playlist…", systemImage: "music.note.list") {
                music.libraryEditing.presentAddAlbumToPlaylist(resolvedAlbum)
            }
            Button("Add Album to Collection…", systemImage: "rectangle.stack.badge.plus") {
                music.libraryEditing.presentAddAlbumToCollection(resolvedAlbum)
            }
        }
    }
}

/// Reusable menu actions for album views, album tiles, and album rows.
struct LibraryEditingAlbumMenuSection: View {
    @Environment(MusicModel.self) private var music
    let album: Album

    private var canAddTracks: Bool {
        music.libraryEditing.isConnected && album.tracks.contains {
            LibraryEditingIDResolver.jellyfinTrackID(for: Song(album: album, track: $0)) != nil
        }
    }

    private var canAddAlbumToCollection: Bool {
        music.libraryEditing.isConnected && LibraryEditingIDResolver.jellyfinAlbumID(for: album) != nil
    }

    var body: some View {
        if canAddTracks {
            Button("Add Album to Playlist…", systemImage: "text.badge.plus") {
                music.libraryEditing.presentAddAlbumToPlaylist(album)
            }
            if let lastUsed = music.libraryEditing.lastUsedPlaylist {
                Button("Add Album to \"\(lastUsed.playlistTitle)\"", systemImage: "clock.arrow.circlepath") {
                    Task {
                        await music.libraryEditing.addAlbumToLastUsedPlaylist(album)
                    }
                }
                .disabled(music.libraryEditing.isBusy)
            }
        }
        if canAddAlbumToCollection {
            Button("Add Album to Collection…", systemImage: "rectangle.stack.badge.plus") {
                music.libraryEditing.presentAddAlbumToCollection(album)
            }
        }
    }
}

// MARK: - Confirmation Feedback Banner

private extension View {
    func libraryEditingErrors(_ editing: LibraryEditingController) -> some View {
        overlay(alignment: .bottom) {
            if let feedback = editing.feedback, feedback.tone == .error {
                LibraryEditingFeedbackBanner(feedback: feedback) {
                    editing.dismissFeedback()
                }
                .padding(12)
            }
        }
    }
}

struct LibraryEditingFeedbackBanner: View {
    let feedback: LibraryEditingFeedback
    let onDismiss: () -> Void

    private var symbolName: String {
        switch feedback.tone {
        case .success: return "checkmark.circle.fill"
        case .info: return "info.circle.fill"
        case .error: return "exclamationmark.triangle.fill"
        }
    }

    private var tintColor: Color {
        switch feedback.tone {
        case .success: return Color.accentColor
        case .info: return .secondary
        case .error: return .red
        }
    }

    var body: some View {
        HStack(spacing: 12) {
            Image(systemName: symbolName)
                .font(.title3)
                .foregroundStyle(tintColor)

            VStack(alignment: .leading, spacing: 2) {
                Text(feedback.title)
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(.primary)
                if let detail = feedback.detail, !detail.isEmpty {
                    Text(detail)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
            .lineLimit(2)

            Button {
                onDismiss()
            } label: {
                Image(systemName: "xmark")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.secondary)
                    .padding(6)
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Dismiss notification")
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
        .overlay {
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .strokeBorder(.primary.opacity(0.08), lineWidth: 0.5)
        }
        .shadow(color: .black.opacity(0.14), radius: 10, y: 4)
        .frame(maxWidth: 460)
        .accessibilityElement(children: .combine)
    }
}

// MARK: - Authenticated Custom Cover View (Playlists & Collections)

/// Displays an authenticated Jellyfin custom primary cover for a playlist or album collection,
/// refreshing immediately after cover upload/removal and falling back cleanly when no custom cover exists.
struct LibraryItemCoverView: View {
    @Environment(MusicModel.self) private var music

    let itemID: String
    let fallbackKind: LibraryEditingItemKind
    var fallbackAlbums: [Album] = []
    var fallbackImageTag: String? = nil
    var radius: CGFloat = 10
    var pixelSize: Int = 240

    @State private var loadedImage: PlatformImage?

    private var artworkID: String {
        itemID.hasPrefix("jf:") ? itemID : "jf:\(itemID)"
    }

    private var effectiveImageTag: String? {
        music.libraryEditing.primaryImageTag(for: itemID, fallback: fallbackImageTag)
    }

    private var effectiveRevision: UUID {
        music.libraryEditing.coverRevision(for: itemID) ?? music.libraryRevision
    }

    private var loadTaskID: String {
        "\(artworkID)|\(music.accountGeneration.uuidString)|\(effectiveRevision.uuidString)|\(effectiveImageTag ?? "")|\(pixelSize)"
    }

    private var resolvedImage: PlatformImage? {
        _ = AlbumArtworkStore.shared.cacheRevision
        if let cached = AlbumArtworkStore.shared.cachedImage(
            for: artworkID,
            session: music.jellyfinSession,
            imageTag: effectiveImageTag,
            pixelSize: pixelSize
        ) {
            return cached
        }
        return loadedImage
    }

    var body: some View {
        Group {
            if let image = resolvedImage {
                Color.clear
                    .aspectRatio(1, contentMode: .fit)
                    .overlay {
                        Image(platformImage: image)
                            .resizable()
                            .scaledToFill()
                    }
                    .clipped()
                    .clipShape(.rect(cornerRadius: radius))
                    .overlay {
                        RoundedRectangle(cornerRadius: radius)
                            .strokeBorder(.primary.opacity(0.08), lineWidth: 0.5)
                    }
            } else {
                fallbackView
            }
        }
        .aspectRatio(1, contentMode: .fit)
        .accessibilityHidden(true)
        .task(id: loadTaskID) {
            loadedImage = nil
            guard music.jellyfinSession != nil else { return }
            let image = await AlbumArtworkStore.shared.loadImage(
                for: artworkID,
                session: music.jellyfinSession,
                client: music.jellyfinClient,
                generation: music.accountGeneration,
                libraryRevision: effectiveRevision,
                imageTag: effectiveImageTag,
                fallbackItemID: nil,
                pixelSize: pixelSize
            )
            if !Task.isCancelled {
                loadedImage = image
            }
        }
    }

    @ViewBuilder
    private var fallbackView: some View {
        switch fallbackKind {
        case .collection:
            BrowseCollectionArtwork(albums: fallbackAlbums, radius: radius, pixelSize: pixelSize)
        case .playlist:
            if let firstAlbum = fallbackAlbums.first {
                Cover(album: firstAlbum, radius: radius, pixelSize: pixelSize)
            } else {
                RoundedRectangle(cornerRadius: radius)
                    .fill(.secondary.opacity(0.16))
                    .overlay {
                        Image(systemName: "music.note.list")
                            .font(.title3)
                            .foregroundStyle(.secondary)
                    }
            }
        }
    }
}

// MARK: - Cross-Platform Cover Image Encoder & Picker

enum LibraryCoverImageEncoder {
    /// Decodes arbitrary supported image data (HEIC, JPEG, PNG, WebP, TIFF) in memory,
    /// downscales to at most `maxPixelDimension` preserving orientation, and preserves transparency with PNG.
    nonisolated static func prepareCover(
        from rawData: Data,
        maxPixelDimension: Int = 1600
    ) throws -> (LibraryCoverImagePayload, CGImage) {
        guard !rawData.isEmpty else {
            throw LibraryEditingError.invalidImageData(String(localized: "The selected image file is empty."))
        }

        guard let source = CGImageSourceCreateWithData(rawData as CFData, nil) else {
            throw LibraryEditingError.unsupportedImageFormat
        }

        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceShouldCacheImmediately: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: max(1, maxPixelDimension)
        ]

        guard let thumbnail = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary)
        else {
            throw LibraryEditingError.unsupportedImageFormat
        }

        let hasAlpha = ![CGImageAlphaInfo.none, .noneSkipFirst, .noneSkipLast].contains(thumbnail.alphaInfo)
        let destinationData = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(
            destinationData,
            (hasAlpha ? UTType.png : UTType.jpeg).identifier as CFString,
            1,
            nil
        ) else {
            throw LibraryEditingError.invalidImageData(String(localized: "Could not prepare the cover image for upload."))
        }

        let encodeProps: [CFString: Any] = [
            kCGImageDestinationLossyCompressionQuality: 0.88
        ]
        CGImageDestinationAddImage(destination, thumbnail, hasAlpha ? nil : encodeProps as CFDictionary)
        guard CGImageDestinationFinalize(destination) else {
            throw LibraryEditingError.invalidImageData(String(localized: "Could not encode the selected cover image."))
        }

        let payload = try LibraryCoverImagePayload(data: destinationData as Data, format: hasAlpha ? .png : .jpeg)
        return (payload, thumbnail)
    }

    static func previewImage(from cgImage: CGImage) -> PlatformImage? {
        #if os(iOS)
        return UIImage(cgImage: cgImage)
        #elseif os(macOS)
        return NSImage(cgImage: cgImage, size: NSSize(width: cgImage.width, height: cgImage.height))
        #else
        return nil
        #endif
    }
}

@MainActor @Observable
final class CoverPreparation {
    private(set) var task: Task<Void, Never>?
    private(set) var preview: PlatformImage?

    func cancel() {
        task?.cancel()
        task = nil
    }

    func start(
        load: @escaping @Sendable () async throws -> Data,
        apply: @escaping (Result<LibraryCoverImagePayload, Error>) -> Void
    ) {
        cancel()
        task = Task {
            defer { if !Task.isCancelled { task = nil } }
            do {
                let data = try await load()
                try Task.checkCancellation()
                let (payload, thumbnail) = try await Task.detached(priority: .userInitiated) {
                    try LibraryCoverImageEncoder.prepareCover(from: data)
                }.value
                try Task.checkCancellation()
                preview = LibraryCoverImageEncoder.previewImage(from: thumbnail)
                apply(.success(payload))
            } catch {
                if !Task.isCancelled { apply(.failure(error)) }
            }
        }
    }
}

/// Reusable cover preview and picker controls (Photos library + image file import) for playlist and collection editors.
struct LibraryCoverPickerSection: View {
    let itemID: String?
    let kind: LibraryEditingItemKind
    let fallbackAlbums: [Album]
    let hasExistingRemoteCover: Bool
    @Binding var pendingCover: LibraryCoverImagePayload?
    @Binding var pendingRemoveExistingCover: Bool
    @Binding var coverError: String?

    @State private var selectedPhotoItem: PhotosPickerItem?
    @State private var showFileImporter = false
    let preparation: CoverPreparation

    private var pendingPreview: PlatformImage? {
        pendingCover == nil ? nil : preparation.preview
    }

    var body: some View {
        Section("Custom Cover") {
            HStack(spacing: 16) {
                coverPreview
                    .frame(width: 76, height: 76)

                VStack(alignment: .leading, spacing: 8) {
                    HStack(spacing: 10) {
                        PhotosPicker(selection: $selectedPhotoItem, matching: .images) {
                            Label("Choose Photo", systemImage: "photo.on.rectangle")
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.small)

                        Button {
                            showFileImporter = true
                        } label: {
                            Label("File…", systemImage: "folder")
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                    }

                    if pendingCover != nil {
                        Button("Discard Selected Cover", role: .destructive) {
                            preparation.cancel()
                            pendingCover = nil
                            coverError = nil
                        }
                        .font(.caption)
                    } else if hasExistingRemoteCover && !pendingRemoveExistingCover {
                        Button("Remove Custom Cover", role: .destructive) {
                            preparation.cancel()
                            pendingRemoveExistingCover = true
                        }
                        .font(.caption)
                    } else if pendingRemoveExistingCover {
                        Button("Keep Existing Cover") {
                            preparation.cancel()
                            pendingRemoveExistingCover = false
                        }
                        .font(.caption)
                    }

                    if preparation.task != nil {
                        ProgressView("Preparing image…")
                            .controlSize(.small)
                    }
                    if let coverError {
                        Text(coverError)
                            .font(.caption)
                            .foregroundStyle(.red)
                    }
                }
            }
            .padding(.vertical, 4)
        }
        .onChange(of: selectedPhotoItem) { _, newItem in
            guard let newItem else { return }
            selectedPhotoItem = nil
            coverError = nil
            preparation.start {
                guard let data = try await newItem.loadTransferable(type: Data.self) else {
                    throw LibraryEditingError.invalidImageData(String(localized: "Could not load the selected photo."))
                }
                return data
            } apply: { apply($0) }
        }
        .fileImporter(isPresented: $showFileImporter, allowedContentTypes: [.image]) { result in
            switch result {
            case let .success(url):
                coverError = nil
                preparation.start {
                    try await Task.detached(priority: .userInitiated) {
                        let accessed = url.startAccessingSecurityScopedResource()
                        defer { if accessed { url.stopAccessingSecurityScopedResource() } }
                        return try Data(contentsOf: url)
                    }.value
                } apply: { apply($0) }
            case let .failure(error):
                preparation.cancel()
                coverError = error.localizedDescription
            }
        }
    }

    private func apply(_ result: Result<LibraryCoverImagePayload, Error>) {
        switch result {
        case let .success(payload):
            pendingCover = payload
            pendingRemoveExistingCover = false
        case let .failure(error):
            coverError = (error as? LocalizedError)?.errorDescription ?? String(localized: "Could not read that image.")
        }
    }

    @ViewBuilder
    private var coverPreview: some View {
        if let preview = pendingPreview {
            Image(platformImage: preview)
                .resizable()
                .scaledToFill()
                .frame(width: 76, height: 76)
                .clipShape(.rect(cornerRadius: 10))
                .overlay {
                    RoundedRectangle(cornerRadius: 10)
                        .strokeBorder(.primary.opacity(0.1), lineWidth: 0.5)
                }
        } else if let itemID, !pendingRemoveExistingCover {
            LibraryItemCoverView(
                itemID: itemID,
                fallbackKind: kind,
                fallbackAlbums: fallbackAlbums,
                radius: 10,
                pixelSize: 240
            )
        } else {
            RoundedRectangle(cornerRadius: 10)
                .fill(.secondary.opacity(0.16))
                .overlay {
                    Image(systemName: kind == .playlist ? "music.note.list" : "rectangle.stack")
                        .font(.title2)
                        .foregroundStyle(.secondary)
                }
        }
    }
}

// MARK: - Searchable Playlist Destination Picker Sheet

struct PlaylistDestinationPickerSheet: View {
    @Environment(MusicModel.self) private var music
    @Environment(\.dismiss) private var dismiss

    let songs: [Song]
    let sourceTitle: String

    @State private var query = ""
    @State private var showCreateSheet = false

    private var mergedPlaylists: [Playlist] {
        music.libraryEditing.mergedPlaylists(
            syncedPlaylists: music.library.playlists,
            songsByItemID: music.catalog?.songsByItemID ?? [:]
        )
    }

    private var selectedTrackIDs: Set<String> {
        Set(LibraryEditingIDResolver.jellyfinTrackIDs(for: songs).map(JellyfinIdentity.normalize))
    }

    private func candidates(for items: [Playlist]) -> [LibraryEditingDestinationCandidate] {
        let metadata = music.makeBrowseMetadataSnapshot()
        let server = Dictionary(music.libraryEditing.serverPlaylists.map {
            (JellyfinIdentity.normalize($0.id), $0)
        }, uniquingKeysWith: { first, _ in first })
        let selected = selectedTrackIDs
        return items.map { playlist in
            let snapshot = music.libraryEditing.playlistSnapshots[playlist.id]
            let details = snapshot?.metadata ?? server[JellyfinIdentity.normalize(playlist.id)]
            let authoritativeEntries = snapshot?.entries
            let trackIDs = authoritativeEntries?.map(\.trackID)
                ?? LibraryEditingIDResolver.jellyfinTrackIDs(for: playlist.songs)
            let overlaps = trackIDs.contains { selected.contains(JellyfinIdentity.normalize($0)) }
            return LibraryEditingDestinationCandidate(
                id: playlist.id,
                title: playlist.title,
                itemCount: authoritativeEntries?.count ?? playlist.songs.count,
                isPublic: details?.isPublic,
                alreadyContainsSelection: overlaps,
                primaryImageTag: details == nil ? metadata.syncedPlaylist(for: playlist)?.primaryImageTag : details?.primaryImageTag
            )
        }
    }

    private var trimmedQuery: String {
        query.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    var body: some View {
        let items = mergedPlaylists
        let byID = Dictionary(items.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        let all = candidates(for: items)
        let lastID = music.libraryEditing.lastUsedPlaylist?.playlistID
        let lastUsedCandidate = lastID.flatMap { id in
            all.first { LibraryEditingIDResolver.idsMatch($0.id, id) }
        }
        let filteredCandidates = LibraryEditingDestinationSearch.filter(all, query: query, prioritizingID: lastID)
        NavigationStack {
            List {
                Section {
                    Button {
                        showCreateSheet = true
                    } label: {
                        Label("New Playlist…", systemImage: "plus.circle.fill")
                            .foregroundStyle(Color.accentColor)
                            .fontWeight(.medium)
                    }
                }

                if trimmedQuery.isEmpty, let lastUsed = lastUsedCandidate {
                    Section("Last Used") {
                        destinationRow(lastUsed, playlist: byID[lastUsed.id])
                    }
                }

                Section(trimmedQuery.isEmpty ? "Playlists" : "Matching Playlists") {
                    if filteredCandidates.isEmpty {
                        ContentUnavailableView(
                            trimmedQuery.isEmpty ? "No playlists yet" : "No matching playlists",
                            systemImage: "music.note.list",
                            description: Text(
                                trimmedQuery.isEmpty
                                    ? "Create a new playlist to add \"\(sourceTitle)\"."
                                    : "Try another search or create a new playlist."
                            )
                        )
                    } else {
                        ForEach(filteredCandidates) { candidate in
                            destinationRow(candidate, playlist: byID[candidate.id])
                        }
                    }
                }
            }
            .searchable(text: $query, prompt: "Search playlists")
            .navigationTitle(songs.count == 1 ? "Add to Playlist" : "Add \(songs.count) Songs to Playlist")
            #if os(iOS)
            .navigationBarTitleDisplayMode(.inline)
            #endif
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { dismiss() }
                }
            }
            .disabled(music.libraryEditing.isBusy)
            .overlay {
                if music.libraryEditing.isBusy {
                    ProgressView(music.libraryEditing.busyMessage ?? String(localized: "Saving…"))
                        .padding(16)
                        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 12))
                }
            }
            .task {
                await music.libraryEditing.refreshServerPlaylists()
            }
            .sheet(isPresented: $showCreateSheet) {
                PlaylistEditorSheet(
                    mode: .create(initialSongs: songs),
                    suggestedName: trimmedQuery
                ) {
                    dismiss()
                }
                .environment(music)
            }
        }
        .libraryEditingErrors(music.libraryEditing)
        #if os(macOS)
        .frame(minWidth: 420, idealWidth: 460, minHeight: 420, idealHeight: 500)
        #endif
    }

    private func destinationRow(_ candidate: LibraryEditingDestinationCandidate, playlist: Playlist?) -> some View {
        return Button {
            Task {
                let result = await music.libraryEditing.addSongs(
                    songs,
                    toPlaylistID: candidate.id,
                    playlistTitle: candidate.title,
                    sourceTitle: sourceTitle,
                    onUnconfirmedWrite: { dismiss() }
                )
                if result != nil {
                    dismiss()
                }
            }
        } label: {
            HStack(spacing: 12) {
                LibraryItemCoverView(
                    itemID: candidate.id,
                    fallbackKind: .playlist,
                    fallbackAlbums: playlist?.songs.first.map { [$0.album] } ?? [],
                    fallbackImageTag: candidate.primaryImageTag,
                    radius: 7,
                    pixelSize: 120
                )
                .frame(width: 44, height: 44)

                VStack(alignment: .leading, spacing: 2) {
                    HStack(spacing: 6) {
                        Text(candidate.title)
                            .font(.body.weight(.medium))
                            .foregroundStyle(.primary)
                        if candidate.isPublic == true {
                            Image(systemName: "globe")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                                .accessibilityLabel("Public playlist")
                        }
                    }
                    HStack(spacing: 6) {
                        Text(BrowseMetadataFormatter.songCount(candidate.itemCount))
                        if candidate.alreadyContainsSelection {
                            Text("· Already included (adds copy)")
                        }
                    }
                    .font(.caption)
                    .foregroundStyle(.secondary)
                }
                .lineLimit(1)

                Spacer(minLength: 0)

                Image(systemName: "plus.circle")
                    .foregroundStyle(Color.accentColor)
            }
            .contentShape(.rect)
        }
        .buttonStyle(.plain)
    }
}

// MARK: - Searchable Album Collection Destination Picker Sheet

struct CollectionDestinationPickerSheet: View {
    @Environment(MusicModel.self) private var music
    @Environment(\.dismiss) private var dismiss

    let album: Album

    @State private var query = ""
    @State private var showCreateSheet = false

    private var mergedCollections: [LibraryAlbumCollection] {
        music.libraryEditing.mergedCollections(
            syncedCollections: music.albumCollections,
            libraryAlbums: music.library.albums
        )
    }

    private var targetRawAlbumID: String? {
        LibraryEditingIDResolver.jellyfinAlbumID(for: album)
    }

    private func candidates(for items: [LibraryAlbumCollection]) -> [LibraryEditingDestinationCandidate] {
        let server = Dictionary(music.libraryEditing.serverCollections.map {
            (JellyfinIdentity.normalize($0.id), $0)
        }, uniquingKeysWith: { first, _ in first })
        let targetRawAlbumID = self.targetRawAlbumID
        return items.map { collection in
            let details = music.libraryEditing.collectionSnapshots[collection.id]?.metadata
                ?? server[JellyfinIdentity.normalize(collection.id)]
            let alreadyMember: Bool
            if let targetRawAlbumID {
                if let snapshot = music.libraryEditing.collectionSnapshots[collection.id] {
                    alreadyMember = snapshot.albums.contains {
                        LibraryEditingIDResolver.idsMatch($0.albumID, targetRawAlbumID)
                    }
                } else {
                    alreadyMember = collection.albums.contains { candidateAlbum in
                        guard let id = LibraryEditingIDResolver.jellyfinAlbumID(for: candidateAlbum) else {
                            return false
                        }
                        return LibraryEditingIDResolver.idsMatch(id, targetRawAlbumID)
                    }
                }
            } else {
                alreadyMember = false
            }

            return LibraryEditingDestinationCandidate(
                id: collection.id,
                title: collection.title,
                itemCount: collection.albums.count,
                isPublic: nil,
                alreadyContainsSelection: alreadyMember,
                primaryImageTag: details?.primaryImageTag
            )
        }
    }

    private var trimmedQuery: String {
        query.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    var body: some View {
        let items = mergedCollections
        let byID = Dictionary(items.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        let all = candidates(for: items)
        let filteredCandidates = LibraryEditingDestinationSearch.filter(all, query: query)
        NavigationStack {
            List {
                Section {
                    Button {
                        showCreateSheet = true
                    } label: {
                        Label("New Collection…", systemImage: "plus.circle.fill")
                            .foregroundStyle(Color.accentColor)
                            .fontWeight(.medium)
                    }
                }

                Section(trimmedQuery.isEmpty ? "Album Collections" : "Matching Collections") {
                    if filteredCandidates.isEmpty {
                        ContentUnavailableView(
                            trimmedQuery.isEmpty ? "No album collections" : "No matching collections",
                            systemImage: "rectangle.stack",
                            description: Text(
                                trimmedQuery.isEmpty
                                    ? "Create an album collection to organize \"\(album.title)\"."
                                    : "Try another search or create a new collection."
                            )
                        )
                    } else {
                        ForEach(filteredCandidates) { candidate in
                            collectionRow(candidate, collection: byID[candidate.id])
                        }
                    }
                }
            }
            .searchable(text: $query, prompt: "Search collections")
            .navigationTitle("Add to Collection")
            #if os(iOS)
            .navigationBarTitleDisplayMode(.inline)
            #endif
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { dismiss() }
                }
            }
            .disabled(music.libraryEditing.isBusy)
            .overlay {
                if music.libraryEditing.isBusy {
                    ProgressView(music.libraryEditing.busyMessage ?? String(localized: "Saving…"))
                        .padding(16)
                        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 12))
                }
            }
            .task {
                await music.libraryEditing.refreshServerCollections()
            }
            .sheet(isPresented: $showCreateSheet) {
                CollectionEditorSheet(
                    mode: .create(initialAlbums: [album]),
                    suggestedName: trimmedQuery
                ) {
                    dismiss()
                }
                .environment(music)
            }
        }
        .libraryEditingErrors(music.libraryEditing)
        #if os(macOS)
        .frame(minWidth: 420, idealWidth: 460, minHeight: 420, idealHeight: 500)
        #endif
    }

    private func collectionRow(_ candidate: LibraryEditingDestinationCandidate, collection: LibraryAlbumCollection?) -> some View {
        return Button {
            Task {
                if candidate.alreadyContainsSelection {
                    let result = await music.libraryEditing.removeAlbum(
                        album,
                        fromCollectionID: candidate.id,
                        collectionTitle: candidate.title
                    )
                    if result != nil {
                        dismiss()
                    }
                } else {
                    let result = await music.libraryEditing.addAlbums(
                        [album],
                        toCollectionID: candidate.id,
                        collectionTitle: candidate.title
                    )
                    if result != nil {
                        dismiss()
                    }
                }
            }
        } label: {
            HStack(spacing: 12) {
                LibraryItemCoverView(
                    itemID: candidate.id,
                    fallbackKind: .collection,
                    fallbackAlbums: collection?.albums ?? [],
                    fallbackImageTag: candidate.primaryImageTag,
                    radius: 7,
                    pixelSize: 120
                )
                .frame(width: 44, height: 44)

                VStack(alignment: .leading, spacing: 2) {
                    Text(candidate.title)
                        .font(.body.weight(.medium))
                        .foregroundStyle(.primary)
                    Text(
                        candidate.alreadyContainsSelection
                            ? String(localized: "In collection · Tap to remove")
                            : BrowseMetadataFormatter.albumCount(candidate.itemCount)
                    )
                    .font(.caption)
                    .foregroundStyle(.secondary)
                }
                .lineLimit(1)

                Spacer(minLength: 0)

                Image(systemName: candidate.alreadyContainsSelection ? "checkmark.circle.fill" : "plus.circle")
                    .foregroundStyle(Color.accentColor)
            }
            .contentShape(.rect)
        }
        .buttonStyle(.plain)
    }
}

// MARK: - Playlist Create & Edit Sheet

struct PlaylistEditorSheet: View {
    enum Mode {
        case create(initialSongs: [Song])
        case edit(playlistID: String, fallbackTitle: String)
    }

    @Environment(MusicModel.self) private var music
    @Environment(\.dismiss) private var dismiss

    let mode: Mode
    var suggestedName: String = ""
    var onComplete: (() -> Void)? = nil
    var onDeleted: (() -> Void)? = nil

    @State private var name = ""
    @State private var isPublic = false
    @State private var overview = ""
    @State private var pendingCover: LibraryCoverImagePayload?
    @State private var pendingRemoveExistingCover = false
    @State private var coverError: String?
    @State private var loadedSnapshot: ServerPlaylistSnapshot?
    @State private var preparation = CoverPreparation()
    @State private var loadAttempt = 0
    @State private var seeded = false
    @State private var savedName = ""
    @State private var savedOverview = ""
    @State private var savedVisibility: Bool?
    private var needsMetadata: Bool { isEditing && loadedSnapshot == nil }
    @State private var isLoadingMetadata = false
    @State private var confirmDelete = false

    private var isEditing: Bool {
        if case .edit = mode { return true }
        return false
    }

    private var editingPlaylistID: String? {
        if case let .edit(id, _) = mode { return id }
        return nil
    }

    private var initialSongs: [Song] {
        if case let .create(songs) = mode { return songs }
        return []
    }

    private var trimmedName: String {
        name.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private var fallbackAlbums: [Album] {
        if let id = editingPlaylistID,
           let playlist = music.library.playlists.first(where: { $0.id == id }),
           let first = playlist.songs.first {
            return [first.album]
        }
        if let first = initialSongs.first {
            return [first.album]
        }
        return []
    }

    private var hasExistingCover: Bool {
        guard let id = editingPlaylistID else { return false }
        let tag = music.libraryEditing.primaryImageTag(
            for: id,
            fallback: loadedSnapshot?.metadata.primaryImageTag
        )
        return !(tag?.isEmpty ?? true)
    }

    var body: some View {
        NavigationStack {
            Form {
                Section("Playlist Details") {
                    TextField("Playlist Name", text: $name)
                        #if os(iOS)
                        .textInputAutocapitalization(.words)
                        #endif

                    Toggle(isOn: $isPublic) {
                        VStack(alignment: .leading, spacing: 2) {
                            Text("Public Playlist")
                            Text("Allow other users on this Jellyfin server to view this playlist.")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                    }
                    .disabled(isEditing && loadedSnapshot?.metadata.isPublic == nil)

                    TextField("Description (Optional)", text: $overview, axis: .vertical)
                        .lineLimit(2...5)
                }

                if !initialSongs.isEmpty {
                    Section {
                        LabeledContent(
                            "Initial Songs",
                            value: BrowseMetadataFormatter.songCount(initialSongs.count)
                        )
                    }
                }

                LibraryCoverPickerSection(
                    itemID: editingPlaylistID,
                    kind: .playlist,
                    fallbackAlbums: fallbackAlbums,
                    hasExistingRemoteCover: hasExistingCover,
                    pendingCover: $pendingCover,
                    pendingRemoveExistingCover: $pendingRemoveExistingCover,
                    coverError: $coverError,
                    preparation: preparation
                )

                if let playlistID = editingPlaylistID {
                    Section {
                        Button("Delete Playlist", role: .destructive) {
                            confirmDelete = true
                        }
                    } footer: {
                        Text("Deleting a playlist removes only the playlist from Jellyfin. Your songs remain in your library.")
                    }
                    .confirmationDialog(
                        "Delete \"\(savedName)\"?",
                        isPresented: $confirmDelete,
                        titleVisibility: .visible
                    ) {
                        Button("Delete Playlist", role: .destructive) {
                            Task {
                                let title = savedName
                                let deleted = await music.libraryEditing.deletePlaylist(playlistID: playlistID, title: title)
                                if deleted != nil {
                                    dismiss()
                                    onDeleted?()
                                }
                            }
                        }
                        Button("Cancel", role: .cancel) {}
                    } message: {
                        Text("Songs in your Jellyfin library will not be deleted.")
                    }
                }
            }
            .formStyle(.grouped)
            .disabled(needsMetadata || music.libraryEditing.isBusy)
            .onDisappear { preparation.cancel() }
            .navigationTitle(isEditing ? "Edit Playlist" : "New Playlist")
            #if os(iOS)
            .navigationBarTitleDisplayMode(.inline)
            #endif
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button(isEditing ? "Save" : "Create") {
                        Task { await save() }
                    }
                    .disabled(trimmedName.isEmpty || music.libraryEditing.isBusy || needsMetadata || preparation.task != nil)
                }
            }
            .overlay {
                if music.libraryEditing.isBusy || isLoadingMetadata {
                    ProgressView(music.libraryEditing.busyMessage ?? String(localized: "Loading…"))
                        .padding(16)
                        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 12))
                } else if needsMetadata {
                    Button("Retry") { loadAttempt += 1 }
                        .buttonStyle(.borderedProminent)
                }
            }
            .task(id: loadAttempt) {
                guard !seeded else { return }
                switch mode {
                case .create:
                    seeded = true
                    if name.isEmpty && !suggestedName.isEmpty {
                        name = suggestedName
                    }
                case let .edit(playlistID, fallbackTitle):
                    name = fallbackTitle
                    isLoadingMetadata = true
                    defer { isLoadingMetadata = false }
                    if let snapshot = await music.libraryEditing.loadPlaylistSnapshot(playlistID: playlistID) {
                        guard !Task.isCancelled else { return }
                        seeded = true
                        loadedSnapshot = snapshot
                        if !snapshot.metadata.name.isEmpty {
                            name = snapshot.metadata.name
                        }
                        savedVisibility = snapshot.metadata.isPublic
                        isPublic = savedVisibility ?? false
                        overview = snapshot.metadata.overview ?? ""
                        savedName = name
                        savedOverview = overview.trimmingCharacters(in: .whitespacesAndNewlines)
                    }
                }
            }
        }
        .libraryEditingErrors(music.libraryEditing)
        #if os(macOS)
        .frame(minWidth: 440, idealWidth: 480, minHeight: 420, idealHeight: 520)
        #endif
    }

    private func save() async {
        guard !needsMetadata, preparation.task == nil else { return }
        let trimmedOverview = overview.trimmingCharacters(in: .whitespacesAndNewlines)
        switch mode {
        case let .create(initialSongs):
            let result = await music.libraryEditing.createPlaylist(
                name: trimmedName,
                isPublic: isPublic,
                overview: trimmedOverview.isEmpty ? nil : trimmedOverview,
                initialSongs: initialSongs,
                coverImage: pendingCover
            )
            if result != nil {
                dismiss()
                onComplete?()
            }

        case let .edit(playlistID, _):
            let nameChanged = trimmedName != savedName.trimmingCharacters(in: .whitespacesAndNewlines)
            let overviewChanged = trimmedOverview != savedOverview
            let visibilityChange = savedVisibility.flatMap { $0 == isPublic ? nil : isPublic }
            if nameChanged || overviewChanged || visibilityChange != nil {
                guard await music.libraryEditing.updatePlaylist(
                    playlistID: playlistID,
                    name: nameChanged ? trimmedName : nil,
                    isPublic: visibilityChange,
                    overview: overviewChanged ? trimmedOverview : nil
                ) != nil else { return }
                if nameChanged { savedName = trimmedName }
                savedOverview = trimmedOverview
                if let visibilityChange { savedVisibility = visibilityChange }
            }

            if let pendingCover {
                let coverResult = await music.libraryEditing.uploadCover(
                    itemID: playlistID,
                    kind: .playlist,
                    image: pendingCover,
                    title: trimmedName
                )
                guard coverResult != nil else { return }
            } else if pendingRemoveExistingCover {
                let coverResult = await music.libraryEditing.removeCover(
                    itemID: playlistID,
                    kind: .playlist,
                    title: trimmedName
                )
                guard coverResult != nil else { return }
            }

            dismiss()
            onComplete?()
        }
    }
}

// MARK: - Album Collection Create & Edit Sheet

struct CollectionEditorSheet: View {
    enum Mode {
        case create(initialAlbums: [Album])
        case edit(collectionID: String, fallbackTitle: String)
    }

    @Environment(MusicModel.self) private var music
    @Environment(\.dismiss) private var dismiss

    let mode: Mode
    var suggestedName: String = ""
    var onComplete: (() -> Void)? = nil
    var onDeleted: (() -> Void)? = nil

    @State private var name = ""
    @State private var overview = ""
    @State private var selectedAlbumIDs: Set<Album.ID> = []
    @State private var albumSearch = ""
    @State private var pendingCover: LibraryCoverImagePayload?
    @State private var pendingRemoveExistingCover = false
    @State private var coverError: String?
    @State private var loadedSnapshot: ServerCollectionSnapshot?
    @State private var preparation = CoverPreparation()
    @State private var loadAttempt = 0
    @State private var seeded = false
    @State private var savedName = ""
    @State private var savedOverview = ""
    private var needsMetadata: Bool { isEditing && loadedSnapshot == nil }
    @State private var isLoadingMetadata = false
    @State private var confirmDelete = false

    private var isEditing: Bool {
        if case .edit = mode { return true }
        return false
    }

    private var editingCollectionID: String? {
        if case let .edit(id, _) = mode { return id }
        return nil
    }

    private var trimmedName: String {
        name.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private var jellyfinAlbums: [Album] {
        guard case let .create(initialAlbums) = mode else { return [] }
        var seen = Set<Album.ID>()
        return (initialAlbums + music.library.albums).filter {
            LibraryEditingIDResolver.jellyfinAlbumID(for: $0) != nil && seen.insert($0.id).inserted
        }
    }

    private func filteredAlbums(_ jellyfinAlbums: [Album]) -> [Album] {
        let term = albumSearch.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !term.isEmpty else { return Array(jellyfinAlbums.prefix(40)) }
        return jellyfinAlbums.filter {
            $0.title.localizedStandardContains(term) || $0.artist.localizedStandardContains(term)
        }
    }

    private func fallbackAlbums(_ jellyfinAlbums: [Album]) -> [Album] {
        if let id = editingCollectionID,
           let collection = music.albumCollections.first(where: { $0.id == id }) {
            return collection.albums
        }
        return jellyfinAlbums.filter { selectedAlbumIDs.contains($0.id) }
    }

    private var hasExistingCover: Bool {
        guard let id = editingCollectionID else { return false }
        let tag = music.libraryEditing.primaryImageTag(
            for: id,
            fallback: loadedSnapshot?.metadata.primaryImageTag
        )
        return !(tag?.isEmpty ?? true)
    }

    var body: some View {
        let albums = jellyfinAlbums
        NavigationStack {
            Form {
                Section("Collection Details") {
                    TextField("Collection Name", text: $name)
                        #if os(iOS)
                        .textInputAutocapitalization(.words)
                        #endif

                    TextField("Description (Optional)", text: $overview, axis: .vertical)
                        .lineLimit(2...5)
                }

                LibraryCoverPickerSection(
                    itemID: editingCollectionID,
                    kind: .collection,
                    fallbackAlbums: fallbackAlbums(albums),
                    hasExistingRemoteCover: hasExistingCover,
                    pendingCover: $pendingCover,
                    pendingRemoveExistingCover: $pendingRemoveExistingCover,
                    coverError: $coverError,
                    preparation: preparation
                )

                if !isEditing && !albums.isEmpty {
                    Section {
                        TextField("Filter albums to include…", text: $albumSearch)
                        ForEach(filteredAlbums(albums)) { album in
                            let isSelected = selectedAlbumIDs.contains(album.id)
                            Button {
                                if isSelected {
                                    selectedAlbumIDs.remove(album.id)
                                } else {
                                    selectedAlbumIDs.insert(album.id)
                                }
                            } label: {
                                HStack(spacing: 10) {
                                    Cover(album: album, radius: 5, pixelSize: 100)
                                        .frame(width: 36, height: 36)
                                    VStack(alignment: .leading, spacing: 1) {
                                        Text(album.title)
                                            .font(.subheadline.weight(.medium))
                                            .foregroundStyle(.primary)
                                        Text(album.artist)
                                            .font(.caption)
                                            .foregroundStyle(.secondary)
                                    }
                                    .lineLimit(1)
                                    Spacer(minLength: 0)
                                    Image(systemName: isSelected ? "checkmark.circle.fill" : "circle")
                                        .foregroundStyle(isSelected ? Color.accentColor : .secondary)
                                }
                                .contentShape(.rect)
                            }
                            .buttonStyle(.plain)
                        }
                    } header: {
                        Text(selectedAlbumIDs.isEmpty ? "Initial Albums (Optional)" : "Initial Albums (\(selectedAlbumIDs.count) selected)")
                    }
                }

                if let collectionID = editingCollectionID {
                    Section {
                        Button("Delete Collection", role: .destructive) {
                            confirmDelete = true
                        }
                    } footer: {
                        Text("Deleting a collection removes only the collection from Jellyfin. Your albums remain in your library.")
                    }
                    .confirmationDialog(
                        "Delete \"\(savedName)\"?",
                        isPresented: $confirmDelete,
                        titleVisibility: .visible
                    ) {
                        Button("Delete Collection", role: .destructive) {
                            Task {
                                let title = savedName
                                let deleted = await music.libraryEditing.deleteCollection(collectionID: collectionID, title: title)
                                if deleted != nil {
                                    dismiss()
                                    onDeleted?()
                                }
                            }
                        }
                        Button("Cancel", role: .cancel) {}
                    } message: {
                        Text("Albums in your Jellyfin library will not be deleted.")
                    }
                }
            }
            .formStyle(.grouped)
            .disabled(needsMetadata || music.libraryEditing.isBusy)
            .onDisappear { preparation.cancel() }
            .navigationTitle(isEditing ? "Edit Collection" : "New Collection")
            #if os(iOS)
            .navigationBarTitleDisplayMode(.inline)
            #endif
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button(isEditing ? "Save" : "Create") {
                        Task { await save() }
                    }
                    .disabled(trimmedName.isEmpty || music.libraryEditing.isBusy || needsMetadata || preparation.task != nil)
                }
            }
            .overlay {
                if music.libraryEditing.isBusy || isLoadingMetadata {
                    ProgressView(music.libraryEditing.busyMessage ?? String(localized: "Loading…"))
                        .padding(16)
                        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 12))
                } else if needsMetadata {
                    Button("Retry") { loadAttempt += 1 }
                        .buttonStyle(.borderedProminent)
                }
            }
            .task(id: loadAttempt) {
                guard !seeded else { return }
                switch mode {
                case let .create(initialAlbums):
                    seeded = true
                    if name.isEmpty && !suggestedName.isEmpty {
                        name = suggestedName
                    }
                    selectedAlbumIDs = Set(initialAlbums.map(\.id))
                case let .edit(collectionID, fallbackTitle):
                    name = fallbackTitle
                    isLoadingMetadata = true
                    defer { isLoadingMetadata = false }
                    if let snapshot = await music.libraryEditing.loadCollectionSnapshot(collectionID: collectionID) {
                        guard !Task.isCancelled else { return }
                        seeded = true
                        loadedSnapshot = snapshot
                        if !snapshot.metadata.name.isEmpty {
                            name = snapshot.metadata.name
                        }
                        overview = snapshot.metadata.overview ?? ""
                        savedName = name
                        savedOverview = overview.trimmingCharacters(in: .whitespacesAndNewlines)
                    }
                }
            }
        }
        .libraryEditingErrors(music.libraryEditing)
        #if os(macOS)
        .frame(minWidth: 440, idealWidth: 500, minHeight: 460, idealHeight: 560)
        #endif
    }

    private func save() async {
        guard !needsMetadata, preparation.task == nil else { return }
        let trimmedOverview = overview.trimmingCharacters(in: .whitespacesAndNewlines)
        switch mode {
        case .create:
            let albums = jellyfinAlbums.filter { selectedAlbumIDs.contains($0.id) }
            let result = await music.libraryEditing.createCollection(
                name: trimmedName,
                overview: trimmedOverview.isEmpty ? nil : trimmedOverview,
                initialAlbums: albums,
                coverImage: pendingCover
            )
            if result != nil {
                dismiss()
                onComplete?()
            }

        case let .edit(collectionID, _):
            let nameChanged = trimmedName != savedName.trimmingCharacters(in: .whitespacesAndNewlines)
            let overviewChanged = trimmedOverview != savedOverview
            if nameChanged || overviewChanged {
                guard await music.libraryEditing.updateCollection(
                    collectionID: collectionID,
                    name: nameChanged ? trimmedName : nil,
                    overview: overviewChanged ? trimmedOverview : nil
                ) != nil else { return }
                if nameChanged { savedName = trimmedName }
                savedOverview = trimmedOverview
            }

            if let pendingCover {
                let coverResult = await music.libraryEditing.uploadCover(
                    itemID: collectionID,
                    kind: .collection,
                    image: pendingCover,
                    title: trimmedName
                )
                guard coverResult != nil else { return }
            } else if pendingRemoveExistingCover {
                let coverResult = await music.libraryEditing.removeCover(
                    itemID: collectionID,
                    kind: .collection,
                    title: trimmedName
                )
                guard coverResult != nil else { return }
            }

            dismiss()
            onComplete?()
        }
    }
}

// MARK: - Add Albums to Existing Collection Sheet

struct CollectionAlbumPickerSheet: View {
    @Environment(MusicModel.self) private var music
    @Environment(\.dismiss) private var dismiss

    let collectionID: String
    let collectionTitle: String

    @State private var query = ""
    @State private var selectedAlbumIDs: Set<Album.ID> = []

    private var existingRawAlbumIDs: Set<String> {
        if let snapshot = music.libraryEditing.collectionSnapshots[collectionID] {
            return Set(snapshot.albums.map { JellyfinIdentity.normalize($0.albumID) })
        }
        let albums = music.albumCollections.first(where: { $0.id == collectionID })?.albums ?? []
        return Set(LibraryEditingIDResolver.uniqueJellyfinAlbumIDs(for: albums).map(JellyfinIdentity.normalize))
    }

    private var availableAlbums: [Album] {
        let jellyfinAlbums = music.library.albums.filter { LibraryEditingIDResolver.jellyfinAlbumID(for: $0) != nil }
        let term = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !term.isEmpty else { return jellyfinAlbums }
        return jellyfinAlbums.filter {
            $0.title.localizedStandardContains(term) || $0.artist.localizedStandardContains(term)
        }
    }

    var body: some View {
        NavigationStack {
            let existing = existingRawAlbumIDs
            List(availableAlbums) { album in
                let rawID = LibraryEditingIDResolver.jellyfinAlbumID(for: album).map(JellyfinIdentity.normalize)
                let alreadyInCollection = rawID.map { existing.contains($0) } ?? false
                let isSelected = selectedAlbumIDs.contains(album.id)

                Button {
                    guard !alreadyInCollection else { return }
                    if isSelected {
                        selectedAlbumIDs.remove(album.id)
                    } else {
                        selectedAlbumIDs.insert(album.id)
                    }
                } label: {
                    HStack(spacing: 12) {
                        Cover(album: album, radius: 6, pixelSize: 120)
                            .frame(width: 44, height: 44)
                        VStack(alignment: .leading, spacing: 2) {
                            Text(album.title)
                                .font(.body.weight(.medium))
                                .foregroundStyle(.primary)
                            Text(alreadyInCollection ? "\(album.artist) · Already in collection" : album.artist)
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                        .lineLimit(1)
                        Spacer(minLength: 0)
                        if alreadyInCollection {
                            Image(systemName: "checkmark")
                                .foregroundStyle(.secondary)
                        } else {
                            Image(systemName: isSelected ? "checkmark.circle.fill" : "circle")
                                .foregroundStyle(isSelected ? Color.accentColor : .secondary)
                        }
                    }
                    .contentShape(.rect)
                }
                .buttonStyle(.plain)
                .disabled(alreadyInCollection)
            }
            .searchable(text: $query, prompt: "Search albums")
            .navigationTitle("Add Albums")
            #if os(iOS)
            .navigationBarTitleDisplayMode(.inline)
            #endif
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Add (\(selectedAlbumIDs.count))") {
                        Task {
                            let albumsToAdd = music.library.albums.filter { selectedAlbumIDs.contains($0.id) }
                            let result = await music.libraryEditing.addAlbums(
                                albumsToAdd,
                                toCollectionID: collectionID,
                                collectionTitle: collectionTitle
                            )
                            if result != nil {
                                dismiss()
                            }
                        }
                    }
                    .disabled(selectedAlbumIDs.isEmpty || music.libraryEditing.isBusy)
                }
            }
            .task {
                _ = await music.libraryEditing.loadCollectionSnapshot(collectionID: collectionID)
            }
        }
        .libraryEditingErrors(music.libraryEditing)
        #if os(macOS)
        .frame(minWidth: 420, idealWidth: 480, minHeight: 420, idealHeight: 520)
        #endif
    }
}
