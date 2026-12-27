/// Selects playable albums in a browse source and randomizes their order, keeping tracks together.
public struct AlbumShuffle: Sendable {
    private let eligibleSongIDs: Set<Song.ID>
    private let downloadedSongIDs: Set<Song.ID>?

    public init(eligibleSongIDs: Set<Song.ID>, downloadedSongIDs: Set<Song.ID>? = nil) {
        self.eligibleSongIDs = eligibleSongIDs
        self.downloadedSongIDs = downloadedSongIDs
    }

    public func isAvailable(in albums: [Album]) -> Bool {
        guard downloadedSongIDs?.isEmpty != true else { return false }
        return albums.contains { album in
            album.tracks.contains { includes(Song(album: album, track: $0)) }
        }
    }

    public func playRequest<G: RandomNumberGenerator>(
        for albums: [Album],
        tracksBySongID: [Song.ID: JellyfinTrack] = [:],
        syncedTracksByItemID: [String: SyncedTrack] = [:],
        source: RecentPlaybackSource? = nil,
        using generator: inout G
    ) -> BrowsePlayRequest? {
        var seenAlbumIDs = Set<Album.ID>()
        var blocks: [[Song]] = []
        for album in albums {
            guard !seenAlbumIDs.contains(album.id) else { continue }
            let songs = album.songs.filter(includes)
            guard !songs.isEmpty else { continue }
            seenAlbumIDs.insert(album.id)
            blocks.append(AlbumPresentationBuilder.orderSongs(
                songs, tracksBySongID: tracksBySongID, syncedTracksByItemID: syncedTracksByItemID
            ))
        }

        guard !blocks.isEmpty else { return nil }
        blocks.shuffle(using: &generator)
        // The queue receives its final order, with no pending song shuffle.
        return BrowsePlayRequest(songs: blocks.flatMap { $0 }, source: source)
    }

    private func includes(_ song: Song) -> Bool {
        (song.track.jellyfinID == nil || eligibleSongIDs.contains(song.id))
            && (downloadedSongIDs?.contains(song.id) ?? true)
    }
}
