import AVFAudio
import Foundation
import Network
import SwiftUI
import ToccataCore

struct ImportedLocalAudio: Identifiable, Hashable {
    let id: String
    let title: String
    let url: URL
    let duration: Double
}

@MainActor @Observable
final class MusicModel: CarPlayPlaybackBackend {
    static let shared = MusicModel()

    private enum RealPlaybackSource: Sendable {
        case localFile(url: URL, expectedDuration: Double?)
        case jellyfin(JellyfinTrack)

        var normalizationGainDB: Double? {
            guard case .jellyfin(let track) = self else { return nil }
            return track.normalizationGainDB
        }
    }

    private(set) var library = Library(albums: [], playlists: [])
    var featured: Album?
    private let instantMixCoordinator = HomeInstantMixCoordinator()
    private var instantMixTask: Task<Void, Never>?
    var isLoadingInstantMix: Bool { instantMixTask != nil }
    var canStartInstantMix: Bool { jellyfinSession != nil && !isOffline && !signingOut }
    private(set) var recentlyPlayed: [Album] = []
    private(set) var recentSources: [RecentPlaybackSource] = []
    private(set) var recentSearches: [String] = []
    private(set) var albumCollections: [LibraryAlbumCollection] = []
    private var librarySongIDs: Set<Song.ID> = []
    private(set) var ignoredSongIDs: Set<Song.ID> = []
    private(set) var excludedLibrarySongIDs: Set<Song.ID> = []
    var eligibleSongIDs: Set<Song.ID> {
        librarySongIDs
    }
    var canShuffleLibrary: Bool {
        isOffline ? !librarySongIDs.isDisjoint(with: downloadedSongIDs) : !librarySongIDs.isEmpty
    }
    var shuffleLibrarySongs: [Song] {
        isOffline ? library.songs.filter { downloadedSongIDs.contains($0.id) } : library.songs
    }
    var carPlayLibraryRevision: UUID? { libraryRevision }
    var carPlayOfflineSongIDs: Set<Song.ID>? { isOffline ? downloadedSongIDs : nil }

    func isCarPlayFavorite(_ song: Song) -> Bool { favorites.contains(song.id) }

    func carPlayFavoriteAction(for song: Song) -> (@MainActor () -> Void)? {
        guard !signingOut, favoriteState(for: song).isToggleable else { return nil }
        return { [weak self] in self?.toggleFavorite(song) }
    }

    private let artworkRefresh = OfflineArtworkRefresh()
    private(set) var downloadedSongIDs: Set<Song.ID> = []
    let downloadTransfers: DownloadTransferController
    let lyricsService: LyricsService
    @ObservationIgnored private var lyricsPrefetch: Task<Void, Never>?
    @ObservationIgnored private var lyricsPrefetchSession: JellyfinSession?
    @ObservationIgnored private var prefetchedDownloadIDs: Set<String> = []
    let streamTransport: StreamCachingHTTPTransport
    var streamCache: StreamCacheStore { streamTransport.cache }
    private(set) var favorites: Set<Song.ID> = []
    private(set) var catalog: PlaybackCatalog?

    // Reusable real audio engine and Jellyfin client (in ToccataCore).
    @ObservationIgnored let audioEngine: AudioPlaybackEngine
    @ObservationIgnored let reporting: PlaybackReportingController
    let jellyfinClient: JellyfinClient
    let libraryEditing: LibraryEditingController
    let libraryPreferences: LibraryPreferencesController
    let account: JellyfinAccountController
    let librarySync: LibrarySyncController
    let diagnostics = DiagnosticsModel()
    private let epochTracker = SessionEpochTracker()
    private let accountStorage: AccountStorageIsolator
    private let searchHistory: AccountScopedSearchStore
    private var listenLater = ListenLaterList()
    @ObservationIgnored private var lastPlayedEntry: UUID?
    private let widgetState: WidgetStateStore

    // Audio controls shared across local, direct, and transcoded modes.
    var volume = 0.65 {
        didSet {
            audioEngine.setVolume(Float(volume))
            reporting.handlePlaybackControlsChanged(queue: queue, volume: volume)
        }
    }
    let equalizer: EqualizerSettingsController
    var eqEnabled: Bool { equalizer.eqEnabled }

    let sleepTimer = PlaybackSleepTimer(clock: ContinuousClock())

    // Real audio engine & route status.
    private(set) var engineState: PlaybackEngineSnapshot.State = .idle {
        didSet {
            #if os(iOS)
            downloadTransfers.setAudioPlaying(engineState == .playing)
            #endif
        }
    }
    private(set) var currentDeliveryReport: PlaybackDeliveryReport?
    private(set) var streamRecovery: StreamRecoveryState?
    private(set) var playbackFailure: PlaybackFailureInfo?
    var playbackErrorMessage: String? { playbackFailure?.message }
    private(set) var currentOutputRoute: String = String(localized: "Default")
    private(set) var activeTrackNormalizationGainDB: Double?

    // A session change invalidates pending account work. A verified address change keeps the same scope.
    private(set) var accountGeneration = UUID() {
        didSet { expireQueueUndo() }
    }
    private(set) var libraryRevision = UUID()
    private(set) var browseMetadata = BrowseMetadataSnapshot.empty
    @ObservationIgnored private(set) var albumsByID: [Album.ID: Album] = [:]
    @ObservationIgnored let homeFeedCache = HomeFeedCache()
    var isOffline: Bool { account.offlineLibraryScope != nil }
    var libraryScope: LibraryScope? {
        jellyfinSession.map(LibraryScope.init(session:)) ?? account.offlineLibraryScope
    }
    var jellyfinSession: JellyfinSession? { account.session }
    func listenLaterAlbums(in feed: HomeFeedSnapshot) -> [Album] {
        guard hasCurrentLibrary else { return [] }
        return listenLater.visibleAlbums(in: feed)
    }

    func listenLaterState(for album: Album) -> Bool? {
        guard let scope = libraryScope, !signingOut,
              epochTracker.activeScope == AccountScope(serverID: scope.serverID, userID: scope.userID) else { return nil }
        if listenLater.albumIDs.contains(album.id) { return true }
        guard hasCurrentLibrary, album.songs.contains(where: {
            $0.track.jellyfinID != nil && eligibleSongIDs.contains($0.id)
        }) else { return nil }
        return false
    }

    func setListenLater(_ saved: Bool, for album: Album, generation: UUID) {
        guard generation == accountGeneration, let token = epochTracker.activeToken,
              let isSaved = listenLaterState(for: album), isSaved != saved else { return }

        var updated = listenLater
        if saved { updated.add(album.id) }
        else { updated.remove(album.id) }

        let feedback: LibraryEditingFeedback
        if (try? updated.save(to: accountStorage, token: token)) == true {
            listenLater = updated
            let title = saved ? String(localized: "Added to Listen Later") : String(localized: "Removed from Listen Later")
            feedback = .init(tone: .success, title: title, detail: album.title)
        } else {
            feedback = .init(tone: .error, title: String(localized: "Couldn’t update Listen Later"), detail: album.title)
        }
        libraryEditing.presentFeedback(feedback)
        AccessibilityNotification.Announcement(feedback.title).post()
    }

    private var hasCurrentLibrary: Bool {
        guard let scope = libraryScope, !signingOut else { return false }
        return scope == librarySync.activeScope
    }
    @ObservationIgnored private var restoreTask: Task<Void, Never>?
    @ObservationIgnored private var activationTask: Task<Void, Never>?
    @ObservationIgnored private var restoringInBackground = false
    private(set) var signingOut = false
    private let qualityStore: StreamingQualityStore
    @ObservationIgnored private let networkMonitor = NWPathMonitor()
    @ObservationIgnored private var lostNetworkPath = false
    private(set) var streamingNetwork: StreamingNetworkClass = .wifi
    var streamingSettings: StreamingQualitySettings {
        didSet {
            guard oldValue != streamingSettings else { return }
            qualityStore.save(streamingSettings)
            guard oldValue.effectiveQuality(for: streamingNetwork) != streamingSettings.effectiveQuality(for: streamingNetwork)
                    || oldValue.preferredTranscodeCodec != streamingSettings.preferredTranscodeCodec
                    || oldValue.allowMultichannelDirectPlay != streamingSettings.allowMultichannelDirectPlay else { return }
            refreshStreamingQuality()
        }
    }
    var localFileNotice: String?
    private(set) var importedLocalFiles: [ImportedLocalAudio] = []

    private(set) var queueUndo: PlaybackQueueUndo?
    @ObservationIgnored private var queueUndoExpiry: Task<Void, Never>?
    @ObservationIgnored private var offeringQueueUndo = false
    @ObservationIgnored private var announcedQueueUndoID: UUID?

    private let playback = ObservablePlaybackQueue()
    var hasUserQueue: Bool { playback.hasEntries }
    var isQueuePlaying: Bool { playback.isPlaying }
    var playbackPosition: Double { playback.position }
    var playbackDuration: Double { playback.duration }

