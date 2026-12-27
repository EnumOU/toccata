#if os(iOS)
import ToccataCore
import UIKit

/// CarPlay reads the same account-scoped artwork as Gallery. A missing artist
/// or playlist cover can use a downloaded album even when the network is down.
@MainActor
struct CarPlayArtwork {
    struct Cover: Hashable {
        let id: String
        let tag: String?
        let kind: OfflineArtworkKind
        let fallbackItemID: String?
    }

    let music: MusicModel
    let store: AlbumArtworkStore

    init(music: MusicModel, store: AlbumArtworkStore = .shared) {
        self.music = music
        self.store = store
    }

    func covers(for row: CarPlayRow, controller: CarPlayController) -> [Cover] {
        let metadata = music.browseMetadata
        var covers: [Cover] = []
        switch row.action {
        case .open(.artist(let name)):
            if let artist = metadata.syncedArtist(named: name) {
                covers.append(Cover(id: "jf:\(artist.id)", tag: artist.primaryImageTag,
                                    kind: .artist, fallbackItemID: nil))
            }
        case .open(.playlist(let id, _)):
            let tag = music.libraryEditing.primaryImageTag(for: id, fallback: metadata.syncedPlaylistsByID[id]?.primaryImageTag)
            if tag != nil || music.isOffline {
                covers.append(Cover(id: id.hasPrefix("jf:") ? id : "jf:\(id)", tag: tag,
                                    kind: .album, fallbackItemID: nil))
            }
        default: break
        }
        if case .albumArtwork(let id) = row.icon, let album = controller.albumForArtwork(id) {
            covers.append(Cover(id: id, tag: metadata.syncedAlbum(for: album)?.primaryImageTag,
                                kind: .album, fallbackItemID: album.tracks.first?.jellyfinID))
        }
        return covers
    }

    func cached(_ cover: Cover) -> UIImage? {
        let scope = music.libraryScope.map(AccountScope.init(libraryScope:))
        guard scope != nil || !cover.id.hasPrefix("jf:") else { return nil }
        return store.cachedImage(for: cover.id, session: music.jellyfinSession, imageTag: cover.tag,
                                 pixelSize: 240, scope: scope)
    }

    func load(_ covers: [Cover]) async -> UIImage? {
        let generation = music.accountGeneration
        let revision = music.libraryRevision
        let libraryScope = music.libraryScope
        let scope = libraryScope.map(AccountScope.init(libraryScope:))
        let session = music.jellyfinSession
        for cover in covers {
            guard !Task.isCancelled else { return nil }
            if scope == nil, cover.id.hasPrefix("jf:") { continue }
            let image = await store.loadImage(
                for: cover.id, session: session, client: music.jellyfinClient,
                generation: generation, libraryRevision: revision, imageTag: cover.tag,
                fallbackItemID: cover.fallbackItemID, pixelSize: 240, kind: cover.kind, scope: scope
            )
            guard !Task.isCancelled, generation == music.accountGeneration, revision == music.libraryRevision,
                  libraryScope == music.libraryScope, session == music.jellyfinSession else { return nil }
            if let image { return image }
        }
        return nil
    }
}
#endif
