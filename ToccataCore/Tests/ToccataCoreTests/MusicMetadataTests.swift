import Foundation
import Testing
import ToccataCore

@Suite("Music Details, Album Ordering & Classical Grouping")
struct MusicMetadataTests {
    private let enUS = Locale(identifier: "en_US")

    @Test func activityUsesLocalDaysWhileCalendarDatesStayFixed() throws {
        let west = try #require(TimeZone(secondsFromGMT: -8 * 3600))
        let east = try #require(TimeZone(secondsFromGMT: 2 * 3600))
        #expect(MetadataDateFormatter.formatShortDate("2026-01-01T01:00:00.1234567Z", locale: enUS, timeZone: west) == "Dec 31, 2025")
        #expect(MetadataDateFormatter.formatShortDate("2025-12-31T23:00:00Z", locale: enUS, timeZone: east) == "Jan 1, 2026")
        #expect(MetadataDateFormatter.formatShortDate("2026-01-01", locale: enUS, timeZone: west) == "Jan 1, 2026")
    }

    @Test func conservativeMovementMarkersAndAmbiguousTitles() {
        for title in ["Disc 1: I. Song", "Soundtrack: V for Vendetta", "Windows 95 s3 demo: Allegro",
                      "Hiking K2: Andante", String(repeating: "title: ", count: 1000) + "I. Song"] {
            #expect(ClassicalMovementParser.parse(title) == nil)
        }
        #expect(ClassicalMovementParser.parse("Work D. 960: Allegro") != nil)
        #expect(ClassicalMovementParser.parse("Suite: V Allegro")?.movementOrdinal == 5)
    }

    @Test func descriptionsDecodeOnceAndHandleUnclosedTags() {
        #expect(MetadataTextNormalizer.normalizeDescription("<a href='url'>&amp;lt;</a>") == "&lt;")
        #expect(MetadataTextNormalizer.normalizeDescription("<a" + String(repeating: " ", count: 10_000) + "x")?.hasSuffix("x") == true)
    }

    private func makeSyncedTrack(
        id: String,
        title: String,
        artist: String = "Philharmonia Orchestra",
        albumID: String = "alb-1",
        albumTitle: String = "Concert Hall",
        year: Int? = nil,
        releaseDate: String? = nil,
        disc: Int = 1,
        track: Int = 1,
        duration: Double = 240,
        genres: [String] = [],
        playCount: Int = 0,
        isFavorite: Bool = false,
        container: String? = nil,
        codec: String? = nil,
        bitrate: Int? = nil,
        sampleRate: Int? = nil,
        channels: Int? = nil,
        sizeBytes: Int64? = nil,
        gainDB: Double? = nil,
        lastPlayedDate: String? = nil,
        dateCreated: String? = nil
    ) -> SyncedTrack {
        SyncedTrack(
            track: JellyfinTrack(
                id: id,
                title: title,
                artist: artist,
                albumID: albumID,
                albumTitle: albumTitle,
                productionYear: year,
                discNumber: disc,
                trackNumber: track,
                durationSeconds: duration,
                container: container,
                codec: codec,
                bitrate: bitrate,
                sampleRate: sampleRate,
                channels: channels,
                sizeBytes: sizeBytes,
                normalizationGainDB: gainDB
            ),
            genres: genres,
            isFavorite: isFavorite,
            playCount: playCount,
            lastPlayedDate: lastPlayedDate,
            releaseDate: releaseDate,
            dateCreated: dateCreated
        )
    }

    // MARK: - Album Ordering & Disc Sections

