import Foundation
import Observation
import SwiftUI
import ToccataCore

/// App-level observable coordinator for paginated Jellyfin library sync, local SQLite cache
/// access, foreground screen-awake behavior, startup sync, manual refresh, and system-scheduled
/// background refresh.
@MainActor @Observable
final class LibrarySyncController {
    private enum PreferenceKey {
        static let syncOnStartup = "toccata.librarySync.syncOnStartup"
        static let backgroundRefreshEnabled = "toccata.librarySync.backgroundRefreshEnabled"
    }

    // MARK: - Observable State

    private(set) var activeSession: JellyfinSession?
    private(set) var activeScope: LibraryScope?
    private(set) var activeTrigger: LibrarySyncTrigger?
    private(set) var isKeepingScreenAwake = false
    private(set) var progress: LibrarySyncProgress?
    private(set) var lastReport: LibrarySyncReport?
    private(set) var lastCompletedSyncDate: Date?
    private(set) var typeMetadata: [LibrarySyncItemType: LibrarySyncTypeMetadata] = [:]
    private(set) var failures: [LibrarySyncFailure] = []
    private(set) var counts: LibraryCounts = .empty
    @ObservationIgnored private var cachedSnapshot: LibraryCatalogSnapshot?
    private(set) var libraryRevision = UUID()
    @ObservationIgnored var onReport: ((LibrarySyncReport) -> Void)?
    @ObservationIgnored var onCatalogLoaded: ((LibraryScope, PlaybackCatalog, LibrarySyncReport?) -> Void)?
    private(set) var cachedAlbums: [SyncedAlbum] = []
    private(set) var cachedArtists: [SyncedArtist] = []
    private(set) var cachedPlaylists: [SyncedPlaylist] = []
    private(set) var isRefreshingCollections = false
    private(set) var collectionRefreshFailed = false
    private(set) var storageErrorMessage: String?

    var syncOnStartup: Bool {
        didSet {
            preferencesStore.set(syncOnStartup, forKey: PreferenceKey.syncOnStartup)
        }
    }

    var backgroundRefreshEnabled: Bool {
        didSet {
            preferencesStore.set(backgroundRefreshEnabled, forKey: PreferenceKey.backgroundRefreshEnabled)
            if backgroundRefreshEnabled {
                scheduleBackgroundRefreshIfNeeded()
            } else {
                backgroundScheduler.cancelScheduledRefresh()
            }
        }
    }

    // MARK: - Derived Properties

    var hasActiveSession: Bool { activeSession != nil }
    var hasLocalLibrary: Bool { !counts.isEmpty }
    var hasSyncFailures: Bool { collectionRefreshFailed || !failures.isEmpty }
    var isSyncing: Bool { activeTrigger != nil }

    var showsHomeProgress: Bool {
        guard let activeTrigger else { return false }
        return activeTrigger == .initial || activeTrigger == .manualHome || counts.tracks == 0
    }

    var progressFraction: Double? {
        isRefreshingCollections ? nil : progress?.fractionCompleted
    }

    var statusSummary: String {
        if isRefreshingCollections {
            return String(localized: "Syncing Collections…")
        }
        if isSyncing {
            guard let progress else { return String(localized: "Starting sync…") }
            return progress.activeType == nil ? String(localized: "Finishing library sync…") : progress.statusSummary
        }
        if hasSyncFailures {
            let names = (failures.map(\.itemType.displayName) + (collectionRefreshFailed ? [String(localized: "Collections")] : []))
                .joined(separator: ", ")
            return String(localized: "Sync incomplete (\(names))")
        }
        if let lastCompletedSyncDate {
            return String(localized: "Updated \(lastCompletedSyncDate.formatted(date: .abbreviated, time: .shortened))")
        }
        if activeSession == nil {
            return String(localized: "Not connected")
        }
        return hasLocalLibrary ? String(localized: "Cached locally") : String(localized: "Not synced yet")
    }

    // MARK: - Dependencies

