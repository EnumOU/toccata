import Foundation

/// An album restricted to its exact downloaded tracks, retaining total track count
/// so the UI can distinguish complete vs. partially downloaded albums.
public struct OfflineAlbumItem: Identifiable, Hashable, Sendable {
    public let id: Album.ID
    public let album: Album
    public let downloadedTrackCount: Int
    public let totalTrackCount: Int
    /// Raw IDs from the full album, including pending and failed transfers.
    public let removalItemIDs: [String]

    public var isComplete: Bool {
        totalTrackCount > 0 && downloadedTrackCount >= totalTrackCount
    }

    public var isPartial: Bool {
        downloadedTrackCount > 0 && downloadedTrackCount < totalTrackCount
    }

    public init(
        album: Album,
        downloadedTrackCount: Int,
        totalTrackCount: Int,
        removalItemIDs: [String]? = nil
    ) {
        self.id = album.id
        self.album = album
        self.downloadedTrackCount = downloadedTrackCount
        self.totalTrackCount = totalTrackCount
        self.removalItemIDs = removalItemIDs ?? album.tracks.compactMap(\.jellyfinID)
    }
}

/// A playlist restricted to its exact downloaded song occurrences while preserving
/// original playlist order and intentional duplicate entries.
public struct OfflinePlaylistItem: Identifiable, Hashable, Sendable {
    public let id: Playlist.ID
    public let browseItem: BrowsePlaylistItem
    public let downloadedOccurrenceCount: Int
    public let totalOccurrenceCount: Int
    public let originalOccurrenceIndices: [Int]

    public var playlist: Playlist { browseItem.playlist }

    public var isComplete: Bool {
        totalOccurrenceCount > 0 && downloadedOccurrenceCount >= totalOccurrenceCount
    }

    public var isPartial: Bool {
        downloadedOccurrenceCount > 0 && downloadedOccurrenceCount < totalOccurrenceCount
    }

    public init(
        browseItem: BrowsePlaylistItem,
        downloadedOccurrenceCount: Int,
        totalOccurrenceCount: Int,
        originalOccurrenceIndices: [Int]? = nil
    ) {
        self.id = browseItem.id
        self.browseItem = browseItem
        self.downloadedOccurrenceCount = downloadedOccurrenceCount
        self.totalOccurrenceCount = totalOccurrenceCount
        if let originalOccurrenceIndices, originalOccurrenceIndices.count == browseItem.playlist.songs.count {
            self.originalOccurrenceIndices = originalOccurrenceIndices
        } else {
            self.originalOccurrenceIndices = Array(browseItem.playlist.songs.indices)
        }
    }
}

/// Value-type snapshot of downloaded music filtered from a `Library` by exact `Set<Song.ID>`.
public struct OfflineLibrarySnapshot: Sendable {
    public let library: Library
    public let downloadedSongIDs: Set<Song.ID>
    public let albumItemsByID: [Album.ID: OfflineAlbumItem]
    public let playlistTotalCountsByID: [Playlist.ID: Int]
    public let playlistOccurrenceIndicesByID: [Playlist.ID: [Int]]
    public let artistCount: Int

    public var songCount: Int { library.songs.count }
    public var albumCount: Int { library.albums.count }
    public var playlistCount: Int { library.playlists.count }
    public var isEmpty: Bool { library.songs.isEmpty && library.playlists.isEmpty }

    public static let empty = OfflineLibrarySnapshot(
        library: Library(albums: [], playlists: []),
        downloadedSongIDs: [],
        albumItemsByID: [:],
        playlistTotalCountsByID: [:],
        artistCount: 0
    )

    public init(
        library: Library,
        downloadedSongIDs: Set<Song.ID>,
        albumItemsByID: [Album.ID: OfflineAlbumItem],
        playlistTotalCountsByID: [Playlist.ID: Int],
        artistCount: Int,
        playlistOccurrenceIndicesByID: [Playlist.ID: [Int]] = [:]
    ) {
        self.library = library
        self.downloadedSongIDs = downloadedSongIDs
        self.albumItemsByID = albumItemsByID
        self.playlistTotalCountsByID = playlistTotalCountsByID
        self.artistCount = artistCount
        self.playlistOccurrenceIndicesByID = playlistOccurrenceIndicesByID
    }
}

