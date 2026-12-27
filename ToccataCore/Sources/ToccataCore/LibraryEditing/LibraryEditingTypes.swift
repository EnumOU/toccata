import Foundation

// MARK: - Kinds & Identifiers

/// Editable Jellyfin library container types managed by Toccata.
public enum LibraryEditingItemKind: String, CaseIterable, Codable, Hashable, Sendable {
    case playlist
    case collection

    public var displayName: String {
        switch self {
        case .playlist: return String(localized: "Playlist")
        case .collection: return String(localized: "Collection")
        }
    }

    public var jellyfinItemType: String {
        switch self {
        case .playlist: return "Playlist"
        case .collection: return "BoxSet"
        }
    }
}

/// Safe extraction and validation of Jellyfin item identifiers used in path and query parameters.
public enum LibraryEditingIDResolver: Sendable {
    public static let jellyfinPrefix = "jf:"

    /// Strips an optional `jf:` prefix and validates that the resulting ID is safe for URL path/query interpolation.
    public static func rawJellyfinID(from identifier: String) -> String? {
        let stripped: String
        if identifier.hasPrefix(jellyfinPrefix) {
            stripped = String(identifier.dropFirst(jellyfinPrefix.count))
        } else {
            stripped = identifier
        }
        let trimmed = stripped.trimmingCharacters(in: .whitespacesAndNewlines)
        guard isSafeServerItemID(trimmed) else { return nil }
        return trimmed
    }

    /// Resolves the raw Jellyfin audio item ID for a `Song`.
    public static func jellyfinTrackID(for song: Song) -> String? {
        if let direct = song.track.jellyfinID {
            return rawJellyfinID(from: direct)
        }
        guard song.id.hasPrefix(jellyfinPrefix) else { return nil }
        return rawJellyfinID(from: song.id)
    }

    /// Resolves the raw Jellyfin album ID for an `Album` (`jf:<id>`).
    public static func jellyfinAlbumID(for album: Album) -> String? {
        guard album.id.hasPrefix(jellyfinPrefix) else { return nil }
        return rawJellyfinID(from: album.id)
    }

    /// Resolves raw Jellyfin track IDs for every Jellyfin-backed song in an array, preserving order and duplicates.
    public static func jellyfinTrackIDs(for songs: [Song]) -> [String] {
        songs.compactMap { jellyfinTrackID(for: $0) }
    }

    /// Resolves raw Jellyfin album IDs for every Jellyfin-backed album, preserving order and removing duplicates.
    public static func uniqueJellyfinAlbumIDs(for albums: [Album]) -> [String] {
        var seen: Set<String> = []
        var result: [String] = []
        result.reserveCapacity(albums.count)
        for album in albums {
            guard let id = jellyfinAlbumID(for: album) else { continue }
            let normalized = JellyfinIdentity.normalize(id)
            if seen.insert(normalized).inserted {
                result.append(id)
            }
        }
        return result
    }

    /// Validates a Jellyfin item or playlist entry identifier before inserting it into URL paths or queries.
    public static func isSafeServerItemID(_ raw: String) -> Bool {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, trimmed == raw else { return false }
        guard !trimmed.contains("/"),
              !trimmed.contains("\\"),
              !trimmed.contains("?"),
              !trimmed.contains("#"),
              !trimmed.contains("&"),
              !trimmed.contains("%"),
              !trimmed.contains(".."),
              !trimmed.contains("::"),
              trimmed.rangeOfCharacter(from: .whitespacesAndNewlines) == nil
        else {
            return false
        }
        return true
    }

    /// Compares two Jellyfin identifiers ignoring hyphenation and ASCII case differences.
    public static func idsMatch(_ lhs: String, _ rhs: String) -> Bool {
        JellyfinIdentity.matches(lhs, rhs)
    }
}

// MARK: - Sanitized Errors

