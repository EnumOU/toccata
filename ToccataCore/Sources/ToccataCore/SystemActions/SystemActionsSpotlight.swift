import CryptoKit
import Foundation

// MARK: - CoreSpotlight Scoped Identifier & Domain Codec

public enum SpotlightItemKind: String, CaseIterable, Codable, Hashable, Sendable {
    case album
    case artist
    case playlist
    case song
}

/// Decoded account-scoped CoreSpotlight item identifier.
///
/// Format: `toccata.cs.v1.<scopeStorageKey>.<kind>.<base64url(rawID)>`
/// Uses `AccountScope.storageKey` (SHA-256 hex digest) so raw server IDs, user IDs,
/// and hostnames never appear in Spotlight identifiers or domain names.
public struct SpotlightItemIdentifier: Equatable, Hashable, Sendable {
    public static let identifierPrefix = "toccata.cs.v1"
    public static let domainPrefix = "toccata.cs.v1.domain"

    public let scopeStorageKey: String
    public let kind: SpotlightItemKind
    public let rawID: String

    public init(scopeStorageKey: String, kind: SpotlightItemKind, rawID: String) {
        self.scopeStorageKey = scopeStorageKey
        self.kind = kind
        self.rawID = rawID
    }

    public init(scope: AccountScope, kind: SpotlightItemKind, rawID: String) {
        self.init(scopeStorageKey: scope.storageKey, kind: kind, rawID: rawID)
    }

    public var uniqueIdentifier: String {
        let encoded = Data(rawID.utf8).base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
        return "\(Self.identifierPrefix).\(scopeStorageKey).\(kind.rawValue).\(encoded)"
    }

    public var domainIdentifier: String {
        Self.domainIdentifier(forScopeStorageKey: scopeStorageKey)
    }

    public static func domainIdentifier(for scope: AccountScope) -> String {
        domainIdentifier(forScopeStorageKey: scope.storageKey)
    }

    public static func domainIdentifier(forScopeStorageKey storageKey: String) -> String {
        "\(domainPrefix).\(storageKey)"
    }

    public static func decode(_ uniqueIdentifier: String) -> SpotlightItemIdentifier? {
        let prefix = "\(identifierPrefix)."
        guard uniqueIdentifier.hasPrefix(prefix) else { return nil }
        let remainder = String(uniqueIdentifier.dropFirst(prefix.count))
        let parts = remainder.split(separator: ".", maxSplits: 2, omittingEmptySubsequences: false)
        guard parts.count == 3 else { return nil }
        let scopeKey = String(parts[0])
        guard !scopeKey.isEmpty,
              let kind = SpotlightItemKind(rawValue: String(parts[1])),
              !parts[2].isEmpty else {
            return nil
        }

        var base64 = String(parts[2])
            .replacingOccurrences(of: "-", with: "+")
            .replacingOccurrences(of: "_", with: "/")
        let mod = base64.count % 4
        if mod > 0 {
            base64 += String(repeating: "=", count: 4 - mod)
        }
        guard let data = Data(base64Encoded: base64),
              let rawID = String(data: data, encoding: .utf8),
              !rawID.isEmpty else {
            return nil
        }
        return SpotlightItemIdentifier(scopeStorageKey: scopeKey, kind: kind, rawID: rawID)
    }
}

// MARK: - Indexed Record & Diff Models

/// Platform-independent CoreSpotlight record ready to map into `CSSearchableItem`.
public struct SpotlightIndexRecord: Identifiable, Equatable, Hashable, Sendable {
    public let uniqueIdentifier: String
    public let domainIdentifier: String
    public let kind: SpotlightItemKind
    public let rawID: String
    public let title: String
    public let subtitle: String?
    public let artistName: String?
    public let albumTitle: String?
    public let genres: [String]
    public let keywords: [String]
    public let durationSeconds: Double?
    public let artworkAlbumID: String?
    public let navigationURL: URL?
    public let contentFingerprint: String

    public var id: String { uniqueIdentifier }

