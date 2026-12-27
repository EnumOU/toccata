import Foundation

/// Logical owner of cached local library records.
///
/// Keyed by `(serverID, userID)` rather than server URL so switching between alternate
/// hostnames or addresses for the same Jellyfin server preserves the local library.
public struct LibraryScope: Hashable, Sendable, Codable, CustomStringConvertible {
    public let serverID: String
    public let userID: String

    public init(serverID: String, userID: String) {
        self.serverID = serverID
        self.userID = userID
    }

    public init(session: JellyfinSession) {
        self.serverID = session.serverID
        self.userID = session.userID
    }

    public var description: String {
        "LibraryScope(serverID: \(serverID), userID: \(userID))"
    }
}

/// Music entity families synchronized independently so failures in one type never
/// block or corrupt cached records for other types.
public enum LibrarySyncItemType: String, CaseIterable, Codable, Hashable, Sendable, Identifiable {
    case artists
    case albums
    case playlists
    case tracks

    public var id: String { rawValue }

    public var displayName: String {
        switch self {
        case .artists: return String(localized: "Artists")
        case .albums: return String(localized: "Albums")
        case .playlists: return String(localized: "Playlists")
        case .tracks: return String(localized: "Tracks")
        }
    }

    public var jellyfinIncludeItemType: String {
        switch self {
        case .artists: return "MusicArtist"
        case .albums: return "MusicAlbum"
        case .playlists: return "Playlist"
        case .tracks: return "Audio"
        }
    }
}

/// Trigger source for a library synchronization run.
public enum LibrarySyncTrigger: String, Codable, Hashable, Sendable {
    case initial
    case startup
    case manualHome
    case manualSettings
    case backgroundRefresh

    public var keepsDisplayAwake: Bool {
        switch self {
        case .initial, .manualHome, .manualSettings:
            return true
        case .startup, .backgroundRefresh:
            return false
        }
    }

    public var displayName: String {
        switch self {
        case .initial: return String(localized: "Initial Import")
        case .startup: return String(localized: "Startup Sync")
        case .manualHome: return String(localized: "Home Refresh")
        case .manualSettings: return String(localized: "Settings Refresh")
        case .backgroundRefresh: return String(localized: "Background Refresh")
        }
    }
}

// MARK: - Synced Music Records

public struct SyncedArtist: Identifiable, Hashable, Sendable {
    public let id: String
    public let name: String
    public let sortName: String
    public let overview: String?
    public let genres: [String]
    public internal(set) var isFavorite: Bool
    public let dateCreated: String?
    public let primaryImageTag: String?

    public init(
        id: String,
        name: String,
        sortName: String? = nil,
        overview: String? = nil,
        genres: [String] = [],
        isFavorite: Bool = false,
        dateCreated: String? = nil,
        primaryImageTag: String? = nil
    ) {
        self.id = id
        self.name = name
        self.sortName = (sortName?.isEmpty == false ? sortName! : name)
        self.overview = overview
        self.genres = genres
        self.isFavorite = isFavorite
        self.dateCreated = dateCreated
        self.primaryImageTag = primaryImageTag
    }
}

public struct SyncedAlbum: Identifiable, Hashable, Sendable {
    public let id: String
    public let title: String
    public let sortName: String
    public let artistID: String?
    public let artistName: String
    public let productionYear: Int?
    public let overview: String?
    public let genres: [String]
    public internal(set) var isFavorite: Bool
    public let childCount: Int?
    public let durationSeconds: Double
    public let dateCreated: String?
    public let primaryImageTag: String?

    public init(
        id: String,
        title: String,
        sortName: String? = nil,
        artistID: String? = nil,
        artistName: String,
        productionYear: Int? = nil,
        overview: String? = nil,
        genres: [String] = [],
        isFavorite: Bool = false,
        childCount: Int? = nil,
        durationSeconds: Double = 0,
        dateCreated: String? = nil,
        primaryImageTag: String? = nil
    ) {
        self.id = id
        self.title = title
        self.sortName = (sortName?.isEmpty == false ? sortName! : title)
        self.artistID = artistID
        self.artistName = artistName
        self.productionYear = productionYear
        self.overview = overview
        self.genres = genres
        self.isFavorite = isFavorite
        self.childCount = childCount
        self.durationSeconds = durationSeconds
        self.dateCreated = dateCreated
        self.primaryImageTag = primaryImageTag
    }
}

