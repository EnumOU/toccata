import Foundation
import SQLite3

private let sqliteTransient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)

private final class SQLiteConnection {
    let handle: OpaquePointer

    init(path: String) throws {
        var rawHandle: OpaquePointer?
        let flags = SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE | SQLITE_OPEN_FULLMUTEX
        let result = sqlite3_open_v2(path, &rawHandle, flags, nil)
        guard result == SQLITE_OK, let opened = rawHandle else {
            if let opened = rawHandle {
                sqlite3_close_v2(opened)
            }
            throw LocalLibraryStoreError.openFailed(code: result)
        }
        self.handle = opened
    }

    deinit {
        sqlite3_close_v2(handle)
    }
}

/// The version tokens are local to a store and account. A failed or superseded read
/// cannot consume a change, since the next read compares against the last installed snapshot.
private struct CatalogVersions: Sendable {
    let identity = UUID()
    var types: [LibrarySyncItemType: UUID] = [:]
    var collections = UUID()
}

public struct LibraryCatalogSnapshot: Sendable {
    public let counts: LibraryCounts
    public let metadata: [LibrarySyncItemType: LibrarySyncTypeMetadata]
    public let catalog: PlaybackCatalog
    public let albums: [SyncedAlbum]
    public let artists: [SyncedArtist]
    public let playlists: [SyncedPlaylist]
    fileprivate let collections: [SyncedAlbumCollection]
    // Preserve SQLite's original grouping order without retaining a second array of tracks.
    fileprivate let trackIDs: [String]
    fileprivate let versions: CatalogVersions
}

