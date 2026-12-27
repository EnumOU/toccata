import ToccataCore

extension LibraryEditingController {
    var playlistBrowseInput: PlaylistBrowseInput {
        PlaylistBrowseInput(snapshots: playlistSnapshots, server: serverPlaylists, deleted: deletedPlaylistIDs)
    }

    var collectionBrowseInput: CollectionBrowseInput {
        CollectionBrowseInput(snapshots: collectionSnapshots, server: serverCollections, deleted: deletedCollectionIDs)
    }
}
