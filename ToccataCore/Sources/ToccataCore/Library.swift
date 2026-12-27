import Foundation

public struct Album: Decodable, Identifiable, Hashable, Sendable {
    public struct Track: Decodable, Hashable, Sendable {
        public let number: Int
        public let title: String
        public let duration: Int
        public let exactDuration: Double?
        public let jellyfinID: String?
        public let artist: String?

        public init(number: Int, title: String, duration: Int, exactDuration: Double? = nil,
                    jellyfinID: String? = nil, artist: String? = nil) {
            self.number = number
            self.title = title
            self.duration = duration
            self.exactDuration = exactDuration
            self.jellyfinID = jellyfinID
            self.artist = artist
        }
    }

    public let id: String
    public let artist: String
    public let title: String
    public let year: String
    public let tracks: [Track]

    public init(id: String, artist: String, title: String, year: String, tracks: [Track]) {
        self.id = id
        self.artist = artist
        self.title = title
        self.year = year
        self.tracks = tracks
    }

    /// Preserve the source album ID and original track numbers for a partial download.
    public func selectingSongs(in ids: Set<Song.ID>) -> Album? {
        let selection = tracks.filter { ids.contains(Song(album: self, track: $0).id) }
        guard !selection.isEmpty else { return nil }
        return selection.count == tracks.count ? self
            : Album(id: id, artist: artist, title: title, year: year, tracks: selection)
    }

    public var songs: [Song] { tracks.map { Song(album: self, track: $0) } }
}

public struct Song: Identifiable, Hashable, Sendable {
    public let album: Album
    public let track: Album.Track
    // A server-side edit can move a song to another disc or album.
    // Queue entries have their own UUIDs, including duplicate plays of this ID.
    public let id: String
    public var title: String { track.title }
    public var artist: String { track.artist ?? album.artist }
    public var duration: Double { track.exactDuration ?? Double(track.duration) }

    // Keep full value equality, but hashing a song need not walk every sibling track.
    public func hash(into hasher: inout Hasher) {
        hasher.combine(album.id)
        hasher.combine(track)
    }

    public init(album: Album, track: Album.Track) {
        self.album = album
        self.track = track
        self.id = track.jellyfinID.map { "jf:\($0)" } ?? "\(album.id)/\(track.number)"
    }
}

public struct Playlist: Identifiable, Hashable, Sendable {
    public let id: String
    public let title: String
    public let songs: [Song]

    public init(id: String, title: String, songs: [Song]) {
        self.id = id
        self.title = title
        self.songs = songs
    }
}

public struct Library: Sendable {
    public let albums: [Album]
    public let playlists: [Playlist]
    public let songs: [Song]
    public let artists: [String]

    public init(albums: [Album], playlists: [Playlist]) {
        self.albums = albums
        self.playlists = playlists
        songs = albums.flatMap(\.songs)
        artists = Set(albums.map(\.artist)).sorted { $0.localizedStandardCompare($1) == .orderedAscending }
    }

    func replacingPlaylists(_ playlists: [Playlist]) -> Library {
        Library(albums: albums, playlists: playlists, songs: songs, artists: artists)
    }

    public func search(_ query: String) -> Library {
        let term = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !term.isEmpty else { return self }
        return Library(
            albums: albums.filter { $0.title.localizedStandardContains(term) || $0.artist.localizedStandardContains(term) },
            playlists: playlists.filter { $0.title.localizedStandardContains(term) },
            songs: songs.filter { $0.title.localizedStandardContains(term) || $0.artist.localizedStandardContains(term) },
            artists: artists.filter { $0.localizedStandardContains(term) }
        )
    }

    private init(albums: [Album], playlists: [Playlist], songs: [Song], artists: [String]) {
        self.albums = albums
        self.playlists = playlists
        self.songs = songs
        self.artists = artists
    }
}
