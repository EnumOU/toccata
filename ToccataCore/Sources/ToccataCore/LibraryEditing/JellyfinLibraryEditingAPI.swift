import Foundation

/// Internal transport classification separating uncertain delivery outcomes (where the server
/// may have already applied a write before a timeout or drop) from definitive rejections.
public enum LibraryEditingAPIError: Error, Equatable, Sendable {
    case partialCreation(id: String, acknowledged: Int, total: Int)
    case uncertainOutcome
    case definitive(LibraryEditingError)

    public var editingError: LibraryEditingError {
        switch self {
        case let .partialCreation(_, acknowledged, total):
            return .partialEdit(acknowledged: acknowledged, total: total)
        case .uncertainOutcome:
            return .uncertainOutcomeUnresolved
        case let .definitive(error):
            return error
        }
    }
}

/// Authoritative server item summary used for cover checks and safe container-type verification.
public struct ServerItemTypeSummary: Equatable, Sendable {
    public let id: String
    public let name: String
    public let itemType: String?
    public let overview: String?
    public let primaryImageTag: String?

    public init(
        id: String,
        name: String,
        itemType: String?,
        overview: String?,
        primaryImageTag: String?
    ) {
        self.id = id
        self.name = name
        self.itemType = itemType
        self.overview = overview
        self.primaryImageTag = primaryImageTag
    }
}

/// Injectable Jellyfin API contract for playlist and album collection management.
public protocol JellyfinLibraryEditingService: Sendable {
    func fetchPlaylistsSummary(session: JellyfinSession) async throws -> [ServerPlaylistMetadata]
    func fetchPlaylistSnapshot(session: JellyfinSession, playlistID: String) async throws -> ServerPlaylistSnapshot
    func createPlaylist(
        session: JellyfinSession,
        name: String,
        trackIDs: [String],
        isPublic: Bool,
        overview: String?
    ) async throws -> String
    func updatePlaylistMetadata(
        session: JellyfinSession,
        playlistID: String,
        name: String?,
        isPublic: Bool?,
        overview: String?
    ) async throws
    func addItemsToPlaylist(
        session: JellyfinSession,
        playlistID: String,
        trackIDs: [String]
    ) async throws
    func removeEntriesFromPlaylist(
        session: JellyfinSession,
        playlistID: String,
        entryIDs: [String]
    ) async throws
    func movePlaylistEntry(
        session: JellyfinSession,
        playlistID: String,
        entryID: String,
        newIndex: Int
    ) async throws

    func fetchCollectionsSummary(session: JellyfinSession) async throws -> [ServerCollectionMetadata]
    func fetchCollectionSnapshot(session: JellyfinSession, collectionID: String) async throws -> ServerCollectionSnapshot
    func createCollection(
        session: JellyfinSession,
        name: String,
        albumIDs: [String],
        overview: String?
    ) async throws -> String
    func updateCollectionMetadata(
        session: JellyfinSession,
        collectionID: String,
        name: String?,
        overview: String?
    ) async throws
    func addAlbumsToCollection(
        session: JellyfinSession,
        collectionID: String,
        albumIDs: [String]
    ) async throws
    func removeAlbumsFromCollection(
        session: JellyfinSession,
        collectionID: String,
        albumIDs: [String]
    ) async throws

    func fetchItemTypeSummary(session: JellyfinSession, itemID: String) async throws -> ServerItemTypeSummary?
    func uploadPrimaryCover(
        session: JellyfinSession,
        itemID: String,
        image: LibraryCoverImagePayload
    ) async throws
    func deletePrimaryCover(session: JellyfinSession, itemID: String) async throws
    func deleteContainerItem(
        session: JellyfinSession,
        itemID: String,
        expectedKind: LibraryEditingItemKind
    ) async throws
}

/// Playlist, album collection, and custom cover endpoints extending `JellyfinClient`
/// exclusively through `JellyfinClient.transport` and `JellyfinClient.authHeaders(for:)`.
///
/// Security & safety guarantees:
/// - Sends credentials exclusively via `Authorization: MediaBrowser ...` headers, never query strings.
/// - Preserves non-root server base paths via `JellyfinServerAddress.endpointURL`.
/// - Rejects cross-origin redirects on credential-bearing requests.
/// - Never calls `DELETE /Items/{id}` for membership removal, and verifies `Type == "Playlist"` or
///   `"BoxSet"` before deleting an entire playlist or collection so media files are never deleted.
/// - Never includes server URLs, hosts, ports, or tokens in thrown errors.
extension JellyfinClient: JellyfinLibraryEditingService {

    private static let pageLimit = 200
    private static let defaultTimeout: TimeInterval = 15

    // MARK: - Playlists

