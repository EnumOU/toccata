import Foundation

public enum BrowseSearchScope: String, CaseIterable, Identifiable, Hashable, Sendable {
    case all = "All"
    case songs = "Songs"
    case albums = "Albums"
    case artists = "Artists"
    case genres = "Genres"
    case playlists = "Playlists"
    case collections = "Collections"

    public var id: Self { self }
}

/// Complete offline search result set across all browsable library surfaces.
public struct BrowseSearchResult: Equatable, Sendable {
    public let query: String
    public let artists: [BrowseArtistItem]
    public let albums: [Album]
    public let collections: [BrowseCollectionItem]
    public let genres: [BrowseGenreItem]
    public let playlists: [BrowsePlaylistItem]
    public let songs: [BrowseSongItem]

    public static func empty(query: String = "") -> BrowseSearchResult {
        BrowseSearchResult(
            query: query,
            artists: [],
            albums: [],
            collections: [],
            genres: [],
            playlists: [],
            songs: []
        )
    }

    public init(
        query: String,
        artists: [BrowseArtistItem],
        albums: [Album],
        collections: [BrowseCollectionItem],
        genres: [BrowseGenreItem],
        playlists: [BrowsePlaylistItem],
        songs: [BrowseSongItem]
    ) {
        self.query = query
        self.artists = artists
        self.albums = albums
        self.collections = collections
        self.genres = genres
        self.playlists = playlists
        self.songs = songs
    }

    public var isEmpty: Bool {
        artists.isEmpty && albums.isEmpty && collections.isEmpty
            && genres.isEmpty && playlists.isEmpty && songs.isEmpty
    }

    public var totalCount: Int {
        artists.count + albums.count + collections.count
            + genres.count + playlists.count + songs.count
    }

    public func count(for scope: BrowseSearchScope) -> Int {
        switch scope {
        case .all: return totalCount
        case .songs: return songs.count
        case .albums: return albums.count
        case .artists: return artists.count
        case .genres: return genres.count
        case .playlists: return playlists.count
        case .collections: return collections.count
        }
    }
}

/// Pure, zero-network local search engine supporting case- and diacritic-insensitive
/// multi-token queries with deterministic relevance ranking.
public enum BrowseSearchEngine: Sendable {
    private static let posixLocale = Locale(identifier: "en_US_POSIX")

    /// Immutable snapshot shared by successive queries against the same visible catalog and favorites.
    public struct Index: Sendable {
        fileprivate let library: Library
        fileprivate let metadata: BrowseMetadataSnapshot
        fileprivate let artists: [BrowseArtistItem]
        fileprivate let collections: [BrowseCollectionItem]
        fileprivate let genres: [BrowseGenreItem]
        fileprivate let playlists: [BrowsePlaylistItem]

        @concurrent public static func prepare(
            library: Library, metadata: BrowseMetadataSnapshot, collections: [LibraryAlbumCollection]
        ) async throws -> Self {
            try Self(library: library, metadata: metadata, collections: collections)
        }

        fileprivate init(library: Library, metadata: BrowseMetadataSnapshot, collections: [LibraryAlbumCollection]) throws {
            self.library = library
            self.metadata = metadata
            try Task.checkCancellation()
            self.artists = BrowseEngine.artists(in: library, metadata: metadata, sort: .name, direction: .ascending)
            try Task.checkCancellation()
            self.collections = BrowseEngine.collections(collections, metadata: metadata, sort: .name, direction: .ascending)
            try Task.checkCancellation()
            self.genres = BrowseEngine.genres(in: library, metadata: metadata, sort: .name, direction: .ascending)
            try Task.checkCancellation()
            self.playlists = BrowseEngine.playlists(in: library, metadata: metadata, sort: .name, direction: .ascending)
            try Task.checkCancellation()
        }
    }

