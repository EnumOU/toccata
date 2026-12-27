import Foundation

/// Pure, deterministic, off-main-actor-safe sorting, grouping, index-building, and play-request
/// engine for all library browsing surfaces.
public enum BrowseEngine: Sendable {

    // MARK: - Precomputed Key Helpers

    private struct SongSortRecord {
        let originalIndex: Int
        let song: Song
        let sortName: String
        let artistSortName: String
        let albumSortName: String
        let albumArtistSortName: String
        let letter: String
        let letterRank: Int
        let playCount: Int
        let releaseDate: String?
        let releaseYear: Int?
        let releaseTimestamp: Double?
        let lastPlayedDate: String?
        let lastPlayedTimestamp: Double?
        let dateCreated: String?
        let dateAddedTimestamp: Double?
        let genres: [String]
        let isFavorite: Bool
        let discNumber: Int
    }

    private struct AlbumSortRecord {
        let originalIndex: Int
        let album: Album
        let sortName: String
        let artistSortName: String
        let releaseTimestamp: Double?
        let dateAddedTimestamp: Double?
        let playCount: Int
        let lastPlayedTimestamp: Double?
        let totalDuration: Double
    }

    // MARK: - Songs

    public static func sortSongs(
        _ songs: [Song],
        by sort: BrowseSongSort,
        direction: BrowseSortDirection? = nil,
        metadata: BrowseMetadataSnapshot = .empty
    ) -> [BrowseSongItem] {
        let effectiveDirection = direction ?? sort.defaultDirection
        let records = makeSongRecords(songs, by: sort, metadata: metadata)
        let sorted = sortSongRecords(records, by: sort, direction: effectiveDirection)
        return materializeSongItems(sorted)
    }

    public static func indexedSongs(
        _ songs: [Song],
        by sort: BrowseSongSort,
        direction: BrowseSortDirection? = nil,
        metadata: BrowseMetadataSnapshot = .empty
    ) -> BrowseIndexedList<BrowseSongItem> {
        let effectiveDirection = direction ?? sort.defaultDirection
        let records = makeSongRecords(songs, by: sort, metadata: metadata)
        let sorted = sortSongRecords(records, by: sort, direction: effectiveDirection)
        let items = materializeSongItems(sorted)
        guard sort.supportsLetterIndex else { return BrowseIndexedList(items: items) }
        return BrowseIndexedList.build(from: items, direction: effectiveDirection) { item in
            sorted[item.displayedIndex].letter
        }
    }

    // MARK: - Playlist Tracks (preserving exact order & duplicate occurrences)

    public static func sortPlaylistTracks(
        _ playlist: Playlist,
        by sort: BrowsePlaylistTrackSort,
        direction: BrowseSortDirection? = nil,
        metadata: BrowseMetadataSnapshot = .empty
    ) -> [BrowseSongItem] {
        sortPlaylistSongs(playlist.songs, by: sort, direction: direction, metadata: metadata)
    }

    public static func sortPlaylistSongs(
        _ songs: [Song],
        by sort: BrowsePlaylistTrackSort,
        direction: BrowseSortDirection? = nil,
        metadata: BrowseMetadataSnapshot = .empty
    ) -> [BrowseSongItem] {
        let effectiveDirection = direction ?? sort.defaultDirection
        let songSort: BrowseSongSort
        switch sort {
        case .playlistOrder:
            let records = makeSongRecords(songs, by: nil, metadata: metadata)
            return materializeSongItems(effectiveDirection == .ascending ? records : Array(records.reversed()))
        case .title: songSort = .title
        case .artist: songSort = .artist
        case .album: songSort = .album
        case .releaseDate: songSort = .releaseDate
        case .playCount: songSort = .playCount
        case .lastPlayed: songSort = .lastPlayed
        case .duration: songSort = .duration
        }
        return sortSongs(songs, by: songSort, direction: effectiveDirection, metadata: metadata)
    }

    // MARK: - Albums

    public static func sortAlbums(
        _ albums: [Album],
        by sort: BrowseAlbumSort,
        direction: BrowseSortDirection? = nil,
        metadata: BrowseMetadataSnapshot = .empty
    ) -> [Album] {
        indexedAlbums(albums, by: sort, direction: direction, metadata: metadata).items
    }