    public init(
        uniqueIdentifier: String,
        domainIdentifier: String,
        kind: SpotlightItemKind,
        rawID: String,
        title: String,
        subtitle: String?,
        artistName: String?,
        albumTitle: String?,
        genres: [String],
        keywords: [String],
        durationSeconds: Double?,
        artworkAlbumID: String?,
        navigationURL: URL?
    ) {
        self.uniqueIdentifier = uniqueIdentifier
        self.domainIdentifier = domainIdentifier
        self.kind = kind
        self.rawID = rawID
        self.title = title
        self.subtitle = subtitle
        self.artistName = artistName
        self.albumTitle = albumTitle
        self.genres = genres
        self.keywords = keywords
        self.durationSeconds = durationSeconds
        self.artworkAlbumID = artworkAlbumID
        self.navigationURL = navigationURL
        self.contentFingerprint = Self.computeFingerprint(
            uniqueIdentifier: uniqueIdentifier,
            title: title,
            subtitle: subtitle,
            artistName: artistName,
            albumTitle: albumTitle,
            genres: genres,
            keywords: keywords,
            durationSeconds: durationSeconds,
            artworkAlbumID: artworkAlbumID
        )
    }

    private static func computeFingerprint(
        uniqueIdentifier: String,
        title: String,
        subtitle: String?,
        artistName: String?,
        albumTitle: String?,
        genres: [String],
        keywords: [String],
        durationSeconds: Double?,
        artworkAlbumID: String?
    ) -> String {
        let durationBucket = durationSeconds.map { String(Int($0.rounded())) } ?? ""
        let payload = [
            uniqueIdentifier,
            title,
            subtitle ?? "",
            artistName ?? "",
            albumTitle ?? "",
            genres.joined(separator: ","),
            keywords.joined(separator: ","),
            durationBucket,
            artworkAlbumID ?? ""
        ].joined(separator: "\u{001F}")
        let digest = SHA256.hash(data: Data(payload.utf8))
        let hex = Array("0123456789abcdef".utf8)
        var bytes = [UInt8]()
        bytes.reserveCapacity(32)
        for byte in digest.prefix(16) {
            bytes.append(hex[Int(byte >> 4)])
            bytes.append(hex[Int(byte & 15)])
        }
        return String(decoding: bytes, as: UTF8.self)
    }
}

/// Persisted or in-memory state of the last CoreSpotlight index pass for differential updates.
public struct SpotlightIndexState: Equatable, Codable, Sendable {
    public let scopeStorageKey: String?
    public let fingerprintsByID: [String: String]

    public static let empty = SpotlightIndexState(scopeStorageKey: nil, fingerprintsByID: [:])

    public init(scopeStorageKey: String?, fingerprintsByID: [String: String]) {
        self.scopeStorageKey = scopeStorageKey
        self.fingerprintsByID = fingerprintsByID
    }
}

/// Differential CoreSpotlight mutation plan produced by `SpotlightIndexPlanner`.
public struct SpotlightIndexDiff: Equatable, Sendable {
    public let deleteAllItems: Bool
    public let deleteDomainIdentifiers: [String]
    public let deleteUniqueIdentifiers: [String]
    public let upsertRecords: [SpotlightIndexRecord]
    public let nextState: SpotlightIndexState

    public var isEmpty: Bool {
        !deleteAllItems
            && deleteDomainIdentifiers.isEmpty
            && deleteUniqueIdentifiers.isEmpty
            && upsertRecords.isEmpty
    }

    public init(
        deleteAllItems: Bool = false,
        deleteDomainIdentifiers: [String] = [],
        deleteUniqueIdentifiers: [String] = [],
        upsertRecords: [SpotlightIndexRecord] = [],
        nextState: SpotlightIndexState
    ) {
        self.deleteAllItems = deleteAllItems
        self.deleteDomainIdentifiers = deleteDomainIdentifiers
        self.deleteUniqueIdentifiers = deleteUniqueIdentifiers
        self.upsertRecords = upsertRecords
        self.nextState = nextState
    }
}

/// Result of resolving an incoming CoreSpotlight continuation (`CSSearchableItemActionType`).
public enum SpotlightContinuationResolution: Equatable, Sendable {
    case navigate(SystemNavigationRoute)
    case staleAccountScope(scopeStorageKey: String)
    case itemUnavailable
    case invalidIdentifier
}

// MARK: - CoreSpotlight Index Planner & Continuation Router