/// Sanitized error surface for playlist and collection editing.
///
/// Never embeds raw server URLs, hostnames, ports, usernames, or access tokens.
public enum LibraryEditingError: Error, LocalizedError, Equatable, Sendable {
    case notConnected
    case staleSession
    case invalidItemID
    case invalidName
    case emptySelection
    case invalidImageData(String)
    case unsupportedImageFormat
    case entryNotFound
    case unsafeMediaDeletionBlocked
    case unauthorized
    case playlistUnavailable
    case endpointNotFound
    case httpStatus(Int)
    case networkUnavailable
    case uncertainOutcomeUnresolved
    case partialEdit(acknowledged: Int, total: Int)
    case invalidResponse
    case crossOriginRedirectBlocked
    case cancelled

    public var errorDescription: String? {
        switch self {
        case .notConnected:
            return String(localized: "Sign in to your Jellyfin server to edit playlists and collections.")
        case .staleSession:
            return String(localized: "Your account session changed before the edit finished. Try again.")
        case .invalidItemID:
            return String(localized: "This item is not backed by a valid Jellyfin identifier.")
        case .invalidName:
            return String(localized: "Enter a name before saving.")
        case .emptySelection:
            return String(localized: "Select at least one Jellyfin item to continue.")
        case let .invalidImageData(reason):
            return reason
        case .unsupportedImageFormat:
            return String(localized: "Choose a JPEG, PNG, or WebP image for the custom cover.")
        case .entryNotFound:
            return String(localized: "That entry is no longer in the playlist on the server. The list has been refreshed.")
        case .unsafeMediaDeletionBlocked:
            return String(localized: "Blocked deletion because the server item is not a playlist or collection. Media files were not touched.")
        case .unauthorized:
            return String(localized: "Your Jellyfin account does not have permission for this edit, or the session expired.")
        case .playlistUnavailable:
            return String(localized: "This playlist was deleted or is no longer available.")
        case .endpointNotFound:
            return String(localized: "The Jellyfin editing endpoint was not found. Verify the server version and base path.")
        case let .httpStatus(code):
            return String(localized: "Jellyfin returned HTTP \(code) while saving changes.")
        case .networkUnavailable:
            return String(localized: "Could not reach the Jellyfin server. Check your connection and try again.")
        case let .partialEdit(acknowledged, total):
            return String(localized: "Jellyfin acknowledged requests for \(acknowledged) of \(total) items before the edit stopped. Refresh before trying again.")
        case .uncertainOutcomeUnresolved:
            return String(localized: "The server response was interrupted and Toccata could not verify the current server state. Refresh before trying again.")
        case .invalidResponse:
            return String(localized: "Received an unexpected response from the Jellyfin server.")
        case .crossOriginRedirectBlocked:
            return String(localized: "Blocked an unsafe redirect to a different server origin.")
        case .cancelled:
            return String(localized: "The edit was cancelled.")
        }
    }
}

// MARK: - Cover Image Payload

/// Supported image formats accepted by Jellyfin's `POST /Items/{itemId}/Images/Primary` endpoint.
public enum LibraryCoverImageFormat: String, CaseIterable, Hashable, Sendable {
    case jpeg = "image/jpeg"
    case png = "image/png"
    case webp = "image/webp"

    public var mimeType: String { rawValue }

    /// Detects JPEG, PNG, or WebP from leading magic bytes.
    public static func detect(from data: Data) -> LibraryCoverImageFormat? {
        let bytes = [UInt8](data.prefix(12))
        if bytes.count >= 3, bytes[0] == 0xFF, bytes[1] == 0xD8, bytes[2] == 0xFF {
            return .jpeg
        }
        if bytes.count >= 8,
           bytes[0] == 0x89, bytes[1] == 0x50, bytes[2] == 0x4E, bytes[3] == 0x47,
           bytes[4] == 0x0D, bytes[5] == 0x0A, bytes[6] == 0x1A, bytes[7] == 0x0A {
            return .png
        }
        if bytes.count >= 12,
           bytes[0] == 0x52, bytes[1] == 0x49, bytes[2] == 0x46, bytes[3] == 0x46, // RIFF
           bytes[8] == 0x57, bytes[9] == 0x45, bytes[10] == 0x42, bytes[11] == 0x50 { // WEBP
            return .webp
        }
        return nil
    }
}

/// Validated custom cover payload ready for Base64 upload to Jellyfin.
public struct LibraryCoverImagePayload: Equatable, Sendable {
    public static let maxByteCount = 15 * 1024 * 1024

