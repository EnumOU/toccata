extension PlaybackCatalog {
    /// Resolve against the full, canonically ordered album in the active catalog.
    /// Locate the anchor before filtering so an ignored or hidden current track
    /// can still lead into the eligible tracks after it.
    public func albumContinuation(
        for queue: PlaybackQueue,
        eligibleSongIDs: Set<Song.ID>,
        downloadedSongIDs: Set<Song.ID>? = nil
    ) -> [Song] {
        guard let itemID = queue.current?.track.jellyfinID,
              let song = songsByItemID[itemID] else { return [] }
        let albumSongs = song.album.songs
        guard let index = albumSongs.firstIndex(where: { $0.id == song.id }) else { return [] }

        let remaining = albumSongs.dropFirst(index + 1).filter {
            eligibleSongIDs.contains($0.id) && downloadedSongIDs?.contains($0.id) != false
        }
        // Compare recording IDs for the prefix only. The original queue may
        // contain other occurrences of any of these songs further down.
        let prefix = queue.upcoming.prefix(remaining.count)
        return remaining.elementsEqual(prefix, by: { $0.id == $1.song.id }) ? [] : remaining
    }
}
