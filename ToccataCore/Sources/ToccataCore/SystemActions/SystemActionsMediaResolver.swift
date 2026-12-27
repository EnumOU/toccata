import Foundation
import Synchronization

/// Copies of one immutable snapshot share each lazily filtered collection.
private final class SnapshotCache<Value: Sendable>: Sendable {
    private let storage = Mutex<Value?>(nil)

    func value(_ build: () -> Value) -> Value {
        storage.withLock { cached in
            if let cached { return cached }
            let value = build()
            cached = value
            return value
        }
    }
}

// MARK: - Account-Scoped Library Snapshot

/// Immutable, account-scoped, exclusion-aware snapshot of the active library and playback state
/// used by SiriKit media handlers, App Intents / Shortcuts, and navigation resolvers.
public struct SystemActionsLibrarySnapshot: Sendable {
    public let accountScope: AccountScope?
    public let isSignedInOnline: Bool
    public let isOffline: Bool
    private let catalog: Library
    private let resolvePlaylists: (@Sendable () -> [Playlist])?
    private let libraryCache = SnapshotCache<Library>()

    public var library: Library {
        guard let resolvePlaylists else { return catalog }
        return libraryCache.value { catalog.replacingPlaylists(resolvePlaylists()) }
    }
    public let browseMetadata: BrowseMetadataSnapshot
    public let albumCollections: [LibraryAlbumCollection]
    public let eligibleSongIDs: Set<Song.ID>
    public let favoriteSongIDs: Set<Song.ID>
    public let downloadedSongIDs: Set<Song.ID>
    public let recentlyPlayed: [Album]
    public let recentSources: [RecentPlaybackSource]
    public let currentSong: Song?
    public let isPlaying: Bool
    public let currentPosition: Double
    public let currentDuration: Double
    public let repeatMode: PlaybackQueue.RepeatMode
    public let isShuffled: Bool
    public let hasQueueEntries: Bool
    public let currentTrackFormatSummary: String?

    public init(
        accountScope: AccountScope? = nil,
        isSignedInOnline: Bool = false,
        isOffline: Bool = false,
        library: Library,
        resolvePlaylists: (@Sendable () -> [Playlist])? = nil,
        browseMetadata: BrowseMetadataSnapshot = .empty,
        albumCollections: [LibraryAlbumCollection] = [],
        eligibleSongIDs: Set<Song.ID>? = nil,
        favoriteSongIDs: Set<Song.ID> = [],
        downloadedSongIDs: Set<Song.ID> = [],
        recentlyPlayed: [Album] = [],
        recentSources: [RecentPlaybackSource] = [],
        currentSong: Song? = nil,
        isPlaying: Bool = false,
        currentPosition: Double = 0,
        currentDuration: Double = 0,
        repeatMode: PlaybackQueue.RepeatMode = .off,
        isShuffled: Bool = false,
        hasQueueEntries: Bool = false,
        currentTrackFormatSummary: String? = nil
    ) {
        self.accountScope = accountScope
        self.isSignedInOnline = isSignedInOnline
        self.isOffline = isOffline
        self.catalog = library
        self.resolvePlaylists = resolvePlaylists
        self.browseMetadata = browseMetadata
        self.albumCollections = albumCollections
        self.eligibleSongIDs = eligibleSongIDs ?? Set(library.songs.map(\.id))
        self.favoriteSongIDs = favoriteSongIDs
        self.downloadedSongIDs = downloadedSongIDs
        self.recentlyPlayed = recentlyPlayed
        self.recentSources = recentSources
        self.currentSong = currentSong
        self.isPlaying = isPlaying
        self.currentPosition = currentPosition
        self.currentDuration = currentDuration
        self.repeatMode = repeatMode
        self.isShuffled = isShuffled
        self.hasQueueEntries = hasQueueEntries
        self.currentTrackFormatSummary = currentTrackFormatSummary
    }

    /// Opaque scope tag (`AccountScope.storageKey` or `"local"`). Never exposes raw server/user IDs.
    public var scopeTag: String {
        accountScope?.storageKey ?? "local"
    }

    public func isSongEligible(_ song: Song) -> Bool {
        song.track.jellyfinID == nil || eligibleSongIDs.contains(song.id)
    }

    public func isSongPlayable(_ song: Song) -> Bool {
        guard isSongEligible(song) else { return false }
        if isOffline {
            return downloadedSongIDs.contains(song.id)
        }
        return true
    }

    func eligibleSong(id: Song.ID) -> Song? {
        catalog.songs.first { $0.id == id && isSongEligible($0) }
    }

    private let artistCache = SnapshotCache<[BrowseArtistItem]>()
    var eligibleArtists: [BrowseArtistItem] {
        artistCache.value {
            BrowseEngine.artists(
                in: Library(albums: eligibleAlbums, playlists: []),
                metadata: browseMetadata, sort: .name, direction: .ascending, topTrackLimit: 0
            )
        }
    }

    private let eligibleSongsCache = SnapshotCache<[Song]>()
    public var eligibleSongs: [Song] {
        eligibleSongsCache.value {
            catalog.songs.filter { isSongEligible($0) }
        }
    }

    public var playableSongs: [Song] {
        catalog.songs.filter { isSongPlayable($0) }
    }

    public func eligibleSongs(in songs: [Song]) -> [Song] {
        songs.filter { isSongEligible($0) }
    }

    public func playableSongs(in songs: [Song]) -> [Song] {
        songs.filter { isSongPlayable($0) }
    }

    private let eligibleAlbumsCache = SnapshotCache<[Album]>()
    public var eligibleAlbums: [Album] {
        eligibleAlbumsCache.value {
            catalog.albums.compactMap { album in
                let kept = album.tracks.filter { isSongEligible(Song(album: album, track: $0)) }
                guard !kept.isEmpty else { return nil }
                if kept.count == album.tracks.count { return album }
                return Album(id: album.id, artist: album.artist, title: album.title, year: album.year, tracks: kept)
            }
        }
    }

    private let eligiblePlaylistsCache = SnapshotCache<[Playlist]>()
    public var eligiblePlaylists: [Playlist] {
        eligiblePlaylistsCache.value {
            library.playlists.compactMap { playlist in
                let kept = playlist.songs.filter { isSongEligible($0) }
                guard !kept.isEmpty else { return nil }
                if kept.count == playlist.songs.count { return playlist }
                return Playlist(id: playlist.id, title: playlist.title, songs: kept)
            }
        }
    }

    /// All visible playlists including empty ones (needed for playlist additions where an empty
    /// user playlist is still a valid destination).
    public var allPlaylistsForEditing: [Playlist] {
        library.playlists
    }
}

// MARK: - Scoped Media Identifier Codec

public enum SiriMediaItemKind: String, Codable, Hashable, Sendable {
    case song
    case album
    case artist
    case playlist
    case genre
    case contextual
}

public struct SiriScopedMediaIdentifier: Equatable, Hashable, Sendable {
    public let scopeTag: String
    public let kind: SiriMediaItemKind
    public let rawValue: String

    public init(scopeTag: String, kind: SiriMediaItemKind, rawValue: String) {
        self.scopeTag = scopeTag
        self.kind = kind
        self.rawValue = rawValue
    }

    private static let prefix = "toccata.siri.v1"

    public var encoded: String {
        let payload = Data(rawValue.utf8).base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
        return "\(Self.prefix):\(scopeTag):\(kind.rawValue):\(payload)"
    }

    public static func decode(_ identifier: String) -> SiriScopedMediaIdentifier? {
        let parts = identifier.split(separator: ":", maxSplits: 3, omittingEmptySubsequences: false)
        guard parts.count == 4,
              parts[0] == prefix,
              !parts[1].isEmpty,
              let kind = SiriMediaItemKind(rawValue: String(parts[2])),
              !parts[3].isEmpty else {
            return nil
        }
        var base64 = String(parts[3])
            .replacingOccurrences(of: "-", with: "+")
            .replacingOccurrences(of: "_", with: "/")
        let remainder = base64.count % 4
        if remainder > 0 {
            base64 += String(repeating: "=", count: 4 - remainder)
        }
        guard let data = Data(base64Encoded: base64),
              let rawValue = String(data: data, encoding: .utf8),
              !rawValue.isEmpty else {
            return nil
        }
        return SiriScopedMediaIdentifier(scopeTag: String(parts[1]), kind: kind, rawValue: rawValue)
    }
}

// MARK: - SiriKit Pure Request / Plan Types

public enum SiriMediaSearchType: String, Hashable, Sendable {
    case unknown
    case song
    case album
    case artist
    case playlist
    case genre
    case music
}

public enum SiriMediaSortPreference: String, Hashable, Sendable {
    case unknown
    case newest
    case oldest
    case best
    case popular
    case recommended
}

public enum SiriMediaReferenceKind: String, Hashable, Sendable {
    case unknown
    case currentlyPlaying
    case my
}

public enum SystemQueuePlacement: String, CaseIterable, Codable, Hashable, Sendable {
    case playNow
    case playNext
    case playLater
}

