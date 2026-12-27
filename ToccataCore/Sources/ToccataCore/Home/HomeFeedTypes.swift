import Foundation

/// Parses Jellyfin ISO-8601 timestamps, including .NET 7-digit fractional seconds
/// (for example `2026-12-14T18:45:12.1234567Z`) and explicit timezone offsets.
public enum JellyfinDateParser: Sendable {
    public static func parse(_ raw: String?) -> Date? {
        guard let raw else { return nil }
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }

        let normalized = normalizeFractionalSeconds(trimmed)
        let style = Date.ISO8601FormatStyle(includingFractionalSeconds: normalized.contains("."))
        return try? style.parse(normalized)
    }

    private static func normalizeFractionalSeconds(_ value: String) -> String {
        guard let dotIndex = value.firstIndex(of: ".") else { return value }
        let afterDot = value.index(after: dotIndex)
        var fractionEnd = afterDot
        while fractionEnd < value.endIndex, value[fractionEnd].isASCII, value[fractionEnd].isNumber {
            fractionEnd = value.index(after: fractionEnd)
        }
        let digitCount = value.distance(from: afterDot, to: fractionEnd)
        guard digitCount > 6 else { return value }
        let clampedEnd = value.index(afterDot, offsetBy: 6)
        return String(value[..<clampedEnd]) + String(value[fractionEnd...])
    }
}

/// Validates and extracts Jellyfin item identifiers from Gallery album IDs (`jf:<id>`).
public enum HomeItemIdentity: Sendable {
    public static let jellyfinPrefix = "jf:"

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

    public static func jellyfinAlbumID(from albumID: String) -> String? {
        guard albumID.hasPrefix(jellyfinPrefix) else { return nil }
        let raw = String(albumID.dropFirst(jellyfinPrefix.count))
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard isSafeServerItemID(raw) else { return nil }
        return raw
    }

    public static func isSafeServerItemID(_ raw: String) -> Bool {
        guard !raw.isEmpty,
              !raw.contains("/"),
              !raw.contains("\\"),
              !raw.contains("?"),
              !raw.contains("#"),
              !raw.contains(".."),
              !raw.contains("::"),
              raw.rangeOfCharacter(from: .whitespacesAndNewlines) == nil
        else {
            return false
        }
        return true
    }

    public static func normalizedKey(_ text: String) -> String {
        text.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    }
}

/// Genre bucket built from eligible library tracks and album genre tags.
public struct HomeGenre: Identifiable, Hashable, Sendable {
    public let id: String
    public let name: String
    public let songs: [Song]
    public let albums: [Album]
    public let lastPlayedDate: Date?
    public let latestDateCreated: Date?

    public var leadAlbum: Album? {
        albums.first ?? songs.first?.album
    }

    public init(
        id: String,
        name: String,
        songs: [Song],
        albums: [Album],
        lastPlayedDate: Date? = nil,
        latestDateCreated: Date? = nil
    ) {
        self.id = id
        self.name = name
        self.songs = songs
        self.albums = albums
        self.lastPlayedDate = lastPlayedDate
        self.latestDateCreated = latestDateCreated
    }
}

/// A recently played listening source resolved against the current eligible library.
public struct HomeResolvedSource: Identifiable, Hashable, Sendable {
    public enum Kind: Hashable, Sendable {
        case album(Album, eligibleSongs: [Song])
        case playlist(Playlist)
        case favorites([Song])
        case downloads([Song])
        case genre(HomeGenre)
        case artist(name: String, albums: [Album], songs: [Song], syncedArtistID: String?)
    }

    public let id: String
    public let source: RecentPlaybackSource
    public let kind: Kind

    public init(id: String, source: RecentPlaybackSource, kind: Kind) {
        self.id = id
        self.source = source
        self.kind = kind
    }

    public var title: String {
        switch kind {
        case .favorites, .downloads:
            return kindLabel
        case let .album(album, _):
            return album.title
        case let .playlist(playlist):
            return playlist.title
        case let .genre(genre):
            return genre.name
        case let .artist(name, _, _, _):
            return name
        }
    }

    public var subtitle: String {
        switch kind {
        case let .favorites(songs), let .downloads(songs):
            return songs.count == 1 ? String(localized: "1 song") : String(localized: "\(songs.count) songs")
        case let .album(album, _):
            return album.artist
        case let .playlist(playlist):
            let count = playlist.songs.count
            return count == 1 ? String(localized: "Playlist · 1 song") : String(localized: "Playlist · \(count) songs")
        case let .genre(genre):
            let count = genre.songs.count
            return count == 1 ? String(localized: "Genre · 1 song") : String(localized: "Genre · \(count) songs")
        case let .artist(_, albums, songs, _):
            if albums.count == 1 {
                return String(localized: "Artist · 1 album")
            } else if albums.count > 1 {
                return String(localized: "Artist · \(albums.count) albums")
            }
            let count = songs.count
            return count == 1 ? String(localized: "Artist · 1 song") : String(localized: "Artist · \(count) songs")
        }
    }

