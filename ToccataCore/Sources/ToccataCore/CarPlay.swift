import Foundation

/// Live backing state shared between the phone interface and CarPlay.
///
/// Conformers own the single ``PlaybackQueue`` for the running app so CarPlay
/// browsing and commands read and mutate the phone's queue directly without
/// keeping a separate playback copy.
@MainActor
public protocol CarPlayPlaybackBackend: AnyObject {
    var library: Library { get }
    var recentlyPlayed: [Album] { get }
    var recentSources: [RecentPlaybackSource] { get }
    var favoriteSongs: [Song] { get }
    var downloadedAlbums: [Album] { get }
    var shuffleLibrarySongs: [Song] { get }
    var browseMetadata: BrowseMetadataSnapshot { get }
    /// Use nil for a backend that cannot report catalogue changes.
    var carPlayLibraryRevision: UUID? { get }
    /// An empty set means offline with no files. Nil permits streaming.
    var carPlayOfflineSongIDs: Set<Song.ID>? { get }
    var queue: PlaybackQueue { get set }
    func execute(_ request: BrowsePlayRequest?)
    func isCarPlayFavorite(_ song: Song) -> Bool
    func carPlayFavoriteAction(for song: Song) -> (@MainActor () -> Void)?
}

public extension CarPlayPlaybackBackend {
    var recentSources: [RecentPlaybackSource] { [] }
    var shuffleLibrarySongs: [Song] { library.songs }
    var browseMetadata: BrowseMetadataSnapshot { .empty }
    var carPlayLibraryRevision: UUID? { nil }
    var carPlayOfflineSongIDs: Set<Song.ID>? { nil }
    func execute(_ request: BrowsePlayRequest?) {
        request?.apply(to: &queue)
    }
    func isCarPlayFavorite(_ song: Song) -> Bool { favoriteSongs.contains { $0.id == song.id } }
    func carPlayFavoriteAction(for song: Song) -> (@MainActor () -> Void)? { nil }
}

/// Template limits reported by CarPlay (`CPTabBarTemplate` and `CPListTemplate`).
public struct CarPlayLimits: Equatable, Hashable, Sendable {
    public let maximumTabCount: Int
    public let maximumItemCount: Int
    public let maximumSectionCount: Int

    public init(maximumTabCount: Int, maximumItemCount: Int, maximumSectionCount: Int) {
        self.maximumTabCount = max(0, maximumTabCount)
        self.maximumItemCount = max(0, maximumItemCount)
        self.maximumSectionCount = max(0, maximumSectionCount)
    }

    /// Fixture limits used when no CarPlay scene is attached.
    public static let standard = CarPlayLimits(
        maximumTabCount: 4,
        maximumItemCount: 100,
        maximumSectionCount: 12
    )

    /// Simulates a display restricted to twelve items across all sections.
    public static let compact = CarPlayLimits(
        maximumTabCount: 4,
        maximumItemCount: 12,
        maximumSectionCount: 12
    )
}

public enum CarPlayTab: String, CaseIterable, Identifiable, Hashable, Sendable {
    case home = "Home"
    case albums = "Albums"
    case artists = "Artists"
    case playlists = "Playlists"
    case genres = "Genres"

    public var id: Self { self }
    public var title: String {
        switch self {
        case .home: String(localized: "Home")
        case .albums: String(localized: "Albums")
        case .artists: String(localized: "Artists")
        case .playlists: String(localized: "Playlists")
        case .genres: String(localized: "Genres")
        }
    }

    public var symbolName: String {
        switch self {
        case .home: "house"
        case .albums: "square.stack"
        case .artists: "music.mic"
        case .playlists: "music.note.list"
        case .genres: "guitars"
        }
    }
}

public enum CarPlaySongSource: Hashable, Sendable {
    case library
    case album(Album.ID)
    case downloadedAlbum(Album.ID)
    case playlist(Playlist.ID)
    case genre(String)
    case favorites
}