public enum SpotlightIndexPlanner: Sendable {
    /// Index every visible track. Explicitly limited requests prioritize favorites and play counts.
    public static let defaultMaxSongRecords = Int.max

    /// Builds account-scoped, exclusion-respecting Spotlight records for an authenticated account.
    /// Returns an empty array when signed out (`accountScope == nil`).
    public static func buildRecords(
        from snapshot: SystemActionsLibrarySnapshot,
        maxSongs: Int = defaultMaxSongRecords,
        includeNavigationURLs: Bool = true
    ) -> [SpotlightIndexRecord] {
        buildRecords(from: snapshot, maxSongs: maxSongs, includeNavigationURLs: includeNavigationURLs, partition: .all)
    }

    fileprivate enum Partition { case all, catalog, playlists }

    private static func buildRecords(
        from snapshot: SystemActionsLibrarySnapshot, maxSongs: Int, includeNavigationURLs: Bool, partition: Partition
    ) -> [SpotlightIndexRecord] {
        guard let scope = snapshot.accountScope else { return [] }
        if partition == .playlists {
            return playlistRecords(from: snapshot, scope: scope, includeNavigationURLs: includeNavigationURLs)
        }
        let domain = SpotlightItemIdentifier.domainIdentifier(for: scope)

        var records: [SpotlightIndexRecord] = []
        let eligibleAlbums = snapshot.eligibleAlbums

        // 1. Albums
        for album in eligibleAlbums {
            let identifier = SpotlightItemIdentifier(scope: scope, kind: .album, rawID: album.id)
            let synced = snapshot.browseMetadata.syncedAlbum(for: album)
            let genres = synced?.genres ?? []
            var keywords: [String] = [album.title, album.artist, String(localized: "Album")]
            if !album.year.isEmpty { keywords.append(album.year) }
            keywords.append(contentsOf: genres)
            keywords.append(contentsOf: album.songs.prefix(20).map(\.title))

            let duration = album.songs.reduce(0.0) { $0 + $1.duration }
            let subtitle = album.year.isEmpty ? album.artist : "\(album.artist) · \(album.year)"

            records.append(SpotlightIndexRecord(
                uniqueIdentifier: identifier.uniqueIdentifier,
                domainIdentifier: domain,
                kind: .album,
                rawID: album.id,
                title: album.title,
                subtitle: subtitle,
                artistName: album.artist,
                albumTitle: album.title,
                genres: genres,
                keywords: deduplicateKeywords(keywords),
                durationSeconds: duration > 0 ? duration : nil,
                artworkAlbumID: album.id,
                navigationURL: includeNavigationURLs ? SystemActionsURL.url(for: .album(id: album.id)) : nil
            ))
        }

        // 2. Artists
        for artist in snapshot.eligibleArtists {
            let identifier = SpotlightItemIdentifier(scope: scope, kind: .artist, rawID: artist.name)
            let subtitle: String
            if artist.albums.isEmpty {
                subtitle = artist.songs.count == 1
                    ? String(localized: "Artist · 1 song")
                    : String(localized: "Artist · \(artist.songs.count) songs")
            } else {
                subtitle = artist.albums.count == 1
                    ? String(localized: "Artist · 1 album")
                    : String(localized: "Artist · \(artist.albums.count) albums")
            }
            var keywords: [String] = [artist.name, String(localized: "Artist")]
            keywords.append(contentsOf: artist.genres)
            keywords.append(contentsOf: artist.albums.prefix(12).map(\.title))

            records.append(SpotlightIndexRecord(
                uniqueIdentifier: identifier.uniqueIdentifier,
                domainIdentifier: domain,
                kind: .artist,
                rawID: artist.name,
                title: artist.name,
                subtitle: subtitle,
                artistName: artist.name,
                albumTitle: nil,
                genres: artist.genres,
                keywords: deduplicateKeywords(keywords),
                durationSeconds: nil,
                artworkAlbumID: artist.albums.first?.id,
                navigationURL: includeNavigationURLs ? SystemActionsURL.url(for: .artist(name: artist.name)) : nil
            ))
        }

        if partition != .catalog {
            records += playlistRecords(from: snapshot, scope: scope, includeNavigationURLs: includeNavigationURLs)
        }

        // 4. Songs (deterministic prioritization: favorites + most played + library order, capped at maxSongs)
        if maxSongs > 0 {
            let eligible = snapshot.eligibleSongs
            let rankedSongs = eligible.count <= maxSongs ? eligible : eligible.enumerated().sorted { lhs, rhs in
                let leftFav = snapshot.favoriteSongIDs.contains(lhs.element.id)
                let rightFav = snapshot.favoriteSongIDs.contains(rhs.element.id)
                if leftFav != rightFav { return leftFav }
                let leftPlays = snapshot.browseMetadata.syncedTrack(for: lhs.element)?.playCount ?? 0
                let rightPlays = snapshot.browseMetadata.syncedTrack(for: rhs.element)?.playCount ?? 0
                if leftPlays != rightPlays { return leftPlays > rightPlays }
                return lhs.offset < rhs.offset
            }.prefix(maxSongs).map(\.element)

            for song in rankedSongs {
                let identifier = SpotlightItemIdentifier(scope: scope, kind: .song, rawID: song.id)
                let genres = snapshot.browseMetadata.syncedTrack(for: song)?.genres ?? []
                var keywords: [String] = [song.title, song.artist, song.album.title, String(localized: "Song")]
                keywords.append(contentsOf: genres)
                let subtitle = "\(song.artist) · \(song.album.title)"

                records.append(SpotlightIndexRecord(
                    uniqueIdentifier: identifier.uniqueIdentifier,
                    domainIdentifier: domain,
                    kind: .song,
                    rawID: song.id,
                    title: song.title,
                    subtitle: subtitle,
                    artistName: song.artist,
                    albumTitle: song.album.title,
                    genres: genres,
                    keywords: deduplicateKeywords(keywords),
                    durationSeconds: song.duration > 0 ? song.duration : nil,
                    artworkAlbumID: song.album.id,
                    navigationURL: includeNavigationURLs ? SystemActionsURL.url(for: .song(id: song.id)) : nil
                ))
            }
        }

        return records
    }