    public static func indexedAlbums(
        _ albums: [Album],
        by sort: BrowseAlbumSort,
        direction: BrowseSortDirection? = nil,
        metadata: BrowseMetadataSnapshot = .empty
    ) -> BrowseIndexedList<Album> {
        let effectiveDirection = direction ?? sort.defaultDirection
        guard sort != .original else {
            return BrowseIndexedList(items: effectiveDirection == .ascending ? albums : Array(albums.reversed()))
        }

        let records: [AlbumSortRecord] = albums.enumerated().map { index, album in
            let syncedAlbum = metadata.syncedAlbum(for: album)
            let sortName = nonEmpty(syncedAlbum?.sortName) ?? album.title
            let artistSortName = nonEmpty(metadata.syncedArtist(named: album.artist)?.sortName) ?? album.artist

            // Opening Albums by title or artist does not require scanning every track.
            if sort.supportsLetterIndex {
                return AlbumSortRecord(
                    originalIndex: index, album: album, sortName: sortName, artistSortName: artistSortName,
                    releaseTimestamp: nil, dateAddedTimestamp: nil, playCount: 0, lastPlayedTimestamp: nil, totalDuration: 0
                )
            }

            var playCount = 0
            var maxLastPlayed: Double?
            var maxTrackRelease: Double?
            var maxTrackDateAdded: Double?
            var totalDuration = 0.0

            for song in album.songs {
                totalDuration += song.duration
                if let syncedTrack = metadata.syncedTrack(for: song) {
                    playCount += syncedTrack.playCount
                    if let ts = BrowseDateParser.parseTimestamp(syncedTrack.lastPlayedDate) {
                        maxLastPlayed = maxOptional(maxLastPlayed, ts)
                    }
                    if let ts = BrowseDateParser.parseTimestamp(syncedTrack.releaseDate) {
                        maxTrackRelease = maxOptional(maxTrackRelease, ts)
                    }
                    if let ts = BrowseDateParser.parseTimestamp(syncedTrack.dateCreated) {
                        maxTrackDateAdded = maxOptional(maxTrackDateAdded, ts)
                    }
                }
            }

            let releaseTimestamp = maxTrackRelease
                ?? syncedAlbum?.productionYear.flatMap { BrowseDateParser.parseTimestamp(String($0)) }
                ?? BrowseDateParser.parseTimestamp(album.year)

            let dateAddedTimestamp = BrowseDateParser.parseTimestamp(syncedAlbum?.dateCreated) ?? maxTrackDateAdded
            let duration = (syncedAlbum?.durationSeconds ?? 0) > 0 ? syncedAlbum!.durationSeconds : totalDuration

            return AlbumSortRecord(
                originalIndex: index,
                album: album,
                sortName: sortName,
                artistSortName: artistSortName,
                releaseTimestamp: releaseTimestamp,
                dateAddedTimestamp: dateAddedTimestamp,
                playCount: playCount,
                lastPlayedTimestamp: maxLastPlayed,
                totalDuration: duration
            )
        }

        let sorted = records.sorted { lhs, rhs in
            let primary: ComparisonResult
            switch sort {
            case .original:
                primary = compareComparable(lhs.originalIndex, rhs.originalIndex)
            case .title:
                primary = compareStrings(lhs.sortName, rhs.sortName)
            case .artist:
                let artistCmp = compareStrings(lhs.artistSortName, rhs.artistSortName)
                if artistCmp != .orderedSame {
                    primary = artistCmp
                } else {
                    primary = compareStrings(lhs.sortName, rhs.sortName)
                }
            case .releaseYear:
                return compareNilLast(lhs.releaseTimestamp, rhs.releaseTimestamp, direction: effectiveDirection) {
                    albumTieBreak(lhs, rhs)
                }
            case .dateAdded:
                return compareNilLast(lhs.dateAddedTimestamp, rhs.dateAddedTimestamp, direction: effectiveDirection) {
                    albumTieBreak(lhs, rhs)
                }
            case .playCount:
                primary = compareComparable(lhs.playCount, rhs.playCount)
            case .lastPlayed:
                return compareNilLast(lhs.lastPlayedTimestamp, rhs.lastPlayedTimestamp, direction: effectiveDirection) {
                    albumTieBreak(lhs, rhs)
                }
            case .duration:
                primary = compareComparable(lhs.totalDuration, rhs.totalDuration)
            }

            if primary != .orderedSame {
                return apply(primary, direction: effectiveDirection)
            }
            return albumTieBreak(lhs, rhs)
        }
        guard sort.supportsLetterIndex else { return BrowseIndexedList(items: sorted.map(\.album)) }
        return BrowseIndexedList.build(from: sorted, direction: effectiveDirection, item: \.album) { record in
            BrowseLetterIndex.letter(for: sort == .artist ? record.artistSortName : record.sortName)
        }
    }

    // MARK: - Artists & Artist Top Tracks

    public static func topTracks(
        forArtist artist: String,
        in songs: [Song],
        metadata: BrowseMetadataSnapshot = .empty,
        limit: Int = 10
    ) -> [Song] {
        guard limit > 0 else { return [] }
        let targetKey = BrowseMetadataSnapshot.normalizedKey(artist)
        guard !targetKey.isEmpty else { return [] }

        let matching = songs.enumerated().compactMap { offset, song -> TrackRank? in
            guard BrowseMetadataSnapshot.normalizedKey(song.artist) == targetKey ||
                    BrowseMetadataSnapshot.normalizedKey(song.album.artist) == targetKey else { return nil }
            let synced = metadata.syncedTrack(for: song)
            return (offset, synced?.playCount ?? 0, BrowseDateParser.parseTimestamp(synced?.lastPlayedDate))
        }
        return rankedSongs(in: songs, matching: matching, limit: limit)
    }

    private typealias TrackRank = (offset: Int, plays: Int, lastPlayed: Double?)

    private static func rankedSongs(in songs: [Song], matching: [TrackRank], limit: Int) -> [Song] {
        guard limit > 0 else { return [] }
        let sorted = matching.sorted { lhs, rhs in
            if lhs.plays != rhs.plays { return lhs.plays > rhs.plays }
            if lhs.lastPlayed != rhs.lastPlayed {
                switch (lhs.lastPlayed, rhs.lastPlayed) {
                case let (l?, r?): if l != r { return l > r }
                case (_?, nil): return true
                case (nil, _?): return false
                case (nil, nil): break
                }
            }
            let left = songs[lhs.offset], right = songs[rhs.offset]
            let titleCmp = compareStrings(left.title, right.title)
            if titleCmp != .orderedSame { return titleCmp == .orderedAscending }
            if left.id != right.id { return left.id < right.id }
            return lhs.offset < rhs.offset
        }

        return sorted.prefix(limit).map { songs[$0.offset] }
    }