/// Pure, off-main-actor-safe offline library projection, sorting, indexing, and play-request engine.
///
/// Guarantees:
/// - Exact partial membership: only songs whose `Song.ID` is in `downloadedSongIDs` appear
///   in offline albums, artists, songs, and playlists, and only those songs can enter playback queues.
/// - Intentional duplicates preserved: playlists filter occurrence-by-occurrence so repeated
///   tracks keep their exact count and relative ordering.
/// - Delegates sorting, A–Z indexing, and `BrowsePlayRequest` creation to shared `BrowseEngine` APIs.
public enum OfflineLibraryEngine: Sendable {

    private static func downloadedArtistMetadata(_ metadata: BrowseMetadataSnapshot) -> BrowseMetadataSnapshot {
        var metadata = metadata
        metadata.includeUnattachedArtists = false
        return metadata
    }

    @concurrent public static func project(
        from library: Library, downloadedSongIDs: Set<Song.ID>, metadata: BrowseMetadataSnapshot
    ) async -> OfflineLibrarySnapshot {
        snapshot(from: library, downloadedSongIDs: downloadedSongIDs, metadata: metadata)
    }

    /// Builds an offline-only library snapshot from the full synced `library` and `downloadedSongIDs`.
    public static func snapshot(
        from library: Library,
        downloadedSongIDs: Set<Song.ID>,
        metadata: BrowseMetadataSnapshot = .empty
    ) -> OfflineLibrarySnapshot {
        guard !downloadedSongIDs.isEmpty else {
            return .empty
        }

        var filteredAlbums: [Album] = []
        var albumItemsByID: [Album.ID: OfflineAlbumItem] = [:]
        var filteredSongsByID: [Song.ID: Song] = [:]

        let rawIDs = Set(downloadedSongIDs.compactMap { $0.hasPrefix("jf:") ? String($0.dropFirst(3)) : nil })
        for album in library.albums {
            let downloadedTracks = album.tracks.filter { track in
                if let rawID = track.jellyfinID { return rawIDs.contains(rawID) }
                return downloadedSongIDs.contains(Song(album: album, track: track).id)
            }
            guard !downloadedTracks.isEmpty else { continue }

            let offlineAlbum = Album(
                id: album.id,
                artist: album.artist,
                title: album.title,
                year: album.year,
                tracks: downloadedTracks
            )
            filteredAlbums.append(offlineAlbum)
            albumItemsByID[offlineAlbum.id] = OfflineAlbumItem(
                album: offlineAlbum,
                downloadedTrackCount: downloadedTracks.count,
                totalTrackCount: album.tracks.count,
                removalItemIDs: album.tracks.compactMap(\.jellyfinID)
            )
            for song in offlineAlbum.songs {
                filteredSongsByID[song.id] = song
            }
        }

        // Preserve exact playlist order and intentional duplicate occurrences.
        var filteredPlaylists: [Playlist] = []
        var playlistTotalCountsByID: [Playlist.ID: Int] = [:]
        var playlistOccurrenceIndicesByID: [Playlist.ID: [Int]] = [:]

        for playlist in library.playlists {
            let downloadedIndices = playlist.songs.indices.filter { downloadedSongIDs.contains(playlist.songs[$0].id) }
            guard !downloadedIndices.isEmpty else { continue }
            let downloadedOccurrences = downloadedIndices.map { index in
                let song = playlist.songs[index]
                return filteredSongsByID[song.id] ?? song
            }
            playlistOccurrenceIndicesByID[playlist.id] = downloadedIndices
            filteredPlaylists.append(
                Playlist(
                    id: playlist.id,
                    title: playlist.title,
                    songs: downloadedOccurrences
                )
            )
            playlistTotalCountsByID[playlist.id] = playlist.songs.count
        }

        let offlineLibrary = Library(albums: filteredAlbums, playlists: filteredPlaylists)
        let artistCount = BrowseEngine.artists(
            in: offlineLibrary,
            metadata: downloadedArtistMetadata(metadata),
            sort: .name,
            direction: .ascending
        ).count

        return OfflineLibrarySnapshot(
            library: offlineLibrary,
            downloadedSongIDs: downloadedSongIDs,
            albumItemsByID: albumItemsByID,
            playlistTotalCountsByID: playlistTotalCountsByID,
            artistCount: artistCount,
            playlistOccurrenceIndicesByID: playlistOccurrenceIndicesByID
        )
    }

