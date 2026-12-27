import Foundation
import Observation

/// Value snapshot delivered whenever library preferences, membership, or favorites change.
public struct LibraryPreferencesSnapshot: Equatable, Sendable {
    public let scope: AccountScope?
    public let preferences: LibraryPreferences
    public let membership: LibraryMembershipSnapshot
    public let favoritesOverlay: LibraryFavoritesOverlay
    public let revision: UUID
    /// Present only on notifications that leave catalog visibility unchanged.
    public fileprivate(set) var favoriteChange: FavoriteChange?

    public enum FavoriteChange: Equatable, Sendable {
        case server(LibraryFavoriteKey)
        case local(Song.ID)
    }

    public var visibilityFilter: LibraryVisibilityFilter {
        LibraryVisibilityFilter(
            preferences: preferences,
            membership: membership,
            favoritesOverlay: favoritesOverlay
        )
    }

    public init(
        scope: AccountScope?,
        preferences: LibraryPreferences,
        membership: LibraryMembershipSnapshot,
        favoritesOverlay: LibraryFavoritesOverlay,
        revision: UUID
    ) {
        self.scope = scope
        self.preferences = preferences
        self.membership = membership
        self.favoritesOverlay = favoritesOverlay
        self.revision = revision
    }
}

/// Main-actor observable coordinator managing:
/// - Jellyfin favorite/unfavorite synchronization for songs, albums, artists, and playlists
/// - Safe paginated multi-library membership discovery and refresh
/// - Device-only, account-scoped visibility preferences (hide empty playlists, hide artists without albums,
///   per-library enable/disable toggles, and ignored/restored tracks)
/// - Stale-callback protection across account switches, alternate address switches, and sign-out
@MainActor @Observable
public final class LibraryPreferencesCoordinator {

    // MARK: - Observable State

    public private(set) var activeSession: JellyfinSession?
    public private(set) var activeScope: AccountScope?
    public private(set) var preferences: LibraryPreferences = .default {
        didSet { cachedFilter = nil }
    }
    public private(set) var membership: LibraryMembershipSnapshot = .empty {
        didSet { cachedFilter = nil }
    }
    public private(set) var favoritesOverlay: LibraryFavoritesOverlay = .empty {
        didSet { cachedFilter = nil }
    }
    public private(set) var isLoadingLibraries = false
    public private(set) var pendingFavoriteKeys: Set<LibraryFavoriteKey> = []
    public private(set) var lastErrorMessage: String?
    public private(set) var lastLibraryRefreshError: String?
    public private(set) var revision = UUID()

    /// Invoked on the main actor whenever preferences, library membership, or favorite overrides change.
    @ObservationIgnored public var onChange: (@MainActor (LibraryPreferencesSnapshot) -> Void)?

    // MARK: - Derived Properties

    public var hasActiveSession: Bool { activeSession != nil }
    public var activeLibraryScope: LibraryScope? { activeScope.map(LibraryScope.init(accountScope:)) }
    public var libraries: [JellyfinMusicLibrary] { membership.libraries }
    public var disabledLibraryIDs: Set<String> { preferences.disabledLibraryIDs }
    public var ignoredTracks: [IgnoredTrackRecord] { preferences.ignoredTracks }
    public var ignoredSongIDs: Set<Song.ID> { preferences.ignoredSongIDs }

    public var hideEmptyPlaylists: Bool {
        get { preferences.hideEmptyPlaylists }
        set { setHideEmptyPlaylists(newValue) }
    }

    public var hideArtistsWithoutAlbums: Bool {
        get { preferences.hideArtistsWithoutAlbums }
        set { setHideArtistsWithoutAlbums(newValue) }
    }

    @ObservationIgnored private var cachedFilter: LibraryVisibilityFilter?

    public var visibilityFilter: LibraryVisibilityFilter {
        // Register all inputs with SwiftUI even when this lookup hits the cache.
        let preferences = self.preferences
        let membership = self.membership
        let favoritesOverlay = self.favoritesOverlay
        if let cachedFilter { return cachedFilter }
        let filter = LibraryVisibilityFilter(
            preferences: preferences, membership: membership, favoritesOverlay: favoritesOverlay
        )
        cachedFilter = filter
        return filter
    }

