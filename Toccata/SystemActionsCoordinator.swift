#if canImport(CoreSpotlight)
import CoreSpotlight
#endif
import Foundation
import Observation
import SwiftUI
import ToccataCore

// MARK: - Action Errors & Outcomes

enum SystemActionError: Error, LocalizedError, Equatable, Sendable {
    case signingOut
    case notFound(String)
    case unavailableOffline(String)
    case requiresOnlineAccount(String)
    case accountChanged
    case nothingPlaying
    case operationFailed(String)

    var errorDescription: String? {
        switch self {
        case .signingOut:
            return String(localized: "Toccata is signing out. Wait a moment and try again.")
        case let .notFound(message):
            return message
        case let .unavailableOffline(message):
            return message
        case let .requiresOnlineAccount(message):
            return message
        case .accountChanged:
            return String(localized: "That item belongs to a different Jellyfin account.")
        case .nothingPlaying:
            return String(localized: "Nothing is currently playing in Toccata.")
        case let .operationFailed(message):
            return message
        }
    }
}

struct SystemPlaybackOutcome: Equatable, Sendable {
    let summaryTitle: String
    let trackCount: Int
    let resumed: Bool
    let enqueuedPlacement: PlaybackQueue.EnqueuePlacement?

    var spokenSummary: String {
        if resumed {
            return String(localized: "Resumed \"\(summaryTitle)\".")
        }
        switch enqueuedPlacement {
        case .playNext:
            return String(localized: "Added \"\(summaryTitle)\" to play next.")
        case .playLater:
            return String(localized: "Added \"\(summaryTitle)\" to play later.")
        case nil:
            return String(localized: "Playing \"\(summaryTitle)\".")
        }
    }
}

struct SystemNavigationRequest: Identifiable, Equatable, Sendable {
    let id: UUID
    let route: SystemNavigationRoute
    let accountGeneration: UUID
    let destination: SystemResolvedDestination

    init(
        id: UUID = UUID(),
        route: SystemNavigationRoute,
        accountGeneration: UUID,
        destination: SystemResolvedDestination
    ) {
        self.id = id
        self.route = route
        self.accountGeneration = accountGeneration
        self.destination = destination
    }
}

enum SystemURLHandlingOutcome: Equatable, Sendable {
    case navigated(SystemResolvedDestination)
    case itemUnavailable(SystemNavigationRoute)
    case rejected(SystemURLRejectionReason)
    case signingOut
}

enum SystemUserActivityOutcome: Equatable, Sendable {
    case navigated(SystemResolvedDestination)
    case staleAccountCleanedUp
    case itemUnavailable
    case unhandled
    case signingOut
}

// MARK: - SystemActionsCoordinator

/// App-side `@MainActor @Observable` coordinator bridging SiriKit media intents,
/// App Intents / Shortcuts, CoreSpotlight continuations, and `toccata://` deep links
/// to `MusicModel` and `ToccataCore`.
///
/// Guarantees:
/// - Awaits account and local library restoration before resolving or executing any action.
/// - Respects active exclusions (ignored tracks, disabled music libraries, hidden empty playlists).
/// - Scopes all lookup, Spotlight, and Siri identifiers to the active account.
/// - Preserves the existing playback queue on resume, play-next/play-later, favorites, playlist edits,
///   EQ preset changes, verified server address switching, and failed/rejected requests.
/// - Accepts strictly navigational `toccata://` URLs and blocks unsolicited mutations.
@MainActor @Observable
final class SystemActionsCoordinator {
    static let shared = SystemActionsCoordinator()

    /// Pending navigational request produced by `toccata://` or CoreSpotlight continuation.
    private(set) var pendingNavigation: SystemNavigationRequest?

    /// Last non-fatal notice when a deep link or Spotlight item was unavailable or rejected.
    private(set) var lastNavigationNotice: String?

    @ObservationIgnored private let music: MusicModel
    @ObservationIgnored private let addressManager: JellyfinServerAddressManager