public struct SiriMediaSearchQuery: Equatable, Hashable, Sendable {
    public let mediaType: SiriMediaSearchType
    public let sortOrder: SiriMediaSortPreference
    public let mediaName: String?
    public let artistName: String?
    public let albumName: String?
    public let genreNames: [String]
    public let moodNames: [String]
    public let reference: SiriMediaReferenceKind
    public let mediaIdentifier: String?

    public init(
        mediaType: SiriMediaSearchType = .unknown,
        sortOrder: SiriMediaSortPreference = .unknown,
        mediaName: String? = nil,
        artistName: String? = nil,
        albumName: String? = nil,
        genreNames: [String] = [],
        moodNames: [String] = [],
        reference: SiriMediaReferenceKind = .unknown,
        mediaIdentifier: String? = nil
    ) {
        self.mediaType = mediaType
        self.sortOrder = sortOrder
        self.mediaName = Self.clean(mediaName)
        self.artistName = Self.clean(artistName)
        self.albumName = Self.clean(albumName)
        self.genreNames = genreNames.compactMap(Self.clean)
        self.moodNames = moodNames.compactMap(Self.clean)
        self.reference = reference
        self.mediaIdentifier = Self.clean(mediaIdentifier)
    }

    public var supportsPlaylistAddition: Bool {
        switch mediaType {
        case .artist, .playlist, .genre: false
        case .unknown, .music, .song, .album: true
        }
    }

    public var isEmpty: Bool {
        mediaName == nil && artistName == nil && albumName == nil
            && genreNames.isEmpty && moodNames.isEmpty && mediaIdentifier == nil
            && sortOrder == .unknown && reference == .unknown
    }

    private static func clean(_ value: String?) -> String? {
        guard let value else { return nil }
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }
}

public struct SiriPlayMediaRequest: Equatable, Sendable {
    public let resolvedIdentifiers: [String]
    public let search: SiriMediaSearchQuery?
    public let playShuffled: Bool?
    public let repeatMode: PlaybackQueue.RepeatMode?
    public let resumePlayback: Bool?
    public let placement: SystemQueuePlacement

    public init(
        resolvedIdentifiers: [String] = [],
        search: SiriMediaSearchQuery? = nil,
        playShuffled: Bool? = nil,
        repeatMode: PlaybackQueue.RepeatMode? = nil,
        resumePlayback: Bool? = nil,
        placement: SystemQueuePlacement = .playNow
    ) {
        self.resolvedIdentifiers = resolvedIdentifiers
        self.search = search
        self.playShuffled = playShuffled
        self.repeatMode = repeatMode
        self.resumePlayback = resumePlayback
        self.placement = placement
    }
}

public struct SiriMediaCandidate: Equatable, Hashable, Sendable {
    public let identifier: String
    public let kind: SiriMediaItemKind
    public let title: String
    public let artist: String?
    public let albumID: String?

    public init(
        identifier: String,
        kind: SiriMediaItemKind,
        title: String,
        artist: String? = nil,
        albumID: String? = nil
    ) {
        self.identifier = identifier
        self.kind = kind
        self.title = title
        self.artist = artist
        self.albumID = albumID
    }
}

public enum SiriCandidateResolution: Equatable, Sendable {
    case resolved([SiriMediaCandidate])
    case disambiguate([SiriMediaCandidate])
    case notFound(String)
    case accountMismatch
}

public enum SiriPlaybackPlan: Equatable, Sendable {
    case resumeCurrentQueue
    case replaceAndPlay(
        songs: [Song],
        startIndex: Int,
        shuffled: Bool,
        source: RecentPlaybackSource?,
        repeatMode: PlaybackQueue.RepeatMode?,
        summaryTitle: String
    )
    case enqueue(
        songs: [Song],
        placement: PlaybackQueue.EnqueuePlacement,
        summaryTitle: String
    )
    case unavailableOffline(String)
    case notFound(String)
    case accountMismatch
}

public enum SiriAffinityPreference: String, Hashable, Sendable {
    case like
    case dislike
}

public enum SiriAffinityPlan: Equatable, Sendable {
    case updateFavorite(target: LibraryFavoriteTarget, isFavorite: Bool, displayTitle: String)
    case localSongFavorite(song: Song, isFavorite: Bool)
    case requiresOnlineAccount
    case notFound(String)
    case accountMismatch
}

public enum SiriPlaylistDestinationResolution: Equatable, Sendable {
    case resolved(playlist: Playlist)
    case disambiguate([Playlist])
    case notFound(String)
}

public enum SiriAddToPlaylistPlan: Equatable, Sendable {
    case add(songs: [Song], playlistID: String, playlistTitle: String, sourceTitle: String)
    case requiresOnlineAccount
    case playlistNotFound(String)
    case mediaNotFound(String)
    case accountMismatch
}

// MARK: - SiriKit & Named-Play Media Resolver

public enum SiriMediaResolver: Sendable {
    // Siri's spoken language can differ from Toccata's display language.
    // Only generic media queries use these phrases. Named items keep their literal titles.
    private static let favoritesKeywords = Set([
        "favorite", "favorites", "favourite", "favourites", "loved", "liked", "liked songs", "my favorites", "my favourites",
        "favoris", "mes favoris", "favoriten", "meine favoriten", "favoriter", "mina favoriter"
    ].map(normalize))
    private static let downloadsKeywords = Set([
        "download", "downloads", "downloaded", "offline", "saved", "my downloads", "downloaded music",
        "téléchargements", "mes téléchargements", "musique téléchargée", "meine downloads",
        "geladene musik", "hämtat", "hämtad musik", "nedladdningar", "mina nedladdningar"
    ].map(normalize))
    private static let recentKeywords = Set([
        "recent", "recently added", "latest", "newest", "new music",
        "ajouts récents", "ajoutés récemment", "zuletzt hinzugefügt", "nyligen tillagda", "senast tillagda"
    ].map(normalize))
    private static let popularKeywords = Set([
        "popular", "most played", "top tracks", "top songs",
        "les plus écoutés", "les plus écoutées", "meistgespielt", "am häufigsten gespielt", "mest spelade"
    ].map(normalize))

    // MARK: - Candidate Resolution (for SiriKit resolveMediaItems)

    public static func resolvePlayCandidates(
        search: SiriMediaSearchQuery?,
        resumePlayback: Bool?,
        in snapshot: SystemActionsLibrarySnapshot,
        maxDisambiguation: Int = 5
    ) -> SiriCandidateResolution {
        if resumePlayback == true && (search == nil || search?.isEmpty == true) {
            if let current = snapshot.currentSong, snapshot.hasQueueEntries {
                let id = SiriScopedMediaIdentifier(
                    scopeTag: snapshot.scopeTag,
                    kind: .contextual,
                    rawValue: "resume"
                ).encoded
                return .resolved([
                    SiriMediaCandidate(
                        identifier: id,
                        kind: .contextual,
                        title: current.title,
                        artist: current.artist,
                        albumID: current.album.id
                    )
                ])
            }
            return .notFound(String(localized: "Nothing is queued to resume."))
        }

        guard let search else {
            return resolveContextualCandidate(query: SiriMediaSearchQuery(mediaType: .music), in: snapshot)
        }

        if let rawID = search.mediaIdentifier {
            return resolveIdentifierCandidate(rawID, in: snapshot)
        }

        if search.reference == .currentlyPlaying {
            return resolveCurrentlyPlayingContextCandidate(search: search, in: snapshot)
        }

        if let contextual = detectContextualKind(for: search) {
            return makeContextualResolution(contextual, in: snapshot)
        }

        switch search.mediaType {
        case .song:
            return resolveSongCandidates(search: search, in: snapshot, maxDisambiguation: maxDisambiguation)
        case .album:
            return resolveAlbumCandidates(search: search, in: snapshot, maxDisambiguation: maxDisambiguation)
        case .artist:
            return resolveArtistCandidates(search: search, in: snapshot, maxDisambiguation: maxDisambiguation)
        case .playlist:
            return resolvePlaylistCandidates(search: search, in: snapshot, maxDisambiguation: maxDisambiguation)
        case .genre:
            return resolveGenreCandidates(search: search, in: snapshot, maxDisambiguation: maxDisambiguation)
        case .music, .unknown:
            return resolveUnspecifiedCandidates(search: search, in: snapshot, maxDisambiguation: maxDisambiguation)
        }
    }

    // MARK: - Playback Execution Planning

