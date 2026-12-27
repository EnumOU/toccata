import Foundation
import Observation
import SwiftUI
import ToccataCore

/// Describes a completed server-side library mutation so the host (`MusicModel`) can refresh
/// its synced catalog and views.
enum LibraryEditingMutation: Equatable, Sendable {
    case playlistCreated(id: String)
    case playlistUpdated(id: String)
    case playlistDeleted(id: String)
    case playlistEntriesChanged(id: String)
    case collectionCreated(id: String)
    case collectionUpdated(id: String)
    case collectionDeleted(id: String)
    case collectionMembersChanged(id: String)
    case coverUpdated(itemID: String, kind: LibraryEditingItemKind)
}

/// User-visible confirmation or error banner emitted after each edit operation.
struct LibraryEditingFeedback: Identifiable, Equatable, Sendable {
    enum Tone: Equatable, Sendable {
        case success
        case info
        case error
    }

    let id: UUID
    let tone: Tone
    let title: String
    let detail: String?
    let reconciled: Bool

    init(
        id: UUID = UUID(),
        tone: Tone,
        title: String,
        detail: String? = nil,
        reconciled: Bool = false
    ) {
        self.id = id
        self.tone = tone
        self.title = title
        self.detail = detail
        self.reconciled = reconciled
    }
}

/// Active modal editing sheet hosted by `.libraryEditingHost()` for app-wide entry points
/// (song menus, Now Playing, album menus, and browse views).
enum LibraryEditingSheet: Identifiable {
    case addSongsToPlaylist(songs: [Song], sourceTitle: String)
    case addAlbumToCollection(album: Album)
    case createPlaylist(initialSongs: [Song])
    case editPlaylist(playlistID: String, fallbackTitle: String)
    case createCollection(initialAlbums: [Album])
    case editCollection(collectionID: String, fallbackTitle: String)
    case addAlbumsToCollection(collectionID: String, collectionTitle: String)

    var id: String {
        switch self {
        case let .addSongsToPlaylist(songs, sourceTitle):
            return "addSongs:\(sourceTitle):\(songs.count):\(songs.first?.id ?? "")"
        case let .addAlbumToCollection(album):
            return "addAlbumToCollection:\(album.id)"
        case let .createPlaylist(initialSongs):
            return "createPlaylist:\(initialSongs.count):\(initialSongs.first?.id ?? "")"
        case let .editPlaylist(playlistID, _):
            return "editPlaylist:\(playlistID)"
        case let .createCollection(initialAlbums):
            return "createCollection:\(initialAlbums.count):\(initialAlbums.first?.id ?? "")"
        case let .editCollection(collectionID, _):
            return "editCollection:\(collectionID)"
        case let .addAlbumsToCollection(collectionID, _):
            return "addAlbumsToCollection:\(collectionID)"
        }
    }
}

/// `@MainActor` observable controller coordinating Jellyfin playlist and album collection edits,
/// authoritative snapshots, last-used playlist recall, confirmation feedback, and reusable UI entry points.
@MainActor @Observable
final class LibraryEditingController {
    // MARK: - Observable State

    private(set) var activeSession: JellyfinSession?
    private(set) var activeScope: LibraryScope?
    private(set) var isBusy = false
    private(set) var busyMessage: String?
    private(set) var lastUsedPlaylist: LastUsedPlaylistRecord?
    private(set) var feedback: LibraryEditingFeedback?

    private(set) var playlistSnapshots: [String: ServerPlaylistSnapshot] = [:]
    private(set) var collectionSnapshots: [String: ServerCollectionSnapshot] = [:]
    private(set) var serverPlaylists: [ServerPlaylistMetadata] = []
    private(set) var serverCollections: [ServerCollectionMetadata] = []
    private(set) var deletedPlaylistIDs: Set<String> = []
    private(set) var deletedCollectionIDs: Set<String> = []
    private(set) var coverRevisions: [String: UUID] = [:]

    /// Sheet presented by `LibraryEditingHostModifier` for song, Now Playing, and album menu actions.
    var activeSheet: LibraryEditingSheet?

    /// Invoked after a successful server write so the parent (`MusicModel`) can refresh the local catalog.
    @ObservationIgnored var onDidMutateLibrary: (@MainActor (LibraryEditingMutation) async -> Void)?

    // MARK: - Derived Properties

    var isConnected: Bool { activeSession != nil }

    // MARK: - Dependencies

    @ObservationIgnored let client: JellyfinClient
    @ObservationIgnored let coordinator: LibraryEditingCoordinator
    @ObservationIgnored private let lastUsedStore: LastUsedPlaylistStore
    @ObservationIgnored private var sessionGeneration = UUID()
    @ObservationIgnored private var feedbackDismissTask: Task<Void, Never>?
    @ObservationIgnored private var sessionSyncTask: Task<Void, Never>?

    // MARK: - Initialization

    convenience init(client: JellyfinClient) {
        self.init(client: client, keyValueStore: UserDefaultsAccountKeyValueStore())
    }

    init(
        client: JellyfinClient,
        keyValueStore: any AccountKeyValueStore = UserDefaultsAccountKeyValueStore()
    ) {
        self.client = client
        let store = LastUsedPlaylistStore(store: keyValueStore)
        self.lastUsedStore = store
        self.coordinator = LibraryEditingCoordinator(service: client, lastUsedStore: store)
    }

    // MARK: - Session Lifecycle

    /// Activates a signed-in Jellyfin session, restoring any persisted last-used playlist for
    /// `(serverID, userID)` and clearing stale state when switching accounts.
    func handleSessionActivated(_ session: JellyfinSession) {
        let newScope = LibraryScope(session: session)
        let scopeChanged = activeScope != newScope
        if scopeChanged {
            resetInMemoryState()
            sessionGeneration = UUID()
        }
        activeSession = session
        activeScope = newScope
        lastUsedPlaylist = lastUsedStore.load(for: newScope)

        let coordinator = self.coordinator
        let previous = sessionSyncTask
        sessionSyncTask = Task {
            await previous?.value
            _ = await coordinator.updateSession(session)
        }
    }