public enum CarPlayRoute: Hashable, Sendable {
    case tab(CarPlayTab)
    case downloadedAlbum(Album.ID, fallbackTitle: String = String(localized: "Album"))
    case album(Album.ID, fallbackTitle: String = String(localized: "Album"))
    case artist(String)
    case playlist(Playlist.ID, fallbackTitle: String = String(localized: "Playlist"))
    case genre(String)
    case favorites
    case downloads
    indirect case range(parent: CarPlayRoute, indices: Range<Int>)

    public var list: CarPlayRoute {
        if case .range(let parent, _) = self { return parent.list }
        return self
    }
}

public enum CarPlayIcon: Hashable, Sendable {
    case symbol(String)
    case albumArtwork(Album.ID)
}

public enum CarPlayAction: Hashable, Sendable {
    case open(CarPlayRoute)
    case play(CarPlaySongSource, shuffle: Bool = false)
    case selectSong(source: CarPlaySongSource, index: Int, songID: Song.ID, occurrence: CarPlaySongOccurrence? = nil)
}

public struct CarPlaySongOccurrence: Hashable, Sendable {
    // The browse playlist exposes song IDs rather than server entry IDs.
    fileprivate let ordinal: Int
    fileprivate let count: Int
}

public struct CarPlayRow: Hashable, Sendable {
    public let title: String
    public let detail: String?
    public let icon: CarPlayIcon
    public let showsDisclosure: Bool
    public let isPlaying: Bool
    public let action: CarPlayAction

    public init(
        title: String,
        detail: String? = nil,
        icon: CarPlayIcon,
        showsDisclosure: Bool = false,
        isPlaying: Bool = false,
        action: CarPlayAction
    ) {
        self.title = title
        self.detail = detail
        self.icon = icon
        self.showsDisclosure = showsDisclosure
        self.isPlaying = isPlaying
        self.action = action
    }
}

public struct CarPlaySection: Hashable, Sendable {
    public let header: String?
    public let rows: [CarPlayRow]

    public init(header: String? = nil, rows: [CarPlayRow]) {
        self.header = header
        self.rows = rows
    }
}

public struct CarPlayListPage: Hashable, Sendable {
    public let route: CarPlayRoute
    public let title: String
    public let emptyTitle: String
    public let sections: [CarPlaySection]
    /// On displays with just one or two list slots, paging controls use the navigation bar.
    public let barActions: [CarPlayRow]

    public var totalRowCount: Int {
        sections.reduce(0) { $0 + $1.rows.count }
    }

    public init(route: CarPlayRoute, title: String, emptyTitle: String, sections: [CarPlaySection],
                barActions: [CarPlayRow] = []) {
        self.route = route
        self.title = title
        self.emptyTitle = emptyTitle
        self.sections = sections
        self.barActions = barActions
    }
}

/// Snapshot of the shared playback queue captured before and after a CarPlay command.
public struct CarPlayQueueSnapshot: Equatable, Sendable {
    public let entryIDs: [PlaybackQueue.Entry.ID]
    public let songIDs: [Song.ID]
    public let index: Int
    public let currentSongID: Song.ID?
    public let currentSongTitle: String?
    public let currentAlbumID: Album.ID?
    public let position: Double
    public let isPlaying: Bool
    public let isShuffled: Bool
    public let recentlyPlayedAlbumIDs: [Album.ID]

    public init(queue: PlaybackQueue, recentlyPlayed: [Album]) {
        entryIDs = queue.entries.map(\.id)
        songIDs = queue.entries.map(\.song.id)
        index = queue.index
        currentSongID = queue.current?.id
        currentSongTitle = queue.current?.title
        currentAlbumID = queue.current?.album.id
        position = queue.position
        isPlaying = queue.isPlaying
        isShuffled = queue.isShuffled
        recentlyPlayedAlbumIDs = recentlyPlayed.map(\.id)
    }
}

public struct CarPlayPlaybackTransition: Equatable, Sendable {
    public let action: CarPlayAction
    public let before: CarPlayQueueSnapshot
    public let after: CarPlayQueueSnapshot

    public init(action: CarPlayAction, before: CarPlayQueueSnapshot, after: CarPlayQueueSnapshot) {
        self.action = action
        self.before = before
        self.after = after
    }
}

