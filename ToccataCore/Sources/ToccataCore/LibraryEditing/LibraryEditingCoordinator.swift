import Foundation

/// Serialized, session-epoch-guarded coordinator for Jellyfin playlist and album collection edits.
///
/// Guarantees:
/// - Reconciles every uncertain transport/5xx write outcome against fresh authoritative Jellyfin state
///   before retrying, preventing accidental duplicates on add or create.
/// - Reorders and removes exact playlist occurrences via Jellyfin `PlaylistItemId` and latest server order.
/// - Rejects stale writes when the user signs out or switches accounts mid-operation, while preserving
///   active scope and last-used playlist across verified alternate-address switches.
/// - Persists last-used playlist per `(serverID, userID)` scope without writing credentials or server URLs.
public actor LibraryEditingCoordinator {
    private let service: any JellyfinLibraryEditingService
    private let lastUsedStore: LastUsedPlaylistStore
    private let maxUncertainRetries: Int

    private var activeSession: JellyfinSession?
    private var activeScope: LibraryScope?
    private var epoch: UInt64 = 0

    public init(
        service: any JellyfinLibraryEditingService,
        lastUsedStore: LastUsedPlaylistStore = LastUsedPlaylistStore(),
        maxUncertainRetries: Int = 1
    ) {
        self.service = service
        self.lastUsedStore = lastUsedStore
        self.maxUncertainRetries = max(0, maxUncertainRetries)
    }

    public init(
        client: JellyfinClient,
        keyValueStore: any AccountKeyValueStore = UserDefaultsAccountKeyValueStore(),
        maxUncertainRetries: Int = 1
    ) {
        self.service = client
        self.lastUsedStore = LastUsedPlaylistStore(store: keyValueStore)
        self.maxUncertainRetries = max(0, maxUncertainRetries)
    }

    // MARK: - Session Lifecycle

    /// Activates or clears the Jellyfin session. Switching accounts or signing out advances
    /// the monotonic epoch so any in-flight mutation from a prior session is rejected.
    @discardableResult
    public func updateSession(_ session: JellyfinSession?) -> LastUsedPlaylistRecord? {
        let newScope = session.map(LibraryScope.init(session:))
        if newScope != activeScope {
            epoch &+= 1
            activeScope = newScope
        }
        activeSession = session
        return newScope.flatMap { lastUsedStore.load(for: $0) }
    }

    /// Updates the session after a verified alternate-address switch for the same `(serverID, userID)`.
    /// Preserves the current epoch and last-used playlist preference.
    public func updateSessionAddress(_ session: JellyfinSession) {
        let newScope = LibraryScope(session: session)
        guard activeScope == newScope else {
            _ = updateSession(session)
            return
        }
        activeSession = session
    }

    /// Invalidates the current editing session and optionally purges the outgoing scope's
    /// persisted last-used playlist preference.
    public func handleSignOut(purgePersistedState: Bool = true) {
        let outgoingScope = activeScope
        epoch &+= 1
        activeSession = nil
        activeScope = nil
        if purgePersistedState, let outgoingScope {
            lastUsedStore.clear(for: outgoingScope)
        }
    }

    public func currentScope() -> LibraryScope? {
        activeScope
    }

    public func currentEpoch() -> UInt64 {
        epoch
    }

    public func lastUsedPlaylist() -> LastUsedPlaylistRecord? {
        guard let activeScope else { return nil }
        return lastUsedStore.load(for: activeScope)
    }

    // MARK: - Authoritative Reads

    public func fetchPlaylistsSummary() async throws -> [ServerPlaylistMetadata] {
        let context = try requireContext()
        let result = try await mapAPIErrors {
            try await service.fetchPlaylistsSummary(session: context.session)
        }
        try ensureValid(context)
        return result
    }

    public func fetchPlaylistSnapshot(playlistID: String) async throws -> ServerPlaylistSnapshot {
        let context = try requireContext()
        do {
            let result = try await mapAPIErrors {
                try await service.fetchPlaylistSnapshot(session: context.session, playlistID: playlistID)
            }
            try ensureValid(context)
            return result
        } catch LibraryEditingError.playlistUnavailable {
            try ensureValid(context)
            if let last = lastUsedStore.load(for: context.scope),
               LibraryEditingIDResolver.idsMatch(last.playlistID, playlistID) {
                lastUsedStore.clear(for: context.scope)
            }
            throw LibraryEditingError.playlistUnavailable
        }
    }

    public func fetchCollectionsSummary() async throws -> [ServerCollectionMetadata] {
        let context = try requireContext()
        let result = try await mapAPIErrors {
            try await service.fetchCollectionsSummary(session: context.session)
        }
        try ensureValid(context)
        return result
    }

    public func fetchCollectionSnapshot(collectionID: String) async throws -> ServerCollectionSnapshot {
        let context = try requireContext()
        let result = try await mapAPIErrors {
            try await service.fetchCollectionSnapshot(session: context.session, collectionID: collectionID)
        }
        try ensureValid(context)
        return result
    }

    // MARK: - Playlist Operations

    public func createPlaylist(
        name: String,
        trackIDs: [String] = [],
        isPublic: Bool = false,
        overview: String? = nil,
        coverImage: LibraryCoverImagePayload? = nil
    ) async throws -> PlaylistCreateResult {
        let trimmedName = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedName.isEmpty else {
            throw LibraryEditingError.invalidName
        }

        let context = try requireContext()
        let beforePlaylists = try await mapAPIErrors {
            try await service.fetchPlaylistsSummary(session: context.session)
        }
        try ensureValid(context)
        let beforeIDs = Set(beforePlaylists.map(\.id))

        let playlistID: String
        var reconciled = false
        do {
            let id = try await service.createPlaylist(
                session: try currentSession(for: context),
                name: trimmedName,
                trackIDs: trackIDs,
                isPublic: isPublic,
                overview: overview
            )
            try ensureValid(context)
            playlistID = id
        } catch let LibraryEditingAPIError.partialCreation(id, acknowledged, total) {
            // The container exists even if cancellation stopped the append.
            try ensureSameAccount(context)
            return PlaylistCreateResult(
                playlistID: id, snapshot: nil,
                memberWarning: .partialEdit(acknowledged: acknowledged, total: total)
            )
        } catch LibraryEditingAPIError.uncertainOutcome {
            try ensureValid(context)
            let afterPlaylists = try await fetchForReconciliation {
                try await service.fetchPlaylistsSummary(session: try currentSession(for: context))
            }
            try ensureValid(context)

            guard let matched = LibraryEditingReconciler.reconcilePlaylistCreate(
                beforeIDs: beforeIDs,
                afterPlaylists: afterPlaylists,
                requestedName: trimmedName
            ) else {
                // A stale read cannot prove the server abandoned the create.
                throw LibraryEditingError.uncertainOutcomeUnresolved
            }
            playlistID = matched.id
            reconciled = true
        } catch let apiError as LibraryEditingAPIError {
            throw apiError.editingError
        } catch let editError as LibraryEditingError {
            throw editError
        } catch is CancellationError {
            throw LibraryEditingError.cancelled
        } catch {
            throw LibraryEditingError.networkUnavailable
        }

        var coverUploaded = false
        if let coverImage {
            do {
                let cover = try await uploadCover(itemID: playlistID, kind: .playlist, image: coverImage)
                coverUploaded = true
                reconciled = reconciled || cover.reconciledAfterUncertainResponse
            } catch {
                // Creation already succeeded. Return the new container so the cover can be retried in its editor.
                try ensureValid(context)
            }
        }

        try ensureValid(context)
        let snapshot = try await refreshAfterWrite(context) {
            try await service.fetchPlaylistSnapshot(
                session: try currentSession(for: context),
                playlistID: playlistID
            )
        }

        let resolvedTitle = snapshot.map { $0.metadata.name.isEmpty ? trimmedName : $0.metadata.name } ?? trimmedName
        lastUsedStore.save(
            LastUsedPlaylistRecord(playlistID: playlistID, playlistTitle: resolvedTitle),
            for: context.scope
        )

        return PlaylistCreateResult(
            playlistID: playlistID,
            snapshot: snapshot,
            reconciledAfterUncertainResponse: reconciled,
            overviewNotConfirmed: overview.map {
                let requested = $0.trimmingCharacters(in: .whitespacesAndNewlines)
                return !requested.isEmpty && snapshot?.metadata.overview != requested
            } ?? false,
            coverUploaded: coverUploaded
        )
    }

    public func updatePlaylistMetadata(
        playlistID: String,
        name: String? = nil,
        isPublic: Bool? = nil,
        overview: String? = nil
    ) async throws -> PlaylistUpdateResult {
        if let name, name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            throw LibraryEditingError.invalidName
        }
        let context = try requireContext()
        var reconciled = false
        var attempts = 0

        while true {
            try ensureValid(context)
            do {
                try await service.updatePlaylistMetadata(
                    session: try currentSession(for: context),
                    playlistID: playlistID,
                    name: name,
                    isPublic: isPublic,
                    overview: overview
                )
                break
            } catch LibraryEditingAPIError.uncertainOutcome {
                try ensureValid(context)
                let after = try await fetchForReconciliation {
                    try await service.fetchPlaylistSnapshot(
                        session: try currentSession(for: context),
                        playlistID: playlistID
                    )
                }
                try ensureValid(context)
                if LibraryEditingReconciler.isPlaylistMetadataApplied(
                    after: after.metadata,
                    requestedName: name,
                    requestedIsPublic: isPublic,
                    requestedOverview: overview
                ) {
                    reconciled = true
                    break
                }
                attempts += 1
                guard attempts <= maxUncertainRetries else {
                    throw LibraryEditingError.uncertainOutcomeUnresolved
                }
            } catch let apiError as LibraryEditingAPIError {
                throw apiError.editingError
            } catch let editError as LibraryEditingError {
                throw editError
            } catch is CancellationError {
                throw LibraryEditingError.cancelled
            } catch {
                throw LibraryEditingError.networkUnavailable
            }
        }

        try ensureValid(context)
        let snapshot = try await refreshAfterWrite(context) {
            try await service.fetchPlaylistSnapshot(
                session: try currentSession(for: context),
                playlistID: playlistID
            )
        }

        if let existing = lastUsedStore.load(for: context.scope),
           LibraryEditingIDResolver.idsMatch(existing.playlistID, playlistID),
           let title = snapshot?.metadata.name ?? name, !title.isEmpty {
            lastUsedStore.save(
                LastUsedPlaylistRecord(playlistID: playlistID, playlistTitle: title),
                for: context.scope
            )
        }

        return PlaylistUpdateResult(snapshot: snapshot, reconciledAfterUncertainResponse: reconciled)
    }

    /// Adds tracks (including intentional duplicates or an entire album) to a playlist,
    /// reconciling uncertain responses against the pre-write server baseline so retries never
    /// create accidental extra copies.
    public func addTracksToPlaylist(
        playlistID: String,
        trackIDs: [String]
    ) async throws -> PlaylistAddResult {
        guard !trackIDs.isEmpty else {
            throw LibraryEditingError.emptySelection
        }
        let context = try requireContext()

        let baselineSnapshot = try await fetchPlaylistSnapshot(playlistID: playlistID)
        try ensureValid(context)
        let after: ServerPlaylistSnapshot
        let uncertain: Bool
        do {
            try await service.addItemsToPlaylist(
                session: try currentSession(for: context),
                playlistID: playlistID,
                trackIDs: trackIDs
            )
            try ensureValid(context)
            guard let refreshed = try await refreshAfterWrite(context, {
                try await service.fetchPlaylistSnapshot(
                    session: try currentSession(for: context),
                    playlistID: playlistID
                )
            }) else {
                let title = baselineSnapshot.metadata.name
                lastUsedStore.save(
                    LastUsedPlaylistRecord(playlistID: playlistID, playlistTitle: title),
                    for: context.scope
                )
                return PlaylistAddResult(
                    playlistID: playlistID, playlistTitle: title,
                    addedTrackIDs: [], addedEntryIDs: [],
                    alreadyPresentCount: 0, snapshot: nil,
                    reconciledAfterUncertainResponse: false
                )
            }
            after = refreshed
            uncertain = false
        } catch LibraryEditingAPIError.uncertainOutcome {
            try ensureValid(context)
            after = try await fetchForReconciliation {
                try await service.fetchPlaylistSnapshot(
                    session: try currentSession(for: context),
                    playlistID: playlistID
                )
            }
            uncertain = true
        } catch let apiError as LibraryEditingAPIError {
            throw apiError.editingError
        } catch let editError as LibraryEditingError {
            throw editError
        } catch is CancellationError {
            throw LibraryEditingError.cancelled
        } catch {
            throw LibraryEditingError.networkUnavailable
        }

        try ensureValid(context)
        let match = LibraryEditingReconciler.matchPlaylistAdd(
            baseline: baselineSnapshot.entries,
            after: after.entries,
            requestedTrackIDs: trackIDs
        )
        // The first read can race a late server commit. Never replay a
        // non-idempotent append, even if some entries are already visible.
        guard !uncertain || match.remaining.isEmpty else {
            if !match.added.isEmpty {
                throw LibraryEditingError.partialEdit(acknowledged: match.added.count, total: trackIDs.count)
            }
            throw LibraryEditingError.uncertainOutcomeUnresolved
        }
        let added = match.added

        let originalIDs = Set(baselineSnapshot.entries.map { JellyfinIdentity.normalize($0.trackID) })
        let alreadyPresent = match.remaining.filter { originalIDs.contains(JellyfinIdentity.normalize($0)) }
        let title = after.metadata.name.isEmpty ? baselineSnapshot.metadata.name : after.metadata.name
        lastUsedStore.save(
            LastUsedPlaylistRecord(playlistID: playlistID, playlistTitle: title),
            for: context.scope
        )
        return PlaylistAddResult(
            playlistID: playlistID,
            playlistTitle: title,
            addedTrackIDs: added.map(\.trackID),
            addedEntryIDs: added.map(\.playlistItemID),
            alreadyPresentCount: alreadyPresent.count,
            snapshot: after,
            reconciledAfterUncertainResponse: uncertain
        )
    }

    /// Removes a single playlist occurrence identified by its exact `PlaylistItemId`
    /// without touching other duplicate copies or deleting media from Jellyfin.
    public func removePlaylistEntry(
        playlistID: String,
        entryID: String
    ) async throws -> PlaylistRemoveResult {
        let context = try requireContext()

        let latest = try await mapAPIErrors {
            try await service.fetchPlaylistSnapshot(
                session: try currentSession(for: context),
                playlistID: playlistID
            )
        }
        try ensureValid(context)

        guard let currentIndex = latest.entries.firstIndex(where: { LibraryEditingIDResolver.idsMatch($0.id, entryID) }) else {
            throw LibraryEditingError.entryNotFound
        }
        let isLocal = PlaylistOccurrenceOrder.isLocal(entryID)
        var expectedTracks = latest.entries.map(\.trackID)
        expectedTracks.remove(at: currentIndex)

        var reconciled = false
        var attempts = 0

        while true {
            try ensureValid(context)
            do {
                try await service.removeEntriesFromPlaylist(
                    session: try currentSession(for: context),
                    playlistID: playlistID,
                    entryIDs: [entryID]
                )
                break
            } catch LibraryEditingAPIError.uncertainOutcome {
                try ensureValid(context)
                let after = try await fetchForReconciliation {
                    try await service.fetchPlaylistSnapshot(
                        session: try currentSession(for: context),
                        playlistID: playlistID
                    )
                }
                try ensureValid(context)
                let outcome: PlaylistRemoveReconciliation
                if isLocal {
                    outcome = try reconcileLocalOccurrence(before: latest, after: after, expectedTracks: expectedTracks)
                        ? .alreadyApplied : .notApplied
                } else {
                    outcome = LibraryEditingReconciler.reconcilePlaylistRemove(after: after.entries, targetEntryID: entryID)
                }
                switch outcome {
                case .alreadyApplied:
                    return PlaylistRemoveResult(
                        playlistID: playlistID,
                        removedEntryID: entryID,
                        snapshot: after,
                        reconciledAfterUncertainResponse: true
                    )
                case .notApplied:
                    reconciled = true
                    attempts += 1
                    guard attempts <= maxUncertainRetries else {
                        throw LibraryEditingError.uncertainOutcomeUnresolved
                    }
                }
            } catch let apiError as LibraryEditingAPIError {
                throw apiError.editingError
            } catch let editError as LibraryEditingError {
                throw editError
            } catch is CancellationError {
                throw LibraryEditingError.cancelled
            } catch {
                throw LibraryEditingError.networkUnavailable
            }
        }

        try ensureValid(context)
        let after = try await refreshAfterWrite(context) {
            try await service.fetchPlaylistSnapshot(
                session: try currentSession(for: context),
                playlistID: playlistID
            )
        }
        return PlaylistRemoveResult(
            playlistID: playlistID,
            removedEntryID: entryID,
            snapshot: after,
            reconciledAfterUncertainResponse: reconciled
        )
    }

    /// Reorders a single playlist occurrence (`PlaylistItemId`) against the latest authoritative
    /// server order, reconciling uncertain responses before retrying.
    public func movePlaylistEntry(
        playlistID: String,
        entryID: String,
        toIndex targetIndex: Int
    ) async throws -> PlaylistMoveResult {
        let context = try requireContext()

        let latest = try await mapAPIErrors {
            try await service.fetchPlaylistSnapshot(
                session: try currentSession(for: context),
                playlistID: playlistID
            )
        }
        try ensureValid(context)

        guard let currentIndex = latest.entries.firstIndex(where: {
            LibraryEditingIDResolver.idsMatch($0.playlistItemID, entryID)
        }) else {
            throw LibraryEditingError.entryNotFound
        }

        let clampedTarget = min(max(0, targetIndex), max(0, latest.entries.count - 1))
        if currentIndex == clampedTarget {
            return PlaylistMoveResult(
                playlistID: playlistID,
                movedEntryID: entryID,
                fromIndex: currentIndex,
                toIndex: clampedTarget,
                snapshot: latest,
                reconciledAfterUncertainResponse: false
            )
        }

        let isLocal = PlaylistOccurrenceOrder.isLocal(entryID)
        var expectedTracks = latest.entries.map(\.trackID)
        let movedTrack = expectedTracks.remove(at: currentIndex)
        expectedTracks.insert(movedTrack, at: clampedTarget)

        var desiredIndex = clampedTarget
        var reconciled = false
        var attempts = 0

        while true {
            try ensureValid(context)
            do {
                try await service.movePlaylistEntry(
                    session: try currentSession(for: context),
                    playlistID: playlistID,
                    entryID: entryID,
                    newIndex: desiredIndex
                )
                break
            } catch LibraryEditingAPIError.uncertainOutcome {
                try ensureValid(context)
                let after = try await fetchForReconciliation {
                    try await service.fetchPlaylistSnapshot(
                        session: try currentSession(for: context),
                        playlistID: playlistID
                    )
                }
                try ensureValid(context)
                let outcome: PlaylistMoveReconciliation
                if isLocal {
                    outcome = try reconcileLocalOccurrence(before: latest, after: after, expectedTracks: expectedTracks)
                        ? .alreadyApplied(finalIndex: desiredIndex)
                        : .notApplied(currentIndex: currentIndex, targetIndex: desiredIndex)
                } else {
                    outcome = LibraryEditingReconciler.reconcilePlaylistMove(
                        after: after.entries, targetEntryID: entryID, targetIndex: desiredIndex
                    )
                }
                switch outcome {
                case let .alreadyApplied(finalIndex):
                    return PlaylistMoveResult(
                        playlistID: playlistID,
                        movedEntryID: entryID,
                        fromIndex: currentIndex,
                        toIndex: finalIndex,
                        snapshot: after,
                        reconciledAfterUncertainResponse: true
                    )
                case .entryMissing:
                    throw LibraryEditingError.entryNotFound
                case let .notApplied(_, resolvedTarget):
                    reconciled = true
                    desiredIndex = resolvedTarget
                    attempts += 1
                    guard attempts <= maxUncertainRetries else {
                        throw LibraryEditingError.uncertainOutcomeUnresolved
                    }
                }
            } catch let apiError as LibraryEditingAPIError {
                throw apiError.editingError
            } catch let editError as LibraryEditingError {
                throw editError
            } catch is CancellationError {
                throw LibraryEditingError.cancelled
            } catch {
                throw LibraryEditingError.networkUnavailable
            }
        }

        try ensureValid(context)
        let after = try await refreshAfterWrite(context) {
            try await service.fetchPlaylistSnapshot(
                session: try currentSession(for: context),
                playlistID: playlistID
            )
        }
        let finalIndex = isLocal ? desiredIndex : after?.entries.firstIndex(where: {
            LibraryEditingIDResolver.idsMatch($0.playlistItemID, entryID)
        }) ?? desiredIndex

        return PlaylistMoveResult(
            playlistID: playlistID,
            movedEntryID: entryID,
            fromIndex: currentIndex,
            toIndex: finalIndex,
            snapshot: after,
            reconciledAfterUncertainResponse: reconciled
        )
    }

    // MARK: - Album Collection Operations

    public func createCollection(
        name: String,
        albumIDs: [String] = [],
        overview: String? = nil,
        coverImage: LibraryCoverImagePayload? = nil
    ) async throws -> CollectionCreateResult {
        let trimmedName = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedName.isEmpty else {
            throw LibraryEditingError.invalidName
        }

        let context = try requireContext()
        let beforeCollections = try await mapAPIErrors {
            try await service.fetchCollectionsSummary(session: try currentSession(for: context))
        }
        try ensureValid(context)
        let beforeIDs = Set(beforeCollections.map(\.id))

        let collectionID: String
        var reconciled = false
        do {
            let id = try await service.createCollection(
                session: try currentSession(for: context),
                name: trimmedName,
                albumIDs: albumIDs,
                overview: overview
            )
            try ensureValid(context)
            collectionID = id
        } catch let LibraryEditingAPIError.partialCreation(id, acknowledged, total) {
            // The container exists even if cancellation stopped the append.
            try ensureSameAccount(context)
            return CollectionCreateResult(
                collectionID: id, snapshot: nil,
                memberWarning: .partialEdit(acknowledged: acknowledged, total: total)
            )
        } catch LibraryEditingAPIError.uncertainOutcome {
            try ensureValid(context)
            let afterCollections = try await fetchForReconciliation {
                try await service.fetchCollectionsSummary(session: try currentSession(for: context))
            }
            try ensureValid(context)

            guard let matched = LibraryEditingReconciler.reconcileCollectionCreate(
                beforeIDs: beforeIDs,
                afterCollections: afterCollections,
                requestedName: trimmedName
            ) else {
                // A stale read cannot prove the server abandoned the create.
                throw LibraryEditingError.uncertainOutcomeUnresolved
            }
            collectionID = matched.id
            reconciled = true
        } catch let apiError as LibraryEditingAPIError {
            throw apiError.editingError
        } catch let editError as LibraryEditingError {
            throw editError
        } catch is CancellationError {
            throw LibraryEditingError.cancelled
        } catch {
            throw LibraryEditingError.networkUnavailable
        }

        var coverUploaded = false
        if let coverImage {
            do {
                let cover = try await uploadCover(itemID: collectionID, kind: .collection, image: coverImage)
                coverUploaded = true
                reconciled = reconciled || cover.reconciledAfterUncertainResponse
            } catch {
                // Creation already succeeded. Return the new container so the cover can be retried in its editor.
                try ensureValid(context)
            }
        }

        try ensureValid(context)
        var snapshot = try await refreshAfterWrite(context) {
            try await service.fetchCollectionSnapshot(
                session: try currentSession(for: context),
                collectionID: collectionID
            )
        }

        // A server can accept the container (and cover) before persisting
        // all of its initial members. Never issue another create in this case.
        let missing = snapshot.map {
            LibraryEditingReconciler.reconcileCollectionAdd(
                afterAlbums: $0.albums, requestedAlbumIDs: albumIDs
            ).remainingAlbumIDs
        } ?? []
        if !missing.isEmpty {
            do {
                let added = try await addAlbumsToCollection(collectionID: collectionID, albumIDs: missing)
                snapshot = added.snapshot
                reconciled = true
            } catch {
                // Return the saved container so the editor can retry missing members.
                try ensureValid(context)
            }
        }
        try ensureValid(context)

        return CollectionCreateResult(
            collectionID: collectionID,
            snapshot: snapshot,
            reconciledAfterUncertainResponse: reconciled,
            coverUploaded: coverUploaded
        )
    }

    public func updateCollectionMetadata(
        collectionID: String,
        name: String? = nil,
        overview: String? = nil
    ) async throws -> CollectionUpdateResult {
        if let name, name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            throw LibraryEditingError.invalidName
        }
        let context = try requireContext()
        var reconciled = false
        var attempts = 0

        while true {
            try ensureValid(context)
            do {
                try await service.updateCollectionMetadata(
                    session: try currentSession(for: context),
                    collectionID: collectionID,
                    name: name,
                    overview: overview
                )
                break
            } catch LibraryEditingAPIError.uncertainOutcome {
                try ensureValid(context)
                let after = try await fetchForReconciliation {
                    try await service.fetchCollectionSnapshot(
                        session: try currentSession(for: context),
                        collectionID: collectionID
                    )
                }
                try ensureValid(context)
                if LibraryEditingReconciler.isCollectionMetadataApplied(
                    after: after.metadata,
                    requestedName: name,
                    requestedOverview: overview
                ) {
                    reconciled = true
                    break
                }
                attempts += 1
                guard attempts <= maxUncertainRetries else {
                    throw LibraryEditingError.uncertainOutcomeUnresolved
                }
            } catch let apiError as LibraryEditingAPIError {
                throw apiError.editingError
            } catch let editError as LibraryEditingError {
                throw editError
            } catch is CancellationError {
                throw LibraryEditingError.cancelled
            } catch {
                throw LibraryEditingError.networkUnavailable
            }
        }

        try ensureValid(context)
        let snapshot = try await refreshAfterWrite(context) {
            try await service.fetchCollectionSnapshot(
                session: try currentSession(for: context),
                collectionID: collectionID
            )
        }
        return CollectionUpdateResult(snapshot: snapshot, reconciledAfterUncertainResponse: reconciled)
    }

    /// Adds albums to a collection, checking authoritative server membership first and
    /// reconciling any uncertain response so only missing albums are ever retried.
    public func addAlbumsToCollection(
        collectionID: String,
        albumIDs: [String]
    ) async throws -> CollectionMembershipResult {
        guard !albumIDs.isEmpty else {
            throw LibraryEditingError.emptySelection
        }
        let context = try requireContext()

        let baseline = try await mapAPIErrors {
            try await service.fetchCollectionSnapshot(
                session: try currentSession(for: context),
                collectionID: collectionID
            )
        }
        try ensureValid(context)

        let initialDelta = LibraryEditingReconciler.reconcileCollectionAdd(
            afterAlbums: baseline.albums,
            requestedAlbumIDs: albumIDs
        )
        if initialDelta.isFullySatisfied {
            return CollectionMembershipResult(
                collectionID: collectionID,
                collectionTitle: baseline.metadata.name,
                changedAlbumIDs: [],
                alreadySatisfiedAlbumIDs: initialDelta.alreadySatisfiedAlbumIDs,
                snapshot: baseline,
                reconciledAfterUncertainResponse: false
            )
        }

        var remaining = initialDelta.remainingAlbumIDs
        var reconciled = false
        var attempts = 0

        while !remaining.isEmpty {
            try ensureValid(context)
            do {
                try await service.addAlbumsToCollection(
                    session: try currentSession(for: context),
                    collectionID: collectionID,
                    albumIDs: remaining
                )
                break
            } catch LibraryEditingAPIError.uncertainOutcome {
                try ensureValid(context)
                let after = try await fetchForReconciliation {
                    try await service.fetchCollectionSnapshot(
                        session: try currentSession(for: context),
                        collectionID: collectionID
                    )
                }
                try ensureValid(context)

                let delta = LibraryEditingReconciler.reconcileCollectionAdd(
                    afterAlbums: after.albums,
                    requestedAlbumIDs: remaining
                )
                if delta.isFullySatisfied {
                    return CollectionMembershipResult(
                        collectionID: collectionID,
                        collectionTitle: after.metadata.name.isEmpty ? baseline.metadata.name : after.metadata.name,
                        changedAlbumIDs: initialDelta.remainingAlbumIDs,
                        alreadySatisfiedAlbumIDs: initialDelta.alreadySatisfiedAlbumIDs,
                        snapshot: after,
                        reconciledAfterUncertainResponse: true
                    )
                }

                reconciled = true
                remaining = delta.remainingAlbumIDs
                attempts += 1
                guard attempts <= maxUncertainRetries else {
                    throw LibraryEditingError.uncertainOutcomeUnresolved
                }
            } catch let apiError as LibraryEditingAPIError {
                throw apiError.editingError
            } catch let editError as LibraryEditingError {
                throw editError
            } catch is CancellationError {
                throw LibraryEditingError.cancelled
            } catch {
                throw LibraryEditingError.networkUnavailable
            }
        }

        try ensureValid(context)
        let after = try await refreshAfterWrite(context) {
            try await service.fetchCollectionSnapshot(
                session: try currentSession(for: context),
                collectionID: collectionID
            )
        }
        if let after, !LibraryEditingReconciler.reconcileCollectionAdd(
            afterAlbums: after.albums, requestedAlbumIDs: albumIDs
        ).isFullySatisfied {
            throw LibraryEditingError.uncertainOutcomeUnresolved
        }
        return CollectionMembershipResult(
            collectionID: collectionID,
            collectionTitle: after.flatMap { $0.metadata.name.isEmpty ? nil : $0.metadata.name } ?? baseline.metadata.name,
            changedAlbumIDs: initialDelta.remainingAlbumIDs,
            alreadySatisfiedAlbumIDs: initialDelta.alreadySatisfiedAlbumIDs,
            snapshot: after,
            reconciledAfterUncertainResponse: reconciled
        )
    }

    /// Removes album membership from a collection (never deleting the albums themselves),
    /// reconciling uncertain responses against fresh authoritative collection membership.
    public func removeAlbumsFromCollection(
        collectionID: String,
        albumIDs: [String]
    ) async throws -> CollectionMembershipResult {
        guard !albumIDs.isEmpty else {
            throw LibraryEditingError.emptySelection
        }
        let context = try requireContext()

        let baseline = try await mapAPIErrors {
            try await service.fetchCollectionSnapshot(
                session: try currentSession(for: context),
                collectionID: collectionID
            )
        }
        try ensureValid(context)

        let initialDelta = LibraryEditingReconciler.reconcileCollectionRemove(
            afterAlbums: baseline.albums,
            requestedAlbumIDs: albumIDs
        )
        if initialDelta.isFullySatisfied {
            return CollectionMembershipResult(
                collectionID: collectionID,
                collectionTitle: baseline.metadata.name,
                changedAlbumIDs: [],
                alreadySatisfiedAlbumIDs: initialDelta.alreadySatisfiedAlbumIDs,
                snapshot: baseline,
                reconciledAfterUncertainResponse: false
            )
        }

        var remaining = initialDelta.remainingAlbumIDs
        var reconciled = false
        var attempts = 0

        while !remaining.isEmpty {
            try ensureValid(context)
            do {
                try await service.removeAlbumsFromCollection(
                    session: try currentSession(for: context),
                    collectionID: collectionID,
                    albumIDs: remaining
                )
                break
            } catch LibraryEditingAPIError.uncertainOutcome {
                try ensureValid(context)
                let after = try await fetchForReconciliation {
                    try await service.fetchCollectionSnapshot(
                        session: try currentSession(for: context),
                        collectionID: collectionID
                    )
                }
                try ensureValid(context)

                let delta = LibraryEditingReconciler.reconcileCollectionRemove(
                    afterAlbums: after.albums,
                    requestedAlbumIDs: remaining
                )
                if delta.isFullySatisfied {
                    return CollectionMembershipResult(
                        collectionID: collectionID,
                        collectionTitle: after.metadata.name.isEmpty ? baseline.metadata.name : after.metadata.name,
                        changedAlbumIDs: initialDelta.remainingAlbumIDs,
                        alreadySatisfiedAlbumIDs: initialDelta.alreadySatisfiedAlbumIDs,
                        snapshot: after,
                        reconciledAfterUncertainResponse: true
                    )
                }

                reconciled = true
                remaining = delta.remainingAlbumIDs
                attempts += 1
                guard attempts <= maxUncertainRetries else {
                    throw LibraryEditingError.uncertainOutcomeUnresolved
                }
            } catch let apiError as LibraryEditingAPIError {
                throw apiError.editingError
            } catch let editError as LibraryEditingError {
                throw editError
            } catch is CancellationError {
                throw LibraryEditingError.cancelled
            } catch {
                throw LibraryEditingError.networkUnavailable
            }
        }

        try ensureValid(context)
        let after = try await refreshAfterWrite(context) {
            try await service.fetchCollectionSnapshot(
                session: try currentSession(for: context),
                collectionID: collectionID
            )
        }
        return CollectionMembershipResult(
            collectionID: collectionID,
            collectionTitle: after.flatMap { $0.metadata.name.isEmpty ? nil : $0.metadata.name } ?? baseline.metadata.name,
            changedAlbumIDs: initialDelta.remainingAlbumIDs,
            alreadySatisfiedAlbumIDs: initialDelta.alreadySatisfiedAlbumIDs,
            snapshot: after,
            reconciledAfterUncertainResponse: reconciled
        )
    }

    // MARK: - Custom Covers & Safe Container Deletion

    public func uploadCover(
        itemID: String,
        kind: LibraryEditingItemKind,
        image: LibraryCoverImagePayload
    ) async throws -> CoverUpdateResult {
        let context = try requireContext()
        let beforeSummary = try? await service.fetchItemTypeSummary(
            session: try currentSession(for: context),
            itemID: itemID
        )
        try ensureValid(context)
        let beforeTag = beforeSummary?.primaryImageTag

        var reconciled = false
        var attempts = 0

        while true {
            try ensureValid(context)
            do {
                try await service.uploadPrimaryCover(
                    session: try currentSession(for: context),
                    itemID: itemID,
                    image: image
                )
                break
            } catch LibraryEditingAPIError.uncertainOutcome {
                try ensureValid(context)
                let afterSummary = try await fetchForReconciliation {
                    try await service.fetchItemTypeSummary(
                        session: try currentSession(for: context),
                        itemID: itemID
                    )
                }
                try ensureValid(context)
                if LibraryEditingReconciler.isCoverUploadApplied(
                    beforeTag: beforeTag,
                    afterTag: afterSummary?.primaryImageTag
                ) {
                    return CoverUpdateResult(
                        itemID: itemID,
                        kind: kind,
                        primaryImageTag: afterSummary?.primaryImageTag,
                        reconciledAfterUncertainResponse: true
                    )
                }
                reconciled = true
                attempts += 1
                guard attempts <= maxUncertainRetries else {
                    throw LibraryEditingError.uncertainOutcomeUnresolved
                }
            } catch let apiError as LibraryEditingAPIError {
                throw apiError.editingError
            } catch let editError as LibraryEditingError {
                throw editError
            } catch is CancellationError {
                throw LibraryEditingError.cancelled
            } catch {
                throw LibraryEditingError.networkUnavailable
            }
        }

        try ensureValid(context)
        let afterSummary = try? await service.fetchItemTypeSummary(
            session: try currentSession(for: context),
            itemID: itemID
        )
        try ensureValid(context)
        return CoverUpdateResult(
            itemID: itemID,
            kind: kind,
            primaryImageTag: afterSummary?.primaryImageTag,
            reconciledAfterUncertainResponse: reconciled
        )
    }

    public func removeCover(
        itemID: String,
        kind: LibraryEditingItemKind
    ) async throws -> CoverUpdateResult {
        let context = try requireContext()
        var reconciled = false
        var attempts = 0

        while true {
            try ensureValid(context)
            do {
                try await service.deletePrimaryCover(
                    session: try currentSession(for: context),
                    itemID: itemID
                )
                break
            } catch LibraryEditingAPIError.uncertainOutcome {
                try ensureValid(context)
                let afterSummary = try await fetchForReconciliation {
                    try await service.fetchItemTypeSummary(
                        session: try currentSession(for: context),
                        itemID: itemID
                    )
                }
                try ensureValid(context)
                if LibraryEditingReconciler.isCoverDeletionApplied(afterTag: afterSummary?.primaryImageTag) {
                    return CoverUpdateResult(
                        itemID: itemID,
                        kind: kind,
                        primaryImageTag: nil,
                        reconciledAfterUncertainResponse: true
                    )
                }
                reconciled = true
                attempts += 1
                guard attempts <= maxUncertainRetries else {
                    throw LibraryEditingError.uncertainOutcomeUnresolved
                }
            } catch let apiError as LibraryEditingAPIError {
                throw apiError.editingError
            } catch let editError as LibraryEditingError {
                throw editError
            } catch is CancellationError {
                throw LibraryEditingError.cancelled
            } catch {
                throw LibraryEditingError.networkUnavailable
            }
        }

        try ensureValid(context)
        let afterSummary = try? await service.fetchItemTypeSummary(
            session: try currentSession(for: context),
            itemID: itemID
        )
        try ensureValid(context)
        return CoverUpdateResult(
            itemID: itemID,
            kind: kind,
            primaryImageTag: afterSummary?.primaryImageTag,
            reconciledAfterUncertainResponse: reconciled
        )
    }

    /// Deletes a playlist or album collection container (never deleting member songs or albums).
    public func deleteContainerItem(
        itemID: String,
        kind: LibraryEditingItemKind
    ) async throws -> ItemDeletionResult {
        let context = try requireContext()
        var reconciled = false
        var attempts = 0

        while true {
            try ensureValid(context)
            do {
                try await service.deleteContainerItem(
                    session: try currentSession(for: context),
                    itemID: itemID,
                    expectedKind: kind
                )
                break
            } catch LibraryEditingAPIError.uncertainOutcome {
                try ensureValid(context)
                let afterSummary = try await fetchForReconciliation {
                    try await service.fetchItemTypeSummary(
                        session: try currentSession(for: context),
                        itemID: itemID
                    )
                }
                try ensureValid(context)
                if afterSummary == nil {
                    reconciled = true
                    break
                }
                reconciled = true
                attempts += 1
                guard attempts <= maxUncertainRetries else {
                    throw LibraryEditingError.uncertainOutcomeUnresolved
                }
            } catch let apiError as LibraryEditingAPIError {
                throw apiError.editingError
            } catch let editError as LibraryEditingError {
                throw editError
            } catch is CancellationError {
                throw LibraryEditingError.cancelled
            } catch {
                throw LibraryEditingError.networkUnavailable
            }
        }

        try ensureValid(context)
        if kind == .playlist,
           let lastUsed = lastUsedStore.load(for: context.scope),
           LibraryEditingIDResolver.idsMatch(lastUsed.playlistID, itemID) {
            lastUsedStore.clear(for: context.scope)
        }
        return ItemDeletionResult(itemID: itemID, kind: kind, reconciledAfterUncertainResponse: reconciled)
    }

    // MARK: - Private Context & Error Helpers

    private func reconcileLocalOccurrence(
        before: ServerPlaylistSnapshot,
        after: ServerPlaylistSnapshot,
        expectedTracks: [String]
    ) throws -> Bool {
        if after.entries.map(\.trackID).elementsEqual(expectedTracks, by: LibraryEditingIDResolver.idsMatch) {
            return true
        }
        guard after.entries.map(\.id) == before.entries.map(\.id) else {
            throw LibraryEditingError.uncertainOutcomeUnresolved
        }
        return false
    }

    private struct ExecutionContext: Sendable {
        let epoch: UInt64
        let scope: LibraryScope
        let session: JellyfinSession
    }

    private func requireContext() throws -> ExecutionContext {
        guard let session = activeSession, let scope = activeScope else {
            throw LibraryEditingError.notConnected
        }
        return ExecutionContext(epoch: epoch, scope: scope, session: session)
    }

    private func ensureValid(_ context: ExecutionContext) throws {
        if Task.isCancelled { throw LibraryEditingError.cancelled }
        try ensureSameAccount(context)
    }

    private func ensureSameAccount(_ context: ExecutionContext) throws {
        guard activeScope == context.scope, epoch == context.epoch, activeSession != nil else {
            throw LibraryEditingError.staleSession
        }
    }

    /// Returns the latest `JellyfinSession` for the same epoch/scope so alternate-address switches
    /// take effect immediately on retries without invalidating the operation.
    private func currentSession(for context: ExecutionContext) throws -> JellyfinSession {
        try ensureValid(context)
        guard let session = activeSession else {
            throw LibraryEditingError.staleSession
        }
        return session
    }

    /// Only for acknowledged writes. Baselines and uncertain outcomes require a successful read.
    private func refreshAfterWrite<T>(_ context: ExecutionContext, _ read: () async throws -> T) async throws -> T? {
        let snapshot = try? await read()
        try ensureValid(context)
        return snapshot
    }

    private func mapAPIErrors<T>(_ work: () async throws -> T) async throws -> T {
        do {
            return try await work()
        } catch let apiError as LibraryEditingAPIError {
            throw apiError.editingError
        } catch let editError as LibraryEditingError {
            throw editError
        } catch is CancellationError {
            throw LibraryEditingError.cancelled
        } catch {
            throw LibraryEditingError.networkUnavailable
        }
    }

    private func fetchForReconciliation<T>(_ work: () async throws -> T) async throws -> T {
        do {
            return try await work()
        } catch LibraryEditingAPIError.uncertainOutcome {
            throw LibraryEditingError.uncertainOutcomeUnresolved
        } catch let apiError as LibraryEditingAPIError {
            throw apiError.editingError
        } catch let editError as LibraryEditingError {
            throw editError
        } catch is CancellationError {
            throw LibraryEditingError.cancelled
        } catch {
            throw LibraryEditingError.uncertainOutcomeUnresolved
        }
    }
}
