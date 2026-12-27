import Foundation
import Testing
@testable import ToccataCore

@Suite("SystemActions SiriKit Media Planning")
struct SystemActionsSiriTests {
    @Test("Siri understands localized collection requests independently of the display language")
    func localizedCollections() {
        let snapshot = SystemActionsTestFixture.makeStandardSnapshot(
            favoriteSongIDs: ["jf:t2"], downloadedSongIDs: ["jf:t3"]
        ).snapshot
        let requests = [
            ("Mes favoris", "jf:t2"), ("Meine Favoriten", "jf:t2"), ("Mina favoriter", "jf:t2"),
            ("Mes téléchargements", "jf:t3"), ("Geladene Musik", "jf:t3"), ("Hämtad musik", "jf:t3")
        ]
        for (phrase, expectedID) in requests {
            let query = SiriMediaSearchQuery(mediaType: .music, mediaName: phrase)
            let plan = SiriMediaResolver.planPlayback(for: SiriPlayMediaRequest(search: query), in: snapshot)
            guard case let .replaceAndPlay(songs, _, _, _, _, _) = plan else {
                Issue.record("No songs for \(phrase)")
                continue
            }
            #expect(songs.map(\.id) == [expectedID])
        }
    }


    @Test("A resolved Siri resume rechecks current track eligibility")
    func revalidatesResolvedResume() throws {
        let online = SystemActionsTestFixture.makeStandardSnapshot(currentSongID: "jf:t1").snapshot
        let resolution = SiriMediaResolver.resolvePlayCandidates(search: nil, resumePlayback: true, in: online)
        guard case let .resolved(candidates) = resolution else {
            Issue.record("Expected Siri to resolve the current queue")
            return
        }
        let candidate = try #require(candidates.first)
        let request = SiriPlayMediaRequest(resolvedIdentifiers: [candidate.identifier], resumePlayback: true)
        #expect(SiriMediaResolver.planPlayback(for: request, in: online) == .resumeCurrentQueue)

        let offline = SystemActionsTestFixture.makeStandardSnapshot(
            isOffline: true, downloadedSongIDs: ["jf:t2"], currentSongID: "jf:t1"
        ).snapshot
        guard case .unavailableOffline = SiriMediaResolver.planPlayback(for: request, in: offline) else {
            Issue.record("Siri resumed a song that was not downloaded")
            return
        }

        let hidden = SystemActionsLibrarySnapshot(
            accountScope: online.accountScope,
            library: online.library,
            eligibleSongIDs: ["jf:t2"],
            currentSong: online.currentSong,
            hasQueueEntries: true
        )
        guard case .notFound = SiriMediaResolver.planPlayback(for: request, in: hidden) else {
            Issue.record("Siri resumed an excluded song")
            return
        }
    }

    @Test("Duplicate playlist names require a unique Siri destination")
    func rejectsAmbiguousPlaylistMutation() throws {
        let base = SystemActionsTestFixture.makeStandardSnapshot(currentSongID: "jf:t1").snapshot
        let original = try #require(base.library.playlists.first)
        let duplicate = Playlist(id: "other-playlist", title: original.title, songs: [])
        let snapshot = SystemActionsLibrarySnapshot(
            accountScope: base.accountScope,
            isSignedInOnline: true,
            library: Library(albums: base.library.albums, playlists: [original, duplicate]),
            currentSong: base.currentSong,
            hasQueueEntries: true
        )
        guard case let .disambiguate(matches) = SiriMediaResolver.resolveDestinationPlaylist(
            named: original.title, in: snapshot
        ) else {
            Issue.record("Expected both playlist matches")
            return
        }
        #expect(Set(matches.map(\.id)) == [original.id, duplicate.id])
        guard case .playlistNotFound = SiriMediaResolver.planAddToPlaylist(
            resolvedIdentifiers: [], search: nil, destinationPlaylistName: original.title, in: snapshot
        ) else {
            Issue.record("Siri chose one of two identically named playlists")
            return
        }
    }