    /// Synchronizes the active session (convenience wrapper matching `PlaybackReportingController`).
    func updateSession(_ session: JellyfinSession?) {
        if let session {
            if activeScope == LibraryScope(session: session) {
                updateSessionAddress(session)
            } else {
                handleSessionActivated(session)
            }
        } else {
            resetInMemoryState()
            activeSession = nil
            activeScope = nil
            sessionGeneration = UUID()
            let coordinator = self.coordinator
            let previous = sessionSyncTask
            sessionSyncTask = Task {
                await previous?.value
                _ = await coordinator.updateSession(nil)
            }
        }
    }

    /// Updates the session after a verified alternate-address switch for the same `(serverID, userID)`.
    /// Preserves scope, cached snapshots, and last-used playlist preference.
    func updateSessionAddress(_ session: JellyfinSession) {
        let newScope = LibraryScope(session: session)
        guard activeScope == newScope else {
            handleSessionActivated(session)
            return
        }
        activeSession = session
        let coordinator = self.coordinator
        let previous = sessionSyncTask
        sessionSyncTask = Task {
            await previous?.value
            await coordinator.updateSessionAddress(session)
        }
    }

    func clearLastUsedPlaylist(for scope: LibraryScope) {
        lastUsedStore.clear(for: scope)
    }

    /// Invalidates active editing state and purges persisted account-scoped preferences on sign-out.
    func handleSignOut(purgePersistedState: Bool = true) async {
        feedbackDismissTask?.cancel()
        feedbackDismissTask = nil

        let outgoingScope = activeScope
        sessionGeneration = UUID()
        activeSession = nil
        activeScope = nil
        resetInMemoryState()
        if purgePersistedState, let outgoingScope {
            lastUsedStore.clear(for: outgoingScope)
        }
        let coordinator = self.coordinator
        let previous = sessionSyncTask
        let signOut = Task {
            await previous?.value
            await coordinator.handleSignOut(purgePersistedState: purgePersistedState)
        }
        sessionSyncTask = signOut
        await signOut.value
    }

    // MARK: - Reusable Sheet & Quick-Action Entry Points

    /// Opens the searchable playlist destination picker for a single song.
    func presentAddSongToPlaylist(_ song: Song) {
        guard ensureConnectedForSheet() else { return }
        activeSheet = .addSongsToPlaylist(songs: [song], sourceTitle: song.title)
    }

    /// Opens the searchable playlist destination picker for the currently playing song.
    func presentAddCurrentSongToPlaylist(_ currentSong: Song?) {
        guard let currentSong else {
            presentFeedback(.init(tone: .info, title: String(localized: "No track selected"), detail: "Start playing a Jellyfin song first."))
            return
        }
        presentAddSongToPlaylist(currentSong)
    }

    /// Opens the searchable playlist destination picker to add every track from an album in order.
    func presentAddAlbumToPlaylist(_ album: Album) {
        guard ensureConnectedForSheet() else { return }
        activeSheet = .addSongsToPlaylist(songs: album.songs, sourceTitle: album.title)
    }

    /// Opens the searchable playlist destination picker for an arbitrary ordered list of songs.
    func presentAddSongsToPlaylist(_ songs: [Song], sourceTitle: String) {
        guard ensureConnectedForSheet() else { return }
        activeSheet = .addSongsToPlaylist(songs: songs, sourceTitle: sourceTitle)
    }

    /// Opens the searchable album collection destination picker for an album.
    func presentAddAlbumToCollection(_ album: Album) {
        guard ensureConnectedForSheet() else { return }
        activeSheet = .addAlbumToCollection(album: album)
    }

    func presentCreatePlaylist(initialSongs: [Song] = []) {
        guard ensureConnectedForSheet() else { return }
        activeSheet = .createPlaylist(initialSongs: initialSongs)
    }

    func presentEditPlaylist(playlistID: String, fallbackTitle: String) {
        guard ensureConnectedForSheet() else { return }
        activeSheet = .editPlaylist(playlistID: playlistID, fallbackTitle: fallbackTitle)
    }

    func presentCreateCollection(initialAlbums: [Album] = []) {
        guard ensureConnectedForSheet() else { return }
        activeSheet = .createCollection(initialAlbums: initialAlbums)
    }

    func presentEditCollection(collectionID: String, fallbackTitle: String) {
        guard ensureConnectedForSheet() else { return }
        activeSheet = .editCollection(collectionID: collectionID, fallbackTitle: fallbackTitle)
    }

    func presentAddAlbumsToCollection(collectionID: String, collectionTitle: String) {
        guard ensureConnectedForSheet() else { return }
        activeSheet = .addAlbumsToCollection(collectionID: collectionID, collectionTitle: collectionTitle)
    }

    /// Quickly adds a single song to the active scope's last-used playlist.
    @discardableResult
    func addSongToLastUsedPlaylist(_ song: Song) async -> Bool {
        await addSongsToLastUsedPlaylist([song], sourceTitle: song.title)
    }

    /// Quickly adds the currently playing song to the active scope's last-used playlist.
    @discardableResult
    func addCurrentSongToLastUsedPlaylist(_ currentSong: Song?) async -> Bool {
        guard let currentSong else {
            presentFeedback(.init(tone: .info, title: String(localized: "No track playing")))
            return false
        }
        return await addSongToLastUsedPlaylist(currentSong)
    }

