import Foundation
import ToccataCore

#if os(iOS) && canImport(Intents)
@preconcurrency import Intents
import MediaPlayer
import UIKit

/// SiriKit media intent handler supporting:
/// - `INPlayMediaIntent`: songs, albums, artists, playlists, genres, contextual requests
///   (favorites, downloads, recently added, most played, currently playing), resume, shuffle,
///   repeat mode, and Play Next / Play Later queue preservation.
/// - `INUpdateMediaAffinityIntent`: favoriting / unfavoriting the current song or named
///   song, album, artist, or playlist on Jellyfin while preserving the queue.
/// - `INAddMediaIntent`: adding the current song or named song/album to a named Jellyfin
///   playlist while preserving the queue.
final class SiriMediaIntentHandler: NSObject,
    INPlayMediaIntentHandling,
    INUpdateMediaAffinityIntentHandling,
    INAddMediaIntentHandling,
    @unchecked Sendable
{
    static let shared = SiriMediaIntentHandler()

    /// Returns the shared handler for supported SiriKit media intents, or `nil` for unrelated intents.
    static func handler(for intent: INIntent) -> Any? {
        switch intent {
        case is INPlayMediaIntent, is INUpdateMediaAffinityIntent, is INAddMediaIntent:
            return shared
        default:
            return nil
        }
    }

    // MARK: - INPlayMediaIntentHandling

    func resolveMediaItems(for intent: INPlayMediaIntent) async -> [INPlayMediaMediaItemResolutionResult] {
        guard let snapshot = await Self.snapshotForResolution() else {
            return [.unsupported(forReason: .loginRequired)]
        }
        if let existing = intent.mediaItems, !existing.isEmpty {
            guard Self.hasCurrentScope(existing, in: snapshot) else {
                return [.unsupported(forReason: .loginRequired)]
            }
            return existing.map { .success(with: $0) }
        }

        let query = intent.mediaSearch.map(Self.mapMediaSearch)
        let resolution = SiriMediaResolver.resolvePlayCandidates(
            search: query,
            resumePlayback: intent.resumePlayback,
            in: snapshot
        )

        switch resolution {
        case let .resolved(candidates):
            return candidates.map { .success(with: Self.makeMediaItem(from: $0)) }
        case let .disambiguate(candidates):
            return [.disambiguation(with: candidates.map(Self.makeMediaItem))]
        case .notFound:
            return [.unsupported(forReason: .serviceUnavailable)]
        case .accountMismatch:
            return [.unsupported(forReason: .loginRequired)]
        }
    }

    func resolvePlayShuffled(for intent: INPlayMediaIntent) async -> INBooleanResolutionResult {
        if let value = intent.playShuffled {
            return .success(with: value)
        }
        return .notRequired()
    }

    func resolvePlaybackRepeatMode(for intent: INPlayMediaIntent) async -> INPlaybackRepeatModeResolutionResult {
        switch intent.playbackRepeatMode {
        case .unknown:
            return .notRequired()
        case .none, .all, .one:
            return .success(with: intent.playbackRepeatMode)
        @unknown default:
            return .notRequired()
        }
    }

    func resolveResumePlayback(for intent: INPlayMediaIntent) async -> INBooleanResolutionResult {
        if let value = intent.resumePlayback {
            return .success(with: value)
        }
        return .notRequired()
    }

    func resolvePlaybackQueueLocation(for intent: INPlayMediaIntent) async -> INPlaybackQueueLocationResolutionResult {
        switch intent.playbackQueueLocation {
        case .unknown:
            return .notRequired()
        case .now, .next, .later:
            return .success(with: intent.playbackQueueLocation)
        @unknown default:
            return .notRequired()
        }
    }

    func handle(intent: INPlayMediaIntent) async -> INPlayMediaIntentResponse {
        await handlePlayMediaOnMainActor(intent: intent)
    }

    // MARK: - INUpdateMediaAffinityIntentHandling

    func resolveMediaItems(for intent: INUpdateMediaAffinityIntent) async -> [INUpdateMediaAffinityMediaItemResolutionResult] {
        guard let snapshot = await Self.snapshotForResolution() else {
            return [.unsupported(forReason: .loginRequired)]
        }
        if let existing = intent.mediaItems, !existing.isEmpty {
            guard Self.hasCurrentScope(existing, in: snapshot) else {
                return [.unsupported(forReason: .loginRequired)]
            }
            return existing.map { .success(with: $0) }
        }
        let query = intent.mediaSearch.map(Self.mapMediaSearch)
        if query == nil || query?.isEmpty == true || query?.reference == .currentlyPlaying {
            guard let current = snapshot.currentSong, snapshot.isSongEligible(current) else {
                return [.unsupported(forReason: .serviceUnavailable)]
            }
            let id = SiriScopedMediaIdentifier(scopeTag: snapshot.scopeTag, kind: .song, rawValue: current.id).encoded
            let item = INMediaItem(identifier: id, title: current.title, type: .song, artwork: nil, artist: current.artist)
            return [.success(with: item)]
        }
        let resolution = SiriMediaResolver.resolvePlayCandidates(search: query, resumePlayback: false, in: snapshot)
        switch resolution {
        case let .resolved(candidates):
            return candidates.map { .success(with: Self.makeMediaItem(from: $0)) }
        case let .disambiguate(candidates):
            return [.disambiguation(with: candidates.map(Self.makeMediaItem))]
        case .notFound:
            return [.unsupported(forReason: .serviceUnavailable)]
        case .accountMismatch:
            return [.unsupported(forReason: .loginRequired)]
        }
    }

    func resolveAffinityType(for intent: INUpdateMediaAffinityIntent) async -> INMediaAffinityTypeResolutionResult {
        switch intent.affinityType {
        case .like, .dislike:
            return .success(with: intent.affinityType)
        case .unknown:
            return .needsValue()
        @unknown default:
            return .unsupported()
        }
    }

    func handle(intent: INUpdateMediaAffinityIntent) async -> INUpdateMediaAffinityIntentResponse {
        await handleUpdateAffinityOnMainActor(intent: intent)
    }

    // MARK: - INAddMediaIntentHandling

    func resolveMediaItems(for intent: INAddMediaIntent) async -> [INAddMediaMediaItemResolutionResult] {
        guard let snapshot = await Self.snapshotForResolution(), snapshot.isSignedInOnline else {
            return [.unsupported(forReason: .loginRequired)]
        }
        if let existing = intent.mediaItems, !existing.isEmpty {
            guard Self.hasCurrentScope(existing, in: snapshot) else {
                return [.unsupported(forReason: .loginRequired)]
            }
            return existing.map { .success(with: $0) }
        }
        let query = intent.mediaSearch.map(Self.mapMediaSearch)
        if query?.supportsPlaylistAddition == false {
            return [.unsupported()]
        }
        if query == nil || query?.isEmpty == true || query?.reference == .currentlyPlaying {
            guard let current = snapshot.currentSong, snapshot.isSongEligible(current),
                  current.track.jellyfinID != nil else {
                return [.unsupported(forReason: .serviceUnavailable)]
            }
            let id = SiriScopedMediaIdentifier(scopeTag: snapshot.scopeTag, kind: .song, rawValue: current.id).encoded
            let item = INMediaItem(identifier: id, title: current.title, type: .song, artwork: nil, artist: current.artist)
            return [.success(with: item)]
        }
        let resolution = SiriMediaResolver.resolvePlayCandidates(search: query, resumePlayback: false, in: snapshot)
        switch resolution {
        case let .resolved(candidates):
            return candidates.map { .success(with: Self.makeMediaItem(from: $0)) }
        case let .disambiguate(candidates):
            return [.disambiguation(with: candidates.map(Self.makeMediaItem))]
        case .notFound:
            return [.unsupported(forReason: .serviceUnavailable)]
        case .accountMismatch:
            return [.unsupported(forReason: .loginRequired)]
        }
    }

    func resolveMediaDestination(for intent: INAddMediaIntent) async -> INAddMediaMediaDestinationResolutionResult {
        await resolveAddMediaDestinationOnMainActor(intent: intent)
    }

    func handle(intent: INAddMediaIntent) async -> INAddMediaIntentResponse {
        await handleAddMediaOnMainActor(intent: intent)
    }

    // Keep SiriKit resolution objects on SiriKit's executor. Only the immutable
    // library snapshot crosses the actor boundary.
    @MainActor
    private static func snapshotForResolution() async -> SystemActionsLibrarySnapshot? {
        let coordinator = SystemActionsCoordinator.shared
        do {
            try await coordinator.prepareForSystemAction()
            return coordinator.makeLibrarySnapshot()
        } catch {
            return nil
        }
    }

    // MARK: - MainActor Execution

    @MainActor
    private func handlePlayMediaOnMainActor(intent: INPlayMediaIntent) async -> INPlayMediaIntentResponse {
        let coordinator = SystemActionsCoordinator.shared
        do {
            try await coordinator.prepareForSystemAction(inBackground: true)
        } catch {
            return INPlayMediaIntentResponse(code: .failureRequiringAppLaunch, userActivity: nil)
        }

        let resolvedIDs = (intent.mediaItems ?? []).map { $0.identifier ?? "" }
        let request = SiriPlayMediaRequest(
            resolvedIdentifiers: resolvedIDs,
            search: intent.mediaSearch.map(Self.mapMediaSearch),
            playShuffled: intent.playShuffled,
            repeatMode: Self.mapRepeatMode(intent.playbackRepeatMode),
            resumePlayback: intent.resumePlayback,
            placement: Self.mapQueueLocation(intent.playbackQueueLocation)
        )

        do {
            _ = try await coordinator.planAndPlay { SiriMediaResolver.planPlayback(for: request, in: $0) }
            let response = INPlayMediaIntentResponse(code: .success, userActivity: nil)
            guard let current = MusicModel.shared.queue.current else { throw SystemActionError.nothingPlaying }
            response.nowPlayingInfo = [
                MPMediaItemPropertyTitle: current.title,
                MPMediaItemPropertyArtist: current.artist,
                MPMediaItemPropertyAlbumTitle: current.album.title,
                MPMediaItemPropertyPlaybackDuration: current.duration
            ]
            return response
        } catch let error as SystemActionError {
            switch error {
            case .accountChanged, .requiresOnlineAccount:
                return INPlayMediaIntentResponse(code: .failureRequiringAppLaunch, userActivity: nil)
            case .unavailableOffline, .notFound, .nothingPlaying, .signingOut, .operationFailed:
                return INPlayMediaIntentResponse(code: .failure, userActivity: nil)
            }
        } catch {
            return INPlayMediaIntentResponse(code: .failure, userActivity: nil)
        }
    }

    @MainActor
    private func handleUpdateAffinityOnMainActor(intent: INUpdateMediaAffinityIntent) async -> INUpdateMediaAffinityIntentResponse {
        let coordinator = SystemActionsCoordinator.shared
        do {
            try await coordinator.prepareForSystemAction(inBackground: true)
        } catch {
            return INUpdateMediaAffinityIntentResponse(code: .failureRequiringAppLaunch, userActivity: nil)
        }

        let affinity: SiriAffinityPreference
        switch intent.affinityType {
        case .like:
            affinity = .like
        case .dislike:
            affinity = .dislike
        case .unknown:
            return INUpdateMediaAffinityIntentResponse(code: .failure, userActivity: nil)
        @unknown default:
            return INUpdateMediaAffinityIntentResponse(code: .failure, userActivity: nil)
        }

        let resolvedIDs = (intent.mediaItems ?? []).map { $0.identifier ?? "" }
        let search = intent.mediaSearch.map(Self.mapMediaSearch)
        do {
            let plan = try await coordinator.planSystemAction { snapshot in
                SiriMediaResolver.planAffinityUpdate(
                    resolvedIdentifiers: resolvedIDs, search: search,
                    affinity: affinity, in: snapshot
                )
            }
            _ = try await coordinator.executeSiriAffinityPlan(plan)
            return INUpdateMediaAffinityIntentResponse(code: .success, userActivity: nil)
        } catch let error as SystemActionError {
            if case .requiresOnlineAccount = error {
                return INUpdateMediaAffinityIntentResponse(code: .failureRequiringAppLaunch, userActivity: nil)
            }
            if case .accountChanged = error {
                return INUpdateMediaAffinityIntentResponse(code: .failureRequiringAppLaunch, userActivity: nil)
            }
            return INUpdateMediaAffinityIntentResponse(code: .failure, userActivity: nil)
        } catch {
            return INUpdateMediaAffinityIntentResponse(code: .failure, userActivity: nil)
        }
    }

    @MainActor
    private func resolveAddMediaDestinationOnMainActor(intent: INAddMediaIntent) async -> INAddMediaMediaDestinationResolutionResult {
        let coordinator = SystemActionsCoordinator.shared
        do {
            try await coordinator.prepareForSystemAction(inBackground: true)
        } catch {
            return .unsupported()
        }
        guard let destination = intent.mediaDestination else {
            return .needsValue()
        }
        guard let name = destination.playlistName else {
            return .unsupported(forReason: .playlistNameNotFound)
        }
        guard let resolution = try? await coordinator.planSystemAction({ snapshot -> SiriPlaylistDestinationResolution? in
            guard snapshot.isSignedInOnline else { return nil }
            return SiriMediaResolver.resolveDestinationPlaylist(named: name, in: snapshot)
        }) else { return .unsupported() }
        switch resolution {
        case let .resolved(playlist):
            return .success(with: INMediaDestination.playlist(playlist.title))
        case let .disambiguate(playlists):
            let distinctNames = Set(playlists.map { SiriMediaResolver.normalize($0.title) })
            guard distinctNames.count == playlists.count else {
                return .unsupported(forReason: .playlistNameNotFound)
            }
            return .disambiguation(with: playlists.map { INMediaDestination.playlist($0.title) })
        case .notFound:
            return .unsupported(forReason: .playlistNameNotFound)
        }
    }

    @MainActor
    private func handleAddMediaOnMainActor(intent: INAddMediaIntent) async -> INAddMediaIntentResponse {
        let coordinator = SystemActionsCoordinator.shared
        do {
            try await coordinator.prepareForSystemAction(inBackground: true)
        } catch {
            return INAddMediaIntentResponse(code: .failureRequiringAppLaunch, userActivity: nil)
        }

        let resolvedIDs = (intent.mediaItems ?? []).map { $0.identifier ?? "" }
        let playlistName = intent.mediaDestination?.playlistName
        let search = intent.mediaSearch.map(Self.mapMediaSearch)
        do {
            let plan = try await coordinator.planSystemAction { snapshot in
                SiriMediaResolver.planAddToPlaylist(
                    resolvedIdentifiers: resolvedIDs, search: search,
                    destinationPlaylistName: playlistName, in: snapshot
                )
            }
            _ = try await coordinator.executeSiriAddToPlaylistPlan(plan)
            return INAddMediaIntentResponse(code: .success, userActivity: nil)
        } catch let error as SystemActionError {
            if case .requiresOnlineAccount = error {
                return INAddMediaIntentResponse(code: .failureRequiringAppLaunch, userActivity: nil)
            }
            if case .accountChanged = error {
                return INAddMediaIntentResponse(code: .failureRequiringAppLaunch, userActivity: nil)
            }
            return INAddMediaIntentResponse(code: .failure, userActivity: nil)
        } catch {
            return INAddMediaIntentResponse(code: .failure, userActivity: nil)
        }
    }

    private static func hasCurrentScope(_ items: [INMediaItem], in snapshot: SystemActionsLibrarySnapshot) -> Bool {
        items.allSatisfy { item in
            guard let identifier = item.identifier,
                  let decoded = SiriScopedMediaIdentifier.decode(identifier) else { return false }
            return decoded.scopeTag == snapshot.scopeTag
        }
    }

    // MARK: - SiriKit Type Mapping

    private static func mapMediaSearch(_ search: INMediaSearch) -> SiriMediaSearchQuery {
        let mediaType: SiriMediaSearchType = switch search.mediaType {
        case .song: .song
        case .album: .album
        case .artist: .artist
        case .playlist: .playlist
        case .genre: .genre
        case .music: .music
        default: .unknown
        }

        let sortOrder: SiriMediaSortPreference = switch search.sortOrder {
        case .newest: .newest
        case .oldest: .oldest
        case .best: .best
        case .popular: .popular
        case .recommended, .trending: .recommended
        default: .unknown
        }

        let reference: SiriMediaReferenceKind = switch search.reference {
        case .currentlyPlaying: .currentlyPlaying
        case .my: .my
        default: .unknown
        }

        return SiriMediaSearchQuery(
            mediaType: mediaType,
            sortOrder: sortOrder,
            mediaName: search.mediaName,
            artistName: search.artistName,
            albumName: search.albumName,
            genreNames: search.genreNames ?? [],
            moodNames: search.moodNames ?? [],
            reference: reference,
            mediaIdentifier: search.mediaIdentifier
        )
    }

    private static func mapRepeatMode(_ mode: INPlaybackRepeatMode) -> PlaybackQueue.RepeatMode? {
        switch mode {
        case .none: return .off
        case .all: return .all
        case .one: return .one
        case .unknown: return nil
        @unknown default: return nil
        }
    }

    private static func mapQueueLocation(_ location: INPlaybackQueueLocation) -> SystemQueuePlacement {
        switch location {
        case .next: return .playNext
        case .later: return .playLater
        case .now, .unknown: return .playNow
        @unknown default: return .playNow
        }
    }

    private static func makeMediaItem(from candidate: SiriMediaCandidate) -> INMediaItem {
        let itemType: INMediaItemType = switch candidate.kind {
        case .song: .song
        case .album: .album
        case .artist: .artist
        case .playlist: .playlist
        case .genre: .genre
        case .contextual: .music
        }
        return INMediaItem(
            identifier: candidate.identifier,
            title: candidate.title,
            type: itemType,
            artwork: nil,
            artist: candidate.artist
        )
    }
}

@MainActor
final class ToccataSiriAppDelegate: NSObject, UIApplicationDelegate {
    func application(_ application: UIApplication, handlerFor intent: INIntent) -> Any? {
        SiriMediaIntentHandler.handler(for: intent)
    }
}
#endif