    public var snapshot: LibraryPreferencesSnapshot {
        LibraryPreferencesSnapshot(
            scope: activeScope,
            preferences: preferences,
            membership: membership,
            favoritesOverlay: favoritesOverlay,
            revision: revision
        )
    }

    // MARK: - Dependencies & Lifecycle Guards

    @ObservationIgnored public let client: JellyfinClient
    @ObservationIgnored public let store: any LibraryPreferencesStoring
    @ObservationIgnored private let membershipPageSize: Int
    @ObservationIgnored private let nowProvider: @Sendable () -> Date

    @ObservationIgnored private var sessionGeneration: UInt64 = 0
    @ObservationIgnored private var libraryRefreshRequested = false
    @ObservationIgnored private var membershipSavePending = false
    @ObservationIgnored private var activeLibraryRefreshTask: Task<Bool, Never>?
    @ObservationIgnored private var activeLibraryRefreshGeneration: UInt64 = 0
    @ObservationIgnored private var activeFavoriteTasks: [LibraryFavoriteKey: Task<LibraryFavoriteSyncResult?, Never>] = [:]
    @ObservationIgnored private var favoriteConfirmedAt: [LibraryFavoriteKey: Date] = [:]
    @ObservationIgnored private var favoriteBaselineOverrides: [LibraryFavoriteKey: Bool] = [:]

    // MARK: - Initialization

    public init(
        client: JellyfinClient,
        store: any LibraryPreferencesStoring = FileLibraryPreferencesStore(),
        membershipPageSize: Int = 500,
        now: @escaping @Sendable () -> Date = Date.init
    ) {
        self.client = client
        self.store = store
        self.membershipPageSize = max(1, min(membershipPageSize, 1000))
        self.nowProvider = now
    }

    // MARK: - Session Lifecycle

    private func loadLocalData(for scope: AccountScope) {
        membershipSavePending = false
        do {
            preferences = try store.loadPreferences(for: scope)
        } catch {
            preferences = .default
            lastErrorMessage = String(localized: "Could not read local library settings. Existing data was kept.")
        }
        do {
            membership = try store.loadMembership(for: scope)
        } catch {
            membership = .empty
            lastErrorMessage = String(localized: "Could not read local library settings. Existing data was kept.")
        }
    }

    /// Read only the account's device preferences. No saved credentials are needed.
    public func activateOfflineScope(_ scope: AccountScope) {
        cancelAllInFlightWorkAndAdvanceGeneration()
        activeSession = nil
        activeScope = scope
        favoritesOverlay = .empty
        lastErrorMessage = nil
        lastLibraryRefreshError = nil
        loadLocalData(for: scope)
        emitChange()
    }

    /// Activates a signed-in Jellyfin session, restoring device-only preferences and cached library
    /// membership for `(serverID, userID)` and optionally refreshing music library membership.
    public func handleSessionActivated(
        _ session: JellyfinSession,
        refreshLibraries: Bool = true
    ) async {
        let newScope = AccountScope(session: session)
        let scopeChanged = activeScope != newScope

        if scopeChanged {
            cancelAllInFlightWorkAndAdvanceGeneration()
            activeSession = session
            activeScope = newScope
            favoritesOverlay = .empty
            lastErrorMessage = nil
            lastLibraryRefreshError = nil
            loadLocalData(for: newScope)
            emitChange()
        } else {
            activeSession = session
        }

        guard refreshLibraries, !Task.isCancelled, activeScope == newScope else { return }
        _ = await refreshMusicLibraries()
    }

    /// Restores a previously persisted session on launch, immediately applying persisted preferences
    /// and cached library membership before refreshing library membership from the server.
    public func handleSessionRestored(
        _ session: JellyfinSession,
        refreshLibraries: Bool = true
    ) async {
        await handleSessionActivated(session, refreshLibraries: refreshLibraries)
    }

    /// Updates the active session after switching to an alternate address for the same Jellyfin server.
    /// Preserves all preferences, library toggles, ignored tracks, membership, and favorite overrides.
    public func updateSessionAddress(_ session: JellyfinSession) {
        let newScope = AccountScope(session: session)
        guard activeScope == newScope else { return }
        activeSession = session
    }