    /// Quickly adds all tracks of an album to the active scope's last-used playlist.
    @discardableResult
    func addAlbumToLastUsedPlaylist(_ album: Album) async -> Bool {
        await addSongsToLastUsedPlaylist(album.songs, sourceTitle: album.title)
    }

    /// Quickly adds songs to the active scope's last-used playlist without opening the picker.
    @discardableResult
    func addSongsToLastUsedPlaylist(_ songs: [Song], sourceTitle: String? = nil) async -> Bool {
        guard let lastUsed = lastUsedPlaylist else {
            presentAddSongsToPlaylist(songs, sourceTitle: sourceTitle ?? String(localized: "Selected Songs"))
            return false
        }
        let result = await addSongs(
            songs,
            toPlaylistID: lastUsed.playlistID,
            playlistTitle: lastUsed.playlistTitle,
            sourceTitle: sourceTitle
        )
        return result != nil
    }

    // MARK: - Authoritative Snapshot Loading

    func loadPlaylistSnapshot(playlistID: String) async -> ServerPlaylistSnapshot? {
        guard activeSession != nil else { return nil }
        let generation = sessionGeneration
        await ensureCoordinatorSessionSynced()
        guard generation == sessionGeneration else { return nil }
        do {
            let snapshot = try await coordinator.fetchPlaylistSnapshot(playlistID: playlistID)
            guard generation == sessionGeneration else { return nil }
            applyPlaylistSnapshot(snapshot)
            return snapshot
        } catch LibraryEditingError.playlistUnavailable {
            guard generation == sessionGeneration else { return nil }
            refreshLastUsedCache()
            playlistSnapshots = playlistSnapshots.filter { !LibraryEditingIDResolver.idsMatch($0.key, playlistID) }
            return nil
        } catch {
            guard generation == sessionGeneration else { return nil }
            return playlistSnapshots[playlistID]
        }
    }

    func loadCollectionSnapshot(collectionID: String) async -> ServerCollectionSnapshot? {
        guard activeSession != nil else { return nil }
        let generation = sessionGeneration
        await ensureCoordinatorSessionSynced()
        guard generation == sessionGeneration else { return nil }
        do {
            let snapshot = try await coordinator.fetchCollectionSnapshot(collectionID: collectionID)
            guard generation == sessionGeneration else { return nil }
            applyCollectionSnapshot(snapshot)
            return snapshot
        } catch {
            guard generation == sessionGeneration else { return nil }
            return collectionSnapshots[collectionID]
        }
    }

    func refreshServerPlaylists() async {
        guard activeSession != nil else { return }
        let generation = sessionGeneration
        await ensureCoordinatorSessionSynced()
        guard generation == sessionGeneration else { return }
        if let list = try? await coordinator.fetchPlaylistsSummary(), generation == sessionGeneration {
            serverPlaylists = list
            let liveIDs = Set(list.map { JellyfinIdentity.normalize($0.id) })
            deletedPlaylistIDs = deletedPlaylistIDs.filter { !liveIDs.contains(JellyfinIdentity.normalize($0)) }
        }
    }

    func refreshServerCollections() async {
        guard activeSession != nil else { return }
        let generation = sessionGeneration
        await ensureCoordinatorSessionSynced()
        guard generation == sessionGeneration else { return }
        if let list = try? await coordinator.fetchCollectionsSummary(), generation == sessionGeneration {
            serverCollections = list
            let liveIDs = Set(list.map { JellyfinIdentity.normalize($0.id) })
            deletedCollectionIDs = deletedCollectionIDs.filter { !liveIDs.contains(JellyfinIdentity.normalize($0)) }
        }
    }

    // MARK: - Playlist Mutations

    @discardableResult
    func createPlaylist(
        name: String,
        isPublic: Bool,
        overview: String? = nil,
        initialSongs: [Song] = [],
        coverImage: LibraryCoverImagePayload? = nil
    ) async -> PlaylistCreateResult? {
        let trackIDs = LibraryEditingIDResolver.jellyfinTrackIDs(for: initialSongs)
        if !initialSongs.isEmpty && trackIDs.isEmpty {
            presentError(LibraryEditingError.invalidItemID, title: String(localized: "Could not create playlist"))
            return nil
        }

        let generation = sessionGeneration
        return await runBusy(String(localized: "Creating playlist…")) {
            let result = try await self.coordinator.createPlaylist(
                name: name,
                trackIDs: trackIDs,
                isPublic: isPublic,
                overview: overview,
                coverImage: coverImage
            )
            guard generation == self.sessionGeneration else { return nil }
            self.deletedPlaylistIDs.remove(result.playlistID)
            if result.coverUploaded {
                self.coverRevisions[result.playlistID] = UUID()
            }
            self.refreshLastUsedCache()
            if let warning = result.memberWarning {
                self.presentFeedback(.init(tone: .info, title: String(localized: "Created \"\(name)\""),
                                           detail: warning.localizedDescription))
                await self.notifyParent(.playlistCreated(id: result.playlistID))
                return result
            }
            let warning = result.overviewNotConfirmed
                ? String(localized: "Could not verify the playlist description. Open Edit Playlist to check it.")
                : nil
            guard let snapshot = result.snapshot else {
                self.savedWithoutRefresh(.playlistCreated(id: result.playlistID), detail: warning)
                return result
            }
            self.applyPlaylistSnapshot(snapshot)

            let title = snapshot.metadata.name.isEmpty ? name.trimmingCharacters(in: .whitespacesAndNewlines) : snapshot.metadata.name
            var detail: String?
            if coverImage != nil && !result.coverUploaded {
                detail = String(localized: "Could not verify the cover upload. Open Edit Playlist to update the cover.")
                if let warning { detail = [detail, warning].compactMap { $0 }.joined(separator: " ") }
            } else if let warning {
                detail = warning
            } else if trackIDs.isEmpty {
                detail = snapshot.metadata.isPublic == true ? String(localized: "Public playlist created.") : nil
            } else {
                detail = String(localized: "Added \(MetadataCountFormatter.songs(trackIDs.count)).")
            }
            self.presentFeedback(.init(
                tone: .success,
                title: String(localized: "Created \"\(title)\""),
                detail: detail,
                reconciled: result.reconciledAfterUncertainResponse
            ))
            await self.notifyParent(.playlistCreated(id: result.playlistID))
            return result
        } onFailure: { error in
            self.presentError(error, title: String(localized: "Could not create playlist"))
        }
    }

