import Foundation

/// Configuration controlling paginated library synchronization behavior.
public struct LibrarySyncConfiguration: Equatable, Sendable {
    private static let startupRefreshInterval: TimeInterval = 60 * 60

    public var pageSize: Int
    public var itemTypes: [LibrarySyncItemType]
    public var syncPlaylistItems: Bool

    public init(
        pageSize: Int = 250,
        itemTypes: [LibrarySyncItemType] = LibrarySyncItemType.allCases,
        syncPlaylistItems: Bool = true
    ) {
        self.pageSize = max(1, min(pageSize, 1000))
        self.itemTypes = itemTypes.isEmpty ? LibrarySyncItemType.allCases : itemTypes
        self.syncPlaylistItems = syncPlaylistItems
    }

    /// A targeted refresh (for example after editing a playlist) only makes that type current.
    public func startupTrigger(
        counts: LibraryCounts,
        metadata: [LibrarySyncItemType: LibrarySyncTypeMetadata],
        syncOnStartup: Bool,
        now: Date = Date()
    ) -> LibrarySyncTrigger? {
        if counts.isEmpty && metadata.values.allSatisfy({ $0.lastCompletedAt == nil }) {
            return .initial
        }
        guard syncOnStartup else { return nil }
        let fresh = itemTypes.allSatisfy { type in
            guard let state = metadata[type], let completed = state.lastCompletedAt else { return false }
            // Only entry reads use these HTTP codes. A catalog-level 403/404 maps to
            // unauthorized/endpointNotFound and still requires a fresh scan.
            if let error = state.lastErrorCode {
                guard type == .playlists,
                      error == LibrarySyncErrorCode.httpStatus(403).storageKey ||
                      error == LibrarySyncErrorCode.httpStatus(404).storageKey else { return false }
            }
            return (0..<Self.startupRefreshInterval).contains(now.timeIntervalSince(completed))
        }
        return fresh ? nil : .startup
    }
}

/// Paginated, interruption-safe Jellyfin library synchronizer.
///
/// Safety guarantees:
/// - Upserts each page atomically into `LocalLibraryStore` scoped by `(serverID, userID, itemID)`.
/// - Isolates failures by `LibrarySyncItemType`: an error while syncing one type leaves other
///   types free to finish and leaves existing cached records intact.
/// - Reconciles (deletes) stale rows for an item type ONLY after a complete, consistent,
///   non-cancelled scan reaches `TotalRecordCount` without pagination drift or duplicates.
/// - Sanitizes all failures so raw server URLs, hostnames, and access tokens never leak.
public final class LibrarySyncEngine: Sendable {
    public let client: JellyfinClient
    public let store: LocalLibraryStore
    public let configuration: LibrarySyncConfiguration

    public init(
        client: JellyfinClient,
        store: LocalLibraryStore,
        configuration: LibrarySyncConfiguration = LibrarySyncConfiguration()
    ) {
        self.client = client
        self.store = store
        self.configuration = configuration
    }

