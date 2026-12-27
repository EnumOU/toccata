import Foundation
import Testing
@testable import ToccataCore

@Suite("SystemActionsURL & Navigation")
struct SystemActionsURLTests {

    @Test func collectionPreservesOrderAndEligibility() {
        let library = SystemActionsTestFixture.makeStandardSnapshot().snapshot.library
        let members = Array(library.albums.reversed()) + [library.albums[0]]
        let collection = LibraryAlbumCollection(id: "box", title: "Box", albums: members)
        let snapshot = SystemActionsLibrarySnapshot(library: library, albumCollections: [collection], eligibleSongIDs: ["jf:t1"])
        guard case let .destination(.collection(result)) = SystemNavigationResolver.resolve(.collection(id: "box"), in: snapshot) else {
            Issue.record("Missing collection")
            return
        }
        #expect(result.albums.flatMap(\.songs).map(\.id) == ["jf:t1", "jf:t1"])
    }

    @Test("Parses canonical navigational toccata:// URLs including now-playing")
    func parsesSafeNavigationalRoutes() {
        let cases: [(String, SystemNavigationRoute)] = [
            ("toccata://", .home),
            ("toccata://home", .home),
            ("toccata://now-playing", .nowPlaying),
            ("toccata://nowplaying", .nowPlaying),
            ("toccata://library", .library),
            ("toccata://favorites", .favorites),
            ("toccata://downloads", .downloads),
            ("toccata://albums", .albums),
            ("toccata://artists", .artists),
            ("toccata://songs", .songs),
            ("toccata://genres", .genres),
            ("toccata://playlists", .playlists),
            ("toccata://collections", .collections),
            ("toccata://search", .search(query: nil)),
            ("toccata://search?q=ambient%20piano", .search(query: "ambient piano")),
            ("toccata://album/jf:alb-1", .album(id: "jf:alb-1")),
            ("toccata://artist/Nils%20Frahm", .artist(name: "Nils Frahm")),
            ("toccata://artist/AC%2FDC", .artist(name: "AC/DC")),
            ("toccata://playlist/pl-42", .playlist(id: "pl-42")),
            ("toccata://song/jf:trk-7", .song(id: "jf:trk-7")),
            ("toccata://song/local-fixtures%2F1", .song(id: "local-fixtures/1")),
            ("toccata://genre/Electronic", .genre(name: "Electronic")),
            ("toccata://collection/col-9", .collection(id: "col-9"))
        ]

        for (raw, expected) in cases {
            let url = URL(string: raw)!
            #expect(SystemActionsURL.parse(url) == .route(expected), "Failed for \(raw)")
        }
    }

    @Test("Round-trips built URLs through parse")
    func roundTripsCanonicalRoutes() {
        let routes: [SystemNavigationRoute] = [
            .home,
            .nowPlaying,
            .library,
            .search(query: nil),
            .search(query: "Björk — Vespertine"),
            .favorites,
            .downloads,
            .albums,
            .artists,
            .songs,
            .genres,
            .playlists,
            .collections,
            .album(id: "jf:album-123"),
            .artist(name: "AC/DC"),
            .artist(name: "...And You Will Know Us by the Trail of Dead"),
            .artist(name: "A\u{200F}B"),
            .search(query: "👩‍🎤"),
            .playlist(id: "pl-99"),
            .song(id: "jf:song-55"),
            .song(id: "local-fixtures/2"),
            .genre(name: "R&B / Soul"),
            .collection(id: "col-7")
        ]

        for route in routes {
            let url = SystemActionsURL.url(for: route)
            #expect(url != nil, "Expected valid URL for \(route)")
            if let url {
                #expect(SystemActionsURL.parse(url) == .route(route), "Round-trip mismatch for \(url.absoluteString)")
            }
        }
    }

    @Test("Rejects unsolicited mutation routes and mutation query parameters")
    func rejectsMutationAttempts() {
        let mutationURLs = [
            "toccata://play",
            "toccata://play/jf:trk-1",
            "toccata://pause",
            "toccata://shuffle",
            "toccata://quick-play",
            "toccata://favorite/jf:trk-1",
            "toccata://unfavorite/jf:trk-1",
            "toccata://delete/pl-1",
            "toccata://playlist-add/pl-1",
            "toccata://switch-address",
            "toccata://hostname/alternate",
            "toccata://eq/rock",
            "toccata://signout",
            "toccata://sign-out",
            "toccata://now-playing?action=play",
            "toccata://album/jf:alb-1?autoplay=true",
            "toccata://album/jf:alb-1?shuffle=1",
            "toccata://song/jf:trk-1?favorite=true",
            "toccata://search?q=jazz&play=1",
            "toccata://home?token=secret"
        ]

        for raw in mutationURLs {
            let url = URL(string: raw)!
            #expect(SystemActionsURL.parse(url) == .rejected(.mutationNotAllowed), "Should block mutation URL: \(raw)")
        }
    }