/// Actor-isolated SQLite local music library store with versioned migrations,
/// FTS5 indexed search, strict `(server_id, user_id, item_id)` scoping, and
/// generation-gated stale record reconciliation.
public actor LocalLibraryStore {
    public static let currentSchemaVersion = 5

    private var catalogVersions: [LibraryScope: CatalogVersions] = [:]
    private let connection: SQLiteConnection
    private let isInMemory: Bool
    // A page fetched before a favorite edit can arrive after Jellyfin has confirmed
    // it. Keep those edits only for the lifetime of the overlapping scan.
    private var activeScans: [LibraryScope: [LibraryFavoriteKey: Bool]] = [:]

    public init(databaseURL: URL) throws {
        let directory = databaseURL.deletingLastPathComponent()
        do {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        } catch {
            throw LocalLibraryStoreError.directoryCreationFailed
        }
        self.isInMemory = false
        self.connection = try SQLiteConnection(path: databaseURL.path)
        try Self.configurePragmas(on: connection.handle, isInMemory: false)
        try Self.migrate(on: connection.handle, maxVersion: Self.currentSchemaVersion)
    }

    public static func inMemory() throws -> LocalLibraryStore {
        try LocalLibraryStore(databasePath: ":memory:", maxMigrationVersion: Self.currentSchemaVersion)
    }

    public static func defaultDatabaseURL() throws -> URL {
        guard let appSupport = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first else {
            throw LocalLibraryStoreError.directoryCreationFailed
        }
        let dir = appSupport.appendingPathComponent("Toccata", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        var resourceValues = URLResourceValues()
        resourceValues.isExcludedFromBackup = true
        var mutableDir = dir
        try? mutableDir.setResourceValues(resourceValues)
        return dir.appendingPathComponent("library.sqlite3", isDirectory: false)
    }

    /// Internal initializer allowing tests to verify incremental schema upgrades (e.g. v1 -> v2).
    internal init(databasePath: String, maxMigrationVersion: Int) throws {
        let inMemory = databasePath == ":memory:"
        if !inMemory {
            let dir = URL(fileURLWithPath: databasePath).deletingLastPathComponent()
            do {
                try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            } catch {
                throw LocalLibraryStoreError.directoryCreationFailed
            }
        }
        self.isInMemory = inMemory
        self.connection = try SQLiteConnection(path: databasePath)
        try Self.configurePragmas(on: connection.handle, isInMemory: inMemory)
        try Self.migrate(on: connection.handle, maxVersion: maxMigrationVersion)
    }

    // MARK: - Introspection

    public func schemaVersion() throws -> Int {
        try Self.readUserVersion(on: connection.handle)
    }

    public func appliedMigrationVersions() throws -> [Int] {
        let sql = "SELECT version FROM schema_migrations ORDER BY version ASC;"
        let stmt = try prepare(sql)
        defer { sqlite3_finalize(stmt) }
        var versions: [Int] = []
        while true {
            let rc = sqlite3_step(stmt)
            if rc == SQLITE_ROW {
                versions.append(Int(sqlite3_column_int64(stmt, 0)))
            } else if rc == SQLITE_DONE {
                break
            } else {
                throw LocalLibraryStoreError.queryFailed(code: rc)
            }
        }
        return versions
    }

    /// Keep a confirmed change available on a cold offline launch, even when
    /// the listener disables automatic startup sync.
    public func updateFavorite(_ value: Bool, for target: LibraryFavoriteTarget, scope: LibraryScope) throws {
        let type: LibrarySyncItemType = switch target.kind {
        case .song: .tracks
        case .album: .albums
        case .artist: .artists
        case .playlist: .playlists
        }
        let table = tableName(for: type)
        let stmt = try prepare(
            "UPDATE \(table) SET is_favorite = ? WHERE server_id = ? AND user_id = ? AND item_id = ?"
        )
        defer { sqlite3_finalize(stmt) }
        bindOptionalInt(stmt, index: 1, value: value ? 1 : 0)
        try bindText(stmt, index: 2, value: scope.serverID)
        try bindText(stmt, index: 3, value: scope.userID)
        try bindText(stmt, index: 4, value: target.itemID)
        try stepDone(stmt)
        if sqlite3_changes(connection.handle) > 0 { invalidate(type, scope: scope) }
        activeScans[scope]?[LibraryFavoriteKey(target: target)] = value
    }

    private func favoriteDuringScan(
        _ serverValue: Bool, scope: LibraryScope, kind: LibraryFavoriteTargetKind, id: String
    ) -> Int32 {
        guard let edits = activeScans[scope], !edits.isEmpty else { return serverValue ? 1 : 0 }
        let key = LibraryFavoriteKey(kind: kind, itemID: id)
        return (edits[key] ?? serverValue) ? 1 : 0
    }

    public func counts(for scope: LibraryScope) throws -> LibraryCounts {
        LibraryCounts(
            tracks: try countRows(table: "tracks", scope: scope),
            albums: try countRows(table: "albums", scope: scope),
            artists: try countRows(table: "artists", scope: scope),
            playlists: try countRows(table: "playlists", scope: scope)
        )
    }

    public func syncMetadata(for scope: LibraryScope) throws -> [LibrarySyncItemType: LibrarySyncTypeMetadata] {
        let sql = """
        SELECT item_type, last_completed_sync_id, last_completed_at, last_attempted_at,
               last_item_count, last_error_code, last_error_message
        FROM sync_state
        WHERE server_id = ? AND user_id = ?;
        """
        let stmt = try prepare(sql)
        defer { sqlite3_finalize(stmt) }
        try bindText(stmt, index: 1, value: scope.serverID)
        try bindText(stmt, index: 2, value: scope.userID)

        var result: [LibrarySyncItemType: LibrarySyncTypeMetadata] = [:]
        while true {
            let rc = sqlite3_step(stmt)
            if rc == SQLITE_ROW {
                guard let rawType = columnString(stmt, index: 0),
                      let itemType = LibrarySyncItemType(rawValue: rawType) else {
                    continue
                }
                result[itemType] = LibrarySyncTypeMetadata(
                    itemType: itemType,
                    lastCompletedSyncID: columnString(stmt, index: 1),
                    lastCompletedAt: columnDate(stmt, index: 2),
                    lastAttemptedAt: columnDate(stmt, index: 3),
                    lastItemCount: Int(sqlite3_column_int64(stmt, 4)),
                    lastErrorCode: columnString(stmt, index: 5),
                    lastErrorMessage: columnString(stmt, index: 6)
                )
            } else if rc == SQLITE_DONE {
                break
            } else {
                throw LocalLibraryStoreError.queryFailed(code: rc)
            }
        }
        return result
    }

    private func invalidate(_ type: LibrarySyncItemType, scope: LibraryScope) {
        // Until the first read there is no snapshot to invalidate.
        catalogVersions[scope]?.types[type] = UUID()
    }

    /// Read and assemble the catalog in one store turn, including committed pages of
    /// failed scans. The report alone cannot tell which pages changed before a failure.
    public func loadCatalog(
        scope: LibraryScope, reusing snapshot: LibraryCatalogSnapshot? = nil
    ) throws -> LibraryCatalogSnapshot {
        let versions = catalogVersions[scope] ?? CatalogVersions()
        catalogVersions[scope] = versions
        let previous = snapshot?.versions.identity == versions.identity ? snapshot : nil
        func needsRead(_ type: LibrarySyncItemType) -> Bool {
            previous == nil || previous?.versions.types[type] != versions.types[type]
        }
        // Invalidation can still yield equal rows, e.g. after playlist membership refresh.
        // Reuse the previous arrays and their shared string storage in that case.
        func changes<T: Equatable>(to cached: [T]?, ifNeeded: Bool, fetch: () throws -> [T]) rethrows -> [T]? {
            guard ifNeeded else { return nil }
            let rows = try fetch()
            return rows == cached ? nil : rows
        }
        let newAlbums = try changes(to: previous?.albums, ifNeeded: needsRead(.albums)) { try fetchAlbums(scope: scope) }
        let newArtists = try changes(to: previous?.artists, ifNeeded: needsRead(.artists)) { try fetchArtists(scope: scope) }
        let newPlaylists = try changes(to: previous?.playlists, ifNeeded: needsRead(.playlists)) {
            try fetchPlaylists(scope: scope)
        }
        let newCollections = try changes(to: previous?.collections, ifNeeded: previous?.versions.collections != versions.collections) {
            try fetchAlbumCollections(scope: scope)
        }
        let albums = newAlbums ?? previous?.albums ?? []
        let artists = newArtists ?? previous?.artists ?? []
        let playlists = newPlaylists ?? previous?.playlists ?? []
        let collections = newCollections ?? previous?.collections ?? []

        let catalog: PlaybackCatalog
        let trackIDs: [String]
        if let previous, !needsRead(.tracks) {
            trackIDs = previous.trackIDs
            // Album presentation is embedded in every Song, unlike favorite flags and browse metadata.
            let priorAlbums = previous.catalog.browseMetadata.syncedAlbumsByID
            let presentationChanged = newAlbums != nil && (albums.count != priorAlbums.count || albums.contains { album in
                guard let old = priorAlbums[album.id] else { return true }
                return old.title != album.title || old.artistName != album.artistName || old.productionYear != album.productionYear
            })
            if presentationChanged {
                let tracks = trackIDs.compactMap { previous.catalog.syncedTracksByItemID[$0] }
                catalog = PlaybackCatalog(tracks: tracks, playlists: playlists, collections: collections,
                                          albums: albums, artists: artists)
            } else {
                catalog = previous.catalog.updatingMetadata(
                    albums: newAlbums, artists: newArtists, playlists: newPlaylists, collections: newCollections
                )
            }
        } else {
            let tracks = try fetchSyncedTracks(scope: scope)
            trackIDs = tracks.map(\.id)
            catalog = PlaybackCatalog(tracks: tracks, playlists: playlists, collections: collections,
                                      albums: albums, artists: artists)
        }
        return try LibraryCatalogSnapshot(
            counts: LibraryCounts(tracks: trackIDs.count, albums: albums.count, artists: artists.count, playlists: playlists.count),
            metadata: syncMetadata(for: scope), catalog: catalog,
            albums: albums, artists: artists, playlists: playlists, collections: collections,
            trackIDs: trackIDs, versions: versions
        )
    }

    // MARK: - Paginated Upserts

    // Two scans of the same scope would overwrite each other's generation
    // markers, making either scan unsafe to use for stale-row reconciliation.
    func beginScan(scope: LibraryScope) -> Bool {
        guard !Task.isCancelled, activeScans[scope] == nil else { return false }
        activeScans[scope] = [:]
        return true
    }

    func endScan(scope: LibraryScope) {
        activeScans.removeValue(forKey: scope)
    }

    // Keep generation and timestamp in binding order, but only compare server metadata.
    private func prepareCatalogUpsert(_ type: LibrarySyncItemType, fields: [String]) throws -> OpaquePointer {
        let table = tableName(for: type)
        let changed = fields.filter { $0 != "sync_generation" && $0 != "updated_at" }
            .map { "\(table).\($0) IS NOT excluded.\($0)" }.joined(separator: " OR ")
        let assignments = fields.map { "\($0) = excluded.\($0)" }.joined(separator: ", ")
        let parameters = Array(repeating: "?", count: fields.count + 3).joined(separator: ", ")
        return try prepare("""
        INSERT INTO \(table) (server_id, user_id, item_id, \(fields.joined(separator: ", ")))
        VALUES (\(parameters))
        ON CONFLICT(server_id, user_id, item_id) DO UPDATE SET \(assignments)
        WHERE \(changed);
        """)
    }

    private func prepareSighting(_ type: LibrarySyncItemType) throws -> OpaquePointer {
        try prepare("""
        INSERT OR REPLACE INTO temp.unchanged_\(tableName(for: type)) (server_id, user_id, item_id, generation)
        VALUES (?, ?, ?, ?);
        """)
    }

    private func applyUpsert(
        _ stmt: OpaquePointer, markSeen: OpaquePointer, scope: LibraryScope, id: String, generation: String
    ) throws -> Bool {
        try stepDone(stmt)
        if sqlite3_changes(connection.handle) != 0 { return true }
        // Record the sighting without dirtying the row, its indexes, or FTS.
        sqlite3_reset(markSeen)
        try bindText(markSeen, index: 1, value: scope.serverID)
        try bindText(markSeen, index: 2, value: scope.userID)
        try bindText(markSeen, index: 3, value: id)
        try bindText(markSeen, index: 4, value: generation)
        try stepDone(markSeen)
        return false
    }

    public func upsertArtists(
        _ artists: [SyncedArtist],
        scope: LibraryScope,
        syncGeneration: String,
        updatedAt: Date = Date()
    ) throws {
        guard !artists.isEmpty else { return }
        let timestamp = updatedAt.timeIntervalSince1970
        let version = try Self.readUserVersion(on: connection.handle)
        let hasFTS = version >= 2

        var changed = false
        try inTransaction(checkCancellation: true) {
            let markSeen = try prepareSighting(.artists)
            defer { sqlite3_finalize(markSeen) }
            let stmt = try prepareCatalogUpsert(.artists, fields: [
                "name", "sort_name", "overview", "genres_json", "is_favorite",
                "date_created", "primary_image_tag", "sync_generation", "updated_at"
            ])
            defer { sqlite3_finalize(stmt) }

            let ftsKey = hasFTS ? try prepareFTSKey(version: version) : nil
            defer { if let ftsKey { sqlite3_finalize(ftsKey) } }
            let insertFTS = hasFTS ? try prepareFTSInsert(version: version) : nil
            defer { if let insertFTS { sqlite3_finalize(insertFTS) } }

            for artist in artists {
                try Task.checkCancellation()
                sqlite3_reset(stmt)
                sqlite3_clear_bindings(stmt)
                try bindText(stmt, index: 1, value: scope.serverID)
                try bindText(stmt, index: 2, value: scope.userID)
                try bindText(stmt, index: 3, value: artist.id)
                try bindText(stmt, index: 4, value: artist.name)
                try bindText(stmt, index: 5, value: artist.sortName)
                try bindOptionalText(stmt, index: 6, value: artist.overview)
                try bindText(stmt, index: 7, value: encodeStrings(artist.genres))
                sqlite3_bind_int(stmt, 8, favoriteDuringScan(artist.isFavorite, scope: scope, kind: .artist, id: artist.id))
                try bindOptionalText(stmt, index: 9, value: artist.dateCreated)
                try bindOptionalText(stmt, index: 10, value: artist.primaryImageTag)
                try bindText(stmt, index: 11, value: syncGeneration)
                sqlite3_bind_double(stmt, 12, timestamp)
                guard try applyUpsert(
                    stmt, markSeen: markSeen, scope: scope, id: artist.id, generation: syncGeneration
                ) else { continue }
                changed = true
                if let ftsKey, let insertFTS {
                    try replaceFTSRow(
                        keyStmt: ftsKey,
                        insertStmt: insertFTS,
                        scope: scope,
                        itemType: .artists,
                        itemID: artist.id,
                        primaryText: artist.name,
                        secondaryText: artist.genres.joined(separator: " ")
                    )
                }
            }
        }
        if changed { invalidate(.artists, scope: scope) }
    }

    public func upsertAlbums(
        _ albums: [SyncedAlbum],
        scope: LibraryScope,
        syncGeneration: String,
        updatedAt: Date = Date()
    ) throws {
        guard !albums.isEmpty else { return }
        let timestamp = updatedAt.timeIntervalSince1970
        let version = try Self.readUserVersion(on: connection.handle)
        let hasFTS = version >= 2

        var changed = false
        try inTransaction(checkCancellation: true) {
            let markSeen = try prepareSighting(.albums)
            defer { sqlite3_finalize(markSeen) }
            let stmt = try prepareCatalogUpsert(.albums, fields: [
                "title", "sort_name", "artist_id", "artist_name", "production_year",
                "overview", "genres_json", "is_favorite", "child_count", "duration_seconds",
                "date_created", "primary_image_tag", "sync_generation", "updated_at"
            ])
            defer { sqlite3_finalize(stmt) }

            let ftsKey = hasFTS ? try prepareFTSKey(version: version) : nil
            defer { if let ftsKey { sqlite3_finalize(ftsKey) } }
            let insertFTS = hasFTS ? try prepareFTSInsert(version: version) : nil
            defer { if let insertFTS { sqlite3_finalize(insertFTS) } }

            for album in albums {
                try Task.checkCancellation()
                sqlite3_reset(stmt)
                sqlite3_clear_bindings(stmt)
                try bindText(stmt, index: 1, value: scope.serverID)
                try bindText(stmt, index: 2, value: scope.userID)
                try bindText(stmt, index: 3, value: album.id)
                try bindText(stmt, index: 4, value: album.title)
                try bindText(stmt, index: 5, value: album.sortName)
                try bindOptionalText(stmt, index: 6, value: album.artistID)
                try bindText(stmt, index: 7, value: album.artistName)
                bindOptionalInt(stmt, index: 8, value: album.productionYear)
                try bindOptionalText(stmt, index: 9, value: album.overview)
                try bindText(stmt, index: 10, value: encodeStrings(album.genres))
                sqlite3_bind_int(stmt, 11, favoriteDuringScan(album.isFavorite, scope: scope, kind: .album, id: album.id))
                bindOptionalInt(stmt, index: 12, value: album.childCount)
                sqlite3_bind_double(stmt, 13, album.durationSeconds)
                try bindOptionalText(stmt, index: 14, value: album.dateCreated)
                try bindOptionalText(stmt, index: 15, value: album.primaryImageTag)
                try bindText(stmt, index: 16, value: syncGeneration)
                sqlite3_bind_double(stmt, 17, timestamp)
                guard try applyUpsert(
                    stmt, markSeen: markSeen, scope: scope, id: album.id, generation: syncGeneration
                ) else { continue }
                changed = true
                if let ftsKey, let insertFTS {
                    let secondary = ([album.artistName] + album.genres).joined(separator: " ")
                    try replaceFTSRow(
                        keyStmt: ftsKey,
                        insertStmt: insertFTS,
                        scope: scope,
                        itemType: .albums,
                        itemID: album.id,
                        primaryText: album.title,
                        secondaryText: secondary
                    )
                }
            }
        }
        if changed { invalidate(.albums, scope: scope) }
    }

    public func upsertTracks(
        _ tracks: [SyncedTrack],
        scope: LibraryScope,
        syncGeneration: String,
        updatedAt: Date = Date()
    ) throws {
        guard !tracks.isEmpty else { return }
        var changed = false
        let timestamp = updatedAt.timeIntervalSince1970
        let version = try Self.readUserVersion(on: connection.handle)
        let hasFTS = version >= 2
        let hasDates = version >= 3
        let hasUnplayedHistory = version >= 5

        try inTransaction(checkCancellation: true) {
            // Compare only catalog data. SQL IS NOT is null-safe for optional metadata.
            var fields = [
                "title", "sort_name", "artist", "artist_id", "album_id", "album_title",
                "production_year", "disc_number", "track_number", "duration_seconds",
                "media_source_id", "container", "codec", "bitrate", "sample_rate", "channels",
                "size_bytes", "normalization_gain_db", "genres_json", "is_favorite", "play_count",
                "date_created", "primary_image_tag"
            ]
            fields += ["sync_generation", "updated_at"]
            if hasDates { fields += ["last_played_date", "release_date"] }
            if hasUnplayedHistory { fields.append("explicit_unplayed_history") }
            let markSeen = try prepareSighting(.tracks)
            defer { sqlite3_finalize(markSeen) }
            let stmt = try prepareCatalogUpsert(.tracks, fields: fields)
            defer { sqlite3_finalize(stmt) }

            let ftsKey = hasFTS ? try prepareFTSKey(version: version) : nil
            defer { if let ftsKey { sqlite3_finalize(ftsKey) } }
            let insertFTS = hasFTS ? try prepareFTSInsert(version: version, compareText: true) : nil
            defer { if let insertFTS { sqlite3_finalize(insertFTS) } }

            for item in tracks {
                try Task.checkCancellation()
                let t = item.track
                sqlite3_reset(stmt)
                sqlite3_clear_bindings(stmt)
                try bindText(stmt, index: 1, value: scope.serverID)
                try bindText(stmt, index: 2, value: scope.userID)
                try bindText(stmt, index: 3, value: t.id)
                try bindText(stmt, index: 4, value: t.title)
                try bindText(stmt, index: 5, value: item.sortName)
                try bindText(stmt, index: 6, value: t.artist)
                try bindOptionalText(stmt, index: 7, value: item.artistID)
                try bindText(stmt, index: 8, value: t.albumID)
                try bindText(stmt, index: 9, value: t.albumTitle)
                bindOptionalInt(stmt, index: 10, value: t.productionYear)
                sqlite3_bind_int64(stmt, 11, Int64(t.discNumber))
                sqlite3_bind_int64(stmt, 12, Int64(t.trackNumber))
                sqlite3_bind_double(stmt, 13, t.durationSeconds)
                try bindOptionalText(stmt, index: 14, value: t.mediaSourceID)
                try bindOptionalText(stmt, index: 15, value: t.container)
                try bindOptionalText(stmt, index: 16, value: t.codec)
                bindOptionalInt(stmt, index: 17, value: t.bitrate)
                bindOptionalInt(stmt, index: 18, value: t.sampleRate)
                bindOptionalInt(stmt, index: 19, value: t.channels)
                bindOptionalInt64(stmt, index: 20, value: t.sizeBytes)
                bindOptionalDouble(stmt, index: 21, value: t.normalizationGainDB)
                try bindText(stmt, index: 22, value: encodeStrings(item.genres))
                sqlite3_bind_int(stmt, 23, favoriteDuringScan(item.isFavorite, scope: scope, kind: .song, id: t.id))
                sqlite3_bind_int64(stmt, 24, Int64(item.playCount))
                try bindOptionalText(stmt, index: 25, value: item.dateCreated)
                try bindOptionalText(stmt, index: 26, value: item.primaryImageTag)
                try bindText(stmt, index: 27, value: syncGeneration)
                sqlite3_bind_double(stmt, 28, timestamp)
                if hasDates {
                    try bindOptionalText(stmt, index: 29, value: item.lastPlayedDate)
                    try bindOptionalText(stmt, index: 30, value: item.releaseDate)
                }
                if hasUnplayedHistory {
                    sqlite3_bind_int(stmt, 31, item.hasExplicitUnplayedHistory ? 1 : 0)
                }
                guard try applyUpsert(
                    stmt, markSeen: markSeen, scope: scope, id: t.id, generation: syncGeneration
                ) else { continue }
                changed = true
                if let ftsKey, let insertFTS {
                    let secondary = ([t.artist, t.albumTitle] + item.genres).joined(separator: " ")
                    try replaceFTSRow(
                        keyStmt: ftsKey,
                        insertStmt: insertFTS,
                        scope: scope,
                        itemType: .tracks,
                        itemID: t.id,
                        primaryText: t.title,
                        secondaryText: secondary
                    )
                }
            }
        }
        if changed { invalidate(.tracks, scope: scope) }
    }

    public func upsertPlaylists(
        _ playlists: [SyncedPlaylist],
        scope: LibraryScope,
        syncGeneration: String,
        updatedAt: Date = Date()
    ) throws {
        guard !playlists.isEmpty else { return }
        let timestamp = updatedAt.timeIntervalSince1970
        let version = try Self.readUserVersion(on: connection.handle)
        let hasFTS = version >= 2

        var changed = false
        try inTransaction(checkCancellation: true) {
            let markSeen = try prepareSighting(.playlists)
            defer { sqlite3_finalize(markSeen) }
            let stmt = try prepareCatalogUpsert(.playlists, fields: [
                "title", "sort_name", "overview", "is_favorite", "item_count",
                "duration_seconds", "date_created", "primary_image_tag", "sync_generation", "updated_at"
            ])
            defer { sqlite3_finalize(stmt) }

            let ftsKey = hasFTS ? try prepareFTSKey(version: version) : nil
            defer { if let ftsKey { sqlite3_finalize(ftsKey) } }
            let insertFTS = hasFTS ? try prepareFTSInsert(version: version) : nil
            defer { if let insertFTS { sqlite3_finalize(insertFTS) } }

            for playlist in playlists {
                try Task.checkCancellation()
                sqlite3_reset(stmt)
                sqlite3_clear_bindings(stmt)
                try bindText(stmt, index: 1, value: scope.serverID)
                try bindText(stmt, index: 2, value: scope.userID)
                try bindText(stmt, index: 3, value: playlist.id)
                try bindText(stmt, index: 4, value: playlist.title)
                try bindText(stmt, index: 5, value: playlist.sortName)
                try bindOptionalText(stmt, index: 6, value: playlist.overview)
                sqlite3_bind_int(stmt, 7, favoriteDuringScan(playlist.isFavorite, scope: scope, kind: .playlist, id: playlist.id))
                sqlite3_bind_int64(stmt, 8, Int64(playlist.itemCount))
                sqlite3_bind_double(stmt, 9, playlist.durationSeconds)
                try bindOptionalText(stmt, index: 10, value: playlist.dateCreated)
                try bindOptionalText(stmt, index: 11, value: playlist.primaryImageTag)
                try bindText(stmt, index: 12, value: syncGeneration)
                sqlite3_bind_double(stmt, 13, timestamp)
                guard try applyUpsert(
                    stmt, markSeen: markSeen, scope: scope, id: playlist.id, generation: syncGeneration
                ) else { continue }
                changed = true
                if let ftsKey, let insertFTS {
                    try replaceFTSRow(
                        keyStmt: ftsKey,
                        insertStmt: insertFTS,
                        scope: scope,
                        itemType: .playlists,
                        itemID: playlist.id,
                        primaryText: playlist.title,
                        secondaryText: playlist.overview ?? ""
                    )
                }
            }
        }
        if changed { invalidate(.playlists, scope: scope) }
    }

    public func replacePlaylistEntries(
        _ entries: [SyncedPlaylistEntry],
        forPlaylistID playlistID: String,
        scope: LibraryScope,
        syncGeneration: String
    ) throws {
        try inTransaction(checkCancellation: true) {
            let deleteSQL = """
            DELETE FROM playlist_items
            WHERE server_id = ? AND user_id = ? AND playlist_id = ?;
            """
            let deleteStmt = try prepare(deleteSQL)
            defer { sqlite3_finalize(deleteStmt) }
            try bindText(deleteStmt, index: 1, value: scope.serverID)
            try bindText(deleteStmt, index: 2, value: scope.userID)
            try bindText(deleteStmt, index: 3, value: playlistID)
            try stepDone(deleteStmt)

            if !entries.isEmpty {
                let insertSQL = """
                INSERT INTO playlist_items (
                    server_id, user_id, playlist_id, position, track_id, playlist_item_id, sync_generation
                ) VALUES (?, ?, ?, ?, ?, ?, ?);
                """
                let insertStmt = try prepare(insertSQL)
                defer { sqlite3_finalize(insertStmt) }

                for entry in entries {
                    try Task.checkCancellation()
                    sqlite3_reset(insertStmt)
                    sqlite3_clear_bindings(insertStmt)
                    try bindText(insertStmt, index: 1, value: scope.serverID)
                    try bindText(insertStmt, index: 2, value: scope.userID)
                    try bindText(insertStmt, index: 3, value: playlistID)
                    sqlite3_bind_int64(insertStmt, 4, Int64(entry.position))
                    try bindText(insertStmt, index: 5, value: entry.trackID)
                    try bindOptionalText(insertStmt, index: 6, value: entry.playlistItemID)
                    try bindText(insertStmt, index: 7, value: syncGeneration)
                    try stepDone(insertStmt)
                }
            }

            let updateCountSQL = """
            UPDATE playlists
            SET item_count = ?
            WHERE server_id = ? AND user_id = ? AND item_id = ?;
            """
            let updateStmt = try prepare(updateCountSQL)
            defer { sqlite3_finalize(updateStmt) }
            sqlite3_bind_int64(updateStmt, 1, Int64(entries.count))
            try bindText(updateStmt, index: 2, value: scope.serverID)
            try bindText(updateStmt, index: 3, value: scope.userID)
            try bindText(updateStmt, index: 4, value: playlistID)
            try stepDone(updateStmt)
        }
        invalidate(.playlists, scope: scope)
    }

    // MARK: - Stale Reconciliation & Sync State

    /// Atomically removes stale rows for a single item type ONLY after a complete,
    /// consistent scan of that type succeeded, then updates `sync_state`.
    @discardableResult
    public func commitCompletedTypeScan(
        scope: LibraryScope,
        itemType: LibrarySyncItemType,
        syncGeneration: String,
        itemCount: Int,
        completedAt: Date = Date(),
        prunePlaylistItemsByGeneration: Bool = true
    ) throws -> Int {
        let table = tableName(for: itemType)
        let timestamp = completedAt.timeIntervalSince1970
        let version = try Self.readUserVersion(on: connection.handle)
        let hasFTS = version >= 2
        // A changed row carries this generation on disk. Unchanged rows are marked only
        // on this connection, and an interrupted scan's markers never match a later scan.
        let stale = """
            sync_generation != :generation AND NOT EXISTS (
                SELECT 1 FROM temp.unchanged_\(table) u
                WHERE u.server_id = \(table).server_id AND u.user_id = \(table).user_id
                  AND u.item_id = \(table).item_id AND u.generation = :generation
            )
            """
        var removedCount = 0

        try inTransaction(checkCancellation: true) {
            if hasFTS {
                let searchTable = version >= 4 ? "library_search_keys" : "library_search_fts"
                let deleteStaleFTSSQL = """
                DELETE FROM \(searchTable)
                WHERE server_id = ? AND user_id = ? AND item_type = ?
                  AND item_id IN (
                      SELECT item_id FROM \(table)
                      WHERE server_id = ? AND user_id = ? AND \(stale)
                  );
                """
                let ftsStmt = try prepare(deleteStaleFTSSQL)
                defer { sqlite3_finalize(ftsStmt) }
                try bindText(ftsStmt, index: 1, value: scope.serverID)
                try bindText(ftsStmt, index: 2, value: scope.userID)
                try bindText(ftsStmt, index: 3, value: itemType.rawValue)
                try bindText(ftsStmt, index: 4, value: scope.serverID)
                try bindText(ftsStmt, index: 5, value: scope.userID)
                try bindText(ftsStmt, index: 6, value: syncGeneration)
                try stepDone(ftsStmt)
            }

            if itemType == .playlists {
                if prunePlaylistItemsByGeneration {
                    let deleteItemsSQL = """
                    DELETE FROM playlist_items
                    WHERE server_id = ? AND user_id = ? AND sync_generation != ?;
                    """
                    let itemsStmt = try prepare(deleteItemsSQL)
                    defer { sqlite3_finalize(itemsStmt) }
                    try bindText(itemsStmt, index: 1, value: scope.serverID)
                    try bindText(itemsStmt, index: 2, value: scope.userID)
                    try bindText(itemsStmt, index: 3, value: syncGeneration)
                    try stepDone(itemsStmt)
                } else {
                    let deleteOrphansSQL = """
                    DELETE FROM playlist_items
                    WHERE server_id = ? AND user_id = ?
                      AND playlist_id IN (
                          SELECT item_id FROM playlists
                          WHERE server_id = ? AND user_id = ? AND \(stale)
                      );
                    """
                    let itemsStmt = try prepare(deleteOrphansSQL)
                    defer { sqlite3_finalize(itemsStmt) }
                    try bindText(itemsStmt, index: 1, value: scope.serverID)
                    try bindText(itemsStmt, index: 2, value: scope.userID)
                    try bindText(itemsStmt, index: 3, value: scope.serverID)
                    try bindText(itemsStmt, index: 4, value: scope.userID)
                    try bindText(itemsStmt, index: 5, value: syncGeneration)
                    try stepDone(itemsStmt)
                }
            }

            let deleteStaleSQL = """
            DELETE FROM \(table)
            WHERE server_id = ? AND user_id = ? AND \(stale);
            """
            let deleteStmt = try prepare(deleteStaleSQL)
            defer { sqlite3_finalize(deleteStmt) }
            try bindText(deleteStmt, index: 1, value: scope.serverID)
            try bindText(deleteStmt, index: 2, value: scope.userID)
            try bindText(deleteStmt, index: 3, value: syncGeneration)
            try stepDone(deleteStmt)
            removedCount = Int(sqlite3_changes(connection.handle))

            // Refuse to prune if a scan lost its temporary markers (for example on reopen).
            guard try countRows(table: table, scope: scope) == itemCount else {
                throw LocalLibraryStoreError.queryFailed(code: SQLITE_ABORT)
            }
            try deleteScopeRows(table: "temp.unchanged_\(table)", scope: scope)

            let stateSQL = """
            INSERT INTO sync_state (
                server_id, user_id, item_type, last_completed_sync_id, last_completed_at,
                last_attempted_at, last_item_count, last_error_code, last_error_message
            ) VALUES (?, ?, ?, ?, ?, ?, ?, NULL, NULL)
            ON CONFLICT(server_id, user_id, item_type) DO UPDATE SET
                last_completed_sync_id = excluded.last_completed_sync_id,
                last_completed_at = excluded.last_completed_at,
                last_attempted_at = excluded.last_attempted_at,
                last_item_count = excluded.last_item_count,
                last_error_code = NULL,
                last_error_message = NULL;
            """
            let stateStmt = try prepare(stateSQL)
            defer { sqlite3_finalize(stateStmt) }
            try bindText(stateStmt, index: 1, value: scope.serverID)
            try bindText(stateStmt, index: 2, value: scope.userID)
            try bindText(stateStmt, index: 3, value: itemType.rawValue)
            try bindText(stateStmt, index: 4, value: syncGeneration)
            sqlite3_bind_double(stateStmt, 5, timestamp)
            sqlite3_bind_double(stateStmt, 6, timestamp)
            sqlite3_bind_int64(stateStmt, 7, Int64(itemCount))
            try stepDone(stateStmt)
        }

        if removedCount > 0 || itemType == .playlists { invalidate(itemType, scope: scope) }
        return removedCount
    }

    /// Records a sanitized error for an item type without deleting any cached records
    /// or overwriting the last completed sync timestamp.
    public func recordTypeFailure(
        scope: LibraryScope,
        itemType: LibrarySyncItemType,
        failure: LibrarySyncFailure,
        attemptedAt: Date = Date()
    ) throws {
        try Task.checkCancellation()
        let timestamp = attemptedAt.timeIntervalSince1970
        let sql = """
        INSERT INTO sync_state (
            server_id, user_id, item_type, last_completed_sync_id, last_completed_at,
            last_attempted_at, last_item_count, last_error_code, last_error_message
        ) VALUES (?, ?, ?, NULL, NULL, ?, 0, ?, ?)
        ON CONFLICT(server_id, user_id, item_type) DO UPDATE SET
            last_attempted_at = excluded.last_attempted_at,
            last_error_code = excluded.last_error_code,
            last_error_message = excluded.last_error_message;
        """
        let stmt = try prepare(sql)
        defer { sqlite3_finalize(stmt) }
        try bindText(stmt, index: 1, value: scope.serverID)
        try bindText(stmt, index: 2, value: scope.userID)
        try bindText(stmt, index: 3, value: itemType.rawValue)
        sqlite3_bind_double(stmt, 4, timestamp)
        try bindText(stmt, index: 5, value: failure.code.storageKey)
        try bindText(stmt, index: 6, value: failure.message)
        try stepDone(stmt)
    }

    /// Removes all cached items, playlist memberships, search index entries, and sync
    /// state for a single `(serverID, userID)` scope (e.g. on sign-out).
    public func clearScope(_ scope: LibraryScope) throws {
        guard activeScans[scope] == nil else {
            throw LocalLibraryStoreError.queryFailed(code: SQLITE_BUSY)
        }
        let version = try Self.readUserVersion(on: connection.handle)
        try inTransaction {
            if version >= 2 {
                let searchTable = version >= 4 ? "library_search_keys" : "library_search_fts"
                try deleteScopeRows(table: searchTable, scope: scope)
            }
            if version >= 3 {
                try deleteScopeRows(table: "album_collections", scope: scope)
            }
            try deleteScopeRows(table: "playlist_items", scope: scope)
            try deleteScopeRows(table: "playlists", scope: scope)
            for type in LibrarySyncItemType.allCases {
                try deleteScopeRows(table: "temp.unchanged_\(type.rawValue)", scope: scope)
            }
            try deleteScopeRows(table: "tracks", scope: scope)
            try deleteScopeRows(table: "albums", scope: scope)
            try deleteScopeRows(table: "artists", scope: scope)
            try deleteScopeRows(table: "sync_state", scope: scope)
        }
        catalogVersions.removeValue(forKey: scope)
    }

    /// Only a complete scan can replace the previous set, including its memberships.
    public func replaceAlbumCollections(_ collections: [SyncedAlbumCollection], scope: LibraryScope) throws {
        try inTransaction(checkCancellation: true) {
            try deleteScopeRows(table: "album_collections", scope: scope)
            let stmt = try prepare("""
                INSERT INTO album_collections (server_id, user_id, item_id, title, album_ids)
                VALUES (?, ?, ?, ?, ?);
                """)
            defer { sqlite3_finalize(stmt) }
            for collection in collections {
                try Task.checkCancellation()
                sqlite3_reset(stmt)
                try bindText(stmt, index: 1, value: scope.serverID)
                try bindText(stmt, index: 2, value: scope.userID)
                try bindText(stmt, index: 3, value: collection.id)
                try bindText(stmt, index: 4, value: collection.title)
                try bindText(stmt, index: 5, value: encodeStrings(collection.albumIDs))
                try stepDone(stmt)
            }
        }
        catalogVersions[scope]?.collections = UUID()
    }

    public func fetchAlbumCollections(scope: LibraryScope) throws -> [SyncedAlbumCollection] {
        let stmt = try prepare("""
            SELECT item_id, title, album_ids FROM album_collections
            WHERE server_id = ? AND user_id = ? ORDER BY title COLLATE NOCASE, item_id;
            """)
        defer { sqlite3_finalize(stmt) }
        try bindText(stmt, index: 1, value: scope.serverID)
        try bindText(stmt, index: 2, value: scope.userID)
        var result: [SyncedAlbumCollection] = []
        while true {
            let code = sqlite3_step(stmt)
            if code == SQLITE_DONE { return result }
            guard code == SQLITE_ROW, let id = columnString(stmt, index: 0),
                  let title = columnString(stmt, index: 1) else {
                throw LocalLibraryStoreError.queryFailed(code: code)
            }
            result.append(SyncedAlbumCollection(id: id, title: title, albumIDs: decodeStrings(columnString(stmt, index: 2))))
        }
    }

    // MARK: - Library Queries

    public func fetchTracks(
        scope: LibraryScope,
        limit: Int? = nil,
        offset: Int = 0
    ) throws -> [JellyfinTrack] {
        try fetchSyncedTracks(scope: scope, limit: limit, offset: offset).map(\.track)
    }

    public func fetchTracksPage(
        scope: LibraryScope,
        limit: Int = 200,
        offset: Int = 0
    ) throws -> LibraryTrackPage {
        let safeLimit = max(1, limit)
        let safeOffset = max(0, offset)
        let total = try countRows(table: "tracks", scope: scope)
        let tracks = try fetchTracks(scope: scope, limit: safeLimit, offset: safeOffset)
        return LibraryTrackPage(tracks: tracks, totalCount: total, offset: safeOffset, limit: safeLimit)
    }

    public func fetchSyncedTracks(
        scope: LibraryScope,
        limit: Int? = nil,
        offset: Int = 0
    ) throws -> [SyncedTrack] {
        var sql = """
        SELECT item_id, title, sort_name, artist, artist_id, album_id, album_title,
               production_year, disc_number, track_number, duration_seconds,
               media_source_id, container, codec, bitrate, sample_rate, channels,
               size_bytes, normalization_gain_db, genres_json, is_favorite, play_count,
               date_created, primary_image_tag, last_played_date, release_date, \(try unplayedHistoryColumn())
        FROM tracks
        WHERE server_id = ? AND user_id = ?
        ORDER BY artist COLLATE NOCASE ASC, album_title COLLATE NOCASE ASC,
                 disc_number ASC, track_number ASC, title COLLATE NOCASE ASC, item_id ASC
        """
        if limit != nil {
            sql += " LIMIT ? OFFSET ?"
        }
        sql += ";"

        let stmt = try prepare(sql)
        defer { sqlite3_finalize(stmt) }
        try bindText(stmt, index: 1, value: scope.serverID)
        try bindText(stmt, index: 2, value: scope.userID)
        if let limit {
            sqlite3_bind_int64(stmt, 3, Int64(max(1, limit)))
            sqlite3_bind_int64(stmt, 4, Int64(max(0, offset)))
        }
        return try readSyncedTracks(from: stmt)
    }

    public func fetchTracks(scope: LibraryScope, albumID: String) throws -> [JellyfinTrack] {
        let sql = """
        SELECT item_id, title, sort_name, artist, artist_id, album_id, album_title,
               production_year, disc_number, track_number, duration_seconds,
               media_source_id, container, codec, bitrate, sample_rate, channels,
               size_bytes, normalization_gain_db, genres_json, is_favorite, play_count,
               date_created, primary_image_tag, last_played_date, release_date, \(try unplayedHistoryColumn())
        FROM tracks
        WHERE server_id = ? AND user_id = ? AND album_id = ?
        ORDER BY disc_number ASC, track_number ASC, title COLLATE NOCASE ASC, item_id ASC;
        """
        let stmt = try prepare(sql)
        defer { sqlite3_finalize(stmt) }
        try bindText(stmt, index: 1, value: scope.serverID)
        try bindText(stmt, index: 2, value: scope.userID)
        try bindText(stmt, index: 3, value: albumID)
        return try readSyncedTracks(from: stmt).map(\.track)
    }

    public func fetchTracks(scope: LibraryScope, playlistID: String) throws -> [JellyfinTrack] {
        let sql = """
        SELECT t.item_id, t.title, t.sort_name, t.artist, t.artist_id, t.album_id, t.album_title,
               t.production_year, t.disc_number, t.track_number, t.duration_seconds,
               t.media_source_id, t.container, t.codec, t.bitrate, t.sample_rate, t.channels,
               t.size_bytes, t.normalization_gain_db, t.genres_json, t.is_favorite, t.play_count,
               t.date_created, t.primary_image_tag, t.last_played_date, t.release_date, \(try unplayedHistoryColumn(prefix: "t."))
        FROM playlist_items pi
        INNER JOIN tracks t
            ON t.server_id = pi.server_id
           AND t.user_id = pi.user_id
           AND t.item_id = pi.track_id
        WHERE pi.server_id = ? AND pi.user_id = ? AND pi.playlist_id = ?
        ORDER BY pi.position ASC;
        """
        let stmt = try prepare(sql)
        defer { sqlite3_finalize(stmt) }
        try bindText(stmt, index: 1, value: scope.serverID)
        try bindText(stmt, index: 2, value: scope.userID)
        try bindText(stmt, index: 3, value: playlistID)
        return try readSyncedTracks(from: stmt).map(\.track)
    }

    public func fetchAlbums(
        scope: LibraryScope,
        limit: Int? = nil,
        offset: Int = 0
    ) throws -> [SyncedAlbum] {
        var sql = """
        SELECT item_id, title, sort_name, artist_id, artist_name, production_year,
               overview, genres_json, is_favorite, child_count, duration_seconds,
               date_created, primary_image_tag
        FROM albums
        WHERE server_id = ? AND user_id = ?
        ORDER BY sort_name COLLATE NOCASE ASC, item_id ASC
        """
        if limit != nil {
            sql += " LIMIT ? OFFSET ?"
        }
        sql += ";"

        let stmt = try prepare(sql)
        defer { sqlite3_finalize(stmt) }
        try bindText(stmt, index: 1, value: scope.serverID)
        try bindText(stmt, index: 2, value: scope.userID)
        if let limit {
            sqlite3_bind_int64(stmt, 3, Int64(max(1, limit)))
            sqlite3_bind_int64(stmt, 4, Int64(max(0, offset)))
        }
        return try readAlbums(from: stmt)
    }

    public func fetchArtists(
        scope: LibraryScope,
        limit: Int? = nil,
        offset: Int = 0
    ) throws -> [SyncedArtist] {
        var sql = """
        SELECT item_id, name, sort_name, overview, genres_json, is_favorite,
               date_created, primary_image_tag
        FROM artists
        WHERE server_id = ? AND user_id = ?
        ORDER BY sort_name COLLATE NOCASE ASC, item_id ASC
        """
        if limit != nil {
            sql += " LIMIT ? OFFSET ?"
        }
        sql += ";"

        let stmt = try prepare(sql)
        defer { sqlite3_finalize(stmt) }
        try bindText(stmt, index: 1, value: scope.serverID)
        try bindText(stmt, index: 2, value: scope.userID)
        if let limit {
            sqlite3_bind_int64(stmt, 3, Int64(max(1, limit)))
            sqlite3_bind_int64(stmt, 4, Int64(max(0, offset)))
        }
        return try readArtists(from: stmt)
    }

    public func fetchPlaylists(
        scope: LibraryScope,
        limit: Int? = nil,
        offset: Int = 0
    ) throws -> [SyncedPlaylist] {
        var sql = """
        SELECT item_id, title, sort_name, overview, is_favorite, item_count,
               duration_seconds, date_created, primary_image_tag
        FROM playlists
        WHERE server_id = ? AND user_id = ?
        ORDER BY sort_name COLLATE NOCASE ASC, item_id ASC
        """
        if limit != nil {
            sql += " LIMIT ? OFFSET ?"
        }
        sql += ";"

        let stmt = try prepare(sql)
        defer { sqlite3_finalize(stmt) }
        try bindText(stmt, index: 1, value: scope.serverID)
        try bindText(stmt, index: 2, value: scope.userID)
        if let limit {
            sqlite3_bind_int64(stmt, 3, Int64(max(1, limit)))
            sqlite3_bind_int64(stmt, 4, Int64(max(0, offset)))
        }
        let rawPlaylists = try readPlaylistHeaders(from: stmt)
        return try attachTrackIDs(to: rawPlaylists, scope: scope)
    }

    // MARK: - Indexed Search (FTS5)

    public func searchTracks(
        scope: LibraryScope,
        query: String,
        limit: Int = 100,
        offset: Int = 0
    ) throws -> LibraryTrackPage {
        let safeLimit = max(1, limit)
        let safeOffset = max(0, offset)
        guard let ftsQuery = Self.makeFTSMatchQuery(from: query) else {
            return LibraryTrackPage(tracks: [], totalCount: 0, offset: safeOffset, limit: safeLimit)
        }

        let countSQL = """
        SELECT COUNT(*)
        FROM library_search_fts f
        INNER JOIN tracks t
            ON t.server_id = f.server_id
           AND t.user_id = f.user_id
           AND t.item_id = f.item_id
        WHERE f.server_id = ? AND f.user_id = ? AND f.item_type = 'tracks'
          AND library_search_fts MATCH ?;
        """
        let countStmt = try prepare(countSQL)
        defer { sqlite3_finalize(countStmt) }
        try bindText(countStmt, index: 1, value: scope.serverID)
        try bindText(countStmt, index: 2, value: scope.userID)
        try bindText(countStmt, index: 3, value: ftsQuery)
        let rc = sqlite3_step(countStmt)
        guard rc == SQLITE_ROW else { throw LocalLibraryStoreError.queryFailed(code: rc) }
        let total = Int(sqlite3_column_int64(countStmt, 0))
        guard total > 0 else {
            return LibraryTrackPage(tracks: [], totalCount: 0, offset: safeOffset, limit: safeLimit)
        }

        let selectSQL = """
        SELECT t.item_id, t.title, t.sort_name, t.artist, t.artist_id, t.album_id, t.album_title,
               t.production_year, t.disc_number, t.track_number, t.duration_seconds,
               t.media_source_id, t.container, t.codec, t.bitrate, t.sample_rate, t.channels,
               t.size_bytes, t.normalization_gain_db, t.genres_json, t.is_favorite, t.play_count,
               t.date_created, t.primary_image_tag, t.last_played_date, t.release_date, \(try unplayedHistoryColumn(prefix: "t."))
        FROM library_search_fts f
        INNER JOIN tracks t
            ON t.server_id = f.server_id
           AND t.user_id = f.user_id
           AND t.item_id = f.item_id
        WHERE f.server_id = ? AND f.user_id = ? AND f.item_type = 'tracks'
          AND library_search_fts MATCH ?
        ORDER BY bm25(library_search_fts), t.artist COLLATE NOCASE ASC,
                 t.album_title COLLATE NOCASE ASC, t.disc_number ASC, t.track_number ASC
        LIMIT ? OFFSET ?;
        """
        let stmt = try prepare(selectSQL)
        defer { sqlite3_finalize(stmt) }
        try bindText(stmt, index: 1, value: scope.serverID)
        try bindText(stmt, index: 2, value: scope.userID)
        try bindText(stmt, index: 3, value: ftsQuery)
        sqlite3_bind_int64(stmt, 4, Int64(safeLimit))
        sqlite3_bind_int64(stmt, 5, Int64(safeOffset))

        let tracks = try readSyncedTracks(from: stmt).map(\.track)
        return LibraryTrackPage(tracks: tracks, totalCount: total, offset: safeOffset, limit: safeLimit)
    }

    public func searchLibrary(
        scope: LibraryScope,
        query: String,
        limitPerType: Int = 50,
        trackOffset: Int = 0
    ) throws -> LibrarySearchResults {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let ftsQuery = Self.makeFTSMatchQuery(from: trimmed) else {
            return .empty(query: trimmed)
        }
        let safeLimit = max(1, limitPerType)

        let trackPage = try searchTracks(scope: scope, query: trimmed, limit: safeLimit, offset: trackOffset)
        let albums = try searchAlbums(scope: scope, ftsQuery: ftsQuery, limit: safeLimit)
        let artists = try searchArtists(scope: scope, ftsQuery: ftsQuery, limit: safeLimit)
        let playlists = try searchPlaylists(scope: scope, ftsQuery: ftsQuery, limit: safeLimit)

        return LibrarySearchResults(
            query: trimmed,
            tracks: trackPage.tracks,
            albums: albums,
            artists: artists,
            playlists: playlists,
            totalTrackMatches: trackPage.totalCount
        )
    }

    // MARK: - Search Helpers

    private func searchAlbums(scope: LibraryScope, ftsQuery: String, limit: Int) throws -> [SyncedAlbum] {
        let sql = """
        SELECT a.item_id, a.title, a.sort_name, a.artist_id, a.artist_name, a.production_year,
               a.overview, a.genres_json, a.is_favorite, a.child_count, a.duration_seconds,
               a.date_created, a.primary_image_tag
        FROM library_search_fts f
        INNER JOIN albums a
            ON a.server_id = f.server_id
           AND a.user_id = f.user_id
           AND a.item_id = f.item_id
        WHERE f.server_id = ? AND f.user_id = ? AND f.item_type = 'albums'
          AND library_search_fts MATCH ?
        ORDER BY bm25(library_search_fts), a.sort_name COLLATE NOCASE ASC
        LIMIT ?;
        """
        let stmt = try prepare(sql)
        defer { sqlite3_finalize(stmt) }
        try bindText(stmt, index: 1, value: scope.serverID)
        try bindText(stmt, index: 2, value: scope.userID)
        try bindText(stmt, index: 3, value: ftsQuery)
        sqlite3_bind_int64(stmt, 4, Int64(limit))
        return try readAlbums(from: stmt)
    }

    private func searchArtists(scope: LibraryScope, ftsQuery: String, limit: Int) throws -> [SyncedArtist] {
        let sql = """
        SELECT a.item_id, a.name, a.sort_name, a.overview, a.genres_json, a.is_favorite,
               a.date_created, a.primary_image_tag
        FROM library_search_fts f
        INNER JOIN artists a
            ON a.server_id = f.server_id
           AND a.user_id = f.user_id
           AND a.item_id = f.item_id
        WHERE f.server_id = ? AND f.user_id = ? AND f.item_type = 'artists'
          AND library_search_fts MATCH ?
        ORDER BY bm25(library_search_fts), a.sort_name COLLATE NOCASE ASC
        LIMIT ?;
        """
        let stmt = try prepare(sql)
        defer { sqlite3_finalize(stmt) }
        try bindText(stmt, index: 1, value: scope.serverID)
        try bindText(stmt, index: 2, value: scope.userID)
        try bindText(stmt, index: 3, value: ftsQuery)
        sqlite3_bind_int64(stmt, 4, Int64(limit))
        return try readArtists(from: stmt)
    }

    private func searchPlaylists(scope: LibraryScope, ftsQuery: String, limit: Int) throws -> [SyncedPlaylist] {
        let sql = """
        SELECT p.item_id, p.title, p.sort_name, p.overview, p.is_favorite, p.item_count,
               p.duration_seconds, p.date_created, p.primary_image_tag
        FROM library_search_fts f
        INNER JOIN playlists p
            ON p.server_id = f.server_id
           AND p.user_id = f.user_id
           AND p.item_id = f.item_id
        WHERE f.server_id = ? AND f.user_id = ? AND f.item_type = 'playlists'
          AND library_search_fts MATCH ?
        ORDER BY bm25(library_search_fts), p.sort_name COLLATE NOCASE ASC
        LIMIT ?;
        """
        let stmt = try prepare(sql)
        defer { sqlite3_finalize(stmt) }
        try bindText(stmt, index: 1, value: scope.serverID)
        try bindText(stmt, index: 2, value: scope.userID)
        try bindText(stmt, index: 3, value: ftsQuery)
        sqlite3_bind_int64(stmt, 4, Int64(limit))
        let headers = try readPlaylistHeaders(from: stmt)
        return try attachTrackIDs(to: headers, scope: scope)
    }

    /// Converts arbitrary user input into a safe FTS5 prefix query (`"tok1"* "tok2"*`).
    public static func makeFTSMatchQuery(from rawQuery: String) -> String? {
        var tokens: [String] = []
        var current = ""
        for scalar in rawQuery.unicodeScalars {
            // unicode61 indexes letters, numbers and private-use characters.
            // Avoid adding an empty MATCH phrase for an isolated vowel sign.
            switch scalar.properties.generalCategory {
            case .uppercaseLetter, .lowercaseLetter, .titlecaseLetter, .modifierLetter, .otherLetter,
                 .decimalNumber, .letterNumber, .otherNumber, .privateUse:
                current.unicodeScalars.append(scalar)
            case .nonspacingMark where !current.isEmpty:
                current.unicodeScalars.append(scalar)
            default:
                guard !current.isEmpty else { continue }
                tokens.append(current)
                current.removeAll(keepingCapacity: true)
            }
        }
        if !current.isEmpty {
            tokens.append(current)
        }
        guard !tokens.isEmpty else { return nil }
        return tokens
            .map { token in
                let escaped = token.replacingOccurrences(of: "\"", with: "\"\"")
                return "\"\(escaped)\"*"
            }
            .joined(separator: " ")
    }

    // MARK: - Row Decoding Helpers

    private func unplayedHistoryColumn(prefix: String = "") throws -> String {
        try Self.readUserVersion(on: connection.handle) >= 5 ? "\(prefix)explicit_unplayed_history" : "0"
    }

    private func readSyncedTracks(from stmt: OpaquePointer) throws -> [SyncedTrack] {
        var results: [SyncedTrack] = []
        while true {
            let rc = sqlite3_step(stmt)
            if rc == SQLITE_ROW {
                let id = columnString(stmt, index: 0) ?? ""
                let title = columnString(stmt, index: 1) ?? ""
                let sortName = columnString(stmt, index: 2) ?? title
                let artist = columnString(stmt, index: 3) ?? "Unknown Artist"
                let artistID = columnString(stmt, index: 4)
                let albumID = columnString(stmt, index: 5) ?? ""
                let albumTitle = columnString(stmt, index: 6) ?? "Unknown Album"
                let productionYear = columnOptionalInt(stmt, index: 7)
                let discNumber = Int(sqlite3_column_int64(stmt, 8))
                let trackNumber = Int(sqlite3_column_int64(stmt, 9))
                let durationSeconds = sqlite3_column_double(stmt, 10)
                let mediaSourceID = columnString(stmt, index: 11)
                let container = columnString(stmt, index: 12)
                let codec = columnString(stmt, index: 13)
                let bitrate = columnOptionalInt(stmt, index: 14)
                let sampleRate = columnOptionalInt(stmt, index: 15)
                let channels = columnOptionalInt(stmt, index: 16)
                let sizeBytes = columnOptionalInt64(stmt, index: 17)
                let normalizationGainDB = columnOptionalDouble(stmt, index: 18)
                let genres = decodeStrings(columnString(stmt, index: 19))
                let isFavorite = sqlite3_column_int(stmt, 20) != 0
                let playCount = Int(sqlite3_column_int64(stmt, 21))
                let dateCreated = columnString(stmt, index: 22)
                let primaryImageTag = columnString(stmt, index: 23)

                let track = JellyfinTrack(
                    id: id,
                    title: title,
                    artist: artist,
                    albumID: albumID,
                    albumTitle: albumTitle,
                    productionYear: productionYear,
                    discNumber: discNumber,
                    trackNumber: trackNumber,
                    durationSeconds: durationSeconds,
                    mediaSourceID: mediaSourceID,
                    container: container,
                    codec: codec,
                    bitrate: bitrate,
                    sampleRate: sampleRate,
                    channels: channels,
                    sizeBytes: sizeBytes,
                    normalizationGainDB: normalizationGainDB
                )
                results.append(
                    SyncedTrack(
                        track: track,
                        sortName: sortName,
                        artistID: artistID,
                        genres: genres,
                        isFavorite: isFavorite,
                        playCount: playCount,
                        hasExplicitUnplayedHistory: sqlite3_column_int(stmt, 26) != 0,
                        lastPlayedDate: columnString(stmt, index: 24),
                        releaseDate: columnString(stmt, index: 25),
                        dateCreated: dateCreated,
                        primaryImageTag: primaryImageTag
                    )
                )
            } else if rc == SQLITE_DONE {
                break
            } else {
                throw LocalLibraryStoreError.queryFailed(code: rc)
            }
        }
        return results
    }

    private func readAlbums(from stmt: OpaquePointer) throws -> [SyncedAlbum] {
        var results: [SyncedAlbum] = []
        while true {
            let rc = sqlite3_step(stmt)
            if rc == SQLITE_ROW {
                results.append(
                    SyncedAlbum(
                        id: columnString(stmt, index: 0) ?? "",
                        title: columnString(stmt, index: 1) ?? "",
                        sortName: columnString(stmt, index: 2),
                        artistID: columnString(stmt, index: 3),
                        artistName: columnString(stmt, index: 4) ?? "Unknown Artist",
                        productionYear: columnOptionalInt(stmt, index: 5),
                        overview: columnString(stmt, index: 6),
                        genres: decodeStrings(columnString(stmt, index: 7)),
                        isFavorite: sqlite3_column_int(stmt, 8) != 0,
                        childCount: columnOptionalInt(stmt, index: 9),
                        durationSeconds: sqlite3_column_double(stmt, 10),
                        dateCreated: columnString(stmt, index: 11),
                        primaryImageTag: columnString(stmt, index: 12)
                    )
                )
            } else if rc == SQLITE_DONE {
                break
            } else {
                throw LocalLibraryStoreError.queryFailed(code: rc)
            }
        }
        return results
    }

    private func readArtists(from stmt: OpaquePointer) throws -> [SyncedArtist] {
        var results: [SyncedArtist] = []
        while true {
            let rc = sqlite3_step(stmt)
            if rc == SQLITE_ROW {
                results.append(
                    SyncedArtist(
                        id: columnString(stmt, index: 0) ?? "",
                        name: columnString(stmt, index: 1) ?? "",
                        sortName: columnString(stmt, index: 2),
                        overview: columnString(stmt, index: 3),
                        genres: decodeStrings(columnString(stmt, index: 4)),
                        isFavorite: sqlite3_column_int(stmt, 5) != 0,
                        dateCreated: columnString(stmt, index: 6),
                        primaryImageTag: columnString(stmt, index: 7)
                    )
                )
            } else if rc == SQLITE_DONE {
                break
            } else {
                throw LocalLibraryStoreError.queryFailed(code: rc)
            }
        }
        return results
    }

    private func readPlaylistHeaders(from stmt: OpaquePointer) throws -> [SyncedPlaylist] {
        var results: [SyncedPlaylist] = []
        while true {
            let rc = sqlite3_step(stmt)
            if rc == SQLITE_ROW {
                results.append(
                    SyncedPlaylist(
                        id: columnString(stmt, index: 0) ?? "",
                        title: columnString(stmt, index: 1) ?? "",
                        sortName: columnString(stmt, index: 2),
                        overview: columnString(stmt, index: 3),
                        isFavorite: sqlite3_column_int(stmt, 4) != 0,
                        itemCount: Int(sqlite3_column_int64(stmt, 5)),
                        durationSeconds: sqlite3_column_double(stmt, 6),
                        dateCreated: columnString(stmt, index: 7),
                        primaryImageTag: columnString(stmt, index: 8),
                        trackIDs: []
                    )
                )
            } else if rc == SQLITE_DONE {
                break
            } else {
                throw LocalLibraryStoreError.queryFailed(code: rc)
            }
        }
        return results
    }

    private func attachTrackIDs(to playlists: [SyncedPlaylist], scope: LibraryScope) throws -> [SyncedPlaylist] {
        guard !playlists.isEmpty else { return [] }
        let sql = """
        SELECT playlist_id, track_id
        FROM playlist_items
        WHERE server_id = ? AND user_id = ?
        ORDER BY playlist_id ASC, position ASC;
        """
        let stmt = try prepare(sql)
        defer { sqlite3_finalize(stmt) }
        try bindText(stmt, index: 1, value: scope.serverID)
        try bindText(stmt, index: 2, value: scope.userID)

        var trackIDsByPlaylist: [String: [String]] = [:]
        while true {
            let rc = sqlite3_step(stmt)
            if rc == SQLITE_ROW {
                if let playlistID = columnString(stmt, index: 0),
                   let trackID = columnString(stmt, index: 1) {
                    trackIDsByPlaylist[playlistID, default: []].append(trackID)
                }
            } else if rc == SQLITE_DONE {
                break
            } else {
                throw LocalLibraryStoreError.queryFailed(code: rc)
            }
        }

        return playlists.map { playlist in
            let ids = trackIDsByPlaylist[playlist.id] ?? []
            return SyncedPlaylist(
                id: playlist.id,
                title: playlist.title,
                sortName: playlist.sortName,
                overview: playlist.overview,
                isFavorite: playlist.isFavorite,
                itemCount: ids.isEmpty ? playlist.itemCount : ids.count,
                durationSeconds: playlist.durationSeconds,
                dateCreated: playlist.dateCreated,
                primaryImageTag: playlist.primaryImageTag,
                trackIDs: ids
            )
        }
    }

    // MARK: - SQLite Helpers & FTS Maintenance

    private func tableName(for itemType: LibrarySyncItemType) -> String {
        switch itemType {
        case .artists: return "artists"
        case .albums: return "albums"
        case .tracks: return "tracks"
        case .playlists: return "playlists"
        }
    }

    func hasRows(scope: LibraryScope, itemType: LibrarySyncItemType) throws -> Bool {
        let stmt = try prepare("SELECT 1 FROM \(tableName(for: itemType)) WHERE server_id = ? AND user_id = ? LIMIT 1;")
        defer { sqlite3_finalize(stmt) }
        try bindText(stmt, index: 1, value: scope.serverID)
        try bindText(stmt, index: 2, value: scope.userID)
        let rc = sqlite3_step(stmt)
        guard rc == SQLITE_ROW || rc == SQLITE_DONE else { throw LocalLibraryStoreError.queryFailed(code: rc) }
        return rc == SQLITE_ROW
    }

    private func countRows(table: String, scope: LibraryScope) throws -> Int {
        let sql = "SELECT COUNT(*) FROM \(table) WHERE server_id = ? AND user_id = ?;"
        let stmt = try prepare(sql)
        defer { sqlite3_finalize(stmt) }
        try bindText(stmt, index: 1, value: scope.serverID)
        try bindText(stmt, index: 2, value: scope.userID)
        let rc = sqlite3_step(stmt)
        guard rc == SQLITE_ROW else {
            throw LocalLibraryStoreError.queryFailed(code: rc)
        }
        return Int(sqlite3_column_int64(stmt, 0))
    }

    private func deleteScopeRows(table: String, scope: LibraryScope) throws {
        let sql = "DELETE FROM \(table) WHERE server_id = ? AND user_id = ?;"
        let stmt = try prepare(sql)
        defer { sqlite3_finalize(stmt) }
        try bindText(stmt, index: 1, value: scope.serverID)
        try bindText(stmt, index: 2, value: scope.userID)
        try stepDone(stmt)
    }

    private func prepareFTSKey(version: Int) throws -> OpaquePointer {
        if version >= 4 {
            return try prepare("""
            INSERT OR IGNORE INTO library_search_keys (server_id, user_id, item_type, item_id)
            VALUES (?, ?, ?, ?);
            """)
        }
        return try prepare("""
        DELETE FROM library_search_fts
        WHERE server_id = ? AND user_id = ? AND item_type = ? AND item_id = ?;
        """)
    }

    private func prepareFTSInsert(version: Int, compareText: Bool = false) throws -> OpaquePointer {
        if version >= 4 {
            let textChanged = compareText ? """
            AND NOT EXISTS (
                SELECT 1 FROM library_search_fts f WHERE f.rowid = library_search_keys.rowid
                AND f.primary_text IS ?5 AND f.secondary_text IS ?6
            )
            """ : ""

            return try prepare("""
            INSERT OR REPLACE INTO library_search_fts (
                rowid, server_id, user_id, item_type, item_id, primary_text, secondary_text
            )
            SELECT rowid, server_id, user_id, item_type, item_id, ?5, ?6
            FROM library_search_keys
            WHERE server_id = ?1 AND user_id = ?2 AND item_type = ?3 AND item_id = ?4 \(textChanged);
            """)
        }
        return try prepare("""
        INSERT INTO library_search_fts (
            server_id, user_id, item_type, item_id, primary_text, secondary_text
        ) VALUES (?, ?, ?, ?, ?, ?);
        """)
    }

    private func replaceFTSRow(
        keyStmt: OpaquePointer,
        insertStmt: OpaquePointer,
        scope: LibraryScope,
        itemType: LibrarySyncItemType,
        itemID: String,
        primaryText: String,
        secondaryText: String
    ) throws {
        sqlite3_reset(keyStmt)
        sqlite3_clear_bindings(keyStmt)
        try bindText(keyStmt, index: 1, value: scope.serverID)
        try bindText(keyStmt, index: 2, value: scope.userID)
        try bindText(keyStmt, index: 3, value: itemType.rawValue)
        try bindText(keyStmt, index: 4, value: itemID)
        try stepDone(keyStmt)

        sqlite3_reset(insertStmt)
        sqlite3_clear_bindings(insertStmt)
        try bindText(insertStmt, index: 1, value: scope.serverID)
        try bindText(insertStmt, index: 2, value: scope.userID)
        try bindText(insertStmt, index: 3, value: itemType.rawValue)
        try bindText(insertStmt, index: 4, value: itemID)
        try bindText(insertStmt, index: 5, value: primaryText)
        try bindText(insertStmt, index: 6, value: secondaryText)
        try stepDone(insertStmt)
    }

    private func inTransaction(checkCancellation: Bool = false, _ body: () throws -> Void) throws {
        if checkCancellation { try Task.checkCancellation() }
        try Self.execute("BEGIN IMMEDIATE;", on: connection.handle)
        do {
            try body()
            if checkCancellation { try Task.checkCancellation() }
            try Self.execute("COMMIT;", on: connection.handle)
        } catch {
            _ = try? Self.execute("ROLLBACK;", on: connection.handle)
            throw error
        }
    }

    private func prepare(_ sql: String) throws -> OpaquePointer {
        var stmt: OpaquePointer?
        let rc = sqlite3_prepare_v2(connection.handle, sql, -1, &stmt, nil)
        guard rc == SQLITE_OK, let prepared = stmt else {
            throw LocalLibraryStoreError.queryFailed(code: rc)
        }
        return prepared
    }

    private func stepDone(_ stmt: OpaquePointer) throws {
        let rc = sqlite3_step(stmt)
        guard rc == SQLITE_DONE else {
            throw LocalLibraryStoreError.queryFailed(code: rc)
        }
    }

    private func bindText(_ stmt: OpaquePointer, index: Int32, value: String) throws {
        let byteCount = UInt64(value.utf8.count)
        let rc = value.withCString { ptr in
            sqlite3_bind_text64(stmt, index, ptr, byteCount, sqliteTransient, UInt8(SQLITE_UTF8))
        }
        guard rc == SQLITE_OK else {
            throw LocalLibraryStoreError.statementBindFailed(code: rc)
        }
    }

    private func bindOptionalText(_ stmt: OpaquePointer, index: Int32, value: String?) throws {
        if let value {
            try bindText(stmt, index: index, value: value)
        } else {
            let rc = sqlite3_bind_null(stmt, index)
            guard rc == SQLITE_OK else {
                throw LocalLibraryStoreError.statementBindFailed(code: rc)
            }
        }
    }

    private func bindOptionalInt(_ stmt: OpaquePointer, index: Int32, value: Int?) {
        if let value {
            sqlite3_bind_int64(stmt, index, Int64(value))
        } else {
            sqlite3_bind_null(stmt, index)
        }
    }

    private func bindOptionalInt64(_ stmt: OpaquePointer, index: Int32, value: Int64?) {
        if let value {
            sqlite3_bind_int64(stmt, index, value)
        } else {
            sqlite3_bind_null(stmt, index)
        }
    }

    private func bindOptionalDouble(_ stmt: OpaquePointer, index: Int32, value: Double?) {
        if let value {
            sqlite3_bind_double(stmt, index, value)
        } else {
            sqlite3_bind_null(stmt, index)
        }
    }

    private func columnString(_ stmt: OpaquePointer, index: Int32) -> String? {
        guard sqlite3_column_type(stmt, index) != SQLITE_NULL,
              let cString = sqlite3_column_text(stmt, index) else {
            return nil
        }
        let count = Int(sqlite3_column_bytes(stmt, index))
        return String(decoding: UnsafeBufferPointer(start: cString, count: count), as: UTF8.self)
    }

    private func columnOptionalInt(_ stmt: OpaquePointer, index: Int32) -> Int? {
        guard sqlite3_column_type(stmt, index) != SQLITE_NULL else { return nil }
        return Int(sqlite3_column_int64(stmt, index))
    }

    private func columnOptionalInt64(_ stmt: OpaquePointer, index: Int32) -> Int64? {
        guard sqlite3_column_type(stmt, index) != SQLITE_NULL else { return nil }
        return sqlite3_column_int64(stmt, index)
    }

    private func columnOptionalDouble(_ stmt: OpaquePointer, index: Int32) -> Double? {
        guard sqlite3_column_type(stmt, index) != SQLITE_NULL else { return nil }
        return sqlite3_column_double(stmt, index)
    }

    private func columnDate(_ stmt: OpaquePointer, index: Int32) -> Date? {
        guard let seconds = columnOptionalDouble(stmt, index: index) else { return nil }
        return Date(timeIntervalSince1970: seconds)
    }

    private func encodeStrings(_ values: [String]) -> String {
        guard !values.isEmpty,
              let data = try? JSONEncoder().encode(values),
              let string = String(data: data, encoding: .utf8) else {
            return "[]"
        }
        return string
    }

    private func decodeStrings(_ json: String?) -> [String] {
        guard let json, let data = json.data(using: .utf8),
              let decoded = try? JSONDecoder().decode([String].self, from: data) else {
            return []
        }
        return decoded
    }

    // MARK: - Pragmas & Migrations

    private static func configurePragmas(on db: OpaquePointer, isInMemory: Bool) throws {
        try execute("PRAGMA foreign_keys = ON;", on: db)
        try execute("PRAGMA busy_timeout = 5000;", on: db)
        for type in LibrarySyncItemType.allCases {
            try execute("""
            CREATE TEMP TABLE unchanged_\(type.rawValue) (
                server_id TEXT NOT NULL, user_id TEXT NOT NULL, item_id TEXT NOT NULL, generation TEXT NOT NULL,
                PRIMARY KEY (server_id, user_id, item_id)
            ) WITHOUT ROWID;
            """, on: db)
        }
        if !isInMemory {
            try execute("PRAGMA journal_mode = WAL;", on: db)
            try execute("PRAGMA synchronous = NORMAL;", on: db)
        }
    }

    private static func readUserVersion(on db: OpaquePointer) throws -> Int {
        var stmt: OpaquePointer?
        let rc = sqlite3_prepare_v2(db, "PRAGMA user_version;", -1, &stmt, nil)
        guard rc == SQLITE_OK, let stmt else {
            throw LocalLibraryStoreError.queryFailed(code: rc)
        }
        defer { sqlite3_finalize(stmt) }
        guard sqlite3_step(stmt) == SQLITE_ROW else {
            return 0
        }
        return Int(sqlite3_column_int64(stmt, 0))
    }

    private static func execute(_ sql: String, on db: OpaquePointer) throws {
        let rc = sqlite3_exec(db, sql, nil, nil, nil)
        guard rc == SQLITE_OK else {
            throw LocalLibraryStoreError.queryFailed(code: rc)
        }
    }

    private static func migrate(on db: OpaquePointer, maxVersion: Int) throws {
        var currentVersion = try readUserVersion(on: db)

        if currentVersion < 1 && maxVersion >= 1 {
            try applyMigration(version: 1, summary: "Create scoped music library tables and indexes", on: db) {
                try execute("""
                CREATE TABLE IF NOT EXISTS schema_migrations (
                    version INTEGER PRIMARY KEY,
                    applied_at REAL NOT NULL,
                    summary TEXT NOT NULL
                );

                CREATE TABLE IF NOT EXISTS sync_state (
                    server_id TEXT NOT NULL,
                    user_id TEXT NOT NULL,
                    item_type TEXT NOT NULL,
                    last_completed_sync_id TEXT,
                    last_completed_at REAL,
                    last_attempted_at REAL,
                    last_item_count INTEGER NOT NULL DEFAULT 0,
                    last_error_code TEXT,
                    last_error_message TEXT,
                    PRIMARY KEY (server_id, user_id, item_type)
                );

                CREATE TABLE IF NOT EXISTS artists (
                    server_id TEXT NOT NULL,
                    user_id TEXT NOT NULL,
                    item_id TEXT NOT NULL,
                    name TEXT NOT NULL,
                    sort_name TEXT NOT NULL,
                    overview TEXT,
                    genres_json TEXT NOT NULL DEFAULT '[]',
                    is_favorite INTEGER NOT NULL DEFAULT 0,
                    date_created TEXT,
                    primary_image_tag TEXT,
                    sync_generation TEXT NOT NULL,
                    updated_at REAL NOT NULL,
                    PRIMARY KEY (server_id, user_id, item_id)
                );

                CREATE TABLE IF NOT EXISTS albums (
                    server_id TEXT NOT NULL,
                    user_id TEXT NOT NULL,
                    item_id TEXT NOT NULL,
                    title TEXT NOT NULL,
                    sort_name TEXT NOT NULL,
                    artist_id TEXT,
                    artist_name TEXT NOT NULL,
                    production_year INTEGER,
                    overview TEXT,
                    genres_json TEXT NOT NULL DEFAULT '[]',
                    is_favorite INTEGER NOT NULL DEFAULT 0,
                    child_count INTEGER,
                    duration_seconds REAL NOT NULL DEFAULT 0,
                    date_created TEXT,
                    primary_image_tag TEXT,
                    sync_generation TEXT NOT NULL,
                    updated_at REAL NOT NULL,
                    PRIMARY KEY (server_id, user_id, item_id)
                );

                CREATE TABLE IF NOT EXISTS tracks (
                    server_id TEXT NOT NULL,
                    user_id TEXT NOT NULL,
                    item_id TEXT NOT NULL,
                    title TEXT NOT NULL,
                    sort_name TEXT NOT NULL,
                    artist TEXT NOT NULL,
                    artist_id TEXT,
                    album_id TEXT NOT NULL,
                    album_title TEXT NOT NULL,
                    production_year INTEGER,
                    disc_number INTEGER NOT NULL DEFAULT 1,
                    track_number INTEGER NOT NULL DEFAULT 1,
                    duration_seconds REAL NOT NULL DEFAULT 0,
                    media_source_id TEXT,
                    container TEXT,
                    codec TEXT,
                    bitrate INTEGER,
                    sample_rate INTEGER,
                    channels INTEGER,
                    size_bytes INTEGER,
                    normalization_gain_db REAL,
                    genres_json TEXT NOT NULL DEFAULT '[]',
                    is_favorite INTEGER NOT NULL DEFAULT 0,
                    play_count INTEGER NOT NULL DEFAULT 0,
                    date_created TEXT,
                    primary_image_tag TEXT,
                    sync_generation TEXT NOT NULL,
                    updated_at REAL NOT NULL,
                    PRIMARY KEY (server_id, user_id, item_id)
                );

                CREATE TABLE IF NOT EXISTS playlists (
                    server_id TEXT NOT NULL,
                    user_id TEXT NOT NULL,
                    item_id TEXT NOT NULL,
                    title TEXT NOT NULL,
                    sort_name TEXT NOT NULL,
                    overview TEXT,
                    is_favorite INTEGER NOT NULL DEFAULT 0,
                    item_count INTEGER NOT NULL DEFAULT 0,
                    duration_seconds REAL NOT NULL DEFAULT 0,
                    date_created TEXT,
                    primary_image_tag TEXT,
                    sync_generation TEXT NOT NULL,
                    updated_at REAL NOT NULL,
                    PRIMARY KEY (server_id, user_id, item_id)
                );

                CREATE TABLE IF NOT EXISTS playlist_items (
                    server_id TEXT NOT NULL,
                    user_id TEXT NOT NULL,
                    playlist_id TEXT NOT NULL,
                    position INTEGER NOT NULL,
                    track_id TEXT NOT NULL,
                    playlist_item_id TEXT,
                    sync_generation TEXT NOT NULL,
                    PRIMARY KEY (server_id, user_id, playlist_id, position)
                );

                CREATE INDEX IF NOT EXISTS idx_artists_scope_sort
                    ON artists (server_id, user_id, sort_name COLLATE NOCASE, item_id);
                CREATE INDEX IF NOT EXISTS idx_artists_scope_gen
                    ON artists (server_id, user_id, sync_generation);

                CREATE INDEX IF NOT EXISTS idx_albums_scope_sort
                    ON albums (server_id, user_id, sort_name COLLATE NOCASE, item_id);
                CREATE INDEX IF NOT EXISTS idx_albums_scope_gen
                    ON albums (server_id, user_id, sync_generation);

                CREATE INDEX IF NOT EXISTS idx_tracks_scope_sort
                    ON tracks (server_id, user_id, artist COLLATE NOCASE, album_title COLLATE NOCASE, disc_number, track_number, title COLLATE NOCASE, item_id);
                CREATE INDEX IF NOT EXISTS idx_tracks_scope_album
                    ON tracks (server_id, user_id, album_id, disc_number, track_number);
                CREATE INDEX IF NOT EXISTS idx_tracks_scope_gen
                    ON tracks (server_id, user_id, sync_generation);

                CREATE INDEX IF NOT EXISTS idx_playlists_scope_sort
                    ON playlists (server_id, user_id, sort_name COLLATE NOCASE, item_id);
                CREATE INDEX IF NOT EXISTS idx_playlists_scope_gen
                    ON playlists (server_id, user_id, sync_generation);

                CREATE INDEX IF NOT EXISTS idx_playlist_items_scope_playlist
                    ON playlist_items (server_id, user_id, playlist_id, position);
                """, on: db)
            }
            currentVersion = 1
        }

        if currentVersion < 2 && maxVersion >= 2 {
            try applyMigration(version: 2, summary: "Add FTS5 indexed search table and backfill existing records", on: db) {
                try execute("""
                CREATE VIRTUAL TABLE IF NOT EXISTS library_search_fts USING fts5(
                    server_id UNINDEXED,
                    user_id UNINDEXED,
                    item_type UNINDEXED,
                    item_id UNINDEXED,
                    primary_text,
                    secondary_text,
                    tokenize='unicode61 remove_diacritics 2'
                );

                INSERT INTO library_search_fts (server_id, user_id, item_type, item_id, primary_text, secondary_text)
                SELECT server_id, user_id, 'artists', item_id, name, '' FROM artists;

                INSERT INTO library_search_fts (server_id, user_id, item_type, item_id, primary_text, secondary_text)
                SELECT server_id, user_id, 'albums', item_id, title, artist_name FROM albums;

                INSERT INTO library_search_fts (server_id, user_id, item_type, item_id, primary_text, secondary_text)
                SELECT server_id, user_id, 'tracks', item_id, title, artist || ' ' || album_title FROM tracks;

                INSERT INTO library_search_fts (server_id, user_id, item_type, item_id, primary_text, secondary_text)
                SELECT server_id, user_id, 'playlists', item_id, title, COALESCE(overview, '') FROM playlists;
                """, on: db)
            }
            currentVersion = 2
        }

        if currentVersion < 3 && maxVersion >= 3 {
            try applyMigration(version: 3, summary: "Keep playback dates, release dates and album collections", on: db) {
                try execute("""
                ALTER TABLE tracks ADD COLUMN last_played_date TEXT;
                ALTER TABLE tracks ADD COLUMN release_date TEXT;
                CREATE TABLE album_collections (
                    server_id TEXT NOT NULL,
                    user_id TEXT NOT NULL,
                    item_id TEXT NOT NULL,
                    title TEXT NOT NULL,
                    album_ids TEXT NOT NULL,
                    PRIMARY KEY (server_id, user_id, item_id)
                );
                """, on: db)
            }
            currentVersion = 3
        }

        if currentVersion < 4 && maxVersion >= 4 {
            try applyMigration(version: 4, summary: "Index search row identities for paged imports", on: db) {
                try execute("""
                CREATE TABLE library_search_keys (
                    rowid INTEGER PRIMARY KEY,
                    server_id TEXT NOT NULL,
                    user_id TEXT NOT NULL,
                    item_type TEXT NOT NULL,
                    item_id TEXT NOT NULL,
                    UNIQUE (server_id, user_id, item_type, item_id)
                );

                INSERT INTO library_search_keys (rowid, server_id, user_id, item_type, item_id)
                SELECT rowid, server_id, user_id, item_type, item_id FROM library_search_fts;

                CREATE TRIGGER delete_library_search_row AFTER DELETE ON library_search_keys
                BEGIN
                    DELETE FROM library_search_fts WHERE rowid = OLD.rowid;
                END;
                """, on: db)
            }
            currentVersion = 4
        }

        if currentVersion < 5 && maxVersion >= 5 {
            try applyMigration(version: 5, summary: "Preserve explicit unplayed track history", on: db) {
                try execute("ALTER TABLE tracks ADD COLUMN explicit_unplayed_history INTEGER NOT NULL DEFAULT 0;", on: db)
            }
        }
    }

    private static func applyMigration(
        version: Int,
        summary: String,
        on db: OpaquePointer,
        body: () throws -> Void
    ) throws {
        do {
            try execute("BEGIN IMMEDIATE;", on: db)
            try body()

            var stmt: OpaquePointer?
            let insertSQL = "INSERT OR REPLACE INTO schema_migrations (version, applied_at, summary) VALUES (?, ?, ?);"
            guard sqlite3_prepare_v2(db, insertSQL, -1, &stmt, nil) == SQLITE_OK, let stmt else {
                throw LocalLibraryStoreError.migrationFailed(version: version, code: sqlite3_errcode(db))
            }
            defer { sqlite3_finalize(stmt) }
            sqlite3_bind_int64(stmt, 1, Int64(version))
            sqlite3_bind_double(stmt, 2, Date().timeIntervalSince1970)
            _ = summary.withCString { ptr in
                sqlite3_bind_text(stmt, 3, ptr, -1, sqliteTransient)
            }
            guard sqlite3_step(stmt) == SQLITE_DONE else {
                throw LocalLibraryStoreError.migrationFailed(version: version, code: sqlite3_errcode(db))
            }

            try execute("PRAGMA user_version = \(version);", on: db)
            try execute("COMMIT;", on: db)
        } catch let error as LocalLibraryStoreError {
            _ = try? execute("ROLLBACK;", on: db)
            throw error
        } catch {
            _ = try? execute("ROLLBACK;", on: db)
            throw LocalLibraryStoreError.migrationFailed(version: version, code: sqlite3_errcode(db))
        }
    }
}