    @ObservationIgnored let client: JellyfinClient
    @ObservationIgnored let store: LocalLibraryStore
    @ObservationIgnored let engine: LibrarySyncEngine
    @ObservationIgnored private let preferencesStore: UserDefaults
    @ObservationIgnored private let screenAwakeController: any ScreenAwakeControlling
    @ObservationIgnored private let backgroundScheduler: any LibraryBackgroundRefreshScheduling
    @ObservationIgnored private let backgroundRefreshInterval: TimeInterval
    @ObservationIgnored private var activeSyncTask: Task<LibrarySyncReport?, Never>?
    @ObservationIgnored private var editRevision = UUID()
    @ObservationIgnored private var pendingEditTypes: Set<LibrarySyncItemType> = []
    @ObservationIgnored private var editRefreshTask: Task<Void, Never>?
    @ObservationIgnored private var sessionGeneration = UUID()
    @ObservationIgnored private var addressGeneration = UUID()
    @ObservationIgnored private var cacheLoadID = UUID()
    @ObservationIgnored private var signOutCleanup: (id: UUID, task: Task<Void, Never>)?
    @ObservationIgnored private var isInForeground = true

    // MARK: - Initialization

    convenience init(client: JellyfinClient) {
        self.init(
            client: client,
            store: nil,
            preferencesStore: .standard,
            screenAwakeController: PlatformScreenAwakeController(),
            backgroundScheduler: SystemLibraryBackgroundRefreshScheduler.shared,
            configuration: LibrarySyncConfiguration(),
            backgroundRefreshInterval: SystemLibraryBackgroundRefreshScheduler.defaultRefreshInterval
        )
    }

    init(
        client: JellyfinClient,
        store: LocalLibraryStore? = nil,
        preferencesStore: UserDefaults = .standard,
        screenAwakeController: (any ScreenAwakeControlling)? = nil,
        backgroundScheduler: (any LibraryBackgroundRefreshScheduling)? = nil,
        configuration: LibrarySyncConfiguration = LibrarySyncConfiguration(),
        backgroundRefreshInterval: TimeInterval = SystemLibraryBackgroundRefreshScheduler.defaultRefreshInterval
    ) {
        self.client = client
        self.preferencesStore = preferencesStore
        self.screenAwakeController = screenAwakeController ?? PlatformScreenAwakeController()
        self.backgroundScheduler = backgroundScheduler ?? SystemLibraryBackgroundRefreshScheduler.shared
        self.backgroundRefreshInterval = backgroundRefreshInterval

        let defaultSyncOnStartup = preferencesStore.object(forKey: PreferenceKey.syncOnStartup) as? Bool ?? true
        let defaultBackgroundRefresh = preferencesStore.object(forKey: PreferenceKey.backgroundRefreshEnabled) as? Bool ?? true
        self.syncOnStartup = defaultSyncOnStartup
        self.backgroundRefreshEnabled = defaultBackgroundRefresh

        if let store {
            self.store = store
        } else {
            do {
                let dbURL = try LocalLibraryStore.defaultDatabaseURL()
                self.store = try LocalLibraryStore(databaseURL: dbURL)
            } catch {
                // Fall back to an in-memory database so launch never crashes; record sanitized error.
                self.storageErrorMessage = String(localized: "Local library database could not be opened on disk; using temporary memory cache.")
                self.store = (try? LocalLibraryStore.inMemory()) ?? {
                    preconditionFailure("Unable to initialize in-memory SQLite library store.")
                }()
            }
        }
        self.engine = LibrarySyncEngine(client: client, store: self.store, configuration: configuration)
    }

    // MARK: - Session & Lifecycle Integration

    private var startupTrigger: LibrarySyncTrigger? {
        engine.configuration.startupTrigger(counts: counts, metadata: typeMetadata, syncOnStartup: syncOnStartup)
    }

    /// A background launch leaves the refresh to the system task that owns its cancellation.
    func handleSessionActivated(
        _ session: JellyfinSession,
        triggerSync: Bool = true
    ) async {
        guard let generation = await activateSession(session), sessionGeneration == generation,
              activeSession != nil, triggerSync, let trigger = startupTrigger else { return }
        _ = await refresh(trigger: trigger)
    }

    /// Expose the local snapshot without starting a refresh or trusting a saved token.
    func loadOfflineLibrary(_ scope: LibraryScope) async {
        guard !Task.isCancelled else { return }
        let generation = beginSessionTransition(to: scope)
        await signOutCleanup?.task.value
        _ = await activeSyncTask?.value
        guard !Task.isCancelled, sessionGeneration == generation else { return }
        await reloadCachedLibrary()
    }