    @Test("Rejects wrong schemes, credentials, traversal, extra path segments, and unknown parameters")
    func rejectsUnsafeAndMalformedURLs() {
        #expect(SystemActionsURL.url(for: .artist(name: "a/../b")) == nil)
        #expect(SystemActionsURL.parse(URL(string: "toccata://artist/a%2F%2E%2E%2Fb")!) == .rejected(.unsafeOrMalformedPath))
        #expect(SystemActionsURL.parse(URL(string: "toccata://artist/a%01b")!) == .rejected(.unsafeOrMalformedPath))
        #expect(SystemActionsURL.parse(URL(string: "https://toccata.app/now-playing")!) == .rejected(.unsupportedScheme))
        #expect(SystemActionsURL.parse(URL(string: "toccata://user:pass@now-playing")!) == .rejected(.embeddedCredentialsNotAllowed))
        #expect(SystemActionsURL.parse(URL(string: "toccata://now-playing:8080")!) == .rejected(.embeddedCredentialsNotAllowed))
        #expect(SystemActionsURL.parse(URL(string: "toccata://album/..%2Fsecret")!) == .rejected(.unsafeOrMalformedPath))
        #expect(SystemActionsURL.parse(URL(string: "toccata://album/a/b")!) == .rejected(.unsafeOrMalformedPath))
        #expect(SystemActionsURL.parse(URL(string: "toccata://album")!) == .rejected(.missingIdentifier))
        #expect(SystemActionsURL.parse(URL(string: "toccata://now-playing/extra")!) == .rejected(.unsafeOrMalformedPath))
        #expect(SystemActionsURL.parse(URL(string: "toccata://home?foo=bar")!) == .rejected(.unsupportedQueryParameter("foo")))
        #expect(SystemActionsURL.parse(URL(string: "toccata://search?foo=bar")!) == .rejected(.unsupportedQueryParameter("foo")))
        #expect(SystemActionsURL.parse(URL(string: "toccata://unknown-screen")!) == .rejected(.unknownRoute))
        #expect(SystemActionsURL.parse(URL(string: "toccata://now-playing#frag")!) == .rejected(.unsafeOrMalformedPath))

        let huge = String(repeating: "a", count: SystemActionsURL.maxQueryLength + 10)
        #expect(SystemActionsURL.parse(URL(string: "toccata://search?q=\(huge)")!) == .rejected(.queryTooLong))
    }

    @Test("Navigation resolver respects exclusions and account scoping")
    func navigationResolverRespectsExclusions() {
        let fixture = SystemActionsTestFixture.makeStandardSnapshot(ignoredSongIDs: ["jf:t2"])

        // Eligible album resolves with excluded track already omitted
        let albumResult = SystemNavigationResolver.resolve(.album(id: "jf:alb-1"), in: fixture.snapshot)
        if case let .destination(.album(album)) = albumResult {
            #expect(album.id == "jf:alb-1")
            #expect(album.songs.map(\.id) == ["jf:t1"])
        } else {
            Issue.record("Expected eligible album destination, got \(albumResult)")
        }

        // Ignored song does not resolve
        #expect(SystemNavigationResolver.resolve(.song(id: "jf:t2"), in: fixture.snapshot) == .itemNotFound(.song(id: "jf:t2")))

        // Eligible song resolves to its song and parent album
        let songResult = SystemNavigationResolver.resolve(.song(id: "jf:t1"), in: fixture.snapshot)
        if case let .destination(.song(song, album)) = songResult {
            #expect(song.id == "jf:t1")
            #expect(album.id == "jf:alb-1")
        } else {
            Issue.record("Expected eligible song destination, got \(songResult)")
        }

        // Now Playing always resolves safely
        #expect(SystemNavigationResolver.resolve(.nowPlaying, in: fixture.snapshot) == .destination(.nowPlaying))
    }
}