    public var kindLabel: String {
        switch kind {
        case .favorites: return String(localized: "Favorites")
        case .downloads: return String(localized: "Downloads")
        case .album: return String(localized: "Album")
        case .playlist: return String(localized: "Playlist")
        case .genre: return String(localized: "Genre")
        case .artist: return String(localized: "Artist")
        }
    }

    public var playableSongs: [Song] {
        switch kind {
        case let .favorites(songs), let .downloads(songs):
            return songs
        case let .album(_, eligibleSongs):
            return eligibleSongs
        case let .playlist(playlist):
            return playlist.songs
        case let .genre(genre):
            return genre.songs
        case let .artist(_, _, songs, _):
            return songs
        }
    }

    public var leadAlbum: Album? {
        switch kind {
        case let .favorites(songs), let .downloads(songs):
            return songs.first?.album
        case let .album(album, _):
            return album
        case let .playlist(playlist):
            return playlist.songs.first?.album
        case let .genre(genre):
            return genre.leadAlbum
        case let .artist(_, albums, songs, _):
            return albums.first ?? songs.first?.album
        }
    }

    public var instantMixSeed: InstantMixSeed? {
        switch kind {
        case .favorites, .downloads:
            return nil
        case let .album(album, eligibleSongs):
            return InstantMixSeed.forAlbum(album, eligibleSongs: eligibleSongs)
        case let .playlist(playlist):
            return InstantMixSeed.forPlaylist(playlist)
        case let .genre(genre):
            return InstantMixSeed.forGenre(genre)
        case let .artist(name, _, songs, syncedArtistID):
            return InstantMixSeed.forArtist(name: name, syncedArtistID: syncedArtistID, songs: songs)
        }
    }
}

/// Quick-shuffle destinations exposed from Home.
public enum HomeQuickShuffleKind: String, CaseIterable, Identifiable, Hashable, Sendable {
    case allSongs
    case favorites
    case downloads

    public var id: String { rawValue }

    public var playbackSource: RecentPlaybackSource? {
        switch self {
        case .allSongs: nil
        case .favorites: .favorites
        case .downloads: .downloads
        }
    }

    public var title: String {
        switch self {
        case .allSongs: return String(localized: "Shuffle All")
        case .favorites: return String(localized: "Shuffle Favorites")
        case .downloads: return String(localized: "Shuffle Downloads")
        }
    }

    public var shortTitle: String {
        switch self {
        case .allSongs: return String(localized: "All Songs")
        case .favorites: return String(localized: "Favorites")
        case .downloads: return String(localized: "Downloads")
        }
    }

    public var symbolName: String {
        switch self {
        case .allSongs: return "shuffle"
        case .favorites: return "heart.fill"
        case .downloads: return "arrow.down.circle.fill"
        }
    }
}

/// Deterministic eligible song queue prepared for a Home quick-shuffle action.
public struct HomeQuickShufflePlan: Equatable, Sendable {
    public let kind: HomeQuickShuffleKind
    public let songs: [Song]

    public var isAvailable: Bool { !songs.isEmpty }

    public init(kind: HomeQuickShuffleKind, songs: [Song]) {
        self.kind = kind
        self.songs = songs
    }
}

/// Snapshot of library, sync metadata, activity, and eligibility inputs used to build Home.
public struct HomeFeedInput: Sendable {
    public let library: Library
    public let eligibleSongIDs: Set<Song.ID>
    public let syncedTracksByItemID: [String: SyncedTrack]
    public let syncedAlbums: [SyncedAlbum]
    public let syncedArtists: [SyncedArtist]
    public let syncedPlaylists: [SyncedPlaylist]
    public let recentSources: [RecentPlaybackSource]
    public let recentlyPlayedAlbums: [Album]
    public let favoriteSongIDs: Set<Song.ID>
    public let downloadedSongIDs: Set<Song.ID>
    public let downloadedAlbumIDs: Set<Album.ID>