    private static func playlistRecords(
        from snapshot: SystemActionsLibrarySnapshot, scope: AccountScope, includeNavigationURLs: Bool
    ) -> [SpotlightIndexRecord] {
        let domain = SpotlightItemIdentifier.domainIdentifier(for: scope)
        // 3. Playlists
        return snapshot.eligiblePlaylists.map { playlist in
            let identifier = SpotlightItemIdentifier(scope: scope, kind: .playlist, rawID: playlist.id)
            let count = playlist.songs.count
            let subtitle = count == 1
                ? String(localized: "Playlist · 1 song")
                : String(localized: "Playlist · \(count) songs")
            let duration = playlist.songs.reduce(0.0) { $0 + $1.duration }
            var keywords: [String] = [playlist.title, String(localized: "Playlist")]
            keywords.append(contentsOf: playlist.songs.prefix(15).map(\.title))

            return SpotlightIndexRecord(
                uniqueIdentifier: identifier.uniqueIdentifier,
                domainIdentifier: domain,
                kind: .playlist,
                rawID: playlist.id,
                title: playlist.title,
                subtitle: subtitle,
                artistName: nil,
                albumTitle: nil,
                genres: [],
                keywords: deduplicateKeywords(keywords),
                durationSeconds: duration > 0 ? duration : nil,
                artworkAlbumID: playlist.songs.first?.album.id,
                navigationURL: includeNavigationURLs ? SystemActionsURL.url(for: .playlist(id: playlist.id)) : nil
            )
        }
    }

    /// Computes minimal Spotlight mutations between `previousState` and the current `snapshot`.
    ///
    /// - Signed out (`accountScope == nil`): deletes all Toccata Spotlight items.
    /// - Account switched: deletes the previous account's domain and indexes the new account.
    /// - Same account: deletes removed/excluded IDs and upserts only added or changed records.
    public static func diff(
        previousState: SpotlightIndexState,
        snapshot: SystemActionsLibrarySnapshot,
        maxSongs: Int = defaultMaxSongRecords,
        includeNavigationURLs: Bool = true
    ) -> SpotlightIndexDiff {
        diff(previousState: previousState, snapshot: snapshot, maxSongs: maxSongs,
             includeNavigationURLs: includeNavigationURLs, partition: .all)
    }

