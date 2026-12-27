import Foundation

/// Pure, deterministic visibility filter combining device-only `LibraryPreferences`,
/// Jellyfin multi-library `LibraryMembershipSnapshot`, and `LibraryFavoritesOverlay`.
///
/// Safe to evaluate off the main actor across Gallery Browse, Home, Search,
/// Shuffle All, Instant Mix, and CarPlay.
public struct LibraryVisibilityFilter: Equatable, Sendable {
    public let preferences: LibraryPreferences
    public let membership: LibraryMembershipSnapshot
    public let favoritesOverlay: LibraryFavoritesOverlay

    /// Precomputed raw Jellyfin Audio item IDs excluded by disabled music libraries.
    public let excludedLibraryItemIDs: Set<String>
    /// Precomputed ignored `Song.ID` values.
    public let ignoredSongIDs: Set<Song.ID>
    /// Precomputed ignored raw Jellyfin Audio item IDs.
    public let ignoredJellyfinItemIDs: Set<String>

    public static let passthrough = LibraryVisibilityFilter()

    public init(
        preferences: LibraryPreferences = .default,
        membership: LibraryMembershipSnapshot = .empty,
        favoritesOverlay: LibraryFavoritesOverlay = .empty
    ) {
        self.preferences = preferences
        self.membership = membership
        self.favoritesOverlay = favoritesOverlay
        self.excludedLibraryItemIDs = membership.excludedItemIDs(disabledLibraryIDs: preferences.disabledLibraryIDs)
        self.ignoredSongIDs = preferences.ignoredSongIDs
        self.ignoredJellyfinItemIDs = preferences.ignoredJellyfinItemIDs
    }

    // MARK: - Song Eligibility & Excluded IDs

    /// Returns `true` when `song` is hidden either because it is explicitly ignored or
    /// because it belongs exclusively to disabled Jellyfin music libraries.
    public func isSongExcluded(_ song: Song) -> Bool {
        if ignoredSongIDs.contains(song.id) {
            return true
        }
        if let itemID = song.track.jellyfinID {
            if ignoredJellyfinItemIDs.contains(itemID) || excludedLibraryItemIDs.contains(itemID) {
                return true
            }
        }
        return false
    }

    public func isSongEligible(_ song: Song) -> Bool {
        !isSongExcluded(song)
    }

    /// Gallery `Song.ID` values excluded by disabled Jellyfin music libraries.
    public func excludedLibrarySongIDs(catalog: PlaybackCatalog? = nil) -> Set<Song.ID> {
        LibraryMembershipSnapshot.songIDs(for: excludedLibraryItemIDs, catalog: catalog)
    }

    /// Combined Gallery `Song.ID` values excluded by either ignored tracks or disabled libraries.
    public func excludedSongIDs(catalog: PlaybackCatalog? = nil) -> Set<Song.ID> {
        ignoredSongIDs.union(excludedLibrarySongIDs(catalog: catalog))
    }

    /// Eligible `Song.ID` values within `library` (for Home, Instant Mix, Shuffle All, and CarPlay).
    public func eligibleSongIDs(in library: Library) -> Set<Song.ID> {
        var eligible = Set<Song.ID>()
        eligible.reserveCapacity(library.songs.count)
        for song in library.songs where isSongEligible(song) {
            eligible.insert(song.id)
        }
        return eligible
    }

    // MARK: - Pure Collection Filters

    /// Filters songs while preserving order and intentional duplicate occurrences.
    public func filterSongs(_ songs: [Song]) -> [Song] {
        guard !ignoredSongIDs.isEmpty || !ignoredJellyfinItemIDs.isEmpty || !excludedLibraryItemIDs.isEmpty else {
            return songs
        }
        return songs.filter { isSongEligible($0) }
    }