/// Synchronized audio track preserving all `JellyfinTrack` playback details plus
/// library-level metadata for browsing, sorting, and search.
public struct SyncedTrack: Identifiable, Hashable, Sendable {
    public let track: JellyfinTrack
    public let sortName: String
    public let artistID: String?
    public let genres: [String]
    public internal(set) var isFavorite: Bool
    public let playCount: Int
    public let hasExplicitUnplayedHistory: Bool
    let lastPlayedAt: Date?
    let createdAt: Date?
    public let lastPlayedDate: String?
    public let releaseDate: String?
    public let dateCreated: String?
    public let primaryImageTag: String?

    public var id: String { track.id }

    public init(
        track: JellyfinTrack,
        sortName: String? = nil,
        artistID: String? = nil,
        genres: [String] = [],
        isFavorite: Bool = false,
        playCount: Int = 0,
        hasExplicitUnplayedHistory: Bool = false,
        lastPlayedDate: String? = nil,
        releaseDate: String? = nil,
        dateCreated: String? = nil,
        primaryImageTag: String? = nil
    ) {
        self.track = track
        self.sortName = (sortName?.isEmpty == false ? sortName! : track.title)
        self.artistID = artistID
        self.genres = genres
        self.isFavorite = isFavorite
        self.playCount = playCount
        self.hasExplicitUnplayedHistory = hasExplicitUnplayedHistory
        self.lastPlayedAt = JellyfinDateParser.parse(lastPlayedDate)
        self.createdAt = JellyfinDateParser.parse(dateCreated)
        self.lastPlayedDate = lastPlayedDate
        self.releaseDate = releaseDate
        self.dateCreated = dateCreated
        self.primaryImageTag = primaryImageTag
    }
}

public struct SyncedPlaylistEntry: Hashable, Sendable {
    public let playlistID: String
    public let position: Int
    public let trackID: String
    public let playlistItemID: String?

    public init(
        playlistID: String,
        position: Int,
        trackID: String,
        playlistItemID: String? = nil
    ) {
        self.playlistID = playlistID
        self.position = position
        self.trackID = trackID
        self.playlistItemID = playlistItemID
    }
}

public struct SyncedPlaylist: Identifiable, Hashable, Sendable {
    public let id: String
    public let title: String
    public let sortName: String
    public let overview: String?
    public internal(set) var isFavorite: Bool
    public let itemCount: Int
    public let durationSeconds: Double
    public let dateCreated: String?
    public let primaryImageTag: String?
    public let trackIDs: [String]

    public init(
        id: String,
        title: String,
        sortName: String? = nil,
        overview: String? = nil,
        isFavorite: Bool = false,
        itemCount: Int = 0,
        durationSeconds: Double = 0,
        dateCreated: String? = nil,
        primaryImageTag: String? = nil,
        trackIDs: [String] = []
    ) {
        self.id = id
        self.title = title
        self.sortName = (sortName?.isEmpty == false ? sortName! : title)
        self.overview = overview
        self.isFavorite = isFavorite
        self.itemCount = itemCount
        self.durationSeconds = durationSeconds
        self.dateCreated = dateCreated
        self.primaryImageTag = primaryImageTag
        self.trackIDs = trackIDs
    }
}

// MARK: - Counts, Search & Metadata

public struct LibraryCounts: Equatable, Sendable {
    public let tracks: Int
    public let albums: Int
    public let artists: Int
    public let playlists: Int

    public static let empty = LibraryCounts(tracks: 0, albums: 0, artists: 0, playlists: 0)

    public init(tracks: Int, albums: Int, artists: Int, playlists: Int) {
        self.tracks = tracks
        self.albums = albums
        self.artists = artists
        self.playlists = playlists
    }

    public var totalItems: Int {
        tracks + albums + artists + playlists
    }

    public var isEmpty: Bool {
        totalItems == 0
    }
}

public struct LibraryTrackPage: Equatable, Sendable {
    public let tracks: [JellyfinTrack]
    public let totalCount: Int
    public let offset: Int
    public let limit: Int