    public func sync(
        session: JellyfinSession,
        trigger: LibrarySyncTrigger = .manualHome,
        itemTypes: [LibrarySyncItemType]? = nil,
        pageSize: Int? = nil,
        onProgress: (@Sendable (LibrarySyncProgress) async -> Void)? = nil
    ) async -> LibrarySyncReport {
        let startedAt = Date()
        let scope = LibraryScope(session: session)
        let requestedTypes = itemTypes.flatMap { $0.isEmpty ? nil : $0 } ?? configuration.itemTypes
        var seenTypes = Set<LibrarySyncItemType>()
        let orderedTypes = requestedTypes.filter { seenTypes.insert($0).inserted }
        let ownsScan = await store.beginScan(scope: scope)
        let effectivePageSize = max(1, min(pageSize ?? configuration.pageSize, 1000))

        let existingCounts = (try? await store.counts(for: scope)) ?? .empty
        let existingMetadata = (try? await store.syncMetadata(for: scope)) ?? [:]
        let isInitialSync = existingCounts.isEmpty
            && existingMetadata.values.allSatisfy { $0.lastCompletedAt == nil }

        var typeStates: [LibrarySyncItemType: LibrarySyncTypeState] = [:]
        for itemType in orderedTypes {
            typeStates[itemType] = LibrarySyncTypeState(itemType: itemType, phase: .pending)
        }

        func emitProgress(activeType: LibrarySyncItemType?) async {
            guard let onProgress else { return }
            let snapshot = LibrarySyncProgress(
                trigger: trigger,
                isInitialSync: isInitialSync,
                orderedTypes: orderedTypes,
                activeType: activeType,
                typeStates: typeStates,
                startedAt: startedAt
            )
            await onProgress(snapshot)
        }

        await emitProgress(activeType: orderedTypes.first)

        var failures: [LibrarySyncFailure] = []
        var wasCancelled = false

        for (index, itemType) in orderedTypes.enumerated() {
            if !ownsScan || Task.isCancelled {
                wasCancelled = true
                for remaining in orderedTypes[index...] {
                    typeStates[remaining]?.phase = .cancelled
                }
                await emitProgress(activeType: nil)
                break
            }

            typeStates[itemType]?.phase = .syncing
            await emitProgress(activeType: itemType)

            var lastAttemptedStartIndex: Int?
            do {
                let staleRemoved = try await syncSingleType(
                    itemType,
                    session: session,
                    scope: scope,
                    pageSize: effectivePageSize,
                    onPageCommitted: { fetchedCount, expectedTotal, pagesCompleted in
                        typeStates[itemType]?.fetchedCount = fetchedCount
                        typeStates[itemType]?.expectedTotal = expectedTotal
                        typeStates[itemType]?.pagesCompleted = pagesCompleted
                        await emitProgress(activeType: itemType)
                    },
                    onPageRequestStarting: { startIndex in
                        lastAttemptedStartIndex = startIndex
                    }
                )
                typeStates[itemType]?.phase = .completed
                typeStates[itemType]?.staleRemovedCount = staleRemoved
                typeStates[itemType]?.failure = nil
                await emitProgress(activeType: itemType)
            } catch where error is CancellationError || Task.isCancelled {
                wasCancelled = true
                typeStates[itemType]?.phase = .cancelled
                for remaining in orderedTypes[(index + 1)...] {
                    typeStates[remaining]?.phase = .cancelled
                }
                await emitProgress(activeType: nil)
                break
            } catch {
                let code = Self.classifyError(error)
                let failure = LibrarySyncFailure.sanitized(
                    itemType: itemType,
                    code: code,
                    pageStartIndex: lastAttemptedStartIndex
                )
                failures.append(failure)
                typeStates[itemType]?.phase = .failed
                typeStates[itemType]?.failure = failure
                try? await store.recordTypeFailure(
                    scope: scope,
                    itemType: itemType,
                    failure: failure
                )
                await emitProgress(activeType: itemType)
            }
        }

        await emitProgress(activeType: nil)

        let countsAfterSync = (try? await store.counts(for: scope)) ?? .empty
        if ownsScan { await store.endScan(scope: scope) }
        let outcome: LibrarySyncOutcome
        if wasCancelled || Task.isCancelled {
            outcome = .cancelled
        } else if failures.isEmpty {
            outcome = .succeeded
        } else if orderedTypes.contains(where: { typeStates[$0]?.phase == .completed }) {
            outcome = .partialFailure
        } else {
            outcome = .failed
        }

        return LibrarySyncReport(
            scope: scope,
            trigger: trigger,
            outcome: outcome,
            startedAt: startedAt,
            finishedAt: Date(),
            typeStates: typeStates,
            orderedTypes: orderedTypes,
            failures: failures,
            countsAfterSync: countsAfterSync
        )
    }

    // MARK: - Single-Type Paginated Scan

