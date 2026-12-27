import Foundation

/// Pure, deterministic builder that turns the synced library, activity history,
/// favorites, downloads, and eligibility rules into Gallery Home shelves and shuffle plans.
public enum HomeFeedBuilder: Sendable {
    public static func build(from input: HomeFeedInput, now: Date = Date()) -> HomeFeedSnapshot {
        build(from: input, now: now, checkCancellation: {})
    }

    /// Throws before returning any snapshot if the worker has been cancelled.
    public static func buildCancellable(from input: HomeFeedInput, now: Date = Date()) throws -> HomeFeedSnapshot {
        try build(from: input, now: now, checkCancellation: Task.checkCancellation)
    }

    static func build(
        from input: HomeFeedInput, now: Date = Date(), checkCancellation: () throws -> Void
    ) rethrows -> HomeFeedSnapshot {
        try checkCancellation()
        let eligibleSet = input.eligibleSongIDs

        // 1. Deduplicate synced metadata safely (never crash on duplicate server IDs).
        var syncedAlbumsByID: [String: SyncedAlbum] = [:]
        syncedAlbumsByID.reserveCapacity(input.syncedAlbums.count)
        for album in input.syncedAlbums {
            try checkCancellation()
            if let existing = syncedAlbumsByID[album.id] {
                if isNewerDate(album.dateCreated, than: existing.dateCreated) {
                    syncedAlbumsByID[album.id] = album
                }
            } else {
                syncedAlbumsByID[album.id] = album
            }
        }

        var syncedPlaylistsByID: [String: SyncedPlaylist] = [:]
        syncedPlaylistsByID.reserveCapacity(input.syncedPlaylists.count)
        for playlist in input.syncedPlaylists {
            try checkCancellation()
            if let existing = syncedPlaylistsByID[playlist.id] {
                if isNewerDate(playlist.dateCreated, than: existing.dateCreated) {
                    syncedPlaylistsByID[playlist.id] = playlist
                }
            } else {
                syncedPlaylistsByID[playlist.id] = playlist
            }
        }

        var syncedArtistIDByName: [String: String] = [:]
        var canonicalArtistNameByKey: [String: String] = [:]
        for artist in input.syncedArtists {
            try checkCancellation()
            let trimmed = artist.name.trimmingCharacters(in: .whitespacesAndNewlines)
            let key = HomeItemIdentity.normalizedKey(trimmed)
            guard !key.isEmpty else { continue }
            if canonicalArtistNameByKey[key] == nil {
                canonicalArtistNameByKey[key] = trimmed
            }
            if syncedArtistIDByName[key] == nil, HomeItemIdentity.isSafeServerItemID(artist.id) {
                syncedArtistIDByName[key] = artist.id
            }
        }

        // 2. Deduplicate albums and filter every album to eligible songs.
        let wantedArtists = Set(input.recentSources.compactMap { source -> String? in
            guard case let .artist(name) = source else { return nil }
            return HomeItemIdentity.normalizedKey(name)
        })
        var artistSongs: [String: [Song]] = [:]
        var albumArtists: [Album.ID: Set<String>] = [:]
        var savedAlbumIDs = Set<Album.ID>()
        var eligibleAlbums: [Album] = []
        var eligibleAlbumsByID: [Album.ID: Album] = [:]
        var eligibleSongsByAlbumID: [Album.ID: [Song]] = [:]
        var libraryOrderByAlbumID: [Album.ID: Int] = [:]
        var eligibleSongs: [Song] = []
        var seenEligibleSongIDs = Set<Song.ID>()

        for (index, album) in input.library.albums.enumerated() {
            try checkCancellation()
            guard eligibleAlbumsByID[album.id] == nil else { continue }

            var seenAlbumSongIDs = Set<Song.ID>()
            let tracks = try album.songs.compactMap { song -> Album.Track? in
                try checkCancellation()
                guard eligibleSet.contains(song.id), seenAlbumSongIDs.insert(song.id).inserted else { return nil }
                return song.track
            }
            guard !tracks.isEmpty else { continue }

            let playableAlbum = tracks.count == album.tracks.count ? album : Album(
                id: album.id, artist: album.artist, title: album.title, year: album.year, tracks: tracks
            )
            let albumEligibleSongs = playableAlbum.songs
            eligibleAlbums.append(playableAlbum)
            eligibleAlbumsByID[album.id] = playableAlbum
            eligibleSongsByAlbumID[album.id] = albumEligibleSongs
            libraryOrderByAlbumID[album.id] = index

            let artistKey = HomeItemIdentity.normalizedKey(album.artist)
            for song in albumEligibleSongs {
                try checkCancellation()
                if input.downloadedSongIDs.contains(song.id) { savedAlbumIDs.insert(album.id) }
                let isFirst = seenEligibleSongIDs.insert(song.id).inserted
                if isFirst { eligibleSongs.append(song) }
                guard !wantedArtists.isEmpty else { continue }
                let trackKey = song.track.artist.map(HomeItemIdentity.normalizedKey) ?? artistKey
                if wantedArtists.contains(artistKey) {
                    albumArtists[album.id, default: []].insert(artistKey)
                    if isFirst { artistSongs[artistKey, default: []].append(song) }
                }
                if trackKey != artistKey, wantedArtists.contains(trackKey) {
                    albumArtists[album.id, default: []].insert(trackKey)
                    if isFirst { artistSongs[trackKey, default: []].append(song) }
                }
            }

            if !artistKey.isEmpty, canonicalArtistNameByKey[artistKey] == nil {
                canonicalArtistNameByKey[artistKey] = album.artist.trimmingCharacters(in: .whitespacesAndNewlines)
            }
        }

        // Cache per-album synced dates and play activity from synced albums & eligible tracks.
        var albumDateCreatedByID: [Album.ID: Date] = [:]
        var albumLastPlayedByID: [Album.ID: Date] = [:]
        var albumMaxPlayCountByID: [Album.ID: Int] = [:]

        for album in eligibleAlbums {
            try checkCancellation()
            let songs = eligibleSongsByAlbumID[album.id] ?? []
            let syncedAlbum = lookupSyncedAlbum(for: album, in: syncedAlbumsByID)
            let albumCreated = JellyfinDateParser.parse(syncedAlbum?.dateCreated)
            var latestCreated = albumCreated
            var latestPlayed: Date?
            var maxPlayCount = 0

            for song in songs {
                try checkCancellation()
                guard let itemID = song.track.jellyfinID,
                      let syncedTrack = input.syncedTracksByItemID[itemID]
                else { continue }

                if albumCreated == nil,
                   let trackCreated = syncedTrack.createdAt {
                    latestCreated = max(trackCreated, latestCreated ?? .distantPast)
                }

                if let played = syncedTrack.lastPlayedAt {
                    if let current = latestPlayed {
                        if played > current { latestPlayed = played }
                    } else {
                        latestPlayed = played
                    }
                }
                if syncedTrack.playCount > maxPlayCount {
                    maxPlayCount = syncedTrack.playCount
                }
            }

            if let latestCreated { albumDateCreatedByID[album.id] = latestCreated }
            if let latestPlayed { albumLastPlayedByID[album.id] = latestPlayed }
            albumMaxPlayCountByID[album.id] = maxPlayCount
        }

        // 3. Recent Albums (ordered by dateCreated desc, then library order, title, id).
        let recentAlbums = try eligibleAlbums.sorted { lhs, rhs in
            try checkCancellation()
            let leftDate = albumDateCreatedByID[lhs.id]
            let rightDate = albumDateCreatedByID[rhs.id]
            if leftDate != rightDate {
                switch (leftDate, rightDate) {
                case let (l?, r?): return l > r
                case (_?, nil): return true
                case (nil, _?): return false
                case (nil, nil): break
                }
            }
            let leftOrder = libraryOrderByAlbumID[lhs.id] ?? Int.max
            let rightOrder = libraryOrderByAlbumID[rhs.id] ?? Int.max
            if leftOrder != rightOrder { return leftOrder < rightOrder }
            let titleOrder = lhs.title.localizedStandardCompare(rhs.title)
            if titleOrder != .orderedSame { return titleOrder == .orderedAscending }
            return lhs.id < rhs.id
        }

        // 4. Recent Playlists (filtered to eligible songs preserving playlist order & intentional duplicates).
        var seenPlaylistIDs = Set<Playlist.ID>()
        var playlistRecords: [(playlist: Playlist, dateCreated: Date?, orderIndex: Int)] = []
        var eligiblePlaylistsByID: [Playlist.ID: Playlist] = [:]

        for (index, rawPlaylist) in input.library.playlists.enumerated() {
            try checkCancellation()
            guard seenPlaylistIDs.insert(rawPlaylist.id).inserted else { continue }
            let filteredSongs = try rawPlaylist.songs.filter {
                try checkCancellation()
                return eligibleSet.contains($0.id)
            }
            guard !filteredSongs.isEmpty else { continue }

            let eligiblePlaylist = Playlist(id: rawPlaylist.id, title: rawPlaylist.title, songs: filteredSongs)
            eligiblePlaylistsByID[eligiblePlaylist.id] = eligiblePlaylist

            let syncedPlaylist = lookupSyncedPlaylist(for: rawPlaylist.id, in: syncedPlaylistsByID)
            var dateCreated = JellyfinDateParser.parse(syncedPlaylist?.dateCreated)
            if dateCreated == nil {
                for song in filteredSongs {
                    try checkCancellation()
                    guard let itemID = song.track.jellyfinID,
                          let trackDate = input.syncedTracksByItemID[itemID]?.createdAt
                    else { continue }
                    if let current = dateCreated {
                        if trackDate > current { dateCreated = trackDate }
                    } else {
                        dateCreated = trackDate
                    }
                }
            }
            playlistRecords.append((eligiblePlaylist, dateCreated, index))
        }

        let recentPlaylists = try playlistRecords.sorted { lhs, rhs in
            try checkCancellation()
            if lhs.dateCreated != rhs.dateCreated {
                switch (lhs.dateCreated, rhs.dateCreated) {
                case let (l?, r?): return l > r
                case (_?, nil): return true
                case (nil, _?): return false
                case (nil, nil): break
                }
            }
            if lhs.orderIndex != rhs.orderIndex { return lhs.orderIndex < rhs.orderIndex }
            let titleOrder = lhs.playlist.title.localizedStandardCompare(rhs.playlist.title)
            if titleOrder != .orderedSame { return titleOrder == .orderedAscending }
            return lhs.playlist.id < rhs.playlist.id
        }.map(\.playlist)

        // 5. Recent Genres (from SyncedTrack.genres and SyncedAlbum.genres across eligible songs).
        var localGenreRank: [String: Int] = [:]
        for (idx, source) in input.recentSources.enumerated() {
            try checkCancellation()
            if case let .genre(name) = source {
                let key = HomeItemIdentity.normalizedKey(name)
                if !key.isEmpty, localGenreRank[key] == nil {
                    localGenreRank[key] = idx
                }
            }
        }

        struct GenreAccumulator {
            var displayName: String
            var songs: [Song] = []
            var seenSongIDs: Set<Song.ID> = []
            var albums: [Album] = []
            var seenAlbumIDs: Set<Album.ID> = []
            var lastPlayedDate: Date?
            var latestDateCreated: Date?

            mutating func append(
                _ song: Song, album: Album, genre: String,
                trackLastPlayed: Date?, trackDateCreated: Date?
            ) {
                // Prefer a display name with uppercase styling over all-lowercase if encountered later.
                if displayName == displayName.lowercased(), genre != genre.lowercased() {
                    displayName = genre
                }
                if seenSongIDs.insert(song.id).inserted {
                    songs.append(song)
                }
                if seenAlbumIDs.insert(album.id).inserted {
                    albums.append(album)
                }
                if let trackLastPlayed {
                    lastPlayedDate = max(lastPlayedDate ?? trackLastPlayed, trackLastPlayed)
                }
                if let trackDateCreated {
                    latestDateCreated = max(latestDateCreated ?? trackDateCreated, trackDateCreated)
                }
            }
        }

        var genreBuckets: [String: GenreAccumulator] = [:]

        for album in recentAlbums {
            try checkCancellation()
            let songs = eligibleSongsByAlbumID[album.id] ?? []
            let syncedAlbum = lookupSyncedAlbum(for: album, in: syncedAlbumsByID)
            let albumGenres = syncedAlbum?.genres ?? []
            let albumDateCreated = albumDateCreatedByID[album.id]

            for song in songs {
                try checkCancellation()
                let syncedTrack = song.track.jellyfinID.flatMap { input.syncedTracksByItemID[$0] }
                let trackGenres = syncedTrack?.genres ?? []
                let combinedGenres = trackGenres + albumGenres
                guard !combinedGenres.isEmpty else { continue }

                let trackLastPlayed = syncedTrack?.lastPlayedAt
                let trackDateCreated = syncedTrack?.createdAt ?? albumDateCreated

                var seenKeysForSong = Set<String>()
                for rawGenre in combinedGenres {
                    try checkCancellation()
                    let trimmed = rawGenre.trimmingCharacters(in: .whitespacesAndNewlines)
                    let key = HomeItemIdentity.normalizedKey(trimmed)
                    guard !key.isEmpty, seenKeysForSong.insert(key).inserted else { continue }

                    genreBuckets[key, default: GenreAccumulator(displayName: trimmed)].append(
                        song, album: album, genre: trimmed,
                        trackLastPlayed: trackLastPlayed, trackDateCreated: trackDateCreated
                    )
                }
            }
        }

        let recentGenres: [HomeGenre] = genreBuckets.map { key, bucket in
            HomeGenre(
                id: key,
                name: bucket.displayName,
                songs: bucket.songs,
                albums: bucket.albums,
                lastPlayedDate: bucket.lastPlayedDate,
                latestDateCreated: bucket.latestDateCreated
            )
        }.sorted { lhs, rhs in
            let leftRank = localGenreRank[lhs.id]
            let rightRank = localGenreRank[rhs.id]
            if leftRank != rightRank {
                switch (leftRank, rightRank) {
                case let (l?, r?): return l < r
                case (_?, nil): return true
                case (nil, _?): return false
                case (nil, nil): break
                }
            }
            if lhs.lastPlayedDate != rhs.lastPlayedDate {
                switch (lhs.lastPlayedDate, rhs.lastPlayedDate) {
                case let (l?, r?): return l > r
                case (_?, nil): return true
                case (nil, _?): return false
                case (nil, nil): break
                }
            }
            if lhs.latestDateCreated != rhs.latestDateCreated {
                switch (lhs.latestDateCreated, rhs.latestDateCreated) {
                case let (l?, r?): return l > r
                case (_?, nil): return true
                case (nil, _?): return false
                case (nil, nil): break
                }
            }
            if lhs.songs.count != rhs.songs.count {
                return lhs.songs.count > rhs.songs.count
            }
            let nameOrder = lhs.name.localizedStandardCompare(rhs.name)
            if nameOrder != .orderedSame { return nameOrder == .orderedAscending }
            return lhs.id < rhs.id
        }

        let genresByKey = Dictionary(uniqueKeysWithValues: recentGenres.map { ($0.id, $0) })

        // A transfer can complete one song at a time. Never expand a saved subset
        // back into the full album when shuffling or opening the Downloads shelf.
        let downloadedAlbums = try recentAlbums.compactMap { album -> Album? in
            try checkCancellation()
            if !input.downloadedAlbumIDs.isEmpty {
                let raw = HomeItemIdentity.jellyfinAlbumID(from: album.id)
                if input.downloadedAlbumIDs.contains(album.id) || raw.map(input.downloadedAlbumIDs.contains) == true {
                    return album
                }
            }
            guard savedAlbumIDs.contains(album.id) else { return nil }
            return album.selectingSongs(in: input.downloadedSongIDs)
        }

        var downloadedSongs: [Song] = []
        var seenDownloadedSongIDs = Set<Song.ID>()
        for album in downloadedAlbums {
            try checkCancellation()
            for song in album.songs where seenDownloadedSongIDs.insert(song.id).inserted {
                try checkCancellation()
                downloadedSongs.append(song)
            }
        }

        // Favorites (eligible songs in favoriteSongIDs, deduplicated in library order).
        let favoriteSongs = eligibleSongs.filter { input.favoriteSongIDs.contains($0.id) }

        // Recently Played Sources (local recentSources -> server lastPlayedDate albums -> fallback recentlyPlayedAlbums).
        var artistAlbums: [String: [Album]] = [:]
        if !albumArtists.isEmpty {
            for album in recentAlbums {
                try checkCancellation()
                for key in albumArtists[album.id] ?? [] {
                    artistAlbums[key, default: []].append(album)
                }
            }
        }
        var recentlyPlayedSources: [HomeResolvedSource] = []
        var seenSourceIDs = Set<String>()

        for rawSource in input.recentSources {
            try checkCancellation()
            guard let resolved = resolveSource(
                rawSource,
                eligibleAlbumsByID: eligibleAlbumsByID,
                eligibleSongsByAlbumID: eligibleSongsByAlbumID,
                eligiblePlaylistsByID: eligiblePlaylistsByID,
                favoriteSongs: favoriteSongs,
                downloadedSongs: downloadedSongs,
                genresByKey: genresByKey,
                artistAlbums: artistAlbums,
                artistSongs: artistSongs,
                canonicalArtistNameByKey: canonicalArtistNameByKey,
                syncedArtistIDByName: syncedArtistIDByName
            ) else { continue }

            if seenSourceIDs.insert(resolved.id).inserted {
                recentlyPlayedSources.append(resolved)
            }
        }

        let serverPlayedAlbums = eligibleAlbums
            .filter { albumLastPlayedByID[$0.id] != nil }
            .sorted { lhs, rhs in
                let leftPlayed = albumLastPlayedByID[lhs.id] ?? .distantPast
                let rightPlayed = albumLastPlayedByID[rhs.id] ?? .distantPast
                if leftPlayed != rightPlayed { return leftPlayed > rightPlayed }
                let leftCount = albumMaxPlayCountByID[lhs.id] ?? 0
                let rightCount = albumMaxPlayCountByID[rhs.id] ?? 0
                if leftCount != rightCount { return leftCount > rightCount }
                let titleOrder = lhs.title.localizedStandardCompare(rhs.title)
                if titleOrder != .orderedSame { return titleOrder == .orderedAscending }
                return lhs.id < rhs.id
            }

        for album in serverPlayedAlbums {
            try checkCancellation()
            let canonicalID = "album:\(album.id)"
            guard let songs = eligibleSongsByAlbumID[album.id], !songs.isEmpty,
                  seenSourceIDs.insert(canonicalID).inserted
            else { continue }
            recentlyPlayedSources.append(
                HomeResolvedSource(
                    id: canonicalID,
                    source: .album(album.id),
                    kind: .album(album, eligibleSongs: songs)
                )
            )
        }

        for fallbackAlbum in input.recentlyPlayedAlbums {
            try checkCancellation()
            guard let album = lookupEligibleAlbum(id: fallbackAlbum.id, in: eligibleAlbumsByID),
                  let songs = eligibleSongsByAlbumID[album.id], !songs.isEmpty
            else { continue }
            let canonicalID = "album:\(album.id)"
            guard seenSourceIDs.insert(canonicalID).inserted else { continue }
            recentlyPlayedSources.append(
                HomeResolvedSource(
                    id: canonicalID,
                    source: .album(album.id),
                    kind: .album(album, eligibleSongs: songs)
                )
            )
        }

        let albumDiscovery = try buildAlbumDiscovery(
            input: input,
            recentAlbums: recentAlbums,
            syncedAlbumsByID: syncedAlbumsByID,
            createdDates: albumDateCreatedByID,
            now: now,
            checkCancellation: checkCancellation
        )
        try checkCancellation()

        return HomeFeedSnapshot(
            eligibleAlbums: eligibleAlbums,
            eligibleAlbumsByID: eligibleAlbumsByID,
            eligibleSongs: eligibleSongs,
            recentlyPlayedSources: recentlyPlayedSources,
            recentAlbums: recentAlbums,
            recentPlaylists: recentPlaylists,
            recentGenres: recentGenres,
            downloadedAlbums: downloadedAlbums,
            favoriteSongs: favoriteSongs,
            quickShuffleAll: HomeQuickShufflePlan(kind: .allSongs, songs: eligibleSongs),
            quickShuffleFavorites: HomeQuickShufflePlan(kind: .favorites, songs: favoriteSongs),
            quickShuffleDownloads: HomeQuickShufflePlan(kind: .downloads, songs: downloadedSongs),
            eligibleSongIDs: eligibleSet,
            eligibleSongsByAlbumID: eligibleSongsByAlbumID,
            syncedArtistIDByNormalizedName: syncedArtistIDByName,
            albumDiscovery: albumDiscovery
        )
    }

