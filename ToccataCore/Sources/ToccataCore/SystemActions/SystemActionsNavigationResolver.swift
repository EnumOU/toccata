import Foundation

/// Resolved, account-scoped, exclusion-checked navigational destination ready for GalleryView.
/// Strictly read-only navigation — opening any destination never starts playback or mutates state.
public enum SystemResolvedDestination: Equatable, Sendable {
    case home
    case nowPlaying
    case library
    case search(query: String?)
    case favorites
    case downloads
    case albums
    case artists
    case songs
    case genres
    case playlists
    case collections
    case album(Album)
    case artist(name: String, fallbackAlbum: Album?)
    case playlist(Playlist)
    case song(Song, album: Album)
    case genre(BrowseGenreItem)
    case collection(LibraryAlbumCollection)
}

/// Outcome of resolving a `SystemNavigationRoute` against the active account's eligible library.
public enum SystemNavigationResolution: Equatable, Sendable {
    case destination(SystemResolvedDestination)
    case itemNotFound(SystemNavigationRoute)
}

/// Pure resolver mapping a parsed `SystemNavigationRoute` against `SystemActionsLibrarySnapshot`
/// while enforcing active-account scoping and library/track exclusions.
public enum SystemNavigationResolver: Sendable {
    public static func resolve(
        _ route: SystemNavigationRoute,
        in snapshot: SystemActionsLibrarySnapshot
    ) -> SystemNavigationResolution {
        switch route {
        case .home:
            return .destination(.home)
        case .nowPlaying:
            return .destination(.nowPlaying)
        case .library:
            return .destination(.library)
        case let .search(query):
            return .destination(.search(query: query))
        case .favorites:
            return .destination(.favorites)
        case .downloads:
            return .destination(.downloads)
        case .albums:
            return .destination(.albums)
        case .artists:
            return .destination(.artists)
        case .songs:
            return .destination(.songs)
        case .genres:
            return .destination(.genres)
        case .playlists:
            return .destination(.playlists)
        case .collections:
            return .destination(.collections)

        case let .album(id):
            if let album = findEligibleAlbum(id: id, in: snapshot) {
                return .destination(.album(album))
            }
            return .itemNotFound(route)

        case let .artist(name):
            let key = SiriMediaResolver.normalize(name)
            let visibleArtists = snapshot.eligibleArtists
            if let matched = visibleArtists.first(where: { SiriMediaResolver.normalize($0.name) == key }) {
                return .destination(.artist(name: matched.name, fallbackAlbum: matched.albums.first))
            }
            return .itemNotFound(route)

        case let .playlist(id):
            if let playlist = findVisiblePlaylist(id: id, in: snapshot) {
                return .destination(.playlist(playlist))
            }
            return .itemNotFound(route)

        case let .song(id):
            if let song = findEligibleSong(id: id, in: snapshot) {
                let album = snapshot.eligibleAlbums.first(where: { $0.id == song.album.id }) ?? song.album
                return .destination(.song(song, album: album))
            }
            return .itemNotFound(route)

        case let .genre(name):
            let key = SiriMediaResolver.normalize(name)
            let visibleLibrary = Library(albums: snapshot.eligibleAlbums, playlists: snapshot.eligiblePlaylists)
            let genres = BrowseEngine.genres(in: visibleLibrary, metadata: snapshot.browseMetadata)
            if let genre = genres.first(where: { SiriMediaResolver.normalize($0.name) == key }) {
                return .destination(.genre(genre))
            }
            return .itemNotFound(route)

        case let .collection(id):
            if let collection = snapshot.albumCollections.first(where: {
                LibraryEditingIDResolver.idsMatch($0.id, id) || $0.id == id
            }) {
                let members = Set(collection.albums.map(\.id))
                var visible: [Album.ID: Album] = [:]
                for album in snapshot.eligibleAlbums where members.contains(album.id) && visible[album.id] == nil {
                    visible[album.id] = album
                }
                let eligibleMemberAlbums = collection.albums.compactMap { visible[$0.id] }
                guard !eligibleMemberAlbums.isEmpty else {
                    return .itemNotFound(route)
                }
                let filtered = LibraryAlbumCollection(
                    id: collection.id,
                    title: collection.title,
                    albums: eligibleMemberAlbums
                )
                return .destination(.collection(filtered))
            }
            return .itemNotFound(route)
        }
    }

    private static func findEligibleAlbum(id: String, in snapshot: SystemActionsLibrarySnapshot) -> Album? {
        if let exact = snapshot.eligibleAlbums.first(where: { $0.id == id }) {
            return exact
        }
        let prefixed = id.hasPrefix("jf:") ? id : "jf:\(id)"
        return snapshot.eligibleAlbums.first(where: { $0.id == prefixed })
    }

    private static func findVisiblePlaylist(id: String, in snapshot: SystemActionsLibrarySnapshot) -> Playlist? {
        if let exact = snapshot.library.playlists.first(where: { $0.id == id }) {
            let filteredSongs = snapshot.eligibleSongs(in: exact.songs)
            return Playlist(id: exact.id, title: exact.title, songs: filteredSongs)
        }
        if let matched = snapshot.library.playlists.first(where: { LibraryEditingIDResolver.idsMatch($0.id, id) }) {
            let filteredSongs = snapshot.eligibleSongs(in: matched.songs)
            return Playlist(id: matched.id, title: matched.title, songs: filteredSongs)
        }
        return nil
    }

    private static func findEligibleSong(id: String, in snapshot: SystemActionsLibrarySnapshot) -> Song? {
        if let exact = snapshot.eligibleSong(id: id) {
            return exact
        }
        let prefixed = id.hasPrefix("jf:") ? id : "jf:\(id)"
        return snapshot.eligibleSongs.first(where: { $0.id == prefixed || $0.track.jellyfinID == id })
    }
}
