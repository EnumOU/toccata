import Foundation

// MARK: - Quick Play & Named Play Models (App Intents / Shortcuts)

/// Quick Play modes exposed via Shortcuts and App Intents.
public enum SystemQuickPlayMode: String, CaseIterable, Codable, Hashable, Sendable, Identifiable {
    case resume
    case shuffleAll
    case shuffleFavorites
    case shuffleDownloads
    case randomAlbum
    case recentlyAdded
    case recentlyPlayed
    case mostPlayed

    public var id: String { rawValue }

    public var displayTitle: String {
        switch self {
        case .resume: return "Resume Playback"
        case .shuffleAll: return "Shuffle All Songs"
        case .shuffleFavorites: return "Shuffle Favorites"
        case .shuffleDownloads: return "Shuffle Downloads"
        case .randomAlbum: return "Play Random Album"
        case .recentlyAdded: return "Play Recently Added"
        case .recentlyPlayed: return "Play Recently Played"
        case .mostPlayed: return "Play Most Played"
        }
    }
}

/// Entity filter for Named Play Shortcuts.
public enum SystemNamedPlayKind: String, CaseIterable, Codable, Hashable, Sendable, Identifiable {
    case any
    case song
    case album
    case artist
    case playlist
    case genre

    public var id: String { rawValue }

    public var displayTitle: String {
        switch self {
        case .any: return "Any"
        case .song: return "Song"
        case .album: return "Album"
        case .artist: return "Artist"
        case .playlist: return "Playlist"
        case .genre: return "Genre"
        }
    }

    var siriSearchType: SiriMediaSearchType {
        switch self {
        case .any: return .unknown
        case .song: return .song
        case .album: return .album
        case .artist: return .artist
        case .playlist: return .playlist
        case .genre: return .genre
        }
    }
}

/// Pure, exclusion-aware planner for Quick Play and Named Play App Intents.
public enum SystemQuickPlayPlanner: Sendable {
    public static func planQuickPlay(
        _ mode: SystemQuickPlayMode,
        in snapshot: SystemActionsLibrarySnapshot
    ) -> SiriPlaybackPlan {
        var generator = SystemRandomNumberGenerator()
        return planQuickPlay(mode, in: snapshot, using: &generator)
    }