    init(
        music: MusicModel = .shared,
        addressManager: JellyfinServerAddressManager = .shared
    ) {
        self.music = music
        self.addressManager = addressManager
    }

    // MARK: - Restore Gate

    /// Wait for account restoration before resolving an early request.
    func prepareForSystemAction(inBackground: Bool = true) async throws {
        guard !music.signingOut else { throw SystemActionError.signingOut }
        let initialScope = music.libraryScope
        let initialGeneration = music.accountGeneration
        await music.prepareForExternalAccess(inBackground: inBackground)
        try Task.checkCancellation()
        guard !music.signingOut else { throw SystemActionError.signingOut }
        if let initialScope,
           music.libraryScope != initialScope || music.accountGeneration != initialGeneration {
            throw SystemActionError.accountChanged
        }
    }

    // MARK: - Snapshot Construction

    /// Builds an immutable, exclusion-respecting snapshot of `MusicModel`'s current account state.
    func makeLibrarySnapshot(currentTrackOnly: Bool = false) -> SystemActionsLibrarySnapshot {
        let scope = music.libraryScope
        let hasAccountCatalog = scope != nil && scope == music.librarySync.activeScope && music.catalog != nil
        let canReadLibrary = !music.signingOut && (hasAccountCatalog || (scope == nil && music.catalog == nil))
        let includeCatalog = canReadLibrary && !currentTrackOnly
        let library = includeCatalog ? music.library : Library(albums: [], playlists: [])
        let eligibleSongIDs = canReadLibrary ? music.eligibleSongIDs : []
        let resolvePlaylists: (@Sendable () -> [Playlist])?
        if includeCatalog {
            // Capture value types only. Song-only plans never need the edit overlay.
            let edits = scope != nil && music.libraryEditing.activeScope == scope
                ? music.libraryEditing.playlistBrowseInput : nil
            let songs = music.catalog?.songsByItemID ?? [:]
            let filter = music.libraryPreferences.visibilityFilter
            resolvePlaylists = {
                guard let edits else { return filter.filterPlaylists(library.playlists) }
                let playlists = edits.mergedPlaylists(
                    syncedPlaylists: library.playlists, songsByItemID: songs
                ).map { playlist in
                    Playlist(id: playlist.id, title: playlist.title, songs: playlist.songs.filter { song in
                        song.track.jellyfinID == nil || eligibleSongIDs.contains(song.id)
                    })
                }
                return filter.filterPlaylists(playlists)
            }
        } else {
            resolvePlaylists = nil
        }

        let hasQueue = !music.signingOut && music.hasUserQueue
        let currentSong = hasQueue ? music.queue.current : nil
        let formatSummary = currentSong.flatMap { music.trackInfo(for: $0).formatSummary }
        let activeScope = scope.map { AccountScope(libraryScope: $0) }

        return SystemActionsLibrarySnapshot(
            accountScope: activeScope,
            isSignedInOnline: hasAccountCatalog && music.jellyfinSession != nil && !music.signingOut,
            isOffline: music.isOffline,
            library: library,
            resolvePlaylists: resolvePlaylists,
            browseMetadata: includeCatalog ? music.makeBrowseMetadataSnapshot() : .empty,
            albumCollections: includeCatalog ? music.albumCollections : [],
            eligibleSongIDs: eligibleSongIDs,
            favoriteSongIDs: canReadLibrary ? music.favorites : [],
            downloadedSongIDs: canReadLibrary ? music.downloadedSongIDs : [],
            recentlyPlayed: canReadLibrary ? music.recentlyPlayed : [],
            recentSources: canReadLibrary ? music.recentSources : [],
            currentSong: currentSong,
            isPlaying: music.queue.isPlaying,
            currentPosition: music.queue.position,
            currentDuration: currentSong?.duration ?? 0,
            repeatMode: music.queue.repeatMode,
            isShuffled: music.queue.isShuffled,
            hasQueueEntries: hasQueue,
            currentTrackFormatSummary: formatSummary
        )
    }