    public init(tracks: [JellyfinTrack], totalCount: Int, offset: Int, limit: Int) {
        self.tracks = tracks
        self.totalCount = totalCount
        self.offset = offset
        self.limit = limit
    }

    public var hasMore: Bool {
        offset + tracks.count < totalCount
    }
}

public struct LibrarySearchResults: Equatable, Sendable {
    public let query: String
    public let tracks: [JellyfinTrack]
    public let albums: [SyncedAlbum]
    public let artists: [SyncedArtist]
    public let playlists: [SyncedPlaylist]
    public let totalTrackMatches: Int

    public static func empty(query: String = "") -> LibrarySearchResults {
        LibrarySearchResults(
            query: query,
            tracks: [],
            albums: [],
            artists: [],
            playlists: [],
            totalTrackMatches: 0
        )
    }

    public init(
        query: String,
        tracks: [JellyfinTrack],
        albums: [SyncedAlbum],
        artists: [SyncedArtist],
        playlists: [SyncedPlaylist],
        totalTrackMatches: Int
    ) {
        self.query = query
        self.tracks = tracks
        self.albums = albums
        self.artists = artists
        self.playlists = playlists
        self.totalTrackMatches = totalTrackMatches
    }

    public var isEmpty: Bool {
        tracks.isEmpty && albums.isEmpty && artists.isEmpty && playlists.isEmpty
    }
}

public struct LibrarySyncTypeMetadata: Equatable, Sendable {
    public let itemType: LibrarySyncItemType
    public let lastCompletedSyncID: String?
    public let lastCompletedAt: Date?
    public let lastAttemptedAt: Date?
    public let lastItemCount: Int
    public let lastErrorCode: String?
    public let lastErrorMessage: String?

    public init(
        itemType: LibrarySyncItemType,
        lastCompletedSyncID: String?,
        lastCompletedAt: Date?,
        lastAttemptedAt: Date?,
        lastItemCount: Int,
        lastErrorCode: String?,
        lastErrorMessage: String?
    ) {
        self.itemType = itemType
        self.lastCompletedSyncID = lastCompletedSyncID
        self.lastCompletedAt = lastCompletedAt
        self.lastAttemptedAt = lastAttemptedAt
        self.lastItemCount = lastItemCount
        self.lastErrorCode = lastErrorCode
        self.lastErrorMessage = lastErrorMessage
    }
}

// MARK: - Failures, Progress & Reports

public enum LibrarySyncErrorCode: Hashable, Sendable, CustomStringConvertible {
    case unauthorized
    case endpointNotFound
    case httpStatus(Int)
    case networkUnavailable
    case invalidResponse
    case inconsistentPagination
    case storageError
    case cancelled

    public var storageKey: String {
        switch self {
        case .unauthorized: return "unauthorized"
        case .endpointNotFound: return "endpoint_not_found"
        case let .httpStatus(code): return "http_\(code)"
        case .networkUnavailable: return "network_unavailable"
        case .invalidResponse: return "invalid_response"
        case .inconsistentPagination: return "inconsistent_pagination"
        case .storageError: return "storage_error"
        case .cancelled: return "cancelled"
        }
    }

    public var description: String { storageKey }
}

/// Sanitized sync failure scoped to a single item type.
///
/// Messages are generated exclusively from fixed templates so raw server URLs,
/// hostnames, ports, tokens, and credentials can never leak into UI or logs.
public struct LibrarySyncFailure: Error, LocalizedError, Hashable, Sendable, Identifiable, CustomStringConvertible {
    public let id: String
    public let itemType: LibrarySyncItemType
    public let code: LibrarySyncErrorCode
    public let message: String
    public let pageStartIndex: Int?
    public let occurredAt: Date

    public init(
        itemType: LibrarySyncItemType,
        code: LibrarySyncErrorCode,
        message: String,
        pageStartIndex: Int? = nil,
        occurredAt: Date = Date()
    ) {
        self.id = "\(itemType.rawValue):\(code.storageKey):\(pageStartIndex.map(String.init) ?? "all")"
        self.itemType = itemType
        self.code = code
        self.message = message
        self.pageStartIndex = pageStartIndex
        self.occurredAt = occurredAt
    }

    public var errorDescription: String? { message }
    public var description: String { "[\(itemType.displayName)] \(message)" }