    /// Filters tracks within each album and drops albums that have no remaining eligible tracks.
    public func filterAlbums(_ albums: [Album]) -> [Album] {
        guard !ignoredSongIDs.isEmpty || !ignoredJellyfinItemIDs.isEmpty || !excludedLibraryItemIDs.isEmpty else {
            return albums
        }
        return albums.compactMap { album in
            let remainingTracks = album.tracks.filter { track in
                isSongEligible(Song(album: album, track: track))
            }
            guard !remainingTracks.isEmpty else { return nil }
            if remainingTracks.count == album.tracks.count {
                return album
            }
            return Album(
                id: album.id,
                artist: album.artist,
                title: album.title,
                year: album.year,
                tracks: remainingTracks
            )
        }
    }

    /// Filters excluded songs from every playlist while preserving order and duplicate entries,
    /// and hides empty playlists when `preferences.hideEmptyPlaylists` is enabled.
    public func filterPlaylists(_ playlists: [Playlist]) -> [Playlist] {
        playlists.compactMap { playlist in
            let filteredSongs = filterSongs(playlist.songs)
            if preferences.hideEmptyPlaylists && filteredSongs.isEmpty {
                return nil
            }
            if filteredSongs.count == playlist.songs.count {
                return playlist
            }
            return Playlist(id: playlist.id, title: playlist.title, songs: filteredSongs)
        }
    }

    /// Filters `BrowsePlaylistItem` lists using the same exclusion and `hideEmptyPlaylists` rules.
    public func filterBrowsePlaylists(_ playlists: [BrowsePlaylistItem]) -> [BrowsePlaylistItem] {
        playlists.compactMap { item in
            let filteredSongs = filterSongs(item.playlist.songs)
            if preferences.hideEmptyPlaylists && filteredSongs.isEmpty {
                return nil
            }
            let updatedPlaylist = filteredSongs.count == item.playlist.songs.count
                ? item.playlist
                : Playlist(id: item.playlist.id, title: item.playlist.title, songs: filteredSongs)
            let duration = filteredSongs.reduce(0.0) { $0 + $1.duration }
            let isFav: Bool
            if let rawID = HomeItemIdentity.rawJellyfinID(from: updatedPlaylist.id),
               let override = favoritesOverlay.playlistFavoritesByID[rawID] {
                isFav = override
            } else {
                isFav = item.isFavorite
            }
            return BrowsePlaylistItem(
                playlist: updatedPlaylist,
                sortName: item.sortName,
                totalDuration: duration > 0 ? duration : (filteredSongs.isEmpty ? 0 : item.totalDuration),
                playCount: item.playCount,
                lastPlayedDate: item.lastPlayedDate,
                dateCreated: item.dateCreated,
                isFavorite: isFav
            )
        }
    }

    /// Returns `true` when `artist` owns at least one eligible album (as album artist, not merely
    /// as a featured track artist on another artist's album or compilation).
    public func hasQualifyingAlbum(
        for artist: BrowseArtistItem,
        metadata: BrowseMetadataSnapshot = .empty
    ) -> Bool {
        hasQualifyingAlbum(for: artist, albums: filterAlbums(artist.albums), metadata: metadata)
    }

    private func hasQualifyingAlbum(
        for artist: BrowseArtistItem, albums eligibleAlbums: [Album], metadata: BrowseMetadataSnapshot
    ) -> Bool {
        guard !eligibleAlbums.isEmpty else { return false }

        let artistKey = BrowseMetadataSnapshot.normalizedKey(artist.name)
        let syncedArtist = metadata.syncedArtist(named: artist.name)

        return eligibleAlbums.contains { album in
            if BrowseMetadataSnapshot.normalizedKey(album.artist) == artistKey {
                return true
            }
            if let syncedArtist, let syncedAlbum = metadata.syncedAlbum(for: album) {
                if let albumArtistID = syncedAlbum.artistID,
                   JellyfinIdentity.matches(albumArtistID, syncedArtist.id) {
                    return true
                }
                if BrowseMetadataSnapshot.normalizedKey(syncedAlbum.artistName) == artistKey {
                    return true
                }
            }
            return false
        }
    }