    // MARK: - Playback Execution

    func executePlaybackPlan(_ plan: SiriPlaybackPlan) throws -> SystemPlaybackOutcome {
        switch plan {
        case .resumeCurrentQueue:
            guard let current = music.queue.current, let first = music.queue.entries.first else {
                throw SystemActionError.nothingPlaying
            }
            let song = music.queue.isAtEnd ? first.song : current
            if song.track.jellyfinID != nil {
                guard music.eligibleSongIDs.contains(song.id) else {
                    throw SystemActionError.notFound(String(localized: "The track is no longer available."))
                }
                if music.isOffline && !music.downloadedSongIDs.contains(song.id) {
                    throw SystemActionError.unavailableOffline(String(localized: "\"\(song.title)\" is not downloaded for offline playback."))
                }
            }
            music.queue.resume()
            return SystemPlaybackOutcome(
                summaryTitle: song.title,
                trackCount: music.queue.entries.count,
                resumed: true,
                enqueuedPlacement: nil
            )

        case let .replaceAndPlay(songs, startIndex, shuffled, source, repeatMode, summaryTitle):
            guard !songs.isEmpty else {
                throw SystemActionError.notFound(String(localized: "No playable tracks found for \"\(summaryTitle)\"."))
            }
            music.play(songs, from: startIndex, shuffled: shuffled, source: source)
            if let repeatMode {
                music.queue.repeatMode = repeatMode
            }
            return SystemPlaybackOutcome(
                summaryTitle: summaryTitle,
                trackCount: songs.count,
                resumed: false,
                enqueuedPlacement: nil
            )

        case let .enqueue(songs, placement, summaryTitle):
            guard !songs.isEmpty else {
                throw SystemActionError.notFound(String(localized: "No playable tracks found for \"\(summaryTitle)\"."))
            }
            _ = music.queue.enqueue(songs, placement: placement)
            return SystemPlaybackOutcome(
                summaryTitle: summaryTitle,
                trackCount: songs.count,
                resumed: false,
                enqueuedPlacement: placement
            )

        case let .unavailableOffline(message):
            throw SystemActionError.unavailableOffline(message)

        case let .notFound(message):
            throw SystemActionError.notFound(message)

        case .accountMismatch:
            throw SystemActionError.accountChanged
        }
    }

    // MARK: - App Intents / Shortcuts Actions

    /// Revalidate after yielding so a plan cannot cross accounts or visibility changes.
    func planSystemAction<Plan: Sendable>(
        _ planner: @escaping @Sendable (SystemActionsLibrarySnapshot) -> Plan
    ) async throws -> Plan {
        let generation = music.accountGeneration
        for _ in 0..<3 {
            try Task.checkCancellation()
            let revision = music.libraryRevision
            let snapshot = makeLibrarySnapshot()
            let plan = await Task.detached(priority: .userInitiated) { planner(snapshot) }.value
            try Task.checkCancellation()
            guard !music.signingOut, generation == music.accountGeneration else {
                throw SystemActionError.accountChanged
            }
            if revision == music.libraryRevision, snapshot.isOffline == music.isOffline,
               snapshot.downloadedSongIDs == music.downloadedSongIDs {
                return plan
            }
        }
        throw SystemActionError.operationFailed(String(localized: "The library is changing. Please try again."))
    }

    func planAndPlay(
        _ planner: @escaping @Sendable (SystemActionsLibrarySnapshot) -> SiriPlaybackPlan
    ) async throws -> SystemPlaybackOutcome {
        let plan = try await planSystemAction(planner)
        return try executePlaybackPlan(plan)
    }

    func performQuickPlay(_ mode: SystemQuickPlayMode) async throws -> SystemPlaybackOutcome {
        try await prepareForSystemAction(inBackground: true)
        return try await planAndPlay { SystemQuickPlayPlanner.planQuickPlay(mode, in: $0) }
    }