    public func fetchPlaylistsSummary(session: JellyfinSession) async throws -> [ServerPlaylistMetadata] {
        let items = try await fetchAllUserItems(
            session: session,
            includeItemType: "Playlist",
            fields: "Overview,SortName,ChildCount",
            parentID: nil
        )
        return items.map { item in
            ServerPlaylistMetadata(
                id: item.Id,
                name: item.Name,
                overview: item.Overview,
                isPublic: item.OpenAccess,
                primaryImageTag: item.ImageTags?.Primary,
                itemCount: item.ChildCount ?? item.RecursiveItemCount,
                canEdit: item.CanDelete
            )
        }
    }

    public func fetchPlaylistSnapshot(
        session: JellyfinSession,
        playlistID: String
    ) async throws -> ServerPlaylistSnapshot {
        let validPlaylistID = try validatedID(playlistID)

        let itemDTO = try await fetchSingleUserItem(session: session, itemID: validPlaylistID)
        let playlistDTO = try await fetchPlaylistDetailsIfSupported(session: session, playlistID: validPlaylistID)
        let entries: [ServerPlaylistEntry]
        do {
            entries = try await fetchAllPlaylistEntries(session: session, playlistID: validPlaylistID)
        } catch LibraryEditingAPIError.definitive(.endpointNotFound) where itemDTO == nil && playlistDTO == nil {
            throw LibraryEditingAPIError.definitive(.playlistUnavailable)
        }

        let metadata = ServerPlaylistMetadata(
            id: itemDTO?.Id ?? validPlaylistID,
            name: itemDTO?.Name ?? "",
            overview: itemDTO?.Overview,
            isPublic: playlistDTO?.OpenAccess ?? itemDTO?.OpenAccess,
            primaryImageTag: itemDTO?.ImageTags?.Primary,
            itemCount: entries.count,
            canEdit: playlistDTO?.canEdit(forUserID: session.userID) ?? itemDTO?.CanDelete
        )
        return ServerPlaylistSnapshot(metadata: metadata, entries: entries)
    }

    public func createPlaylist(
        session: JellyfinSession,
        name: String,
        trackIDs: [String],
        isPublic: Bool,
        overview: String?
    ) async throws -> String {
        let trimmedName = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedName.isEmpty else {
            throw LibraryEditingAPIError.definitive(.invalidName)
        }
        let validatedTracks = try trackIDs.map(validatedID)

        let bodyPayload = CreatePlaylistRequestDTO(
            Name: trimmedName,
            Ids: validatedTracks.isEmpty ? nil : validatedTracks,
            UserId: session.userID,
            MediaType: "Audio",
            IsPublic: isPublic
        )
        let encodedBody: Data
        do {
            encodedBody = try JSONEncoder().encode(bodyPayload)
        } catch {
            throw LibraryEditingAPIError.definitive(.invalidResponse)
        }

        let url = try endpointURL(session: session, path: "/Playlists")
        var request = makeAuthenticatedRequest(url: url, method: "POST", session: session)
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = encodedBody

        let createdID: String
        do {
            createdID = try decodeCreatedItemID(from: await performEditingRequest(request))
        } catch LibraryEditingAPIError.definitive(.httpStatus(let code)) where code == 400 || code == 415 {
            // Legacy query creation cannot express public visibility.
            guard !isPublic else { throw LibraryEditingAPIError.definitive(.httpStatus(code)) }
            createdID = try await createWithQuery(
                session: session, path: "/Playlists", ids: validatedTracks,
                query: [
                    URLQueryItem(name: "Name", value: trimmedName),
                    URLQueryItem(name: "UserId", value: session.userID),
                    URLQueryItem(name: "MediaType", value: "Audio")
                ],
                memberQuery: [URLQueryItem(name: "UserId", value: session.userID)]
            )
        }

        if let overview = overview?.trimmingCharacters(in: .whitespacesAndNewlines), !overview.isEmpty {
            try? await updateItemMetadataViaReadModifyWrite(
                session: session,
                itemID: createdID,
                name: trimmedName,
                overview: overview
            )
        }

        return createdID
    }