    // Queue reads track edits and transport changes. Progress views opt into
    // the 200 ms engine updates through playbackPosition and playbackDuration.
    var queue: PlaybackQueue {
        get { playback.queue }
        set {
            let previous = playback.queue
            playback.queue = newValue
            handleQueueMutation(oldValue: previous, newValue: newValue)
        }
    }

    var favoriteSongs: [Song] { library.songs.filter { favorites.contains($0.id) } }
    var downloadedAlbums: [Album] {
        library.albums.compactMap { $0.selectingSongs(in: downloadedSongIDs) }
    }

    @ObservationIgnored private var sourceRevision: UInt64 = 0
    @ObservationIgnored private var sourcesBySongID: [Song.ID: RealPlaybackSource] = [:] {
        didSet { sourceRevision &+= 1 }
    }
    @ObservationIgnored private var securityScopedURLs: [URL] = []
    @ObservationIgnored private var isSyncingFromEngine = false
    @ObservationIgnored private var applyingSessionAction = false
    @ObservationIgnored private var installingQueue = false
    @ObservationIgnored private var loadedEntry: PlaybackQueue.Entry.ID?
    @ObservationIgnored private let queuePersistence: PlaybackQueuePersistenceCoordinator
    @ObservationIgnored private let queuedFiles: QueuedFileBookmarks
    @ObservationIgnored private var engineEventsTask: Task<Void, Never>?
    @ObservationIgnored private var prepareTrackTask: Task<Void, Never>?
    @ObservationIgnored private var prequeueNextTask: Task<Void, Never>?
    @ObservationIgnored private var audioSession: AudioSessionController?
    @ObservationIgnored private(set) var systemMedia: SystemMediaCoordinator?

    init(
        client: JellyfinClient = JellyfinClient(),
        sessionStore: any JellyfinSessionStore = KeychainJellyfinSessionStore(),
        syncController: LibrarySyncController? = nil,
        widgetStorage: any AccountKeyValueStore = UserDefaultsAccountKeyValueStore(),
        widgetDirectory: URL? = nil,
        queueStorage: any PlaybackQueueStorage = FilePlaybackQueueStorage(directory: FilePlaybackQueueStorage.defaultDirectory()),
        equalizerStore: any EqualizerSettingsPersisting = UserDefaultsEqualizerSettingsStore.shared,
        downloadTransfers: DownloadTransferController? = nil,
        lyricsStore: OfflineLyricsStore = OfflineLyricsStore(),
        streamCache: StreamCacheStore = OfflineStreamCacheLimitOption.makeStore(),
        qualityStore: StreamingQualityStore = .init()
    ) {
        self.qualityStore = qualityStore
        let storage = AccountStorageIsolator(
            rootDirectory: URL.applicationSupportDirectory.appending(path: "Toccata"),
            keyValueStore: widgetStorage,
            epochTracker: epochTracker
        )
        accountStorage = storage
        searchHistory = AccountScopedSearchStore(epochTracker: epochTracker, storageIsolator: storage)
        queuedFiles = QueuedFileBookmarks(storage: widgetStorage)
        streamingSettings = qualityStore.settings
        equalizer = EqualizerSettingsController(store: equalizerStore)
        queuePersistence = PlaybackQueuePersistenceCoordinator(
            store: PlaybackQueueStore(storage: queueStorage, epochTracker: epochTracker)
        )
        jellyfinClient = client
        lyricsService = LyricsService(client: client, store: lyricsStore)
        libraryPreferences = LibraryPreferencesController(client: client)
        libraryEditing = LibraryEditingController(client: client, keyValueStore: widgetStorage)
        reporting = PlaybackReportingController(client: client)
        self.downloadTransfers = downloadTransfers ?? DownloadTransferController(client: client)
        streamTransport = StreamCachingHTTPTransport(upstream: client.transport, cache: streamCache)
        audioEngine = AudioPlaybackEngine(transport: streamTransport)
        account = JellyfinAccountController(client: client, sessionStore: sessionStore, scopeStorage: widgetStorage)
        librarySync = syncController ?? LibrarySyncController(client: client)
        widgetState = WidgetStateStore(epochTracker: epochTracker, keyValueStore: widgetStorage)
        Task { await streamCache.reconcileStagingFiles() }
        Task.detached(priority: .utility) {
            // Previous development builds generated test recordings in a dedicated cache.
            let caches = URL.cachesDirectory
            for name in ["ToccataAudioFixtures", "playback-continuity.json"] {
                try? FileManager.default.removeItem(at: caches.appendingPathComponent(name))
            }
        }
        self.downloadTransfers.onDownloadedItemIDsChanged = { [weak self] _ in
            self?.refreshDownloadedIDs()
        }
        libraryEditing.onDidMutateLibrary = { [weak self] change in
            guard let self, self.hasCurrentLibrary, self.jellyfinSession != nil else { return }
            let type: LibrarySyncItemType = switch change {
            case .playlistCreated, .playlistUpdated, .playlistDeleted, .playlistEntriesChanged: .playlists
            case .collectionCreated, .collectionUpdated, .collectionDeleted, .collectionMembersChanged: .albums
            case .coverUpdated(_, let kind): kind == .playlist ? .playlists : .albums
            }
            self.librarySync.scheduleRefreshAfterEdit(type)
        }
        libraryPreferences.onChange = { [weak self] snapshot in
            guard let self, !self.signingOut, self.epochTracker.activeScope == snapshot.scope,
                  let catalog = self.catalog else { return }
            if let change = snapshot.favoriteChange {
                self.browseMetadata.applyFavoriteChange(
                    change, overlay: snapshot.favoritesOverlay, baseline: catalog.browseMetadata
                )
                if self.favorites != self.browseMetadata.favoriteSongIDs {
                    self.favorites = self.browseMetadata.favoriteSongIDs
                    if self.hasUserQueue { self.syncNowPlayingInfo() }
                }
            } else {
                self.applyVisibility(to: catalog, with: snapshot.visibilityFilter)
            }
        }
        librarySync.onCatalogLoaded = { [weak self] scope, catalog, report in
            guard let self, self.hasCurrentLibrary, self.librarySync.activeScope == scope else { return }
            self.installCatalog(catalog, after: report)
        }
        account.purgeAccount = { [weak self] scope in
            guard let self else { return false }
            return await self.purgeLocalAccount(scope)
        }
        account.onSessionChange = { [weak self] session in
            self?.sessionChanged(to: session)
        }
        account.onOfflineLibraryChange = { [weak self] scope in
            self?.offlineLibraryChanged(to: scope)
        }
        librarySync.onReport = { [weak self] report in
            guard let self, self.hasCurrentLibrary, self.librarySync.activeScope == report.scope else { return }
            if report.completedTypes.contains(.tracks) {
                Task { [weak self] in await self?.libraryPreferences.refreshMusicLibraries() }
            }
            self.diagnostics.logStore.recordLibrarySync(report)
            self.diagnostics.refreshFromStore()
        }
        diagnostics.onRetrySync = { [weak self] item in
            guard let self, self.hasCurrentLibrary else { return }
            let types = item.flatMap { LibrarySyncItemType(rawValue: $0.rawValue) }.map { [$0] }
            await self.librarySync.refresh(trigger: .manualSettings, itemTypes: types)
        }
        audioEngine.setVolume(Float(volume))
        equalizer.onSettingsChanged = { [weak self] _ in self?.applyEffectiveGain() }
        applyEffectiveGain()
        setupPlatformIntegrations(widgetDirectory: widgetDirectory)
        startObservingEngineEvents()
        networkMonitor.pathUpdateHandler = { [weak self] path in
            let network: StreamingNetworkClass = path.usesInterfaceType(.cellular) ? .cellular : .wifi
            MainActor.assumeIsolated { self?.networkPathChanged(to: path.status == .satisfied ? network : nil) }
        }
        networkMonitor.start(queue: .main)
    }

    deinit {
        networkMonitor.cancel()
    }

    func networkPathChanged(to network: StreamingNetworkClass?) {
        // Keep the last quality setting through an outage. Returning to the
        // same Wi-Fi still needs to wake transfers that exhausted their retries.
        guard let network else {
            lostNetworkPath = true
            return
        }
        let reconnecting = lostNetworkPath || network != streamingNetwork
        lostNetworkPath = false
        updateStreamingNetwork(network)
        guard reconnecting, !signingOut, let token = epochTracker.activeToken else { return }
        Task { [weak self] in
            guard let self, !self.signingOut, self.epochTracker.isValid(token) else { return }
            if self.isOffline {
                // Session activation resumes work only after checking server and user identity.
                await self.restoreAccount()
            } else if self.jellyfinSession != nil, self.downloadTransfers.waitingForConnectionCount > 0 {
                await self.downloadTransfers.resumePendingTransfers()
            }
        }
    }

    func updateStreamingNetwork(_ network: StreamingNetworkClass) {
        guard network != streamingNetwork else { return }
        let previous = streamingSettings.effectiveQuality(for: streamingNetwork)
        streamingNetwork = network
        guard streamingSettings.effectiveQuality(for: network) != previous else { return }
        refreshStreamingQuality()
    }