    @Test func multiDiscAndUnnumberedOrderingMatchesPlaybackOrder() throws {
        let syncedTracks = [
            makeSyncedTrack(id: "t-d2-u10", title: "Bonus 10", disc: 2, track: 0, duration: 180),
            makeSyncedTrack(id: "t-d1-u-b", title: "Untitled", disc: 1, track: 0, duration: 120),
            makeSyncedTrack(id: "t-d2-1", title: "Second Disc Opening", disc: 2, track: 1, duration: 300),
            makeSyncedTrack(id: "t-d1-2", title: "Chapter Two", disc: 1, track: 2, duration: 210),
            makeSyncedTrack(id: "t-d1-u-a", title: "Untitled", disc: 1, track: 0, duration: 125),
            makeSyncedTrack(id: "t-d1-1", title: "Chapter One", disc: 1, track: 1, duration: 200),
            makeSyncedTrack(id: "t-d2-u2", title: "Bonus 2", disc: 2, track: 0, duration: 190)
        ]

        let catalog = PlaybackCatalog(tracks: syncedTracks, playlists: [])
        let album = try #require(catalog.library.albums.first)

        // Album.Track.number stays sequential 1...N playback index.
        #expect(album.tracks.map(\.number) == Array(1...syncedTracks.count))

        let presentation = AlbumPresentationBuilder.build(
            album: album,
            tracksBySongID: catalog.tracksBySongID,
            syncedTracksByItemID: catalog.syncedTracksByItemID,
            groupClassicalMovements: false,
            locale: enUS
        )

        #expect(presentation.showsDiscHeaders)
        #expect(presentation.hasUnnumberedTracks)
        #expect(presentation.discSections.map(\.discNumber) == [1, 2])

        // Disc 1: numbered (1, 2) then unnumbered sorted by natural title and stable ID tie-break.
        let disc1 = presentation.discSections[0]
        #expect(disc1.items.map { $0.song.track.jellyfinID } == ["t-d1-1", "t-d1-2", "t-d1-u-a", "t-d1-u-b"])
        #expect(disc1.items.map(\.trackNumber) == [1, 2, nil, nil])
        #expect(disc1.items.map(\.formattedTrackNumber) == ["1", "2", "–", "–"])
        #expect(disc1.totalDuration == 655)

        // Disc 2: numbered (1) then unnumbered with natural numeric comparison ("Bonus 2" before "Bonus 10").
        let disc2 = presentation.discSections[1]
        #expect(disc2.items.map { $0.song.track.jellyfinID } == ["t-d2-1", "t-d2-u2", "t-d2-u10"])
        #expect(disc2.items.map(\.trackNumber) == [1, nil, nil])
        #expect(disc2.totalDuration == 670)

        // Displayed order matches orderedSongs and playbackIndex 1:1.
        let flattened = presentation.discSections.flatMap { $0.content.flatMap(\.items) }
        #expect(flattened.map(\.song) == presentation.orderedSongs)
        #expect(flattened.map(\.playbackIndex) == Array(0..<presentation.orderedSongs.count))
    }

    @Test func singleDiscAlbumHidesDiscHeadersAndHandlesDuplicates() {
        let trackA = Album.Track(number: 1, title: "Prelude", duration: 120, jellyfinID: "dup-1")
        let trackB = Album.Track(number: 2, title: "Prelude", duration: 120, jellyfinID: "dup-1")
        let album = Album(id: "jf:dup-alb", artist: "Artist", title: "Duplicates", year: "2022", tracks: [trackA, trackB])

        let presentation = AlbumPresentationBuilder.build(album: album, locale: enUS)
        #expect(!presentation.showsDiscHeaders)
        #expect(presentation.discSections.count == 1)
        #expect(presentation.orderedSongs.count == 2)

        let items = presentation.discSections[0].items
        #expect(items[0].id != items[1].id)
        #expect(items.map(\.playbackIndex) == [0, 1])
    }

    // MARK: - Classical Movement Grouping (Both Ways)