    // MARK: - Browsing & Sorting

    public static func albums(
        in snapshot: OfflineLibrarySnapshot,
        sort: BrowseAlbumSort = .title,
        direction: BrowseSortDirection? = nil,
        metadata: BrowseMetadataSnapshot = .empty
    ) -> [OfflineAlbumItem] {
        indexedAlbums(in: snapshot, sort: sort, direction: direction, metadata: metadata).items
    }

    public static func indexedAlbums(
        in snapshot: OfflineLibrarySnapshot,
        sort: BrowseAlbumSort = .title,
        direction: BrowseSortDirection? = nil,
        metadata: BrowseMetadataSnapshot = .empty
    ) -> BrowseIndexedList<OfflineAlbumItem> {
        let sorted = BrowseEngine.indexedAlbums(
            snapshot.library.albums,
            by: sort,
            direction: direction,
            metadata: metadata
        )
        return sorted.map { album in
            snapshot.albumItemsByID[album.id] ?? OfflineAlbumItem(
                album: album,
                downloadedTrackCount: album.tracks.count,
                totalTrackCount: album.tracks.count
            )
        }
    }

    public static func artists(
        in snapshot: OfflineLibrarySnapshot,
        sort: BrowseArtistSort = .name,
        direction: BrowseSortDirection? = nil,
        metadata: BrowseMetadataSnapshot = .empty,
        topTrackLimit: Int = 10
    ) -> [BrowseArtistItem] {
        BrowseEngine.artists(
            in: snapshot.library,
            metadata: downloadedArtistMetadata(metadata),
            sort: sort,
            direction: direction,
            topTrackLimit: topTrackLimit
        )
    }

    public static func indexedArtists(
        in snapshot: OfflineLibrarySnapshot,
        sort: BrowseArtistSort = .name,
        direction: BrowseSortDirection? = nil,
        metadata: BrowseMetadataSnapshot = .empty,
        topTrackLimit: Int = 10
    ) -> BrowseIndexedList<BrowseArtistItem> {
        BrowseEngine.indexedArtists(
            in: snapshot.library,
            metadata: downloadedArtistMetadata(metadata),
            sort: sort,
            direction: direction,
            topTrackLimit: topTrackLimit
        )
    }

    public static func songs(
        in snapshot: OfflineLibrarySnapshot,
        sort: BrowseSongSort = .title,
        direction: BrowseSortDirection? = nil,
        metadata: BrowseMetadataSnapshot = .empty
    ) -> [BrowseSongItem] {
        BrowseEngine.sortSongs(
            snapshot.library.songs,
            by: sort,
            direction: direction,
            metadata: metadata
        )
    }

    public static func indexedSongs(
        in snapshot: OfflineLibrarySnapshot,
        sort: BrowseSongSort = .title,
        direction: BrowseSortDirection? = nil,
        metadata: BrowseMetadataSnapshot = .empty
    ) -> BrowseIndexedList<BrowseSongItem> {
        BrowseEngine.indexedSongs(
            snapshot.library.songs,
            by: sort,
            direction: direction,
            metadata: metadata
        )
    }