    public let data: Data
    public let format: LibraryCoverImageFormat

    public var mimeType: String { format.mimeType }

    public init(data: Data, format: LibraryCoverImageFormat? = nil) throws {
        guard !data.isEmpty else {
            throw LibraryEditingError.invalidImageData("The selected cover image is empty.")
        }
        guard data.count <= Self.maxByteCount else {
            throw LibraryEditingError.invalidImageData("The selected cover image exceeds the 15 MB upload limit.")
        }
        if let detected = LibraryCoverImageFormat.detect(from: data) {
            if let format, format != detected {
                throw LibraryEditingError.unsupportedImageFormat
            }
            self.format = detected
        } else if let format {
            self.format = format
        } else {
            throw LibraryEditingError.unsupportedImageFormat
        }
        self.data = data
    }
}

// MARK: - Authoritative Server Snapshots

/// Single entry inside a Jellyfin playlist, keyed by its unique `PlaylistItemId` so
/// duplicate occurrences of the same track can be individually moved or removed.
public struct ServerPlaylistEntry: Identifiable, Hashable, Sendable {
    public let playlistItemID: String
    public let trackID: String
    public let position: Int
    public let title: String?
    public let artist: String?
    public let albumTitle: String?
    public let albumID: String?
    public let durationSeconds: Double?

    public var id: String { playlistItemID }

    public init(
        playlistItemID: String,
        trackID: String,
        position: Int,
        title: String? = nil,
        artist: String? = nil,
        albumTitle: String? = nil,
        albumID: String? = nil,
        durationSeconds: Double? = nil
    ) {
        self.playlistItemID = playlistItemID
        self.trackID = trackID
        self.position = position
        self.title = title
        self.artist = artist
        self.albumTitle = albumTitle
        self.albumID = albumID
        self.durationSeconds = durationSeconds
    }
}

/// Authoritative playlist metadata returned by Jellyfin.
public struct ServerPlaylistMetadata: Identifiable, Hashable, Sendable {
    public let id: String
    public let name: String
    public let overview: String?
    public let isPublic: Bool?
    public let primaryImageTag: String?
    public let itemCount: Int?
    public let canEdit: Bool?

    public init(
        id: String,
        name: String,
        overview: String? = nil,
        isPublic: Bool? = nil,
        primaryImageTag: String? = nil,
        itemCount: Int? = nil,
        canEdit: Bool? = nil
    ) {
        self.id = id
        self.name = name
        self.overview = overview
        self.isPublic = isPublic
        self.primaryImageTag = primaryImageTag
        self.itemCount = itemCount
        self.canEdit = canEdit
    }
}

/// Authoritative playlist metadata plus ordered server entries (`PlaylistItemId` + track ID).
public struct ServerPlaylistSnapshot: Equatable, Sendable {
    public let metadata: ServerPlaylistMetadata
    public let entries: [ServerPlaylistEntry]

    public var id: String { metadata.id }

    public init(metadata: ServerPlaylistMetadata, entries: [ServerPlaylistEntry]) {
        self.metadata = metadata
        self.entries = entries
    }
}

/// Authoritative Jellyfin album collection (BoxSet) metadata.
public struct ServerCollectionMetadata: Identifiable, Hashable, Sendable {
    public let id: String
    public let name: String
    public let overview: String?
    public let primaryImageTag: String?
    public let itemCount: Int?

    public init(
        id: String,
        name: String,
        overview: String? = nil,
        primaryImageTag: String? = nil,
        itemCount: Int? = nil
    ) {
        self.id = id
        self.name = name
        self.overview = overview
        self.primaryImageTag = primaryImageTag
        self.itemCount = itemCount
    }
}

/// Direct album member of a Jellyfin BoxSet collection.
public struct ServerCollectionAlbumEntry: Identifiable, Hashable, Sendable {
    public let albumID: String
    public let title: String
    public let artistName: String?
    public let productionYear: Int?
    public let primaryImageTag: String?

    public var id: String { albumID }

    public init(
        albumID: String,
        title: String,
        artistName: String? = nil,
        productionYear: Int? = nil,
        primaryImageTag: String? = nil
    ) {
        self.albumID = albumID
        self.title = title
        self.artistName = artistName
        self.productionYear = productionYear
        self.primaryImageTag = primaryImageTag
    }
}