    public static func artists(
        in library: Library,
        metadata: BrowseMetadataSnapshot = .empty,
        sort: BrowseArtistSort = .name,
        direction: BrowseSortDirection? = nil,
        topTrackLimit: Int = 10
    ) -> [BrowseArtistItem] {
        let effectiveDirection = direction ?? sort.defaultDirection

        var displayNameByKey: [String: String] = [:]
        var albumsByKey: [String: [Album]] = [:]
        var seenAlbumIDsByKey: [String: Set<Album.ID>] = [:]
        var songsByKey: [String: [Song]] = [:]
        var seenSongIDsByKey: [String: Set<Song.ID>] = [:]

        if metadata.includeUnattachedArtists && !metadata.hideArtistsWithoutAlbums {
            for (key, artist) in metadata.syncedArtistsByKey {
                displayNameByKey[key] = artist.name
            }
        }
        for artistName in library.artists {
            let key = BrowseMetadataSnapshot.normalizedKey(artistName)
            if !key.isEmpty, displayNameByKey[key] == nil {
                displayNameByKey[key] = artistName.trimmingCharacters(in: .whitespacesAndNewlines)
            }
        }

        for album in library.albums {
            let albumArtistKey = BrowseMetadataSnapshot.normalizedKey(album.artist)
            if !albumArtistKey.isEmpty {
                if displayNameByKey[albumArtistKey] == nil {
                    displayNameByKey[albumArtistKey] = album.artist.trimmingCharacters(in: .whitespacesAndNewlines)
                }
                if seenAlbumIDsByKey[albumArtistKey, default: []].insert(album.id).inserted {
                    albumsByKey[albumArtistKey, default: []].append(album)
                }
            }

            for song in album.songs {
                let songArtistKey = BrowseMetadataSnapshot.normalizedKey(song.artist)
                let effectiveKey = songArtistKey.isEmpty ? albumArtistKey : songArtistKey
                guard !effectiveKey.isEmpty else { continue }
                if displayNameByKey[effectiveKey] == nil {
                    displayNameByKey[effectiveKey] = song.artist.trimmingCharacters(in: .whitespacesAndNewlines)
                }
                if seenAlbumIDsByKey[effectiveKey, default: []].insert(album.id).inserted {
                    albumsByKey[effectiveKey, default: []].append(album)
                }
                if seenSongIDsByKey[effectiveKey, default: []].insert(song.id).inserted {
                    songsByKey[effectiveKey, default: []].append(song)
                }
                if !albumArtistKey.isEmpty && albumArtistKey != effectiveKey {
                    if seenSongIDsByKey[albumArtistKey, default: []].insert(song.id).inserted {
                        songsByKey[albumArtistKey, default: []].append(song)
                    }
                }
            }
        }

        var items: [BrowseArtistItem] = []
        items.reserveCapacity(displayNameByKey.count)

        for (key, fallbackName) in displayNameByKey {
            let syncedArtist = metadata.syncedArtistsByKey[key]
            let displayName = nonEmpty(syncedArtist?.name) ?? fallbackName
            let sortName = nonEmpty(syncedArtist?.sortName) ?? displayName
            let artistAlbums = albumsByKey[key] ?? []
            if metadata.hideArtistsWithoutAlbums && !artistAlbums.contains(where: { album in
                if BrowseMetadataSnapshot.normalizedKey(album.artist) == key { return true }
                guard let id = metadata.syncedAlbum(for: album)?.artistID, let syncedArtist else { return false }
                return JellyfinIdentity.matches(id, syncedArtist.id)
            }) { continue }
            let artistSongs = songsByKey[key] ?? []

            var playCount = 0
            var maxLastPlayed: Double?
            var maxLastPlayedRaw: String?
            var maxDateAdded: Double?
            var maxDateAddedRaw = syncedArtist?.dateCreated
            if let ts = BrowseDateParser.parseTimestamp(syncedArtist?.dateCreated) {
                maxDateAdded = ts
            }

            var genreSet = Set<String>()
            var genres: [String] = []
            for genre in syncedArtist?.genres ?? [] {
                let trimmed = genre.trimmingCharacters(in: .whitespacesAndNewlines)
                if !trimmed.isEmpty, genreSet.insert(trimmed.lowercased()).inserted {
                    genres.append(trimmed)
                }
            }

            // Grouping already matched both credits. Collect ranking keys during aggregation.
            var ranks: [TrackRank] = []
            if topTrackLimit > 0 { ranks.reserveCapacity(artistSongs.count) }
            for (offset, song) in artistSongs.enumerated() {
                let synced = metadata.syncedTrack(for: song)
                let lastPlayed = BrowseDateParser.parseTimestamp(synced?.lastPlayedDate)
                if topTrackLimit > 0 { ranks.append((offset, synced?.playCount ?? 0, lastPlayed)) }
                if let synced {
                    playCount += synced.playCount
                    if let ts = lastPlayed,
                       maxLastPlayed == nil || ts > maxLastPlayed! {
                        maxLastPlayed = ts
                        maxLastPlayedRaw = synced.lastPlayedDate
                    }
                    if let ts = BrowseDateParser.parseTimestamp(synced.dateCreated),
                       maxDateAdded == nil || ts > maxDateAdded! {
                        maxDateAdded = ts
                        maxDateAddedRaw = synced.dateCreated
                    }
                    for genre in synced.genres {
                        let trimmed = genre.trimmingCharacters(in: .whitespacesAndNewlines)
                        if !trimmed.isEmpty, genreSet.insert(trimmed.lowercased()).inserted {
                            genres.append(trimmed)
                        }
                    }
                }
            }

            let top = rankedSongs(in: artistSongs, matching: ranks, limit: topTrackLimit)
            items.append(BrowseArtistItem(
                id: key,
                name: displayName,
                sortName: sortName,
                albums: artistAlbums,
                songs: artistSongs,
                topSongs: top,
                genres: genres,
                playCount: playCount,
                lastPlayedDate: maxLastPlayedRaw,
                dateCreated: maxDateAddedRaw,
                isFavorite: syncedArtist?.isFavorite ?? false
            ))
        }

        return sortArtists(items, by: sort, direction: effectiveDirection)
    }