    @Test("A title with artist or album details resolves and plays only the requested song")
    func qualifiedSongTitle() {
        let snapshot = SystemActionsTestFixture.makeStandardSnapshot().snapshot
        for query in [
            SiriMediaSearchQuery(mediaName: "Sunburst", artistName: "Aurora"),
            SiriMediaSearchQuery(mediaType: .music, mediaName: "Sunburst", albumName: "Northern Light"),
            SiriMediaSearchQuery(mediaName: "Sunbur", artistName: "Aurora")
        ] {
            let resolution = SiriMediaResolver.resolvePlayCandidates(search: query, resumePlayback: nil, in: snapshot)
            if case let .resolved(candidates) = resolution {
                #expect(candidates.map(\.kind) == [.song])
            } else {
                Issue.record("Expected a song for \(query)")
            }
            let plan = SiriMediaResolver.planPlayback(for: SiriPlayMediaRequest(search: query), in: snapshot)
            if case let .replaceAndPlay(songs, _, _, _, _, _) = plan {
                #expect(songs.map(\.id) == ["jf:t1"])
            } else {
                Issue.record("Expected song playback for \(query)")
            }
        }
    }

    @Test("An exact song wins a title tie unless Siri explicitly requests the album")
    func titleTrack() {
        let album = Album(id: "jf:album", artist: "Aurora", title: "Sunburst", year: "2026", tracks: [
            Album.Track(number: 1, title: "Sunburst", duration: 180, jellyfinID: "t1"),
            Album.Track(number: 2, title: "Afterglow", duration: 120, jellyfinID: "t2")
        ])
        let snapshot = SystemActionsLibrarySnapshot(
            accountScope: AccountScope(serverID: "server", userID: "user"),
            library: Library(albums: [album], playlists: [])
        )
        for type in [SiriMediaSearchType.unknown, .album] {
            let query = SiriMediaSearchQuery(mediaType: type, mediaName: "Sunburst", artistName: "Aurora")
            let resolution = SiriMediaResolver.resolvePlayCandidates(search: query, resumePlayback: nil, in: snapshot)
            guard case let .resolved(candidates) = resolution else {
                Issue.record("Expected a single match")
                return
            }
            #expect(candidates.first?.kind == (type == .album ? .album : .song))
        }
    }

    @Test("Resolves and plans song, album, artist, playlist, and genre playback")
    func playsSongsAlbumsArtistsPlaylistsAndGenres() {
        let fixture = SystemActionsTestFixture.makeStandardSnapshot()
        let snapshot = fixture.snapshot

        // Song
        let songPlan = SiriMediaResolver.planPlayback(
            for: SiriPlayMediaRequest(search: SiriMediaSearchQuery(mediaType: .song, mediaName: "Sunburst")),
            in: snapshot
        )
        if case let .replaceAndPlay(songs, start, shuffled, _, _, _) = songPlan {
            #expect(songs.map(\.id) == ["jf:t1"])
            #expect(start == 0)
            #expect(!shuffled)
        } else {
            Issue.record("Expected song playback plan, got \(songPlan)")
        }

        // Album
        let albumPlan = SiriMediaResolver.planPlayback(
            for: SiriPlayMediaRequest(search: SiriMediaSearchQuery(mediaType: .album, mediaName: "Northern Light", artistName: "Aurora")),
            in: snapshot
        )
        if case let .replaceAndPlay(songs, _, _, source, _, title) = albumPlan {
            #expect(songs.map(\.id) == ["jf:t1", "jf:t2"])
            #expect(source == .album("jf:alb-1"))
            #expect(title == "Northern Light")
        } else {
            Issue.record("Expected album playback plan, got \(albumPlan)")
        }

        // Artist with popular sort order returns highest play count first
        let artistPlan = SiriMediaResolver.planPlayback(
            for: SiriPlayMediaRequest(search: SiriMediaSearchQuery(mediaType: .artist, sortOrder: .popular, artistName: "Aurora")),
            in: snapshot
        )
        if case let .replaceAndPlay(songs, _, shuffled, source, _, _) = artistPlan {
            #expect(songs.first?.id == "jf:t2")
            #expect(!shuffled)
            #expect(source == .artist("Aurora"))
        } else {
            Issue.record("Expected artist playback plan, got \(artistPlan)")
        }

        // Playlist preserves playlist order and duplicate entries
        let playlistPlan = SiriMediaResolver.planPlayback(
            for: SiriPlayMediaRequest(search: SiriMediaSearchQuery(mediaType: .playlist, mediaName: "Evening Focus")),
            in: snapshot
        )
        if case let .replaceAndPlay(songs, _, _, source, _, _) = playlistPlan {
            #expect(songs.map(\.id) == ["jf:t3", "jf:t1", "jf:t3"])
            #expect(source == .playlist("pl-1"))
        } else {
            Issue.record("Expected playlist playback plan, got \(playlistPlan)")
        }

        // Genre contextual request
        let genrePlan = SiriMediaResolver.planPlayback(
            for: SiriPlayMediaRequest(search: SiriMediaSearchQuery(mediaType: .genre, genreNames: ["Ambient"])),
            in: snapshot
        )
        if case let .replaceAndPlay(songs, _, shuffled, source, _, _) = genrePlan {
            #expect(Set(songs.map(\.id)) == Set(["jf:t1", "jf:t2"]))
            #expect(shuffled)
            #expect(source == .genre("Ambient"))
        } else {
            Issue.record("Expected genre playback plan, got \(genrePlan)")
        }
    }