    func performNamedPlay(
        query: String,
        kind: SystemNamedPlayKind = .any,
        shuffled: Bool? = nil,
        placement: SystemQueuePlacement = .playNow
    ) async throws -> SystemPlaybackOutcome {
        try await prepareForSystemAction(inBackground: true)
        return try await planAndPlay { snapshot in
            SystemQuickPlayPlanner.planNamedPlay(
                query: query, kind: kind, shuffled: shuffled, placement: placement, in: snapshot
            )
        }
    }

    func currentTrackInfo() async throws -> SystemCurrentTrackInfo {
        try await currentTrackResult().info
    }

    func currentTrackResult() async throws -> (info: SystemCurrentTrackInfo, identifier: String) {
        try await prepareForSystemAction(inBackground: true)
        let snapshot = makeLibrarySnapshot(currentTrackOnly: true)
        guard let info = SystemCurrentTrackInfo.from(snapshot: snapshot) else {
            throw SystemActionError.nothingPlaying
        }
        let identifier = SiriScopedMediaIdentifier(scopeTag: snapshot.scopeTag, kind: .song, rawValue: info.songID)
        return (info, identifier.encoded)
    }

    func selectEqualizerPreset(
        id: UUID? = nil,
        name: String? = nil,
        enableEqualizer: Bool = true
    ) async throws -> EqualizerPreset {
        try await prepareForSystemAction(inBackground: true)
        return try SystemEqualizerPresetSelector.applyPreset(
            id: id,
            name: name,
            enableEqualizer: enableEqualizer,
            on: music.equalizer
        )
    }

    func setEqualizerEnabled(_ enabled: Bool) async throws -> Bool {
        try await prepareForSystemAction(inBackground: true)
        music.equalizer.setEQEnabled(enabled)
        return music.equalizer.eqEnabled
    }

    func switchServerAddress(to target: SystemAddressTarget) async throws -> SystemAddressSwitchSummary {
        try await prepareForSystemAction(inBackground: true)
        let music = self.music
        guard let session = music.jellyfinSession else { throw SystemAddressSwitchActionError.notSignedIn }
        let generation = music.accountGeneration
        return try await SystemServerAddressSwitcher.switchAddress(
            to: target,
            session: session,
            client: music.jellyfinClient,
            manager: addressManager
        ) { [music] verifiedSession in
            try await Self.commitVerifiedAddress(
                verifiedSession, replacing: session, generation: generation, music: music
            )
        }
    }

    private static func commitVerifiedAddress(
        _ verified: JellyfinSession,
        replacing original: JellyfinSession,
        generation: UUID,
        music: MusicModel
    ) async throws {
        guard !music.signingOut, music.accountGeneration == generation else {
            throw JellyfinAddressSwitchError.staleTransition
        }
        try await music.useVerifiedAddress(verified, replacing: original)
    }

    // MARK: - SiriKit Favorites & Playlist Additions (Queue-Preserving)

    func executeSiriAffinityPlan(_ plan: SiriAffinityPlan) async throws -> String {
        switch plan {
        case let .updateFavorite(target, isFavorite, displayTitle):
            let generation = music.accountGeneration
            guard music.jellyfinSession != nil, !music.signingOut else {
                throw SystemActionError.requiresOnlineAccount(String(localized: "Sign in to Jellyfin to update favorites."))
            }
            let updated = await music.setFavorite(isFavorite, for: target)
            guard !music.signingOut, music.accountGeneration == generation else {
                throw SystemActionError.accountChanged
            }
            guard updated else {
                let message = music.libraryPreferences.lastErrorMessage ?? String(localized: "Could not update favorite status on Jellyfin.")
                throw SystemActionError.operationFailed(message)
            }
            return isFavorite ? String(localized: "Favorited \"\(displayTitle)\".") : String(localized: "Removed \"\(displayTitle)\" from favorites.")

        case let .localSongFavorite(song, isFavorite):
            if music.favorites.contains(song.id) != isFavorite {
                music.toggleFavorite(song)
            }
            return isFavorite ? String(localized: "Favorited \"\(song.title)\".") : String(localized: "Removed \"\(song.title)\" from favorites.")

        case .requiresOnlineAccount:
            throw SystemActionError.requiresOnlineAccount(String(localized: "Sign in to Jellyfin while online to update favorites."))

        case let .notFound(message):
            throw SystemActionError.notFound(message)

        case .accountMismatch:
            throw SystemActionError.accountChanged
        }
    }

