import Foundation

// MARK: - Favorite Targets & Sync Results

/// Entity kinds that support Jellyfin favorite synchronization.
public enum LibraryFavoriteTargetKind: String, CaseIterable, Codable, Hashable, Sendable {
    case song
    case album
    case artist
    case playlist

    public var displayName: String {
        switch self {
        case .song: return String(localized: "Song")
        case .album: return String(localized: "Album")
        case .artist: return String(localized: "Artist")
        case .playlist: return String(localized: "Playlist")
        }
    }
}

/// Identifies a single Jellyfin item (song, album, artist, or playlist) for favorite sync.
public struct LibraryFavoriteTarget: Hashable, Sendable, Codable {
    public let kind: LibraryFavoriteTargetKind
    public let itemID: String
    public let songID: Song.ID?
    public let displayTitle: String?

    public init?(
        kind: LibraryFavoriteTargetKind,
        itemID: String,
        songID: Song.ID? = nil,
        displayTitle: String? = nil
    ) {
        guard let rawID = HomeItemIdentity.rawJellyfinID(from: itemID) else {
            return nil
        }
        self.kind = kind
        self.itemID = rawID
        self.songID = songID ?? (kind == .song ? "jf:\(rawID)" : nil)
        self.displayTitle = displayTitle?.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    public static func song(_ song: Song) -> LibraryFavoriteTarget? {
        guard let itemID = song.track.jellyfinID else { return nil }
        return LibraryFavoriteTarget(kind: .song, itemID: itemID, songID: song.id, displayTitle: song.title)
    }

    public static func song(itemID: String, title: String? = nil) -> LibraryFavoriteTarget? {
        LibraryFavoriteTarget(kind: .song, itemID: itemID, displayTitle: title)
    }

    public static func album(_ album: Album) -> LibraryFavoriteTarget? {
        guard let rawID = HomeItemIdentity.jellyfinAlbumID(from: album.id)
            ?? HomeItemIdentity.rawJellyfinID(from: album.id)
        else { return nil }
        return LibraryFavoriteTarget(kind: .album, itemID: rawID, displayTitle: album.title)
    }

    public static func album(_ album: SyncedAlbum) -> LibraryFavoriteTarget? {
        LibraryFavoriteTarget(kind: .album, itemID: album.id, displayTitle: album.title)
    }

    public static func artist(_ artist: SyncedArtist) -> LibraryFavoriteTarget? {
        LibraryFavoriteTarget(kind: .artist, itemID: artist.id, displayTitle: artist.name)
    }

    public static func artist(id: String, name: String? = nil) -> LibraryFavoriteTarget? {
        LibraryFavoriteTarget(kind: .artist, itemID: id, displayTitle: name)
    }

    public static func playlist(_ playlist: Playlist) -> LibraryFavoriteTarget? {
        LibraryFavoriteTarget(kind: .playlist, itemID: playlist.id, displayTitle: playlist.title)
    }

    public static func playlist(_ playlist: SyncedPlaylist) -> LibraryFavoriteTarget? {
        LibraryFavoriteTarget(kind: .playlist, itemID: playlist.id, displayTitle: playlist.title)
    }
}

/// Stable deduplication key for tracking in-flight and overridden favorites per entity kind and ID.
public struct LibraryFavoriteKey: Hashable, Sendable, Codable {
    public let kind: LibraryFavoriteTargetKind
    public let itemID: String

    public init(kind: LibraryFavoriteTargetKind, itemID: String) {
        self.kind = kind
        self.itemID = itemID
    }

    public init(target: LibraryFavoriteTarget) {
        self.kind = target.kind
        self.itemID = target.itemID
    }
}

/// Result returned when a favorite sync request completes.
public struct LibraryFavoriteSyncResult: Equatable, Sendable {
    public let target: LibraryFavoriteTarget
    public let isFavorite: Bool
    public let serverConfirmed: Bool