    @discardableResult
    func updatePlaylist(
        playlistID: String,
        name: String? = nil,
        isPublic: Bool? = nil,
        overview: String? = nil
    ) async -> PlaylistUpdateResult? {
        let generation = sessionGeneration
        return await runBusy(String(localized: "Saving playlist…")) {
            let result = try await self.coordinator.updatePlaylistMetadata(
                playlistID: playlistID,
                name: name,
                isPublic: isPublic,
                overview: overview
            )
            guard generation == self.sessionGeneration else { return nil }
            self.refreshLastUsedCache()
            guard let snapshot = result.snapshot else {
                self.savedWithoutRefresh(.playlistUpdated(id: playlistID))
                return result
            }
            self.applyPlaylistSnapshot(snapshot)
            let resolvedTitle = snapshot.metadata.name.isEmpty ? (name ?? String(localized: "Playlist")) : snapshot.metadata.name
            self.presentFeedback(.init(
                tone: .success,
                title: String(localized: "Updated \"\(resolvedTitle)\""),
                reconciled: result.reconciledAfterUncertainResponse
            ))
            await self.notifyParent(.playlistUpdated(id: playlistID))
            return result
        } onFailure: { error in
            self.presentError(error, title: String(localized: "Could not update playlist"))
        }
    }

    @discardableResult
    func addSongs(
        _ songs: [Song],
        toPlaylistID playlistID: String,
        playlistTitle: String,
        sourceTitle: String? = nil,
        onUnconfirmedWrite: (() -> Void)? = nil
    ) async -> PlaylistAddResult? {
        let trackIDs = LibraryEditingIDResolver.jellyfinTrackIDs(for: songs)
        guard !trackIDs.isEmpty else {
            presentError(LibraryEditingError.invalidItemID, title: String(localized: "Could not add to playlist"))
            return nil
        }

        let generation = sessionGeneration
        return await runBusy(String(localized: "Adding to \(playlistTitle)…")) {
            let result = try await self.coordinator.addTracksToPlaylist(
                playlistID: playlistID,
                trackIDs: trackIDs
            )
            guard generation == self.sessionGeneration else { return nil }
            self.refreshLastUsedCache()
            guard let snapshot = result.snapshot else {
                self.savedWithoutRefresh(.playlistEntriesChanged(id: playlistID))
                return result
            }
            self.applyPlaylistSnapshot(snapshot)

            let resolvedPlaylist = result.playlistTitle.isEmpty ? playlistTitle : result.playlistTitle
            let summary: String
            let addedCount = result.addedEntryIDs.count
            if addedCount == 0 {
                summary = String(localized: "No songs added to \(resolvedPlaylist)")
            } else if addedCount == 1, let addedID = result.addedTrackIDs.first,
                      let song = songs.first(where: { song in
                          guard let id = LibraryEditingIDResolver.jellyfinTrackID(for: song) else { return false }
                          return LibraryEditingIDResolver.idsMatch(id, addedID)
                      }) {
                summary = String(localized: "Added \"\(song.title)\" to \(resolvedPlaylist)")
            } else if let sourceTitle, !sourceTitle.isEmpty {
                summary = String(localized: "Added \(addedCount) songs from \"\(sourceTitle)\" to \(resolvedPlaylist)")
            } else {
                summary = String(localized: "Added \(addedCount) songs to \(resolvedPlaylist)")
            }
            var details: [String] = []
            if result.alreadyPresentCount > 0 {
                let count = MetadataCountFormatter.songs(result.alreadyPresentCount)
                details.append(String(localized: "Already in the playlist (\(count))."))
            }
            if result.reconciledAfterUncertainResponse {
                details.append(String(localized: "Verified on server after interrupted response."))
            }
            self.presentFeedback(.init(
                tone: addedCount == 0 ? .info : .success,
                title: summary,
                detail: details.isEmpty ? nil : details.joined(separator: " "),
                reconciled: result.reconciledAfterUncertainResponse
            ))
            await self.notifyParent(.playlistEntriesChanged(id: playlistID))
            return result
        } onFailure: { error in
            if let failure = error as? LibraryEditingError {
                switch failure {
                case .partialEdit, .uncertainOutcomeUnresolved:
                    // Retrying the whole selection can duplicate accepted occurrences.
                    onUnconfirmedWrite?()
                    self.playlistSnapshots[playlistID] = nil
                    _ = await self.loadPlaylistSnapshot(playlistID: playlistID)
                    guard generation == self.sessionGeneration else { return }
                    await self.notifyParent(.playlistEntriesChanged(id: playlistID))
                    guard generation == self.sessionGeneration else { return }
                default:
                    break
                }
            }
            self.presentError(error, title: String(localized: "Could not add to \(playlistTitle)"))
        }
    }

    @discardableResult
    func addAlbum(
        _ album: Album,
        toPlaylistID playlistID: String,
        playlistTitle: String
    ) async -> PlaylistAddResult? {
        await addSongs(album.songs, toPlaylistID: playlistID, playlistTitle: playlistTitle, sourceTitle: album.title)
    }