    public func updatePlaylistMetadata(
        session: JellyfinSession,
        playlistID: String,
        name: String?,
        isPublic: Bool?,
        overview: String?
    ) async throws {
        let validPlaylistID = try validatedID(playlistID)
        let trimmedName = name?.trimmingCharacters(in: .whitespacesAndNewlines)
        if let trimmedName, trimmedName.isEmpty {
            throw LibraryEditingAPIError.definitive(.invalidName)
        }

        var updatedNameViaPlaylistEndpoint = false
        if trimmedName != nil || isPublic != nil {
            // Use UpdatePlaylistDto without `Ids` so track order and duplicates are never clobbered.
            let payload = UpdatePlaylistRequestDTO(Name: trimmedName, IsPublic: isPublic)
            let encoded: Data
            do {
                encoded = try JSONEncoder().encode(payload)
            } catch {
                throw LibraryEditingAPIError.definitive(.invalidResponse)
            }
            let url = try endpointURL(session: session, path: "/Playlists/\(validPlaylistID)")
            var request = makeAuthenticatedRequest(url: url, method: "POST", session: session)
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            request.httpBody = encoded

            do {
                _ = try await performEditingRequest(request)
                updatedNameViaPlaylistEndpoint = (trimmedName != nil)
            } catch LibraryEditingAPIError.definitive(.endpointNotFound),
                    LibraryEditingAPIError.definitive(.httpStatus(405)) {
                // Older Jellyfin servers without POST /Playlists/{id}: fall back to /Items/{id} if name/overview requested.
                if isPublic != nil || (trimmedName == nil && overview == nil) {
                    throw LibraryEditingAPIError.definitive(.endpointNotFound)
                }
            }
        }

        let needsItemWrite = (overview != nil) || (trimmedName != nil && !updatedNameViaPlaylistEndpoint)
        if needsItemWrite {
            try await updateItemMetadataViaReadModifyWrite(
                session: session,
                itemID: validPlaylistID,
                name: trimmedName,
                overview: overview
            )
        }
    }

    public func addItemsToPlaylist(
        session: JellyfinSession,
        playlistID: String,
        trackIDs: [String]
    ) async throws {
        let validPlaylistID = try validatedID(playlistID)
        let validTracks = try trackIDs.map(validatedID)
        guard !validTracks.isEmpty else {
            throw LibraryEditingAPIError.definitive(.emptySelection)
        }

        try await editMembers(
            session: session, path: "/Playlists/\(validPlaylistID)/Items", method: "POST", ids: validTracks,
            query: [URLQueryItem(name: "UserId", value: session.userID)]
        )
    }

    public func removeEntriesFromPlaylist(
        session: JellyfinSession,
        playlistID: String,
        entryIDs: [String]
    ) async throws {
        let validPlaylistID = try validatedID(playlistID)
        if entryIDs.contains(where: PlaylistOccurrenceOrder.isLocal) {
            guard entryIDs.count == 1, let id = entryIDs.first else {
                throw LibraryEditingAPIError.definitive(.invalidItemID)
            }
            return try await updateAmbiguousOccurrence(session, playlistID: validPlaylistID, entryID: id, moveTo: nil)
        }
        let validEntries = try entryIDs.map(validatedID)
        guard !validEntries.isEmpty else {
            throw LibraryEditingAPIError.definitive(.emptySelection)
        }

        // Membership removal MUST use DELETE /Playlists/{playlistId}/Items?EntryIds=...
        // and NEVER DELETE /Items/{trackId}.
        try await editMembers(
            session: session, path: "/Playlists/\(validPlaylistID)/Items", method: "DELETE", ids: validEntries, idKey: "EntryIds"
        )
    }

    public func movePlaylistEntry(
        session: JellyfinSession,
        playlistID: String,
        entryID: String,
        newIndex: Int
    ) async throws {
        let validPlaylistID = try validatedID(playlistID)
        if PlaylistOccurrenceOrder.isLocal(entryID) {
            return try await updateAmbiguousOccurrence(
                session, playlistID: validPlaylistID, entryID: entryID, moveTo: newIndex
            )
        }
        let validEntryID = try validatedID(entryID)
        let clampedIndex = max(0, newIndex)

        let url = try endpointURL(
            session: session,
            path: "/Playlists/\(validPlaylistID)/Items/\(validEntryID)/Move/\(clampedIndex)"
        )
        let request = makeAuthenticatedRequest(url: url, method: "POST", session: session)
        _ = try await performEditingRequest(request)
    }

    /// On servers that reuse an occurrence ID, moving or deleting by that ID could
    /// affect a different copy. Verify the complete inventory immediately before
    /// submitting only the new order. Never replay a write with an unknown outcome.
    private func updateAmbiguousOccurrence(
        _ session: JellyfinSession, playlistID: String, entryID: String, moveTo index: Int?
    ) async throws {
        let rows = try await fetchAllPlaylistEntries(session: session, playlistID: playlistID)
        let before = try await fetchPlaylistDetailsIfSupported(session: session, playlistID: playlistID)
        let order = try PlaylistOccurrenceOrder.changing(entryID, to: index, in: rows, inventory: before?.ItemIds)
        if order == before?.ItemIds { return }
        let url = try endpointURL(session: session, path: "/Playlists/\(playlistID)")
        var request = makeAuthenticatedRequest(url: url, method: "POST", session: session)
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = try JSONEncoder().encode(["Ids": order])
        let interrupted: Bool
        do {
            _ = try await performEditingRequest(request)
            interrupted = false
        } catch LibraryEditingAPIError.uncertainOutcome {
            interrupted = true
        }
        guard let after = try? await fetchPlaylistDetailsIfSupported(session: session, playlistID: playlistID),
              let ids = after.ItemIds else {
            throw LibraryEditingAPIError.definitive(.uncertainOutcomeUnresolved)
        }
        let applied = ids.elementsEqual(order, by: LibraryEditingIDResolver.idsMatch)
        if interrupted, applied || ids.elementsEqual(before?.ItemIds ?? [], by: LibraryEditingIDResolver.idsMatch) {
            // The coordinator reports verified application or retries from the unchanged baseline.
            throw LibraryEditingAPIError.uncertainOutcome
        }
        guard applied else {
            throw LibraryEditingAPIError.definitive(.uncertainOutcomeUnresolved)
        }
    }