/// Authoritative Jellyfin album collection metadata plus direct album members.
public struct ServerCollectionSnapshot: Equatable, Sendable {
    public let metadata: ServerCollectionMetadata
    public let albums: [ServerCollectionAlbumEntry]

    public var id: String { metadata.id }

    public init(metadata: ServerCollectionMetadata, albums: [ServerCollectionAlbumEntry]) {
        self.metadata = metadata
        self.albums = albums
    }
}

// MARK: - Edit Operation Results

// A nil snapshot means the edit succeeded but the subsequent refresh failed.
// Never retry a mutation to recover a missing snapshot.

public struct PlaylistCreateResult: Equatable, Sendable {
    public let playlistID: String
    public let snapshot: ServerPlaylistSnapshot?
    public let reconciledAfterUncertainResponse: Bool
    public let overviewNotConfirmed: Bool
    public let coverUploaded: Bool
    public let memberWarning: LibraryEditingError?

    public init(
        playlistID: String,
        snapshot: ServerPlaylistSnapshot?,
        reconciledAfterUncertainResponse: Bool = false,
        overviewNotConfirmed: Bool = false,
        coverUploaded: Bool = false,
        memberWarning: LibraryEditingError? = nil
    ) {
        self.playlistID = playlistID
        self.snapshot = snapshot
        self.reconciledAfterUncertainResponse = reconciledAfterUncertainResponse
        self.overviewNotConfirmed = overviewNotConfirmed
        self.coverUploaded = coverUploaded
        self.memberWarning = memberWarning
    }
}

public struct PlaylistUpdateResult: Equatable, Sendable {
    public let snapshot: ServerPlaylistSnapshot?
    public let reconciledAfterUncertainResponse: Bool

    public init(snapshot: ServerPlaylistSnapshot?, reconciledAfterUncertainResponse: Bool = false) {
        self.snapshot = snapshot
        self.reconciledAfterUncertainResponse = reconciledAfterUncertainResponse
    }
}

public struct PlaylistAddResult: Equatable, Sendable {
    public let playlistID: String
    public let playlistTitle: String
    public let addedTrackIDs: [String]
    public let addedEntryIDs: [String]
    /// Unfulfilled requests for tracks that were in the playlist before the first write.
    public let alreadyPresentCount: Int
    public let snapshot: ServerPlaylistSnapshot?
    public let reconciledAfterUncertainResponse: Bool

    public init(
        playlistID: String,
        playlistTitle: String,
        addedTrackIDs: [String],
        addedEntryIDs: [String],
        alreadyPresentCount: Int = 0,
        snapshot: ServerPlaylistSnapshot?,
        reconciledAfterUncertainResponse: Bool = false
    ) {
        self.playlistID = playlistID
        self.playlistTitle = playlistTitle
        self.addedTrackIDs = addedTrackIDs
        self.addedEntryIDs = addedEntryIDs
        self.alreadyPresentCount = alreadyPresentCount
        self.snapshot = snapshot
        self.reconciledAfterUncertainResponse = reconciledAfterUncertainResponse
    }
}

public struct PlaylistRemoveResult: Equatable, Sendable {
    public let playlistID: String
    public let removedEntryID: String
    public let snapshot: ServerPlaylistSnapshot?
    public let reconciledAfterUncertainResponse: Bool

    public init(
        playlistID: String,
        removedEntryID: String,
        snapshot: ServerPlaylistSnapshot?,
        reconciledAfterUncertainResponse: Bool = false
    ) {
        self.playlistID = playlistID
        self.removedEntryID = removedEntryID
        self.snapshot = snapshot
        self.reconciledAfterUncertainResponse = reconciledAfterUncertainResponse
    }
}

public struct PlaylistMoveResult: Equatable, Sendable {
    public let playlistID: String
    public let movedEntryID: String
    public let fromIndex: Int
    public let toIndex: Int
    public let snapshot: ServerPlaylistSnapshot?
    public let reconciledAfterUncertainResponse: Bool