    public static func sanitized(
        itemType: LibrarySyncItemType,
        code: LibrarySyncErrorCode,
        pageStartIndex: Int? = nil,
        occurredAt: Date = Date()
    ) -> LibrarySyncFailure {
        let name = itemType.displayName
        let pageSuffix = pageStartIndex.map { " (starting at item \($0 + 1))" } ?? ""
        let message: String
        switch code {
        case .unauthorized:
            message = "Authentication was rejected while syncing \(name). Sign in again and retry."
        case .endpointNotFound:
            message = "The Jellyfin endpoint for \(name) was not found. Verify the server base path."
        case let .httpStatus(status) where itemType == .playlists && (status == 403 || status == 404):
            message = "Jellyfin returned HTTP \(status) for some playlist entries. The playlist list was refreshed and previously cached entries were kept for inaccessible playlists."
        case let .httpStatus(status):
            message = "Jellyfin returned HTTP \(status) while syncing \(name)\(pageSuffix). Existing local \(name.lowercased()) were kept."
        case .networkUnavailable:
            message = "Could not reach the Jellyfin server while syncing \(name)\(pageSuffix). Existing local \(name.lowercased()) were kept."
        case .invalidResponse:
            message = "Received an unreadable response while syncing \(name)\(pageSuffix). Existing local \(name.lowercased()) were kept."
        case .inconsistentPagination:
            message = "Server pagination changed or returned inconsistent pages while syncing \(name)\(pageSuffix). Existing local \(name.lowercased()) were kept."
        case .storageError:
            message = "Could not save \(name.lowercased()) to the local library database."
        case .cancelled:
            message = "Syncing \(name) was cancelled. Existing local \(name.lowercased()) were kept."
        }
        return LibrarySyncFailure(
            itemType: itemType,
            code: code,
            message: message,
            pageStartIndex: pageStartIndex,
            occurredAt: occurredAt
        )
    }
}

public struct LibrarySyncTypeState: Equatable, Sendable, Identifiable {
    public enum Phase: String, Equatable, Sendable {
        case pending
        case syncing
        case completed
        case failed
        case cancelled
    }

    public let itemType: LibrarySyncItemType
    public var phase: Phase
    public var fetchedCount: Int
    public var expectedTotal: Int?
    public var pagesCompleted: Int
    public var staleRemovedCount: Int
    public var failure: LibrarySyncFailure?

    public var id: LibrarySyncItemType { itemType }

    public init(
        itemType: LibrarySyncItemType,
        phase: Phase = .pending,
        fetchedCount: Int = 0,
        expectedTotal: Int? = nil,
        pagesCompleted: Int = 0,
        staleRemovedCount: Int = 0,
        failure: LibrarySyncFailure? = nil
    ) {
        self.itemType = itemType
        self.phase = phase
        self.fetchedCount = fetchedCount
        self.expectedTotal = expectedTotal
        self.pagesCompleted = pagesCompleted
        self.staleRemovedCount = staleRemovedCount
        self.failure = failure
    }

    public var fractionCompleted: Double? {
        switch phase {
        case .completed:
            return 1.0
        case .pending:
            return 0.0
        case .syncing, .failed, .cancelled:
            guard let expectedTotal else { return nil }
            if expectedTotal == 0 { return phase == .completed ? 1.0 : 0.0 }
            return min(1.0, max(0.0, Double(fetchedCount) / Double(expectedTotal)))
        }
    }
}

public struct LibrarySyncProgress: Equatable, Sendable {
    public let trigger: LibrarySyncTrigger
    public let isInitialSync: Bool
    public let orderedTypes: [LibrarySyncItemType]
    public let activeType: LibrarySyncItemType?
    public let typeStates: [LibrarySyncItemType: LibrarySyncTypeState]
    public let startedAt: Date

    public init(
        trigger: LibrarySyncTrigger,
        isInitialSync: Bool,
        orderedTypes: [LibrarySyncItemType],
        activeType: LibrarySyncItemType?,
        typeStates: [LibrarySyncItemType: LibrarySyncTypeState],
        startedAt: Date
    ) {
        self.trigger = trigger
        self.isInitialSync = isInitialSync
        self.orderedTypes = orderedTypes
        self.activeType = activeType
        self.typeStates = typeStates
        self.startedAt = startedAt
    }

