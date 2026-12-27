import Foundation
import Observation
import ToccataCore

/// App-level `@MainActor @Observable` controller for Jellyfin favorites synchronization,
/// multi-library enable/disable toggles, hide-empty-playlists / hide-artists-without-albums
/// settings, and ignored/restored track management.
///
/// Backed by `ToccataCore.LibraryPreferencesCoordinator` so all state transitions,
/// persistence isolation, pagination checks, and stale-callback guards are directly
/// covered by `ToccataCoreTests`.
@MainActor @Observable
final class LibraryPreferencesController {

    // MARK: - Backing Coordinator

    let coordinator: LibraryPreferencesCoordinator

    // MARK: - Initialization

    init(
        client: JellyfinClient,
        store: any LibraryPreferencesStoring = FileLibraryPreferencesStore(),
        membershipPageSize: Int = 500,
        now: @escaping @Sendable () -> Date = Date.init
    ) {
        self.coordinator = LibraryPreferencesCoordinator(
            client: client,
            store: store,
            membershipPageSize: membershipPageSize,
            now: now
        )
    }

    // MARK: - Observable State

    var activeSession: JellyfinSession? { coordinator.activeSession }
    var activeScope: AccountScope? { coordinator.activeScope }
    var activeLibraryScope: LibraryScope? { coordinator.activeLibraryScope }
    var hasActiveSession: Bool { coordinator.hasActiveSession }

    var preferences: LibraryPreferences { coordinator.preferences }
    var membership: LibraryMembershipSnapshot { coordinator.membership }
    var favoritesOverlay: LibraryFavoritesOverlay { coordinator.favoritesOverlay }

    var libraries: [JellyfinMusicLibrary] { coordinator.libraries }
    var disabledLibraryIDs: Set<String> { coordinator.disabledLibraryIDs }
    var ignoredTracks: [IgnoredTrackRecord] { coordinator.ignoredTracks }
    var ignoredSongIDs: Set<Song.ID> { coordinator.ignoredSongIDs }

    var isLoadingLibraries: Bool { coordinator.isLoadingLibraries }
    var pendingFavoriteKeys: Set<LibraryFavoriteKey> { coordinator.pendingFavoriteKeys }
    var lastErrorMessage: String? { coordinator.lastErrorMessage }
    var lastLibraryRefreshError: String? { coordinator.lastLibraryRefreshError }
    var preferencesRevision: UUID { coordinator.revision }

    var allLibrariesDisabled: Bool {
        !libraries.isEmpty && libraries.allSatisfy { !isLibraryEnabled($0.id) }
    }

    var visibilityFilter: LibraryVisibilityFilter { coordinator.visibilityFilter }
    var snapshot: LibraryPreferencesSnapshot { coordinator.snapshot }

    /// Invoked on the main actor whenever preferences, membership, or favorites change.
    var onChange: (@MainActor (LibraryPreferencesSnapshot) -> Void)? {
        get { coordinator.onChange }
        set { coordinator.onChange = newValue }
    }

    // MARK: - Bindable Form Preferences

    var hideEmptyPlaylists: Bool {
        get { coordinator.hideEmptyPlaylists }
        set { coordinator.hideEmptyPlaylists = newValue }
    }

    var hideArtistsWithoutAlbums: Bool {
        get { coordinator.hideArtistsWithoutAlbums }
        set { coordinator.hideArtistsWithoutAlbums = newValue }
    }

    // MARK: - Session & Catalog Lifecycle

    func activateOfflineScope(_ scope: AccountScope) {
        coordinator.activateOfflineScope(scope)
    }

    func handleSessionActivated(
        _ session: JellyfinSession,
        refreshLibraries: Bool = true
    ) async {
        await coordinator.handleSessionActivated(session, refreshLibraries: refreshLibraries)
    }

    func handleSessionRestored(
        _ session: JellyfinSession,
        refreshLibraries: Bool = true
    ) async {
        await coordinator.handleSessionRestored(session, refreshLibraries: refreshLibraries)
    }

    func updateSessionAddress(_ session: JellyfinSession) {
        coordinator.updateSessionAddress(session)
    }

    func handleSignOut(clearPersistedData: Bool = true) async {
        await coordinator.handleSignOut(clearPersistedData: clearPersistedData)
    }

    func reconcileWithFreshCatalog(
        _ catalog: PlaybackCatalog,
        refreshStartedAt: Date? = nil,
        refreshedTypes: Set<LibrarySyncItemType> = []
    ) {
        coordinator.reconcileWithFreshCatalog(
            catalog,
            refreshStartedAt: refreshStartedAt,
            refreshedTypes: refreshedTypes
        )
    }

    // MARK: - Music Libraries

    @discardableResult
    func refreshMusicLibraries() async -> Bool {
        await coordinator.refreshMusicLibraries()
    }

    func cancelLibraryRefresh() {
        coordinator.cancelLibraryRefresh()
    }

    func isLibraryEnabled(_ libraryID: String) -> Bool {
        coordinator.isLibraryEnabled(libraryID)
    }