    // MARK: - Album Collections (BoxSets)

    public func fetchCollectionsSummary(session: JellyfinSession) async throws -> [ServerCollectionMetadata] {
        let items = try await fetchAllUserItems(
            session: session,
            includeItemType: "BoxSet",
            fields: "Overview,SortName,ChildCount",
            parentID: nil
        )
        return items.map { item in
            ServerCollectionMetadata(
                id: item.Id,
                name: item.Name,
                overview: item.Overview,
                primaryImageTag: item.ImageTags?.Primary,
                itemCount: item.ChildCount ?? item.RecursiveItemCount
            )
        }
    }

    public func fetchCollectionSnapshot(
        session: JellyfinSession,
        collectionID: String
    ) async throws -> ServerCollectionSnapshot {
        let validCollectionID = try validatedID(collectionID)
        let itemDTO = try await fetchSingleUserItem(session: session, itemID: validCollectionID)
        let memberDTOs = try await fetchAllUserItems(
            session: session,
            includeItemType: "MusicAlbum",
            fields: "SortName,PrimaryImageAspectRatio",
            parentID: validCollectionID
        )

        let albums = memberDTOs.map { item in
            let artistName = item.AlbumArtist
                ?? item.AlbumArtists?.first?.Name
                ?? item.Artists?.first
                ?? item.ArtistItems?.first?.Name
            return ServerCollectionAlbumEntry(
                albumID: item.Id,
                title: item.Name,
                artistName: artistName,
                productionYear: item.ProductionYear,
                primaryImageTag: item.ImageTags?.Primary
            )
        }

        let metadata = ServerCollectionMetadata(
            id: itemDTO?.Id ?? validCollectionID,
            name: itemDTO?.Name ?? "",
            overview: itemDTO?.Overview,
            primaryImageTag: itemDTO?.ImageTags?.Primary,
            itemCount: albums.count
        )
        return ServerCollectionSnapshot(metadata: metadata, albums: albums)
    }

    public func createCollection(
        session: JellyfinSession,
        name: String,
        albumIDs: [String],
        overview: String?
    ) async throws -> String {
        let trimmedName = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedName.isEmpty else {
            throw LibraryEditingAPIError.definitive(.invalidName)
        }
        let validAlbums = try albumIDs.map(validatedID)

        let createdID = try await createWithQuery(
            session: session, path: "/Collections", ids: validAlbums,
            query: [
                URLQueryItem(name: "Name", value: trimmedName),
                URLQueryItem(name: "IsLocked", value: "false")
            ]
        )

        if let overview = overview?.trimmingCharacters(in: .whitespacesAndNewlines), !overview.isEmpty {
            try? await updateItemMetadataViaReadModifyWrite(
                session: session,
                itemID: createdID,
                name: trimmedName,
                overview: overview
            )
        }

        return createdID
    }

    public func updateCollectionMetadata(
        session: JellyfinSession,
        collectionID: String,
        name: String?,
        overview: String?
    ) async throws {
        let validCollectionID = try validatedID(collectionID)
        let trimmedName = name?.trimmingCharacters(in: .whitespacesAndNewlines)
        if let trimmedName, trimmedName.isEmpty {
            throw LibraryEditingAPIError.definitive(.invalidName)
        }
        try await updateItemMetadataViaReadModifyWrite(
            session: session,
            itemID: validCollectionID,
            name: trimmedName,
            overview: overview
        )
    }

    public func addAlbumsToCollection(
        session: JellyfinSession,
        collectionID: String,
        albumIDs: [String]
    ) async throws {
        let validCollectionID = try validatedID(collectionID)
        let validAlbums = try albumIDs.map(validatedID)
        guard !validAlbums.isEmpty else {
            throw LibraryEditingAPIError.definitive(.emptySelection)
        }

        try await editMembers(
            session: session, path: "/Collections/\(validCollectionID)/Items", method: "POST", ids: validAlbums
        )
    }

    public func removeAlbumsFromCollection(
        session: JellyfinSession,
        collectionID: String,
        albumIDs: [String]
    ) async throws {
        let validCollectionID = try validatedID(collectionID)
        let validAlbums = try albumIDs.map(validatedID)
        guard !validAlbums.isEmpty else {
            throw LibraryEditingAPIError.definitive(.emptySelection)
        }

        // Membership removal MUST use DELETE /Collections/{collectionId}/Items?Ids=...
        // and NEVER DELETE /Items/{albumId}.
        try await editMembers(
            session: session, path: "/Collections/\(validCollectionID)/Items", method: "DELETE", ids: validAlbums
        )
    }