    public init(
        playlistID: String,
        movedEntryID: String,
        fromIndex: Int,
        toIndex: Int,
        snapshot: ServerPlaylistSnapshot?,
        reconciledAfterUncertainResponse: Bool = false
    ) {
        self.playlistID = playlistID
        self.movedEntryID = movedEntryID
        self.fromIndex = fromIndex
        self.toIndex = toIndex
        self.snapshot = snapshot
        self.reconciledAfterUncertainResponse = reconciledAfterUncertainResponse
    }
}

public struct CollectionCreateResult: Equatable, Sendable {
    public let collectionID: String
    public let snapshot: ServerCollectionSnapshot?
    public let reconciledAfterUncertainResponse: Bool
    public let coverUploaded: Bool
    public let memberWarning: LibraryEditingError?

    public init(
        collectionID: String,
        snapshot: ServerCollectionSnapshot?,
        reconciledAfterUncertainResponse: Bool = false,
        coverUploaded: Bool = false,
        memberWarning: LibraryEditingError? = nil
    ) {
        self.collectionID = collectionID
        self.snapshot = snapshot
        self.reconciledAfterUncertainResponse = reconciledAfterUncertainResponse
        self.coverUploaded = coverUploaded
        self.memberWarning = memberWarning
    }
}

public struct CollectionUpdateResult: Equatable, Sendable {
    public let snapshot: ServerCollectionSnapshot?
    public let reconciledAfterUncertainResponse: Bool

    public init(snapshot: ServerCollectionSnapshot?, reconciledAfterUncertainResponse: Bool = false) {
        self.snapshot = snapshot
        self.reconciledAfterUncertainResponse = reconciledAfterUncertainResponse
    }
}

public struct CollectionMembershipResult: Equatable, Sendable {
    public let collectionID: String
    public let collectionTitle: String
    public let changedAlbumIDs: [String]
    public let alreadySatisfiedAlbumIDs: [String]
    public let snapshot: ServerCollectionSnapshot?
    public let reconciledAfterUncertainResponse: Bool

    public init(
        collectionID: String,
        collectionTitle: String,
        changedAlbumIDs: [String],
        alreadySatisfiedAlbumIDs: [String],
        snapshot: ServerCollectionSnapshot?,
        reconciledAfterUncertainResponse: Bool = false
    ) {
        self.collectionID = collectionID
        self.collectionTitle = collectionTitle
        self.changedAlbumIDs = changedAlbumIDs
        self.alreadySatisfiedAlbumIDs = alreadySatisfiedAlbumIDs
        self.snapshot = snapshot
        self.reconciledAfterUncertainResponse = reconciledAfterUncertainResponse
    }
}

public struct CoverUpdateResult: Equatable, Sendable {
    public let itemID: String
    public let kind: LibraryEditingItemKind
    public let primaryImageTag: String?
    public let reconciledAfterUncertainResponse: Bool

    public init(
        itemID: String,
        kind: LibraryEditingItemKind,
        primaryImageTag: String?,
        reconciledAfterUncertainResponse: Bool = false
    ) {
        self.itemID = itemID
        self.kind = kind
        self.primaryImageTag = primaryImageTag
        self.reconciledAfterUncertainResponse = reconciledAfterUncertainResponse
    }
}

public struct ItemDeletionResult: Equatable, Sendable {
    public let itemID: String
    public let kind: LibraryEditingItemKind
    public let reconciledAfterUncertainResponse: Bool

    public init(
        itemID: String,
        kind: LibraryEditingItemKind,
        reconciledAfterUncertainResponse: Bool = false
    ) {
        self.itemID = itemID
        self.kind = kind
        self.reconciledAfterUncertainResponse = reconciledAfterUncertainResponse
    }
}

// MARK: - Last-Used Playlist Preference

/// Account-scoped memory of the most recently targeted playlist.
/// Contains only non-sensitive playlist metadata (never credentials or server URLs).
public struct LastUsedPlaylistRecord: Codable, Equatable, Hashable, Sendable {
    public let playlistID: String
    public let playlistTitle: String
    public let updatedAt: Date

    public init(playlistID: String, playlistTitle: String, updatedAt: Date = Date()) {
        self.playlistID = playlistID
        self.playlistTitle = playlistTitle
        self.updatedAt = updatedAt
    }
}