    /// Indexed track IDs are ordered by the local full-text index. Supplemental hits are
    /// resolved against the visible library and follow the results matched by browse metadata.
    public static func search(
        _ query: String,
        library: Library,
        metadata: BrowseMetadataSnapshot = .empty,
        collections: [LibraryAlbumCollection] = [],
        songLimit: Int? = nil,
        indexedTrackIDs: [String] = []
    ) -> BrowseSearchResult {
        guard !query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return .empty() }
        return (try? search(
            query, index: Index(library: library, metadata: metadata, collections: collections),
            songLimit: songLimit, indexedTrackIDs: indexedTrackIDs
        )) ?? .empty()
    }

    @concurrent public static func search(
        _ query: String, in index: Index, indexedTrackIDs: [String] = []
    ) async throws -> BrowseSearchResult {
        try search(query, index: index, indexedTrackIDs: indexedTrackIDs)
    }

    private static func search(
        _ query: String, index: Index, songLimit: Int? = nil, indexedTrackIDs: [String]
    ) throws -> BrowseSearchResult {
        try Task.checkCancellation()
        let library = index.library
        let metadata = index.metadata
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return .empty(query: "") }

        let foldedQuery = normalize(trimmed)
        let tokens = tokenize(foldedQuery)
        guard !tokens.isEmpty else { return .empty(query: "") }

        // Artists
        let matchedArtists = try index.artists.compactMap { artist -> (rank: Int, item: BrowseArtistItem)? in
            try Task.checkCancellation()
            guard let rank = matchRank(
                fullQuery: foldedQuery,
                tokens: tokens,
                primary: [artist.name, artist.sortName],
                secondary: artist.genres
            ) else { return nil }
            return (rank, artist)
        }
        .sorted { lhs, rhs in
            try Task.checkCancellation()
            if lhs.rank != rhs.rank { return lhs.rank < rhs.rank }
            let nameCmp = lhs.item.sortName.localizedStandardCompare(rhs.item.sortName)
            if nameCmp != .orderedSame { return nameCmp == .orderedAscending }
            return lhs.item.id < rhs.item.id
        }
        .map(\.item)

        // Albums
        let matchedAlbums = try library.albums.compactMap { album -> (rank: Int, sortName: String, album: Album)? in
            try Task.checkCancellation()
            let synced = metadata.syncedAlbum(for: album)
            let sortName = searchSortName(synced?.sortName, fallback: album.title)
            var secondary = [album.artist, album.year]
            if let year = synced?.productionYear { secondary.append(String(year)) }
            if let genres = synced?.genres { secondary.append(contentsOf: genres) }
            guard let rank = matchRank(
                fullQuery: foldedQuery,
                tokens: tokens,
                primary: [album.title, sortName],
                secondary: secondary
            ) else { return nil }
            return (rank, sortName, album)
        }
        .sorted { lhs, rhs in
            try Task.checkCancellation()
            if lhs.rank != rhs.rank { return lhs.rank < rhs.rank }
            let titleCmp = lhs.sortName.localizedStandardCompare(rhs.sortName)
            if titleCmp != .orderedSame { return titleCmp == .orderedAscending }
            let artistCmp = lhs.album.artist.localizedStandardCompare(rhs.album.artist)
            if artistCmp != .orderedSame { return artistCmp == .orderedAscending }
            return lhs.album.id < rhs.album.id
        }
        .map(\.album)

        // Album Collections
        let matchedCollections = try index.collections.compactMap { item -> (rank: Int, item: BrowseCollectionItem)? in
            try Task.checkCancellation()
            let secondary = item.collection.albums.flatMap { [$0.title, $0.artist] }
            guard let rank = matchRank(
                fullQuery: foldedQuery,
                tokens: tokens,
                primary: [item.collection.title],
                secondary: secondary
            ) else { return nil }
            return (rank, item)
        }
        .sorted { lhs, rhs in
            try Task.checkCancellation()
            if lhs.rank != rhs.rank { return lhs.rank < rhs.rank }
            let titleCmp = lhs.item.collection.title.localizedStandardCompare(rhs.item.collection.title)
            if titleCmp != .orderedSame { return titleCmp == .orderedAscending }
            return lhs.item.id < rhs.item.id
        }
        .map(\.item)

        // Genres
        let matchedGenres = try index.genres.compactMap { genre -> (rank: Int, item: BrowseGenreItem)? in
            try Task.checkCancellation()
            guard let rank = matchRank(
                fullQuery: foldedQuery,
                tokens: tokens,
                primary: [genre.name],
                secondary: []
            ) else { return nil }
            return (rank, genre)
        }
        .sorted { lhs, rhs in
            try Task.checkCancellation()
            if lhs.rank != rhs.rank { return lhs.rank < rhs.rank }
            let nameCmp = lhs.item.name.localizedStandardCompare(rhs.item.name)
            if nameCmp != .orderedSame { return nameCmp == .orderedAscending }
            return lhs.item.id < rhs.item.id
        }
        .map(\.item)

        // Playlists
        let matchedPlaylists = try index.playlists.compactMap { item -> (rank: Int, item: BrowsePlaylistItem)? in
            try Task.checkCancellation()
            guard let rank = matchRank(
                fullQuery: foldedQuery,
                tokens: tokens,
                primary: [item.playlist.title, item.sortName],
                secondary: []
            ) else { return nil }
            return (rank, item)
        }
        .sorted { lhs, rhs in
            try Task.checkCancellation()
            if lhs.rank != rhs.rank { return lhs.rank < rhs.rank }
            let nameCmp = lhs.item.sortName.localizedStandardCompare(rhs.item.sortName)
            if nameCmp != .orderedSame { return nameCmp == .orderedAscending }
            return lhs.item.id < rhs.item.id
        }
        .map(\.item)

        // Songs (preserving duplicate occurrences and assigning contiguous displayedIndex values)
        let indexRankByID = Dictionary(indexedTrackIDs.enumerated().map { ($0.element, $0.offset) },
                                      uniquingKeysWith: { first, _ in first })
        var matchedSongs: [(rank: Int, originalIndex: Int, song: Song, synced: SyncedTrack?, sortName: String, releaseYear: Int?, genres: [String])] = []
        matchedSongs.reserveCapacity(min(library.songs.count, 128))

        for (originalIndex, song) in library.songs.enumerated() {
            try Task.checkCancellation()
            let synced = metadata.syncedTrack(for: song)
            let syncedAlbum = metadata.syncedAlbum(for: song.album)
            let sortName = BrowseEngine.resolvedTrackSortName(
                synced?.sortName,
                title: song.title,
                discNumber: synced?.track.discNumber,
                trackNumber: synced?.track.trackNumber
            )
            let releaseYear = BrowseDateParser.parseYear(synced?.releaseDate)
                ?? synced?.track.productionYear
                ?? syncedAlbum?.productionYear
                ?? BrowseDateParser.parseYear(song.album.year)
            let genres = (synced?.genres ?? []) + (syncedAlbum?.genres ?? [])
            var secondary = [song.artist, song.album.title, song.album.artist, song.album.year] + genres
            if let releaseYear { secondary.append(String(releaseYear)) }
            let localRank = matchRank(
                fullQuery: foldedQuery,
                tokens: tokens,
                primary: [song.title, sortName],
                secondary: secondary
            )
            let indexedRank = song.track.jellyfinID.flatMap { indexRankByID[$0] }
            guard let rank = localRank ?? indexedRank.map({ $0 + 6 }) else { continue }
            matchedSongs.append((rank, originalIndex, song, synced, sortName, releaseYear, genres))
        }

        try matchedSongs.sort { lhs, rhs in
            try Task.checkCancellation()
            if lhs.rank != rhs.rank { return lhs.rank < rhs.rank }
            let titleCmp = lhs.sortName.localizedStandardCompare(rhs.sortName)
            if titleCmp != .orderedSame { return titleCmp == .orderedAscending }
            let artistCmp = lhs.song.artist.localizedStandardCompare(rhs.song.artist)
            if artistCmp != .orderedSame { return artistCmp == .orderedAscending }
            let albumCmp = lhs.song.album.title.localizedStandardCompare(rhs.song.album.title)
            if albumCmp != .orderedSame { return albumCmp == .orderedAscending }
            if lhs.song.track.number != rhs.song.track.number {
                return lhs.song.track.number < rhs.song.track.number
            }
            if lhs.song.id != rhs.song.id { return lhs.song.id < rhs.song.id }
            return lhs.originalIndex < rhs.originalIndex
        }

        let limitedSongs = songLimit.map { Array(matchedSongs.prefix(max(0, $0))) } ?? matchedSongs
        let songItems: [BrowseSongItem] = try limitedSongs.enumerated().map { displayedIndex, entry in
            try Task.checkCancellation()
            let synced = entry.synced
            return BrowseSongItem(
                originalIndex: entry.originalIndex,
                displayedIndex: displayedIndex,
                song: entry.song,
                sortName: entry.sortName,
                playCount: synced?.playCount ?? 0,
                releaseDate: synced?.releaseDate,
                releaseYear: entry.releaseYear,
                lastPlayedDate: synced?.lastPlayedDate,
                dateCreated: synced?.dateCreated,
                genres: entry.genres,
                isFavorite: metadata.isFavoriteSong(entry.song),
                discNumber: synced?.track.discNumber ?? 1
            )
        }

        return BrowseSearchResult(
            query: trimmed,
            artists: matchedArtists,
            albums: matchedAlbums,
            collections: matchedCollections,
            genres: matchedGenres,
            playlists: matchedPlaylists,
            songs: songItems
        )
    }

    // MARK: - Normalization & Relevance Scoring

    private static func searchSortName(_ name: String?, fallback: String) -> String {
        guard let name, !name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return fallback }
        return name
    }

    private static func normalize(_ text: String) -> String {
        text.trimmingCharacters(in: .whitespacesAndNewlines)
            .folding(options: [.diacriticInsensitive, .caseInsensitive, .widthInsensitive], locale: posixLocale)
    }

    private static func tokenize(_ foldedText: String) -> [String] {
        foldedText.split(whereSeparator: { $0.isWhitespace }).map(String.init)
    }

    /// Returns a lower-is-better rank when EVERY query token matches across primary or secondary fields,
    /// or `nil` when any token does not match.
    ///
    /// Rank tiers:
    /// - 0: exact match on a primary field
    /// - 1: prefix match on a primary field
    /// - 2: word-boundary prefix match on a primary field
    /// - 3: substring match of the full query on a primary field
    /// - 4: all tokens match within primary fields
    /// - 5: full query or all tokens match across primary + secondary fields
    private static func matchRank(
        fullQuery: String,
        tokens: [String],
        primary: [String],
        secondary: [String]
    ) -> Int? {
        let foldedPrimary = primary.map(normalize).filter { !$0.isEmpty }
        let foldedSecondary = secondary.map(normalize).filter { !$0.isEmpty }

        for field in foldedPrimary {
            if field == fullQuery { return 0 }
        }
        for field in foldedPrimary {
            if field.hasPrefix(fullQuery) { return 1 }
        }
        for field in foldedPrimary {
            if hasWordPrefix(field, prefix: fullQuery) { return 2 }
        }
        for field in foldedPrimary {
            if field.contains(fullQuery) { return 3 }
        }

        if tokens.allSatisfy({ token in foldedPrimary.contains(where: { $0.contains(token) }) }) {
            return 4
        }

        let allFields = foldedPrimary + foldedSecondary
        if tokens.allSatisfy({ token in allFields.contains(where: { $0.contains(token) }) }) {
            return 5
        }
        return nil
    }

    private static func hasWordPrefix(_ field: String, prefix: String) -> Bool {
        var searchStart = field.startIndex
        while searchStart < field.endIndex,
              let range = field.range(of: prefix, range: searchStart..<field.endIndex) {
            if range.lowerBound == field.startIndex {
                return true
            }
            let prev = field[field.index(before: range.lowerBound)]
            if !prev.isLetter && !prev.isNumber {
                return true
            }
            searchStart = range.upperBound
        }
        return false
    }
}