    // MARK: - Covers & Safe Container Deletion

    public func fetchItemTypeSummary(
        session: JellyfinSession,
        itemID: String
    ) async throws -> ServerItemTypeSummary? {
        let validID = try validatedID(itemID)
        guard let dto = try await fetchSingleUserItem(session: session, itemID: validID) else {
            return nil
        }
        return ServerItemTypeSummary(
            id: dto.Id,
            name: dto.Name,
            itemType: dto.Type,
            overview: dto.Overview,
            primaryImageTag: dto.ImageTags?.Primary
        )
    }

    public func uploadPrimaryCover(
        session: JellyfinSession,
        itemID: String,
        image: LibraryCoverImagePayload
    ) async throws {
        let validID = try validatedID(itemID)
        let url = try endpointURL(session: session, path: "/Items/\(validID)/Images/Primary")
        var request = makeAuthenticatedRequest(url: url, method: "POST", session: session)
        // Jellyfin's ImageController.SetItemImage decodes a Base64-encoded body stream
        // while validating Content-Type against the actual image MIME type.
        request.setValue(image.mimeType, forHTTPHeaderField: "Content-Type")
        request.httpBody = image.data.base64EncodedData()
        _ = try await performEditingRequest(request)
    }

    public func deletePrimaryCover(session: JellyfinSession, itemID: String) async throws {
        let validID = try validatedID(itemID)
        let url = try endpointURL(session: session, path: "/Items/\(validID)/Images/Primary")
        let request = makeAuthenticatedRequest(url: url, method: "DELETE", session: session)
        _ = try await performEditingRequest(request)
    }

    /// Deletes an entire playlist or album collection container ONLY after verifying the server item's
    /// `Type` matches `expectedKind` (`"Playlist"` or `"BoxSet"`). Refuses to delete media items.
    public func deleteContainerItem(
        session: JellyfinSession,
        itemID: String,
        expectedKind: LibraryEditingItemKind
    ) async throws {
        let validID = try validatedID(itemID)
        guard let summary = try await fetchItemTypeSummary(session: session, itemID: validID) else {
            // Already absent on server.
            return
        }
        guard let actualType = summary.itemType?.trimmingCharacters(in: .whitespacesAndNewlines),
              actualType.caseInsensitiveCompare(expectedKind.jellyfinItemType) == .orderedSame
        else {
            throw LibraryEditingAPIError.definitive(.unsafeMediaDeletionBlocked)
        }

        let url = try endpointURL(session: session, path: "/Items/\(validID)")
        let request = makeAuthenticatedRequest(url: url, method: "DELETE", session: session)
        _ = try await performEditingRequest(request)
    }

    // MARK: - Private Read & Metadata Helpers

    private func fetchSingleUserItem(
        session: JellyfinSession,
        itemID: String
    ) async throws -> EditingItemDTO? {
        let url = try endpointURL(session: session, path: "/Users/\(session.userID)/Items/\(itemID)")
        let request = makeAuthenticatedRequest(url: url, method: "GET", session: session)
        do {
            let data = try await performEditingRequest(request)
            return try JSONDecoder().decode(EditingItemDTO.self, from: data)
        } catch LibraryEditingAPIError.definitive(.endpointNotFound) {
            return nil
        } catch let error as LibraryEditingAPIError {
            throw error
        } catch {
            throw LibraryEditingAPIError.definitive(.invalidResponse)
        }
    }

    private func fetchPlaylistDetailsIfSupported(
        session: JellyfinSession,
        playlistID: String
    ) async throws -> PlaylistDetailsDTO? {
        let url = try endpointURL(session: session, path: "/Playlists/\(playlistID)")
        let request = makeAuthenticatedRequest(url: url, method: "GET", session: session)
        do {
            let data = try await performEditingRequest(request)
            return try? JSONDecoder().decode(PlaylistDetailsDTO.self, from: data)
        } catch LibraryEditingAPIError.definitive(.endpointNotFound),
                LibraryEditingAPIError.definitive(.httpStatus(405)) {
            return nil
        }
    }