    public init(
        library: Library,
        eligibleSongIDs: Set<Song.ID>,
        syncedTracksByItemID: [String: SyncedTrack] = [:],
        syncedAlbums: [SyncedAlbum] = [],
        syncedArtists: [SyncedArtist] = [],
        syncedPlaylists: [SyncedPlaylist] = [],
        recentSources: [RecentPlaybackSource] = [],
        recentlyPlayedAlbums: [Album] = [],
        favoriteSongIDs: Set<Song.ID> = [],
        downloadedAlbumIDs: Set<Album.ID> = [],
        downloadedSongIDs: Set<Song.ID> = []
    ) {
        self.library = library
        self.eligibleSongIDs = eligibleSongIDs
        self.syncedTracksByItemID = syncedTracksByItemID
        self.syncedAlbums = syncedAlbums
        self.syncedArtists = syncedArtists
        self.syncedPlaylists = syncedPlaylists
        self.recentSources = recentSources
        self.recentlyPlayedAlbums = recentlyPlayedAlbums
        self.favoriteSongIDs = favoriteSongIDs
        self.downloadedAlbumIDs = downloadedAlbumIDs
        self.downloadedSongIDs = downloadedSongIDs
    }
}

/// Complete, precomputed, eligibility-filtered Gallery Home snapshot.
public struct HomeFeedSnapshot: Equatable, Sendable {
    public let eligibleAlbums: [Album]
    let eligibleAlbumsByID: [Album.ID: Album]
    private let discoveryIndices: [HomeAlbumDiscoveryChoice: [Album.ID: Int]]

    public func discoveryCandidate(for id: Album.ID, in choice: HomeAlbumDiscoveryChoice) -> HomeAlbumDiscoveryCandidate? {
        guard let index = discoveryIndices[choice]?[id] else { return nil }
        return albumDiscovery[choice]?[index]
    }
    public let albumDiscovery: [HomeAlbumDiscoveryChoice: [HomeAlbumDiscoveryCandidate]]
    public let eligibleSongs: [Song]
    public let recentlyPlayedSources: [HomeResolvedSource]
    public let recentAlbums: [Album]
    public let recentPlaylists: [Playlist]
    public let recentGenres: [HomeGenre]
    public let downloadedAlbums: [Album]
    public let favoriteSongs: [Song]
    public let quickShuffleAll: HomeQuickShufflePlan
    public let quickShuffleFavorites: HomeQuickShufflePlan
    public let quickShuffleDownloads: HomeQuickShufflePlan
    public let eligibleSongIDs: Set<Song.ID>
    public let eligibleSongsByAlbumID: [Album.ID: [Song]]
    public let syncedArtistIDByNormalizedName: [String: String]