    public init(target: LibraryFavoriteTarget, isFavorite: Bool, serverConfirmed: Bool) {
        self.target = target
        self.isFavorite = isFavorite
        self.serverConfirmed = serverConfirmed
    }
}

// MARK: - Music Libraries & Membership

/// A Jellyfin music media folder ("view") returned by `/Users/{userId}/Views`.
public struct JellyfinMusicLibrary: Identifiable, Hashable, Sendable, Codable {
    public let id: String
    public let name: String
    public let collectionType: String
    public let childCount: Int?

    public init(
        id: String,
        name: String,
        collectionType: String = "music",
        childCount: Int? = nil
    ) {
        self.id = id
        self.name = name
        self.collectionType = collectionType
        self.childCount = childCount
    }
}

/// Account-scoped snapshot of discovered Jellyfin music libraries and their Audio item membership.
public struct LibraryMembershipSnapshot: Equatable, Sendable, Codable {
    public let libraries: [JellyfinMusicLibrary]
    /// Maps `JellyfinMusicLibrary.id` to the set of raw Jellyfin Audio item IDs contained in that library.
    public let trackIDsByLibraryID: [String: Set<String>]
    public let updatedAt: Date?

    public static let empty = LibraryMembershipSnapshot(
        libraries: [],
        trackIDsByLibraryID: [:],
        updatedAt: nil
    )

    public init(
        libraries: [JellyfinMusicLibrary],
        trackIDsByLibraryID: [String: Set<String>],
        updatedAt: Date? = nil
    ) {
        self.libraries = libraries
        self.trackIDsByLibraryID = trackIDsByLibraryID
        self.updatedAt = updatedAt
    }

    public var isEmpty: Bool {
        libraries.isEmpty && trackIDsByLibraryID.isEmpty
    }

    /// Returns the scanned track count for `libraryID`, or `nil` if membership has not been scanned yet.
    public func trackCount(for libraryID: String) -> Int? {
        trackIDsByLibraryID[libraryID]?.count
    }

    /// Computes raw Jellyfin Audio item IDs that belong exclusively to disabled libraries.
    ///
    /// If a track appears in both an enabled library and a disabled library, the enabled library wins
    /// and the track remains visible.
    public func excludedItemIDs(disabledLibraryIDs: Set<String>) -> Set<String> {
        guard !disabledLibraryIDs.isEmpty else { return [] }

        var disabledTrackIDs = Set<String>()
        for libraryID in disabledLibraryIDs {
            if let ids = trackIDsByLibraryID[libraryID] {
                disabledTrackIDs.formUnion(ids)
            }
        }

        for (libraryID, ids) in trackIDsByLibraryID where !disabledLibraryIDs.contains(libraryID) {
            disabledTrackIDs.subtract(ids)
            if disabledTrackIDs.isEmpty { break }
        }
        return disabledTrackIDs
    }

    /// Computes Gallery `Song.ID` values excluded by `disabledLibraryIDs`.
    public func excludedSongIDs(
        disabledLibraryIDs: Set<String>,
        catalog: PlaybackCatalog? = nil
    ) -> Set<Song.ID> {
        Self.songIDs(for: excludedItemIDs(disabledLibraryIDs: disabledLibraryIDs), catalog: catalog)
    }

    static func songIDs(for excludedItems: Set<String>, catalog: PlaybackCatalog?) -> Set<Song.ID> {
        guard !excludedItems.isEmpty else { return [] }

        var result = Set<Song.ID>()
        result.reserveCapacity(excludedItems.count)
        for itemID in excludedItems {
            if let mappedSongID = catalog?.songsByItemID[itemID]?.id {
                result.insert(mappedSongID)
            } else {
                result.insert("jf:\(itemID)")
            }
        }
        return result
    }
}

// MARK: - Ignored Tracks & Device Preferences

/// Persisted metadata for an ignored track so the listener can review and restore it later,
/// even while offline or when its parent library is disabled.
public struct IgnoredTrackRecord: Identifiable, Hashable, Sendable, Codable {
    public let songID: Song.ID
    public let jellyfinItemID: String?
    public let title: String
    public let artist: String
    public let albumTitle: String
    public let ignoredAt: Date

    public var id: Song.ID { songID }

