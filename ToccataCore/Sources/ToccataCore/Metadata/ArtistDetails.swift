import Foundation

/// Presentation metadata for `ArtistView`, combining synced artist biography, genres,
/// release year span, discography duration, and deterministic fallback artwork.
public struct ArtistPresentation: Equatable, Sendable {
    public let name: String
    public let syncedArtistID: String?
    public let primaryImageTag: String?
    public let description: String?
    public let genres: [String]
    public let albumCount: Int
    public let songCount: Int
    public let totalDuration: Double
    public let durationSummary: String?
    public let releaseYearSpan: String?
    public let fallbackArtwork: FallbackArtworkStyle

    public var summaryLine: String {
        var parts: [String] = []
        parts.append(MetadataCountFormatter.albums(albumCount))
        parts.append(MetadataCountFormatter.songs(songCount))
        if let durationSummary {
            parts.append(durationSummary)
        }
        if let releaseYearSpan {
            parts.append(releaseYearSpan)
        }
        return parts.joined(separator: " · ")
    }
}

public enum ArtistPresentationBuilder: Sendable {
    public static func build(
        name: String,
        syncedArtist: SyncedArtist? = nil,
        albums: [Album],
        songs: [Song],
        syncedAlbumsByID: [String: SyncedAlbum] = [:],
        tracksBySongID: [Song.ID: JellyfinTrack] = [:],
        syncedTracksByItemID: [String: SyncedTrack] = [:]
    ) -> ArtistPresentation {
        let description = MetadataTextNormalizer.normalizeDescription(syncedArtist?.overview)
        let totalDuration = songs.reduce(0.0) { total, song in
            let synced = song.track.jellyfinID.flatMap { syncedTracksByItemID[$0] }
            let track = tracksBySongID[song.id] ?? synced?.track
            return total + MetadataDurationFormatter.knownDuration(track?.durationSeconds ?? song.duration)
        }
        let durationSummary = MetadataDurationFormatter.formatSummary(totalDuration)

        var years: [Int] = []
        for album in albums {
            let rawID = album.id.hasPrefix("jf:") ? String(album.id.dropFirst(3)) : album.id
            if let synced = syncedAlbumsByID[rawID],
               let year = MetadataDateFormatter.validatedYear(synced.productionYear) {
                years.append(year)
            } else if let year = MetadataDateFormatter.extractYear(from: album.year) {
                years.append(year)
            }
        }
        for song in songs {
            let synced = song.track.jellyfinID.flatMap { syncedTracksByItemID[$0] }
            let track = tracksBySongID[song.id] ?? synced?.track
            if let year = MetadataDateFormatter.validatedYear(track?.productionYear)
                ?? MetadataDateFormatter.extractYear(from: synced?.releaseDate) {
                years.append(year)
            }
        }
        let releaseYearSpan = MetadataDateFormatter.formatYearSpan(years)

        let genres = collectGenres(
            syncedArtist: syncedArtist,
            albums: albums,
            songs: songs,
            syncedAlbumsByID: syncedAlbumsByID,
            syncedTracksByItemID: syncedTracksByItemID
        )

        let fallbackArtwork = FallbackArtworkStyle.forArtist(
            id: syncedArtist?.id,
            name: name
        )

        return ArtistPresentation(
            name: name,
            syncedArtistID: syncedArtist?.id,
            primaryImageTag: syncedArtist?.primaryImageTag,
            description: description,
            genres: genres,
            albumCount: albums.count,
            songCount: songs.count,
            totalDuration: totalDuration,
            durationSummary: durationSummary,
            releaseYearSpan: releaseYearSpan,
            fallbackArtwork: fallbackArtwork
        )
    }

    private static func collectGenres(
        syncedArtist: SyncedArtist?,
        albums: [Album],
        songs: [Song],
        syncedAlbumsByID: [String: SyncedAlbum],
        syncedTracksByItemID: [String: SyncedTrack]
    ) -> [String] {
        var result: [String] = []
        var seen = Set<String>()

        func append(_ list: [String]) {
            for raw in list {
                let cleaned = raw.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !cleaned.isEmpty else { continue }
                if seen.insert(cleaned.lowercased()).inserted {
                    result.append(cleaned)
                }
            }
        }

        if let syncedArtist {
            append(syncedArtist.genres)
        }
        if result.isEmpty {
            for album in albums {
                let rawID = album.id.hasPrefix("jf:") ? String(album.id.dropFirst(3)) : album.id
                if let synced = syncedAlbumsByID[rawID] {
                    append(synced.genres)
                }
            }
        }
        if result.isEmpty {
            for song in songs {
                if let itemID = song.track.jellyfinID, let synced = syncedTracksByItemID[itemID] {
                    append(synced.genres)
                }
            }
        }
        return result
    }
}

/// Collect both lists in library order without materializing every album's songs.
public struct ArtistDetailSelection: Sendable {
    public private(set) var albums: [Album] = []
    public private(set) var songs: [Song] = []

    public init(artist: String, library: Library, fallbackAlbum: Album?, eligibleSongIDs: Set<Song.ID>) {
        let name = artist.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty else { return }
        let key = BrowseMetadataSnapshot.normalizedKey(name)

        func collect(_ album: Album, fallback: Bool) {
            // Album matching is localized while track ranking uses normalized keys.
            var includeAlbum = album.artist.localizedCaseInsensitiveCompare(name) == .orderedSame
            let includeAll = BrowseMetadataSnapshot.normalizedKey(album.artist) == key
            var seen = fallback ? Set(songs.map(\.id)) : []
            for track in album.tracks {
                if let artist = track.artist {
                    if !includeAlbum && artist.localizedCaseInsensitiveCompare(name) == .orderedSame {
                        includeAlbum = true
                    }
                    guard includeAll || BrowseMetadataSnapshot.normalizedKey(artist) == key else { continue }
                } else if !includeAll {
                    continue
                }
                let song = Song(album: album, track: track)
                if fallback {
                    guard track.jellyfinID == nil || eligibleSongIDs.contains(song.id),
                          seen.insert(song.id).inserted else { continue }
                }
                songs.append(song)
            }
            guard includeAlbum else { return }
            if !fallback {
                albums.append(album)
            } else if album.tracks.allSatisfy({ $0.jellyfinID == nil }),
                      !albums.contains(where: { $0.id == album.id }) {
                albums.insert(album, at: 0)
            }
        }

        for album in library.albums { collect(album, fallback: false) }
        if let fallbackAlbum { collect(fallbackAlbum, fallback: true) }
    }
}