    public static func planPlayback(
        for request: SiriPlayMediaRequest,
        in snapshot: SystemActionsLibrarySnapshot,
        allowsContextualSearch: Bool = true
    ) -> SiriPlaybackPlan {
        // 1. Explicit resume with no new media target preserves the current queue.
        if request.resumePlayback == true
            && request.resolvedIdentifiers.isEmpty
            && (request.search == nil || request.search?.isEmpty == true) {
            return planResume(in: snapshot)
        }

        // 2. Resolved identifiers from SiriKit resolution step (account-scoped).
        if let firstID = request.resolvedIdentifiers.first {
            return planForScopedIdentifier(firstID, request: request, in: snapshot)
        }

        // 3. Direct search query resolution.
        guard let search = request.search else {
            return planContextual(.allMusic, request: request, in: snapshot)
        }

        if let rawID = search.mediaIdentifier {
            return planForScopedIdentifier(rawID, request: request, in: snapshot)
        }

        if search.reference == .currentlyPlaying {
            return planForCurrentlyPlayingContext(search: search, request: request, in: snapshot)
        }

        if allowsContextualSearch, let contextual = detectContextualKind(for: search) {
            return planContextual(contextual, request: request, in: snapshot)
        }

        switch search.mediaType {
        case .song:
            return planSong(search: search, request: request, in: snapshot)
        case .album:
            return planAlbum(search: search, request: request, in: snapshot)
        case .artist:
            return planArtist(search: search, request: request, in: snapshot)
        case .playlist:
            return planPlaylist(search: search, request: request, in: snapshot)
        case .genre:
            return planGenre(search: search, request: request, in: snapshot)
        case .music, .unknown:
            return planUnspecified(search: search, request: request, in: snapshot)
        }
    }

    private static func planResume(in snapshot: SystemActionsLibrarySnapshot) -> SiriPlaybackPlan {
        guard snapshot.hasQueueEntries, let current = snapshot.currentSong else {
            return .notFound(String(localized: "There is no active queue to resume."))
        }
        guard snapshot.isSongEligible(current) else {
            return .notFound(String(localized: "The current track is no longer available."))
        }
        guard snapshot.isSongPlayable(current) else {
            return .unavailableOffline(String(localized: "\"\(current.title)\" is not downloaded for offline playback."))
        }
        return .resumeCurrentQueue
    }

    // MARK: - Favorite / Affinity Planning (INUpdateMediaAffinityIntent)

    public static func planAffinityUpdate(
        resolvedIdentifiers: [String],
        search: SiriMediaSearchQuery?,
        affinity: SiriAffinityPreference,
        in snapshot: SystemActionsLibrarySnapshot
    ) -> SiriAffinityPlan {
        let isFavorite = (affinity == .like)

        // Check scoped identifier first.
        if let rawID = resolvedIdentifiers.first ?? search?.mediaIdentifier {
            guard let decoded = SiriScopedMediaIdentifier.decode(rawID) else {
                return .notFound(String(localized: "Could not identify the requested media item."))
            }
            guard decoded.scopeTag == snapshot.scopeTag else {
                return .accountMismatch
            }
            return affinityPlan(for: decoded, isFavorite: isFavorite, in: snapshot)
        }

        // Currently playing or unspecified target defaults to the active track.
        if search == nil || search?.isEmpty == true || search?.reference == .currentlyPlaying {
            guard let current = snapshot.currentSong else {
                return .notFound(String(localized: "Nothing is currently playing."))
            }
            return affinityPlan(forSong: current, isFavorite: isFavorite, in: snapshot)
        }

        guard let search else {
            return .notFound(String(localized: "Nothing is currently playing."))
        }

        switch search.mediaType {
        case .album:
            if let album = rankedAlbums(for: search, in: snapshot).first?.item {
                return affinityPlan(forAlbum: album, isFavorite: isFavorite, in: snapshot)
            }
        case .artist:
            if let artist = rankedArtists(for: search, in: snapshot).first?.item {
                return affinityPlan(forArtist: artist.name, isFavorite: isFavorite, in: snapshot)
            }
        case .playlist:
            if let playlist = rankedPlaylists(for: search, includeEmpty: true, in: snapshot).first?.item {
                return affinityPlan(forPlaylist: playlist, isFavorite: isFavorite, in: snapshot)
            }
        case .song:
            if let song = rankedSongs(for: search, in: snapshot).first?.item {
                return affinityPlan(forSong: song, isFavorite: isFavorite, in: snapshot)
            }
        case .genre, .music, .unknown:
            if let song = rankedSongs(for: search, in: snapshot).first?.item {
                return affinityPlan(forSong: song, isFavorite: isFavorite, in: snapshot)
            }
            if let album = rankedAlbums(for: search, in: snapshot).first?.item {
                return affinityPlan(forAlbum: album, isFavorite: isFavorite, in: snapshot)
            }
            if let playlist = rankedPlaylists(for: search, includeEmpty: true, in: snapshot).first?.item {
                return affinityPlan(forPlaylist: playlist, isFavorite: isFavorite, in: snapshot)
            }
            if let artist = rankedArtists(for: search, in: snapshot).first?.item {
                return affinityPlan(forArtist: artist.name, isFavorite: isFavorite, in: snapshot)
            }
        }

        return .notFound(String(localized: "Could not find a matching item in your library."))
    }

    // MARK: - Playlist Addition Planning (INAddMediaIntent)

    public static func resolveDestinationPlaylist(
        named rawName: String?,
        in snapshot: SystemActionsLibrarySnapshot,
        maxDisambiguation: Int = 5
    ) -> SiriPlaylistDestinationResolution {
        guard let name = rawName?.trimmingCharacters(in: .whitespacesAndNewlines), !name.isEmpty else {
            return .notFound(String(localized: "Specify a playlist name."))
        }
        let ranked = matchPlaylists(query: name, in: snapshot.allPlaylistsForEditing)
        guard let first = ranked.first else {
            return .notFound(String(localized: "Could not find a playlist named \"\(name)\"."))
        }
        let tied = ranked.filter { $0.rank == first.rank }.prefix(maxDisambiguation).map(\.item)
        if tied.count > 1 {
            return .disambiguate(Array(tied))
        }
        return .resolved(playlist: first.item)
    }

    public static func planAddToPlaylist(
        resolvedIdentifiers: [String],
        search: SiriMediaSearchQuery?,
        destinationPlaylistName: String?,
        in snapshot: SystemActionsLibrarySnapshot
    ) -> SiriAddToPlaylistPlan {
        guard snapshot.isSignedInOnline else {
            return .requiresOnlineAccount
        }

        let destination = resolveDestinationPlaylist(named: destinationPlaylistName, in: snapshot)
        let targetPlaylist: Playlist
        switch destination {
        case let .resolved(playlist):
            targetPlaylist = playlist
        case .disambiguate:
            return .playlistNotFound(String(localized: "More than one playlist matches. Specify a unique playlist name."))
        case let .notFound(message):
            return .playlistNotFound(message)
        }

        // Resolve source songs.
        if let rawID = resolvedIdentifiers.first ?? search?.mediaIdentifier {
            guard let decoded = SiriScopedMediaIdentifier.decode(rawID) else {
                return .mediaNotFound(String(localized: "Could not identify the requested media."))
            }
            guard decoded.scopeTag == snapshot.scopeTag else {
                return .accountMismatch
            }
            switch decoded.kind {
            case .song:
                guard let song = findEligibleSong(id: decoded.rawValue, in: snapshot),
                      song.track.jellyfinID != nil else {
                    return .mediaNotFound(String(localized: "That song is not available in your Jellyfin library."))
                }
                return .add(songs: [song], playlistID: targetPlaylist.id, playlistTitle: targetPlaylist.title, sourceTitle: song.title)
            case .album:
                guard let album = snapshot.eligibleAlbums.first(where: { $0.id == decoded.rawValue }) else {
                    return .mediaNotFound(String(localized: "That album is not available in your Jellyfin library."))
                }
                let jellyfinSongs = album.songs.filter { $0.track.jellyfinID != nil }
                guard !jellyfinSongs.isEmpty else {
                    return .mediaNotFound(String(localized: "That album cannot be added to a Jellyfin playlist."))
                }
                return .add(songs: jellyfinSongs, playlistID: targetPlaylist.id, playlistTitle: targetPlaylist.title, sourceTitle: album.title)
            default:
                return .mediaNotFound(String(localized: "Only songs and albums can be added to a playlist."))
            }
        }

        if search?.supportsPlaylistAddition == false {
            return .mediaNotFound(String(localized: "Only songs and albums can be added to a playlist."))
        }

        // Default to currently playing track if unspecified or currentlyPlaying.
        if search == nil || search?.isEmpty == true || search?.reference == .currentlyPlaying {
            guard let current = snapshot.currentSong else {
                return .mediaNotFound(String(localized: "Nothing is currently playing."))
            }
            guard snapshot.isSongEligible(current), current.track.jellyfinID != nil else {
                return .mediaNotFound(String(localized: "The current track cannot be added to a Jellyfin playlist."))
            }
            return .add(songs: [current], playlistID: targetPlaylist.id, playlistTitle: targetPlaylist.title, sourceTitle: current.title)
        }

        guard let search else {
            return .mediaNotFound(String(localized: "Nothing is currently playing."))
        }

        if search.mediaType == .album {
            if let album = rankedAlbums(for: search, in: snapshot).first?.item {
                let songs = album.songs.filter { $0.track.jellyfinID != nil }
                if !songs.isEmpty {
                    return .add(songs: songs, playlistID: targetPlaylist.id, playlistTitle: targetPlaylist.title, sourceTitle: album.title)
                }
            }
            return .mediaNotFound(String(localized: "Could not find that album in your library."))
        }

        if let song = rankedSongs(for: search, in: snapshot).first?.item, song.track.jellyfinID != nil {
            return .add(songs: [song], playlistID: targetPlaylist.id, playlistTitle: targetPlaylist.title, sourceTitle: song.title)
        }
        if search.mediaType != .song, let album = rankedAlbums(for: search, in: snapshot).first?.item {
            let songs = album.songs.filter { $0.track.jellyfinID != nil }
            if !songs.isEmpty {
                return .add(songs: songs, playlistID: targetPlaylist.id, playlistTitle: targetPlaylist.title, sourceTitle: album.title)
            }
        }
        return .mediaNotFound(String(localized: "Could not find matching music to add."))
    }