    public init(
        songID: Song.ID,
        jellyfinItemID: String? = nil,
        title: String,
        artist: String,
        albumTitle: String,
        ignoredAt: Date = Date()
    ) {
        self.songID = songID
        self.jellyfinItemID = jellyfinItemID
        self.title = title
        self.artist = artist
        self.albumTitle = albumTitle
        self.ignoredAt = ignoredAt
    }

    public init(song: Song, ignoredAt: Date = Date()) {
        self.init(
            songID: song.id,
            jellyfinItemID: song.track.jellyfinID,
            title: song.title,
            artist: song.artist,
            albumTitle: song.album.title,
            ignoredAt: ignoredAt
        )
    }

    public init(track: JellyfinTrack, ignoredAt: Date = Date()) {
        self.init(
            songID: "jf:\(track.id)",
            jellyfinItemID: track.id,
            title: track.title,
            artist: track.artist,
            albumTitle: track.albumTitle,
            ignoredAt: ignoredAt
        )
    }
}

/// Device-only, account-scoped library visibility and exclusion preferences.
public struct LibraryPreferences: Equatable, Sendable, Codable {
    public var hideEmptyPlaylists: Bool
    public var hideArtistsWithoutAlbums: Bool
    /// Opt-out set of disabled Jellyfin music library IDs so newly added libraries stay enabled by default.
    public var disabledLibraryIDs: Set<String>
    /// Ignored tracks ordered most-recently-ignored first.
    public var ignoredTracks: [IgnoredTrackRecord]

    public static let `default` = LibraryPreferences()

    public init(
        hideEmptyPlaylists: Bool = false,
        hideArtistsWithoutAlbums: Bool = false,
        disabledLibraryIDs: Set<String> = [],
        ignoredTracks: [IgnoredTrackRecord] = []
    ) {
        self.hideEmptyPlaylists = hideEmptyPlaylists
        self.hideArtistsWithoutAlbums = hideArtistsWithoutAlbums
        self.disabledLibraryIDs = disabledLibraryIDs
        self.ignoredTracks = Self.deduplicateIgnoredTracks(ignoredTracks)
    }

    public var ignoredSongIDs: Set<Song.ID> {
        Set(ignoredTracks.map(\.songID))
    }

    public var ignoredJellyfinItemIDs: Set<String> {
        Set(ignoredTracks.compactMap(\.jellyfinItemID))
    }

    public func isLibraryEnabled(_ libraryID: String) -> Bool {
        !disabledLibraryIDs.contains(libraryID)
    }

    public func isSongIgnored(_ songID: Song.ID) -> Bool {
        ignoredTracks.contains { $0.songID == songID }
    }

    public func isSongIgnored(_ song: Song) -> Bool {
        if isSongIgnored(song.id) { return true }
        if let itemID = song.track.jellyfinID {
            return ignoredTracks.contains { $0.jellyfinItemID == itemID }
        }
        return false
    }

    public mutating func setLibrary(_ libraryID: String, enabled: Bool) {
        let trimmed = libraryID.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        if enabled {
            disabledLibraryIDs.remove(trimmed)
        } else {
            disabledLibraryIDs.insert(trimmed)
        }
    }

    public mutating func ignore(_ record: IgnoredTrackRecord) {
        ignoredTracks.removeAll { existing in
            existing.songID == record.songID
                || (record.jellyfinItemID != nil && existing.jellyfinItemID == record.jellyfinItemID)
        }
        ignoredTracks.insert(record, at: 0)
    }

    @discardableResult
    public mutating func restore(songID: Song.ID) -> Bool {
        let before = ignoredTracks.count
        let strippedRaw = songID.hasPrefix("jf:") ? String(songID.dropFirst(3)) : nil
        ignoredTracks.removeAll { existing in
            existing.songID == songID
                || (strippedRaw != nil && existing.jellyfinItemID == strippedRaw)
        }
        return ignoredTracks.count != before
    }

    @discardableResult
    public mutating func restoreAllIgnoredTracks() -> Int {
        let count = ignoredTracks.count
        ignoredTracks.removeAll()
        return count
    }