    fileprivate static func diff(
        previousState: SpotlightIndexState, snapshot: SystemActionsLibrarySnapshot,
        maxSongs: Int, includeNavigationURLs: Bool, partition: Partition
    ) -> SpotlightIndexDiff {
        guard let activeScope = snapshot.accountScope else {
            let domains = previousState.scopeStorageKey.map {
                [SpotlightItemIdentifier.domainIdentifier(forScopeStorageKey: $0)]
            } ?? []
            return SpotlightIndexDiff(
                deleteAllItems: true,
                deleteDomainIdentifiers: domains,
                deleteUniqueIdentifiers: [],
                upsertRecords: [],
                nextState: .empty
            )
        }

        let newRecords = buildRecords(from: snapshot, maxSongs: maxSongs, includeNavigationURLs: includeNavigationURLs, partition: partition)
        let newFingerprints = Dictionary(
            newRecords.lazy.map { ($0.uniqueIdentifier, $0.contentFingerprint) },
            uniquingKeysWith: { first, _ in first }
        )
        let nextState = SpotlightIndexState(
            scopeStorageKey: activeScope.storageKey,
            fingerprintsByID: newFingerprints
        )

        // Account switched: wipe prior account's domain completely and index all records for active scope.
        if previousState.scopeStorageKey != activeScope.storageKey {
            let staleDomains = previousState.scopeStorageKey.map {
                [SpotlightItemIdentifier.domainIdentifier(forScopeStorageKey: $0)]
            } ?? []
            return SpotlightIndexDiff(
                deleteAllItems: false,
                deleteDomainIdentifiers: staleDomains,
                deleteUniqueIdentifiers: [],
                upsertRecords: newRecords,
                nextState: nextState
            )
        }

        // Same account: incremental diff.
        let removedIDs = previousState.fingerprintsByID.keys
            .filter { newFingerprints[$0] == nil }
            .sorted()

        let changedRecords = newRecords.filter { record in
            previousState.fingerprintsByID[record.uniqueIdentifier] != record.contentFingerprint
        }

        return SpotlightIndexDiff(
            deleteAllItems: false,
            deleteDomainIdentifiers: [],
            deleteUniqueIdentifiers: removedIDs,
            upsertRecords: changedRecords,
            nextState: nextState
        )
    }

    /// Resolves a CoreSpotlight continuation identifier strictly within the active account's
    /// eligible library, returning only safe navigational routes (never unsolicited mutations).
    public static func resolveContinuation(
        uniqueIdentifier: String,
        in snapshot: SystemActionsLibrarySnapshot
    ) -> SpotlightContinuationResolution {
        guard let decoded = SpotlightItemIdentifier.decode(uniqueIdentifier) else {
            return .invalidIdentifier
        }
        guard let activeScope = snapshot.accountScope,
              decoded.scopeStorageKey == activeScope.storageKey else {
            return .staleAccountScope(scopeStorageKey: decoded.scopeStorageKey)
        }

        switch decoded.kind {
        case .album:
            guard snapshot.eligibleAlbums.contains(where: { $0.id == decoded.rawID }) else {
                return .itemUnavailable
            }
            return .navigate(.album(id: decoded.rawID))

        case .artist:
            let key = SiriMediaResolver.normalize(decoded.rawID)
            let visibleArtists = snapshot.eligibleArtists
            guard let matched = visibleArtists.first(where: { SiriMediaResolver.normalize($0.name) == key }) else {
                return .itemUnavailable
            }
            return .navigate(.artist(name: matched.name))

        case .playlist:
            guard snapshot.eligiblePlaylists.contains(where: { $0.id == decoded.rawID }) else {
                return .itemUnavailable
            }
            return .navigate(.playlist(id: decoded.rawID))

        case .song:
            guard snapshot.eligibleSong(id: decoded.rawID) != nil else {
                return .itemUnavailable
            }
            return .navigate(.song(id: decoded.rawID))
        }
    }

    private static func deduplicateKeywords(_ raw: [String]) -> [String] {
        var seen = Set<String>()
        var result: [String] = []
        result.reserveCapacity(raw.count)
        for item in raw {
            let trimmed = item.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { continue }
            let key = trimmed.lowercased()
            if seen.insert(key).inserted {
                result.append(trimmed)
            }
        }
        return result
    }
}