    public static func sortArtists(
        _ artists: [BrowseArtistItem],
        by sort: BrowseArtistSort,
        direction: BrowseSortDirection? = nil
    ) -> [BrowseArtistItem] {
        let effectiveDirection = direction ?? sort.defaultDirection
        let keyed = artists.map { item in
            (
                item: item,
                letterRank: BrowseLetterIndex.alphabetRank(for: BrowseLetterIndex.letter(for: item.sortName)),
                lastPlayedTimestamp: BrowseDateParser.parseTimestamp(item.lastPlayedDate),
                dateAddedTimestamp: BrowseDateParser.parseTimestamp(item.dateCreated)
            )
        }
        return keyed.sorted { lhs, rhs in
            switch sort {
            case .name:
                if lhs.letterRank != rhs.letterRank {
                    return effectiveDirection == .ascending
                        ? lhs.letterRank < rhs.letterRank
                        : lhs.letterRank > rhs.letterRank
                }
                let nameCmp = compareStrings(lhs.item.sortName, rhs.item.sortName)
                if nameCmp != .orderedSame {
                    return apply(nameCmp, direction: effectiveDirection)
                }
                return artistTieBreak(lhs.item, rhs.item)

            case .albumCount:
                let cmp = compareComparable(lhs.item.albums.count, rhs.item.albums.count)
                if cmp != .orderedSame { return apply(cmp, direction: effectiveDirection) }
                return artistTieBreak(lhs.item, rhs.item)

            case .songCount:
                let cmp = compareComparable(lhs.item.songs.count, rhs.item.songs.count)
                if cmp != .orderedSame { return apply(cmp, direction: effectiveDirection) }
                return artistTieBreak(lhs.item, rhs.item)

            case .playCount:
                let cmp = compareComparable(lhs.item.playCount, rhs.item.playCount)
                if cmp != .orderedSame { return apply(cmp, direction: effectiveDirection) }
                return artistTieBreak(lhs.item, rhs.item)

            case .lastPlayed:
                return compareNilLast(lhs.lastPlayedTimestamp, rhs.lastPlayedTimestamp, direction: effectiveDirection) {
                    artistTieBreak(lhs.item, rhs.item)
                }

            case .dateAdded:
                return compareNilLast(lhs.dateAddedTimestamp, rhs.dateAddedTimestamp, direction: effectiveDirection) {
                    artistTieBreak(lhs.item, rhs.item)
                }
            }
        }.map(\.item)
    }

    public static func indexedArtists(
        in library: Library,
        metadata: BrowseMetadataSnapshot = .empty,
        sort: BrowseArtistSort = .name,
        direction: BrowseSortDirection? = nil,
        topTrackLimit: Int = 10
    ) -> BrowseIndexedList<BrowseArtistItem> {
        let effectiveDirection = direction ?? sort.defaultDirection
        let items = artists(
            in: library,
            metadata: metadata,
            sort: sort,
            direction: effectiveDirection,
            topTrackLimit: topTrackLimit
        )
        return BrowseIndexedList(
            items: items, direction: effectiveDirection, indexedBy: sort.supportsLetterIndex ? \.sortName : nil
        )
    }

    // MARK: - Genres

    public static func genres(
        in library: Library,
        metadata: BrowseMetadataSnapshot = .empty,
        sort: BrowseGenreSort = .name,
        direction: BrowseSortDirection? = nil
    ) -> [BrowseGenreItem] {
        let effectiveDirection = direction ?? sort.defaultDirection

        struct GenreBucket {
            var displayName: String
            var albums: [Album] = []
            var seenAlbumIDs: Set<Album.ID> = []
            var songs: [Song] = []
            var seenSongIDs: Set<Song.ID> = []
            var artistKeys: Set<String> = []
            var playCount: Int = 0
            var maxLastPlayed: Double?
            var maxLastPlayedRaw: String?

            mutating func record(album: Album, song: Song, syncedTrack: SyncedTrack?) {
                if seenAlbumIDs.insert(album.id).inserted { albums.append(album) }
                guard seenSongIDs.insert(song.id).inserted else { return }
                songs.append(song)
                let artistKey = BrowseMetadataSnapshot.normalizedKey(song.artist)
                if !artistKey.isEmpty { artistKeys.insert(artistKey) }
                if let syncedTrack {
                    playCount += syncedTrack.playCount
                    if let ts = BrowseDateParser.parseTimestamp(syncedTrack.lastPlayedDate),
                       maxLastPlayed == nil || ts > maxLastPlayed! {
                        maxLastPlayed = ts
                        maxLastPlayedRaw = syncedTrack.lastPlayedDate
                    }
                }
            }
        }

        var buckets: [String: GenreBucket] = [:]
        for album in library.albums {
            let albumGenres = metadata.syncedAlbum(for: album)?.genres ?? []
            let albumArtistGenres = metadata.syncedArtist(named: album.artist)?.genres ?? []

            for song in album.songs {
                let syncedTrack = metadata.syncedTrack(for: song)
                let trackGenres = syncedTrack?.genres ?? []
                let combined: [String]
                if !trackGenres.isEmpty {
                    combined = trackGenres + albumGenres
                } else if !albumGenres.isEmpty {
                    combined = albumGenres
                } else {
                    combined = albumArtistGenres
                }
                for genreName in combined {
                    let name = genreName.trimmingCharacters(in: .whitespacesAndNewlines)
                    guard !name.isEmpty else { continue }
                    // Mutate in place so large genres don't copy every accumulated song and ID on each insert.
                    buckets[name.lowercased(), default: GenreBucket(displayName: name)]
                        .record(album: album, song: song, syncedTrack: syncedTrack)
                }
            }
        }

        let items: [(item: BrowseGenreItem, lastPlayed: Double?)] = buckets.map { key, bucket in
            let item = BrowseGenreItem(
                id: key,
                name: bucket.displayName,
                albums: bucket.albums,
                songs: bucket.songs,
                artistCount: bucket.artistKeys.count,
                playCount: bucket.playCount,
                lastPlayedDate: bucket.maxLastPlayedRaw,
                artworkAlbum: bucket.albums.first ?? bucket.songs.first?.album
            )
            return (item, bucket.maxLastPlayed)
        }

        return items.sorted { lhs, rhs in
            switch sort {
            case .name:
                let cmp = compareStrings(lhs.item.name, rhs.item.name)
                if cmp != .orderedSame { return apply(cmp, direction: effectiveDirection) }
                return lhs.item.id < rhs.item.id
            case .songCount:
                let cmp = compareComparable(lhs.item.songs.count, rhs.item.songs.count)
                if cmp != .orderedSame { return apply(cmp, direction: effectiveDirection) }
                return genreTieBreak(lhs.item, rhs.item)
            case .albumCount:
                let cmp = compareComparable(lhs.item.albums.count, rhs.item.albums.count)
                if cmp != .orderedSame { return apply(cmp, direction: effectiveDirection) }
                return genreTieBreak(lhs.item, rhs.item)
            case .playCount:
                let cmp = compareComparable(lhs.item.playCount, rhs.item.playCount)
                if cmp != .orderedSame { return apply(cmp, direction: effectiveDirection) }
                return genreTieBreak(lhs.item, rhs.item)
            case .lastPlayed:
                return compareNilLast(lhs.lastPlayed, rhs.lastPlayed, direction: effectiveDirection) {
                    genreTieBreak(lhs.item, rhs.item)
                }
            }
        }.map(\.item)
    }