    @Test("Handles contextual requests: favorites, downloads, recently added, most played, and currently playing")
    func handlesContextualRequests() {
        let fixture = SystemActionsTestFixture.makeStandardSnapshot(
            favoriteSongIDs: ["jf:t2"],
            downloadedSongIDs: ["jf:t3"],
            currentSongID: "jf:t1"
        )
        let snapshot = fixture.snapshot

        // Favorites ("play my favorites")
        let favPlan = SiriMediaResolver.planPlayback(
            for: SiriPlayMediaRequest(search: SiriMediaSearchQuery(mediaType: .music, reference: .my)),
            in: snapshot
        )
        if case let .replaceAndPlay(songs, _, shuffled, _, _, title) = favPlan {
            #expect(songs.map(\.id) == ["jf:t2"])
            #expect(shuffled)
            #expect(title == "Favorites")
        } else {
            Issue.record("Expected favorites plan, got \(favPlan)")
        }

        // Downloads ("play my downloads")
        let dlPlan = SiriMediaResolver.planPlayback(
            for: SiriPlayMediaRequest(search: SiriMediaSearchQuery(mediaType: .music, mediaName: "my downloads")),
            in: snapshot
        )
        if case let .replaceAndPlay(songs, _, _, _, _, title) = dlPlan {
            #expect(songs.map(\.id) == ["jf:t3"])
            #expect(title == "Downloads")
        } else {
            Issue.record("Expected downloads plan, got \(dlPlan)")
        }

        // Newest / Recently Added
        let newestPlan = SiriMediaResolver.planPlayback(
            for: SiriPlayMediaRequest(search: SiriMediaSearchQuery(mediaType: .music, sortOrder: .newest)),
            in: snapshot
        )
        if case let .replaceAndPlay(songs, _, _, _, _, title) = newestPlan {
            #expect(songs.first?.album.id == "jf:alb-2")
            #expect(title == "Recently Added")
        } else {
            Issue.record("Expected recently added plan, got \(newestPlan)")
        }

        // Currently playing context ("play more by this artist")
        let moreByArtist = SiriMediaResolver.planPlayback(
            for: SiriPlayMediaRequest(search: SiriMediaSearchQuery(mediaType: .artist, reference: .currentlyPlaying)),
            in: snapshot
        )
        if case let .replaceAndPlay(songs, _, _, source, _, _) = moreByArtist {
            #expect(Set(songs.map(\.id)) == Set(["jf:t1", "jf:t2"]))
            #expect(source == .artist("Aurora"))
        } else {
            Issue.record("Expected currently playing artist plan, got \(moreByArtist)")
        }
    }