    private func refreshStreamingQuality() {
        guard hasCurrentLibrary, !isOffline else { return }
        // A downloaded or cached file can keep playing. The next stream still
        // needs to be prepared with the new ceiling.
        if currentDeliveryReport?.actualMethod == .localFile {
            if loadedEntry != nil { scheduleNextTrackPrequeue() }
        } else {
            rebindPlayback()
        }
    }

    // MARK: - Playable Gallery and the shared CarPlay queue

    private func applyVisibility(to catalog: PlaybackCatalog, with filter: LibraryVisibilityFilter) {
        let visible = filter.project(catalog: catalog)
        library = visible.library
        ignoredSongIDs = visible.ignoredSongIDs
        excludedLibrarySongIDs = visible.excludedLibrarySongIDs
        librarySongIDs = visible.eligibleSongIDs
        albumCollections = visible.albumCollections
        // A hidden track may still be playing. Its heart reflects Jellyfin even
        // though only eligible songs appear in the Favorites list and shuffles.
        favorites = visible.allFavoriteSongIDs
        browseMetadata = visible.browseMetadata
        let albums = Dictionary(library.albums.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        albumsByID = albums
        featured = featured.flatMap { albums[$0.id] }
        recentlyPlayed = recentlyPlayed.compactMap { albums[$0.id] }
        libraryRevision = UUID()
        if hasUserQueue { syncNowPlayingInfo() }
    }

    private func installCatalog(_ catalog: PlaybackCatalog, after report: LibrarySyncReport?) {
        let catalogChanged = self.catalog?.revision != catalog.revision
        let tracksChanged = self.catalog?.trackRevision != catalog.trackRevision
        if catalogChanged { self.catalog = catalog }
        // Reconciliation can synchronously publish a new visibility projection.
        let previousRevision = libraryRevision
        libraryPreferences.reconcileWithFreshCatalog(
            catalog, refreshStartedAt: report?.startedAt, refreshedTypes: Set(report?.completedTypes ?? [])
        )
        if catalogChanged {
            if libraryRevision == previousRevision {
                applyVisibility(to: catalog, with: libraryPreferences.visibilityFilter)
            }
            refreshOfflineArtwork()
        }
        if tracksChanged {
            // Keep removed tracks addressable only while they are still queued.
            let queued = Set(queue.entries.map(\.song.id))
            sourcesBySongID = sourcesBySongID.filter { key, source in
                if case .jellyfin = source { return queued.contains(key) }
                return true
            }
            for (id, track) in catalog.tracksBySongID {
                sourcesBySongID[id] = .jellyfin(track)
            }
        }
        // A catalog alone does not select a song or create a queue.
        guard !hasUserQueue, !library.albums.isEmpty || librarySync.lastCompletedSyncDate != nil else { return }
        restoreQueue()
    }

    // Restoring a selection must not open the network stream or activate the audio session.
    private func installPausedQueue(_ restored: PlaybackQueue) {
        sleepTimer.cancel()
        installingQueue = true
        queue = restored
        installingQueue = false
        loadedEntry = nil
        engineState = .idle
        currentDeliveryReport = nil
        refreshNormalization()
    }

    var canFinishCurrentAlbum: Bool { !remainingAlbumSongs.isEmpty }

    func finishCurrentAlbum(after entryID: PlaybackQueue.Entry.ID) {
        guard queue.currentEntry?.id == entryID else { return }
        let songs = remainingAlbumSongs
        guard !songs.isEmpty else { return }
        queue.playNext(songs)
    }

    private var remainingAlbumSongs: [Song] {
        guard hasCurrentLibrary, let catalog else { return [] }
        return catalog.albumContinuation(
            for: queue, eligibleSongIDs: eligibleSongIDs,
            downloadedSongIDs: isOffline ? downloadedSongIDs : nil
        )
    }

    func enqueueArtistTopTracks(_ artist: String, next: Bool) {
        let tracks = topSongs(forArtist: artist)
        guard !tracks.isEmpty else { return }
        queue.enqueue(tracks, next: next)
    }

    func enqueueJellyfinTracks(_ tracks: [JellyfinTrack], next: Bool) {
        guard let catalog, hasCurrentLibrary else { return }
        let songs = tracks.compactMap { catalog.songsByItemID[$0.id] }.filter { librarySongIDs.contains($0.id) }
        if !songs.isEmpty { queue.enqueue(songs, next: next) }
    }

    func startInstantMix(seed: InstantMixSeed, onFailure: @escaping (String) -> Void) {
        guard canStartInstantMix, let session = jellyfinSession else {
            onFailure(String(localized: "Connect to Jellyfin to start an Instant Mix."))
            return
        }

        instantMixTask?.cancel()

        let expectedGeneration = accountGeneration
        let coordinator = instantMixCoordinator
        let client = jellyfinClient

        instantMixTask = Task { [self] in
            let outcome = await coordinator.fetchMix(
                client: client,
                session: session,
                seed: seed,
                limit: 50,
                expectedGeneration: expectedGeneration
            ) { [self] in
                HomeInstantMixCoordinator.ActiveCatalogState(
                    accountGeneration: accountGeneration,
                    songsByItemID: catalog?.songsByItemID ?? [:],
                    eligibleSongIDs: eligibleSongIDs
                )
            }

            guard !Task.isCancelled else { return }

            instantMixTask = nil
            switch outcome {
            case let .ready(resolution):
                play(resolution.songs, from: 0, shuffled: false, source: nil)

            case let .empty(emptySeed, serverCount):
                if serverCount == 0 {
                    onFailure(String(localized: "Jellyfin did not return any tracks for \"\(emptySeed.displayTitle)\"."))
                } else {
                    onFailure(String(localized: "No eligible songs from the \"\(emptySeed.displayTitle)\" mix are available in your synced library."))
                }

            case .stale:
                break

            case let .failed(message):
                onFailure(message)
            }
        }
    }

    private func cancelInstantMix() {
        guard let task = instantMixTask else { return }
        task.cancel()
        instantMixTask = nil
        instantMixCoordinator.invalidate()
    }

    func play(_ songs: [Song], from index: Int = 0, shuffled: Bool = false,
              source: RecentPlaybackSource? = nil) {
        execute(BrowsePlayRequest(songs: songs, startIndex: index, shuffled: shuffled, source: source))
    }

    func execute(_ request: BrowsePlayRequest?) {
        execute(request, downloadsOnly: request?.source == .downloads)
    }

    func albumShuffle(downloadsOnly: Bool) -> AlbumShuffle {
        AlbumShuffle(
            eligibleSongIDs: eligibleSongIDs,
            downloadedSongIDs: downloadsOnly || isOffline ? downloadedSongIDs : nil
        )
    }

    func shuffleAlbums(_ albums: [Album], source: RecentPlaybackSource?, downloadsOnly: Bool) {
        guard !signingOut else { return }
        let useDownloads = downloadsOnly || isOffline
        var generator = SystemRandomNumberGenerator()
        let request = albumShuffle(downloadsOnly: useDownloads).playRequest(
            for: albums,
            tracksBySongID: catalog?.tracksBySongID ?? [:],
            syncedTracksByItemID: catalog?.syncedTracksByItemID ?? [:],
            source: source,
            using: &generator
        )
        execute(request, downloadsOnly: useDownloads)
    }

    func playDownloaded(_ songs: [Song], from index: Int = 0, shuffled: Bool = false,
                        source: RecentPlaybackSource? = .downloads) {
        executeDownloaded(BrowsePlayRequest(songs: songs, startIndex: index, shuffled: shuffled, source: source))
    }

    func executeDownloaded(_ request: BrowsePlayRequest?) {
        execute(request, downloadsOnly: true)
    }

    func enqueueDownloaded(_ songs: [Song], next: Bool, scope: LibraryScope?) {
        guard let scope, scope == libraryScope, !signingOut else { return }
        let selection = songs.filter { downloadedSongIDs.contains($0.id) && librarySongIDs.contains($0.id) }
        if !selection.isEmpty { queue.enqueue(selection, next: next) }
    }

    private func execute(_ request: BrowsePlayRequest?, downloadsOnly: Bool) {
        // A downloaded album, artist or playlist keeps its original source. Opening
        // its menu must never turn a subsequently removed download into a stream.
        let visible = librarySongIDs
        let saved = downloadedSongIDs
        guard let allowed = request?.retainingSongs(where: { song in
            (!downloadsOnly || saved.contains(song.id)) &&
                (song.track.jellyfinID == nil || visible.contains(song.id))
        }) else { return }
        cancelInstantMix()
        editQueueWithUndo(.replace) { allowed.apply(to: &$0) }
    }

    func currentPlaylistIndex(in playlist: Playlist) -> Int? {
        guard let entry = queue.currentEntry else { return nil }
        return queue.sourceContext?.playlistIndex(for: entry, in: playlist)
            ?? playlist.songs.firstIndex { $0.id == entry.song.id }
    }

    // Only a playing engine can add history. A restored selection or failed negotiation cannot.
    private func recordPlayingEntry() {
        guard let entry = queue.currentEntry, entry.id != lastPlayedEntry else { return }
        lastPlayedEntry = entry.id
        let album = entry.song.album
        guard librarySongIDs.contains(entry.song.id) else { return }
        recentlyPlayed.removeAll { $0.id == album.id }
        recentlyPlayed.insert(album, at: 0)
        recentlyPlayed = Array(recentlyPlayed.prefix(20))
        guard let token = epochTracker.activeToken, entry.song.track.jellyfinID != nil else { return }
        let source = queue.sourceContext?.source(for: entry) ?? .album(album.id)
        recentSources.removeAll { $0 == source }
        recentSources.insert(source, at: 0)
        recentSources = Array(recentSources.prefix(20))
        _ = try? accountStorage.saveValue(recentSources, forKey: "recentPlaybackSources", token: token)
    }

    func recordSearch(_ query: String) {
        let term = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !term.isEmpty else { return }
        if let token = epochTracker.activeToken {
            guard searchHistory.storeResults(query: term, results: [], token: token) else { return }
            recentSearches = searchHistory.snapshot().recentQueries
        } else {
            recentSearches.removeAll { $0.caseInsensitiveCompare(term) == .orderedSame }
            recentSearches = [term] + recentSearches.prefix(19)
        }
    }

    func clearRecentSearches() {
        searchHistory.clear(for: epochTracker.activeScope)
        recentSearches = []
    }


    func toggleFavorite(_ song: Song) {
        if let target = LibraryFavoriteTarget.song(song) {
            toggleFavorite(target, isFavorite: favorites.contains(song.id))
        } else {
            if !favorites.insert(song.id).inserted { favorites.remove(song.id) }
            browseMetadata.favoriteSongIDs = favorites
            if song.id == queue.current?.id { syncNowPlayingInfo() }
        }
    }

    func toggleFavorite(_ target: LibraryFavoriteTarget, isFavorite: Bool) {
        guard let session = jellyfinSession, !libraryPreferences.isPendingFavorite(target) else { return }
        Task { [weak self] in
            guard let self, self.jellyfinSession == session else { return }
            let saved = await self.setFavorite(!isFavorite, for: target)
            if !saved, self.jellyfinSession == session, !self.signingOut, !self.libraryPreferences.isPendingFavorite(target) {
                self.libraryEditing.presentFeedback(.init(
                    tone: .error, title: String(localized: "Could not update favorite"),
                    detail: self.libraryPreferences.lastErrorMessage ?? String(localized: "Jellyfin did not confirm the change. Try again.")
                ))
            }
        }
    }

    /// The server may return a different value than the one requested. Keep the
    /// queue, offline catalog and system actions consistent with that response.
    func setFavorite(_ value: Bool, for target: LibraryFavoriteTarget) async -> Bool {
        guard let session = jellyfinSession, let token = epochTracker.activeToken, !signingOut,
              let result = await libraryPreferences.setFavoriteAndConfirm(value, for: target),
              epochTracker.isValid(token), !signingOut else { return false }
        // Matching confirmations do not change the overlay, but the system
        // favorite command must leave its pending state even while paused.
        if target.kind == .song, queue.current?.track.jellyfinID == target.itemID {
            syncNowPlayingInfo()
        }
        do {
            try await librarySync.store.updateFavorite(
                result.isFavorite, for: result.target, scope: LibraryScope(session: session)
            )
        } catch {
            if epochTracker.isValid(token) {
                diagnostics.statusNotice = String(localized: "Favorite saved on Jellyfin. Refresh to update this device.")
            }
        }
        return epochTracker.isValid(token) && result.isFavorite == value
    }

    private func refreshDownloadedIDs() {
        guard !signingOut, let scope = downloadTransfers.activeScope, epochTracker.activeScope == scope else { return }
        downloadedSongIDs = downloadTransfers.availableSongIDs
        refreshOfflineArtwork()
        prefetchDownloadLyrics()
    }

    private func prefetchDownloadLyrics() {
        guard !signingOut, let session = jellyfinSession else { return }
        if lyricsPrefetchSession != session {
            resetLyricsPrefetch()
            lyricsPrefetchSession = session
        }
        // Let the active batch finish. Completions arriving while it runs join
        // the next batch without cancelling or rereading the existing library.
        guard lyricsPrefetch == nil else { return }
        lyricsPrefetch = Task { [weak self, lyricsService] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .milliseconds(200))
                guard !Task.isCancelled, let self else { return }
                guard !self.signingOut, self.jellyfinSession == session else {
                    self.lyricsPrefetch = nil
                    return
                }
                let ids = self.downloadTransfers.availableItemIDs
                let added = ids.subtracting(self.prefetchedDownloadIDs)
                self.prefetchedDownloadIDs = ids
                guard !added.isEmpty else {
                    self.lyricsPrefetch = nil
                    return
                }
                await lyricsService.prefetchLyrics(itemIDs: Array(added), session: session)
            }
        }
    }

    private func resetLyricsPrefetch() {
        lyricsPrefetch?.cancel()
        lyricsPrefetch = nil
        lyricsPrefetchSession = nil
        prefetchedDownloadIDs.removeAll()
    }

    // The warm pass also evicts unpinned images. Wait for this account's download manifest.
    private var canRefreshOfflineArtwork: Bool {
        guard !signingOut, let session = jellyfinSession, hasCurrentLibrary, catalog != nil else { return false }
        return downloadTransfers.activeScope == AccountScope(session: session) && !downloadTransfers.manifestUnavailable
    }

    private func refreshOfflineArtwork() {
        guard canRefreshOfflineArtwork else { return }
        artworkRefresh.schedule { [weak self] in
            guard let self, canRefreshOfflineArtwork, let session = jellyfinSession, let catalog else { return }
            await AlbumArtworkStore.shared.warmArtworkOnRefresh(
                albums: librarySync.cachedAlbums, artists: librarySync.cachedArtists,
                downloadedSongIDs: downloadedSongIDs, in: catalog.library,
                metadata: catalog.browseMetadata, session: session, client: jellyfinClient
            )
        }
    }

    func cycleRepeat() {
        queue.cycleRepeat()
    }

    // MARK: - Local audio files

    func importAndPlayLocalFile(url: URL) {
        localFileNotice = nil
        let generation = accountGeneration
        let startedAccess = url.startAccessingSecurityScopedResource()
        if startedAccess {
            securityScopedURLs.append(url)
        }

        Task.detached(priority: .userInitiated) { [weak self] in
            let title = url.deletingPathExtension().lastPathComponent
            var duration: Double = 0
            if let file = try? AVAudioFile(forReading: url), file.fileFormat.sampleRate > 0 {
                duration = Double(file.length) / file.fileFormat.sampleRate
            }
            let item = ImportedLocalAudio(
                id: "local-import:\(UUID().uuidString)",
                title: title.isEmpty ? String(localized: "Local Audio") : title,
                url: url,
                duration: max(1, duration)
            )
            await MainActor.run {
                guard let self, self.accountGeneration == generation else { return }
                self.importedLocalFiles.insert(item, at: 0)
                self.playImportedLocalFile(item)
            }
        }
    }

    func playImportedLocalFile(_ item: ImportedLocalAudio) {
        cancelInstantMix()
        localFileNotice = nil
        let song = registerImport(item)
        saveQueuedFileBookmark(item)
        playbackFailure = nil
        editQueueWithUndo(.replace) { $0.play([song]) }
    }

    private func saveQueuedFileBookmark(_ item: ImportedLocalAudio) {
        do {
            try queuedFiles.save(item, for: queueScope)
        } catch {
            localFileNotice = String(localized: "This file will play now. You may need to open it again after restarting.")
        }
    }

    private func registerImport(_ item: ImportedLocalAudio) -> Song {
        let track = Album.Track(
            number: 1,
            title: item.title,
            duration: max(1, Int(ceil(item.duration))),
            exactDuration: item.duration
        )
        let album = Album(
            id: item.id,
            artist: String(localized: "Local File"),
            title: item.url.pathExtension.isEmpty ? String(localized: "Local Audio") : item.url.pathExtension.uppercased(),
            year: "",
            tracks: [track]
        )
        let song = album.songs[0]
        sourcesBySongID[song.id] = .localFile(url: item.url, expectedDuration: item.duration)
        return song
    }

    // MARK: - Jellyfin account and library

    func restoreAccount(inBackground: Bool = false) async {
        if let restoreTask {
            await restoreTask.value
            return
        }
        guard jellyfinSession == nil, !signingOut else { return }
        restoringInBackground = inBackground
        let task = Task { [account] in await account.restore() }
        restoreTask = task
        await task.value
        restoreTask = nil
        restoringInBackground = false
        if isOffline { await activationTask?.value }
        if jellyfinSession == nil, !account.hasRestorableSession, !hasUserQueue, !signingOut {
            systemMedia?.handleAccountActivated(scope: nil, epoch: epochTracker.currentEpoch)
            restoreQueue()
        }
    }

    /// A link or intent can arrive before SwiftUI has finished restoring the
    /// account. Use the existing activation and avoid waiting for a full sync
    /// when the current account's cached catalog is already available.
    func prepareForExternalAccess(inBackground: Bool) async {
        if libraryScope == nil { await restoreAccount(inBackground: inBackground) }
        if !hasCurrentLibrary || catalog == nil { await activationTask?.value }
    }

    func refreshLibraryInBackground() async -> Bool {
        guard librarySync.backgroundRefreshEnabled, !signingOut else { return false }
        await restoreAccount(inBackground: true)
        await activationTask?.value
        guard !Task.isCancelled, hasCurrentLibrary else { return false }
        return await librarySync.performBackgroundRefresh()
    }

    func searchJellyfin(_ query: String) async -> [JellyfinTrack] {
        guard hasCurrentLibrary, let token = epochTracker.activeToken else { return [] }
        let page = await librarySync.searchCachedTracks(query)
        guard !Task.isCancelled, epochTracker.isValid(token), hasCurrentLibrary else { return [] }
        return page.tracks.filter { librarySongIDs.contains("jf:" + $0.id) }
    }

    func useVerifiedAddress(_ next: JellyfinSession, replacing source: JellyfinSession) async throws {
        guard !signingOut else { throw JellyfinAddressSwitchError.staleTransition }
        try await account.replaceSession(next, replacing: source)
        // A download queued as soon as the switch completes must use the verified address.
        await downloadTransfers.updateSessionAddress(next)
    }

    private func activateLocalState(_ scope: AccountScope) -> AccountSessionToken {
        if let current = epochTracker.activeToken, epochTracker.activeScope == scope { return current }
        if epochTracker.activeScope != nil {
            clearPlaybackForSignOut()
            diagnostics.resetForSignOut()
            widgetState.clearAll()
        } else if !queue.isPlaying, hasUserQueue {
            // A paused local file belongs to the signed-out queue.
            prepareTrackTask?.cancel()
            prequeueNextTask?.cancel()
            audioEngine.stop()
            installPausedQueue(PlaybackQueue())
        }
        let token = epochTracker.activate(scope: scope)
        systemMedia?.handleAccountActivated(scope: scope, epoch: token.epoch)
        listenLater = ListenLaterList.load(from: accountStorage)
        searchHistory.activate(token: token)
        recentSearches = searchHistory.snapshot().recentQueries
        recentSources = accountStorage.loadActiveValue([RecentPlaybackSource].self, forKey: "recentPlaybackSources") ?? []
        recentlyPlayed = []
        cancelInstantMix()
        accountGeneration = UUID()
        return token
    }

    private func offlineLibraryChanged(to scope: LibraryScope?) {
        guard !signingOut, jellyfinSession == nil else { return }
        activationTask?.cancel()
        guard let scope else {
            // A retry can reveal a revoked session or a different server.
            _ = epochTracker.invalidateCurrentSession()
            clearPlaybackForSignOut()
            widgetState.clearAll()
            activationTask = Task { [librarySync] in
                await librarySync.handleSignOut(clearCachedLibrary: false)
            }
            return
        }
        let token = activateLocalState(AccountScope(serverID: scope.serverID, userID: scope.userID))
        AlbumArtworkStore.shared.setOfflineScope(token.scope, generation: accountGeneration)
        activationTask = Task { [weak self] in
            guard let self, self.epochTracker.isValid(token), self.isOffline, !Task.isCancelled else { return }
            self.libraryPreferences.activateOfflineScope(token.scope)
            await self.downloadTransfers.activateScope(scope)
            guard !Task.isCancelled, self.epochTracker.isValid(token) else { return }
            self.refreshDownloadedIDs()
            await self.librarySync.loadOfflineLibrary(scope)
        }
    }

    private func sessionChanged(to session: JellyfinSession?) {
        guard let session else {
            if !signingOut { reporting.updateSession(nil) }
            activationTask?.cancel()
            librarySync.cancelSync()
            clearPlaybackForSignOut()
            return
        }
        reporting.updateSession(session)
        libraryEditing.updateSession(session)
        let scope = AccountScope(session: session)
        let reconnecting = epochTracker.activeScope == scope && librarySync.activeSession == nil
        if epochTracker.activeScope == scope, let active = librarySync.activeSession,
           active.accessToken == session.accessToken, active.deviceID == session.deviceID {
            // A status probe can update the server name or version without changing the route.
            guard active.serverAddress != session.serverAddress else { return }
            libraryPreferences.updateSessionAddress(session)
            librarySync.updateSessionAddress(session)
            artworkRefresh.cancel()
            refreshOfflineArtwork()
            prefetchDownloadLyrics()
            rebindPlayback()
            return
        }
        let token = activateLocalState(scope)
        AlbumArtworkStore.shared.synchronizeAccount(session: session, generation: accountGeneration)
        let background = restoringInBackground
        activationTask?.cancel()
        activationTask = Task { [weak self] in
            guard let self, self.epochTracker.isValid(token), !self.signingOut else { return }
            await self.downloadTransfers.attachSession(session)
            guard !Task.isCancelled, self.epochTracker.isValid(token) else { return }
            self.refreshDownloadedIDs()
            await self.libraryPreferences.handleSessionActivated(session, refreshLibraries: false)
            guard !Task.isCancelled, self.epochTracker.isValid(token) else { return }
            if self.libraryPreferences.membership.isEmpty {
                Task { [weak self] in await self?.libraryPreferences.refreshMusicLibraries() }
            }
            if background || reconnecting {
                await self.librarySync.handleSessionActivated(session, triggerSync: !background)
            } else {
                await self.librarySync.handleSessionRestored(session)
            }
        }
    }

    /// Every operation is scoped and repeatable. A failure leaves this identity
    /// in the inventory so the next launch can finish the remaining work.
    private func purgeLocalAccount(_ identity: JellyfinAccountScope) async -> Bool {
        let scope = AccountScope(serverID: identity.serverID, userID: identity.userID)
        let library = LibraryScope(serverID: identity.serverID, userID: identity.userID)
        var complete = await downloadTransfers.purgeAccount(identity)
        if !(await AlbumArtworkStore.shared.purge(scope: scope)) { complete = false }
        do { try await lyricsService.purge(scope: scope) }
        catch { complete = false }
        do { try await streamCache.purge(scope: scope) }
        catch { complete = false }
        JellyfinServerAddressManager.shared.clearAddresses(for: identity)
        libraryEditing.clearLastUsedPlaylist(for: library)
        do { try libraryPreferences.coordinator.store.clear(for: scope) }
        catch { complete = false }
        do { try accountStorage.purge(scope: scope) }
        catch { complete = false }
        queuedFiles.clear(for: .account(scope))
        do { try queuePersistence.clear(for: scope) }
        catch { complete = false }
        do { try await librarySync.store.clearScope(library) }
        catch { complete = false }
        return complete
    }

    func signOutOfJellyfin() async {
        guard !signingOut else { return }
        signingOut = true
        expireQueueUndo()
        listenLater = ListenLaterList()
        // Invalidate pending sign-ins and remove the visible account before waiting
        // for sync cancellation, disk cleanup or the best-effort network request.
        restoreTask?.cancel()
        let activation = activationTask
        activationTask = nil
        activation?.cancel()
        let previous = account.clearSessionLocally()
        if previous == nil { clearPlaybackForSignOut() }
        streamTransport.unbindAll()
        SystemActionsCoordinator.shared.clearPendingNavigation()
        let invalidation = epochTracker.invalidateCurrentSession()
        // Detach Home and Settings before any other cleanup can suspend. An activation
        // already inside attachSession must finish before the download directory is purged.
        let controller = librarySync
        await controller.handleSignOut(clearCachedLibrary: false)
        await activation?.value
        await SpotlightIndexer.shared.clearAllIndexedItems()
        await libraryEditing.handleSignOut()
        await libraryPreferences.handleSignOut()
        await audioSession?.deactivateIfIdle()
        await reporting.handleSignOut(outgoingSession: previous)
        account.serverConfiguration = JellyfinServerConfiguration()
        let coordinator = SignOutCoordinator(
            epochTracker: epochTracker,
            searchStore: searchHistory,
            widgetStore: widgetState,
            storageIsolator: accountStorage,
            diagnostics: diagnostics.logStore
        )
        let report = await coordinator.signOut(previousInvalidation: invalidation)
        let removed = await account.purgeDepartedAccounts()
        diagnostics.resetForSignOut()
        if !removed || !report.isLocalCleanupComplete {
            diagnostics.statusNotice = String(localized: "Signed out. Some cached library data could not be removed.")
        }
        signingOut = false
        if let previous { await account.finishSignOut(previous) }
    }

    // Keep queue entry IDs, shuffle history, repeat mode and position intact.
    // Discard requests prepared for the previous address or quality setting.
    private func rebindPlayback() {
        prequeueNextTask?.cancel()
        audioEngine.setNextTrack(id: nil, source: nil)
        if let entry = queue.currentEntry, case .jellyfin = sourcesBySongID[entry.song.id] {
            reporting.handleRebind(entryID: entry.id)
            prepareTrackTask?.cancel()
            currentDeliveryReport = nil
            playbackFailure = nil
            streamRecovery = nil
            if queue.isPlaying {
                loadCurrentQueueEntryIntoEngine()
            } else {
                audioEngine.stop()
                loadedEntry = nil
                engineState = .idle
            }
        } else if loadedEntry != nil {
            scheduleNextTrackPrequeue()
        }
    }

    private func clearPlaybackForSignOut() {
        sleepTimer.cancel()
        cancelInstantMix()
        accountGeneration = UUID()
        artworkRefresh.cancel()
        resetLyricsPrefetch()
        prepareTrackTask?.cancel()
        prequeueNextTask?.cancel()
        audioEngine.stop()
        streamRecovery = nil
        reporting.noteUserPlaybackInteraction()
        sourcesBySongID.removeAll()
        securityScopedURLs.forEach { $0.stopAccessingSecurityScopedResource() }
        securityScopedURLs.removeAll()
        importedLocalFiles.removeAll()
        currentDeliveryReport = nil
        activeTrackNormalizationGainDB = nil
        localFileNotice = nil
        playbackFailure = nil
        engineState = .idle
        catalog = nil
        browseMetadata = .empty
        albumsByID = [:]
        homeFeedCache.clear()
        libraryRevision = UUID()
        library = Library(albums: [], playlists: [])
        librarySongIDs = []
        ignoredSongIDs = []
        excludedLibrarySongIDs = []
        albumCollections = []
        recentSources = []
        recentSearches = []
        lastPlayedEntry = nil
        featured = nil
        favorites = []
        downloadedSongIDs = []
        recentlyPlayed = []
        installPausedQueue(PlaybackQueue())
        systemMedia?.clearForSignOut(advanceEpochFloorTo: epochTracker.currentEpoch)
        AlbumArtworkStore.shared.clearAll()
    }

    // MARK: - Queue & Real Audio Engine Synchronization

    private var queueScope: QueuePersistenceScope {
        epochTracker.activeScope.map(QueuePersistenceScope.account) ?? .local
    }

    private var mediaID: @Sendable (Song) -> String? {
        { [sourcesBySongID] song in
            switch sourcesBySongID[song.id] {
            case .jellyfin(let track): return "jf:" + track.id
            case .localFile: return song.album.id
            case nil: return nil
            }
        }
    }

    private func resolveQueuedSong(_ id: String) -> Song? {
        if id.hasPrefix("jf:") {
            return catalog?.songsByItemID[String(id.dropFirst(3))]
        }
        guard id.hasPrefix("local-import:") else { return nil }
        if let item = importedLocalFiles.first(where: { $0.id == id }) {
            return FileManager.default.isReadableFile(atPath: item.url.path) ? registerImport(item) : nil
        }
        if let item = queuedFiles.resolve(id, for: queueScope) {
            let granted = item.url.startAccessingSecurityScopedResource()
            guard FileManager.default.isReadableFile(atPath: item.url.path) else {
                if granted { item.url.stopAccessingSecurityScopedResource() }
                return nil
            }
            if granted { securityScopedURLs.append(item.url) }
            importedLocalFiles.append(item)
            return registerImport(item)
        }
        return nil
    }

    func clearUpcomingWithUndo() {
        guard !queue.upcoming.isEmpty else { return }
        editQueueWithUndo(.clearUpcoming) { $0.clearUpcoming() }
    }

    func announceQueueUndo(id: UUID, message: String) {
        guard queueUndo?.id == id, announcedQueueUndoID != id else { return }
        announcedQueueUndoID = id
        AccessibilityNotification.Announcement(message).post()
    }

    func undoQueueEdit(id: UUID) {
        guard !signingOut, let offer = queueUndo, offer.id == id else { return }
        expireQueueUndo()
        guard let restored = offer.restore(
            into: queue, accountGeneration: accountGeneration, resolveSong: resolveQueuedSong
        ) else { return }
        if !importedLocalFiles.isEmpty {
            let previousAlbums = Set(queue.entries.map(\.song.album.id))
            let restoredAlbums = Set(restored.entries.map(\.song.album.id))
            for item in importedLocalFiles where restoredAlbums.contains(item.id) && !previousAlbums.contains(item.id) {
                saveQueuedFileBookmark(item)
            }
        }
        queue = restored
    }

    private func editQueueWithUndo(_ action: PlaybackQueueUndo.Action, edit: (inout PlaybackQueue) -> Void) {
        guard !signingOut else { return }
        var edited = queue
        edit(&edited)
        guard edited != queue else { return }

        expireQueueUndo()
        var before = queue
        if let entry = before.currentEntry, loadedEntry == entry.id {
            let snapshot = audioEngine.currentSnapshot()
            if snapshot.trackID == entry.id.uuidString {
                before.updatePlayback(position: snapshot.position, duration: snapshot.duration)
            }
        }
        if let offer = PlaybackQueueUndo(
            action: action, queue: before, accountGeneration: accountGeneration, mediaIDForSong: mediaID
        ) {
            queueUndo = offer
            queueUndoExpiry = Task { [weak self] in
                do { try await ContinuousClock().sleep(until: offer.expiresAt) }
                catch { return }
                guard let self, self.queueUndo?.id == offer.id else { return }
                self.expireQueueUndo()
            }
        }

        offeringQueueUndo = true
        queue = edited
        offeringQueueUndo = false
    }

    private func expireQueueUndo() {
        queueUndoExpiry?.cancel()
        queueUndoExpiry = nil
        queueUndo = nil
    }

    private func restoreQueue() {
        let result = queuePersistence.restore(
            for: queueScope, token: epochTracker.activeToken, resolveSong: resolveQueuedSong
        )
        guard case let .restored(saved) = result else {
            // Do not leave an old selection on the widget when nothing can be restored.
            systemMedia?.widgetBridge.store.clearAll(forceTimelineReload: false)
            return
        }
        installPausedQueue(saved.queue)
        syncNowPlayingInfo()
    }

    /// Backgrounding and termination may suspend the process as soon as we return.
    func saveQueue() {
        enqueueQueueSave()
        queuePersistence.waitForPendingWrites()
    }

    private func enqueueQueueSave(previous: PlaybackQueue? = nil) {
        guard hasUserQueue, !signingOut else { return }
        let scope = queueScope
        let token = epochTracker.activeToken
        let current = queue
        let checkBookmarks = !isSyncingFromEngine && !importedLocalFiles.isEmpty && previous != nil
        queuePersistence.enqueue(
            current, previousEngineValue: isSyncingFromEngine ? previous : nil,
            for: scope, token: token, sourceRevision: sourceRevision,
            mediaIDForSong: mediaID
        ) { [weak self] success in
            guard !success || (checkBookmarks && previous?.entries != current.entries) else { return }
            let ids = success ? Set(current.entries.lazy.map(\.song.album.id).filter { $0.hasPrefix("local-import:") }) : []
            Task { @MainActor [weak self] in
                guard let self, !signingOut, queueScope == scope, epochTracker.activeToken == token else { return }
                if !success {
                    diagnostics.statusNotice = String(localized: "Couldn’t save the queue on this device.")
                } else if queue.entries == current.entries {
                    // A failed or superseded save may still need the old bookmarks.
                    queuedFiles.prune(for: scope, keeping: ids)
                }
            }
        }
    }

    private func handleQueueMutation(oldValue: PlaybackQueue, newValue: PlaybackQueue) {
        guard !installingQueue else { return }
        if !offeringQueueUndo, !isSyncingFromEngine, queueUndo != nil,
           PlaybackQueueUndo.isQueueEdit(from: oldValue, to: newValue) {
            expireQueueUndo()
        }
        guard let newEntry = newValue.currentEntry else {
            sleepTimer.cancel()
            return
        }
        enqueueQueueSave(previous: oldValue)
        let oldEntry = oldValue.currentEntry
        let entryChanged = oldEntry?.id != newEntry.id || oldEntry?.song.id != newEntry.song.id
        if isSyncingFromEngine { return }

        if !applyingSessionAction && (entryChanged || newValue.isPlaying != oldValue.isPlaying) {
            reporting.noteUserPlaybackInteraction(startsPlayback: !oldValue.isPlaying && newValue.isPlaying)
        }
        if oldEntry != nil && (entryChanged || (newValue.isAtEnd && !oldValue.isAtEnd)) {
            reporting.handleStop(reason: .skipped, position: oldValue.position)
        } else if newValue.position != oldValue.position {
            reporting.handleManualSeek(to: newValue.position, entryID: newEntry.id, queue: newValue, volume: volume)
        }
        if newValue.isShuffled != oldValue.isShuffled || newValue.repeatMode != oldValue.repeatMode {
            reporting.handlePlaybackControlsChanged(queue: newValue, volume: volume)
        }

        guard sourcesBySongID[newEntry.song.id] != nil else {
            reporting.handlePlaybackFailed(entryID: newEntry.id, position: newValue.position)
            prepareTrackTask?.cancel()
            prequeueNextTask?.cancel()
            audioEngine.stop()
            loadedEntry = nil
            engineState = .failed
            currentDeliveryReport = nil
            streamRecovery = nil
            playbackFailure = PlaybackFailureInfo(
                kind: .unknown,
                message: String(localized: "This song is no longer available. Refresh the library or select another song.")
            )
            if queue.isPlaying {
                isSyncingFromEngine = true
                queue.togglePlayback()
                isSyncingFromEngine = false
            }
            syncNowPlayingInfo()
            return
        }

        let needsLoad = loadedEntry != newEntry.id || engineState == .failed || engineState == .ended
        if entryChanged || needsLoad {
            if newValue.isPlaying && (entryChanged || !oldValue.isPlaying) {
                loadCurrentQueueEntryIntoEngine()
            } else if entryChanged || (oldValue.isPlaying && !newValue.isPlaying) {
                if !entryChanged {
                    reporting.handlePauseWhileLoading(entryID: newEntry.id, position: newValue.position)
                }
                prepareTrackTask?.cancel()
                prequeueNextTask?.cancel()
                audioEngine.stop()
                loadedEntry = nil
                engineState = .idle
                currentDeliveryReport = nil
                playbackFailure = nil
                streamRecovery = nil
                refreshNormalization()
            }
        } else {
            if oldValue.position != newValue.position {
                audioEngine.seek(to: newValue.position)
            }
            if oldValue.isPlaying != newValue.isPlaying {
                if newValue.isPlaying {
                    prepareTrackTask = Task { [weak self] in
                        guard let self else { return }
                        await self.audioSession?.activateForPlayback()
                        guard !Task.isCancelled, self.loadedEntry == newEntry.id, self.queue.isPlaying else { return }
                        self.audioEngine.play()
                    }
                } else {
                    audioEngine.pause()
                }
            }
            if PlaybackSleepTimerChoice.successor(in: oldValue, choice: sleepTimer.choice)?.id
                != PlaybackSleepTimerChoice.successor(in: newValue, choice: sleepTimer.choice)?.id {
                scheduleNextTrackPrequeue()
            }
        }

        syncNowPlayingInfo()
    }

    private func loadCurrentQueueEntryIntoEngine() {
        guard let entry = queue.currentEntry, let source = sourcesBySongID[entry.song.id] else { return }

        prepareTrackTask?.cancel()
        prequeueNextTask?.cancel()
        playbackFailure = nil

        // Stop the previous occurrence before asynchronously resolving the next one.
        if loadedEntry != nil { audioEngine.stop() }
        loadedEntry = nil
        engineState = .loading
        currentDeliveryReport = nil
        streamRecovery = nil
        refreshNormalization()

        let trackID = entry.id.uuidString
        let title = entry.song.title

        prepareTrackTask = Task { [weak self] in
            guard let self else { return }
            do {
                let engineSource = try await self.resolveEngineSource(source, title: title)
                try Task.checkCancellation()
                guard self.queue.currentEntry?.id == entry.id else { return }
                if self.queue.isPlaying { await self.audioSession?.activateForPlayback() }
                try Task.checkCancellation()
                self.loadedEntry = entry.id
                self.audioEngine.loadAndPlay(
                    trackID: trackID,
                    source: engineSource,
                    startPosition: self.queue.position,
                    autoplay: self.queue.isPlaying,
                    normalizationGainDB: source.normalizationGainDB
                )
                self.scheduleNextTrackPrequeue()
            } catch {
                guard !Task.isCancelled, self.queue.currentEntry?.id == entry.id else { return }
                self.audioEngine.stop()
                self.reporting.handlePlaybackFailed(entryID: entry.id, position: self.queue.position)
                self.playbackFailure = PlaybackErrorMapper.map(error: error, resumePosition: self.queue.position)
                self.engineState = .failed
                self.isSyncingFromEngine = true
                if self.queue.isPlaying {
                    self.queue.togglePlayback()
                }
                self.isSyncingFromEngine = false
                self.syncNowPlayingInfo()
            }
        }
    }

    func setSleepTimer(_ choice: PlaybackSleepTimerChoice) {
        guard queue.currentEntry != nil else { return }
        let previous = PlaybackSleepTimerChoice.successor(in: queue, choice: sleepTimer.choice)
        sleepTimer.set(choice) { [weak self] in
            self?.queue.pause()
        }
        let next = PlaybackSleepTimerChoice.successor(in: queue, choice: choice)
        if previous?.id != next?.id { scheduleNextTrackPrequeue() }
    }

    func cancelSleepTimer() {
        let previous = PlaybackSleepTimerChoice.successor(in: queue, choice: sleepTimer.choice)
        sleepTimer.cancel()
        let next = PlaybackSleepTimerChoice.successor(in: queue, choice: nil)
        if previous?.id != next?.id { scheduleNextTrackPrequeue() }
    }

    private func scheduleNextTrackPrequeue() {
        prequeueNextTask?.cancel()

        let nextEntry = PlaybackSleepTimerChoice.successor(in: queue, choice: sleepTimer.choice)
        guard let nextEntry, let nextSource = sourcesBySongID[nextEntry.song.id] else {
            audioEngine.setNextTrack(id: nil, source: nil)
            return
        }

        audioEngine.setNextTrack(id: nil, source: nil)
        let nextID = nextEntry.id.uuidString
        let nextTitle = nextEntry.song.title

        prequeueNextTask = Task { [weak self] in
            guard let self else { return }
            do {
                let resolved = try await self.resolveEngineSource(nextSource, title: nextTitle)
                try Task.checkCancellation()
                self.audioEngine.setNextTrack(id: nextID, source: resolved,
                                              normalizationGainDB: nextSource.normalizationGainDB)
            } catch {
                if !Task.isCancelled { self.audioEngine.setNextTrack(id: nil, source: nil) }
            }
        }
    }

    private func resolveEngineSource(_ source: RealPlaybackSource, title: String) async throws -> AudioTrackSource {
        switch source {
        case let .localFile(url, expectedDuration):
            return .localFile(url: url, title: title, expectedDuration: expectedDuration)

        case let .jellyfin(track):
            guard let token = epochTracker.activeToken, !signingOut else { throw JellyfinClientError.invalidCredentials }
            let plan = StreamPlaybackPlanner.plan(
                track: track, settings: streamingSettings, route: .currentSystemRoute(), network: streamingNetwork
            )
            if downloadTransfers.activeScope == token.scope,
               let url = downloadTransfers.downloadedFileURL(forItemID: track.id) {
                return .localFile(url: url, title: title, expectedDuration: track.durationSeconds)
            }
            let file = await streamCache.cachedFileURL(
                for: track, scope: token.scope, plan: plan,
                policy: isOffline ? .offlineBestAvailable : .qualityAware
            )
            guard epochTracker.isValid(token), !Task.isCancelled else { throw CancellationError() }
            if let file {
                return .localFile(url: file, title: title, expectedDuration: track.durationSeconds)
            }
            guard let session = jellyfinSession else { throw URLError(.notConnectedToInternet) }
            let request = try await jellyfinClient.preparePlayback(session: session, track: track, plan: plan)
            guard jellyfinSession == session, epochTracker.isValid(token), !Task.isCancelled else {
                throw CancellationError()
            }
            let bound = streamTransport.bind(request, scope: token.scope, track: track)
            return .httpStream(bound, title: track.title)
        }
    }

    private func refreshNormalization() {
        activeTrackNormalizationGainDB = queue.current.flatMap { sourcesBySongID[$0.id]?.normalizationGainDB }
    }

    private func applyEffectiveGain() {
        // The global preamp stays live. Each queued recording carries its own
        // metadata, including a successor that starts inside an audio buffer.
        audioEngine.setEqualizer(equalizer.engineConfiguration(trackNormalizationGainDB: nil),
                                 normalizeTracks: equalizer.useTrackNormalizationGain)
    }

    // MARK: - Engine Events & Platform Integrations

    private func startObservingEngineEvents() {
        let stream = audioEngine.events()
        engineEventsTask = Task { [weak self] in
            for await event in stream {
                guard let self else { return }
                self.handleEngineEvent(event)
            }
        }
    }

    private func handleEngineEvent(_ event: AudioEngineEvent) {
        // A prior load may finish after a skip, cancellation or sign-out.
        guard let entry = queue.currentEntry, loadedEntry == entry.id,
              let source = sourcesBySongID[entry.song.id] else { return }
        let currentID = entry.id.uuidString
        switch event {
        case let .snapshot(snapshot):
            guard snapshot.trackID == currentID, audioEngine.isCurrent(snapshot) else { return }
            engineState = snapshot.state
            if snapshot.state == .playing && queue.isPlaying { recordPlayingEntry() }
            let recovered = streamRecovery != nil && snapshot.recoveryState == nil && snapshot.state == .playing
            streamRecovery = snapshot.recoveryState
            if let report = snapshot.deliveryReport {
                currentDeliveryReport = report
            }
            if case let .jellyfin(track) = source {
                reporting.handleSnapshot(snapshot, entryID: entry.id, track: track,
                                         deliveryReport: currentDeliveryReport, queue: queue, volume: volume)
                if recovered { reporting.handleReconnect() }
            }
            if let err = snapshot.errorMessage {
                playbackFailure = snapshot.failure ?? PlaybackFailureInfo(kind: .unknown, message: err)
            }
            isSyncingFromEngine = true
            queue.updatePlayback(position: snapshot.position, duration: snapshot.duration)
            isSyncingFromEngine = false
            syncNowPlayingInfo(overrideDuration: snapshot.duration, engineTick: true)

        case let .trackTransitioned(fromTrackID, toTrackID, report):
            guard fromTrackID == currentID,
                  audioEngine.currentSnapshot().trackID == toTrackID else { return }
            var transitioned = queue
            guard let target = UUID(uuidString: toTrackID), transitioned.adoptEngineTransition(to: target) else {
                // A queue edit removed the successor after the engine started it.
                // Stop that audio and rebind the still-selected occurrence at its saved position.
                loadCurrentQueueEntryIntoEngine()
                syncNowPlayingInfo()
                return
            }
            currentDeliveryReport = report
            isSyncingFromEngine = true
            queue = transitioned
            isSyncingFromEngine = false

            guard let nextEntry = queue.currentEntry else { return }
            loadedEntry = nextEntry.id
            let nextTrack: JellyfinTrack?
            if case let .jellyfin(track) = sourcesBySongID[nextEntry.song.id] {
                nextTrack = track
            } else {
                nextTrack = nil
            }
            reporting.handleTrackTransition(fromEntryID: entry.id, toEntryID: nextEntry.id,
                                            toTrack: nextTrack, deliveryReport: report, queue: queue, volume: volume)
            refreshNormalization()
            scheduleNextTrackPrequeue()
            syncNowPlayingInfo()

        case let .trackFinished(trackID):
            let final = audioEngine.currentSnapshot()
            guard trackID == currentID, final.trackID == currentID, final.state == .ended else { return }
            isSyncingFromEngine = true
            queue.updatePlayback(position: final.position, duration: final.duration)
            reporting.handleTrackFinished(entryID: entry.id, duration: queue.playbackDuration)
            let choice = sleepTimer.choice
            let boundary = choice?.boundaryEntry(in: queue)
            if boundary?.id == entry.id {
                sleepTimer.cancel()
                var stoppedQueue = queue
                stoppedQueue.pauseAtSleepBoundary()
                queue = stoppedQueue
                loadedEntry = nil
                currentDeliveryReport = nil
                streamRecovery = nil
                engineState = .ended
                refreshNormalization()
            } else if queue.repeatMode == .one && boundary == nil {
                queue.seek(to: 0)
            } else {
                queue.next()
            }
            isSyncingFromEngine = false
            if queue.isPlaying {
                loadCurrentQueueEntryIntoEngine()
            }
            // These queue edits bypass the normal change handler. Publish even
            // while the next source is still being prepared.
            syncNowPlayingInfo()

        case let .playbackFailed(trackID, message):
            let snapshot = audioEngine.currentSnapshot()
            guard trackID == currentID, snapshot.trackID == currentID, snapshot.state == .failed else { return }
            reporting.handlePlaybackFailed(entryID: entry.id, position: queue.position)
            playbackFailure = snapshot.failure ?? PlaybackFailureInfo(kind: .unknown, message: message)
            engineState = .failed
            isSyncingFromEngine = true
            if queue.isPlaying {
                queue.togglePlayback()
            }
            isSyncingFromEngine = false
            syncNowPlayingInfo()
        }
    }

    private func applySessionAction(_ action: AudioSessionAction) {
        applyingSessionAction = true
        defer { applyingSessionAction = false }
        switch action {
        case .none:
            break
        case .pausePlayback:
            if queue.isPlaying { queue.togglePlayback() }
        case .resumePlayback:
            if !queue.isPlaying { queue.resume() }
        case let .reloadAfterMediaServicesReset(autoplay):
            guard let entry = queue.currentEntry, sourcesBySongID[entry.song.id] != nil else { return }
            reporting.handleRebind(entryID: entry.id)
            prepareTrackTask?.cancel()
            prequeueNextTask?.cancel()
            audioEngine.stop()
            loadedEntry = nil
            engineState = .idle
            if autoplay {
                if queue.isPlaying { loadCurrentQueueEntryIntoEngine() }
                else { queue.resume() }
            } else if queue.isPlaying {
                queue.pause()
            }
        }
    }

    private func setupPlatformIntegrations(widgetDirectory: URL?) {
        let sessionController = AudioSessionController()
        currentOutputRoute = sessionController.currentRouteName
        audioEngine.updateOutputRoute(.currentSystemRoute())

        sessionController.onRouteChangeEvent = { [weak self] event in
            guard let self else { return }
            self.currentOutputRoute = event.routeName
            self.audioEngine.updateOutputRoute(.currentSystemRoute())
            self.applySessionAction(self.reporting.handleRouteChange(event, isCurrentlyPlaying: self.queue.isPlaying))
        }

        sessionController.onInterruptionBegan = { [weak self] in
            guard let self else { return }
            self.applySessionAction(self.reporting.handleInterruptionBegan(
                isCurrentlyPlaying: self.queue.isPlaying
            ))
        }

        sessionController.onInterruptionEnded = { [weak self] shouldResume in
            guard let self else { return }
            self.applySessionAction(self.reporting.handleInterruptionEnded(
                shouldResume: shouldResume, isCurrentlyPlaying: self.queue.isPlaying
            ))
        }

        sessionController.onMediaServicesLost = { [weak self] in
            guard let self else { return }
            self.applySessionAction(self.reporting.handleMediaServicesLost(isCurrentlyPlaying: self.queue.isPlaying))
        }

        sessionController.onMediaServicesReset = { [weak self] in
            guard let self else { return }
            self.applySessionAction(self.reporting.handleMediaServicesReset(isCurrentlyPlaying: self.queue.isPlaying))
        }
        self.audioSession = sessionController

        let media = SystemMediaCoordinator(
            handlers: .init(
                play: { [weak self] in self?.queue.resume() },
                pause: { [weak self] in self?.queue.pause() },
                togglePlayPause: { [weak self] in self?.queue.togglePlayback() },
                nextTrack: { [weak self] in self?.queue.next() },
                previousTrack: { [weak self] in self?.queue.previous() },
                seek: { [weak self] seconds in self?.queue.seek(to: seconds) },
                replayQueue: { [weak self] in self?.queue.replay() },
                setFavorite: { [weak self] enabled in
                    guard let self, let current = self.queue.current, self.favorites.contains(current.id) != enabled else { return }
                    self.toggleFavorite(current)
                },
                setRepeatMode: { [weak self] mode in self?.queue.repeatMode = mode },
                setShuffle: { [weak self] enabled in
                    guard let self, self.queue.isShuffled != enabled else { return }
                    self.queue.toggleShuffle()
                },
                stop: { [weak self] in self?.stopPlayback() }
            ),
            epochTracker: epochTracker,
            widgetDirectoryURL: widgetDirectory
        )
        media.loadArtwork = { [weak self] request in
            guard let self, self.epochTracker.activeScope?.storageKey == request.key.accountStorageKey,
                  !self.signingOut else { return nil }
            return await AlbumArtworkStore.shared.loadImage(
                for: request.albumID, session: self.jellyfinSession, client: self.jellyfinClient,
                generation: self.accountGeneration, libraryRevision: self.libraryRevision,
                imageTag: request.imageTag, fallbackItemID: request.fallbackTrackID
            )
        }
        systemMedia = media
    }

    /// A remote stop ends the listen. Resuming the same occurrence starts a
    /// new reporting session, unlike a pause caused by an interruption.
    func stopPlayback() {
        sleepTimer.cancel()
        reporting.noteUserPlaybackInteraction()
        reporting.handleStop(position: queue.position)
        prepareTrackTask?.cancel()
        prequeueNextTask?.cancel()
        loadedEntry = nil
        audioEngine.stop()
        engineState = .idle
        streamRecovery = nil
        currentDeliveryReport = nil
        playbackFailure = nil
        installingQueue = true
        queue.pause()
        queue.seek(to: 0)
        installingQueue = false
        enqueueQueueSave()
        syncNowPlayingInfo()
    }

    private func favoriteState(for song: Song) -> NowPlayingFavoriteState {
        let pending = LibraryFavoriteTarget.song(song).map(libraryPreferences.isPendingFavorite) ?? false
        return SystemMediaCoordinator.favoriteState(
            for: song, favorites: favorites, hasOnlineSession: jellyfinSession != nil,
            isPendingRemoteFavorite: pending
        )
    }

    private func syncNowPlayingInfo(overrideDuration: Double? = nil, engineTick: Bool = false) {
        guard let song = queue.current, !signingOut else { return }
        let writeGuard = epochTracker.activeToken.map(SystemMediaWriteGuard.authenticated)
            ?? .signedOut(epoch: epochTracker.currentEpoch)
        systemMedia?.sync(
            queue: queue, engineState: engineState, overrideDuration: overrideDuration,
            favoriteState: favoriteState(for: song), imageTag: primaryImageTag(for: song.album.id),
            accountScope: epochTracker.activeScope, writeGuard: writeGuard, engineTick: engineTick
        )
    }
}