    func executeSiriAddToPlaylistPlan(_ plan: SiriAddToPlaylistPlan) async throws -> String {
        switch plan {
        case let .add(songs, playlistID, playlistTitle, sourceTitle):
            guard music.jellyfinSession != nil, !music.signingOut else {
                throw SystemActionError.requiresOnlineAccount(String(localized: "Sign in to Jellyfin to edit playlists."))
            }
            let generation = music.accountGeneration
            let result = await music.libraryEditing.addSongs(
                songs,
                toPlaylistID: playlistID,
                playlistTitle: playlistTitle,
                sourceTitle: sourceTitle
            )
            guard !music.signingOut, music.accountGeneration == generation else {
                throw SystemActionError.accountChanged
            }
            guard let result else {
                // Shared UI feedback can belong to a different edit, including a success.
                throw SystemActionError.operationFailed(String(localized: "Could not add to \"\(playlistTitle)\"."))
            }
            let resolvedTitle = result.playlistTitle.isEmpty ? playlistTitle : result.playlistTitle
            return String(localized: "Added \"\(sourceTitle)\" to \"\(resolvedTitle)\".")

        case .requiresOnlineAccount:
            throw SystemActionError.requiresOnlineAccount(String(localized: "Sign in to Jellyfin while online to edit playlists."))

        case let .playlistNotFound(message):
            throw SystemActionError.notFound(message)

        case let .mediaNotFound(message):
            throw SystemActionError.notFound(message)

        case .accountMismatch:
            throw SystemActionError.accountChanged
        }
    }

    // MARK: - Safe URL & CoreSpotlight Navigation

    /// Handles an incoming `toccata://` URL safely without triggering unsolicited playback or mutations.
    @discardableResult
    func handleOpenURL(_ url: URL) async -> SystemURLHandlingOutcome {
        switch SystemActionsURL.parse(url) {
        case let .rejected(reason):
            lastNavigationNotice = String(localized: "Ignored unsupported or unsafe link.")
            return .rejected(reason)

        case let .route(route):
            do {
                try await prepareForSystemAction(inBackground: false)
            } catch {
                return .signingOut
            }
            let resolution: SystemNavigationResolution
            do {
                resolution = try await planSystemAction { SystemNavigationResolver.resolve(route, in: $0) }
            } catch {
                if !Task.isCancelled { lastNavigationNotice = error.localizedDescription }
                return .itemUnavailable(route)
            }
            switch resolution {
            case let .destination(destination):
                lastNavigationNotice = nil
                pendingNavigation = SystemNavigationRequest(
                    route: route, accountGeneration: music.accountGeneration, destination: destination
                )
                return .navigated(destination)

            case let .itemNotFound(missingRoute):
                lastNavigationNotice = String(localized: "That item is not available in the current library.")
                return .itemUnavailable(missingRoute)
            }
        }
    }