    @discardableResult
    func removePlaylistEntry(
        playlistID: String,
        entryID: String,
        songTitle: String? = nil
    ) async -> PlaylistRemoveResult? {
        let generation = sessionGeneration
        return await runBusy(String(localized: "Removing song…")) {
            let result = try await self.coordinator.removePlaylistEntry(
                playlistID: playlistID,
                entryID: entryID
            )
            guard generation == self.sessionGeneration else { return nil }
            guard let snapshot = result.snapshot else {
                self.savedWithoutRefresh(.playlistEntriesChanged(id: playlistID))
                return result
            }
            self.applyPlaylistSnapshot(snapshot)
            let title = songTitle.map { "Removed \"\($0)\" from playlist" } ?? String(localized: "Removed song from playlist")
            self.presentFeedback(.init(
                tone: .success,
                title: title,
                detail: String(localized: "Your library file was not deleted."),
                reconciled: result.reconciledAfterUncertainResponse
            ))
            await self.notifyParent(.playlistEntriesChanged(id: playlistID))
            return result
        } onFailure: { error in
            if let editError = error as? LibraryEditingError,
               editError == .entryNotFound || editError == .uncertainOutcomeUnresolved {
                _ = await self.loadPlaylistSnapshot(playlistID: playlistID)
            }
            self.presentError(error, title: String(localized: "Could not remove song"))
        }
    }

    @discardableResult
    func movePlaylistEntry(
        playlistID: String,
        entryID: String,
        toIndex targetIndex: Int
    ) async -> PlaylistMoveResult? {
        let generation = sessionGeneration
        return await runBusy(String(localized: "Reordering playlist…")) {
            let result = try await self.coordinator.movePlaylistEntry(
                playlistID: playlistID,
                entryID: entryID,
                toIndex: targetIndex
            )
            guard generation == self.sessionGeneration else { return nil }
            guard let snapshot = result.snapshot else {
                self.savedWithoutRefresh(.playlistEntriesChanged(id: playlistID))
                return result
            }
            self.applyPlaylistSnapshot(snapshot)
            if result.reconciledAfterUncertainResponse {
                self.presentFeedback(.init(
                    tone: .success,
                    title: String(localized: "Updated playlist order"),
                    detail: String(localized: "Verified on server after interrupted response."),
                    reconciled: true
                ))
            }
            await self.notifyParent(.playlistEntriesChanged(id: playlistID))
            return result
        } onFailure: { error in
            _ = await self.loadPlaylistSnapshot(playlistID: playlistID)
            self.presentError(error, title: String(localized: "Could not reorder playlist"))
        }
    }

    @discardableResult
    func deletePlaylist(playlistID: String, title: String) async -> ItemDeletionResult? {
        let generation = sessionGeneration
        return await runBusy(String(localized: "Deleting playlist…")) {
            let result = try await self.coordinator.deleteContainerItem(itemID: playlistID, kind: .playlist)
            guard generation == self.sessionGeneration else { return nil }
            self.playlistSnapshots.removeValue(forKey: playlistID)
            self.serverPlaylists.removeAll { LibraryEditingIDResolver.idsMatch($0.id, playlistID) }
            self.deletedPlaylistIDs.insert(playlistID)
            self.refreshLastUsedCache()
            self.presentFeedback(.init(
                tone: .success,
                title: String(localized: "Deleted playlist \"\(title)\""),
                detail: String(localized: "Songs in your library were kept."),
                reconciled: result.reconciledAfterUncertainResponse
            ))
            await self.notifyParent(.playlistDeleted(id: playlistID))
            return result
        } onFailure: { error in
            self.presentError(error, title: String(localized: "Could not delete playlist"))
        }
    }

    // MARK: - Album Collection Mutations

    @discardableResult
    func createCollection(
        name: String,
        overview: String? = nil,
        initialAlbums: [Album] = [],
        coverImage: LibraryCoverImagePayload? = nil
    ) async -> CollectionCreateResult? {
        let albumIDs = LibraryEditingIDResolver.uniqueJellyfinAlbumIDs(for: initialAlbums)
        if !initialAlbums.isEmpty && albumIDs.isEmpty {
            presentError(LibraryEditingError.invalidItemID, title: String(localized: "Could not create collection"))
            return nil
        }

        let generation = sessionGeneration
        return await runBusy(String(localized: "Creating collection…")) {
            let result = try await self.coordinator.createCollection(
                name: name,
                albumIDs: albumIDs,
                overview: overview,
                coverImage: coverImage
            )
            guard generation == self.sessionGeneration else { return nil }
            self.deletedCollectionIDs.remove(result.collectionID)
            if let warning = result.memberWarning {
                self.presentFeedback(.init(tone: .info, title: String(localized: "Created \"\(name)\""),
                                           detail: warning.localizedDescription))
                await self.notifyParent(.collectionCreated(id: result.collectionID))
                return result
            }
            if result.coverUploaded {
                self.coverRevisions[result.collectionID] = UUID()
            }
            guard let snapshot = result.snapshot else {
                self.savedWithoutRefresh(.collectionCreated(id: result.collectionID))
                return result
            }
            self.applyCollectionSnapshot(snapshot)

            let title = snapshot.metadata.name.isEmpty ? name.trimmingCharacters(in: .whitespacesAndNewlines) : snapshot.metadata.name
            let missing = LibraryEditingReconciler.reconcileCollectionAdd(
                afterAlbums: snapshot.albums, requestedAlbumIDs: albumIDs
            ).remainingAlbumIDs
            var warnings: [String] = []
            if !missing.isEmpty {
                warnings.append(String(localized: "Some albums were not confirmed. Open the collection to add them."))
            }
            if coverImage != nil && !result.coverUploaded {
                warnings.append(String(localized: "Could not verify the cover upload. Open Edit Collection to update the cover."))
            }
            let summary = albumIDs.isEmpty ? nil : String(localized: "Added \(MetadataCountFormatter.albums(albumIDs.count)).")
            self.presentFeedback(.init(
                tone: warnings.isEmpty ? .success : .info,
                title: String(localized: "Created \"\(title)\""),
                detail: warnings.isEmpty ? summary : warnings.joined(separator: " "),
                reconciled: result.reconciledAfterUncertainResponse
            ))
            await self.notifyParent(.collectionCreated(id: result.collectionID))
            return result
        } onFailure: { error in
            self.presentError(error, title: String(localized: "Could not create collection"))
        }
    }