    /// Filters `BrowseArtistItem` entries for track/library exclusions and, when
    /// `preferences.hideArtistsWithoutAlbums` is enabled, hides artists with no qualifying albums.
    public func filterArtists(
        _ artists: [BrowseArtistItem],
        metadata: BrowseMetadataSnapshot = .empty
    ) -> [BrowseArtistItem] {
        let hasSongExclusions = !ignoredSongIDs.isEmpty
            || !ignoredJellyfinItemIDs.isEmpty
            || !excludedLibraryItemIDs.isEmpty

        return artists.compactMap { artist in
            let filteredAlbums = filterAlbums(artist.albums)
            let filteredSongs = filterSongs(artist.songs)
            let filteredTop = filterSongs(artist.topSongs)

            if hasSongExclusions && (!artist.albums.isEmpty || !artist.songs.isEmpty)
                && filteredAlbums.isEmpty && filteredSongs.isEmpty {
                return nil
            }
            if preferences.hideArtistsWithoutAlbums && !hasQualifyingAlbum(for: artist, albums: filteredAlbums, metadata: metadata) {
                return nil
            }

            let isFav: Bool
            if let synced = metadata.syncedArtist(named: artist.name),
               let override = favoritesOverlay.artistFavoritesByID[synced.id] {
                isFav = override
            } else {
                isFav = artist.isFavorite
            }

            return BrowseArtistItem(
                id: artist.id,
                name: artist.name,
                sortName: artist.sortName,
                albums: filteredAlbums,
                songs: filteredSongs,
                topSongs: filteredTop,
                genres: artist.genres,
                playCount: artist.playCount,
                lastPlayedDate: artist.lastPlayedDate,
                dateCreated: artist.dateCreated,
                isFavorite: isFav
            )
        }
    }

    /// Filters album collections, dropping excluded tracks from member albums and removing empty collections.
    public func filterCollections(_ collections: [LibraryAlbumCollection]) -> [LibraryAlbumCollection] {
        collections.compactMap { collection in
            let remainingAlbums = filterAlbums(collection.albums)
            guard !remainingAlbums.isEmpty else { return nil }
            return LibraryAlbumCollection(
                id: collection.id,
                title: collection.title,
                albums: remainingAlbums
            )
        }
    }

    /// Filters a `Library` value for ignored tracks, disabled libraries, and `hideEmptyPlaylists`.
    public func filterLibrary(_ library: Library) -> Library {
        Library(
            albums: filterAlbums(library.albums),
            playlists: filterPlaylists(library.playlists)
        )
    }

    /// Applies favorite overrides for songs, albums, artists, and playlists to a `BrowseMetadataSnapshot`.
    public func applyFavorites(to metadata: BrowseMetadataSnapshot) -> BrowseMetadataSnapshot {
        favoritesOverlay.applying(to: metadata)
    }

    /// Filters a `BrowseFavoritesSnapshot` using all active exclusion and hide-empty rules.
    public func filterFavorites(
        _ snapshot: BrowseFavoritesSnapshot,
        metadata: BrowseMetadataSnapshot = .empty
    ) -> BrowseFavoritesSnapshot {
        let updatedMetadata = applyFavorites(to: metadata)
        return BrowseFavoritesSnapshot(
            songs: filterSongs(snapshot.songs),
            albums: filterAlbums(snapshot.albums),
            artists: filterArtists(snapshot.artists, metadata: updatedMetadata),
            playlists: filterBrowsePlaylists(snapshot.playlists)
        )
    }

    // MARK: - Complete Catalog Projection