    @Test("Preserves queue for resume, playNext, and playLater")
    func preservesQueueForResumeAndEnqueue() {
        let fixture = SystemActionsTestFixture.makeStandardSnapshot(currentSongID: "jf:t1")
        let snapshot = fixture.snapshot

        // Resume preserves existing queue
        let resumePlan = SiriMediaResolver.planPlayback(
            for: SiriPlayMediaRequest(resumePlayback: true),
            in: snapshot
        )
        #expect(resumePlan == .resumeCurrentQueue)

        // Play Next enqueues without replacing queue
        let nextPlan = SiriMediaResolver.planPlayback(
            for: SiriPlayMediaRequest(
                search: SiriMediaSearchQuery(mediaType: .song, mediaName: "Echoes"),
                placement: .playNext
            ),
            in: snapshot
        )
        if case let .enqueue(songs, placement, _) = nextPlan {
            #expect(songs.map(\.id) == ["jf:t3"])
            #expect(placement == .playNext)
        } else {
            Issue.record("Expected playNext enqueue plan, got \(nextPlan)")
        }

        // Play Later enqueues at end without replacing queue
        let laterPlan = SiriMediaResolver.planPlayback(
            for: SiriPlayMediaRequest(
                search: SiriMediaSearchQuery(mediaType: .album, mediaName: "Deep Drift"),
                placement: .playLater
            ),
            in: snapshot
        )
        if case let .enqueue(songs, placement, _) = laterPlan {
            #expect(songs.map(\.id) == ["jf:t3"])
            #expect(placement == .playLater)
        } else {
            Issue.record("Expected playLater enqueue plan, got \(laterPlan)")
        }
    }

    @Test("Respects exclusions, offline downloads, and cross-account identifier scoping")
    func enforcesExclusionsOfflineAndAccountIsolation() {
        let ignoredFixture = SystemActionsTestFixture.makeStandardSnapshot(ignoredSongIDs: ["jf:t2"])
        let ignoredSongPlan = SiriMediaResolver.planPlayback(
            for: SiriPlayMediaRequest(search: SiriMediaSearchQuery(mediaType: .song, mediaName: "Frost")),
            in: ignoredFixture.snapshot
        )
        if case .notFound = ignoredSongPlan {
            // Expected: ignored track is never resolved
        } else {
            Issue.record("Ignored song should not resolve, got \(ignoredSongPlan)")
        }

        // Offline mode rejects non-downloaded album with unavailableOffline
        let offlineFixture = SystemActionsTestFixture.makeStandardSnapshot(
            isSignedInOnline: false,
            isOffline: true,
            downloadedSongIDs: ["jf:t3"]
        )
        let offlineAlbum = SiriMediaResolver.planPlayback(
            for: SiriPlayMediaRequest(search: SiriMediaSearchQuery(mediaType: .album, mediaName: "Northern Light")),
            in: offlineFixture.snapshot
        )
        if case .unavailableOffline = offlineAlbum {
            // Expected
        } else {
            Issue.record("Expected unavailableOffline, got \(offlineAlbum)")
        }

        // Account A's resolved identifier must fail with accountMismatch under Account B
        let accountA = SystemActionsTestFixture.makeStandardSnapshot(userID: "user-a")
        let accountB = SystemActionsTestFixture.makeStandardSnapshot(userID: "user-b")
        let resolvedA = SiriMediaResolver.resolvePlayCandidates(
            search: SiriMediaSearchQuery(mediaType: .song, mediaName: "Sunburst"),
            resumePlayback: nil,
            in: accountA.snapshot
        )
        guard case let .resolved(candidates) = resolvedA, let idA = candidates.first?.identifier else {
            Issue.record("Expected resolved candidate for account A")
            return
        }
        let crossAccountPlan = SiriMediaResolver.planPlayback(
            for: SiriPlayMediaRequest(resolvedIdentifiers: [idA]),
            in: accountB.snapshot
        )
        #expect(crossAccountPlan == .accountMismatch)
    }