    // MARK: - Playlists

    public static func playlists(
        in library: Library,
        metadata: BrowseMetadataSnapshot = .empty,
        sort: BrowsePlaylistSort = .name,
        direction: BrowseSortDirection? = nil
    ) -> [BrowsePlaylistItem] {
        playlists(library.playlists, metadata: metadata, sort: sort, direction: direction)
    }

    public static func playlists(
        _ playlists: [Playlist],
        metadata: BrowseMetadataSnapshot = .empty,
        sort: BrowsePlaylistSort = .name,
        direction: BrowseSortDirection? = nil
    ) -> [BrowsePlaylistItem] {
        let effectiveDirection = direction ?? sort.defaultDirection
        let items: [BrowsePlaylistItem] = playlists.map { playlist in
            let synced = metadata.syncedPlaylist(for: playlist)
            let sortName = nonEmpty(synced?.sortName) ?? playlist.title
            var duration = 0.0
            var playCount = 0
            var maxLastPlayed: Double?
            var maxLastPlayedRaw: String?

            for song in playlist.songs {
                duration += song.duration
                if let syncedTrack = metadata.syncedTrack(for: song) {
                    playCount += syncedTrack.playCount
                    if let ts = BrowseDateParser.parseTimestamp(syncedTrack.lastPlayedDate),
                       maxLastPlayed == nil || ts > maxLastPlayed! {
                        maxLastPlayed = ts
                        maxLastPlayedRaw = syncedTrack.lastPlayedDate
                    }
                }
            }

            let resolvedDuration = duration > 0 ? duration : (synced?.durationSeconds ?? 0)
            return BrowsePlaylistItem(
                playlist: playlist,
                sortName: sortName,
                totalDuration: resolvedDuration,
                playCount: playCount,
                lastPlayedDate: maxLastPlayedRaw,
                dateCreated: synced?.dateCreated,
                isFavorite: synced?.isFavorite ?? false
            )
        }

        return sortPlaylists(items, by: sort, direction: effectiveDirection)
    }

    public static func sortPlaylists(
        _ playlists: [BrowsePlaylistItem],
        by sort: BrowsePlaylistSort,
        direction: BrowseSortDirection? = nil
    ) -> [BrowsePlaylistItem] {
        let effectiveDirection = direction ?? sort.defaultDirection
        let keyed = playlists.map { item in
            (
                item: item,
                dateAdded: BrowseDateParser.parseTimestamp(item.dateCreated),
                lastPlayed: BrowseDateParser.parseTimestamp(item.lastPlayedDate)
            )
        }
        return keyed.sorted { lhs, rhs in
            switch sort {
            case .name:
                let cmp = compareStrings(lhs.item.sortName, rhs.item.sortName)
                if cmp != .orderedSame { return apply(cmp, direction: effectiveDirection) }
                return playlistTieBreak(lhs.item, rhs.item)
            case .dateAdded:
                return compareNilLast(lhs.dateAdded, rhs.dateAdded, direction: effectiveDirection) {
                    playlistTieBreak(lhs.item, rhs.item)
                }
            case .songCount:
                let cmp = compareComparable(lhs.item.playlist.songs.count, rhs.item.playlist.songs.count)
                if cmp != .orderedSame { return apply(cmp, direction: effectiveDirection) }
                return playlistTieBreak(lhs.item, rhs.item)
            case .duration:
                let cmp = compareComparable(lhs.item.totalDuration, rhs.item.totalDuration)
                if cmp != .orderedSame { return apply(cmp, direction: effectiveDirection) }
                return playlistTieBreak(lhs.item, rhs.item)
            case .playCount:
                let cmp = compareComparable(lhs.item.playCount, rhs.item.playCount)
                if cmp != .orderedSame { return apply(cmp, direction: effectiveDirection) }
                return playlistTieBreak(lhs.item, rhs.item)
            case .lastPlayed:
                return compareNilLast(lhs.lastPlayed, rhs.lastPlayed, direction: effectiveDirection) {
                    playlistTieBreak(lhs.item, rhs.item)
                }
            }
        }.map(\.item)
    }

    // MARK: - Album Collections