public enum CarPlayStaleReason: Equatable, Sendable {
    case missingSource(CarPlaySongSource)
    case emptySource(CarPlaySongSource)
    case missingSong(source: CarPlaySongSource, songID: Song.ID)
    case changedOccurrences(source: CarPlaySongSource, songID: Song.ID)
}

public enum CarPlayCommandResult: Equatable, Sendable {
    case opened(CarPlayListPage)
    case playbackStarted(CarPlayPlaybackTransition)
    case ignoredStale(CarPlayStaleReason)
}

/// Builds CarPlay browsing pages and executes playback commands directly against
/// the phone's shared ``CarPlayPlaybackBackend``.
@MainActor
public final class CarPlayController {
    private let backend: any CarPlayPlaybackBackend
    private let limitsProvider: @MainActor () -> CarPlayLimits

    public init(
        backend: any CarPlayPlaybackBackend,
        limits: CarPlayLimits = .standard
    ) {
        self.backend = backend
        self.limitsProvider = { limits }
    }

    public init(
        backend: any CarPlayPlaybackBackend,
        limitsProvider: @escaping @MainActor () -> CarPlayLimits
    ) {
        self.backend = backend
        self.limitsProvider = limitsProvider
    }

    public var limits: CarPlayLimits {
        limitsProvider()
    }

    public func rootTabs() -> [CarPlayTab] {
        Array(CarPlayTab.allCases.prefix(limits.maximumTabCount))
    }

    public func queueSnapshot() -> CarPlayQueueSnapshot {
        CarPlayQueueSnapshot(queue: backend.queue, recentlyPlayed: backend.recentlyPlayed)
    }

    private var cachedCatalog: CarPlayCatalog?

    public func albumForArtwork(_ id: Album.ID) -> Album? {
        catalog.albumsByID[id]
    }

    private var catalog: CarPlayCatalog {
        let offline = backend.carPlayOfflineSongIDs
        let revision = backend.carPlayLibraryRevision
        if let revision, let cachedCatalog, cachedCatalog.revision == revision,
           cachedCatalog.offlineSongIDs == offline {
            return cachedCatalog
        }
        let updated = CarPlayCatalog(library: backend.library, metadata: backend.browseMetadata,
                                     revision: revision, offlineSongIDs: offline)
        cachedCatalog = updated
        return updated
    }