// MARK: - Searchable Destination Picker Helpers

/// Searchable playlist or album collection destination candidate.
public struct LibraryEditingDestinationCandidate: Identifiable, Hashable, Sendable {
    public let id: String
    public let title: String
    public let itemCount: Int
    public let isPublic: Bool?
    public let alreadyContainsSelection: Bool
    public let primaryImageTag: String?

    public init(
        id: String,
        title: String,
        itemCount: Int,
        isPublic: Bool? = nil,
        alreadyContainsSelection: Bool = false,
        primaryImageTag: String? = nil
    ) {
        self.id = id
        self.title = title
        self.itemCount = itemCount
        self.isPublic = isPublic
        self.alreadyContainsSelection = alreadyContainsSelection
        self.primaryImageTag = primaryImageTag
    }
}

/// Deterministic, diacritic-insensitive destination search and ranking for playlist/collection pickers.
public enum LibraryEditingDestinationSearch: Sendable {
    public static func filter(
        _ candidates: [LibraryEditingDestinationCandidate],
        query: String,
        prioritizingID: String? = nil
    ) -> [LibraryEditingDestinationCandidate] {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        let foldedQuery = fold(trimmed)

        let matched: [(candidate: LibraryEditingDestinationCandidate, rank: Int)] = candidates.compactMap { candidate in
            if foldedQuery.isEmpty {
                let isPrioritized = prioritizingID.map { LibraryEditingIDResolver.idsMatch($0, candidate.id) } ?? false
                return (candidate, isPrioritized ? 0 : 1)
            }

            let foldedTitle = fold(candidate.title)
            guard foldedTitle.contains(foldedQuery) else { return nil }

            let rank: Int
            if foldedTitle == foldedQuery {
                rank = 0
            } else if foldedTitle.hasPrefix(foldedQuery) {
                rank = 1
            } else if hasWordPrefix(foldedTitle, matching: foldedQuery) {
                rank = 2
            } else {
                rank = 3
            }
            return (candidate, rank)
        }

        return matched.sorted { lhs, rhs in
            if lhs.rank != rhs.rank {
                return lhs.rank < rhs.rank
            }
            if !foldedQuery.isEmpty, let prioritizingID {
                let leftPrioritized = LibraryEditingIDResolver.idsMatch(prioritizingID, lhs.candidate.id)
                let rightPrioritized = LibraryEditingIDResolver.idsMatch(prioritizingID, rhs.candidate.id)
                if leftPrioritized != rightPrioritized {
                    return leftPrioritized
                }
            }
            let cmp = lhs.candidate.title.localizedStandardCompare(rhs.candidate.title)
            if cmp != .orderedSame {
                return cmp == .orderedAscending
            }
            return lhs.candidate.id < rhs.candidate.id
        }.map(\.candidate)
    }

    private static func fold(_ text: String) -> String {
        text.folding(options: [.caseInsensitive, .diacriticInsensitive, .widthInsensitive], locale: .current)
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private static func hasWordPrefix(_ foldedTitle: String, matching foldedQuery: String) -> Bool {
        foldedTitle.split(whereSeparator: { !$0.isLetter && !$0.isNumber }).contains { word in
            word.hasPrefix(foldedQuery)
        }
    }
}

// MARK: - Duplicate-Safe Playlist Move Calculation

/// A playable row keeps its original server occurrence through filtering and display sorting.
public struct PlaylistEditingOccurrence: Sendable {
    public let entry: ServerPlaylistEntry
    public let song: Song

    public static func resolve(
        entries: [ServerPlaylistEntry],
        songsByTrackID: [String: Song],
        eligibleSongIDs: Set<Song.ID>
    ) -> [Self] {
        entries.compactMap { entry in
            guard let song = songsByTrackID[entry.trackID], eligibleSongIDs.contains(song.id) else { return nil }
            return Self(entry: entry, song: song)
        }
    }
}

/// Translates UI drag-reorder operations (`IndexSet` + SwiftUI pre-removal destination offset)
/// into Jellyfin's `MoveItem` 0-based post-removal target index for a specific `PlaylistItemId`.
public enum PlaylistMoveCalculator: Sendable {
    public struct MoveOperation: Equatable, Sendable {
        public let entryID: String
        public let fromIndex: Int
        public let toIndex: Int