    public static func collections(
        _ collections: [LibraryAlbumCollection],
        metadata: BrowseMetadataSnapshot = .empty,
        sort: BrowseCollectionSort = .name,
        direction: BrowseSortDirection? = nil
    ) -> [BrowseCollectionItem] {
        let effectiveDirection = direction ?? sort.defaultDirection

        let items: [BrowseCollectionItem] = collections.map { collection in
            let songs = collection.albums.flatMap(\.songs)
            let playCount = songs.reduce(0) { sum, song in
                sum + (metadata.syncedTrack(for: song)?.playCount ?? 0)
            }
            return BrowseCollectionItem(
                collection: collection,
                songs: songs,
                playCount: playCount
            )
        }

        return items.sorted { lhs, rhs in
            let primary: ComparisonResult
            switch sort {
            case .name:
                primary = compareStrings(lhs.collection.title, rhs.collection.title)
            case .albumCount:
                primary = compareComparable(lhs.collection.albums.count, rhs.collection.albums.count)
            case .songCount:
                primary = compareComparable(lhs.songs.count, rhs.songs.count)
            case .playCount:
                primary = compareComparable(lhs.playCount, rhs.playCount)
            }
            if primary != .orderedSame {
                return apply(primary, direction: effectiveDirection)
            }
            let titleCmp = compareStrings(lhs.collection.title, rhs.collection.title)
            if titleCmp != .orderedSame { return titleCmp == .orderedAscending }
            return lhs.id < rhs.id
        }
    }

    // MARK: - Favorites

    public static func favorites(
        in library: Library,
        metadata: BrowseMetadataSnapshot
    ) -> BrowseFavoritesSnapshot {
        let favoriteSongs = library.songs.filter { metadata.isFavoriteSong($0) }
        let favoriteAlbums = library.albums.filter { metadata.syncedAlbum(for: $0)?.isFavorite == true }
        let favoriteArtists = metadata.syncedArtistsByKey.values.contains(where: \.isFavorite)
            ? artists(in: library, metadata: metadata, sort: .name, direction: .ascending).filter(\.isFavorite)
            : []
        let favoritePlaylists = playlists(
            library.playlists.filter { metadata.syncedPlaylist(for: $0)?.isFavorite == true },
            metadata: metadata
        )

        return BrowseFavoritesSnapshot(
            songs: favoriteSongs,
            albums: favoriteAlbums,
            artists: favoriteArtists,
            playlists: favoritePlaylists
        )
    }

    // MARK: - Play Request Builders

    /// Builds a `BrowsePlayRequest` that preserves the exact displayed song order (including duplicates)
    /// and starts at the exact tapped `displayedIndex`.
    public static func playRequest(
        for items: [BrowseSongItem],
        startingAt displayedIndex: Int = 0,
        shuffled: Bool = false,
        source: RecentPlaybackSource? = nil
    ) -> BrowsePlayRequest? {
        guard !items.isEmpty else { return nil }
        let clampedIndex = items.indices.contains(displayedIndex) ? displayedIndex : 0
        let indices: [Int]?
        if case .playlist = source { indices = items.map(\.originalIndex) } else { indices = nil }
        return BrowsePlayRequest(
            songs: items.map(\.song),
            startIndex: clampedIndex,
            shuffled: shuffled,
            source: source,
            playlistIndices: indices
        )
    }

    public static func playRequest(
        for songs: [Song],
        startingAt index: Int = 0,
        shuffled: Bool = false,
        source: RecentPlaybackSource? = nil
    ) -> BrowsePlayRequest? {
        guard !songs.isEmpty else { return nil }
        let clampedIndex = songs.indices.contains(index) ? index : 0
        return BrowsePlayRequest(
            songs: songs,
            startIndex: clampedIndex,
            shuffled: shuffled,
            source: source
        )
    }

    // MARK: - Private Song Sorting & Tie-Breaking

    private static func makeSongRecords(
        _ songs: [Song],
        by sort: BrowseSongSort?,
        metadata: BrowseMetadataSnapshot
    ) -> [SongSortRecord] {
        songs.enumerated().map { index, song in
            let syncedTrack = metadata.syncedTrack(for: song)
            let syncedAlbum = metadata.syncedAlbum(for: song.album)
            let syncedArtist = metadata.syncedArtist(named: song.artist)

            let sortName = resolvedTrackSortName(
                syncedTrack?.sortName,
                title: song.title,
                discNumber: syncedTrack?.track.discNumber,
                trackNumber: syncedTrack?.track.trackNumber
            )
            let artistSortName = nonEmpty(syncedArtist?.sortName) ?? song.artist
            let albumSortName = nonEmpty(syncedAlbum?.sortName) ?? song.album.title

            let letter = switch sort {
            case .title: BrowseLetterIndex.letter(for: sortName)
            case .artist: BrowseLetterIndex.letter(for: artistSortName)
            case .album: BrowseLetterIndex.letter(for: albumSortName)
            default: ""
            }

            let releaseDate = nonEmpty(syncedTrack?.releaseDate)
            let releaseYear = BrowseDateParser.parseYear(releaseDate)
                ?? syncedTrack?.track.productionYear
                ?? syncedAlbum?.productionYear
                ?? BrowseDateParser.parseYear(song.album.year)

            let releaseTimestamp: Double? = if sort == .releaseDate {
                BrowseDateParser.parseTimestamp(releaseDate)
                    ?? syncedTrack?.track.productionYear.flatMap { BrowseDateParser.parseTimestamp(String($0)) }
                    ?? syncedAlbum?.productionYear.flatMap { BrowseDateParser.parseTimestamp(String($0)) }
                    ?? BrowseDateParser.parseTimestamp(song.album.year)
            } else {
                nil
            }

            let lastPlayedDate = nonEmpty(syncedTrack?.lastPlayedDate)
            let dateCreated = nonEmpty(syncedTrack?.dateCreated) ?? nonEmpty(syncedAlbum?.dateCreated)

            return SongSortRecord(
                originalIndex: index,
                song: song,
                sortName: sortName,
                artistSortName: artistSortName,
                albumSortName: albumSortName,
                albumArtistSortName: nonEmpty(metadata.syncedArtist(named: song.album.artist)?.sortName) ?? song.album.artist,
                letter: letter,
                letterRank: BrowseLetterIndex.alphabetRank(for: letter),
                playCount: syncedTrack?.playCount ?? 0,
                releaseDate: releaseDate,
                releaseYear: releaseYear,
                releaseTimestamp: releaseTimestamp,
                lastPlayedDate: lastPlayedDate,
                lastPlayedTimestamp: sort == .lastPlayed ? BrowseDateParser.parseTimestamp(lastPlayedDate) : nil,
                dateCreated: dateCreated,
                dateAddedTimestamp: sort == .dateAdded ? BrowseDateParser.parseTimestamp(dateCreated) : nil,
                genres: syncedTrack?.genres ?? syncedAlbum?.genres ?? [],
                isFavorite: metadata.isFavoriteSong(song),
                discNumber: syncedTrack?.track.discNumber ?? 1
            )
        }
    }