/// The playlist file doubles as a commit marker. Remove it before any system
/// mutation and publish it last so an interrupted batch always forces repair.
public struct SpotlightCheckpoint: Sendable {
    private struct Part: Codable, Sendable {
        let generation: UUID
        let fullIndexDate: Date
        let state: SpotlightIndexState
    }

    private let catalog: Part
    private let playlists: Part
    // Process-local revisions are trusted only after comparing the restored catalog.
    private let inputs: Inputs?

    public struct Inputs: Equatable, Sendable {
        let account: UUID
        let revision: UUID
        let preferences: LibraryPreferences
        let membership: LibraryMembershipSnapshot

        public init(account: UUID, revision: UUID, preferences: LibraryPreferences, membership: LibraryMembershipSnapshot) {
            self.account = account
            self.revision = revision
            self.preferences = preferences
            self.membership = membership
        }
    }

    public var scopeStorageKey: String? { catalog.state.scopeStorageKey }

    public static func savedScope(at url: URL) -> String? {
        try? JSONDecoder().decode(Part.self, from: Data(contentsOf: marker(url))).state.scopeStorageKey
    }

    private func isFresh(at date: Date) -> Bool {
        date.timeIntervalSince(catalog.fullIndexDate) < 14 * 24 * 3600
    }

    public static func load(at url: URL) -> Self? {
        let decoder = JSONDecoder()
        guard let playlists = try? decoder.decode(Part.self, from: Data(contentsOf: marker(url))),
              let catalog = try? decoder.decode(Part.self, from: Data(contentsOf: url)),
              catalog.generation == playlists.generation,
              catalog.state.scopeStorageKey == playlists.state.scopeStorageKey else { return nil }
        return Self(catalog: catalog, playlists: playlists, inputs: nil)
    }

    private static func marker(_ url: URL) -> URL { url.appendingPathExtension("playlists") }

    public static func invalidate(at url: URL) throws {
        do { try FileManager.default.removeItem(at: marker(url)) }
        catch CocoaError.fileNoSuchFile { }
    }

    public struct Plan: Sendable {
        public let catalogDiff: SpotlightIndexDiff?
        public let playlistDiff: SpotlightIndexDiff
        public let rebuild: Bool
        public let next: SpotlightCheckpoint
        public var needsWrite: Bool { rebuild || catalogDiff?.isEmpty == false || !playlistDiff.isEmpty }

        public func save(at url: URL) throws {
            let encoder = JSONEncoder()
            if rebuild || catalogDiff?.isEmpty == false {
                try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
                try encoder.encode(next.catalog).write(to: url, options: .atomic)
            }
            try encoder.encode(next.playlists).write(to: SpotlightCheckpoint.marker(url), options: .atomic)
        }
    }

    public static func plan(previous: Self?, snapshot: SystemActionsLibrarySnapshot, inputs: Inputs, now: Date = Date()) -> Plan {
        let prior = previous.flatMap { $0.isFresh(at: now) ? $0 : nil }
        let reuse = prior?.inputs == inputs && prior?.catalog.state.scopeStorageKey == snapshot.accountScope?.storageKey
        let catalogDiff = reuse ? nil : SpotlightIndexPlanner.diff(
            previousState: prior?.catalog.state ?? .empty, snapshot: snapshot,
            maxSongs: Int.max, includeNavigationURLs: false, partition: .catalog
        )
        let playlistDiff = SpotlightIndexPlanner.diff(
            previousState: prior?.playlists.state ?? .empty, snapshot: snapshot,
            maxSongs: Int.max, includeNavigationURLs: false, partition: .playlists
        )
        let catalog: Part
        if let prior, catalogDiff?.isEmpty != false {
            catalog = prior.catalog
        } else {
            catalog = Part(generation: UUID(), fullIndexDate: prior?.catalog.fullIndexDate ?? now,
                           state: catalogDiff?.nextState ?? .empty)
        }
        let playlists = Part(generation: catalog.generation, fullIndexDate: catalog.fullIndexDate, state: playlistDiff.nextState)
        return Plan(catalogDiff: catalogDiff, playlistDiff: playlistDiff, rebuild: prior == nil,
                    next: Self(catalog: catalog, playlists: playlists, inputs: inputs))
    }
}