    public static func planQuickPlay<G: RandomNumberGenerator>(
        _ mode: SystemQuickPlayMode,
        in snapshot: SystemActionsLibrarySnapshot,
        using generator: inout G
    ) -> SiriPlaybackPlan {
        switch mode {
        case .resume:
            let req = SiriPlayMediaRequest(resumePlayback: true)
            return SiriMediaResolver.planPlayback(for: req, in: snapshot)

        case .shuffleAll:
            let songs = snapshot.eligibleSongs
            guard !songs.isEmpty else {
                return .notFound(String(localized: "No eligible songs are available in your library."))
            }
            let playable = snapshot.playableSongs(in: songs)
            guard !playable.isEmpty else {
                return .unavailableOffline(String(localized: "No downloaded songs are available offline."))
            }
            return .replaceAndPlay(
                songs: playable,
                startIndex: 0,
                shuffled: true,
                source: nil,
                repeatMode: nil,
                summaryTitle: String(localized: "All Songs")
            )

        case .shuffleFavorites:
            let favs = snapshot.eligibleSongs.filter { snapshot.favoriteSongIDs.contains($0.id) }
            guard !favs.isEmpty else {
                return .notFound(String(localized: "You don't have any eligible favorite songs."))
            }
            let playable = snapshot.playableSongs(in: favs)
            guard !playable.isEmpty else {
                return .unavailableOffline(String(localized: "None of your favorite songs are downloaded for offline playback."))
            }
            return .replaceAndPlay(
                songs: playable,
                startIndex: 0,
                shuffled: true,
                source: .favorites,
                repeatMode: nil,
                summaryTitle: String(localized: "Favorites")
            )

        case .shuffleDownloads:
            let downloaded = snapshot.eligibleSongs.filter { snapshot.downloadedSongIDs.contains($0.id) }
            guard !downloaded.isEmpty else {
                return .notFound(String(localized: "No eligible downloaded songs are saved on this device."))
            }
            return .replaceAndPlay(
                songs: downloaded,
                startIndex: 0,
                shuffled: true,
                source: .downloads,
                repeatMode: nil,
                summaryTitle: String(localized: "Downloads")
            )

        case .randomAlbum:
            let eligibleAlbums = snapshot.eligibleAlbums
            guard !eligibleAlbums.isEmpty else {
                return .notFound(String(localized: "No eligible albums are available in your library."))
            }
            let playableAlbums: [(album: Album, songs: [Song])] = eligibleAlbums.compactMap { album in
                let songs = snapshot.playableSongs(in: album.songs)
                return songs.isEmpty ? nil : (album, songs)
            }
            guard let picked = playableAlbums.randomElement(using: &generator) else {
                return .unavailableOffline(String(localized: "No downloaded albums are available offline."))
            }
            return .replaceAndPlay(
                songs: picked.songs,
                startIndex: 0,
                shuffled: false,
                source: .album(picked.album.id),
                repeatMode: nil,
                summaryTitle: picked.album.title
            )

        case .recentlyAdded:
            let sortedAlbums = BrowseEngine.sortAlbums(
                snapshot.eligibleAlbums,
                by: .dateAdded,
                direction: .descending,
                metadata: snapshot.browseMetadata
            )
            let songs = sortedAlbums.flatMap(\.songs)
            guard !songs.isEmpty else {
                return .notFound(String(localized: "No recently added albums are available."))
            }
            let playable = snapshot.playableSongs(in: songs)
            guard !playable.isEmpty else {
                return .unavailableOffline(String(localized: "No recently added songs are downloaded for offline playback."))
            }
            return .replaceAndPlay(
                songs: playable,
                startIndex: 0,
                shuffled: false,
                source: sortedAlbums.first.map { .album($0.id) },
                repeatMode: nil,
                summaryTitle: String(localized: "Recently Added")
            )

        case .recentlyPlayed:
            let eligibleAlbumsByID = Dictionary(
                snapshot.eligibleAlbums.map { ($0.id, $0) },
                uniquingKeysWith: { first, _ in first }
            )
            for album in snapshot.recentlyPlayed {
                if let resolved = eligibleAlbumsByID[album.id] {
                    let playable = snapshot.playableSongs(in: resolved.songs)
                    if !playable.isEmpty {
                        return .replaceAndPlay(
                            songs: playable,
                            startIndex: 0,
                            shuffled: false,
                            source: .album(resolved.id),
                            repeatMode: nil,
                            summaryTitle: resolved.title
                        )
                    }
                }
            }
            let sortedByLastPlayed = BrowseEngine.sortSongs(
                snapshot.eligibleSongs,
                by: .lastPlayed,
                direction: .descending,
                metadata: snapshot.browseMetadata
            ).filter { $0.lastPlayedDate != nil }.map(\.song)

            guard !sortedByLastPlayed.isEmpty else {
                return .notFound(String(localized: "No recently played music is available yet."))
            }
            let playable = snapshot.playableSongs(in: sortedByLastPlayed)
            guard !playable.isEmpty else {
                return .unavailableOffline(String(localized: "Your recently played tracks are not downloaded for offline playback."))
            }
            return .replaceAndPlay(
                songs: playable,
                startIndex: 0,
                shuffled: false,
                source: nil,
                summaryTitle: String(localized: "Recently Played"),
                repeatMode: nil
            )

        case .mostPlayed:
            let sorted = BrowseEngine.sortSongs(
                snapshot.eligibleSongs,
                by: .playCount,
                direction: .descending,
                metadata: snapshot.browseMetadata
            ).map(\.song)
            guard !sorted.isEmpty else {
                return .notFound(String(localized: "No eligible music is available."))
            }
            let playable = snapshot.playableSongs(in: sorted)
            guard !playable.isEmpty else {
                return .unavailableOffline(String(localized: "Your most played songs are not downloaded for offline playback."))
            }
            return .replaceAndPlay(
                songs: playable,
                startIndex: 0,
                shuffled: false,
                source: nil,
                repeatMode: nil,
                summaryTitle: String(localized: "Most Played")
            )
        }
    }