    /// Cancels all in-flight library and favorite requests, invalidates stale callbacks, clears
    /// in-memory state, and optionally purges persisted account-scoped preferences and membership.
    public func handleSignOut(clearPersistedData: Bool = true) async {
        let outgoingScope = activeScope
        cancelAllInFlightWorkAndAdvanceGeneration()

        activeSession = nil
        activeScope = nil
        preferences = .default
        membership = .empty
        favoritesOverlay = .empty
        lastErrorMessage = nil
        lastLibraryRefreshError = nil

        if clearPersistedData, let outgoingScope {
            do {
                try store.clear(for: outgoingScope)
            } catch {
                lastErrorMessage = LibraryPreferencesError.persistenceFailed.errorDescription
            }
        }

        emitChange()
    }

    /// Replaces confirmed overrides only when this catalog includes a server scan
    /// that began after the write was confirmed. Cache and partial reloads can
    /// otherwise replace a confirmed favorite with an older value.
    public func reconcileWithFreshCatalog(
        _: PlaybackCatalog,
        refreshStartedAt: Date? = nil,
        refreshedTypes: Set<LibrarySyncItemType> = []
    ) {
        guard let refreshStartedAt else { return }
        let reconciledKeys = favoriteConfirmedAt.compactMap { key, confirmedAt in
            confirmedAt < refreshStartedAt && refreshedTypes.contains(key.kind.syncItemType) ? key : nil
        }
        let before = favoritesOverlay
        for key in reconciledKeys {
            favoriteConfirmedAt.removeValue(forKey: key)
            if pendingFavoriteKeys.contains(key) {
                favoriteBaselineOverrides.removeValue(forKey: key)
            } else {
                favoritesOverlay.setOverride(nil, for: key)
            }
        }
        if favoritesOverlay != before {
            emitChange()
        }
    }

    // MARK: - Music Libraries Discovery & Membership

    /// Refreshes Jellyfin music libraries and paginated Audio membership for the active session.
    /// Keeps any previously cached `membership` intact if discovery or pagination fails.
    @discardableResult
    public func refreshMusicLibraries() async -> Bool {
        guard let session = activeSession, let requestedScope = activeScope, !Task.isCancelled else {
            return false
        }

        if let existingTask = activeLibraryRefreshTask {
            libraryRefreshRequested = true
            return await existingTask.value
        }

        let generation = sessionGeneration
        isLoadingLibraries = true
        lastLibraryRefreshError = nil
        activeLibraryRefreshGeneration &+= 1
        let refreshGeneration = activeLibraryRefreshGeneration

        let client = self.client
        let pageSize = self.membershipPageSize
        let nowProvider = self.nowProvider

        let task = Task<Bool, Never> { @MainActor [weak self] in
            do {
                // A sync may have added tracks while the scan was in progress.
                // Coalesce overlapping requests and discard obsolete snapshots.
                var fetched: LibraryMembershipSnapshot
                var retriedPagination = false
                while true {
                    try Task.checkCancellation()
                    self?.libraryRefreshRequested = false
                    do {
                        fetched = try await client.fetchMusicLibraryMembership(
                            session: session, pageSize: pageSize, now: nowProvider
                        )
                    } catch LibraryPreferencesError.inconsistentPagination where !retriedPagination {
                        retriedPagination = true
                        continue
                    }
                    if self?.libraryRefreshRequested != true { break }
                }
                guard let self,
                      !Task.isCancelled,
                      self.sessionGeneration == generation,
                      self.activeLibraryRefreshGeneration == refreshGeneration,
                      self.activeScope == requestedScope
                else {
                    return false
                }

                self.isLoadingLibraries = false
                self.activeLibraryRefreshTask = nil
                // A fresh timestamp alone does not affect the visible catalog.
                let membershipChanged = self.membership.libraries != fetched.libraries
                    || self.membership.trackIDsByLibraryID != fetched.trackIDsByLibraryID
                self.membership = fetched
                self.lastLibraryRefreshError = nil

                if membershipChanged || self.membershipSavePending {
                    do {
                        try self.store.saveMembership(fetched, for: requestedScope)
                        self.membershipSavePending = false
                    } catch {
                        self.membershipSavePending = true
                        self.lastErrorMessage = LibraryPreferencesError.persistenceFailed.errorDescription
                    }
                }

                if membershipChanged { self.emitChange() }
                return true
            } catch is CancellationError {
                guard let self,
                      self.sessionGeneration == generation,
                      self.activeLibraryRefreshGeneration == refreshGeneration
                else { return false }
                self.isLoadingLibraries = false
                self.activeLibraryRefreshTask = nil
                return false
            } catch let error as LibraryPreferencesError {
                guard let self,
                      self.sessionGeneration == generation,
                      self.activeLibraryRefreshGeneration == refreshGeneration,
                      self.activeScope == requestedScope
                else { return false }
                self.isLoadingLibraries = false
                self.activeLibraryRefreshTask = nil
                // Existing cached membership is deliberately preserved on failure.
                self.lastLibraryRefreshError = error.errorDescription
                return false
            } catch {
                guard let self,
                      self.sessionGeneration == generation,
                      self.activeLibraryRefreshGeneration == refreshGeneration,
                      self.activeScope == requestedScope
                else { return false }
                self.isLoadingLibraries = false
                self.activeLibraryRefreshTask = nil
                self.lastLibraryRefreshError = LibraryPreferencesError.networkUnavailable.errorDescription
                return false
            }
        }

        activeLibraryRefreshTask = task
        return await task.value
    }