    public init(
        eligibleAlbums: [Album],
        eligibleAlbumsByID: [Album.ID: Album]? = nil,
        eligibleSongs: [Song],
        recentlyPlayedSources: [HomeResolvedSource],
        recentAlbums: [Album],
        recentPlaylists: [Playlist],
        recentGenres: [HomeGenre],
        downloadedAlbums: [Album],
        favoriteSongs: [Song],
        quickShuffleAll: HomeQuickShufflePlan,
        quickShuffleFavorites: HomeQuickShufflePlan,
        quickShuffleDownloads: HomeQuickShufflePlan,
        eligibleSongIDs: Set<Song.ID>,
        eligibleSongsByAlbumID: [Album.ID: [Song]],
        syncedArtistIDByNormalizedName: [String: String],
        albumDiscovery: [HomeAlbumDiscoveryChoice: [HomeAlbumDiscoveryCandidate]] = [:]
    ) {
        self.eligibleAlbums = eligibleAlbums
        self.eligibleAlbumsByID = eligibleAlbumsByID
            ?? Dictionary(eligibleAlbums.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        self.discoveryIndices = albumDiscovery.mapValues { candidates in
            Dictionary(candidates.indices.map { (candidates[$0].album.id, $0) }, uniquingKeysWith: { first, _ in first })
        }
        self.albumDiscovery = albumDiscovery
        self.eligibleSongs = eligibleSongs
        self.recentlyPlayedSources = recentlyPlayedSources
        self.recentAlbums = recentAlbums
        self.recentPlaylists = recentPlaylists
        self.recentGenres = recentGenres
        self.downloadedAlbums = downloadedAlbums
        self.favoriteSongs = favoriteSongs
        self.quickShuffleAll = quickShuffleAll
        self.quickShuffleFavorites = quickShuffleFavorites
        self.quickShuffleDownloads = quickShuffleDownloads
        self.eligibleSongIDs = eligibleSongIDs
        self.eligibleSongsByAlbumID = eligibleSongsByAlbumID
        self.syncedArtistIDByNormalizedName = syncedArtistIDByNormalizedName
    }

    public static let empty = HomeFeedSnapshot(
        eligibleAlbums: [],
        eligibleSongs: [],
        recentlyPlayedSources: [],
        recentAlbums: [],
        recentPlaylists: [],
        recentGenres: [],
        downloadedAlbums: [],
        favoriteSongs: [],
        quickShuffleAll: HomeQuickShufflePlan(kind: .allSongs, songs: []),
        quickShuffleFavorites: HomeQuickShufflePlan(kind: .favorites, songs: []),
        quickShuffleDownloads: HomeQuickShufflePlan(kind: .downloads, songs: []),
        eligibleSongIDs: [],
        eligibleSongsByAlbumID: [:],
        syncedArtistIDByNormalizedName: [:]
    )

    public var isEmpty: Bool {
        eligibleAlbums.isEmpty && eligibleSongs.isEmpty
    }

    public func eligibleSongs(for album: Album) -> [Song] {
        return album.songs.filter { eligibleSongIDs.contains($0.id) }
    }

    public func quickShufflePlan(for kind: HomeQuickShuffleKind) -> HomeQuickShufflePlan {
        switch kind {
        case .allSongs: return quickShuffleAll
        case .favorites: return quickShuffleFavorites
        case .downloads: return quickShuffleDownloads
        }
    }

    /// Resolves the active random album, keeping `currentID` if still eligible or falling back deterministically.
    public func resolveRandomAlbum(currentID: Album.ID?) -> Album? {
        if let currentID, let matching = eligibleAlbumsByID[currentID] {
            return matching
        }
        return recentAlbums.first ?? eligibleAlbums.first
    }

    /// Picks a replacement random eligible album, avoiding `currentID` whenever at least two eligible albums exist.
    public func pickNextRandomAlbum<G: RandomNumberGenerator>(
        excluding currentID: Album.ID?,
        using generator: inout G
    ) -> Album? {
        guard !eligibleAlbums.isEmpty else { return nil }
        let candidates: [Album]
        if let currentID {
            let others = eligibleAlbums.filter { $0.id != currentID }
            candidates = others.isEmpty ? eligibleAlbums : others
        } else {
            candidates = eligibleAlbums
        }
        return candidates.randomElement(using: &generator)
    }

    public func pickNextRandomAlbum(excluding currentID: Album.ID?) -> Album? {
        var generator = SystemRandomNumberGenerator()
        return pickNextRandomAlbum(excluding: currentID, using: &generator)
    }

    public func instantMixSeed(for album: Album) -> InstantMixSeed? {
        InstantMixSeed.forAlbum(album, eligibleSongs: eligibleSongs(for: album))
    }

    public func instantMixSeed(for song: Song) -> InstantMixSeed? {
        guard eligibleSongIDs.contains(song.id) else { return nil }
        return InstantMixSeed.forSong(song)
    }

    public func instantMixSeed(for playlist: Playlist) -> InstantMixSeed? {
        InstantMixSeed.forPlaylist(playlist)
    }

    public func instantMixSeed(for genre: HomeGenre) -> InstantMixSeed? {
        InstantMixSeed.forGenre(genre)
    }

    public func instantMixSeed(forArtist artist: String) -> InstantMixSeed? {
        let key = HomeItemIdentity.normalizedKey(artist)
        guard !key.isEmpty else { return nil }
        let songs = eligibleSongs.filter {
            HomeItemIdentity.normalizedKey($0.artist) == key
                || HomeItemIdentity.normalizedKey($0.album.artist) == key
        }
        guard !songs.isEmpty else { return nil }
        return InstantMixSeed.forArtist(
            name: artist.trimmingCharacters(in: .whitespacesAndNewlines),
            syncedArtistID: syncedArtistIDByNormalizedName[key],
            songs: songs
        )
    }

    /// Chooses the best available Jellyfin Instant Mix seed for the Home quick action.
    public func defaultInstantMixSeed(currentSong: Song?, featuredAlbum: Album?) -> InstantMixSeed? {
        if let currentSong,
           eligibleSongIDs.contains(currentSong.id),
           let seed = InstantMixSeed.forSong(currentSong) {
            return seed
        }
        if let featuredAlbum, let seed = instantMixSeed(for: featuredAlbum) {
            return seed
        }
        for source in recentlyPlayedSources {
            if let seed = source.instantMixSeed {
                return seed
            }
        }
        for album in recentAlbums {
            if let seed = instantMixSeed(for: album) {
                return seed
            }
        }
        return nil
    }
}