    public static func planNamedPlay(
        query rawQuery: String,
        kind: SystemNamedPlayKind = .any,
        shuffled: Bool? = nil,
        placement: SystemQueuePlacement = .playNow,
        in snapshot: SystemActionsLibrarySnapshot
    ) -> SiriPlaybackPlan {
        let trimmed = rawQuery.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            return .notFound(String(localized: "Enter a song, album, artist, playlist, or genre name."))
        }

        let search: SiriMediaSearchQuery
        switch kind {
        case .genre:
            search = SiriMediaSearchQuery(mediaType: .genre, mediaName: trimmed, genreNames: [trimmed])
        case .artist:
            search = SiriMediaSearchQuery(mediaType: .artist, mediaName: trimmed, artistName: trimmed)
        case .album:
            search = SiriMediaSearchQuery(mediaType: .album, mediaName: trimmed, albumName: trimmed)
        case .song:
            search = SiriMediaSearchQuery(mediaType: .song, mediaName: trimmed)
        case .playlist:
            search = SiriMediaSearchQuery(mediaType: .playlist, mediaName: trimmed)
        case .any:
            search = SiriMediaSearchQuery(mediaType: .unknown, mediaName: trimmed)
        }

        let request = SiriPlayMediaRequest(
            search: search,
            playShuffled: shuffled,
            placement: placement
        )
        return SiriMediaResolver.planPlayback(for: request, in: snapshot, allowsContextualSearch: false)
    }
}

private extension SiriPlaybackPlan {
    static func replaceAndPlay(
        songs: [Song],
        startIndex: Int,
        shuffled: Bool,
        source: RecentPlaybackSource?,
        summaryTitle: String,
        repeatMode: PlaybackQueue.RepeatMode?
    ) -> SiriPlaybackPlan {
        .replaceAndPlay(
            songs: songs,
            startIndex: startIndex,
            shuffled: shuffled,
            source: source,
            repeatMode: repeatMode,
            summaryTitle: summaryTitle
        )
    }
}

// MARK: - Current Track Info Snapshot

/// Safe, redacted current-track snapshot returned by the Current Track Info Shortcut/Intent.
/// Never includes server hostnames, access tokens, or raw account identifiers.
public struct SystemCurrentTrackInfo: Equatable, Hashable, Codable, Sendable {
    public let songID: String
    public let title: String
    public let artist: String
    public let albumTitle: String
    public let albumArtist: String
    public let trackNumber: Int
    public let year: String?
    public let durationSeconds: Double
    public let positionSeconds: Double
    public let isPlaying: Bool
    public let isFavorite: Bool
    public let isDownloaded: Bool
    public let isShuffled: Bool
    public let repeatMode: PlaybackQueue.RepeatMode
    public let formatSummary: String?
    public let nowPlayingURL: URL

    public init(
        songID: String,
        title: String,
        artist: String,
        albumTitle: String,
        albumArtist: String,
        trackNumber: Int,
        year: String?,
        durationSeconds: Double,
        positionSeconds: Double,
        isPlaying: Bool,
        isFavorite: Bool,
        isDownloaded: Bool,
        isShuffled: Bool,
        repeatMode: PlaybackQueue.RepeatMode,
        formatSummary: String?,
        nowPlayingURL: URL = SystemActionsURL.nowPlayingURL
    ) {
        self.songID = songID
        self.title = title
        self.artist = artist
        self.albumTitle = albumTitle
        self.albumArtist = albumArtist
        self.trackNumber = trackNumber
        self.year = year
        self.durationSeconds = max(0, durationSeconds)
        self.positionSeconds = min(max(0, positionSeconds), max(0, durationSeconds))
        self.isPlaying = isPlaying
        self.isFavorite = isFavorite
        self.isDownloaded = isDownloaded
        self.isShuffled = isShuffled
        self.repeatMode = repeatMode
        self.formatSummary = formatSummary
        self.nowPlayingURL = nowPlayingURL
    }