    public func page(for route: CarPlayRoute) -> CarPlayListPage {
        let limits = limits
        let catalog = catalog
        let library = catalog.library

        func list(_ title: String, _ empty: String, count: Int, row: (Int) -> CarPlayRow) -> CarPlayListPage {
            .build(route: route, title: title, emptyTitle: empty, count: count, limits: limits, row: row)
        }

        func songs(_ source: CarPlaySongSource, title: String, empty: String = String(localized: "No songs")) -> CarPlayListPage {
            let songs = resolveSongs(for: source, in: catalog) ?? []
            let occurrences = catalog.occurrences(for: source)
            let queue = backend.queue
            let playingIndex: Int?
            if !queue.isPlaying {
                playingIndex = nil
            } else if case .playlist(let id) = source, let context = queue.sourceContext,
                      let playlist = backend.library.playlists.first(where: { $0.id == id }),
                      let entry = queue.currentEntry, let position = context.playlistIndex(for: entry, in: playlist) {
                // Queue edits and sorting can make the queue order differ from
                // the playlist. Match its original occurrence in the visible rows.
                if let positions = catalog.offlinePlaylistPositions[id] {
                    playingIndex = positions.firstIndex(of: position)
                } else {
                    playingIndex = position
                }
            } else if let entry = queue.currentEntry,
                      let indices = occurrences?.indicesBySong[entry.song.id], indices.count > 1 {
                let order = queue.shuffleOriginalOrder ?? queue.entries.map(\.id)
                let songIDsByEntry = Dictionary(uniqueKeysWithValues: queue.entries.map { ($0.id, $0.song.id) })
                let matchesSource = order.count == songs.count && zip(order, songs).allSatisfy {
                    songIDsByEntry[$0] == $1.id
                }
                playingIndex = matchesSource ? order.firstIndex(of: entry.id) : nil
            } else if songs.indices.contains(queue.index), songs[queue.index].id == queue.current?.id {
                playingIndex = queue.index
            } else {
                playingIndex = songs.firstIndex { $0.id == queue.current?.id }
            }
            return list(title, empty, count: songs.isEmpty ? 0 : songs.count + 2) { offset in
                switch offset {
                case 0: return CarPlayRow(title: String(localized: "Play"), icon: .symbol("play.fill"), action: .play(source))
                case 1: return CarPlayRow(title: String(localized: "Shuffle"), icon: .symbol("shuffle"), action: .play(source, shuffle: true))
                default:
                    let index = offset - 2
                    let song = songs[index]
                    let occurrence = occurrences.map {
                        CarPlaySongOccurrence(ordinal: $0.ordinalByIndex[index], count: $0.indicesBySong[song.id]?.count ?? 1)
                    }
                    return CarPlayRow(title: song.title, detail: song.artist, icon: .albumArtwork(song.album.id),
                                      isPlaying: playingIndex == index,
                                      action: .selectSong(source: source, index: index, songID: song.id, occurrence: occurrence))
                }
            }
        }

        switch route.list {
        case .tab(.home):
            var actions = [
                CarPlayRow(title: String(localized: "Shuffle All"), icon: .symbol("shuffle"), action: .play(.library, shuffle: true)),
                CarPlayRow(title: String(localized: "Favorites"), icon: .symbol("heart"), showsDisclosure: true, action: .open(.favorites)),
                CarPlayRow(title: String(localized: "Downloads"), icon: .symbol("arrow.down.circle"), showsDisclosure: true, action: .open(.downloads))
            ]
            // A restricted tab bar must not hide an entire part of the library.
            for tab in CarPlayTab.allCases.dropFirst(limits.maximumTabCount) where tab != .home {
                if tab == .genres && !catalog.hasGenreMetadata { continue }
                actions.append(CarPlayRow(title: tab.title, icon: .symbol(tab.symbolName), showsDisclosure: true,
                                          action: .open(.tab(tab))))
            }
            let recent = recentRows(in: catalog)
            return .build(route: route, title: String(localized: "Home"), emptyTitle: String(localized: "No home items"), count: actions.count + recent.count,
                          limits: limits, secondSection: (actions.count, String(localized: "Recently played"))) { index in
                if index < actions.count { return actions[index] }
                return recent[index - actions.count]
            }
        case .tab(.albums):
            return list(String(localized: "Albums"), String(localized: "No albums"), count: library.albums.count) { Self.albumRow(library.albums[$0]) }
        case .tab(.artists):
            let artists = catalog.artists
            return list(String(localized: "Artists"), String(localized: "No artists"), count: artists.count) { Self.artistRow(artists[$0]) }
        case .tab(.playlists):
            return list(String(localized: "Playlists"), String(localized: "No playlists"), count: library.playlists.count) { Self.playlistRow(library.playlists[$0]) }
        case .tab(.genres):
            let genres = catalog.genres
            return list(String(localized: "Genres"), String(localized: "No genres"), count: genres.count) { Self.genreRow(genres[$0]) }
        case let .artist(name):
            let albums = catalog.artist(named: name)?.albums ?? []
            return list(name, String(localized: "No albums"), count: albums.count) { Self.albumRow(albums[$0]) }
        case .downloads:
            let albums = downloads(in: catalog)
            return list(String(localized: "Downloads"), String(localized: "No downloads"), count: albums.count) { Self.albumRow(albums[$0], downloadsOnly: true) }
        case .favorites:
            return songs(.favorites, title: String(localized: "Favorites"), empty: String(localized: "No favorites"))
        case let .downloadedAlbum(id, fallback):
            return songs(.downloadedAlbum(id), title: catalog.albumsByID[id]?.title ?? fallback, empty: String(localized: "No downloads"))
        case let .album(id, fallback):
            return songs(.album(id), title: catalog.albumsByID[id]?.title ?? fallback)
        case let .playlist(id, fallback):
            return songs(.playlist(id), title: catalog.playlistsByID[id]?.title ?? fallback)
        case let .genre(name):
            return songs(.genre(name), title: name)
        case .range:
            preconditionFailure("A range resolves to its underlying list")
        }
    }