    /// Handles an incoming `NSUserActivity` (such as a CoreSpotlight search hit).
    @discardableResult
    func handleUserActivity(_ userActivity: NSUserActivity) async -> SystemUserActivityOutcome {
        #if canImport(CoreSpotlight)
        if userActivity.activityType == CSSearchableItemActionType,
           let identifier = userActivity.userInfo?[CSSearchableItemActivityIdentifier] as? String {
            do {
                try await prepareForSystemAction(inBackground: false)
            } catch {
                return .signingOut
            }
            let continuation: SpotlightContinuationResolution
            let destination: SystemNavigationResolution?
            do {
                (continuation, destination) = try await planSystemAction { snapshot in
                    let result = SpotlightIndexPlanner.resolveContinuation(uniqueIdentifier: identifier, in: snapshot)
                    guard case let .navigate(route) = result else { return (result, nil) }
                    return (result, SystemNavigationResolver.resolve(route, in: snapshot))
                }
            } catch {
                if !Task.isCancelled { lastNavigationNotice = error.localizedDescription }
                return .itemUnavailable
            }
            switch continuation {
            case let .navigate(route):
                guard let destination else { return .itemUnavailable }
                switch destination {
                case let .destination(destination):
                    lastNavigationNotice = nil
                    pendingNavigation = SystemNavigationRequest(
                        route: route, accountGeneration: music.accountGeneration, destination: destination
                    )
                    return .navigated(destination)
                case .itemNotFound:
                    lastNavigationNotice = String(localized: "That item is no longer available in your library.")
                    return .itemUnavailable
                }

            case let .staleAccountScope(scopeStorageKey):
                let generation = music.accountGeneration
                let deleted = await SpotlightIndexer.shared.deleteStaleDomain(scopeStorageKey: scopeStorageKey, music: music)
                guard !music.signingOut, music.accountGeneration == generation else { return .itemUnavailable }
                lastNavigationNotice = String(localized: "That Spotlight item belongs to a different Jellyfin account.")
                return deleted ? .staleAccountCleanedUp : .itemUnavailable

            case .itemUnavailable:
                lastNavigationNotice = String(localized: "That item is hidden or no longer in your library.")
                return .itemUnavailable

            case .invalidIdentifier:
                return .unhandled
            }
        }
        #endif

        if let url = userActivity.webpageURL, url.scheme?.lowercased() == SystemActionsURL.scheme {
            let outcome = await handleOpenURL(url)
            if case let .navigated(destination) = outcome {
                return .navigated(destination)
            }
            return .itemUnavailable
        }

        return .unhandled
    }

    /// Consumes and clears the current pending navigation request.
    func consumePendingNavigation() -> SystemNavigationRequest? {
        defer { pendingNavigation = nil }
        guard let request = pendingNavigation, !music.signingOut,
              request.accountGeneration == music.accountGeneration else { return nil }
        return request
    }

    func clearPendingNavigation() {
        pendingNavigation = nil
    }

    func dismissNavigationNotice() {
        lastNavigationNotice = nil
    }
}

// MARK: - Gallery Navigation

/// Ready-to-use detail view for Gallery navigation destinations produced by `toccata://` or Spotlight.
struct SystemActionDetailDestinationView: View {
    let destination: SystemResolvedDestination

    var body: some View {
        switch destination {
        case let .album(album):
            AlbumView(album: album)
        case let .artist(name, fallbackAlbum):
            ArtistView(artist: name, fallbackAlbum: fallbackAlbum)
        case let .playlist(playlist):
            BrowsePlaylistDetailView(playlist: playlist)
        case let .song(_, album):
            AlbumView(album: album)
        case let .genre(genre):
            BrowseGenreDetailView(genre: genre)
        case let .collection(collection):
            BrowseCollectionDetailView(collection: collection)
        default:
            EmptyView()
        }
    }
}

extension View {
    /// Route Spotlight continuations and custom URLs through the same account checks.
    func systemActionsHandlers(
        coordinator: SystemActionsCoordinator = .shared
    ) -> some View {
        let base = self.onOpenURL { url in
            Task { @MainActor in
                _ = await coordinator.handleOpenURL(url)
            }
        }
        #if canImport(CoreSpotlight)
        return base.onContinueUserActivity(CSSearchableItemActionType) { activity in
            Task { @MainActor in
                _ = await coordinator.handleUserActivity(activity)
            }
        }
        #else
        return base
        #endif
    }
}