    // MARK: - Internal Contextual & Matching Helpers

    private enum ContextualRequestKind: String {
        case favorites
        case downloads
        case recentlyAdded
        case popular
        case allMusic
    }

    private static func detectContextualKind(for search: SiriMediaSearchQuery) -> ContextualRequestKind? {
        if search.mediaName != nil {
            switch search.mediaType {
            case .song, .album, .artist, .playlist, .genre: return nil
            case .music, .unknown: break
            }
        }
        let nameKey = normalize(search.mediaName ?? "")
        let moodKeys = search.moodNames.map(normalize)

        if favoritesKeywords.contains(nameKey) || moodKeys.contains(where: { favoritesKeywords.contains($0) }) {
            return .favorites
        }
        if downloadsKeywords.contains(nameKey) {
            return .downloads
        }
        if search.mediaName == nil && search.artistName == nil && search.albumName == nil && search.genreNames.isEmpty {
            switch search.sortOrder {
            case .newest: return .recentlyAdded
            case .popular: return .popular
            case .best: return .favorites
            case .recommended: return .favorites
            default: break
            }
            if search.reference == .my {
                return .favorites
            }
            if search.mediaType == .music || search.mediaType == .unknown {
                return .allMusic
            }
        }
        if recentKeywords.contains(nameKey) {
            return .recentlyAdded
        }
        if popularKeywords.contains(nameKey) {
            return .popular
        }
        return nil
    }

    private static func resolveContextualCandidate(
        query: SiriMediaSearchQuery,
        in snapshot: SystemActionsLibrarySnapshot
    ) -> SiriCandidateResolution {
        let kind = detectContextualKind(for: query) ?? .allMusic
        return makeContextualResolution(kind, in: snapshot)
    }

    private static func makeContextualResolution(
        _ kind: ContextualRequestKind,
        in snapshot: SystemActionsLibrarySnapshot
    ) -> SiriCandidateResolution {
        let title: String
        let hasMatches: Bool
        switch kind {
        case .favorites:
            title = String(localized: "Favorites")
            hasMatches = !snapshot.eligibleSongs.filter { snapshot.favoriteSongIDs.contains($0.id) }.isEmpty
        case .downloads:
            title = String(localized: "Downloads")
            hasMatches = !snapshot.eligibleSongs.filter { snapshot.downloadedSongIDs.contains($0.id) }.isEmpty
        case .recentlyAdded:
            title = String(localized: "Recently Added")
            hasMatches = !snapshot.eligibleAlbums.isEmpty
        case .popular:
            title = String(localized: "Most Played")
            hasMatches = !snapshot.eligibleSongs.isEmpty
        case .allMusic:
            title = String(localized: "Library")
            hasMatches = !snapshot.eligibleSongs.isEmpty
        }

        guard hasMatches else {
            return .notFound(String(localized: "No playable music found for \(title)."))
        }
        let id = SiriScopedMediaIdentifier(scopeTag: snapshot.scopeTag, kind: .contextual, rawValue: kind.rawValue).encoded
        return .resolved([SiriMediaCandidate(identifier: id, kind: .contextual, title: title)])
    }

    private static func resolveCurrentlyPlayingContextCandidate(
        search: SiriMediaSearchQuery,
        in snapshot: SystemActionsLibrarySnapshot
    ) -> SiriCandidateResolution {
        guard let current = snapshot.currentSong else {
            return .notFound(String(localized: "Nothing is currently playing."))
        }
        switch search.mediaType {
        case .album:
            let id = SiriScopedMediaIdentifier(scopeTag: snapshot.scopeTag, kind: .album, rawValue: current.album.id).encoded
            return .resolved([SiriMediaCandidate(identifier: id, kind: .album, title: current.album.title, artist: current.album.artist, albumID: current.album.id)])
        case .artist:
            let id = SiriScopedMediaIdentifier(scopeTag: snapshot.scopeTag, kind: .artist, rawValue: current.artist).encoded
            return .resolved([SiriMediaCandidate(identifier: id, kind: .artist, title: current.artist, artist: current.artist, albumID: current.album.id)])
        default:
            let id = SiriScopedMediaIdentifier(scopeTag: snapshot.scopeTag, kind: .song, rawValue: current.id).encoded
            return .resolved([SiriMediaCandidate(identifier: id, kind: .song, title: current.title, artist: current.artist, albumID: current.album.id)])
        }
    }

    private static func resolveIdentifierCandidate(
        _ identifier: String,
        in snapshot: SystemActionsLibrarySnapshot
    ) -> SiriCandidateResolution {
        guard let decoded = SiriScopedMediaIdentifier.decode(identifier) else {
            return .notFound(String(localized: "Could not recognize that media identifier."))
        }
        guard decoded.scopeTag == snapshot.scopeTag else {
            return .accountMismatch
        }
        switch decoded.kind {
        case .song:
            guard let song = findEligibleSong(id: decoded.rawValue, in: snapshot) else {
                return .notFound(String(localized: "That song is not available."))
            }
            return .resolved([SiriMediaCandidate(identifier: identifier, kind: .song, title: song.title, artist: song.artist, albumID: song.album.id)])
        case .album:
            guard let album = snapshot.eligibleAlbums.first(where: { $0.id == decoded.rawValue }) else {
                return .notFound(String(localized: "That album is not available."))
            }
            return .resolved([SiriMediaCandidate(identifier: identifier, kind: .album, title: album.title, artist: album.artist, albumID: album.id)])
        case .artist:
            let artistSongs = songs(forArtistNamed: decoded.rawValue, in: snapshot)
            guard !artistSongs.isEmpty else {
                return .notFound(String(localized: "That artist is not available."))
            }
            return .resolved([SiriMediaCandidate(identifier: identifier, kind: .artist, title: decoded.rawValue, artist: decoded.rawValue, albumID: artistSongs.first?.album.id)])
        case .playlist:
            guard let playlist = snapshot.eligiblePlaylists.first(where: { $0.id == decoded.rawValue }) else {
                return .notFound(String(localized: "That playlist is not available."))
            }
            return .resolved([SiriMediaCandidate(identifier: identifier, kind: .playlist, title: playlist.title, albumID: playlist.songs.first?.album.id)])
        case .genre:
            let genres = BrowseEngine.genres(in: snapshot.library, metadata: snapshot.browseMetadata)
            guard let genre = genres.first(where: { normalize($0.name) == normalize(decoded.rawValue) }) else {
                return .notFound(String(localized: "That genre is not available."))
            }
            return .resolved([SiriMediaCandidate(identifier: identifier, kind: .genre, title: genre.name, albumID: genre.albums.first?.id)])
        case .contextual:
            return .resolved([SiriMediaCandidate(identifier: identifier, kind: .contextual, title: decoded.rawValue.capitalized)])
        }
    }

