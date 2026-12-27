import Foundation

// MARK: - Sort Direction & Per-View Sort Options

public enum BrowseSortDirection: String, CaseIterable, Codable, Hashable, Sendable {
    case ascending
    case descending

    public var toggled: BrowseSortDirection {
        self == .ascending ? .descending : .ascending
    }

    public var label: String {
        self == .ascending ? "Ascending" : "Descending"
    }

    public var symbolName: String {
        self == .ascending ? "arrow.up" : "arrow.down"
    }
}

public enum BrowseSongSort: String, CaseIterable, Identifiable, Codable, Hashable, Sendable {
    case title = "Title"
    case artist = "Artist"
    case album = "Album"
    case releaseDate = "Release Date"
    case dateAdded = "Recently Added"
    case playCount = "Most Played"
    case lastPlayed = "Recently Played"
    case duration = "Duration"

    public var id: Self { self }

    public var defaultDirection: BrowseSortDirection {
        switch self {
        case .title, .artist, .album:
            return .ascending
        case .releaseDate, .dateAdded, .playCount, .lastPlayed, .duration:
            return .descending
        }
    }

    public var supportsLetterIndex: Bool {
        self == .title || self == .artist || self == .album
    }
}

public enum BrowsePlaylistTrackSort: String, CaseIterable, Identifiable, Codable, Hashable, Sendable {
    case playlistOrder = "Playlist Order"
    case title = "Title"
    case artist = "Artist"
    case album = "Album"
    case releaseDate = "Release Date"
    case playCount = "Most Played"
    case lastPlayed = "Recently Played"
    case duration = "Duration"

    public var id: Self { self }

    public var defaultDirection: BrowseSortDirection {
        switch self {
        case .playlistOrder, .title, .artist, .album:
            return .ascending
        case .releaseDate, .playCount, .lastPlayed, .duration:
            return .descending
        }
    }
}

public enum BrowseAlbumSort: String, CaseIterable, Identifiable, Codable, Hashable, Sendable {
    case original = "Default Order"
    case title = "Title"
    case artist = "Artist"
    case releaseYear = "Release Date"
    case dateAdded = "Recently Added"
    case playCount = "Most Played"
    case lastPlayed = "Recently Played"
    case duration = "Duration"

    public var id: Self { self }

    public var supportsLetterIndex: Bool {
        self == .title || self == .artist
    }

    public var defaultDirection: BrowseSortDirection {
        switch self {
        case .original, .title, .artist:
            return .ascending
        case .releaseYear, .dateAdded, .playCount, .lastPlayed, .duration:
            return .descending
        }
    }
}

public enum BrowseArtistSort: String, CaseIterable, Identifiable, Codable, Hashable, Sendable {
    case name = "Name"
    case albumCount = "Most Albums"
    case songCount = "Most Songs"
    case playCount = "Most Played"
    case lastPlayed = "Recently Played"
    case dateAdded = "Recently Added"

    public var id: Self { self }

    public var defaultDirection: BrowseSortDirection {
        switch self {
        case .name:
            return .ascending
        case .albumCount, .songCount, .playCount, .lastPlayed, .dateAdded:
            return .descending
        }
    }

    public var supportsLetterIndex: Bool {
        self == .name
    }
}

public enum BrowseGenreSort: String, CaseIterable, Identifiable, Codable, Hashable, Sendable {
    case name = "Name"
    case songCount = "Most Songs"
    case albumCount = "Most Albums"
    case playCount = "Most Played"
    case lastPlayed = "Recently Played"

    public var id: Self { self }

    public var defaultDirection: BrowseSortDirection {
        switch self {
        case .name:
            return .ascending
        case .songCount, .albumCount, .playCount, .lastPlayed:
            return .descending
        }
    }
}

public enum BrowsePlaylistSort: String, CaseIterable, Identifiable, Codable, Hashable, Sendable {
    case name = "Name"
    case dateAdded = "Recently Added"
    case songCount = "Most Songs"
    case duration = "Duration"
    case playCount = "Most Played"
    case lastPlayed = "Recently Played"

    public var id: Self { self }

    public var defaultDirection: BrowseSortDirection {
        switch self {
        case .name:
            return .ascending
        case .dateAdded, .songCount, .duration, .playCount, .lastPlayed:
            return .descending
        }
    }
}

public enum BrowseCollectionSort: String, CaseIterable, Identifiable, Codable, Hashable, Sendable {
    case name = "Name"
    case albumCount = "Most Albums"
    case songCount = "Most Songs"
    case playCount = "Most Played"

    public var id: Self { self }

    public var defaultDirection: BrowseSortDirection {
        switch self {
        case .name:
            return .ascending
        case .albumCount, .songCount, .playCount:
            return .descending
        }
    }
}