    private func syncSingleType(
        _ itemType: LibrarySyncItemType,
        session: JellyfinSession,
        scope: LibraryScope,
        pageSize: Int,
        onPageCommitted: (Int, Int, Int) async -> Void,
        onPageRequestStarting: (Int) -> Void
    ) async throws -> Int {
        let syncGeneration = UUID().uuidString
        var cursor = CatalogCursor()
        var pagesCompleted = 0
        var inaccessibleEntries: LibrarySyncErrorCode?
        var entryFailure: LibrarySyncErrorCode?

        while true {
            try Task.checkCancellation()
            let startIndex = cursor.seenIDs.count
            onPageRequestStarting(startIndex)
            // Request one extra item as a witness to the next page boundary.
            let limit = min(pageSize + 1, 1000)
            switch itemType {
            case .artists:
                let page = try await client.fetchArtistsPage(session: session, startIndex: startIndex, limit: limit)
                let items = try cursor.accept(page)
                if !items.isEmpty {
                    try await store.upsertArtists(items, scope: scope, syncGeneration: syncGeneration)
                }
            case .albums:
                let page = try await client.fetchAlbumsPage(session: session, startIndex: startIndex, limit: limit)
                let items = try cursor.accept(page)
                if !items.isEmpty {
                    try await store.upsertAlbums(items, scope: scope, syncGeneration: syncGeneration)
                }
            case .tracks:
                let page = try await client.fetchTracksPage(session: session, startIndex: startIndex, limit: limit)
                let items = try cursor.accept(page)
                if !items.isEmpty {
                    try await store.upsertTracks(items, scope: scope, syncGeneration: syncGeneration)
                }
            case .playlists:
                let page = try await client.fetchPlaylistsPage(session: session, startIndex: startIndex, limit: limit)
                let items = try cursor.accept(page)
                if !items.isEmpty {
                    try await store.upsertPlaylists(items, scope: scope, syncGeneration: syncGeneration)
                    if configuration.syncPlaylistItems {
                        for playlist in items {
                            try Task.checkCancellation()
                            do {
                                try await syncEntriesForPlaylist(
                                    playlist,
                                    session: session,
                                    scope: scope,
                                    pageSize: pageSize,
                                    syncGeneration: syncGeneration
                                )
                            } catch let LibrarySyncAPIError.code(code) {
                                switch code {
                                case .httpStatus(403), .httpStatus(404):
                                    inaccessibleEntries = inaccessibleEntries ?? code
                                case .inconsistentPagination, .invalidResponse:
                                    // Keep this playlist's previous entries, but let later playlists refresh.
                                    entryFailure = entryFailure ?? code
                                default:
                                    throw LibrarySyncAPIError.code(code)
                                }
                            }
                        }
                    }
                }
            }
            guard let total = cursor.total else { throw LibrarySyncAPIError.code(.inconsistentPagination) }
            pagesCompleted += 1
            await onPageCommitted(cursor.seenIDs.count, total, pagesCompleted)
            guard cursor.seenIDs.count == total else { continue }
            if let entryFailure { throw LibrarySyncAPIError.code(entryFailure) }
            // A complete listing determines which playlists disappeared even
            // when individual member endpoints deny access. Delete orphans only
            // in that case, preserving older entries for every listed playlist.
            let removed = try await finalizeTypeScan(
                session: session,
                itemType: itemType,
                scope: scope,
                syncGeneration: syncGeneration,
                expectedTotal: total,
                prunePlaylistItemsByGeneration: itemType == .playlists && configuration.syncPlaylistItems && inaccessibleEntries == nil
            )
            if let inaccessibleEntries { throw LibrarySyncAPIError.code(inaccessibleEntries) }
            return removed
        }
    }

    private func syncEntriesForPlaylist(
        _ playlist: SyncedPlaylist,
        session: JellyfinSession,
        scope: LibraryScope,
        pageSize: Int,
        syncGeneration: String
    ) async throws {
        let collected: [SyncedPlaylistEntry]
        do {
            collected = try await readPlaylistEntries(playlist, session: session, pageSize: pageSize)
        } catch LibrarySyncAPIError.code(.inconsistentPagination) {
            // Retry just this list from zero. Never mix pages from different reads.
            collected = try await readPlaylistEntries(playlist, session: session, pageSize: pageSize)
        }
        try Task.checkCancellation()
        try await store.replacePlaylistEntries(
            collected,
            forPlaylistID: playlist.id,
            scope: scope,
            syncGeneration: syncGeneration
        )
    }