    private static func planForScopedIdentifier(
        _ identifier: String,
        request: SiriPlayMediaRequest,
        in snapshot: SystemActionsLibrarySnapshot
    ) -> SiriPlaybackPlan {
        guard let decoded = SiriScopedMediaIdentifier.decode(identifier) else {
            return .notFound(String(localized: "Could not recognize that media item."))
        }
        guard decoded.scopeTag == snapshot.scopeTag else {
            return .accountMismatch
        }
        switch decoded.kind {
        case .contextual:
            if decoded.rawValue == "resume" {
                return planResume(in: snapshot)
            }
            guard let kind = ContextualRequestKind(rawValue: decoded.rawValue) else {
                return .notFound(String(localized: "Could not recognize that media item."))
            }
            return planContextual(kind, request: request, in: snapshot)

        case .song:
            guard let song = findEligibleSong(id: decoded.rawValue, in: snapshot) else {
                return .notFound(String(localized: "That song is not available."))
            }
            return finalizePlayback(
                eligibleSongs: [song],
                startIndex: 0,
                defaultShuffled: false,
                source: .album(song.album.id),
                summaryTitle: song.title,
                request: request,
                in: snapshot
            )

        case .album:
            guard let album = snapshot.eligibleAlbums.first(where: { $0.id == decoded.rawValue }) else {
                return .notFound(String(localized: "That album is not available."))
            }
            return finalizePlayback(
                eligibleSongs: album.songs,
                startIndex: 0,
                defaultShuffled: false,
                source: .album(album.id),
                summaryTitle: album.title,
                request: request,
                in: snapshot
            )

        case .artist:
            let allArtistSongs = songs(forArtistNamed: decoded.rawValue, in: snapshot)
            guard !allArtistSongs.isEmpty else {
                return .notFound(String(localized: "That artist is not available."))
            }
            let ordered = orderArtistSongs(allArtistSongs, sortOrder: request.search?.sortOrder ?? .unknown, in: snapshot)
            return finalizePlayback(
                eligibleSongs: ordered,
                startIndex: 0,
                defaultShuffled: request.search?.sortOrder == .unknown,
                source: .artist(decoded.rawValue),
                summaryTitle: decoded.rawValue,
                request: request,
                in: snapshot
            )

        case .playlist:
            guard let playlist = snapshot.eligiblePlaylists.first(where: { $0.id == decoded.rawValue }) else {
                return .notFound(String(localized: "That playlist is not available."))
            }
            return finalizePlayback(
                eligibleSongs: playlist.songs,
                startIndex: 0,
                defaultShuffled: false,
                source: .playlist(playlist.id),
                summaryTitle: playlist.title,
                request: request,
                in: snapshot
            )

        case .genre:
            let genres = BrowseEngine.genres(in: snapshot.library, metadata: snapshot.browseMetadata)
            guard let genre = genres.first(where: { normalize($0.name) == normalize(decoded.rawValue) }) else {
                return .notFound(String(localized: "That genre is not available."))
            }
            return finalizePlayback(
                eligibleSongs: snapshot.eligibleSongs(in: genre.songs),
                startIndex: 0,
                defaultShuffled: true,
                source: .genre(genre.name),
                summaryTitle: genre.name,
                request: request,
                in: snapshot
            )
        }
    }

    private static func planForCurrentlyPlayingContext(
        search: SiriMediaSearchQuery,
        request: SiriPlayMediaRequest,
        in snapshot: SystemActionsLibrarySnapshot
    ) -> SiriPlaybackPlan {
        guard let current = snapshot.currentSong else {
            return .notFound(String(localized: "Nothing is currently playing."))
        }
        switch search.mediaType {
        case .album:
            let albumSongs = snapshot.eligibleAlbums.first(where: { $0.id == current.album.id })?.songs ?? [current]
            let start = albumSongs.firstIndex(where: { $0.id == current.id }) ?? 0
            return finalizePlayback(
                eligibleSongs: albumSongs,
                startIndex: start,
                defaultShuffled: false,
                source: .album(current.album.id),
                summaryTitle: current.album.title,
                request: request,
                in: snapshot
            )
        case .artist:
            let artistSongs = songs(forArtistNamed: current.artist, in: snapshot)
            return finalizePlayback(
                eligibleSongs: artistSongs.isEmpty ? [current] : artistSongs,
                startIndex: 0,
                defaultShuffled: true,
                source: .artist(current.artist),
                summaryTitle: current.artist,
                request: request,
                in: snapshot
            )
        default:
            return planResume(in: snapshot)
        }
    }

    private static func planContextual(
        _ kind: ContextualRequestKind,
        request: SiriPlayMediaRequest,
        in snapshot: SystemActionsLibrarySnapshot
    ) -> SiriPlaybackPlan {
        switch kind {
        case .favorites:
            let favs = snapshot.eligibleSongs.filter { snapshot.favoriteSongIDs.contains($0.id) }
            guard !favs.isEmpty else {
                return .notFound(String(localized: "You don't have any favorite songs yet."))
            }
            return finalizePlayback(
                eligibleSongs: favs,
                startIndex: 0,
                defaultShuffled: true,
                source: nil,
                summaryTitle: String(localized: "Favorites"),
                request: request,
                in: snapshot
            )

        case .downloads:
            let downloaded = snapshot.eligibleSongs.filter { snapshot.downloadedSongIDs.contains($0.id) }
            guard !downloaded.isEmpty else {
                return .notFound(String(localized: "You don't have any downloaded songs on this device."))
            }
            return finalizePlayback(
                eligibleSongs: downloaded,
                startIndex: 0,
                defaultShuffled: true,
                source: nil,
                summaryTitle: String(localized: "Downloads"),
                request: request,
                in: snapshot
            )

        case .recentlyAdded:
            let recentAlbums = BrowseEngine.sortAlbums(
                snapshot.eligibleAlbums,
                by: .dateAdded,
                direction: .descending,
                metadata: snapshot.browseMetadata
            )
            let songs = recentAlbums.flatMap(\.songs)
            guard !songs.isEmpty else {
                return .notFound(String(localized: "No recently added music is available."))
            }
            return finalizePlayback(
                eligibleSongs: songs,
                startIndex: 0,
                defaultShuffled: false,
                source: recentAlbums.first.map { .album($0.id) },
                summaryTitle: String(localized: "Recently Added"),
                request: request,
                in: snapshot
            )

        case .popular:
            let popularSongs = BrowseEngine.sortSongs(
                snapshot.eligibleSongs,
                by: .playCount,
                direction: .descending,
                metadata: snapshot.browseMetadata
            ).map(\.song)
            guard !popularSongs.isEmpty else {
                return .notFound(String(localized: "No music is available to play."))
            }
            return finalizePlayback(
                eligibleSongs: popularSongs,
                startIndex: 0,
                defaultShuffled: false,
                source: nil,
                summaryTitle: String(localized: "Most Played"),
                request: request,
                in: snapshot
            )

        case .allMusic:
            let all = snapshot.eligibleSongs
            guard !all.isEmpty else {
                return .notFound(String(localized: "Your library has no playable music."))
            }
            return finalizePlayback(
                eligibleSongs: all,
                startIndex: 0,
                defaultShuffled: true,
                source: nil,
                summaryTitle: String(localized: "Library"),
                request: request,
                in: snapshot
            )
        }
    }

    private static func planSong(
        search: SiriMediaSearchQuery,
        request: SiriPlayMediaRequest,
        in snapshot: SystemActionsLibrarySnapshot
    ) -> SiriPlaybackPlan {
        let matches = rankedSongs(for: search, in: snapshot)
        guard let first = matches.first?.item else {
            return .notFound(String(localized: "Could not find that song in your library."))
        }
        return finalizePlayback(
            eligibleSongs: [first],
            startIndex: 0,
            defaultShuffled: false,
            source: .album(first.album.id),
            summaryTitle: first.title,
            request: request,
            in: snapshot
        )
    }

    private static func planAlbum(
        search: SiriMediaSearchQuery,
        request: SiriPlayMediaRequest,
        in snapshot: SystemActionsLibrarySnapshot
    ) -> SiriPlaybackPlan {
        let matches = rankedAlbums(for: search, in: snapshot)
        guard let album = matches.first?.item else {
            return .notFound(String(localized: "Could not find that album in your library."))
        }
        return finalizePlayback(
            eligibleSongs: album.songs,
            startIndex: 0,
            defaultShuffled: false,
            source: .album(album.id),
            summaryTitle: album.title,
            request: request,
            in: snapshot
        )
    }

    private static func planArtist(
        search: SiriMediaSearchQuery,
        request: SiriPlayMediaRequest,
        in snapshot: SystemActionsLibrarySnapshot
    ) -> SiriPlaybackPlan {
        let matches = rankedArtists(for: search, in: snapshot)
        guard let artist = matches.first?.item else {
            return .notFound(String(localized: "Could not find that artist in your library."))
        }
        let ordered = orderArtistSongs(artist.songs, sortOrder: search.sortOrder, in: snapshot)
        return finalizePlayback(
            eligibleSongs: ordered,
            startIndex: 0,
            defaultShuffled: search.sortOrder == .unknown,
            source: .artist(artist.name),
            summaryTitle: artist.name,
            request: request,
            in: snapshot
        )
    }

    private static func planPlaylist(
        search: SiriMediaSearchQuery,
        request: SiriPlayMediaRequest,
        in snapshot: SystemActionsLibrarySnapshot
    ) -> SiriPlaybackPlan {
        let matches = rankedPlaylists(for: search, includeEmpty: false, in: snapshot)
        guard let playlist = matches.first?.item else {
            return .notFound(String(localized: "Could not find that playlist in your library."))
        }
        return finalizePlayback(
            eligibleSongs: playlist.songs,
            startIndex: 0,
            defaultShuffled: false,
            source: .playlist(playlist.id),
            summaryTitle: playlist.title,
            request: request,
            in: snapshot
        )
    }

    private static func planGenre(
        search: SiriMediaSearchQuery,
        request: SiriPlayMediaRequest,
        in snapshot: SystemActionsLibrarySnapshot
    ) -> SiriPlaybackPlan {
        let matches = rankedGenres(for: search, in: snapshot)
        guard let genre = matches.first?.item else {
            return .notFound(String(localized: "Could not find that genre in your library."))
        }
        return finalizePlayback(
            eligibleSongs: snapshot.eligibleSongs(in: genre.songs),
            startIndex: 0,
            defaultShuffled: true,
            source: .genre(genre.name),
            summaryTitle: genre.name,
            request: request,
            in: snapshot
        )
    }

