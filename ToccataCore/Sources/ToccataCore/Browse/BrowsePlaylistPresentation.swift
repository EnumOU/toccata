import Foundation

/// A display occurrence stays identifiable before and after the editing snapshot arrives.
/// Server entry IDs are used only for edits, never as provisional SwiftUI row IDs.
public struct BrowsePlaylistPresentation: Sendable {
    public struct Row: Identifiable, Sendable {
        public struct ID: Hashable, Sendable {
            let song: Song.ID
            let occurrence: Int
        }
        public let id: ID
        public let browseItem: BrowseSongItem
        public let entry: ServerPlaylistEntry?
    }

    public let playlist: Playlist
    public let items: [BrowseSongItem]
    public let rows: [Row]
    public let visibleEntries: [ServerPlaylistEntry]
    public let duration: Double
    public let canEdit: Bool
    public var canReorder: Bool { canEdit && rows.count > 1 }
    private let firstIndex: [Song.ID: Int]

    public init(
        base: Playlist, snapshot: ServerPlaylistSnapshot?, optimisticEntries: [ServerPlaylistEntry]? = nil,
        songsByItemID: [String: Song], eligibleSongIDs: Set<Song.ID>, metadata: BrowseMetadataSnapshot,
        sort: BrowsePlaylistTrackSort, direction: BrowseSortDirection
    ) {
        let entries = optimisticEntries ?? snapshot?.entries
        let occurrences = entries.map {
            PlaylistEditingOccurrence.resolve(entries: $0, songsByTrackID: songsByItemID, eligibleSongIDs: eligibleSongIDs)
        }
        let songs = occurrences?.map(\.song) ?? base.songs
        let name = snapshot?.metadata.name ?? ""
        playlist = Playlist(id: base.id, title: name.isEmpty ? base.title : name, songs: songs)
        items = BrowseEngine.sortPlaylistTracks(playlist, by: sort, direction: direction, metadata: metadata)
        visibleEntries = occurrences?.map(\.entry) ?? []
        var counts: [Song.ID: Int] = [:]
        var first: [Song.ID: Int] = [:]
        var ids: [Row.ID] = []
        ids.reserveCapacity(songs.count)
        var total = 0.0
        for (index, song) in songs.enumerated() {
            let id = song.id
            let ordinal = counts[id, default: 0]
            if ordinal == 0 { first[id] = index }
            counts[id] = ordinal + 1
            ids.append(Row.ID(song: id, occurrence: ordinal))
            total += song.duration
        }
        firstIndex = first
        duration = total
        rows = items.map { Row(id: ids[$0.originalIndex], browseItem: $0, entry: occurrences?[$0.originalIndex].entry) }
        var seen = Set<String>()
        canEdit = snapshot != nil && snapshot?.metadata.canEdit != false && (entries ?? []).allSatisfy {
            let id = JellyfinIdentity.normalize($0.id)
            return !id.isEmpty && seen.insert(id).inserted
        }
    }

    public func playingIndex(in queue: PlaybackQueue) -> Int? {
        guard let entry = queue.currentEntry else { return nil }
        return queue.sourceContext?.playlistIndex(for: entry, in: playlist) ?? firstIndex[entry.song.id]
    }
}