    /// Cancels any active library membership refresh without discarding existing cached membership.
    public func cancelLibraryRefresh() {
        activeLibraryRefreshGeneration &+= 1
        activeLibraryRefreshTask?.cancel()
        activeLibraryRefreshTask = nil
        isLoadingLibraries = false
    }

    // MARK: - Device Preference Mutations

    public func setHideEmptyPlaylists(_ hide: Bool) {
        guard preferences.hideEmptyPlaylists != hide else { return }
        var next = preferences
        next.hideEmptyPlaylists = hide
        commitPreferences(next)
    }

    public func setHideArtistsWithoutAlbums(_ hide: Bool) {
        guard preferences.hideArtistsWithoutAlbums != hide else { return }
        var next = preferences
        next.hideArtistsWithoutAlbums = hide
        commitPreferences(next)
    }

    public func isLibraryEnabled(_ libraryID: String) -> Bool {
        preferences.isLibraryEnabled(libraryID)
    }

    public func setLibrary(_ libraryID: String, enabled: Bool) {
        var next = preferences
        next.setLibrary(libraryID, enabled: enabled)
        guard next != preferences else { return }
        commitPreferences(next)
    }

    public func enableAllLibraries() {
        guard !preferences.disabledLibraryIDs.isEmpty else { return }
        var next = preferences
        next.disabledLibraryIDs.removeAll()
        commitPreferences(next)
    }

    public func isSongIgnored(_ song: Song) -> Bool {
        let filter = visibilityFilter
        return filter.ignoredSongIDs.contains(song.id)
            || song.track.jellyfinID.map(filter.ignoredJellyfinItemIDs.contains) == true
    }

    public func isSongIgnored(_ songID: Song.ID) -> Bool {
        visibilityFilter.ignoredSongIDs.contains(songID)
    }

    public func ignoreTrack(_ song: Song) {
        ignoreTrack(IgnoredTrackRecord(song: song, ignoredAt: nowProvider()))
    }

    public func ignoreTrack(_ track: JellyfinTrack) {
        ignoreTrack(IgnoredTrackRecord(track: track, ignoredAt: nowProvider()))
    }

    public func ignoreTrack(_ record: IgnoredTrackRecord) {
        var next = preferences
        next.ignore(record)
        guard next != preferences else { return }
        commitPreferences(next)
    }

    @discardableResult
    public func restoreTrack(_ songID: Song.ID) -> Bool {
        var next = preferences
        guard next.restore(songID: songID) else { return false }
        commitPreferences(next)
        return true
    }

    @discardableResult
    public func restoreAllIgnoredTracks() -> Int {
        var next = preferences
        let restoredCount = next.restoreAllIgnoredTracks()
        guard restoredCount > 0 else { return 0 }
        commitPreferences(next)
        return restoredCount
    }

    // MARK: - Favorites Synchronization

    public func isPendingFavorite(_ target: LibraryFavoriteTarget) -> Bool {
        pendingFavoriteKeys.contains(LibraryFavoriteKey(target: target))
    }

    public func isFavorite(_ song: Song, metadata: BrowseMetadataSnapshot) -> Bool {
        favoritesOverlay.isFavorite(song, metadata: metadata)
    }