    // In an untyped request, artist and album details qualify the title. They
    // must not independently match an entire catalog or album.
    private static func titleMatches(_ search: SiriMediaSearchQuery, in snapshot: SystemActionsLibrarySnapshot) -> (
        songs: [(rank: Int, item: Song)],
        albums: [(rank: Int, item: Album)],
        artists: [(rank: Int, item: BrowseArtistItem)]
    ) {
        var songs = rankedSongs(for: search, in: snapshot)
        var albums = rankedAlbums(for: search, in: snapshot)
        var artists = rankedArtists(for: search, in: snapshot)
        if let title = search.mediaName.map(normalize), search.artistName != nil || search.albumName != nil {
            if search.artistName != nil {
                artists = artists.compactMap { match in
                    guard let rank = textMatchRank(normalizedQuery: title, candidate: match.item.name) else { return nil }
                    return (rank * 10, match.item)
                }.sorted { $0.rank < $1.rank }
            }
            if search.albumName != nil {
                albums = albums.compactMap { match in
                    guard let rank = textMatchRank(normalizedQuery: title, candidate: match.item.title) else { return nil }
                    return (match.rank + rank * 10, match.item)
                }.sorted { $0.rank < $1.rank }
            }
            // An exact title and qualifier outrank an identically named album or artist.
            for index in songs.indices where songs[index].rank == 0 {
                songs[index].rank = -1
            }
        }
        return (songs, albums, artists)
    }

    private static func planUnspecified(
        search: SiriMediaSearchQuery,
        request: SiriPlayMediaRequest,
        in snapshot: SystemActionsLibrarySnapshot
    ) -> SiriPlaybackPlan {
        // Explicit genre query
        if !search.genreNames.isEmpty && search.mediaName == nil && search.albumName == nil && search.artistName == nil {
            return planGenre(search: search, request: request, in: snapshot)
        }
        // Explicit album query
        if search.albumName != nil && search.mediaName == nil {
            return planAlbum(search: search, request: request, in: snapshot)
        }
        // Explicit artist-only query
        if search.artistName != nil && search.mediaName == nil && search.albumName == nil {
            return planArtist(search: search, request: request, in: snapshot)
        }

        // Cross-entity best rank search across songs, albums, playlists, artists, genres.
        let matches = titleMatches(search, in: snapshot)
        let songMatch = matches.songs.first
        let albumMatch = matches.albums.first
        let playlistMatch = rankedPlaylists(for: search, includeEmpty: false, in: snapshot).first
        let artistMatch = matches.artists.first
        let genreMatch = rankedGenres(for: search, in: snapshot).first

        enum BestMatch {
            case song(Song, Int)
            case album(Album, Int)
            case playlist(Playlist, Int)
            case artist(BrowseArtistItem, Int)
            case genre(BrowseGenreItem, Int)

            var rank: Int {
                switch self {
                case let .song(_, r), let .album(_, r), let .playlist(_, r), let .artist(_, r), let .genre(_, r):
                    return r
                }
            }
        }

        var candidates: [BestMatch] = []
        if let m = playlistMatch { candidates.append(.playlist(m.item, m.rank)) }
        if let m = albumMatch { candidates.append(.album(m.item, m.rank)) }
        if let m = artistMatch { candidates.append(.artist(m.item, m.rank)) }
        if let m = songMatch { candidates.append(.song(m.item, m.rank)) }
        if let m = genreMatch { candidates.append(.genre(m.item, m.rank)) }

        guard let best = candidates.min(by: { $0.rank < $1.rank }) else {
            return .notFound(String(localized: "Could not find matching music in your library."))
        }

        switch best {
        case let .song(song, _):
            return finalizePlayback(eligibleSongs: [song], startIndex: 0, defaultShuffled: false, source: .album(song.album.id), summaryTitle: song.title, request: request, in: snapshot)
        case let .album(album, _):
            return finalizePlayback(eligibleSongs: album.songs, startIndex: 0, defaultShuffled: false, source: .album(album.id), summaryTitle: album.title, request: request, in: snapshot)
        case let .playlist(playlist, _):
            return finalizePlayback(eligibleSongs: playlist.songs, startIndex: 0, defaultShuffled: false, source: .playlist(playlist.id), summaryTitle: playlist.title, request: request, in: snapshot)
        case let .artist(artist, _):
            let ordered = orderArtistSongs(artist.songs, sortOrder: search.sortOrder, in: snapshot)
            return finalizePlayback(eligibleSongs: ordered, startIndex: 0, defaultShuffled: search.sortOrder == .unknown, source: .artist(artist.name), summaryTitle: artist.name, request: request, in: snapshot)
        case let .genre(genre, _):
            return finalizePlayback(eligibleSongs: snapshot.eligibleSongs(in: genre.songs), startIndex: 0, defaultShuffled: true, source: .genre(genre.name), summaryTitle: genre.name, request: request, in: snapshot)
        }
    }

    private static func finalizePlayback(
        eligibleSongs: [Song],
        startIndex: Int,
        defaultShuffled: Bool,
        source: RecentPlaybackSource?,
        summaryTitle: String,
        request: SiriPlayMediaRequest,
        in snapshot: SystemActionsLibrarySnapshot
    ) -> SiriPlaybackPlan {
        let filteredEligible = snapshot.eligibleSongs(in: eligibleSongs)
        guard !filteredEligible.isEmpty else {
            return .notFound(String(localized: "No eligible tracks are available for \"\(summaryTitle)\"."))
        }
        let playable = snapshot.playableSongs(in: filteredEligible)
        guard !playable.isEmpty else {
            return .unavailableOffline(String(localized: "\"\(summaryTitle)\" is not downloaded for offline playback."))
        }

        switch request.placement {
        case .playNext:
            return .enqueue(songs: playable, placement: .playNext, summaryTitle: summaryTitle)
        case .playLater:
            return .enqueue(songs: playable, placement: .playLater, summaryTitle: summaryTitle)
        case .playNow:
            let clampedStart = eligibleSongs.indices.contains(startIndex)
                && snapshot.isSongPlayable(eligibleSongs[startIndex])
                ? eligibleSongs.prefix(startIndex).filter(snapshot.isSongPlayable).count
                : 0
            let shuffled = request.playShuffled ?? defaultShuffled
            return .replaceAndPlay(
                songs: playable,
                startIndex: clampedStart,
                shuffled: shuffled,
                source: source,
                repeatMode: request.repeatMode,
                summaryTitle: summaryTitle
            )
        }
    }

    // MARK: - Candidate List Builders

    private static func resolveSongCandidates(
        search: SiriMediaSearchQuery,
        in snapshot: SystemActionsLibrarySnapshot,
        maxDisambiguation: Int
    ) -> SiriCandidateResolution {
        let ranked = rankedSongs(for: search, in: snapshot)
        return buildCandidateResolution(
            ranked: ranked,
            maxDisambiguation: maxDisambiguation,
            notFoundMessage: "Could not find that song in your library."
        ) { song in
            let id = SiriScopedMediaIdentifier(scopeTag: snapshot.scopeTag, kind: .song, rawValue: song.id).encoded
            return SiriMediaCandidate(identifier: id, kind: .song, title: song.title, artist: song.artist, albumID: song.album.id)
        }
    }

    private static func resolveAlbumCandidates(
        search: SiriMediaSearchQuery,
        in snapshot: SystemActionsLibrarySnapshot,
        maxDisambiguation: Int
    ) -> SiriCandidateResolution {
        let ranked = rankedAlbums(for: search, in: snapshot)
        return buildCandidateResolution(
            ranked: ranked,
            maxDisambiguation: maxDisambiguation,
            notFoundMessage: "Could not find that album in your library."
        ) { album in
            let id = SiriScopedMediaIdentifier(scopeTag: snapshot.scopeTag, kind: .album, rawValue: album.id).encoded
            return SiriMediaCandidate(identifier: id, kind: .album, title: album.title, artist: album.artist, albumID: album.id)
        }
    }

    private static func resolveArtistCandidates(
        search: SiriMediaSearchQuery,
        in snapshot: SystemActionsLibrarySnapshot,
        maxDisambiguation: Int
    ) -> SiriCandidateResolution {
        let ranked = rankedArtists(for: search, in: snapshot)
        return buildCandidateResolution(
            ranked: ranked,
            maxDisambiguation: maxDisambiguation,
            notFoundMessage: "Could not find that artist in your library."
        ) { artist in
            let id = SiriScopedMediaIdentifier(scopeTag: snapshot.scopeTag, kind: .artist, rawValue: artist.name).encoded
            return SiriMediaCandidate(identifier: id, kind: .artist, title: artist.name, artist: artist.name, albumID: artist.albums.first?.id)
        }
    }