    private func fetchAllPlaylistEntries(
        session: JellyfinSession,
        playlistID: String
    ) async throws -> [ServerPlaylistEntry] {
        let entryPageSize = 500
        var entries: [ServerPlaylistEntry] = []
        var startIndex = 0
        var expectedTotal: Int?

        while true {
            try Task.checkCancellation()
            let url = try endpointURL(
                session: session,
                path: "/Playlists/\(playlistID)/Items",
                queryItems: [
                    URLQueryItem(name: "UserId", value: session.userID),
                    URLQueryItem(name: "StartIndex", value: String(startIndex)),
                    URLQueryItem(name: "Limit", value: String(entryPageSize)),
                    URLQueryItem(name: "EnableImages", value: "false"),
                    URLQueryItem(name: "EnableUserData", value: "false")
                ]
            )
            let request = makeAuthenticatedRequest(url: url, method: "GET", session: session)
            let data = try await performEditingRequest(request)

            let envelope: EditingItemsEnvelope
            do {
                envelope = try JSONDecoder().decode(EditingItemsEnvelope.self, from: data)
            } catch {
                throw LibraryEditingAPIError.definitive(.invalidResponse)
            }

            if let offset = envelope.StartIndex, offset != startIndex {
                throw LibraryEditingAPIError.definitive(.invalidResponse)
            }
            if let total = envelope.TotalRecordCount {
                guard total >= entries.count + envelope.Items.count, expectedTotal == nil || expectedTotal == total else {
                    throw LibraryEditingAPIError.definitive(.invalidResponse)
                }
                expectedTotal = total
            }

            for (offset, item) in envelope.Items.enumerated() {
                let entryID = item.PlaylistItemId?.trimmingCharacters(in: .whitespacesAndNewlines)
                let resolvedEntryID = (entryID?.isEmpty == false ? entryID! : item.Id)
                let durationSeconds = item.RunTimeTicks.flatMap { $0 > 0 ? Double($0) / 10_000_000.0 : nil }
                let artist = item.Artists?.first
                    ?? item.ArtistItems?.first?.Name
                    ?? item.AlbumArtist
                entries.append(
                    ServerPlaylistEntry(
                        playlistItemID: resolvedEntryID,
                        trackID: item.Id,
                        position: startIndex + offset,
                        title: item.Name,
                        artist: artist,
                        albumTitle: item.Album,
                        albumID: item.AlbumId,
                        durationSeconds: durationSeconds
                    )
                )
            }

            if let total = expectedTotal, entries.count >= total {
                break
            }
            if envelope.Items.isEmpty && expectedTotal != nil {
                throw LibraryEditingAPIError.definitive(.invalidResponse)
            }
            if expectedTotal == nil && envelope.Items.count < entryPageSize {
                break
            }
            startIndex += envelope.Items.count
        }

        return PlaylistOccurrenceOrder.identify(entries)
    }

    private func fetchAllUserItems(
        session: JellyfinSession,
        includeItemType: String,
        fields: String,
        parentID: String?
    ) async throws -> [EditingItemDTO] {
        var collected: [EditingItemDTO] = []
        var seen: Set<String> = []
        var startIndex = 0
        var expectedTotal: Int?

        while true {
            try Task.checkCancellation()
            var queryItems: [URLQueryItem] = [
                URLQueryItem(name: "IncludeItemTypes", value: includeItemType),
                URLQueryItem(name: "Recursive", value: parentID == nil ? "true" : "false"),
                URLQueryItem(name: "Fields", value: fields),
                URLQueryItem(name: "SortBy", value: "SortName,Id"),
                URLQueryItem(name: "SortOrder", value: "Ascending"),
                URLQueryItem(name: "StartIndex", value: String(startIndex)),
                URLQueryItem(name: "Limit", value: String(Self.pageLimit))
            ]
            if let parentID {
                queryItems.append(URLQueryItem(name: "ParentId", value: parentID))
            }

            let url = try endpointURL(
                session: session,
                path: "/Users/\(session.userID)/Items",
                queryItems: queryItems
            )
            let request = makeAuthenticatedRequest(url: url, method: "GET", session: session)
            let data = try await performEditingRequest(request)

            let envelope: EditingItemsEnvelope
            do {
                envelope = try JSONDecoder().decode(EditingItemsEnvelope.self, from: data)
            } catch {
                throw LibraryEditingAPIError.definitive(.invalidResponse)
            }

            if let total = envelope.TotalRecordCount {
                expectedTotal = total
            }

            for item in envelope.Items where !item.Id.isEmpty && seen.insert(item.Id).inserted {
                collected.append(item)
            }

            if let total = expectedTotal, collected.count >= total {
                break
            }
            if envelope.Items.isEmpty || envelope.Items.count < Self.pageLimit {
                break
            }
            startIndex += envelope.Items.count
        }

        return collected
    }