    @Test func classicalMovementGroupingOnAndOffPreservesExactPlaybackOrder() throws {
        let syncedTracks = [
            makeSyncedTrack(
                id: "m1",
                title: "Symphony No. 5 in C minor, Op. 67: I. Allegro con brio",
                track: 1,
                duration: 445
            ),
            makeSyncedTrack(
                id: "m2",
                title: "Symphony No. 5 in C minor, Op. 67: II. Andante con moto",
                track: 2,
                duration: 605
            ),
            makeSyncedTrack(
                id: "m3",
                title: "Symphony No. 5 in C minor, Op. 67: III. Scherzo: Allegro",
                track: 3,
                duration: 330
            ),
            makeSyncedTrack(
                id: "m4",
                title: "Symphony No. 5 in C minor, Op. 67: IV. Allegro",
                track: 4,
                duration: 540
            ),
            makeSyncedTrack(
                id: "encore",
                title: "Egmont Overture, Op. 84",
                track: 5,
                duration: 510
            ),
            makeSyncedTrack(
                id: "s1",
                title: "Piano Sonata No. 14 in C-sharp minor, Op. 27 No. 2: 1. Adagio sostenuto",
                artist: "Solo Pianist",
                track: 6,
                duration: 360
            ),
            makeSyncedTrack(
                id: "s2",
                title: "Piano Sonata No. 14 in C-sharp minor, Op. 27 No. 2: 2. Allegretto",
                artist: "Solo Pianist",
                track: 7,
                duration: 135
            )
        ]

        let catalog = PlaybackCatalog(tracks: syncedTracks, playlists: [])
        let album = try #require(catalog.library.albums.first)

        let ungrouped = AlbumPresentationBuilder.build(
            album: album,
            tracksBySongID: catalog.tracksBySongID,
            syncedTracksByItemID: catalog.syncedTracksByItemID,
            groupClassicalMovements: false,
            locale: enUS
        )
        let grouped = AlbumPresentationBuilder.build(
            album: album,
            tracksBySongID: catalog.tracksBySongID,
            syncedTracksByItemID: catalog.syncedTracksByItemID,
            groupClassicalMovements: true,
            locale: enUS
        )

        #expect(ungrouped.hasDetectableClassicalWorks)
        #expect(!ungrouped.isGroupingClassicalMovements)
        #expect(grouped.hasDetectableClassicalWorks)
        #expect(grouped.isGroupingClassicalMovements)

        // Exact same playback order both ways.
        #expect(ungrouped.orderedSongs == grouped.orderedSongs)

        // Ungrouped: 7 flat tracks with full original titles.
        let flatContent = ungrouped.discSections[0].content
        #expect(flatContent.count == 7)
        if case let .track(first) = flatContent[0] {
            #expect(first.displayTitle == "Symphony No. 5 in C minor, Op. 67: I. Allegro con brio")
        } else {
            Issue.record("Expected flat track when movement grouping is disabled")
        }

        // Grouped: [Work(4 movements), Track(Egmont), Work(2 movements)].
        let groupedContent = grouped.discSections[0].content
        #expect(groupedContent.count == 3)

        if case let .work(symphony) = groupedContent[0] {
            #expect(symphony.title == "Symphony No. 5 in C minor, Op. 67")
            #expect(symphony.items.count == 4)
            #expect(symphony.items.map(\.displayTitle) == [
                "I. Allegro con brio",
                "II. Andante con moto",
                "III. Scherzo: Allegro",
                "IV. Allegro"
            ])
            #expect(symphony.items.map(\.playbackIndex) == [0, 1, 2, 3])
            #expect(symphony.totalDuration == 1920)
            #expect(symphony.durationSummary == "32 min")
        } else {
            Issue.record("Expected Symphony No. 5 work group")
        }

        if case let .track(egmont) = groupedContent[1] {
            #expect(egmont.displayTitle == "Egmont Overture, Op. 84")
            #expect(egmont.playbackIndex == 4)
        } else {
            Issue.record("Expected standalone Egmont track")
        }

        if case let .work(sonata) = groupedContent[2] {
            #expect(sonata.title == "Piano Sonata No. 14 in C-sharp minor, Op. 27 No. 2")
            #expect(sonata.items.map(\.displayTitle) == ["1. Adagio sostenuto", "2. Allegretto"])
            #expect(sonata.firstPlaybackIndex == 5)
            #expect(sonata.items.map(\.playbackIndex) == [5, 6])
        } else {
            Issue.record("Expected Piano Sonata work group")
        }

        // Flattened grouped rows still match playback order 1:1.
        let flattenedGrouped = grouped.discSections.flatMap { $0.content.flatMap(\.items) }
        #expect(flattenedGrouped.map(\.song) == grouped.orderedSongs)
        #expect(flattenedGrouped.map(\.playbackIndex) == Array(0..<7))
    }

    @Test func classicalGroupingSupportsCatalogueTermsAndDoesNotMergeUnrelatedRecordings() throws {
        let syncedTracks = [
            // Valid Goldberg Variations work (catalogue + classical movement terms without Roman numerals on first track)
            makeSyncedTrack(id: "g1", title: "Goldberg Variations, BWV 988: Aria", artist: "Glenn Gould", year: 1981, track: 1, duration: 185),
            makeSyncedTrack(id: "g2", title: "Goldberg Variations, BWV 988: Variation 1", artist: "Glenn Gould", year: 1981, track: 2, duration: 70),
            // Different recording year of same work -> MUST NOT merge with 1981 recording
            makeSyncedTrack(id: "g3", title: "Goldberg Variations, BWV 988: Variation 2", artist: "Glenn Gould", year: 1955, track: 3, duration: 68),
            // Different performer of same work -> MUST NOT merge
            makeSyncedTrack(id: "g4", title: "Goldberg Variations, BWV 988: Variation 3", artist: "Murray Perahia", year: 2000, track: 4, duration: 95),
            // Two takes of Movement I (non-increasing ordinal 1 -> 1) -> MUST NOT merge
            makeSyncedTrack(id: "v1a", title: "Violin Concerto in D major, Op. 35 - I. Allegro moderato", artist: "Violinist", year: 1990, track: 5, duration: 1050),
            makeSyncedTrack(id: "v1b", title: "Violin Concerto in D major, Op. 35 - I. Allegro moderato", artist: "Violinist", year: 1990, track: 6, duration: 1060)
        ]

        let catalog = PlaybackCatalog(tracks: syncedTracks, playlists: [])
        let album = try #require(catalog.library.albums.first)

        let grouped = AlbumPresentationBuilder.build(
            album: album,
            tracksBySongID: catalog.tracksBySongID,
            syncedTracksByItemID: catalog.syncedTracksByItemID,
            groupClassicalMovements: true,
            locale: enUS
        )

        let content = grouped.discSections[0].content
        // Expect: [Work(g1, g2), track(g3), track(g4), track(v1a), track(v1b)]
        #expect(content.count == 5)
        if case let .work(goldberg) = content[0] {
            #expect(goldberg.items.map { $0.song.track.jellyfinID } == ["g1", "g2"])
        } else {
            Issue.record("Expected 1981 Goldberg Variations group")
        }
        for index in 1..<5 {
            if case .work = content[index] {
                Issue.record("Unrelated recording at index \(index) must not be grouped")
            }
        }
    }

    @Test func classicalGroupingDoesNotReorderNonContiguousOrCrossDiscOrFalsePositivePopTitles() throws {
        let syncedTracks = [
            // Non-contiguous movements separated by another piece (must NOT reorder or merge)
            makeSyncedTrack(id: "nc1", title: "Symphony No. 9, Op. 125: I. Allegro ma non troppo", disc: 1, track: 1),
            makeSyncedTrack(id: "mid", title: "Interlude", disc: 1, track: 2),
            makeSyncedTrack(id: "nc2", title: "Symphony No. 9, Op. 125: II. Molto vivace", disc: 1, track: 3),
            // Pop/non-classical titles with colons and hyphens (must NOT group)
            makeSyncedTrack(id: "p1", title: "Live at Wembley: Opening Night", artist: "Rock Band", disc: 1, track: 4),
            makeSyncedTrack(id: "p2", title: "Live at Wembley: Closing Encore", artist: "Rock Band", disc: 1, track: 5),
            makeSyncedTrack(id: "p3", title: "Midnight Remix - 1. Radio Edit", artist: "DJ", disc: 1, track: 6),
            makeSyncedTrack(id: "p4", title: "Midnight Remix - 2. Extended Mix", artist: "DJ", disc: 1, track: 7),
            makeSyncedTrack(id: "p5", title: "Stories: I Love You", artist: "Singer", disc: 1, track: 8),
            makeSyncedTrack(id: "p6", title: "Stories: I Miss You", artist: "Singer", disc: 1, track: 9),
            // Movement split across Disc 1 and Disc 2 (must NOT merge across discs)
            makeSyncedTrack(id: "cd1", title: "Cello Suite No. 1, BWV 1007: I. Prélude", disc: 1, track: 10),
            makeSyncedTrack(id: "cd2", title: "Cello Suite No. 1, BWV 1007: II. Allemande", disc: 2, track: 1)
        ]

        let catalog = PlaybackCatalog(tracks: syncedTracks, playlists: [])
        let album = try #require(catalog.library.albums.first)

        let grouped = AlbumPresentationBuilder.build(
            album: album,
            tracksBySongID: catalog.tracksBySongID,
            syncedTracksByItemID: catalog.syncedTracksByItemID,
            groupClassicalMovements: true,
            locale: enUS
        )

        #expect(!grouped.hasDetectableClassicalWorks)
        #expect(!grouped.isGroupingClassicalMovements)
        #expect(grouped.discSections.count == 2)
        for disc in grouped.discSections {
            #expect(disc.content.allSatisfy {
                if case .track = $0 { return true }
                return false
            })
        }
    }

    @Test func unnumberedMovementCannotJoinTwoRunsWithTheSameOrdinal() throws {
        let tracks = [
            makeSyncedTrack(id: "first", title: "Symphony No. 5: II. Andante", track: 1),
            makeSyncedTrack(id: "bridge", title: "Symphony No. 5: Intermezzo", track: 2),
            makeSyncedTrack(id: "second", title: "Symphony No. 5: II. Andante", track: 3),
        ]
        let catalog = PlaybackCatalog(tracks: tracks, playlists: [])
        let album = try #require(catalog.library.albums.first)
        let grouped = AlbumPresentationBuilder.build(album: album, tracksBySongID: catalog.tracksBySongID,
                                                     groupClassicalMovements: true)
        let disc = try #require(grouped.discSections.first)
        #expect(disc.content.map { $0.items.map(\.playbackIndex) } == [[0, 1], [2]])
        #expect(grouped.orderedSongs == album.songs)
    }

    // MARK: - Metadata, Release Dates, Descriptions, Track Info & Artist Details

    @Test func releaseDateFormattingDescriptionsAndAlbumFallbacks() throws {
        let syncedTracks = [
            makeSyncedTrack(
                id: "t1",
                title: "Dawn",
                artist: "Bonobo",
                albumID: "alb-meta",
                albumTitle: "Fragments",
                year: nil,
                releaseDate: "2022-01-14T00:00:00.0000000Z",
                disc: 1,
                track: 1,
                duration: 245,
                genres: ["Electronic", "Downtempo"]
            ),
            makeSyncedTrack(
                id: "t2",
                title: "Rosewood",
                artist: "Bonobo",
                albumID: "alb-meta",
                albumTitle: "Fragments",
                year: nil,
                releaseDate: "2022-01-14T00:00:00.0000000Z",
                disc: 1,
                track: 2,
                duration: 242,
                genres: ["electronic", "Ambient"]
            )
        ]

        let catalog = PlaybackCatalog(tracks: syncedTracks, playlists: [])
        let album = try #require(catalog.library.albums.first)
        let syncedAlbum = SyncedAlbum(
            id: "alb-meta",
            title: "Fragments",
            artistName: "Bonobo",
            productionYear: nil,
            overview: "<p>Recorded across Los Angeles &amp; London.</p><p>Features live strings.<br/>Warm analog textures.</p>",
            genres: ["Electronic"]
        )

        let presentation = AlbumPresentationBuilder.build(
            album: album,
            syncedAlbum: syncedAlbum,
            tracksBySongID: catalog.tracksBySongID,
            syncedTracksByItemID: catalog.syncedTracksByItemID,
            locale: enUS
        )

        #expect(presentation.releaseYear == "2022")
        #expect(presentation.releaseDateDisplay == "January 14, 2022")
        #expect(presentation.description == "Recorded across Los Angeles & London.\n\nFeatures live strings.\nWarm analog textures.")
        #expect(presentation.genres == ["Electronic", "Downtempo", "Ambient"])
        #expect(presentation.durationSummary == "8 min")
        #expect(presentation.headerSummary == "2022 · 2 songs · 8 min")
        #expect(MetadataTextNormalizer.normalizeDescription("   <br/>  \n ") == nil)
    }

    @Test func trackInfoIncludesAudioSpecsUnnumberedLabelAndLocalFallback() throws {
        let syncedTrack = makeSyncedTrack(
            id: "jf-99",
            title: "Unnumbered Encore",
            artist: "Guest Soloist",
            albumID: "alb-99",
            albumTitle: "Studio Sessions",
            year: 2024,
            releaseDate: "2024-06-01T00:00:00Z",
            disc: 2,
            track: 0,
            duration: 3665,
            genres: ["Jazz", "Fusion"],
            playCount: 12,
            isFavorite: true,
            container: "flac",
            codec: "flac",
            bitrate: 1_411_600,
            sampleRate: 44_100,
            channels: 2,
            sizeBytes: 35_000_000,
            gainDB: -6.4,
            lastPlayedDate: "2026-12-10T18:30:00Z",
            dateCreated: "2026-01-05T10:00:00Z"
        )
        let catalog = PlaybackCatalog(tracks: [syncedTrack], playlists: [])
        let song = try #require(catalog.songsByItemID["jf-99"])

        let info = TrackInfoBuilder.build(
            song: song,
            jellyfinTrack: catalog.tracksBySongID[song.id],
            syncedTrack: catalog.syncedTracksByItemID["jf-99"],
            syncedAlbum: nil,
            locale: enUS
        )

        #expect(info.trackNumber == nil)
        #expect(info.trackNumberDisplay == "Unnumbered")
        #expect(info.discNumber == 2)
        #expect(info.durationDisplay == "1:01:05")
        #expect(info.releaseDateDisplay == "June 1, 2024")
        #expect(info.genres == ["Jazz", "Fusion"])
        #expect(info.playCount == 12)
        #expect(info.isFavorite)
        #expect(info.container == "FLAC")
        #expect(info.sampleRateDisplay == "44.1 kHz")
        let german = TrackInfoBuilder.build(song: song, syncedTrack: syncedTrack, locale: Locale(identifier: "de_DE"))
        #expect(german.sampleRateDisplay == "44,1 kHz")
        #expect(german.formatSummary?.contains("44,1 kHz") == true)
        #expect(german.normalizationGainDisplay == "-6,4 dB")
        #expect(info.channelsDisplay == "Stereo (2 ch)")
        #expect(info.bitrateDisplay == "1412 kbps")
        #expect(info.formatSummary?.contains("1412 kbps") == true)
        #expect(info.fileSizeDisplay != nil)
        #expect(info.normalizationGainDisplay == "-6.4 dB")
        #expect(info.sourceLabel == "Jellyfin Library")
        #expect(info.jellyfinItemID == "jf-99")

        // Local fixture fallback
        let localSong = try #require(PlaybackCatalog.fixtureAlbum.songs.first)
        let localInfo = TrackInfoBuilder.build(song: localSong, locale: enUS)
        #expect(localInfo.sourceLabel == "Local Audio")
        #expect(localInfo.jellyfinItemID == nil)
        #expect(!localInfo.hasAudioDetails)
        #expect(localInfo.trackNumber == 1)
    }

    @Test func missingTrackMetadataAndCurrentFavoriteUseConsistentFallbacks() throws {
        let track = makeSyncedTrack(id: "unknown", title: "Unknown duration", year: 2018,
                                    disc: 2, track: 0, duration: 0, genres: [" \n"], isFavorite: true)
        let albumMetadata = SyncedAlbum(id: track.track.albumID, title: track.track.albumTitle,
                                        artistName: track.track.artist, genres: ["Chamber"],
                                        durationSeconds: 125)
        let catalog = PlaybackCatalog(tracks: [track], playlists: [], albums: [albumMetadata])
        let song = try #require(catalog.songsByItemID[track.id])
        let info = TrackInfoBuilder.build(song: song, syncedTrack: track, syncedAlbum: albumMetadata,
                                          isFavorite: false, locale: enUS)
        let album = AlbumPresentationBuilder.build(album: song.album, syncedAlbum: albumMetadata,
                                                   syncedTracksByItemID: catalog.syncedTracksByItemID)
        let artist = ArtistPresentationBuilder.build(name: song.artist, albums: [], songs: [song],
                                                     syncedTracksByItemID: catalog.syncedTracksByItemID)

        #expect(!info.isFavorite)
        #expect(info.genres == ["Chamber"])
        #expect(info.exactDurationSeconds == 0)
        #expect(album.totalDuration == 125)
        #expect(album.discSections.first?.totalDuration == 0)
        #expect(album.headerSummary == "2018 · 1 disc · 1 song · 2 min")
        #expect(artist.releaseYearSpan == "2018")
        #expect(artist.durationSummary == nil)
    }

    @Test func aConflictingTrackDateDoesNotReplaceTheAlbumReleaseYear() throws {
        let track = makeSyncedTrack(id: "original", title: "Original", releaseDate: "2018-03-01")
        let metadata = SyncedAlbum(id: track.track.albumID, title: track.track.albumTitle,
                                   artistName: track.track.artist, productionYear: 2024)
        let catalog = PlaybackCatalog(tracks: [track], playlists: [], albums: [metadata])
        let song = try #require(catalog.songsByItemID[track.id])
        let album = AlbumPresentationBuilder.build(album: song.album, syncedAlbum: metadata,
                                                   syncedTracksByItemID: catalog.syncedTracksByItemID, locale: enUS)
        let info = TrackInfoBuilder.build(song: song, syncedTrack: track, syncedAlbum: metadata, locale: enUS)
        #expect(album.releaseYear == "2024")
        #expect(album.releaseDateDisplay == "2024")
        #expect(info.releaseDateDisplay == "March 1, 2018")
    }

    @Test func descriptionAndFallbackArtworkHandleTitlesWithoutLetters() {
        #expect(MetadataTextNormalizer.normalizeDescription("<p>Take < 3 and > 1</p>") == "Take < 3 and > 1")
        #expect(MetadataTextNormalizer.normalizeDescription("<p>A <picture>cover</picture> note.</p>") == "A cover note.")
        let fallback = FallbackArtworkStyle.forAlbum(id: "jf:coverless", title: "…", artist: "The Quartet")
        #expect(fallback.monogram == "TQ")
    }

    @Test func artistPresentationAggregatesDescriptionYearSpanAndDuration() {
        let a1 = Album(
            id: "jf:a1",
            artist: "Nils Frahm",
            title: "Spaces",
            year: "2013",
            tracks: [Album.Track(number: 1, title: "An Aborted Beginning", duration: 2400)]
        )
        let a2 = Album(
            id: "jf:a2",
            artist: "Nils Frahm",
            title: "All Melody",
            year: "2018",
            tracks: [Album.Track(number: 1, title: "The Whole Universe Wants to Be Touched", duration: 2400)]
        )
        let syncedArtist = SyncedArtist(
            id: "art-1",
            name: "Nils Frahm",
            overview: "German musician, composer and record producer based in Berlin.",
            genres: ["Modern Classical", "Ambient"],
            primaryImageTag: "tag-123"
        )

        let presentation = ArtistPresentationBuilder.build(
            name: "Nils Frahm",
            syncedArtist: syncedArtist,
            albums: [a1, a2],
            songs: a1.songs + a2.songs
        )

        #expect(presentation.syncedArtistID == "art-1")
        #expect(presentation.primaryImageTag == "tag-123")
        #expect(presentation.description == "German musician, composer and record producer based in Berlin.")
        #expect(presentation.genres == ["Modern Classical", "Ambient"])
        #expect(presentation.releaseYearSpan == "2013–2018")
        #expect(presentation.durationSummary == "1 hr 20 min")
        #expect(presentation.summaryLine == "2 albums · 2 songs · 1 hr 20 min · 2013–2018")
    }

    // MARK: - Durations & Fallback Artwork

    @Test func durationFormattingAndFallbackArtworkAreDeterministic() {
        #expect(MetadataDurationFormatter.formatTrack(0) == "0:00")
        #expect(MetadataDurationFormatter.formatTrack(-5) == "0:00")
        #expect(MetadataDurationFormatter.formatTrack(.nan) == "0:00")
        #expect(MetadataDurationFormatter.formatTrack(65) == "1:05")
        #expect(MetadataDurationFormatter.formatTrack(3661) == "1:01:01")

        #expect(MetadataDurationFormatter.formatSummary(0) == nil)
        #expect(MetadataDurationFormatter.formatSummary(.infinity) == nil)
        #expect(MetadataDurationFormatter.formatSummary(20) == "< 1 min")
        #expect(MetadataDurationFormatter.formatSummary(2520) == "42 min")
        #expect(MetadataDurationFormatter.formatSummary(7200) == "2 hr")
        #expect(MetadataDurationFormatter.formatSummary(4680) == "1 hr 18 min")

        let albumStyle1 = FallbackArtworkStyle.forAlbum(id: "jf:abc", title: "All Melody", artist: "Nils Frahm")
        let albumStyle2 = FallbackArtworkStyle.forAlbum(id: "jf:abc", title: "All Melody", artist: "Nils Frahm")
        #expect(albumStyle1 == albumStyle2)
        #expect(albumStyle1.monogram == "AM")
        #expect(albumStyle1.symbolName == "music.note")
        #expect((0.0...1.0).contains(albumStyle1.primary.red))
        #expect((0.0...1.0).contains(albumStyle1.secondary.blue))

        let artistStyle = FallbackArtworkStyle.forArtist(id: "art-1", name: "Bonobo")
        #expect(artistStyle.monogram == "BO")
        #expect(artistStyle.symbolName == "music.mic")

        let symbolOnlyStyle = FallbackArtworkStyle.forArtist(name: "!!!")
        #expect(symbolOnlyStyle.monogram.isEmpty)
    }
}