    // MARK: - Helpers

    private static func isNewerDate(_ candidate: String?, than existing: String?) -> Bool {
        guard let candidateDate = JellyfinDateParser.parse(candidate) else { return false }
        guard let existingDate = JellyfinDateParser.parse(existing) else { return true }
        return candidateDate > existingDate
    }

    private struct AlbumHistory {
        var latest: Date?
        var unplayed = true

        mutating func include(_ track: SyncedTrack) {
            if let date = track.lastPlayedAt { latest = max(latest ?? .distantPast, date) }
            unplayed = unplayed && track.hasExplicitUnplayedHistory && track.playCount == 0 && track.lastPlayedDate == nil
        }
    }

    private static func buildAlbumDiscovery(
        input: HomeFeedInput,
        recentAlbums: [Album],
        syncedAlbumsByID: [String: SyncedAlbum],
        createdDates: [Album.ID: Date],
        now: Date,
        checkCancellation: () throws -> Void
    ) rethrows -> [HomeAlbumDiscoveryChoice: [HomeAlbumDiscoveryCandidate]] {
        var pools: [HomeAlbumDiscoveryChoice: [HomeAlbumDiscoveryCandidate]] = [:]
        pools[.surpriseMe] = recentAlbums.map { HomeAlbumDiscoveryCandidate(album: $0) }
        pools[.recentlyAdded] = Array(recentAlbums.lazy.compactMap { album in
            createdDates[album.id].map { HomeAlbumDiscoveryCandidate(album: album, date: $0) }
        }.prefix(20))

        let rediscoveryCutoff = now.addingTimeInterval(-90 * 24 * 60 * 60)
        let sessionPlays = Set(input.recentlyPlayedAlbums.map(\.id))
        let localPlays = sessionPlays.union(input.recentSources.compactMap { source in
            guard case let .album(id) = source else { return nil }
            return id.hasPrefix(HomeItemIdentity.jellyfinPrefix) ? id : HomeItemIdentity.jellyfinPrefix + id
        })
        var historyByAlbum: [String: AlbumHistory] = [:]
        for track in input.syncedTracksByItemID.values {
            try checkCancellation()
            let id = track.track.albumID
            historyByAlbum[id, default: AlbumHistory()].include(track)
        }
        var libraryAlbumsByID: [Album.ID: Album] = [:]
        for album in input.library.albums where libraryAlbumsByID[album.id] == nil {
            try checkCancellation()
            libraryAlbumsByID[album.id] = album
        }

        for album in recentAlbums {
            try checkCancellation()
            let candidate = HomeAlbumDiscoveryCandidate(album: album)
            let syncedAlbum = lookupSyncedAlbum(for: album, in: syncedAlbumsByID)
            if syncedAlbum?.isFavorite == true {
                pools[.favorites, default: []].append(candidate)
            }

            // Offline and ignored tracks still provide history for an otherwise playable album.
            let visibleTracks = libraryAlbumsByID[album.id]?.tracks ?? album.tracks
            let albumID = HomeItemIdentity.jellyfinAlbumID(from: album.id)
            var history = albumID.flatMap { historyByAlbum[$0] } ?? AlbumHistory()
            for track in visibleTracks {
                try checkCancellation()
                guard let id = track.jellyfinID, let synced = input.syncedTracksByItemID[id] else {
                    history.unplayed = false
                    continue
                }
                if albumID == nil || synced.track.albumID != albumID { history.include(synced) }
            }
            if let latestPlayed = history.latest, latestPlayed <= rediscoveryCutoff, !sessionPlays.contains(album.id) {
                pools[.rediscover, default: []].append(HomeAlbumDiscoveryCandidate(album: album, date: latestPlayed))
            }
            if !localPlays.contains(album.id), !visibleTracks.isEmpty, history.unplayed {
                pools[.neverPlayed, default: []].append(candidate)
            }
        }
        return pools
    }