    private static func sortSongRecords(
        _ records: [SongSortRecord],
        by sort: BrowseSongSort,
        direction: BrowseSortDirection
    ) -> [SongSortRecord] {
        records.sorted { lhs, rhs in
            // Assign displayed indices only after the records are in section order.
            if lhs.letterRank != rhs.letterRank {
                return direction == .ascending ? lhs.letterRank < rhs.letterRank : lhs.letterRank > rhs.letterRank
            }
            switch sort {
            case .title:
                let cmp = compareStrings(lhs.sortName, rhs.sortName)
                if cmp != .orderedSame { return apply(cmp, direction: direction) }
                return songTieBreak(lhs, rhs)

            case .artist:
                let artistCmp = compareStrings(lhs.artistSortName, rhs.artistSortName)
                if artistCmp != .orderedSame { return apply(artistCmp, direction: direction) }
                return compareAlbumTracks(lhs, rhs, direction: .ascending)

            case .album:
                return compareAlbumTracks(lhs, rhs, direction: direction)

            case .releaseDate:
                return compareNilLast(lhs.releaseTimestamp, rhs.releaseTimestamp, direction: direction) {
                    songTieBreak(lhs, rhs)
                }

            case .dateAdded:
                return compareNilLast(lhs.dateAddedTimestamp, rhs.dateAddedTimestamp, direction: direction) {
                    songTieBreak(lhs, rhs)
                }

            case .playCount:
                let cmp = compareComparable(lhs.playCount, rhs.playCount)
                if cmp != .orderedSame { return apply(cmp, direction: direction) }
                return songTieBreak(lhs, rhs)

            case .lastPlayed:
                return compareNilLast(lhs.lastPlayedTimestamp, rhs.lastPlayedTimestamp, direction: direction) {
                    songTieBreak(lhs, rhs)
                }

            case .duration:
                let cmp = compareComparable(lhs.song.duration, rhs.song.duration)
                if cmp != .orderedSame { return apply(cmp, direction: direction) }
                return songTieBreak(lhs, rhs)
            }
        }
    }

    private static func materializeSongItems(_ records: [SongSortRecord]) -> [BrowseSongItem] {
        records.enumerated().map { displayedIndex, record in
            BrowseSongItem(
                originalIndex: record.originalIndex,
                displayedIndex: displayedIndex,
                song: record.song,
                sortName: record.sortName,
                playCount: record.playCount,
                releaseDate: record.releaseDate,
                releaseYear: record.releaseYear,
                lastPlayedDate: record.lastPlayedDate,
                dateCreated: record.dateCreated,
                genres: record.genres,
                isFavorite: record.isFavorite,
                discNumber: record.discNumber
            )
        }
    }

    private static func compareAlbumTracks(
        _ lhs: SongSortRecord, _ rhs: SongSortRecord, direction: BrowseSortDirection
    ) -> Bool {
        let title = compareStrings(lhs.albumSortName, rhs.albumSortName)
        if title != .orderedSame { return apply(title, direction: direction) }
        let artist = compareStrings(lhs.albumArtistSortName, rhs.albumArtistSortName)
        if artist != .orderedSame { return artist == .orderedAscending }
        if lhs.song.album.id != rhs.song.album.id { return lhs.song.album.id < rhs.song.album.id }
        if lhs.discNumber != rhs.discNumber { return lhs.discNumber < rhs.discNumber }
        if lhs.song.track.number != rhs.song.track.number { return lhs.song.track.number < rhs.song.track.number }
        return songTieBreak(lhs, rhs)
    }

    private static func songTieBreak(_ lhs: SongSortRecord, _ rhs: SongSortRecord) -> Bool {
        let titleCmp = compareStrings(lhs.sortName, rhs.sortName)
        if titleCmp != .orderedSame { return titleCmp == .orderedAscending }
        let artistCmp = compareStrings(lhs.artistSortName, rhs.artistSortName)
        if artistCmp != .orderedSame { return artistCmp == .orderedAscending }
        let albumCmp = compareStrings(lhs.albumSortName, rhs.albumSortName)
        if albumCmp != .orderedSame { return albumCmp == .orderedAscending }
        if lhs.discNumber != rhs.discNumber { return lhs.discNumber < rhs.discNumber }
        if lhs.song.track.number != rhs.song.track.number { return lhs.song.track.number < rhs.song.track.number }
        if lhs.song.id != rhs.song.id { return lhs.song.id < rhs.song.id }
        return lhs.originalIndex < rhs.originalIndex
    }