    public func isFavorite(_ album: Album, metadata: BrowseMetadataSnapshot) -> Bool {
        favoritesOverlay.isFavorite(album, metadata: metadata)
    }

    public func isFavorite(artist: SyncedArtist) -> Bool {
        favoritesOverlay.isFavorite(artist: artist)
    }

    public func isFavorite(artistNamed name: String, metadata: BrowseMetadataSnapshot) -> Bool {
        favoritesOverlay.isFavorite(artistNamed: name, metadata: metadata)
    }

    public func isFavorite(_ playlist: Playlist, metadata: BrowseMetadataSnapshot) -> Bool {
        favoritesOverlay.isFavorite(playlist, metadata: metadata)
    }

    @discardableResult
    public func setFavorite(_ isFavorite: Bool, for target: LibraryFavoriteTarget) async -> Bool {
        await setFavoriteAndConfirm(isFavorite, for: target) != nil
    }

    /// Optimistically updates the item and returns Jellyfin's confirmed value for local storage.
    /// Only one write per item can be pending so the server cannot apply edits out of order.
    public func setFavoriteAndConfirm(
        _ isFavorite: Bool,
        for target: LibraryFavoriteTarget
    ) async -> LibraryFavoriteSyncResult? {
        guard !Task.isCancelled else { return nil }
        guard let session = activeSession, let requestedScope = activeScope else {
            lastErrorMessage = LibraryPreferencesError.noActiveSession.errorDescription
            return nil
        }

        let key = LibraryFavoriteKey(target: target)
        guard !pendingFavoriteKeys.contains(key) else { return nil }
        let generation = sessionGeneration
        favoriteBaselineOverrides[key] = favoritesOverlay.overrideValue(for: key)
        pendingFavoriteKeys.insert(key)
        lastErrorMessage = nil
        favoritesOverlay.setFavorite(isFavorite, for: target)
        emitChange(.server(key))

        let client = self.client
        let task = Task<LibraryFavoriteSyncResult?, Never> { @MainActor [weak self] in
            let result: LibraryFavoriteSyncResult?
            let errorMessage: String?
            do {
                result = try await client.setFavorite(session: session, target: target, isFavorite: isFavorite)
                errorMessage = nil
            } catch is CancellationError {
                result = nil
                errorMessage = nil
            } catch {
                result = nil
                errorMessage = (error as? LibraryPreferencesError ?? .networkUnavailable).errorDescription
            }
            guard let self,
                  self.sessionGeneration == generation,
                  self.activeScope == requestedScope
            else { return nil }

            self.activeFavoriteTasks.removeValue(forKey: key)
            self.pendingFavoriteKeys.remove(key)
            let baseline = self.favoriteBaselineOverrides.removeValue(forKey: key)
            if let result {
                self.favoriteConfirmedAt[key] = self.nowProvider()
                self.favoritesOverlay.setFavorite(result.isFavorite, for: target)
            } else {
                self.favoritesOverlay.setOverride(baseline, for: key)
                if let errorMessage { self.lastErrorMessage = errorMessage }
            }
            if self.favoritesOverlay.overrideValue(for: key) != isFavorite {
                self.emitChange(.server(key))
            }
            return result
        }

        activeFavoriteTasks[key] = task
        return await task.value
    }

    /// Toggles favorite state for a song. Syncs with Jellyfin when signed in and the song has a
    /// Jellyfin item ID; falls back to a local in-memory toggle for non-Jellyfin local tracks.
    @discardableResult
    public func toggleFavorite(_ song: Song, currentlyFavorite: Bool) async -> Bool {
        if let target = LibraryFavoriteTarget.song(song) {
            return await setFavorite(!currentlyFavorite, for: target)
        }
        guard song.track.jellyfinID == nil else {
            lastErrorMessage = LibraryPreferencesError.invalidItemIdentifier.errorDescription
            return false
        }
        favoritesOverlay.setLocalSongFavorite(!currentlyFavorite, songID: song.id)
        emitChange(.local(song.id))
        return true
    }

    @discardableResult
    public func toggleFavorite(_ album: Album, currentlyFavorite: Bool) async -> Bool {
        guard let target = LibraryFavoriteTarget.album(album) else {
            lastErrorMessage = LibraryPreferencesError.invalidItemIdentifier.errorDescription
            return false
        }
        return await setFavorite(!currentlyFavorite, for: target)
    }