    func setLibrary(_ libraryID: String, enabled: Bool) {
        coordinator.setLibrary(libraryID, enabled: enabled)
    }

    func enableAllLibraries() {
        coordinator.enableAllLibraries()
    }

    func trackCount(for libraryID: String) -> Int? {
        membership.trackCount(for: libraryID)
    }

    // MARK: - Ignored Tracks

    func isSongIgnored(_ song: Song) -> Bool {
        coordinator.isSongIgnored(song)
    }

    func isSongIgnored(_ songID: Song.ID) -> Bool {
        coordinator.isSongIgnored(songID)
    }

    func ignoreTrack(_ song: Song) {
        coordinator.ignoreTrack(song)
    }

    func ignoreTrack(_ track: JellyfinTrack) {
        coordinator.ignoreTrack(track)
    }

    func ignoreTrack(_ record: IgnoredTrackRecord) {
        coordinator.ignoreTrack(record)
    }

    @discardableResult
    func restoreTrack(_ songID: Song.ID) -> Bool {
        coordinator.restoreTrack(songID)
    }

    @discardableResult
    func restoreAllIgnoredTracks() -> Int {
        coordinator.restoreAllIgnoredTracks()
    }

    // MARK: - Favorites Synchronization

    func isPendingFavorite(_ target: LibraryFavoriteTarget) -> Bool {
        coordinator.isPendingFavorite(target)
    }

    func isFavorite(_ song: Song, metadata: BrowseMetadataSnapshot) -> Bool {
        coordinator.isFavorite(song, metadata: metadata)
    }

    func isFavorite(_ album: Album, metadata: BrowseMetadataSnapshot) -> Bool {
        coordinator.isFavorite(album, metadata: metadata)
    }

    func isFavorite(artist: SyncedArtist) -> Bool {
        coordinator.isFavorite(artist: artist)
    }

    func isFavorite(artistNamed name: String, metadata: BrowseMetadataSnapshot) -> Bool {
        coordinator.isFavorite(artistNamed: name, metadata: metadata)
    }

    func isFavorite(_ playlist: Playlist, metadata: BrowseMetadataSnapshot) -> Bool {
        coordinator.isFavorite(playlist, metadata: metadata)
    }

    @discardableResult
    func setFavorite(_ isFavorite: Bool, for target: LibraryFavoriteTarget) async -> Bool {
        await coordinator.setFavorite(isFavorite, for: target)
    }

    func setFavoriteAndConfirm(
        _ isFavorite: Bool,
        for target: LibraryFavoriteTarget
    ) async -> LibraryFavoriteSyncResult? {
        await coordinator.setFavoriteAndConfirm(isFavorite, for: target)
    }

    @discardableResult
    func toggleFavorite(_ song: Song, currentlyFavorite: Bool) async -> Bool {
        await coordinator.toggleFavorite(song, currentlyFavorite: currentlyFavorite)
    }

    @discardableResult
    func toggleFavorite(_ album: Album, currentlyFavorite: Bool) async -> Bool {
        await coordinator.toggleFavorite(album, currentlyFavorite: currentlyFavorite)
    }

    @discardableResult
    func toggleFavorite(_ album: SyncedAlbum, currentlyFavorite: Bool) async -> Bool {
        await coordinator.toggleFavorite(album, currentlyFavorite: currentlyFavorite)
    }

    @discardableResult
    func toggleFavorite(artist: SyncedArtist, currentlyFavorite: Bool) async -> Bool {
        await coordinator.toggleFavorite(artist: artist, currentlyFavorite: currentlyFavorite)
    }

    @discardableResult
    func toggleFavorite(artistID: String, artistName: String? = nil, currentlyFavorite: Bool) async -> Bool {
        await coordinator.toggleFavorite(
            artistID: artistID,
            artistName: artistName,
            currentlyFavorite: currentlyFavorite
        )
    }

    @discardableResult
    func toggleFavorite(_ playlist: Playlist, currentlyFavorite: Bool) async -> Bool {
        await coordinator.toggleFavorite(playlist, currentlyFavorite: currentlyFavorite)
    }

    @discardableResult
    func toggleFavorite(_ playlist: SyncedPlaylist, currentlyFavorite: Bool) async -> Bool {
        await coordinator.toggleFavorite(playlist, currentlyFavorite: currentlyFavorite)
    }

    // MARK: - Projection & Visibility Helpers

    func excludedLibrarySongIDs(catalog: PlaybackCatalog? = nil) -> Set<Song.ID> {
        coordinator.excludedLibrarySongIDs(catalog: catalog)
    }

    func excludedSongIDs(catalog: PlaybackCatalog? = nil) -> Set<Song.ID> {
        coordinator.excludedSongIDs(catalog: catalog)
    }

    func project(catalog: PlaybackCatalog) -> LibraryVisibilityProjection {
        coordinator.project(catalog: catalog)
    }

    func applyFavorites(to metadata: BrowseMetadataSnapshot) -> BrowseMetadataSnapshot {
        coordinator.applyFavorites(to: metadata)
    }

    func dismissError() {
        coordinator.dismissError()
    }
}
