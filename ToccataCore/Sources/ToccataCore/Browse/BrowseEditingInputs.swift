import Foundation

/// Capture only edit state. The visible library and the lookup tables are already versioned.
public struct PlaylistBrowseInput: Equatable, Sendable {
    let snapshots: [String: ServerPlaylistSnapshot]
    let server: [ServerPlaylistMetadata]
    let deleted: Set<String>

    public init(snapshots: [String: ServerPlaylistSnapshot], server: [ServerPlaylistMetadata], deleted: Set<String>) {
        self.snapshots = snapshots
        self.server = server
        self.deleted = deleted
    }

    public func mergedPlaylists(syncedPlaylists: [Playlist], songsByItemID: [String: Song]) -> [Playlist] {
        let titles = Dictionary(server.map { (JellyfinIdentity.normalize($0.id), $0.name) }, uniquingKeysWith: { first, _ in first })
        let byKey = Dictionary(snapshots.map { (JellyfinIdentity.normalize($0.key), $0.value) }, uniquingKeysWith: { first, _ in first })
        var seen = Set(deleted.map(JellyfinIdentity.normalize))
        var result: [Playlist] = []
        func append(id: String, title: String, songs: [Song]) {
            let key = JellyfinIdentity.normalize(id)
            guard seen.insert(key).inserted else { return }
            let snapshot = snapshots[id] ?? byKey[key]
            let name = snapshot?.metadata.name ?? titles[key] ?? ""
            let resolved: [Song]
            if let snapshot {
                // Build at most one fallback lookup, even for thousands of missing entries.
                var fallback: [String: Song]?
                resolved = snapshot.entries.compactMap { entry in
                    if let song = songsByItemID[entry.trackID] { return song }
                    if fallback == nil {
                        fallback = Dictionary(songs.compactMap { song in
                            LibraryEditingIDResolver.jellyfinTrackID(for: song).map { ($0, song) }
                        }, uniquingKeysWith: { first, _ in first })
                    }
                    return fallback?[entry.trackID]
                }
            } else {
                resolved = songs
            }
            result.append(Playlist(id: id, title: name.isEmpty ? title : name, songs: resolved))
        }
        for playlist in syncedPlaylists { append(id: playlist.id, title: playlist.title, songs: playlist.songs) }
        for playlist in server { append(id: playlist.id, title: playlist.name, songs: []) }
        return result
    }
}

public struct CollectionBrowseInput: Equatable, Sendable {
    let snapshots: [String: ServerCollectionSnapshot]
    let server: [ServerCollectionMetadata]
    let deleted: Set<String>

    public init(snapshots: [String: ServerCollectionSnapshot], server: [ServerCollectionMetadata], deleted: Set<String>) {
        self.snapshots = snapshots
        self.server = server
        self.deleted = deleted
    }

    public func mergedCollections(
        syncedCollections: [LibraryAlbumCollection], libraryAlbums: [Album]
    ) -> [LibraryAlbumCollection] {
        let albumsByID = Dictionary(snapshots.isEmpty ? [] : libraryAlbums.compactMap { album in
            LibraryEditingIDResolver.jellyfinAlbumID(for: album).map { (JellyfinIdentity.normalize($0), album) }
        }, uniquingKeysWith: { first, _ in first })
        let titles = Dictionary(server.map { (JellyfinIdentity.normalize($0.id), $0.name) }, uniquingKeysWith: { first, _ in first })
        let byKey = Dictionary(snapshots.map { (JellyfinIdentity.normalize($0.key), $0.value) }, uniquingKeysWith: { first, _ in first })
        var seen = Set(deleted.map(JellyfinIdentity.normalize))
        var result: [LibraryAlbumCollection] = []
        func append(id: String, title: String, albums: [Album]) {
            let key = JellyfinIdentity.normalize(id)
            guard seen.insert(key).inserted else { return }
            let snapshot = snapshots[id] ?? byKey[key]
            let name = snapshot?.metadata.name ?? titles[key] ?? ""
            let members = snapshot?.albums.compactMap { albumsByID[JellyfinIdentity.normalize($0.albumID)] } ?? albums
            result.append(LibraryAlbumCollection(id: id, title: name.isEmpty ? title : name, albums: members))
        }
        for collection in syncedCollections { append(id: collection.id, title: collection.title, albums: collection.albums) }
        for collection in server { append(id: collection.id, title: collection.name, albums: []) }
        return result
    }
}