    @discardableResult
    func updateCollection(
        collectionID: String,
        name: String? = nil,
        overview: String? = nil
    ) async -> CollectionUpdateResult? {
        let generation = sessionGeneration
        return await runBusy(String(localized: "Saving collection…")) {
            let result = try await self.coordinator.updateCollectionMetadata(
                collectionID: collectionID,
                name: name,
                overview: overview
            )
            guard generation == self.sessionGeneration else { return nil }
            guard let snapshot = result.snapshot else {
                self.savedWithoutRefresh(.collectionUpdated(id: collectionID))
                return result
            }
            self.applyCollectionSnapshot(snapshot)
            let resolvedTitle = snapshot.metadata.name.isEmpty ? (name ?? String(localized: "Collection")) : snapshot.metadata.name
            self.presentFeedback(.init(
                tone: .success,
                title: String(localized: "Updated \"\(resolvedTitle)\""),
                reconciled: result.reconciledAfterUncertainResponse
            ))
            await self.notifyParent(.collectionUpdated(id: collectionID))
            return result
        } onFailure: { error in
            self.presentError(error, title: String(localized: "Could not update collection"))
        }
    }

    @discardableResult
    func addAlbums(
        _ albums: [Album],
        toCollectionID collectionID: String,
        collectionTitle: String
    ) async -> CollectionMembershipResult? {
        let albumIDs = LibraryEditingIDResolver.uniqueJellyfinAlbumIDs(for: albums)
        guard !albumIDs.isEmpty else {
            presentError(LibraryEditingError.invalidItemID, title: String(localized: "Could not add to collection"))
            return nil
        }

        let generation = sessionGeneration
        return await runBusy(String(localized: "Adding to \(collectionTitle)…")) {
            let result = try await self.coordinator.addAlbumsToCollection(
                collectionID: collectionID,
                albumIDs: albumIDs
            )
            guard generation == self.sessionGeneration else { return nil }
            guard let snapshot = result.snapshot else {
                self.savedWithoutRefresh(.collectionMembersChanged(id: collectionID))
                return result
            }
            self.applyCollectionSnapshot(snapshot)

            let resolvedTitle = result.collectionTitle.isEmpty ? collectionTitle : result.collectionTitle
            if result.changedAlbumIDs.isEmpty {
                let message = albums.count == 1
                    ? String(localized: "\"\(albums[0].title)\" is already in \(resolvedTitle)")
                    : String(localized: "Selected albums are already in \(resolvedTitle)")
                self.presentFeedback(.init(tone: .info, title: message))
            } else {
                let message = result.changedAlbumIDs.count == 1 && albums.count == 1
                    ? String(localized: "Added \"\(albums[0].title)\" to \(resolvedTitle)")
                    : String(localized: "Added \(MetadataCountFormatter.albums(result.changedAlbumIDs.count)) to \(resolvedTitle)")
                self.presentFeedback(.init(
                    tone: .success,
                    title: message,
                    detail: result.reconciledAfterUncertainResponse ? String(localized: "Verified on server after interrupted response.") : nil,
                    reconciled: result.reconciledAfterUncertainResponse
                ))
                await self.notifyParent(.collectionMembersChanged(id: collectionID))
            }
            return result
        } onFailure: { error in
            self.presentError(error, title: String(localized: "Could not add to \(collectionTitle)"))
        }
    }

    @discardableResult
    func removeAlbum(
        _ album: Album,
        fromCollectionID collectionID: String,
        collectionTitle: String
    ) async -> CollectionMembershipResult? {
        guard let albumID = LibraryEditingIDResolver.jellyfinAlbumID(for: album) else {
            presentError(LibraryEditingError.invalidItemID, title: String(localized: "Could not remove album"))
            return nil
        }

        let generation = sessionGeneration
        return await runBusy(String(localized: "Removing from \(collectionTitle)…")) {
            let result = try await self.coordinator.removeAlbumsFromCollection(
                collectionID: collectionID,
                albumIDs: [albumID]
            )
            guard generation == self.sessionGeneration else { return nil }
            guard let snapshot = result.snapshot else {
                self.savedWithoutRefresh(.collectionMembersChanged(id: collectionID))
                return result
            }
            self.applyCollectionSnapshot(snapshot)
            let resolvedTitle = result.collectionTitle.isEmpty ? collectionTitle : result.collectionTitle
            self.presentFeedback(.init(
                tone: .success,
                title: String(localized: "Removed \"\(album.title)\" from \(resolvedTitle)"),
                detail: String(localized: "Your library album was not deleted."),
                reconciled: result.reconciledAfterUncertainResponse
            ))
            await self.notifyParent(.collectionMembersChanged(id: collectionID))
            return result
        } onFailure: { error in
            self.presentError(error, title: String(localized: "Could not remove album"))
        }
    }