    /// Restores a previously persisted Jellyfin session on app startup.
    ///
    /// Load the account's SQLite snapshot before deciding whether it needs refreshing.
    func handleSessionRestored(_ session: JellyfinSession) async {
        guard let generation = await activateSession(session), sessionGeneration == generation,
              activeSession != nil, let trigger = startupTrigger else { return }
        if trigger == .initial {
            _ = await refresh(trigger: .initial)
        } else {
            // Siri and Shortcuts can use the restored catalog immediately.
            // Only a first import needs to hold up account activation.
            let address = addressGeneration
            Task { [weak self] in
                guard let self, self.sessionGeneration == generation,
                      self.addressGeneration == address, self.activeSession != nil,
                      self.syncOnStartup else { return }
                _ = await self.refresh(trigger: trigger)
            }
        }
    }

    private func activateSession(_ session: JellyfinSession) async -> UUID? {
        guard !Task.isCancelled else { return nil }
        let generation = beginSessionTransition(to: LibraryScope(session: session))
        await signOutCleanup?.task.value
        _ = await activeSyncTask?.value
        guard !Task.isCancelled, sessionGeneration == generation else { return nil }
        activeSession = session
        await reloadCachedLibrary()
        guard !Task.isCancelled, sessionGeneration == generation else { return nil }
        scheduleBackgroundRefreshIfNeeded()
        return generation
    }

    private func beginSessionTransition(to scope: LibraryScope?) -> UUID {
        sessionGeneration = UUID()
        editRefreshTask?.cancel()
        editRefreshTask = nil
        pendingEditTypes.removeAll()
        activeSession = nil
        cancelSync()
        backgroundScheduler.cancelScheduledRefresh()
        if activeScope != scope || scope == nil {
            resetInMemoryCache()
        }
        activeScope = scope
        return sessionGeneration
    }

    /// Updates the active session after an alternate address switch for the same Jellyfin server.
    ///
    /// Preserves the local SQLite library and in-memory cache when `(serverID, userID)` is unchanged.
    func updateSessionAddress(_ session: JellyfinSession) {
        let newScope = LibraryScope(session: session)
        guard activeScope == newScope, let previous = activeSession, previous != session else { return }
        addressGeneration = UUID()
        cancelSync()
        activeSession = session
        scheduleBackgroundRefreshIfNeeded()
    }

    /// Coordinates screen-awake release and background refresh scheduling with SwiftUI `ScenePhase`.
    func handleScenePhaseChange(_ phase: ScenePhase) {
        switch phase {
        case .active:
            isInForeground = true
            if activeSyncTask?.isCancelled == false && activeTrigger?.keepsDisplayAwake == true {
                acquireScreenAwake()
            }
        case .inactive:
            break
        case .background:
            isInForeground = false
            releaseScreenAwake()
            scheduleBackgroundRefreshIfNeeded()
        @unknown default:
            break
        }
    }

    /// Stops any active sync, cancels scheduled background refresh, clears the signed-out
    /// account's local library cache (by default), and resets observable state.
    func handleSignOut(clearCachedLibrary: Bool = true) async {
        let scopeToClear = activeScope
        let generation = beginSessionTransition(to: nil)
        let previousCleanup = signOutCleanup?.task
        let departingSync = activeSyncTask
        let cleanup = Task { @MainActor [weak self] in
            await previousCleanup?.value
            _ = await departingSync?.value
            guard clearCachedLibrary, let scopeToClear, let self else { return }
            do {
                try await self.store.clearScope(scopeToClear)
            } catch {
                guard self.sessionGeneration == generation else { return }
                self.storageErrorMessage = String(localized: "Could not clear cached library records during sign-out.")
            }
        }
        signOutCleanup = (generation, cleanup)
        await cleanup.value
        if signOutCleanup?.id == generation { signOutCleanup = nil }
    }

    // MARK: - Sync Triggers & Cancellation