// MARK: - Playback Request

/// Exact queue playback command generated from a displayed browse or search list.
public struct BrowsePlayRequest: Equatable, Sendable {
    public let songs: [Song]
    public let startIndex: Int
    public let shuffled: Bool
    public let source: RecentPlaybackSource?
    /// Visible playlist positions in the order submitted to the queue.
    public let playlistIndices: [Int]?

    public init(
        songs: [Song],
        startIndex: Int = 0,
        shuffled: Bool = false,
        source: RecentPlaybackSource? = nil,
        playlistIndices: [Int]? = nil
    ) {
        self.songs = songs
        self.startIndex = startIndex
        self.shuffled = shuffled
        self.source = source
        self.playlistIndices = playlistIndices?.count == songs.count ? playlistIndices : nil
    }

    /// A menu can outlive a download or visibility change. Keep the selected
    /// occurrence and the source positions, or discard a now-invalid selection.
    public func retainingSongs(where isAvailable: (Song) -> Bool) -> Self? {
        guard songs.indices.contains(startIndex), isAvailable(songs[startIndex]) else { return nil }
        let kept = songs.indices.filter { isAvailable(songs[$0]) }
        guard kept.count != songs.count else { return self }
        guard let start = kept.firstIndex(of: startIndex) else { return nil }
        let positions: [Int]?
        if case .playlist = source {
            positions = kept.map { playlistIndices?[$0] ?? $0 }
        } else {
            positions = nil
        }
        return Self(songs: kept.map { songs[$0] }, startIndex: start, shuffled: shuffled,
                    source: source, playlistIndices: positions)
    }

    /// Applies this play request directly to a `PlaybackQueue`.
    public func apply(to queue: inout PlaybackQueue) {
        var generator = SystemRandomNumberGenerator()
        apply(to: &queue, using: &generator)
    }

    /// Applies this play request to a `PlaybackQueue` using a caller-supplied RNG for deterministic testing.
    public func apply<G: RandomNumberGenerator>(to queue: inout PlaybackQueue, using generator: inout G) {
        guard songs.indices.contains(startIndex) else { return }
        queue.play(songs, from: startIndex, shuffle: shuffled, using: &generator)
        if let source {
            queue.sourceContext = PlaybackSourceContext(
                source: source, queue: queue, originalIndices: playlistIndices ?? Array(songs.indices)
            )
        }
    }
}

// MARK: - Browsable Row Models

/// A displayed song occurrence preserving its original position (for duplicate entries in playlists)
/// alongside its current displayed index and library metadata.
public struct BrowseSongItem: Identifiable, Hashable, Sendable {
    public let id: String
    public let originalIndex: Int
    public let displayedIndex: Int
    public let song: Song
    public let sortName: String
    public let playCount: Int
    public let releaseDate: String?
    public let releaseYear: Int?
    public let lastPlayedDate: String?
    public let dateCreated: String?
    public let genres: [String]
    public let isFavorite: Bool
    public let discNumber: Int

    public init(
        originalIndex: Int,
        displayedIndex: Int,
        song: Song,
        sortName: String,
        playCount: Int = 0,
        releaseDate: String? = nil,
        releaseYear: Int? = nil,
        lastPlayedDate: String? = nil,
        dateCreated: String? = nil,
        genres: [String] = [],
        isFavorite: Bool = false,
        discNumber: Int = 1
    ) {
        self.id = "\(originalIndex):\(song.id)"
        self.originalIndex = originalIndex
        self.displayedIndex = displayedIndex
        self.song = song
        self.sortName = sortName
        self.playCount = playCount
        self.releaseDate = releaseDate
        self.releaseYear = releaseYear
        self.lastPlayedDate = lastPlayedDate
        self.dateCreated = dateCreated
        self.genres = genres
        self.isFavorite = isFavorite
        self.discNumber = discNumber
    }
}

public struct BrowseArtistItem: Identifiable, Hashable, Sendable {
    public let id: String
    public let name: String
    public let sortName: String
    public let albums: [Album]
    public let songs: [Song]
    public let topSongs: [Song]
    public let genres: [String]
    public let playCount: Int
    public let lastPlayedDate: String?
    public let dateCreated: String?
    public let isFavorite: Bool

    public init(
        id: String,
        name: String,
        sortName: String,
        albums: [Album],
        songs: [Song],
        topSongs: [Song],
        genres: [String] = [],
        playCount: Int = 0,
        lastPlayedDate: String? = nil,
        dateCreated: String? = nil,
        isFavorite: Bool = false
    ) {
        self.id = id
        self.name = name
        self.sortName = sortName
        self.albums = albums
        self.songs = songs
        self.topSongs = topSongs
        self.genres = genres
        self.playCount = playCount
        self.lastPlayedDate = lastPlayedDate
        self.dateCreated = dateCreated
        self.isFavorite = isFavorite
    }
}