    @discardableResult
    func deleteCollection(collectionID: String, title: String) async -> ItemDeletionResult? {
        let generation = sessionGeneration
        return await runBusy(String(localized: "Deleting collection…")) {
            let result = try await self.coordinator.deleteContainerItem(itemID: collectionID, kind: .collection)
            guard generation == self.sessionGeneration else { return nil }
            self.collectionSnapshots.removeValue(forKey: collectionID)
            self.serverCollections.removeAll { LibraryEditingIDResolver.idsMatch($0.id, collectionID) }
            self.deletedCollectionIDs.insert(collectionID)
            self.presentFeedback(.init(
                tone: .success,
                title: String(localized: "Deleted collection \"\(title)\""),
                detail: String(localized: "Albums in your library were kept."),
                reconciled: result.reconciledAfterUncertainResponse
            ))
            await self.notifyParent(.collectionDeleted(id: collectionID))
            return result
        } onFailure: { error in
            self.presentError(error, title: String(localized: "Could not delete collection"))
        }
    }

    // MARK: - Custom Covers

    @discardableResult
    func uploadCover(
        itemID: String,
        kind: LibraryEditingItemKind,
        image: LibraryCoverImagePayload,
        title: String
    ) async -> CoverUpdateResult? {
        let generation = sessionGeneration
        return await runBusy(String(localized: "Uploading cover…")) {
            let result = try await self.coordinator.uploadCover(itemID: itemID, kind: kind, image: image)
            guard generation == self.sessionGeneration else { return nil }
            self.updateStoredImageTag(itemID: itemID, kind: kind, imageTag: result.primaryImageTag)
            self.coverRevisions[itemID] = UUID()
            self.presentFeedback(.init(
                tone: .success,
                title: String(localized: "Updated cover for \"\(title)\""),
                reconciled: result.reconciledAfterUncertainResponse
            ))
            await self.notifyParent(.coverUpdated(itemID: itemID, kind: kind))
            return result
        } onFailure: { error in
            self.presentError(error, title: String(localized: "Could not upload cover"))
        }
    }

    @discardableResult
    func removeCover(
        itemID: String,
        kind: LibraryEditingItemKind,
        title: String
    ) async -> CoverUpdateResult? {
        let generation = sessionGeneration
        return await runBusy(String(localized: "Removing cover…")) {
            let result = try await self.coordinator.removeCover(itemID: itemID, kind: kind)
            guard generation == self.sessionGeneration else { return nil }
            self.updateStoredImageTag(itemID: itemID, kind: kind, imageTag: nil)
            self.coverRevisions[itemID] = UUID()
            self.presentFeedback(.init(
                tone: .success,
                title: String(localized: "Removed custom cover for \"\(title)\""),
                reconciled: result.reconciledAfterUncertainResponse
            ))
            await self.notifyParent(.coverUpdated(itemID: itemID, kind: kind))
            return result
        } onFailure: { error in
            self.presentError(error, title: String(localized: "Could not remove cover"))
        }
    }

    // MARK: - Merged View Projections & Lookups

    func primaryImageTag(for itemID: String, fallback: String? = nil) -> String? {
        if let snapshot = playlistSnapshots[itemID] {
            return snapshot.metadata.primaryImageTag
        }
        if let snapshot = collectionSnapshots[itemID] {
            return snapshot.metadata.primaryImageTag
        }
        if let server = serverPlaylists.first(where: { LibraryEditingIDResolver.idsMatch($0.id, itemID) }) {
            return server.primaryImageTag
        }
        if let server = serverCollections.first(where: { LibraryEditingIDResolver.idsMatch($0.id, itemID) }) {
            return server.primaryImageTag
        }
        return fallback
    }

    func isPublicPlaylist(_ playlistID: String) -> Bool? {
        if let snapshot = playlistSnapshots[playlistID] {
            return snapshot.metadata.isPublic
        }
        return serverPlaylists.first(where: { LibraryEditingIDResolver.idsMatch($0.id, playlistID) })?.isPublic
    }

    func coverRevision(for itemID: String) -> UUID? {
        coverRevisions[itemID]
    }

    /// Merges newly created or locally edited server playlists with the synced catalog so
    /// edits appear immediately before the background catalog refresh finishes.
    func mergedPlaylists(
        syncedPlaylists: [Playlist],
        songsByItemID: [String: Song]
    ) -> [Playlist] {
        playlistBrowseInput.mergedPlaylists(syncedPlaylists: syncedPlaylists, songsByItemID: songsByItemID)
    }

    /// Merges newly created (including empty) or edited server collections with synced album collections.
    func mergedCollections(
        syncedCollections: [LibraryAlbumCollection],
        libraryAlbums: [Album]
    ) -> [LibraryAlbumCollection] {
        collectionBrowseInput.mergedCollections(syncedCollections: syncedCollections, libraryAlbums: libraryAlbums)
    }

    func dismissFeedback() {
        feedbackDismissTask?.cancel()
        feedbackDismissTask = nil
        feedback = nil
    }

    // MARK: - Private Helpers

    private func ensureConnectedForSheet() -> Bool {
        guard isConnected else {
            presentFeedback(.init(
                tone: .info,
                title: String(localized: "Sign in to edit your library"),
                detail: String(localized: "Connect to your Jellyfin server in Settings to edit playlists and collections.")
            ))
            return false
        }
        return true
    }

    func ensureCoordinatorSessionSynced() async {
        // Every session transition joins the same chain, including nil and sign-out.
        // Never replay a session captured before an actor suspension.
        await sessionSyncTask?.value
    }

    private func runBusy<T>(
        _ message: String,
        operation: () async throws -> T?,
        onFailure: (Error) async -> Void
    ) async -> T? {
        guard isConnected else {
            presentError(LibraryEditingError.notConnected, title: String(localized: "Not connected"))
            return nil
        }
        guard !isBusy else { return nil }
        let generation = sessionGeneration
        isBusy = true
        busyMessage = message
        defer {
            if generation == sessionGeneration {
                isBusy = false
                busyMessage = nil
            }
        }
        await ensureCoordinatorSessionSynced()
        guard generation == sessionGeneration else { return nil }
        do {
            return try await operation()
        } catch {
            if generation == sessionGeneration {
                await onFailure(error)
            }
            return nil
        }
    }