    private static func albumTieBreak(_ lhs: AlbumSortRecord, _ rhs: AlbumSortRecord) -> Bool {
        let titleCmp = compareStrings(lhs.sortName, rhs.sortName)
        if titleCmp != .orderedSame { return titleCmp == .orderedAscending }
        let artistCmp = compareStrings(lhs.artistSortName, rhs.artistSortName)
        if artistCmp != .orderedSame { return artistCmp == .orderedAscending }
        if lhs.album.id != rhs.album.id { return lhs.album.id < rhs.album.id }
        return lhs.originalIndex < rhs.originalIndex
    }

    private static func artistTieBreak(_ lhs: BrowseArtistItem, _ rhs: BrowseArtistItem) -> Bool {
        let nameCmp = compareStrings(lhs.sortName, rhs.sortName)
        if nameCmp != .orderedSame { return nameCmp == .orderedAscending }
        return lhs.id < rhs.id
    }

    private static func genreTieBreak(_ lhs: BrowseGenreItem, _ rhs: BrowseGenreItem) -> Bool {
        let nameCmp = compareStrings(lhs.name, rhs.name)
        if nameCmp != .orderedSame { return nameCmp == .orderedAscending }
        return lhs.id < rhs.id
    }

    private static func playlistTieBreak(_ lhs: BrowsePlaylistItem, _ rhs: BrowsePlaylistItem) -> Bool {
        let nameCmp = compareStrings(lhs.sortName, rhs.sortName)
        if nameCmp != .orderedSame { return nameCmp == .orderedAscending }
        return lhs.id < rhs.id
    }

    private static func compareStrings(_ lhs: String, _ rhs: String) -> ComparisonResult {
        lhs.localizedStandardCompare(rhs)
    }

    private static func compareComparable<T: Comparable>(_ lhs: T, _ rhs: T) -> ComparisonResult {
        if lhs < rhs { return .orderedAscending }
        if lhs > rhs { return .orderedDescending }
        return .orderedSame
    }

    private static func apply(_ result: ComparisonResult, direction: BrowseSortDirection) -> Bool {
        direction == .ascending ? result == .orderedAscending : result == .orderedDescending
    }

    /// Always places missing (`nil`) values after populated values regardless of sort direction.
    private static func compareNilLast<T: Comparable>(
        _ lhs: T?,
        _ rhs: T?,
        direction: BrowseSortDirection,
        tieBreak: () -> Bool
    ) -> Bool {
        switch (lhs, rhs) {
        case let (l?, r?):
            if l != r {
                return direction == .ascending ? l < r : l > r
            }
            return tieBreak()
        case (_?, nil):
            return true
        case (nil, _?):
            return false
        case (nil, nil):
            return tieBreak()
        }
    }

    private static func maxOptional(_ current: Double?, _ candidate: Double) -> Double {
        guard let current else { return candidate }
        return max(current, candidate)
    }

    private static let posixLocale = Locale(identifier: "en_US_POSIX")

    /// Strips Jellyfin's synthetic `0000 - ` disc/track index prefixes from `Audio.SortName`
    /// while preserving custom sort names and titles that legitimately begin with digits.
    public static func resolvedTrackSortName(
        _ rawSortName: String?,
        title: String,
        discNumber: Int? = nil,
        trackNumber: Int? = nil
    ) -> String {
        let trimmedTitle = title.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let candidate = nonEmpty(rawSortName) else {
            return trimmedTitle.isEmpty ? title : trimmedTitle
        }
        if matchesTrackTitle(candidate[...], trimmedTitle) {
            return candidate
        }
        guard let first = stripJellyfinIndexPrefix(candidate[...]) else {
            return candidate
        }
        let second = stripJellyfinIndexPrefix(first.remainder)
        if let second, matchesTrackTitle(second.remainder, trimmedTitle) {
            return trimmedTitle.isEmpty ? String(second.remainder) : trimmedTitle
        }
        if matchesTrackTitle(first.remainder, trimmedTitle) {
            return trimmedTitle.isEmpty ? String(first.remainder) : trimmedTitle
        }
        if let second,
           let discNumber, let trackNumber,
           first.index == discNumber, second.index == trackNumber,
           let cleaned = nonEmpty(String(second.remainder)) {
            return cleaned
        }
        if let trackNumber, trackNumber > 0, first.index == trackNumber,
           let cleaned = nonEmpty(String(first.remainder)) {
            return cleaned
        }
        return candidate
    }

    private static func matchesTrackTitle(_ candidate: Substring, _ trimmedTitle: String) -> Bool {
        if candidate == trimmedTitle { return true }
        let trimmedCandidate = candidate.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmedCandidate == trimmedTitle { return true }
        return trimmedCandidate.compare(
            trimmedTitle,
            options: [.caseInsensitive, .diacriticInsensitive],
            locale: posixLocale
        ) == .orderedSame
    }

    private static func stripJellyfinIndexPrefix(_ text: Substring) -> (index: Int?, remainder: Substring)? {
        let utf8 = text.utf8
        var cursor = utf8.startIndex
        var digitCount = 0
        while cursor < utf8.endIndex {
            let byte = utf8[cursor]
            if byte >= 48 && byte <= 57 {
                digitCount += 1
                utf8.formIndex(after: &cursor)
            } else {
                break
            }
        }
        guard digitCount >= 4 else { return nil }
        let digitsEnd = cursor
        guard cursor < utf8.endIndex, utf8[cursor] == 32 else { return nil }
        utf8.formIndex(after: &cursor)
        guard cursor < utf8.endIndex, utf8[cursor] == 45 else { return nil }
        utf8.formIndex(after: &cursor)
        guard cursor < utf8.endIndex, utf8[cursor] == 32 else { return nil }
        utf8.formIndex(after: &cursor)
        return (Int(text[text.startIndex..<digitsEnd]), text[cursor...])
    }

    private static func nonEmpty(_ raw: String?) -> String? {
        guard let raw else { return nil }
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }
}