    private static func lookupSyncedAlbum(for album: Album, in map: [String: SyncedAlbum]) -> SyncedAlbum? {
        if let rawID = HomeItemIdentity.jellyfinAlbumID(from: album.id), let exact = map[rawID] {
            return exact
        }
        return map[album.id]
    }

    private static func lookupSyncedPlaylist(for playlistID: Playlist.ID, in map: [String: SyncedPlaylist]) -> SyncedPlaylist? {
        if let exact = map[playlistID] { return exact }
        if playlistID.hasPrefix(HomeItemIdentity.jellyfinPrefix) {
            return map[String(playlistID.dropFirst(HomeItemIdentity.jellyfinPrefix.count))]
        }
        return nil
    }

    private static func lookupEligibleAlbum(id: String, in map: [Album.ID: Album]) -> Album? {
        let trimmed = id.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        if let exact = map[trimmed] { return exact }
        if !trimmed.hasPrefix(HomeItemIdentity.jellyfinPrefix),
           let prefixed = map[HomeItemIdentity.jellyfinPrefix + trimmed] {
            return prefixed
        }
        if trimmed.hasPrefix(HomeItemIdentity.jellyfinPrefix),
           let unprefixed = map[String(trimmed.dropFirst(HomeItemIdentity.jellyfinPrefix.count))] {
            return unprefixed
        }
        return nil
    }