    public static func from(snapshot: SystemActionsLibrarySnapshot) -> SystemCurrentTrackInfo? {
        guard snapshot.hasQueueEntries, let song = snapshot.currentSong else { return nil }
        let year = song.album.year.trimmingCharacters(in: .whitespacesAndNewlines)
        let duration = snapshot.currentDuration > 0 ? snapshot.currentDuration : song.duration
        return SystemCurrentTrackInfo(
            songID: song.id,
            title: song.title,
            artist: song.artist,
            albumTitle: song.album.title,
            albumArtist: song.album.artist,
            trackNumber: song.track.number,
            year: year.isEmpty ? nil : year,
            durationSeconds: duration,
            positionSeconds: snapshot.currentPosition,
            isPlaying: snapshot.isPlaying,
            isFavorite: snapshot.favoriteSongIDs.contains(song.id),
            isDownloaded: snapshot.downloadedSongIDs.contains(song.id),
            isShuffled: snapshot.isShuffled,
            repeatMode: snapshot.repeatMode,
            formatSummary: snapshot.currentTrackFormatSummary
        )
    }

    public var spokenSummary: String {
        if albumTitle.isEmpty {
            return isPlaying
                ? String(localized: "Playing \"\(title)\" by \(artist).")
                : String(localized: "Paused on \"\(title)\" by \(artist).")
        }
        return isPlaying
            ? String(localized: "Playing \"\(title)\" by \(artist) from \(albumTitle).")
            : String(localized: "Paused on \"\(title)\" by \(artist) from \(albumTitle).")
    }
}

// MARK: - Equalizer Preset Selection Helper

public enum SystemEqualizerActionError: Error, LocalizedError, Equatable, Sendable {
    case emptyPresetQuery
    case presetNotFound(String)
    case persistenceFailed(String)

    public var errorDescription: String? {
        switch self {
        case .emptyPresetQuery:
            return String(localized: "Specify an equalizer preset to select.")
        case let .presetNotFound(name):
            return String(localized: "Could not find an equalizer preset named \"\(name)\".")
        case let .persistenceFailed(reason):
            return "Could not save equalizer settings: \(reason)"
        }
    }
}

public enum SystemEqualizerPresetSelector: Sendable {
    /// Resolves a saved EQ preset by UUID (preferred) or case/diacritic-insensitive name.
    public static func resolvePreset(
        id: UUID? = nil,
        name: String? = nil,
        in presets: [EqualizerPreset]
    ) throws -> EqualizerPreset {
        if let id {
            if let direct = presets.first(where: { $0.id == id }) {
                return direct
            }
            throw SystemEqualizerActionError.presetNotFound(name ?? id.uuidString)
        }
        guard let rawName = name?.trimmingCharacters(in: .whitespacesAndNewlines), !rawName.isEmpty else {
            throw SystemEqualizerActionError.emptyPresetQuery
        }
        let targetKey = SiriMediaResolver.normalize(rawName)
        if let exact = presets.first(where: { SiriMediaResolver.normalize($0.name) == targetKey }) {
            return exact
        }
        if let partial = presets.first(where: { SiriMediaResolver.normalize($0.name).contains(targetKey) }) {
            return partial
        }
        throw SystemEqualizerActionError.presetNotFound(rawName)
    }

    /// Selects a saved preset on `controller` without altering the playback queue.
    @MainActor
    @discardableResult
    public static func applyPreset(
        id: UUID? = nil,
        name: String? = nil,
        enableEqualizer: Bool = true,
        on controller: EqualizerSettingsController
    ) throws -> EqualizerPreset {
        let preset = try resolvePreset(id: id, name: name, in: controller.presets)
        do {
            return try controller.selectPreset(id: preset.id, enableEqualizer: enableEqualizer)
        } catch let error as EqualizerPresetError {
            throw SystemEqualizerActionError.persistenceFailed(error.localizedDescription)
        }
    }
}