    @Test("Plans favorite/unfavorite updates and playlist additions while preserving queue")
    func plansAffinityAndPlaylistAdditions() {
        let fixture = SystemActionsTestFixture.makeStandardSnapshot(currentSongID: "jf:t1")
        let snapshot = fixture.snapshot

        // Like currently playing track
        let likeCurrent = SiriMediaResolver.planAffinityUpdate(
            resolvedIdentifiers: [],
            search: SiriMediaSearchQuery(reference: .currentlyPlaying),
            affinity: .like,
            in: snapshot
        )
        if case let .updateFavorite(target, isFavorite, title) = likeCurrent {
            #expect(target.kind == .song)
            #expect(target.itemID == "t1")
            #expect(isFavorite == true)
            #expect(title == "Sunburst")
        } else {
            Issue.record("Expected song favorite update, got \(likeCurrent)")
        }

        // Dislike named album maps to unfavorite
        let unlikeAlbum = SiriMediaResolver.planAffinityUpdate(
            resolvedIdentifiers: [],
            search: SiriMediaSearchQuery(mediaType: .album, mediaName: "Northern Light"),
            affinity: .dislike,
            in: snapshot
        )
        if case let .updateFavorite(target, isFavorite, _) = unlikeAlbum {
            #expect(target.kind == .album)
            #expect(target.itemID == "alb-1")
            #expect(isFavorite == false)
        } else {
            Issue.record("Expected album unfavorite update, got \(unlikeAlbum)")
        }

        for type in [SiriMediaSearchType.artist, .playlist, .genre] {
            let plan = SiriMediaResolver.planAddToPlaylist(
                resolvedIdentifiers: [], search: SiriMediaSearchQuery(mediaType: type, mediaName: "Sunburst"),
                destinationPlaylistName: "Evening Focus", in: snapshot
            )
            guard case .mediaNotFound = plan else {
                Issue.record("Unexpected title fallback for \(type)")
                continue
            }
        }

        // Add currently playing song to named playlist
        let addPlan = SiriMediaResolver.planAddToPlaylist(
            resolvedIdentifiers: [],
            search: nil,
            destinationPlaylistName: "Evening Focus",
            in: snapshot
        )
        if case let .add(songs, playlistID, playlistTitle, sourceTitle) = addPlan {
            #expect(songs.map(\.id) == ["jf:t1"])
            #expect(playlistID == "pl-1")
            #expect(playlistTitle == "Evening Focus")
            #expect(sourceTitle == "Sunburst")
        } else {
            Issue.record("Expected playlist addition plan, got \(addPlan)")
        }

        // Unknown destination playlist fails cleanly without unsolicited creation
        let missingPlaylist = SiriMediaResolver.planAddToPlaylist(
            resolvedIdentifiers: [],
            search: nil,
            destinationPlaylistName: "Nonexistent Mix",
            in: snapshot
        )
        if case .playlistNotFound = missingPlaylist {
            // Expected
        } else {
            Issue.record("Expected playlistNotFound, got \(missingPlaylist)")
        }

        // Offline account cannot mutate favorites or playlists
        let offline = SystemActionsTestFixture.makeStandardSnapshot(
            isSignedInOnline: false,
            isOffline: true,
            currentSongID: "jf:t1"
        )
        #expect(
            SiriMediaResolver.planAffinityUpdate(resolvedIdentifiers: [], search: nil, affinity: .like, in: offline.snapshot)
                == .requiresOnlineAccount
        )
        #expect(
            SiriMediaResolver.planAddToPlaylist(resolvedIdentifiers: [], search: nil, destinationPlaylistName: "Evening Focus", in: offline.snapshot)
                == .requiresOnlineAccount
        )
    }
}