    @discardableResult
    func refresh(
        trigger: LibrarySyncTrigger = .manualHome,
        itemTypes: [LibrarySyncItemType]? = nil
    ) async -> LibrarySyncReport? {
        let generation = sessionGeneration
        let requested = Set(itemTypes.flatMap { $0.isEmpty ? nil : $0 } ?? engine.configuration.itemTypes)
        while let existingTask = activeSyncTask {
            guard activeSession != nil, !Task.isCancelled else { return nil }
            let wasCancelling = existingTask.isCancelled
            let report = await existingTask.value
            guard !Task.isCancelled, sessionGeneration == generation else { return nil }
            if !wasCancelling, let report, requested.isSubset(of: report.orderedTypes) { return report }
        }
        guard let session = activeSession, !Task.isCancelled else { return nil }

        let addressGeneration = self.addressGeneration
        let requestedScope = LibraryScope(session: session)
        // Only consume edits that predate this scan. Later edits need another pass.
        let edits = pendingEditTypes.intersection(requested)
        pendingEditTypes.subtract(edits)
        activeTrigger = trigger
        if trigger.keepsDisplayAwake && isInForeground {
            acquireScreenAwake()
        }

        let engine = self.engine
        let task = Task<LibrarySyncReport?, Never> { @MainActor [weak self] in
            let report = await engine.sync(
                session: session,
                trigger: trigger,
                itemTypes: itemTypes,
                onProgress: { [weak self] snapshot in
                    await MainActor.run {
                        guard let self, self.sessionGeneration == generation,
                              self.addressGeneration == addressGeneration, !Task.isCancelled else { return }
                        self.progress = snapshot
                    }
                }
            )

            guard let self else { return report }
            var completedEdits: Set<LibrarySyncItemType> = []
            defer {
                if self.sessionGeneration == generation {
                    self.pendingEditTypes.formUnion(edits.subtracting(completedEdits))
                }
                self.activeSyncTask = nil
                self.progress = nil
                self.activeTrigger = nil
                self.releaseScreenAwake()
            }

            guard self.sessionGeneration == generation, self.addressGeneration == addressGeneration else { return nil }

            if report.completedTypes.contains(.albums), !Task.isCancelled {
                self.isRefreshingCollections = true
                defer { self.isRefreshingCollections = false }
                do {
                    let sets = try await self.client.fetchAlbumCollections(session: session)
                    try Task.checkCancellation()
                    try await self.store.replaceAlbumCollections(sets, scope: requestedScope)
                    if self.sessionGeneration == generation, self.addressGeneration == addressGeneration, !Task.isCancelled {
                        self.collectionRefreshFailed = false
                    }
                } catch {
                    // A partial scan must leave the last usable membership available offline.
                    if self.sessionGeneration == generation, self.addressGeneration == addressGeneration, !Task.isCancelled {
                        self.collectionRefreshFailed = true
                    }
                }
            }
            guard self.sessionGeneration == generation, self.addressGeneration == addressGeneration else { return nil }
            let finalReport = Task.isCancelled ? report.markingCancelled() : report
            self.lastReport = finalReport
            let visited = Set(report.completedTypes + report.failedTypes)
            self.failures.removeAll { visited.contains($0.itemType) }
            self.failures.append(contentsOf: report.failures.filter { $0.code != .cancelled })
            self.onReport?(finalReport)
            await self.reloadCachedLibrary(after: finalReport)
            guard self.sessionGeneration == generation, self.addressGeneration == addressGeneration else { return nil }
            if finalReport.outcome != .cancelled {
                completedEdits = Set(finalReport.completedTypes)
                if self.collectionRefreshFailed { completedEdits.remove(.albums) }
            }
            self.scheduleBackgroundRefreshIfNeeded()
            return finalReport
        }

        activeSyncTask = task
        // A sidebar switch can tear down Home while its pull-to-refresh awaits this task.
        // Session changes and explicit cancellation still stop the underlying scan.
        if trigger == .manualHome { return await task.value }
        // A caller can cancel only the refresh that it started, including
        // when a system background request expires while awaiting its result.
        return await withTaskCancellationHandler {
            await task.value
        } onCancel: {
            task.cancel()
        }
    }

    @discardableResult
    func retryFailedTypes(trigger: LibrarySyncTrigger = .manualSettings) async -> LibrarySyncReport? {
        var failedTypes = failures.map(\.itemType)
        if collectionRefreshFailed, !failedTypes.contains(.albums) { failedTypes.append(.albums) }
        guard !failedTypes.isEmpty else {
            return await refresh(trigger: trigger)
        }
        return await refresh(trigger: trigger, itemTypes: failedTypes)
    }