    /// Performs a field-preserving read-modify-write against `POST /Items/{itemId}` so
    /// unrelated Jellyfin metadata fields (Genres, Tags, ProviderIds, etc.) are never wiped.
    private func updateItemMetadataViaReadModifyWrite(
        session: JellyfinSession,
        itemID: String,
        name: String?,
        overview: String?
    ) async throws {
        let getURL = try endpointURL(session: session, path: "/Users/\(session.userID)/Items/\(itemID)")
        let getRequest = makeAuthenticatedRequest(url: getURL, method: "GET", session: session)
        let rawData = try await performEditingRequest(getRequest)

        guard var jsonObject = (try? JSONSerialization.jsonObject(with: rawData)) as? [String: Any] else {
            throw LibraryEditingAPIError.definitive(.invalidResponse)
        }
        if let name {
            jsonObject["Name"] = name
        }
        if let overview {
            jsonObject["Overview"] = overview
        }
        guard let encoded = try? JSONSerialization.data(withJSONObject: jsonObject) else {
            throw LibraryEditingAPIError.definitive(.invalidResponse)
        }

        let postURL = try endpointURL(session: session, path: "/Items/\(itemID)")
        var postRequest = makeAuthenticatedRequest(url: postURL, method: "POST", session: session)
        postRequest.setValue("application/json", forHTTPHeaderField: "Content-Type")
        postRequest.httpBody = encoded
        _ = try await performEditingRequest(postRequest)
    }

    // MARK: - Private Transport & Validation Helpers

    // Keep room for the HTTP method and protocol on an 8 KiB request line.
    // Measure the encoded URL as well as limiting the number of ordinary Jellyfin IDs.
    private func idBatch(
        session: JellyfinSession, path: String, query: [URLQueryItem], idKey: String,
        ids: ArraySlice<String>
    ) throws -> (url: URL, count: Int) {
        var count = min(ids.count, 100)
        while true {
            var items = query
            if count > 0 {
                items.append(URLQueryItem(name: idKey, value: ids.prefix(count).joined(separator: ",")))
            }
            let url = try endpointURL(session: session, path: path, queryItems: items)
            if url.absoluteString.utf8.count <= 7_168 { return (url, count) }
            guard count > 1 else { throw LibraryEditingAPIError.definitive(.invalidItemID) }
            count /= 2
        }
    }

    private func createWithQuery(
        session: JellyfinSession, path: String, ids: [String], query: [URLQueryItem],
        memberQuery: [URLQueryItem] = []
    ) async throws -> String {
        let first = try idBatch(session: session, path: path, query: query, idKey: "Ids", ids: ids[...])
        let request = makeAuthenticatedRequest(url: first.url, method: "POST", session: session)
        let createdID = try decodeCreatedItemID(from: await performEditingRequest(request))
        // Only the first request creates a container. Append the rest to that same ID.
        do {
            try await editMembers(
                session: session, path: "\(path)/\(createdID)/Items", method: "POST",
                ids: ids, query: memberQuery, startingAt: first.count
            )
        } catch LibraryEditingAPIError.definitive(.partialEdit(let acknowledged, let total)) {
            throw LibraryEditingAPIError.partialCreation(id: createdID, acknowledged: acknowledged, total: total)
        }
        return createdID
    }

    private func editMembers(
        session: JellyfinSession, path: String, method: String, ids: [String],
        idKey: String = "Ids", query: [URLQueryItem] = [], startingAt offset: Int = 0
    ) async throws {
        var sent = offset
        while sent < ids.count {
            do {
                let batch = try idBatch(
                    session: session, path: path, query: query, idKey: idKey, ids: ids[sent...]
                )
                let request = makeAuthenticatedRequest(url: batch.url, method: method, session: session)
                _ = try await performEditingRequest(request)
                sent += batch.count
            } catch where sent > 0 {
                // Earlier requests succeeded. Never retry a create or replay accepted occurrences.
                throw LibraryEditingAPIError.definitive(.partialEdit(acknowledged: sent, total: ids.count))
            }
        }
    }

    private func validatedID(_ raw: String) throws -> String {
        guard let valid = LibraryEditingIDResolver.rawJellyfinID(from: raw) else {
            throw LibraryEditingAPIError.definitive(.invalidItemID)
        }
        return valid
    }

    private func endpointURL(
        session: JellyfinSession,
        path: String,
        queryItems: [URLQueryItem] = []
    ) throws -> URL {
        do {
            return try session.serverAddress.endpointURL(path: path, queryItems: queryItems)
        } catch {
            throw LibraryEditingAPIError.definitive(.invalidItemID)
        }
    }

    private func makeAuthenticatedRequest(
        url: URL,
        method: String,
        session: JellyfinSession
    ) -> URLRequest {
        var request = URLRequest(url: url)
        request.httpMethod = method
        request.timeoutInterval = Self.defaultTimeout
        request.cachePolicy = .reloadIgnoringLocalCacheData
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        for (header, value) in authHeaders(for: session) {
            request.setValue(value, forHTTPHeaderField: header)
        }
        return request
    }