    private static func deduplicateIgnoredTracks(_ tracks: [IgnoredTrackRecord]) -> [IgnoredTrackRecord] {
        var seenSongIDs = Set<Song.ID>()
        var result: [IgnoredTrackRecord] = []
        result.reserveCapacity(tracks.count)
        for record in tracks where seenSongIDs.insert(record.songID).inserted {
            result.append(record)
        }
        return result
    }
}

// MARK: - Favorites Overlay

/// In-memory favorite overrides layered over the last synced `BrowseMetadataSnapshot`
/// so songs, albums, artists, and playlists update immediately on toggle and reconcile
/// cleanly when a fresh server sync arrives.
public struct LibraryFavoritesOverlay: Equatable, Sendable {
    public var songFavoritesByItemID: [String: Bool]
    public var localSongFavoritesBySongID: [Song.ID: Bool]
    public var albumFavoritesByID: [String: Bool]
    public var artistFavoritesByID: [String: Bool]
    public var playlistFavoritesByID: [String: Bool]

    public static let empty = LibraryFavoritesOverlay()

    public init(
        songFavoritesByItemID: [String: Bool] = [:],
        localSongFavoritesBySongID: [Song.ID: Bool] = [:],
        albumFavoritesByID: [String: Bool] = [:],
        artistFavoritesByID: [String: Bool] = [:],
        playlistFavoritesByID: [String: Bool] = [:]
    ) {
        self.songFavoritesByItemID = songFavoritesByItemID
        self.localSongFavoritesBySongID = localSongFavoritesBySongID
        self.albumFavoritesByID = albumFavoritesByID
        self.artistFavoritesByID = artistFavoritesByID
        self.playlistFavoritesByID = playlistFavoritesByID
    }

    public var isEmpty: Bool {
        songFavoritesByItemID.isEmpty
            && localSongFavoritesBySongID.isEmpty
            && albumFavoritesByID.isEmpty
            && artistFavoritesByID.isEmpty
            && playlistFavoritesByID.isEmpty
    }

    public func overrideValue(for key: LibraryFavoriteKey) -> Bool? {
        switch key.kind {
        case .song: return songFavoritesByItemID[key.itemID]
        case .album: return albumFavoritesByID[key.itemID]
        case .artist: return artistFavoritesByID[key.itemID]
        case .playlist: return playlistFavoritesByID[key.itemID]
        }
    }

    public mutating func setOverride(_ value: Bool?, for key: LibraryFavoriteKey) {
        switch key.kind {
        case .song:
            songFavoritesByItemID[key.itemID] = value
        case .album:
            albumFavoritesByID[key.itemID] = value
        case .artist:
            artistFavoritesByID[key.itemID] = value
        case .playlist:
            playlistFavoritesByID[key.itemID] = value
        }
    }

    public mutating func setFavorite(_ isFavorite: Bool, for target: LibraryFavoriteTarget) {
        setOverride(isFavorite, for: LibraryFavoriteKey(target: target))
    }

    public mutating func setLocalSongFavorite(_ isFavorite: Bool, songID: Song.ID) {
        localSongFavoritesBySongID[songID] = isFavorite
    }

    /// Removes all confirmed server overrides while preserving any keys still in flight.
    public mutating func clearConfirmedOverrides(preserving pendingKeys: Set<LibraryFavoriteKey>) {
        songFavoritesByItemID = songFavoritesByItemID.filter {
            pendingKeys.contains(LibraryFavoriteKey(kind: .song, itemID: $0.key))
        }
        albumFavoritesByID = albumFavoritesByID.filter {
            pendingKeys.contains(LibraryFavoriteKey(kind: .album, itemID: $0.key))
        }
        artistFavoritesByID = artistFavoritesByID.filter {
            pendingKeys.contains(LibraryFavoriteKey(kind: .artist, itemID: $0.key))
        }
        playlistFavoritesByID = playlistFavoritesByID.filter {
            pendingKeys.contains(LibraryFavoriteKey(kind: .playlist, itemID: $0.key))
        }
    }