    private static func lookupEligiblePlaylist(id: String, in map: [Playlist.ID: Playlist]) -> Playlist? {
        let trimmed = id.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        if let exact = map[trimmed] { return exact }
        if trimmed.hasPrefix(HomeItemIdentity.jellyfinPrefix),
           let unprefixed = map[String(trimmed.dropFirst(HomeItemIdentity.jellyfinPrefix.count))] {
            return unprefixed
        }
        return nil
    }

    private static func resolveSource(
        _ source: RecentPlaybackSource,
        eligibleAlbumsByID: [Album.ID: Album],
        eligibleSongsByAlbumID: [Album.ID: [Song]],
        eligiblePlaylistsByID: [Playlist.ID: Playlist],
        favoriteSongs: [Song],
        downloadedSongs: [Song],
        genresByKey: [String: HomeGenre],
        artistAlbums: [String: [Album]],
        artistSongs: [String: [Song]],
        canonicalArtistNameByKey: [String: String],
        syncedArtistIDByName: [String: String]
    ) -> HomeResolvedSource? {
        switch source {
        case .favorites:
            guard !favoriteSongs.isEmpty else { return nil }
            return HomeResolvedSource(id: "favorites", source: source, kind: .favorites(favoriteSongs))
        case .downloads:
            guard !downloadedSongs.isEmpty else { return nil }
            return HomeResolvedSource(id: "downloads", source: source, kind: .downloads(downloadedSongs))
        case let .album(id):
            guard let album = lookupEligibleAlbum(id: id, in: eligibleAlbumsByID),
                  let songs = eligibleSongsByAlbumID[album.id], !songs.isEmpty
            else { return nil }
            return HomeResolvedSource(
                id: "album:\(album.id)",
                source: .album(album.id),
                kind: .album(album, eligibleSongs: songs)
            )

        case let .playlist(id):
            guard let playlist = lookupEligiblePlaylist(id: id, in: eligiblePlaylistsByID),
                  !playlist.songs.isEmpty
            else { return nil }
            return HomeResolvedSource(
                id: "playlist:\(playlist.id)",
                source: .playlist(playlist.id),
                kind: .playlist(playlist)
            )

        case let .genre(name):
            let key = HomeItemIdentity.normalizedKey(name)
            guard !key.isEmpty, let genre = genresByKey[key], !genre.songs.isEmpty else { return nil }
            return HomeResolvedSource(
                id: "genre:\(genre.id)",
                source: .genre(genre.name),
                kind: .genre(genre)
            )

        case let .artist(name):
            let key = HomeItemIdentity.normalizedKey(name)
            guard !key.isEmpty else { return nil }
            guard let matchedSongs = artistSongs[key], let matchedAlbums = artistAlbums[key] else { return nil }
            let displayName = canonicalArtistNameByKey[key]
                ?? matchedAlbums.first?.artist
                ?? matchedSongs.first?.artist
                ?? name.trimmingCharacters(in: .whitespacesAndNewlines)
            return HomeResolvedSource(
                id: "artist:\(key)",
                source: .artist(displayName),
                kind: .artist(
                    name: displayName,
                    albums: matchedAlbums,
                    songs: matchedSongs,
                    syncedArtistID: syncedArtistIDByName[key]
                )
            )
        }
    }
}