    @discardableResult
    public func perform(_ action: CarPlayAction) -> CarPlayCommandResult {
        let source: CarPlaySongSource
        let shuffle: Bool
        let selection: (index: Int, id: Song.ID, occurrence: CarPlaySongOccurrence?)?
        switch action {
        case .open(let route):
            return .opened(page(for: route))
        case .play(let value, let shuffled):
            source = value
            shuffle = shuffled
            selection = nil
        case .selectSong(let value, let index, let id, let occurrence):
            source = value
            shuffle = false
            selection = (index, id, occurrence)
        }
        let catalog = catalog
        guard let songs = resolveSongs(for: source, in: catalog) else {
            return .ignoredStale(.missingSource(source))
        }
        guard !songs.isEmpty else { return .ignoredStale(.emptySource(source)) }
        let start: Int
        if let selection {
            if let occurrence = selection.occurrence {
                guard let indices = catalog.occurrences(for: source)?.indicesBySong[selection.id] else {
                    return .ignoredStale(.missingSong(source: source, songID: selection.id))
                }
                guard indices.count == occurrence.count else {
                    return .ignoredStale(.changedOccurrences(source: source, songID: selection.id))
                }
                start = indices[occurrence.ordinal]
            } else if songs.indices.contains(selection.index), songs[selection.index].id == selection.id {
                start = selection.index
            } else if let shifted = songs.firstIndex(where: { $0.id == selection.id }) {
                start = shifted
            } else {
                return .ignoredStale(.missingSong(source: source, songID: selection.id))
            }
        } else {
            start = 0
        }
        let before = queueSnapshot()
        let positions: [Int]?
        if case .playlist(let id) = source { positions = catalog.offlinePlaylistPositions[id] }
        else { positions = nil }
        backend.execute(BrowsePlayRequest(songs: songs, startIndex: start, shuffled: shuffle,
                                          source: source.recentSource, playlistIndices: positions))
        return .playbackStarted(CarPlayPlaybackTransition(action: action, before: before, after: queueSnapshot()))
    }

    private func downloads(in catalog: CarPlayCatalog) -> [Album] {
        catalog.offlineSongIDs == nil ? backend.downloadedAlbums : catalog.library.albums
    }

    private func recentRows(in catalog: CarPlayCatalog) -> [CarPlayRow] {
        let sources = backend.recentSources + catalog.serverHistory + backend.recentlyPlayed.map { .album($0.id) }
        var seen = Set<CarPlayAction>()
        return sources.compactMap { source -> CarPlayRow? in
            let row: CarPlayRow
            switch source {
            case .favorites:
                guard resolveSongs(for: .favorites, in: catalog)?.isEmpty == false else { return nil }
                row = CarPlayRow(title: String(localized: "Favorites"), icon: .symbol("heart"), showsDisclosure: true, action: .open(.favorites))
            case .downloads:
                guard !downloads(in: catalog).isEmpty else { return nil }
                row = CarPlayRow(title: String(localized: "Downloads"), icon: .symbol("arrow.down.circle"), showsDisclosure: true, action: .open(.downloads))
            case .album(let id):
                guard let album = catalog.albumsByID[id] else { return nil }
                row = Self.albumRow(album)
            case .playlist(let id):
                guard let playlist = catalog.playlistsByID[id], !playlist.songs.isEmpty else { return nil }
                row = Self.playlistRow(playlist)
            case .artist(let name):
                guard let artist = catalog.artist(named: name) else { return nil }
                row = Self.artistRow(artist)
            case .genre(let name):
                guard let genre = catalog.genre(named: name) else { return nil }
                row = Self.genreRow(genre)
            }
            return seen.insert(row.action).inserted ? row : nil
        }
    }