    func cancelSync() {
        activeSyncTask?.cancel()
        releaseScreenAwake()
    }

    func dismissFailures() {
        failures = []
        collectionRefreshFailed = false
    }

    /// Executes a system-scheduled background refresh and cancels cleanly if the system expires the task.
    func performBackgroundRefresh() async -> Bool {
        guard backgroundRefreshEnabled, activeSession != nil, !Task.isCancelled else {
            return false
        }
        // Re-schedule the next window before running so expiration cannot drop future refreshes.
        scheduleBackgroundRefreshIfNeeded()

        guard !isSyncing, let report = await refresh(trigger: .backgroundRefresh) else { return false }
        return !Task.isCancelled && report.outcome == .succeeded && !collectionRefreshFailed
    }

    func scheduleBackgroundRefreshIfNeeded() {
        guard backgroundRefreshEnabled, activeSession != nil else {
            backgroundScheduler.cancelScheduledRefresh()
            return
        }
        backgroundScheduler.scheduleNextRefresh(earliestAfter: backgroundRefreshInterval)
    }

    // MARK: - Cached Library Queries & Paged Search

    /// Return to the editor immediately. An in-flight scan may already have read the
    /// edited item, so collect affected types until that scan has finished.
    func scheduleRefreshAfterEdit(_ type: LibrarySyncItemType) {
        guard activeSession != nil else { return }
        editRevision = UUID()
        pendingEditTypes.insert(type)
        guard editRefreshTask == nil else { return }
        let generation = sessionGeneration
        editRefreshTask = Task { [weak self] in
            guard let self else { return }
            defer {
                if sessionGeneration == generation { editRefreshTask = nil }
            }
            while !Task.isCancelled, generation == sessionGeneration, !pendingEditTypes.isEmpty {
                if let running = activeSyncTask {
                    _ = await running.value
                    continue
                }
                let types = LibrarySyncItemType.allCases.filter { pendingEditTypes.contains($0) }
                let address = addressGeneration
                let revision = editRevision
                let report = await refresh(trigger: .manualSettings, itemTypes: types)
                if address != addressGeneration || revision != editRevision { continue }
                // Leave failed edits pending for the next refresh without a tight retry loop.
                guard report?.outcome == .succeeded,
                      !types.contains(.albums) || !collectionRefreshFailed else { return }
            }
        }
    }

    func reloadCachedLibrary(after report: LibrarySyncReport? = nil) async {
        guard let scope = activeScope else {
            resetInMemoryCache()
            return
        }
        let generation = sessionGeneration
        let loadID = UUID()
        cacheLoadID = loadID
        do {
            let loaded = try await store.loadCatalog(scope: scope, reusing: cachedSnapshot)
            guard sessionGeneration == generation, cacheLoadID == loadID else { return }
            counts = loaded.counts
            typeMetadata = loaded.metadata
            if cachedSnapshot?.catalog.revision != loaded.catalog.revision {
                libraryRevision = loaded.catalog.revision
                cachedAlbums = loaded.albums
                cachedArtists = loaded.artists
                cachedPlaylists = loaded.playlists
            }
            cachedSnapshot = loaded
            lastCompletedSyncDate = loaded.metadata.values.compactMap(\.lastCompletedAt).max()
            storageErrorMessage = nil
            // Even unchanged scans may confirm pending favorite edits.
            onCatalogLoaded?(scope, loaded.catalog, report)
        } catch {
            guard sessionGeneration == generation, cacheLoadID == loadID else { return }
            storageErrorMessage = String(localized: "Could not read cached library from local storage.")
        }
    }

    func fetchCachedTracks(limit: Int? = nil, offset: Int = 0) async -> [JellyfinTrack] {
        await readCache { try await store.fetchTracks(scope: $0, limit: limit, offset: offset) } ?? []
    }

    func fetchCachedTracksPage(limit: Int = 200, offset: Int = 0) async -> LibraryTrackPage {
        await readCache { try await store.fetchTracksPage(scope: $0, limit: limit, offset: offset) }
            ?? LibraryTrackPage(tracks: [], totalCount: 0, offset: offset, limit: limit)
    }