    public func isFavorite(_ song: Song, metadata: BrowseMetadataSnapshot) -> Bool {
        if let itemID = song.track.jellyfinID, let override = songFavoritesByItemID[itemID] {
            return override
        }
        if let localOverride = localSongFavoritesBySongID[song.id] {
            return localOverride
        }
        return metadata.isFavoriteSong(song)
    }

    public func isFavorite(_ album: Album, metadata: BrowseMetadataSnapshot) -> Bool {
        if let rawID = HomeItemIdentity.jellyfinAlbumID(from: album.id) ?? HomeItemIdentity.rawJellyfinID(from: album.id),
           let override = albumFavoritesByID[rawID] {
            return override
        }
        return metadata.syncedAlbum(for: album)?.isFavorite ?? false
    }

    public func isFavorite(artist: SyncedArtist) -> Bool {
        if let override = artistFavoritesByID[artist.id] {
            return override
        }
        return artist.isFavorite
    }

    public func isFavorite(artistNamed name: String, metadata: BrowseMetadataSnapshot) -> Bool {
        guard let synced = metadata.syncedArtist(named: name) else { return false }
        return isFavorite(artist: synced)
    }

    public func isFavorite(_ playlist: Playlist, metadata: BrowseMetadataSnapshot) -> Bool {
        if let rawID = HomeItemIdentity.rawJellyfinID(from: playlist.id),
           let override = playlistFavoritesByID[rawID] {
            return override
        }
        return metadata.syncedPlaylist(for: playlist)?.isFavorite ?? false
    }

    /// Produces a `BrowseMetadataSnapshot` with all song, album, artist, and playlist favorite
    /// overrides applied so `BrowseEngine`, `BrowseFavoritesView`, and menus stay consistent.
    public func applying(to metadata: BrowseMetadataSnapshot) -> BrowseMetadataSnapshot {
        guard !isEmpty else { return metadata }

        var updated = metadata
        updated.applyFavorites(self)
        return updated
    }
}

// MARK: - Sanitized Errors

/// Sanitized errors for favorite sync, music library discovery, membership scanning, and preference persistence.
/// Messages never include raw server URLs, hostnames, ports, or access tokens.
public enum LibraryPreferencesError: Error, LocalizedError, Equatable, Sendable {
    case noActiveSession
    case invalidItemIdentifier
    case unauthorized
    case endpointNotFound
    case httpStatus(Int)
    case networkUnavailable
    case crossOriginRedirectBlocked
    case invalidResponse
    case inconsistentPagination
    case persistenceFailed
    case cancelled

    public var errorDescription: String? {
        switch self {
        case .noActiveSession:
            return String(localized: "Sign in to Jellyfin to sync favorites and music libraries.")
        case .invalidItemIdentifier:
            return String(localized: "This item cannot be updated on the Jellyfin server because its identifier is invalid.")
        case .unauthorized:
            return String(localized: "Your Jellyfin session was rejected. Sign in again and retry.")
        case .endpointNotFound:
            return String(localized: "The Jellyfin endpoint was not found. Verify the server address and base path.")
        case let .httpStatus(code):
            return String(localized: "Jellyfin returned HTTP \(code). Your existing settings were kept.")
        case .networkUnavailable:
            return String(localized: "Could not reach the Jellyfin server. Check your connection and try again.")
        case .crossOriginRedirectBlocked:
            return String(localized: "Blocked an unsafe redirect to a different server origin.")
        case .invalidResponse:
            return String(localized: "Received an unreadable response from the Jellyfin server.")
        case .inconsistentPagination:
            return String(localized: "Server library pagination was inconsistent. Previous library membership was kept.")
        case .persistenceFailed:
            return String(localized: "Could not save library preferences to local storage.")
        case .cancelled:
            return String(localized: "The library preferences request was cancelled.")
        }
    }
}

// MARK: - Scope Bridging

public extension AccountScope {
    init(libraryScope: LibraryScope) {
        self.init(serverID: libraryScope.serverID, userID: libraryScope.userID)
    }
}

public extension LibraryScope {
    init(accountScope: AccountScope) {
        self.init(serverID: accountScope.serverID, userID: accountScope.userID)
    }
}