    private static func artistRow(_ artist: BrowseArtistItem) -> CarPlayRow {
        CarPlayRow(title: artist.name, icon: artist.albums.first.map { .albumArtwork($0.id) } ?? .symbol("music.mic"),
                   showsDisclosure: true, action: .open(.artist(artist.name)))
    }

    private static func playlistRow(_ playlist: Playlist) -> CarPlayRow {
        CarPlayRow(title: playlist.title, icon: playlist.songs.first.map { .albumArtwork($0.album.id) } ?? .symbol("music.note.list"),
                   showsDisclosure: true, action: .open(.playlist(playlist.id, fallbackTitle: playlist.title)))
    }

    private static func genreRow(_ genre: BrowseGenreItem) -> CarPlayRow {
        CarPlayRow(title: genre.name, icon: genre.artworkAlbum.map { .albumArtwork($0.id) } ?? .symbol("guitars"),
                   showsDisclosure: true, action: .open(.genre(genre.name)))
    }

    private static func albumRow(_ album: Album, downloadsOnly: Bool = false) -> CarPlayRow {
        CarPlayRow(title: album.title, detail: album.artist, icon: .albumArtwork(album.id), showsDisclosure: true,
                   action: .open(downloadsOnly ? .downloadedAlbum(album.id, fallbackTitle: album.title)
                                               : .album(album.id, fallbackTitle: album.title)))
    }

    private func resolveSongs(for source: CarPlaySongSource, in catalog: CarPlayCatalog) -> [Song]? {
        switch source {
        case .library:
            return catalog.offlineSongIDs == nil ? backend.shuffleLibrarySongs : catalog.library.songs
        case .downloadedAlbum(let albumID):
            if catalog.offlineSongIDs != nil {
                return catalog.albumsByID[albumID].map(Self.orderedSongs(for:))
            }
            return backend.downloadedAlbums.first { $0.id == albumID }.map(Self.orderedSongs(for:))
        case .album(let albumID):
            return catalog.albumsByID[albumID].map(Self.orderedSongs(for:))
        case .playlist(let playlistID):
            return catalog.playlistsByID[playlistID]?.songs
        case .favorites:
            guard let offline = catalog.offlineSongIDs else { return backend.favoriteSongs }
            return backend.favoriteSongs.filter { offline.contains($0.id) }
        case .genre(let name):
            return catalog.genre(named: name)?.songs
        }
    }

    private static func orderedSongs(for album: Album) -> [Song] {
        album.songs.sorted { $0.track.number < $1.track.number }
    }

    public var nowPlaying: CarPlayNowPlaying? {
        let queue = backend.queue
        guard let entry = queue.currentEntry else { return nil }
        return CarPlayNowPlaying(entryID: entry.id,
                                 isFavorite: backend.isCarPlayFavorite(entry.song),
                                 canFavorite: backend.carPlayFavoriteAction(for: entry.song) != nil,
                                 repeatMode: queue.repeatMode, isShuffled: queue.isShuffled)
    }

    /// Reject events from a button belonging to a previous play of the same track.
    @discardableResult
    public func perform(_ control: CarPlayNowPlaying.Control, for entryID: PlaybackQueue.Entry.ID) -> Bool {
        guard let entry = backend.queue.currentEntry, entry.id == entryID else { return false }
        switch control {
        case .favorite:
            guard let action = backend.carPlayFavoriteAction(for: entry.song) else { return false }
            action()
        case .shuffle:
            backend.queue.toggleShuffle()
        case .repeatMode:
            backend.queue.cycleRepeat()
        }
        return true
    }
}

public struct CarPlayNowPlaying: Equatable, Sendable {
    public enum Control: Sendable { case favorite, repeatMode, shuffle }
    public let entryID: PlaybackQueue.Entry.ID
    public let isFavorite: Bool
    public let canFavorite: Bool
    public let repeatMode: PlaybackQueue.RepeatMode
    public let isShuffled: Bool
}