@Suite("Artist detail selection")
struct ArtistDetailSelectionTests {
    private func album(_ id: String, _ artist: String, _ tracks: [Album.Track]) -> Album {
        Album(id: id, artist: artist, title: id, year: "", tracks: tracks)
    }

    @Test func includesAlbumAndGuestCreditsInLibraryOrder() {
        let own = album("own", "Band", [
            .init(number: 1, title: "Guest", duration: 1, artist: "Guest"),
            .init(number: 2, title: "Band", duration: 1)
        ])
        let compilation = album("mix", "Various", [
            .init(number: 1, title: "Other", duration: 1),
            .init(number: 2, title: "Band", duration: 1, artist: "BAND")
        ])
        let local = album("local", "Band", [.init(number: 1, title: "Local", duration: 1)])
        let library = Library(albums: [own, compilation], playlists: [])
        let result = ArtistDetailSelection(
            artist: " band ", library: library, fallbackAlbum: local, eligibleSongIDs: []
        )
        #expect(result.albums == [local, own, compilation])
        #expect(result.songs == own.songs + [compilation.songs[1]] + local.songs)
        #expect(BrowseEngine.topTracks(forArtist: "band", in: result.songs)
            == BrowseEngine.topTracks(forArtist: "band", in: library.songs + local.songs))
    }

    @Test func sameIDRefreshKeepsNewTrackAndExcludesIneligibleFallback() {
        let old = album("same", "Band", [
            .init(number: 1, title: "Old", duration: 1, jellyfinID: "one"),
            .init(number: 2, title: "Removed", duration: 1, jellyfinID: "two")
        ])
        let updated = album("same", "Band", [
            .init(number: 1, title: "New", duration: 1, jellyfinID: "one")
        ])
        let result = ArtistDetailSelection(
            artist: "Band", library: Library(albums: [updated], playlists: []),
            fallbackAlbum: old, eligibleSongIDs: ["jf:one"]
        )
        #expect(result.albums == [updated])
        #expect(result.songs == updated.songs)
    }
}