    func fetchCachedTracks(forAlbumID albumID: String) async -> [JellyfinTrack] {
        await readCache { try await store.fetchTracks(scope: $0, albumID: albumID) } ?? []
    }

    func fetchCachedTracks(forPlaylistID playlistID: String) async -> [JellyfinTrack] {
        await readCache { try await store.fetchTracks(scope: $0, playlistID: playlistID) } ?? []
    }

    func searchCachedTracks(_ query: String, limit: Int = 100, offset: Int = 0) async -> LibraryTrackPage {
        await readCache { try await store.searchTracks(scope: $0, query: query, limit: limit, offset: offset) }
            ?? LibraryTrackPage(tracks: [], totalCount: 0, offset: offset, limit: limit)
    }

    func searchLibrary(_ query: String, limitPerType: Int = 50, trackOffset: Int = 0) async -> LibrarySearchResults {
        await readCache {
            try await store.searchLibrary(scope: $0, query: query, limitPerType: limitPerType, trackOffset: trackOffset)
        } ?? .empty(query: query)
    }

    private func readCache<Value>(_ query: (LibraryScope) async throws -> Value) async -> Value? {
        guard let scope = activeScope, signOutCleanup == nil else { return nil }
        let generation = sessionGeneration
        let result = try? await query(scope)
        guard sessionGeneration == generation, !Task.isCancelled else { return nil }
        return result
    }

    // MARK: - Sanitized Diagnostics

    /// Returns a redacted, diagnostics-safe status report with no server URLs, usernames, or tokens.
    func sanitizedDiagnosticsSummary() -> String {
        var lines: [String] = [
            "Library Sync Status: \(statusSummary)",
            "Schema Version: \(LocalLibraryStore.currentSchemaVersion)",
            "Sync on Startup: \(syncOnStartup ? "Enabled" : "Disabled")",
            "Background Refresh: \(backgroundRefreshEnabled ? "Enabled" : "Disabled")",
            "Cached Items: \(counts.tracks) tracks, \(counts.albums) albums, \(counts.artists) artists, \(counts.playlists) playlists"
        ]
        if let outcome = lastReport?.outcome {
            lines.append("Last Run Outcome: \(outcome.rawValue)")
        }
        for itemType in LibrarySyncItemType.allCases {
            if let meta = typeMetadata[itemType] {
                let completed = meta.lastCompletedAt.map { $0.ISO8601Format() } ?? "never"
                let err = meta.lastErrorCode ?? "none"
                lines.append("  \(itemType.displayName): count=\(meta.lastItemCount), lastCompleted=\(completed), lastError=\(err)")
            }
        }
        if !failures.isEmpty {
            lines.append("Active Failures:")
            for failure in failures {
                lines.append("  - \(failure.description)")
            }
        }
        if let storageErrorMessage {
            lines.append("Storage Warning: \(storageErrorMessage)")
        }
        return lines.joined(separator: "\n")
    }

    // MARK: - Private Helpers

    private func resetInMemoryCache() {
        progress = nil
        lastReport = nil
        lastCompletedSyncDate = nil
        typeMetadata = [:]
        failures = []
        counts = .empty
        cachedSnapshot = nil
        libraryRevision = UUID()
        cachedAlbums = []
        cachedArtists = []
        cachedPlaylists = []
        collectionRefreshFailed = false
        storageErrorMessage = nil
    }

    private func acquireScreenAwake() {
        screenAwakeController.beginKeepingAwake(reason: "Synchronizing Jellyfin music library")
        isKeepingScreenAwake = screenAwakeController.isKeepingAwake
    }

    private func releaseScreenAwake() {
        screenAwakeController.endKeepingAwake()
        isKeepingScreenAwake = screenAwakeController.isKeepingAwake
    }
}


private extension LibrarySyncReport {
    func markingCancelled() -> Self {
        guard outcome != .cancelled else { return self }
        return Self(
            scope: scope,
            trigger: trigger,
            outcome: .cancelled,
            startedAt: startedAt,
            finishedAt: Date(),
            typeStates: typeStates,
            orderedTypes: orderedTypes,
            failures: failures,
            countsAfterSync: countsAfterSync
        )
    }
}