    public var totalFetched: Int {
        orderedTypes.reduce(0) { $0 + (typeStates[$1]?.fetchedCount ?? 0) }
    }

    public var totalExpected: Int? {
        var total = 0
        var hasAnyKnown = false
        for type in orderedTypes {
            if let expected = typeStates[type]?.expectedTotal {
                total += expected
                hasAnyKnown = true
            }
        }
        return hasAnyKnown ? total : nil
    }

    /// Overall progress in `[0, 1]` across the ordered item types.
    public var fractionCompleted: Double {
        guard !orderedTypes.isEmpty else { return 1.0 }
        let weightPerType = 1.0 / Double(orderedTypes.count)
        var sum = 0.0
        for type in orderedTypes {
            if let state = typeStates[type] {
                switch state.phase {
                case .completed:
                    sum += weightPerType
                case .syncing:
                    sum += weightPerType * (state.fractionCompleted ?? 0.0)
                case .failed, .cancelled:
                    sum += weightPerType * (state.fractionCompleted ?? 0.0)
                case .pending:
                    break
                }
            }
        }
        return min(1.0, max(0.0, sum))
    }

    public var statusSummary: String {
        if let activeType, let state = typeStates[activeType] {
            if let expected = state.expectedTotal, expected > 0 {
                return String(localized: "Syncing \(activeType.displayName) (\(state.fetchedCount) of \(expected))")
            }
            if state.fetchedCount > 0 {
                return String(localized: "Syncing \(activeType.displayName) (\(state.fetchedCount))")
            }
            return String(localized: "Syncing \(activeType.displayName)…")
        }
        return isInitialSync ? String(localized: "Preparing library import…") : String(localized: "Finishing library sync…")
    }
}

public enum LibrarySyncOutcome: String, Equatable, Sendable {
    case succeeded
    case partialFailure
    case failed
    case cancelled
}

public struct LibrarySyncReport: Equatable, Sendable {
    public let scope: LibraryScope
    public let trigger: LibrarySyncTrigger
    public let outcome: LibrarySyncOutcome
    public let startedAt: Date
    public let finishedAt: Date
    public let typeStates: [LibrarySyncItemType: LibrarySyncTypeState]
    public let orderedTypes: [LibrarySyncItemType]
    public let failures: [LibrarySyncFailure]
    public let countsAfterSync: LibraryCounts

    public init(
        scope: LibraryScope,
        trigger: LibrarySyncTrigger,
        outcome: LibrarySyncOutcome,
        startedAt: Date,
        finishedAt: Date,
        typeStates: [LibrarySyncItemType: LibrarySyncTypeState],
        orderedTypes: [LibrarySyncItemType],
        failures: [LibrarySyncFailure],
        countsAfterSync: LibraryCounts
    ) {
        self.scope = scope
        self.trigger = trigger
        self.outcome = outcome
        self.startedAt = startedAt
        self.finishedAt = finishedAt
        self.typeStates = typeStates
        self.orderedTypes = orderedTypes
        self.failures = failures
        self.countsAfterSync = countsAfterSync
    }

    public var completedTypes: [LibrarySyncItemType] {
        orderedTypes.filter { typeStates[$0]?.phase == .completed }
    }

    public var failedTypes: [LibrarySyncItemType] {
        orderedTypes.filter { typeStates[$0]?.phase == .failed }
    }
}

public enum LocalLibraryStoreError: Error, LocalizedError, Sendable {
    case openFailed(code: Int32)
    case migrationFailed(version: Int, code: Int32)
    case queryFailed(code: Int32)
    case statementBindFailed(code: Int32)
    case directoryCreationFailed

    public var errorDescription: String? {
        switch self {
        case let .openFailed(code):
            return String(localized: "Failed to open local library database (SQLite error \(code)).")
        case let .migrationFailed(version, code):
            return String(localized: "Failed to migrate local library database to version \(version) (SQLite error \(code)).")
        case let .queryFailed(code):
            return String(localized: "Local library database query failed (SQLite error \(code)).")
        case let .statementBindFailed(code):
            return String(localized: "Local library database parameter binding failed (SQLite error \(code)).")
        case .directoryCreationFailed:
            return String(localized: "Could not create the local library storage directory.")
        }
    }
}