    private static func resolvePlaylistCandidates(
        search: SiriMediaSearchQuery,
        in snapshot: SystemActionsLibrarySnapshot,
        maxDisambiguation: Int
    ) -> SiriCandidateResolution {
        let ranked = rankedPlaylists(for: search, includeEmpty: false, in: snapshot)
        return buildCandidateResolution(
            ranked: ranked,
            maxDisambiguation: maxDisambiguation,
            notFoundMessage: "Could not find that playlist in your library."
        ) { playlist in
            let id = SiriScopedMediaIdentifier(scopeTag: snapshot.scopeTag, kind: .playlist, rawValue: playlist.id).encoded
            return SiriMediaCandidate(identifier: id, kind: .playlist, title: playlist.title, albumID: playlist.songs.first?.album.id)
        }
    }

    private static func resolveGenreCandidates(
        search: SiriMediaSearchQuery,
        in snapshot: SystemActionsLibrarySnapshot,
        maxDisambiguation: Int
    ) -> SiriCandidateResolution {
        let ranked = rankedGenres(for: search, in: snapshot)
        return buildCandidateResolution(
            ranked: ranked,
            maxDisambiguation: maxDisambiguation,
            notFoundMessage: "Could not find that genre in your library."
        ) { genre in
            let id = SiriScopedMediaIdentifier(scopeTag: snapshot.scopeTag, kind: .genre, rawValue: genre.name).encoded
            return SiriMediaCandidate(identifier: id, kind: .genre, title: genre.name, albumID: genre.albums.first?.id)
        }
    }

    private static func resolveUnspecifiedCandidates(
        search: SiriMediaSearchQuery,
        in snapshot: SystemActionsLibrarySnapshot,
        maxDisambiguation: Int
    ) -> SiriCandidateResolution {
        if !search.genreNames.isEmpty && search.mediaName == nil && search.albumName == nil && search.artistName == nil {
            return resolveGenreCandidates(search: search, in: snapshot, maxDisambiguation: maxDisambiguation)
        }
        if search.albumName != nil && search.mediaName == nil {
            return resolveAlbumCandidates(search: search, in: snapshot, maxDisambiguation: maxDisambiguation)
        }
        if search.artistName != nil && search.mediaName == nil && search.albumName == nil {
            return resolveArtistCandidates(search: search, in: snapshot, maxDisambiguation: maxDisambiguation)
        }

        let matches = titleMatches(search, in: snapshot)
        var combined: [(rank: Int, candidate: SiriMediaCandidate)] = []
        for match in rankedPlaylists(for: search, includeEmpty: false, in: snapshot).prefix(maxDisambiguation) {
            let id = SiriScopedMediaIdentifier(scopeTag: snapshot.scopeTag, kind: .playlist, rawValue: match.item.id).encoded
            combined.append((match.rank, SiriMediaCandidate(identifier: id, kind: .playlist, title: match.item.title, albumID: match.item.songs.first?.album.id)))
        }
        for match in matches.albums.prefix(maxDisambiguation) {
            let id = SiriScopedMediaIdentifier(scopeTag: snapshot.scopeTag, kind: .album, rawValue: match.item.id).encoded
            combined.append((match.rank, SiriMediaCandidate(identifier: id, kind: .album, title: match.item.title, artist: match.item.artist, albumID: match.item.id)))
        }
        for match in matches.artists.prefix(maxDisambiguation) {
            let id = SiriScopedMediaIdentifier(scopeTag: snapshot.scopeTag, kind: .artist, rawValue: match.item.name).encoded
            combined.append((match.rank, SiriMediaCandidate(identifier: id, kind: .artist, title: match.item.name, artist: match.item.name, albumID: match.item.albums.first?.id)))
        }
        for match in matches.songs.prefix(maxDisambiguation) {
            let id = SiriScopedMediaIdentifier(scopeTag: snapshot.scopeTag, kind: .song, rawValue: match.item.id).encoded
            combined.append((match.rank, SiriMediaCandidate(identifier: id, kind: .song, title: match.item.title, artist: match.item.artist, albumID: match.item.album.id)))
        }
        for match in rankedGenres(for: search, in: snapshot).prefix(maxDisambiguation) {
            let id = SiriScopedMediaIdentifier(scopeTag: snapshot.scopeTag, kind: .genre, rawValue: match.item.name).encoded
            combined.append((match.rank, SiriMediaCandidate(identifier: id, kind: .genre, title: match.item.name, albumID: match.item.albums.first?.id)))
        }

        combined.sort { $0.rank < $1.rank }
        guard let first = combined.first else {
            return .notFound(String(localized: "Could not find matching music in your library."))
        }
        let bestTier = combined.filter { $0.rank == first.rank }.prefix(maxDisambiguation).map(\.candidate)
        if bestTier.count > 1 && first.rank > 0 {
            return .disambiguate(Array(bestTier))
        }
        return .resolved([first.candidate])
    }

    private static func buildCandidateResolution<T>(
        ranked: [(rank: Int, item: T)],
        maxDisambiguation: Int,
        notFoundMessage: String,
        map: (T) -> SiriMediaCandidate
    ) -> SiriCandidateResolution {
        guard let first = ranked.first else {
            return .notFound(notFoundMessage)
        }
        let sameRank = ranked.filter { $0.rank == first.rank }.prefix(maxDisambiguation).map { map($0.item) }
        if sameRank.count > 1 {
            return .disambiguate(Array(sameRank))
        }
        return .resolved([map(first.item)])
    }

    // MARK: - Affinity Helper Mapping

    private static func affinityPlan(
        for decoded: SiriScopedMediaIdentifier,
        isFavorite: Bool,
        in snapshot: SystemActionsLibrarySnapshot
    ) -> SiriAffinityPlan {
        switch decoded.kind {
        case .song:
            guard let song = findEligibleSong(id: decoded.rawValue, in: snapshot) else {
                return .notFound(String(localized: "That song is not available."))
            }
            return affinityPlan(forSong: song, isFavorite: isFavorite, in: snapshot)
        case .album:
            guard let album = snapshot.eligibleAlbums.first(where: { $0.id == decoded.rawValue }) else {
                return .notFound(String(localized: "That album is not available."))
            }
            return affinityPlan(forAlbum: album, isFavorite: isFavorite, in: snapshot)
        case .artist:
            return affinityPlan(forArtist: decoded.rawValue, isFavorite: isFavorite, in: snapshot)
        case .playlist:
            guard let playlist = snapshot.allPlaylistsForEditing.first(where: { $0.id == decoded.rawValue }) else {
                return .notFound(String(localized: "That playlist is not available."))
            }
            return affinityPlan(forPlaylist: playlist, isFavorite: isFavorite, in: snapshot)
        case .genre, .contextual:
            return .notFound(String(localized: "Genres and contextual mixes cannot be favorited."))
        }
    }

    private static func affinityPlan(
        forSong song: Song,
        isFavorite: Bool,
        in snapshot: SystemActionsLibrarySnapshot
    ) -> SiriAffinityPlan {
        guard snapshot.isSongEligible(song) else {
            return .notFound(String(localized: "That song is not available."))
        }
        if let target = LibraryFavoriteTarget.song(song) {
            guard snapshot.isSignedInOnline else { return .requiresOnlineAccount }
            return .updateFavorite(target: target, isFavorite: isFavorite, displayTitle: song.title)
        }
        return .localSongFavorite(song: song, isFavorite: isFavorite)
    }

    private static func affinityPlan(
        forAlbum album: Album,
        isFavorite: Bool,
        in snapshot: SystemActionsLibrarySnapshot
    ) -> SiriAffinityPlan {
        guard snapshot.isSignedInOnline else { return .requiresOnlineAccount }
        if let synced = snapshot.browseMetadata.syncedAlbum(for: album),
           let target = LibraryFavoriteTarget.album(synced) {
            return .updateFavorite(target: target, isFavorite: isFavorite, displayTitle: album.title)
        }
        if let target = LibraryFavoriteTarget.album(album) {
            return .updateFavorite(target: target, isFavorite: isFavorite, displayTitle: album.title)
        }
        return .notFound(String(localized: "That album cannot be favorited on Jellyfin."))
    }

    private static func affinityPlan(
        forArtist artistName: String,
        isFavorite: Bool,
        in snapshot: SystemActionsLibrarySnapshot
    ) -> SiriAffinityPlan {
        guard snapshot.isSignedInOnline else { return .requiresOnlineAccount }
        guard let synced = snapshot.browseMetadata.syncedArtist(named: artistName),
              let target = LibraryFavoriteTarget.artist(synced) else {
            return .notFound(String(localized: "Could not find a Jellyfin artist record for \"\(artistName)\"."))
        }
        return .updateFavorite(target: target, isFavorite: isFavorite, displayTitle: synced.name)
    }