        public init(entryID: String, fromIndex: Int, toIndex: Int) {
            self.entryID = entryID
            self.fromIndex = fromIndex
            self.toIndex = toIndex
        }
    }

    /// Computes the final 0-based index after moving a single element at `fromIndex`
    /// to SwiftUI's `onMove` pre-removal insertion offset `destination`.
    public static func finalIndex(from fromIndex: Int, toSwiftUIDestination destination: Int, count: Int) -> Int? {
        guard count > 0, (0..<count).contains(fromIndex) else { return nil }
        let clampedDestination = min(max(0, destination), count)
        let target = clampedDestination > fromIndex ? clampedDestination - 1 : clampedDestination
        let clampedTarget = min(max(0, target), count - 1)
        guard clampedTarget != fromIndex else { return nil }
        return clampedTarget
    }

    /// Translates a single-row drag in ascending playlist order, retaining the original
    /// server positions even when some entries are hidden from the displayed list.
    public static func resolveVisibleMove(
        entries: [ServerPlaylistEntry],
        from source: Int,
        toSwiftUIDestination destination: Int
    ) -> MoveOperation? {
        guard let target = finalIndex(from: source, toSwiftUIDestination: destination, count: entries.count) else {
            return nil
        }
        return MoveOperation(entryID: entries[source].id, fromIndex: entries[source].position, toIndex: entries[target].position)
    }

    /// Resolves a SwiftUI `.onMove(fromOffsets:toOffset:)` drag on an ordered list of
    /// `ServerPlaylistEntry` items into exact `PlaylistItemId` move commands.
    public static func resolveSwiftUIMove(
        entries: [ServerPlaylistEntry],
        fromOffsets source: IndexSet,
        toOffset destination: Int
    ) -> [MoveOperation] {
        guard !entries.isEmpty, !source.isEmpty else { return [] }
        var working = entries
        let validSource = IndexSet(source.filter { entries.indices.contains($0) })
        guard !validSource.isEmpty else { return [] }

        let movingEntries = validSource.sorted().map { entries[$0] }
        let clampedDestination = min(max(0, destination), entries.count)
        let itemsBeforeDestination = validSource.filter { $0 < clampedDestination }.count
        let baseTarget = clampedDestination - itemsBeforeDestination

        var operations: [MoveOperation] = []
        // Move rows above the insertion point back-to-front, then the rest
        // front-to-back, so each placed row stays at its final index.
        let offsets = (0..<itemsBeforeDestination).reversed() + Array(itemsBeforeDestination..<movingEntries.count)
        for offset in offsets {
            let entry = movingEntries[offset]
            guard let currentIndex = working.firstIndex(where: { $0.playlistItemID == entry.playlistItemID }) else {
                continue
            }
            let targetIndex = min(max(0, baseTarget + offset), working.count - 1)
            guard targetIndex != currentIndex else { continue }
            let removed = working.remove(at: currentIndex)
            working.insert(removed, at: targetIndex)
            operations.append(MoveOperation(entryID: entry.playlistItemID, fromIndex: currentIndex, toIndex: targetIndex))
        }
        return operations
    }

    /// Applies a single entry move locally in memory, matching Jellyfin's `MoveItemAsync` semantics.
    public static func applyingMove(
        to entries: [ServerPlaylistEntry],
        entryID: String,
        toIndex targetIndex: Int
    ) -> [ServerPlaylistEntry]? {
        guard let currentIndex = entries.firstIndex(where: { $0.playlistItemID == entryID }) else {
            return nil
        }
        let clampedTarget = min(max(0, targetIndex), entries.count - 1)
        var updated = entries
        let moved = updated.remove(at: currentIndex)
        updated.insert(moved, at: clampedTarget)
        return updated.enumerated().map { idx, entry in
            ServerPlaylistEntry(
                playlistItemID: entry.playlistItemID,
                trackID: entry.trackID,
                position: idx,
                title: entry.title,
                artist: entry.artist,
                albumTitle: entry.albumTitle,
                albumID: entry.albumID,
                durationSeconds: entry.durationSeconds
            )
        }
    }
}