private extension CarPlaySongSource {
    var recentSource: RecentPlaybackSource? {
        switch self {
        case .album(let id), .downloadedAlbum(let id): .album(id)
        case .playlist(let id): .playlist(id)
        case .genre(let name): .genre(name)
        case .favorites: .favorites
        case .library: nil
        }
    }
}

/// Index the phone's already filtered library, never the unfiltered sync data.
/// A new sync, visibility change or offline file change invalidates this index.
@MainActor
private final class CarPlayCatalog {
    struct PlaylistOccurrences {
        var indicesBySong: [Song.ID: [Int]] = [:]
        var ordinalByIndex: [Int] = []
    }

    let revision: UUID?
    let offlineSongIDs: Set<Song.ID>?
    let library: Library
    let metadata: BrowseMetadataSnapshot
    let albumsByID: [Album.ID: Album]
    let playlistsByID: [Playlist.ID: Playlist]
    let offlinePlaylistPositions: [Playlist.ID: [Int]]
    private var playlistOccurrences: [Playlist.ID: PlaylistOccurrences] = [:]
    lazy var artists = BrowseEngine.artists(in: library, metadata: metadata, topTrackLimit: 0).filter { !$0.albums.isEmpty }
    lazy var genres = BrowseEngine.genres(in: library, metadata: metadata)
    // A saved source can predate a display-name edit. Match the same keys as
    // BrowseEngine, and avoid rescanning long lists for each range or Home row.
    private lazy var artistsByName = Dictionary(
        artists.map { (BrowseMetadataSnapshot.normalizedKey($0.name), $0) },
        uniquingKeysWith: { first, _ in first }
    )
    private lazy var genresByName = Dictionary(uniqueKeysWithValues: genres.map { ($0.id, $0) })

    func artist(named name: String) -> BrowseArtistItem? {
        artistsByName[BrowseMetadataSnapshot.normalizedKey(name)]
    }

    func genre(named name: String) -> BrowseGenreItem? {
        genresByName[BrowseMetadataSnapshot.normalizedKey(name)]
    }

    lazy var serverHistory: [RecentPlaybackSource] = {
        var latest: [Album.ID: Double] = [:]
        for song in library.songs {
            guard let date = BrowseDateParser.parseTimestamp(metadata.syncedTrack(for: song)?.lastPlayedDate) else { continue }
            latest[song.album.id] = max(date, latest[song.album.id] ?? date)
        }
        return latest.sorted {
            $0.value == $1.value ? $0.key < $1.key : $0.value > $1.value
        }.prefix(20).map { .album($0.key) }
    }()
    var hasGenreMetadata: Bool {
        !metadata.syncedTracksByItemID.isEmpty || !metadata.syncedAlbumsByID.isEmpty || !metadata.syncedArtistsByKey.isEmpty
    }

    func occurrences(for source: CarPlaySongSource) -> PlaylistOccurrences? {
        guard case let .playlist(id) = source, let playlist = playlistsByID[id] else { return nil }
        if let indices = playlistOccurrences[id] { return indices }
        var occurrences = PlaylistOccurrences()
        occurrences.ordinalByIndex.reserveCapacity(playlist.songs.count)
        for (index, song) in playlist.songs.enumerated() {
            occurrences.ordinalByIndex.append(occurrences.indicesBySong[song.id]?.count ?? 0)
            occurrences.indicesBySong[song.id, default: []].append(index)
        }
        playlistOccurrences[id] = occurrences
        return occurrences
    }

    init(library: Library, metadata: BrowseMetadataSnapshot, revision: UUID?, offlineSongIDs: Set<Song.ID>?) {
        self.revision = revision
        self.offlineSongIDs = offlineSongIDs
        self.metadata = metadata
        let offline = offlineSongIDs.map {
            OfflineLibraryEngine.snapshot(from: library, downloadedSongIDs: $0, metadata: metadata)
        }
        self.library = offline?.library ?? library
        offlinePlaylistPositions = offline?.playlistOccurrenceIndicesByID ?? [:]
        albumsByID = Dictionary(self.library.albums.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        playlistsByID = Dictionary(self.library.playlists.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
    }
}