    private static func affinityPlan(
        forPlaylist playlist: Playlist,
        isFavorite: Bool,
        in snapshot: SystemActionsLibrarySnapshot
    ) -> SiriAffinityPlan {
        guard snapshot.isSignedInOnline else { return .requiresOnlineAccount }
        if let synced = snapshot.browseMetadata.syncedPlaylist(for: playlist),
           let target = LibraryFavoriteTarget.playlist(synced) {
            return .updateFavorite(target: target, isFavorite: isFavorite, displayTitle: playlist.title)
        }
        if let target = LibraryFavoriteTarget.playlist(playlist) {
            return .updateFavorite(target: target, isFavorite: isFavorite, displayTitle: playlist.title)
        }
        return .notFound(String(localized: "That playlist cannot be favorited on Jellyfin."))
    }

    // MARK: - Deterministic Ranking Helpers

    private static func rankedSongs(
        for search: SiriMediaSearchQuery,
        in snapshot: SystemActionsLibrarySnapshot
    ) -> [(rank: Int, item: Song)] {
        let titleQuery = search.mediaName.map(normalize)
        let artistQuery = search.artistName.map(normalize)
        let albumQuery = search.albumName.map(normalize)
        guard titleQuery != nil || artistQuery != nil || albumQuery != nil else { return [] }

        return snapshot.eligibleSongs.compactMap { song -> (Int, Song)? in
            var score = 0
            if let titleQuery {
                guard let r = textMatchRank(normalizedQuery: titleQuery, candidate: song.title) else { return nil }
                score += r * 10
            }
            if let artistQuery {
                let r1 = textMatchRank(normalizedQuery: artistQuery, candidate: song.artist)
                let r2 = textMatchRank(normalizedQuery: artistQuery, candidate: song.album.artist)
                guard let best = minOptional(r1, r2) else { return nil }
                score += best * 3
            }
            if let albumQuery {
                guard let r = textMatchRank(normalizedQuery: albumQuery, candidate: song.album.title) else { return nil }
                score += r * 2
            }
            return (score, song)
        }
        .sorted { lhs, rhs in
            if lhs.0 != rhs.0 { return lhs.0 < rhs.0 }
            let cmp = lhs.1.title.localizedStandardCompare(rhs.1.title)
            if cmp != .orderedSame { return cmp == .orderedAscending }
            return lhs.1.id < rhs.1.id
        }
    }

    private static func rankedAlbums(
        for search: SiriMediaSearchQuery,
        in snapshot: SystemActionsLibrarySnapshot
    ) -> [(rank: Int, item: Album)] {
        let albumQuery = (search.albumName ?? search.mediaName).map(normalize)
        let artistQuery = search.artistName.map(normalize)
        guard albumQuery != nil || artistQuery != nil else { return [] }

        return snapshot.eligibleAlbums.compactMap { album -> (Int, Album)? in
            var score = 0
            if let albumQuery {
                guard let r = textMatchRank(normalizedQuery: albumQuery, candidate: album.title) else { return nil }
                score += r * 10
            }
            if let artistQuery {
                guard let r = textMatchRank(normalizedQuery: artistQuery, candidate: album.artist) else { return nil }
                score += r * 3
            }
            return (score, album)
        }
        .sorted { lhs, rhs in
            if lhs.0 != rhs.0 { return lhs.0 < rhs.0 }
            let cmp = lhs.1.title.localizedStandardCompare(rhs.1.title)
            if cmp != .orderedSame { return cmp == .orderedAscending }
            return lhs.1.id < rhs.1.id
        }
    }

    private static func rankedArtists(
        for search: SiriMediaSearchQuery,
        in snapshot: SystemActionsLibrarySnapshot
    ) -> [(rank: Int, item: BrowseArtistItem)] {
        guard let query = (search.artistName ?? search.mediaName).map(normalize) else { return [] }
        return snapshot.eligibleArtists.compactMap { artist -> (Int, BrowseArtistItem)? in
            guard !artist.songs.isEmpty,
                  let r = textMatchRank(normalizedQuery: query, candidate: artist.name) else { return nil }
            return (r * 10, artist)
        }
        .sorted { lhs, rhs in
            if lhs.0 != rhs.0 { return lhs.0 < rhs.0 }
            let cmp = lhs.1.name.localizedStandardCompare(rhs.1.name)
            if cmp != .orderedSame { return cmp == .orderedAscending }
            return lhs.1.id < rhs.1.id
        }
    }

    private static func rankedPlaylists(
        for search: SiriMediaSearchQuery,
        includeEmpty: Bool,
        in snapshot: SystemActionsLibrarySnapshot
    ) -> [(rank: Int, item: Playlist)] {
        guard let query = search.mediaName else { return [] }
        let list = includeEmpty ? snapshot.allPlaylistsForEditing : snapshot.eligiblePlaylists
        return matchPlaylists(query: query, in: list)
    }

    private static func matchPlaylists(query: String, in playlists: [Playlist]) -> [(rank: Int, item: Playlist)] {
        let query = normalize(query)
        return playlists.compactMap { playlist -> (Int, Playlist)? in
            guard let r = textMatchRank(normalizedQuery: query, candidate: playlist.title) else { return nil }
            return (r * 10, playlist)
        }
        .sorted { lhs, rhs in
            if lhs.0 != rhs.0 { return lhs.0 < rhs.0 }
            let cmp = lhs.1.title.localizedStandardCompare(rhs.1.title)
            if cmp != .orderedSame { return cmp == .orderedAscending }
            return lhs.1.id < rhs.1.id
        }
    }

    private static func rankedGenres(
        for search: SiriMediaSearchQuery,
        in snapshot: SystemActionsLibrarySnapshot
    ) -> [(rank: Int, item: BrowseGenreItem)] {
        let queries = (!search.genreNames.isEmpty ? search.genreNames : (search.mediaName.map { [$0] } ?? [])).map(normalize)
        guard !queries.isEmpty else { return [] }
        let visibleLibrary = Library(albums: snapshot.eligibleAlbums, playlists: snapshot.eligiblePlaylists)
        let genres = BrowseEngine.genres(in: visibleLibrary, metadata: snapshot.browseMetadata, sort: .name, direction: .ascending)

        return genres.compactMap { genre -> (Int, BrowseGenreItem)? in
            let bestRank = queries.compactMap { textMatchRank(normalizedQuery: $0, candidate: genre.name) }.min()
            guard let bestRank else { return nil }
            return (bestRank * 10, genre)
        }
        .sorted { lhs, rhs in
            if lhs.0 != rhs.0 { return lhs.0 < rhs.0 }
            let cmp = lhs.1.name.localizedStandardCompare(rhs.1.name)
            if cmp != .orderedSame { return cmp == .orderedAscending }
            return lhs.1.id < rhs.1.id
        }
    }

    private static func findEligibleSong(id: Song.ID, in snapshot: SystemActionsLibrarySnapshot) -> Song? {
        snapshot.eligibleSong(id: id)
    }

    private static func songs(forArtistNamed name: String, in snapshot: SystemActionsLibrarySnapshot) -> [Song] {
        let key = normalize(name)
        return snapshot.eligibleSongs.filter {
            normalize($0.artist) == key || normalize($0.album.artist) == key
        }
    }

    private static func orderArtistSongs(
        _ songs: [Song],
        sortOrder: SiriMediaSortPreference,
        in snapshot: SystemActionsLibrarySnapshot
    ) -> [Song] {
        switch sortOrder {
        case .popular, .best, .recommended:
            return BrowseEngine.sortSongs(songs, by: .playCount, direction: .descending, metadata: snapshot.browseMetadata).map(\.song)
        case .newest:
            return BrowseEngine.sortSongs(songs, by: .releaseDate, direction: .descending, metadata: snapshot.browseMetadata).map(\.song)
        case .oldest:
            return BrowseEngine.sortSongs(songs, by: .releaseDate, direction: .ascending, metadata: snapshot.browseMetadata).map(\.song)
        case .unknown:
            return songs
        }
    }

    /// Lower score is better: 0 = exact, 1 = prefix, 2 = substring, 3 = all tokens present.
    public static func textMatchRank(query: String, candidate: String) -> Int? {
        textMatchRank(normalizedQuery: normalize(query), candidate: candidate)
    }

    private static func textMatchRank(normalizedQuery q: String, candidate: String) -> Int? {
        let c = normalize(candidate)
        guard !q.isEmpty, !c.isEmpty else { return nil }
        if c == q { return 0 }
        if c.hasPrefix(q) { return 1 }
        if c.contains(q) { return 2 }
        let tokens = q.split(whereSeparator: \.isWhitespace).map(String.init)
        guard tokens.count > 1, tokens.allSatisfy({ c.contains($0) }) else { return nil }
        return 3
    }

    public static func normalize(_ text: String) -> String {
        text.trimmingCharacters(in: .whitespacesAndNewlines)
            .folding(options: [.caseInsensitive, .diacriticInsensitive, .widthInsensitive], locale: Locale(identifier: "en_US_POSIX"))
    }

    private static func minOptional(_ lhs: Int?, _ rhs: Int?) -> Int? {
        switch (lhs, rhs) {
        case let (l?, r?): return min(l, r)
        case let (l?, nil): return l
        case let (nil, r?): return r
        case (nil, nil): return nil
        }
    }
}