public struct BrowseGenreItem: Identifiable, Hashable, Sendable {
    public let id: String
    public let name: String
    public let albums: [Album]
    public let songs: [Song]
    public let artistCount: Int
    public let playCount: Int
    public let lastPlayedDate: String?
    public let artworkAlbum: Album?

    public init(
        id: String,
        name: String,
        albums: [Album],
        songs: [Song],
        artistCount: Int,
        playCount: Int = 0,
        lastPlayedDate: String? = nil,
        artworkAlbum: Album? = nil
    ) {
        self.id = id
        self.name = name
        self.albums = albums
        self.songs = songs
        self.artistCount = artistCount
        self.playCount = playCount
        self.lastPlayedDate = lastPlayedDate
        self.artworkAlbum = artworkAlbum
    }
}

public struct BrowsePlaylistItem: Identifiable, Hashable, Sendable {
    public let id: String
    public let playlist: Playlist
    public let songIDs: Set<Song.ID>
    public let sortName: String
    public let totalDuration: Double
    public let playCount: Int
    public let lastPlayedDate: String?
    public let dateCreated: String?
    public let isFavorite: Bool

    public init(
        playlist: Playlist,
        sortName: String,
        totalDuration: Double,
        playCount: Int = 0,
        lastPlayedDate: String? = nil,
        dateCreated: String? = nil,
        isFavorite: Bool = false
    ) {
        self.id = playlist.id
        self.playlist = playlist
        self.songIDs = Set(playlist.songs.lazy.map(\.id))
        self.sortName = sortName
        self.totalDuration = totalDuration
        self.playCount = playCount
        self.lastPlayedDate = lastPlayedDate
        self.dateCreated = dateCreated
        self.isFavorite = isFavorite
    }
}

public struct BrowseCollectionItem: Identifiable, Hashable, Sendable {
    public let id: String
    public let collection: LibraryAlbumCollection
    public let songs: [Song]
    public let playCount: Int

    public init(
        collection: LibraryAlbumCollection,
        songs: [Song],
        playCount: Int = 0
    ) {
        self.id = collection.id
        self.collection = collection
        self.songs = songs
        self.playCount = playCount
    }
}

/// Aggregated favorite items across songs, albums, artists, and playlists.
public struct BrowseFavoritesSnapshot: Equatable, Sendable {
    public let songs: [Song]
    public let albums: [Album]
    public let artists: [BrowseArtistItem]
    public let playlists: [BrowsePlaylistItem]

    public var isEmpty: Bool {
        songs.isEmpty && albums.isEmpty && artists.isEmpty && playlists.isEmpty
    }

    public init(
        songs: [Song],
        albums: [Album],
        artists: [BrowseArtistItem],
        playlists: [BrowsePlaylistItem]
    ) {
        self.songs = songs
        self.albums = albums
        self.artists = artists
        self.playlists = playlists
    }
}

/// Value snapshot passed into `BrowseEngine` and `BrowseSearchEngine`
/// so all sorting, indexing, and search work can run deterministically off the main actor.
public struct BrowseMetadataSnapshot: Sendable {
    public private(set) var syncedTracksByItemID: [String: SyncedTrack]
    public private(set) var syncedAlbumsByID: [String: SyncedAlbum]
    public private(set) var syncedArtistsByKey: [String: SyncedArtist]
    public private(set) var syncedPlaylistsByID: [String: SyncedPlaylist]
    /// The current local selection supersedes the last sync, including when empty.
    public var hideArtistsWithoutAlbums = false
    public var includeUnattachedArtists = false
    public var favoriteSongIDs: Set<Song.ID>

    public static let empty = BrowseMetadataSnapshot()

    public init(
        syncedTracksByItemID: [String: SyncedTrack] = [:],
        cachedAlbums: [SyncedAlbum] = [],
        cachedArtists: [SyncedArtist] = [],
        cachedPlaylists: [SyncedPlaylist] = [],
        favoriteSongIDs: Set<Song.ID>? = nil
    ) {
        self.syncedTracksByItemID = syncedTracksByItemID

        var albumsByID: [String: SyncedAlbum] = [:]
        albumsByID.reserveCapacity(cachedAlbums.count)
        for album in cachedAlbums {
            albumsByID[album.id] = album
        }
        self.syncedAlbumsByID = albumsByID

        var artistsByKey: [String: SyncedArtist] = [:]
        artistsByKey.reserveCapacity(cachedArtists.count)
        for artist in cachedArtists {
            let key = Self.normalizedKey(artist.name)
            if !key.isEmpty, artistsByKey[key] == nil {
                artistsByKey[key] = artist
            }
        }
        self.syncedArtistsByKey = artistsByKey

        var playlistsByID: [String: SyncedPlaylist] = [:]
        playlistsByID.reserveCapacity(cachedPlaylists.count)
        for playlist in cachedPlaylists {
            playlistsByID[playlist.id] = playlist
        }
        self.syncedPlaylistsByID = playlistsByID
        self.favoriteSongIDs = favoriteSongIDs ?? Set(syncedTracksByItemID.values.compactMap {
            $0.isFavorite ? "jf:" + $0.id : nil
        })
    }