    private func readPlaylistEntries(
        _ playlist: SyncedPlaylist, session: JellyfinSession, pageSize: Int
    ) async throws -> [SyncedPlaylistEntry] {
        var collected: [SyncedPlaylistEntry] = []
        var seenEntryIDs: [String: String] = [:]
        var witness: SyncedPlaylistEntry?
        var startIndex = 0
        var expectedTotal: Int?

        while true {
            try Task.checkCancellation()
            let page = try await client.fetchPlaylistItemsPage(
                session: session,
                playlistID: playlist.id,
                startIndex: startIndex,
                limit: min(pageSize + 1, 1000)
            )

            guard let reportedTotal = page.totalRecordCount, reportedTotal >= 0 else {
                throw LibrarySyncAPIError.code(.inconsistentPagination)
            }
            if let reportedStart = page.startIndex, reportedStart != startIndex {
                throw LibrarySyncAPIError.code(.inconsistentPagination)
            }
            if let existingExpected = expectedTotal {
                guard existingExpected == reportedTotal else {
                    throw LibrarySyncAPIError.code(.inconsistentPagination)
                }
            } else {
                expectedTotal = reportedTotal
            }

            if page.items.isEmpty {
                if startIndex < reportedTotal {
                    throw LibrarySyncAPIError.code(.inconsistentPagination)
                }
                break
            }

            if page.items.count > reportedTotal - startIndex || (witness != nil && witness != page.items.first) {
                throw LibrarySyncAPIError.code(.inconsistentPagination)
            }

            // Confirm the boundary occurrence even when the total and all IDs stay unique.
            let overlap = page.items.count > 1 && page.items.count < reportedTotal - startIndex
            witness = overlap ? page.items.last : nil
            let entries = page.items.dropLast(overlap ? 1 : 0)
            for entry in entries {
                guard !entry.trackID.isEmpty else {
                    throw LibrarySyncAPIError.code(.inconsistentPagination)
                }
                // Some Jellyfin versions return the recording ID for every
                // occurrence. Only a true occurrence ID must be unique.
                if let entryID = entry.playlistItemID, !entryID.isEmpty,
                   let previous = seenEntryIDs.updateValue(entry.trackID, forKey: entryID),
                   !(JellyfinIdentity.matches(entryID, previous) && JellyfinIdentity.matches(entryID, entry.trackID)) {
                    throw LibrarySyncAPIError.code(.inconsistentPagination)
                }
            }

            collected.append(contentsOf: entries)
            startIndex += entries.count
            if startIndex >= reportedTotal {
                break
            }
        }

        try Task.checkCancellation()
        guard let finalTotal = expectedTotal, collected.count == finalTotal else {
            throw LibrarySyncAPIError.code(.inconsistentPagination)
        }

        return collected
    }

    // MARK: - Pagination & Completeness Validation

    private struct CatalogCursor {
        var seenIDs = Set<String>()
        var total: Int?
        var nextID: String?

        mutating func accept<Item: Identifiable>(_ page: JellyfinLibraryPage<Item>) throws -> [Item] where Item.ID == String {
            let start = seenIDs.count
            guard let count = page.totalRecordCount, count >= start,
                  total == nil || count == total,
                  page.startIndex == nil || page.startIndex == start,
                  page.items.count <= count - start,
                  !page.items.isEmpty || start == count,
                  nextID == nil || nextID == page.items.first?.id
            else { throw LibrarySyncAPIError.code(.inconsistentPagination) }

            total = count
            // Hold the final row of nonterminal pages until it appears again at
            // the next offset. A server cap of one must still allow progress.
            let overlap = page.items.count > 1 && page.items.count < count - start
            nextID = overlap ? page.items.last?.id : nil
            let items = overlap ? Array(page.items.dropLast()) : page.items
            for item in items {
                guard !item.id.isEmpty, seenIDs.insert(item.id).inserted else {
                    throw LibrarySyncAPIError.code(.inconsistentPagination)
                }
            }
            return items
        }
    }

    private func finalizeTypeScan(
        session: JellyfinSession,
        itemType: LibrarySyncItemType,
        scope: LibraryScope,
        syncGeneration: String,
        expectedTotal: Int,
        prunePlaylistItemsByGeneration: Bool
    ) async throws -> Int {
        try Task.checkCancellation()
        // Confirm a destructive transition with an independent, minimal first page.
        if expectedTotal == 0, try await store.hasRows(scope: scope, itemType: itemType) {
            try await client.confirmEmptyLibraryType(itemType, session: session)
            try Task.checkCancellation()
        }
        return try await store.commitCompletedTypeScan(
            scope: scope,
            itemType: itemType,
            syncGeneration: syncGeneration,
            itemCount: expectedTotal,
            completedAt: Date(),
            prunePlaylistItemsByGeneration: prunePlaylistItemsByGeneration
        )
    }

    private static func classifyError(_ error: Error) -> LibrarySyncErrorCode {
        if error is CancellationError {
            return .cancelled
        }
        if let apiError = error as? LibrarySyncAPIError {
            switch apiError {
            case let .code(code):
                return code
            }
        }
        if error is LocalLibraryStoreError {
            return .storageError
        }
        if let clientError = error as? JellyfinClientError {
            switch clientError {
            case .invalidCredentials, .emptyCredentials, .sessionExpired, .userIdentityMismatch:
                return .unauthorized
            case .endpointNotFound:
                return .endpointNotFound
            case let .httpError(code):
                return .httpStatus(code)
            case .networkFailure:
                return .networkUnavailable
            case .keychainFailure:
                return .storageError
            default:
                return .invalidResponse
            }
        }
        return .networkUnavailable
    }
}