    private func applyPlaylistSnapshot(_ snapshot: ServerPlaylistSnapshot) {
        playlistSnapshots[snapshot.id] = snapshot
        if let idx = serverPlaylists.firstIndex(where: { LibraryEditingIDResolver.idsMatch($0.id, snapshot.id) }) {
            serverPlaylists[idx] = snapshot.metadata
        } else {
            serverPlaylists.append(snapshot.metadata)
        }
    }

    private func applyCollectionSnapshot(_ snapshot: ServerCollectionSnapshot) {
        collectionSnapshots[snapshot.id] = snapshot
        if let idx = serverCollections.firstIndex(where: { LibraryEditingIDResolver.idsMatch($0.id, snapshot.id) }) {
            serverCollections[idx] = snapshot.metadata
        } else {
            serverCollections.append(snapshot.metadata)
        }
    }

    private func updateStoredImageTag(itemID: String, kind: LibraryEditingItemKind, imageTag: String?) {
        switch kind {
        case .playlist:
            if let existing = playlistSnapshots[itemID] {
                let updatedMeta = ServerPlaylistMetadata(
                    id: existing.metadata.id,
                    name: existing.metadata.name,
                    overview: existing.metadata.overview,
                    isPublic: existing.metadata.isPublic,
                    primaryImageTag: imageTag,
                    itemCount: existing.metadata.itemCount,
                    canEdit: existing.metadata.canEdit
                )
                playlistSnapshots[itemID] = ServerPlaylistSnapshot(metadata: updatedMeta, entries: existing.entries)
            }
            if let idx = serverPlaylists.firstIndex(where: { LibraryEditingIDResolver.idsMatch($0.id, itemID) }) {
                let old = serverPlaylists[idx]
                serverPlaylists[idx] = ServerPlaylistMetadata(
                    id: old.id,
                    name: old.name,
                    overview: old.overview,
                    isPublic: old.isPublic,
                    primaryImageTag: imageTag,
                    itemCount: old.itemCount,
                    canEdit: old.canEdit
                )
            }
        case .collection:
            if let existing = collectionSnapshots[itemID] {
                let updatedMeta = ServerCollectionMetadata(
                    id: existing.metadata.id,
                    name: existing.metadata.name,
                    overview: existing.metadata.overview,
                    primaryImageTag: imageTag,
                    itemCount: existing.metadata.itemCount
                )
                collectionSnapshots[itemID] = ServerCollectionSnapshot(metadata: updatedMeta, albums: existing.albums)
            }
            if let idx = serverCollections.firstIndex(where: { LibraryEditingIDResolver.idsMatch($0.id, itemID) }) {
                let old = serverCollections[idx]
                serverCollections[idx] = ServerCollectionMetadata(
                    id: old.id,
                    name: old.name,
                    overview: old.overview,
                    primaryImageTag: imageTag,
                    itemCount: old.itemCount
                )
            }
        }
    }

    private func refreshLastUsedCache() {
        guard let activeScope else {
            lastUsedPlaylist = nil
            return
        }
        lastUsedPlaylist = lastUsedStore.load(for: activeScope)
    }

    private func savedWithoutRefresh(_ mutation: LibraryEditingMutation, detail: String? = nil) {
        // A stale editor snapshot would override the next catalog sync.
        switch mutation {
        case .playlistCreated(let id), .playlistUpdated(let id), .playlistEntriesChanged(let id):
            playlistSnapshots[id] = nil
        case .collectionCreated(let id), .collectionUpdated(let id), .collectionMembersChanged(let id):
            collectionSnapshots[id] = nil
        case .playlistDeleted, .collectionDeleted, .coverUpdated:
            break
        }
        presentFeedback(.init(tone: .info, title: String(localized: "Changes saved, but the library could not be refreshed."), detail: detail))
        let generation = sessionGeneration
        Task { [weak self] in
            guard let self, generation == self.sessionGeneration else { return }
            await self.notifyParent(mutation)
        }
    }

    private func notifyParent(_ mutation: LibraryEditingMutation) async {
        guard activeSession != nil else { return }
        await onDidMutateLibrary?(mutation)
    }

    func presentFeedback(_ item: LibraryEditingFeedback) {
        feedbackDismissTask?.cancel()
        feedback = item
        let feedbackID = item.id
        let duration: Duration = item.tone == .error ? .seconds(6) : .seconds(3.5)
        feedbackDismissTask = Task { [weak self] in
            try? await Task.sleep(for: duration)
            guard !Task.isCancelled, let self, self.feedback?.id == feedbackID else { return }
            self.feedback = nil
        }
    }

    private func presentError(_ error: Error, title: String) {
        let message: String
        if let editingError = error as? LibraryEditingError {
            if editingError == .playlistUnavailable { refreshLastUsedCache() }
            message = editingError.localizedDescription
        } else if let apiError = error as? LibraryEditingAPIError {
            message = apiError.editingError.localizedDescription
        } else if error is CancellationError {
            return
        } else {
            message = LibraryEditingError.networkUnavailable.localizedDescription
        }
        presentFeedback(.init(tone: .error, title: title, detail: message))
    }

    private func resetInMemoryState() {
        feedbackDismissTask?.cancel()
        feedbackDismissTask = nil
        activeSheet = nil
        feedback = nil
        isBusy = false
        busyMessage = nil
        lastUsedPlaylist = nil
        playlistSnapshots.removeAll()
        collectionSnapshots.removeAll()
        serverPlaylists.removeAll()
        serverCollections.removeAll()
        deletedPlaylistIDs.removeAll()
        deletedCollectionIDs.removeAll()
        coverRevisions.removeAll()
    }
}