    private func performEditingRequest(_ request: URLRequest) async throws -> Data {
        try Task.checkCancellation()

        let data: Data
        let response: HTTPURLResponse
        do {
            (data, response) = try await transport.data(for: request)
        } catch is CancellationError {
            throw LibraryEditingAPIError.definitive(.cancelled)
        } catch let urlError as URLError {
            switch urlError.code {
            case .cancelled:
                throw LibraryEditingAPIError.definitive(.cancelled)
            case .notConnectedToInternet, .cannotFindHost, .dnsLookupFailed:
                throw LibraryEditingAPIError.definitive(.networkUnavailable)
            default:
                // Timeouts, dropped connections, and mid-flight resets may have committed on the server.
                throw LibraryEditingAPIError.uncertainOutcome
            }
        } catch let transportError as HTTPTransportError {
            switch transportError {
            case .cancelled:
                throw LibraryEditingAPIError.definitive(.cancelled)
            case .crossOriginRedirectBlocked:
                throw LibraryEditingAPIError.definitive(.crossOriginRedirectBlocked)
            case .nonHTTPResponse:
                throw LibraryEditingAPIError.uncertainOutcome
            case let .httpStatus(code, _):
                throw Self.classifyHTTPStatus(code)
            }
        } catch {
            if Task.isCancelled {
                throw LibraryEditingAPIError.definitive(.cancelled)
            }
            throw LibraryEditingAPIError.uncertainOutcome
        }

        // Defense in depth: reject unfollowed 3xx cross-origin redirects from custom transports.
        if (300...399).contains(response.statusCode),
           HTTPRedirectPolicy.isCredentialBearing(request),
           let requestURL = request.url,
           let location = response.value(forHTTPHeaderField: "Location"),
           let targetURL = URL(string: location, relativeTo: requestURL)?.absoluteURL,
           !HTTPRedirectPolicy.isSameOrigin(requestURL, targetURL) {
            throw LibraryEditingAPIError.definitive(.crossOriginRedirectBlocked)
        }

        guard (200...299).contains(response.statusCode) else {
            throw Self.classifyHTTPStatus(response.statusCode)
        }

        return data
    }

    private static func classifyHTTPStatus(_ statusCode: Int) -> LibraryEditingAPIError {
        switch statusCode {
        case 401, 403:
            return .definitive(.unauthorized)
        case 404:
            return .definitive(.endpointNotFound)
        case 408, 500, 502, 503, 504:
            // Proxy timeouts and 5xx responses after a write may still have persisted server-side.
            return .uncertainOutcome
        default:
            return .definitive(.httpStatus(statusCode))
        }
    }

    private func decodeCreatedItemID(from data: Data) throws -> String {
        if let dto = try? JSONDecoder().decode(CreationResultDTO.self, from: data),
           let raw = dto.resolvedID,
           let valid = LibraryEditingIDResolver.rawJellyfinID(from: raw) {
            return valid
        }
        throw LibraryEditingAPIError.definitive(.invalidResponse)
    }
}

// MARK: - Wire DTOs

private struct CreatePlaylistRequestDTO: Encodable {
    let Name: String
    let Ids: [String]?
    let UserId: String
    let MediaType: String
    let IsPublic: Bool
}

private struct UpdatePlaylistRequestDTO: Encodable {
    let Name: String?
    let IsPublic: Bool?
}

private struct CreationResultDTO: Decodable {
    let Id: String?
    let id: String?

    var resolvedID: String? {
        let candidate = Id ?? id
        guard let trimmed = candidate?.trimmingCharacters(in: .whitespacesAndNewlines), !trimmed.isEmpty else {
            return nil
        }
        return trimmed
    }
}

private struct PlaylistDetailsDTO: Decodable {
    struct ShareDTO: Decodable {
        let UserId: String?
        let CanEdit: Bool?
    }

    let OpenAccess: Bool?
    let ItemIds: [String]?
    let Shares: [ShareDTO]?

    func canEdit(forUserID userID: String) -> Bool? {
        if OpenAccess == true {
            return true
        }
        if let share = Shares?.first(where: { share in
            guard let id = share.UserId else { return false }
            return JellyfinIdentity.matches(id, userID)
        }) {
            return share.CanEdit
        }
        return nil
    }
}

private struct EditingItemsEnvelope: Decodable {
    let Items: [EditingItemDTO]
    let TotalRecordCount: Int?
    let StartIndex: Int?
}

private struct EditingItemDTO: Decodable {
    struct NameIDPair: Decodable {
        let Id: String?
        let Name: String?
    }

    struct ImageTagsDTO: Decodable {
        let Primary: String?
    }

    let Id: String
    let Name: String
    let `Type`: String?
    let Overview: String?
    let Album: String?
    let AlbumId: String?
    let AlbumArtist: String?
    let AlbumArtists: [NameIDPair]?
    let Artists: [String]?
    let ArtistItems: [NameIDPair]?
    let ProductionYear: Int?
    let ChildCount: Int?
    let RecursiveItemCount: Int?
    let RunTimeTicks: Int64?
    let PlaylistItemId: String?
    let OpenAccess: Bool?
    let CanDelete: Bool?
    let ImageTags: ImageTagsDTO?
}