    public static func playlists(
        in snapshot: OfflineLibrarySnapshot,
        sort: BrowsePlaylistSort = .name,
        direction: BrowseSortDirection? = nil,
        metadata: BrowseMetadataSnapshot = .empty
    ) -> [OfflinePlaylistItem] {
        let browseItems = BrowseEngine.playlists(
            in: snapshot.library,
            metadata: metadata,
            sort: sort,
            direction: direction
        )
        return browseItems.map { item in
            OfflinePlaylistItem(
                browseItem: item,
                downloadedOccurrenceCount: item.playlist.songs.count,
                totalOccurrenceCount: snapshot.playlistTotalCountsByID[item.id] ?? item.playlist.songs.count,
                originalOccurrenceIndices: snapshot.playlistOccurrenceIndicesByID[item.id]
            )
        }
    }

    public static func playlistTracks(
        for playlist: Playlist,
        sort: BrowsePlaylistTrackSort = .playlistOrder,
        direction: BrowseSortDirection? = nil,
        metadata: BrowseMetadataSnapshot = .empty
    ) -> [BrowseSongItem] {
        BrowseEngine.sortPlaylistTracks(
            playlist,
            by: sort,
            direction: direction,
            metadata: metadata
        )
    }

    public static func playlistTracks(
        for item: OfflinePlaylistItem,
        sort: BrowsePlaylistTrackSort = .playlistOrder,
        direction: BrowseSortDirection? = nil,
        metadata: BrowseMetadataSnapshot = .empty
    ) -> [BrowseSongItem] {
        playlistTracks(for: item.playlist, sort: sort, direction: direction, metadata: metadata).map { track in
            BrowseSongItem(
                originalIndex: item.originalOccurrenceIndices[track.originalIndex],
                displayedIndex: track.displayedIndex,
                song: track.song,
                sortName: track.sortName,
                playCount: track.playCount,
                releaseDate: track.releaseDate,
                releaseYear: track.releaseYear,
                lastPlayedDate: track.lastPlayedDate,
                dateCreated: track.dateCreated,
                genres: track.genres,
                isFavorite: track.isFavorite,
                discNumber: track.discNumber
            )
        }
    }

    // MARK: - Playback Requests

    public static func playAllRequest(
        in snapshot: OfflineLibrarySnapshot,
        shuffled: Bool = false
    ) -> BrowsePlayRequest? {
        let songs = snapshot.library.songs
        guard !songs.isEmpty else { return nil }
        return BrowsePlayRequest(songs: songs, startIndex: 0, shuffled: shuffled, source: .downloads)
    }

    public static func playAlbumRequest(
        _ album: Album,
        startingAt index: Int = 0,
        shuffled: Bool = false
    ) -> BrowsePlayRequest? {
        let songs = album.songs
        guard !songs.isEmpty else { return nil }
        let clamped = songs.indices.contains(index) ? index : 0
        return BrowsePlayRequest(
            songs: songs,
            startIndex: clamped,
            shuffled: shuffled,
            source: .album(album.id)
        )
    }

    public static func playArtistRequest(
        _ artist: BrowseArtistItem,
        startingAt index: Int = 0,
        shuffled: Bool = false
    ) -> BrowsePlayRequest? {
        let songs = artist.songs
        guard !songs.isEmpty else { return nil }
        let clamped = songs.indices.contains(index) ? index : 0
        return BrowsePlayRequest(
            songs: songs,
            startIndex: clamped,
            shuffled: shuffled,
            source: .artist(artist.name)
        )
    }

    public static func playPlaylistRequest(
        items: [BrowseSongItem],
        playlistID: Playlist.ID,
        startingAt displayedIndex: Int = 0,
        shuffled: Bool = false
    ) -> BrowsePlayRequest? {
        BrowseEngine.playRequest(
            for: items,
            startingAt: displayedIndex,
            shuffled: shuffled,
            source: .playlist(playlistID)
        )
    }

    public static func playSongsRequest(
        items: [BrowseSongItem],
        startingAt displayedIndex: Int = 0,
        shuffled: Bool = false,
        source: RecentPlaybackSource? = .downloads
    ) -> BrowsePlayRequest? {
        BrowseEngine.playRequest(
            for: items,
            startingAt: displayedIndex,
            shuffled: shuffled,
            source: source
        )
    }
}
