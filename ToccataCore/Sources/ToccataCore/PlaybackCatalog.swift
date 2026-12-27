import Foundation

/// One conversion for Gallery, search, CarPlay and the playback queue. Server IDs
/// survive reordering and resolve against the active account's current metadata.
public struct PlaybackCatalog: Sendable {
    /// Metadata-only refreshes preserve the track revision and all song lookup tables.
    public private(set) var revision = UUID()
    public let trackRevision = UUID()
    public private(set) var library: Library
    public let groups: [JellyfinAlbumGroup]
    public let tracksBySongID: [Song.ID: JellyfinTrack]
    public let songsByItemID: [JellyfinTrack.ID: Song]
    public let favorites: Set<Song.ID>
    public let syncedTracksByItemID: [JellyfinTrack.ID: SyncedTrack]
    public private(set) var albumCollections: [LibraryAlbumCollection]
    public private(set) var browseMetadata: BrowseMetadataSnapshot

    public init(tracks: [SyncedTrack], playlists: [SyncedPlaylist], collections: [SyncedAlbumCollection] = [],
                albums syncedAlbums: [SyncedAlbum] = [], artists: [SyncedArtist] = []) {
        let albumMetadata = Dictionary(syncedAlbums.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        let groups = JellyfinAlbumGroup.group(tracks.map(\.track), albums: syncedAlbums).map { group in
            let ordered = AlbumPresentationBuilder.orderTracks(group.tracks)
            let year = MetadataDateFormatter.validatedYear(albumMetadata[group.id]?.productionYear)
                ?? ordered.lazy.compactMap { MetadataDateFormatter.validatedYear($0.productionYear) }.first
            return JellyfinAlbumGroup(
                id: group.id, title: group.title, artist: group.artist,
                year: year.map(String.init) ?? "", tracks: ordered
            )
        }
        var bySong: [Song.ID: JellyfinTrack] = [:]
        var byItem: [JellyfinTrack.ID: Song] = [:]
        let albums = groups.map { group in
            let (album, sources) = group.makeAlbumAndTrackMap()
            bySong.merge(sources, uniquingKeysWith: { first, _ in first })
            for (song, track) in zip(album.songs, group.tracks) { byItem[track.id] = song }
            return album
        }
        let lists = Self.resolve(playlists, using: byItem)
        self.library = Library(albums: albums, playlists: lists)
        albumCollections = Self.resolve(collections, groups: groups, albums: albums)
        self.groups = groups
        self.tracksBySongID = bySong
        self.songsByItemID = byItem
        self.syncedTracksByItemID = Dictionary(tracks.lazy.map { ($0.id, $0) }, uniquingKeysWith: { $0.playCount >= $1.playCount ? $0 : $1 })
        self.favorites = Set(tracks.compactMap { $0.isFavorite ? byItem[$0.id]?.id : nil })
        browseMetadata = BrowseMetadataSnapshot(
            syncedTracksByItemID: syncedTracksByItemID, cachedAlbums: syncedAlbums,
            cachedArtists: artists, cachedPlaylists: playlists, favoriteSongIDs: favorites
        )
    }

    private static func resolve(_ playlists: [SyncedPlaylist], using songs: [String: Song]) -> [Playlist] {
        playlists.map { playlist in
            Playlist(id: playlist.id, title: playlist.title, songs: playlist.trackIDs.compactMap { songs[$0] })
        }
    }

    private static func resolve(_ collections: [SyncedAlbumCollection], groups: [JellyfinAlbumGroup],
                                albums: [Album]) -> [LibraryAlbumCollection] {
        guard !collections.isEmpty else { return [] }
        let byAlbum = Dictionary(uniqueKeysWithValues: zip(groups.map(\.id), albums))
        return collections.compactMap { collection in
            let members = collection.albumIDs.compactMap { byAlbum[$0] }
            guard !members.isEmpty else { return nil }
            return LibraryAlbumCollection(id: collection.id, title: collection.title, albums: members)
        }
    }

    /// The caller has verified that album titles, artists and years embedded in songs are unchanged.
    func updatingMetadata(albums: [SyncedAlbum]?, artists: [SyncedArtist]?, playlists: [SyncedPlaylist]?,
                          collections: [SyncedAlbumCollection]?) -> PlaybackCatalog {
        guard albums != nil || artists != nil || playlists != nil || collections != nil else { return self }
        var result = self
        result.revision = UUID()
        if let playlists {
            result.library = library.replacingPlaylists(Self.resolve(playlists, using: songsByItemID))
        }
        if let collections {
            result.albumCollections = Self.resolve(collections, groups: groups, albums: library.albums)
        }
        result.browseMetadata.update(albums: albums, artists: artists, playlists: playlists)
        return result
    }

    /// Use the current Jellyfin user's listening counts. Keep library order
    /// for ties, including tracks the listener has never played.
    public func topSongs(by artist: String, limit: Int = 10, eligibleSongIDs: Set<Song.ID>? = nil) -> [Song] {
        guard limit > 0 else { return [] }
        return library.songs.filter {
            eligibleSongIDs?.contains($0.id) != false && $0.artist.localizedCaseInsensitiveCompare(artist) == .orderedSame
        }
            .sorted { playCount(for: $0) > playCount(for: $1) }
            .prefix(limit).map { $0 }
    }

    private func playCount(for song: Song) -> Int {
        song.track.jellyfinID.flatMap { syncedTracksByItemID[$0]?.playCount } ?? 0
    }
}