    @discardableResult
    public func toggleFavorite(_ album: SyncedAlbum, currentlyFavorite: Bool) async -> Bool {
        guard let target = LibraryFavoriteTarget.album(album) else {
            lastErrorMessage = LibraryPreferencesError.invalidItemIdentifier.errorDescription
            return false
        }
        return await setFavorite(!currentlyFavorite, for: target)
    }

    @discardableResult
    public func toggleFavorite(artist: SyncedArtist, currentlyFavorite: Bool) async -> Bool {
        guard let target = LibraryFavoriteTarget.artist(artist) else {
            lastErrorMessage = LibraryPreferencesError.invalidItemIdentifier.errorDescription
            return false
        }
        return await setFavorite(!currentlyFavorite, for: target)
    }

    @discardableResult
    public func toggleFavorite(artistID: String, artistName: String? = nil, currentlyFavorite: Bool) async -> Bool {
        guard let target = LibraryFavoriteTarget.artist(id: artistID, name: artistName) else {
            lastErrorMessage = LibraryPreferencesError.invalidItemIdentifier.errorDescription
            return false
        }
        return await setFavorite(!currentlyFavorite, for: target)
    }

    @discardableResult
    public func toggleFavorite(_ playlist: Playlist, currentlyFavorite: Bool) async -> Bool {
        guard let target = LibraryFavoriteTarget.playlist(playlist) else {
            lastErrorMessage = LibraryPreferencesError.invalidItemIdentifier.errorDescription
            return false
        }
        return await setFavorite(!currentlyFavorite, for: target)
    }

    @discardableResult
    public func toggleFavorite(_ playlist: SyncedPlaylist, currentlyFavorite: Bool) async -> Bool {
        guard let target = LibraryFavoriteTarget.playlist(playlist) else {
            lastErrorMessage = LibraryPreferencesError.invalidItemIdentifier.errorDescription
            return false
        }
        return await setFavorite(!currentlyFavorite, for: target)
    }

    // MARK: - Projection & Visibility Helpers

    public func excludedLibrarySongIDs(catalog: PlaybackCatalog? = nil) -> Set<Song.ID> {
        visibilityFilter.excludedLibrarySongIDs(catalog: catalog)
    }

    public func excludedSongIDs(catalog: PlaybackCatalog? = nil) -> Set<Song.ID> {
        visibilityFilter.excludedSongIDs(catalog: catalog)
    }

    public func project(catalog: PlaybackCatalog) -> LibraryVisibilityProjection {
        visibilityFilter.project(catalog: catalog)
    }

    public func applyFavorites(to metadata: BrowseMetadataSnapshot) -> BrowseMetadataSnapshot {
        visibilityFilter.applyFavorites(to: metadata)
    }

    public func dismissError() {
        lastErrorMessage = nil
        lastLibraryRefreshError = nil
    }

    // MARK: - Private Helpers

    private func commitPreferences(_ next: LibraryPreferences) {
        preferences = next
        if let scope = activeScope {
            do {
                try store.savePreferences(next, for: scope)
                if lastErrorMessage == LibraryPreferencesError.persistenceFailed.errorDescription {
                    lastErrorMessage = nil
                }
            } catch {
                lastErrorMessage = LibraryPreferencesError.persistenceFailed.errorDescription
            }
        }
        emitChange()
    }

    private func cancelAllInFlightWorkAndAdvanceGeneration() {
        sessionGeneration &+= 1
        activeLibraryRefreshTask?.cancel()
        activeLibraryRefreshTask = nil
        isLoadingLibraries = false

        for task in activeFavoriteTasks.values {
            task.cancel()
        }
        activeFavoriteTasks.removeAll()
        pendingFavoriteKeys.removeAll()
        favoriteConfirmedAt.removeAll()
        favoriteBaselineOverrides.removeAll()
    }

    private func emitChange(_ favoriteChange: LibraryPreferencesSnapshot.FavoriteChange? = nil) {
        revision = UUID()
        var change = snapshot
        change.favoriteChange = favoriteChange
        onChange?(change)
    }
}

private extension LibraryFavoriteTargetKind {
    var syncItemType: LibrarySyncItemType {
        switch self {
        case .song: .tracks
        case .album: .albums
        case .artist: .artists
        case .playlist: .playlists
        }
    }
}