    mutating func update(albums: [SyncedAlbum]?, artists: [SyncedArtist]?, playlists: [SyncedPlaylist]?) {
        if let albums { syncedAlbumsByID = Self(cachedAlbums: albums).syncedAlbumsByID }
        if let artists { syncedArtistsByKey = Self(cachedArtists: artists).syncedArtistsByKey }
        if let playlists { syncedPlaylistsByID = Self(cachedPlaylists: playlists).syncedPlaylistsByID }
    }

    public func syncedTrack(for song: Song) -> SyncedTrack? {
        guard let itemID = song.track.jellyfinID else { return nil }
        return syncedTracksByItemID[itemID]
    }

    public func syncedAlbum(for album: Album) -> SyncedAlbum? {
        if let direct = syncedAlbumsByID[album.id] {
            return direct
        }
        if album.id.hasPrefix("jf:") {
            return syncedAlbumsByID[String(album.id.dropFirst(3))]
        }
        return nil
    }

    public func syncedArtist(named name: String) -> SyncedArtist? {
        syncedArtistsByKey[Self.normalizedKey(name)]
    }

    public func syncedPlaylist(for playlist: Playlist) -> SyncedPlaylist? {
        syncedPlaylistsByID[playlist.id]
    }

    public func isFavoriteSong(_ song: Song) -> Bool {
        favoriteSongIDs.contains(song.id)
    }

    public static func normalizedKey(_ raw: String) -> String {
        raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    }
}

extension BrowseMetadataSnapshot {
    mutating func applyFavorites(_ overlay: LibraryFavoritesOverlay) {
        for (id, value) in overlay.songFavoritesByItemID {
            setSongFavorite(value, id: "jf:\(id)")
            syncedTracksByItemID[id]?.isFavorite = value
        }
        for (id, value) in overlay.localSongFavoritesBySongID {
            setSongFavorite(value, id: id)
        }
        for (id, value) in overlay.albumFavoritesByID {
            syncedAlbumsByID[id]?.isFavorite = value
        }
        if !overlay.artistFavoritesByID.isEmpty {
            for (key, artist) in syncedArtistsByKey {
                if let value = overlay.artistFavoritesByID[artist.id] {
                    syncedArtistsByKey[key]?.isFavorite = value
                }
            }
        }
        for (id, value) in overlay.playlistFavoritesByID {
            syncedPlaylistsByID[id]?.isFavorite = value
        }
    }

    fileprivate mutating func setSongFavorite(_ value: Bool, id: Song.ID) {
        if value { favoriteSongIDs.insert(id) } else { favoriteSongIDs.remove(id) }
    }

    /// Rollback uses the latest catalog baseline, without reintroducing filtered artists.
    public mutating func applyFavoriteChange(
        _ change: LibraryPreferencesSnapshot.FavoriteChange,
        overlay: LibraryFavoritesOverlay,
        baseline: BrowseMetadataSnapshot
    ) {
        switch change {
        case .local(let id):
            setSongFavorite(overlay.localSongFavoritesBySongID[id] ?? baseline.favoriteSongIDs.contains(id), id: id)
        case .server(let key):
            let id = key.itemID
            let override = overlay.overrideValue(for: key)
            switch key.kind {
            case .song:
                let songID = "jf:\(id)"
                let value = override ?? baseline.favoriteSongIDs.contains(songID)
                setSongFavorite(value, id: songID)
                syncedTracksByItemID[id]?.isFavorite = value
            case .album:
                syncedAlbumsByID[id]?.isFavorite = override ?? baseline.syncedAlbumsByID[id]?.isFavorite ?? false
            case .artist:
                guard let name = syncedArtistsByKey.first(where: { $0.value.id == id })?.key else { return }
                syncedArtistsByKey[name]?.isFavorite = override ?? baseline.syncedArtistsByKey[name]?.isFavorite ?? false
            case .playlist:
                syncedPlaylistsByID[id]?.isFavorite = override ?? baseline.syncedPlaylistsByID[id]?.isFavorite ?? false
            }
        }
    }
}
