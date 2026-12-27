import Foundation
@testable import ToccataCore

/// The same starting library, shelves and queue as the Gallery design.
public enum SampleLibrary {
    private static let albums: [Album] = {
        do {
            guard let url = Bundle.module.url(forResource: "SampleLibrary", withExtension: "json") else {
                preconditionFailure("Missing sample catalog")
            }
            return try JSONDecoder().decode([Album].self, from: Data(contentsOf: url))
        } catch {
            preconditionFailure("Invalid sample catalog. \(error)")
        }
    }()

    public static let featured = albums[1]
    public static let recentlyPlayed = [2, 7, 3, 6, 0, 9, 10, 5, 4, 8, 1, 11].map { albums[$0] }
    public static let downloads = Set([0, 2, 7, 3].map { albums[$0].id })
    public static let favorites = Set(["awake/1", "migration/8", "kingdoms-in-colour/1"])
    public static let queue = [
        (0, 2), (2, 0), (3, 2), (4, 3), (1, 7), (7, 0),
        (5, 2), (6, 6), (8, 2), (9, 1), (10, 2), (11, 3)
    ].map { albums[$0.0].songs[$0.1] }

    public static let library: Library = {
        let added = [0, 2, 8, 3, 4, 1, 6, 7, 5, 11, 9, 10].map { albums[$0] }
        let playlists = ["Late night", "On the road", "Sunday morning"].enumerated().map { index, name in
            Playlist(id: name, title: name, songs: added.dropFirst(index).prefix(7).compactMap { $0.songs.first })
        }
        return Library(albums: added, playlists: playlists)
    }()
}

extension PlaybackCatalog {
    static let fixtureAlbum = Album(
        id: "local-fixtures", artist: "Toccata", title: "Audio Verification Suite", year: "",
        tracks: AudioFixtures.tracks.enumerated().map { index, fixture in
            Album.Track(number: index + 1, title: fixture.title,
                        duration: Int(ceil(fixture.duration)), exactDuration: fixture.duration)
        }
    )
}