    /// Produces a cohesive filtered projection of a `PlaybackCatalog` ready for `MusicModel`,
    /// Gallery Browse, Home, Search, automatic queues, and CarPlay.
    public func project(catalog: PlaybackCatalog) -> LibraryVisibilityProjection {
        let filteredLibrary = filterLibrary(catalog.library)
        let filteredCollections = filterCollections(catalog.albumCollections)
        var updatedMetadata = applyFavorites(to: catalog.browseMetadata)
        if filteredLibrary.songs.count != catalog.library.songs.count,
           !updatedMetadata.syncedArtistsByKey.isEmpty {
            // Keep artists that were already unattached. Exclude only the artists
            // whose entire visible catalog disappeared when tracks were filtered.
            func artistKeys(in library: Library) -> Set<String> {
                var keys = Set(library.artists.map(BrowseMetadataSnapshot.normalizedKey))
                keys.formUnion(library.songs.lazy.map { BrowseMetadataSnapshot.normalizedKey($0.artist) })
                return keys
            }
            let excludedArtistKeys = artistKeys(in: catalog.library).subtracting(artistKeys(in: filteredLibrary))
            if !excludedArtistKeys.isEmpty {
                let visibleArtists = updatedMetadata.syncedArtistsByKey.filter { !excludedArtistKeys.contains($0.key) }
                updatedMetadata = BrowseMetadataSnapshot(
                    syncedTracksByItemID: updatedMetadata.syncedTracksByItemID,
                    cachedAlbums: Array(updatedMetadata.syncedAlbumsByID.values),
                    cachedArtists: Array(visibleArtists.values),
                    cachedPlaylists: Array(updatedMetadata.syncedPlaylistsByID.values),
                    favoriteSongIDs: updatedMetadata.favoriteSongIDs
                )
            }
        }
        updatedMetadata.hideArtistsWithoutAlbums = preferences.hideArtistsWithoutAlbums
        updatedMetadata.includeUnattachedArtists = true

        let rawExcludedLibrarySongIDs = excludedLibrarySongIDs(catalog: catalog)
        let rawExcludedSongIDs = ignoredSongIDs.union(rawExcludedLibrarySongIDs)
        let eligibleSongs = filteredLibrary.songs
        let eligibleIDs = Set(eligibleSongs.map(\.id))

        let allFavoriteSongIDs = updatedMetadata.favoriteSongIDs
        let eligibleFavoriteSongIDs = allFavoriteSongIDs.intersection(eligibleIDs)

        return LibraryVisibilityProjection(
            library: filteredLibrary,
            albumCollections: filteredCollections,
            browseMetadata: updatedMetadata,
            ignoredSongIDs: ignoredSongIDs,
            excludedLibrarySongIDs: rawExcludedLibrarySongIDs,
            excludedSongIDs: rawExcludedSongIDs,
            eligibleSongIDs: eligibleIDs,
            eligibleSongs: eligibleSongs,
            favoriteSongIDs: eligibleFavoriteSongIDs,
            allFavoriteSongIDs: allFavoriteSongIDs
        )
    }
}

/// Complete, pure visibility projection derived from a `PlaybackCatalog` and `LibraryVisibilityFilter`.
public struct LibraryVisibilityProjection: Sendable {
    public let library: Library
    public let albumCollections: [LibraryAlbumCollection]
    public let browseMetadata: BrowseMetadataSnapshot
    public let ignoredSongIDs: Set<Song.ID>
    public let excludedLibrarySongIDs: Set<Song.ID>
    public let excludedSongIDs: Set<Song.ID>
    public let eligibleSongIDs: Set<Song.ID>
    public let eligibleSongs: [Song]
    /// Eligible favorite `Song.ID`s (after applying ignored tracks and disabled libraries).
    public let favoriteSongIDs: Set<Song.ID>
    /// Full favorite `Song.ID`s (including tracks currently excluded, so restoring preserves favorite status).
    public let allFavoriteSongIDs: Set<Song.ID>

    public init(
        library: Library,
        albumCollections: [LibraryAlbumCollection],
        browseMetadata: BrowseMetadataSnapshot,
        ignoredSongIDs: Set<Song.ID>,
        excludedLibrarySongIDs: Set<Song.ID>,
        excludedSongIDs: Set<Song.ID>,
        eligibleSongIDs: Set<Song.ID>,
        eligibleSongs: [Song],
        favoriteSongIDs: Set<Song.ID>,
        allFavoriteSongIDs: Set<Song.ID>
    ) {
        self.library = library
        self.albumCollections = albumCollections
        self.browseMetadata = browseMetadata
        self.ignoredSongIDs = ignoredSongIDs
        self.excludedLibrarySongIDs = excludedLibrarySongIDs
        self.excludedSongIDs = excludedSongIDs
        self.eligibleSongIDs = eligibleSongIDs
        self.eligibleSongs = eligibleSongs
        self.favoriteSongIDs = favoriteSongIDs
        self.allFavoriteSongIDs = allFavoriteSongIDs
    }
}
