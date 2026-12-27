import Foundation

/// IDs refer to the current account's catalog. Genre and artist destinations use display names.
public enum RecentPlaybackSource: Codable, Hashable, Sendable {
    case album(String)
    case playlist(String)
    case genre(String)
    case artist(String)
    case favorites
    case downloads
}

/// Bind a freshly started source to queue entry IDs, which survive shuffle and
/// queue edits. Manually appended songs do not inherit that source.
public struct PlaybackSourceContext: Equatable, Sendable {
    let source: RecentPlaybackSource
    let positions: [PlaybackQueue.Entry.ID: Int]

    init(playlistID: String, positions: [PlaybackQueue.Entry.ID: Int]) {
        self.source = .playlist(playlistID)
        self.positions = positions
    }

    public init(source: RecentPlaybackSource, queue: PlaybackQueue, originalIndices: [Int]) {
        self.source = source
        let ids = queue.shuffleOriginalOrder ?? queue.entries.map(\.id)
        positions = Dictionary(uniqueKeysWithValues: zip(ids, originalIndices))
    }

    public func source(for entry: PlaybackQueue.Entry) -> RecentPlaybackSource? {
        positions[entry.id] != nil ? source : nil
    }

    public func playlistIndex(for entry: PlaybackQueue.Entry, in playlist: Playlist) -> Int? {
        guard source == .playlist(playlist.id), let position = positions[entry.id],
              playlist.songs.indices.contains(position), playlist.songs[position].id == entry.song.id else { return nil }
        return position
    }
}

/// Store only server IDs. Each reload resolves membership against the listener's current albums.
public struct SyncedAlbumCollection: Identifiable, Equatable, Sendable {
    public let id: String
    public let title: String
    public let albumIDs: [String]

    public init(id: String, title: String, albumIDs: [String]) {
        self.id = id
        self.title = title
        self.albumIDs = albumIDs
    }
}

public struct LibraryAlbumCollection: Identifiable, Hashable, Sendable {
    public let id: String
    public let title: String
    public let albums: [Album]

    public init(id: String, title: String, albums: [Album]) {
        self.id = id
        self.title = title
        self.albums = albums
    }
}