// MARK: - Verified Primary / Alternate Address Switching Helper

/// Target address slot for the Switch Server Address Shortcut/Intent.
public enum SystemAddressTarget: String, CaseIterable, Codable, Hashable, Sendable, Identifiable {
    case primary
    case alternate
    case toggle

    public var id: String { rawValue }

    public var displayTitle: String {
        switch self {
        case .primary: return "Primary Address"
        case .alternate: return "Alternate Address"
        case .toggle: return "Switch to Other Address"
        }
    }
}

public struct SystemAddressSwitchSummary: Equatable, Sendable {
    public let activeSlot: JellyfinAddressSlot
    public let didSwitch: Bool
    public let serverName: String?

    public init(activeSlot: JellyfinAddressSlot, didSwitch: Bool, serverName: String?) {
        self.activeSlot = activeSlot
        self.didSwitch = didSwitch
        self.serverName = serverName
    }

    public var message: String {
        switch (activeSlot, didSwitch) {
        case (.primary, true): return String(localized: "Switched to primary server address.")
        case (.alternate, true): return String(localized: "Switched to alternate server address.")
        case (.primary, false): return String(localized: "Already using the primary server address.")
        case (.alternate, false): return String(localized: "Already using the alternate server address.")
        }
    }
}

public enum SystemAddressSwitchActionError: Error, LocalizedError, Equatable, Sendable {
    case notSignedIn
    case addressSwitchFailed(JellyfinAddressSwitchError)

    public var errorDescription: String? {
        switch self {
        case .notSignedIn:
            return String(localized: "Sign in to Jellyfin before switching server addresses.")
        case let .addressSwitchFailed(error):
            return error.localizedDescription
        }
    }
}

/// Coordinates verified primary/alternate server address switching through
/// `JellyfinServerAddressManager`, preserving account scope, downloads, and queue.
public enum SystemServerAddressSwitcher: Sendable {
    public static func switchAddress(
        to target: SystemAddressTarget,
        session: JellyfinSession?,
        client: JellyfinClient,
        manager: JellyfinServerAddressManager = .shared,
        onCommit: @escaping @Sendable (JellyfinSession) async throws -> Void
    ) async throws -> SystemAddressSwitchSummary {
        guard let session else {
            throw SystemAddressSwitchActionError.notSignedIn
        }

        let currentConfig: JellyfinServerAddressConfiguration
        do {
            currentConfig = try manager.configuration(for: session)
        } catch let error as JellyfinAddressSwitchError {
            throw SystemAddressSwitchActionError.addressSwitchFailed(error)
        } catch {
            throw SystemAddressSwitchActionError.addressSwitchFailed(.invalidResponse)
        }

        let targetSlot: JellyfinAddressSlot
        switch target {
        case .primary:
            targetSlot = .primary
        case .alternate:
            targetSlot = .alternate
        case .toggle:
            targetSlot = currentConfig.activeSlot.opposite
        }

        if targetSlot == .alternate && currentConfig.alternate == nil {
            throw SystemAddressSwitchActionError.addressSwitchFailed(.alternateAddressNotConfigured)
        }

        if currentConfig.activeSlot == targetSlot {
            return SystemAddressSwitchSummary(
                activeSlot: targetSlot,
                didSwitch: false,
                serverName: session.serverName
            )
        }

        do {
            let result = try await manager.switchSession(
                session,
                to: targetSlot,
                using: client,
                onCommit: onCommit
            )
            return SystemAddressSwitchSummary(
                activeSlot: result.configuration.activeSlot,
                didSwitch: true,
                serverName: result.session.serverName
            )
        } catch let error as JellyfinAddressSwitchError {
            throw SystemAddressSwitchActionError.addressSwitchFailed(error)
        } catch {
            throw SystemAddressSwitchActionError.addressSwitchFailed(.commitFailed(error.localizedDescription))
        }
    }
}
