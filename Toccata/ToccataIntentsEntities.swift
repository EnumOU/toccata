#if canImport(AppIntents)
import AppIntents
import Foundation
import ToccataCore

// MARK: - App Enums

enum QuickPlayOptionAppEnum: String, AppEnum {
    case resume
    case shuffleAll
    case shuffleFavorites
    case shuffleDownloads
    case randomAlbum
    case recentlyAdded
    case recentlyPlayed
    case mostPlayed

    static let typeDisplayRepresentation = TypeDisplayRepresentation(name: "Quick Play Mode")

    static let caseDisplayRepresentations: [QuickPlayOptionAppEnum: DisplayRepresentation] = [
        .resume: DisplayRepresentation(title: "Resume Playback", subtitle: "Continue your current queue"),
        .shuffleAll: DisplayRepresentation(title: "Shuffle All Songs", subtitle: "Shuffle all eligible songs"),
        .shuffleFavorites: DisplayRepresentation(title: "Shuffle Favorites", subtitle: "Shuffle favorite songs"),
        .shuffleDownloads: DisplayRepresentation(title: "Shuffle Downloads", subtitle: "Shuffle saved offline songs"),
        .randomAlbum: DisplayRepresentation(title: "Random Album", subtitle: "Play a random album from your library"),
        .recentlyAdded: DisplayRepresentation(title: "Recently Added", subtitle: "Play your newest albums"),
        .recentlyPlayed: DisplayRepresentation(title: "Recently Played", subtitle: "Return to recently played music"),
        .mostPlayed: DisplayRepresentation(title: "Most Played", subtitle: "Play your most listened tracks")
    ]

    var coreMode: SystemQuickPlayMode {
        switch self {
        case .resume: return .resume
        case .shuffleAll: return .shuffleAll
        case .shuffleFavorites: return .shuffleFavorites
        case .shuffleDownloads: return .shuffleDownloads
        case .randomAlbum: return .randomAlbum
        case .recentlyAdded: return .recentlyAdded
        case .recentlyPlayed: return .recentlyPlayed
        case .mostPlayed: return .mostPlayed
        }
    }
}

enum MediaPlayKindAppEnum: String, AppEnum {
    case any
    case song
    case album
    case artist
    case playlist
    case genre

    static let typeDisplayRepresentation = TypeDisplayRepresentation(name: "Media Kind")

    static let caseDisplayRepresentations: [MediaPlayKindAppEnum: DisplayRepresentation] = [
        .any: "Any",
        .song: "Song",
        .album: "Album",
        .artist: "Artist",
        .playlist: "Playlist",
        .genre: "Genre"
    ]

    var coreKind: SystemNamedPlayKind {
        switch self {
        case .any: return .any
        case .song: return .song
        case .album: return .album
        case .artist: return .artist
        case .playlist: return .playlist
        case .genre: return .genre
        }
    }
}

enum QueuePlacementAppEnum: String, AppEnum {
    case playNow
    case playNext
    case playLater

    static let typeDisplayRepresentation = TypeDisplayRepresentation(name: "Queue Placement")

    static let caseDisplayRepresentations: [QueuePlacementAppEnum: DisplayRepresentation] = [
        .playNow: "Play Now",
        .playNext: "Play Next",
        .playLater: "Play Later"
    ]

    var corePlacement: SystemQueuePlacement {
        switch self {
        case .playNow: return .playNow
        case .playNext: return .playNext
        case .playLater: return .playLater
        }
    }
}

enum ServerAddressTargetAppEnum: String, AppEnum {
    case primary
    case alternate
    case toggle

    static let typeDisplayRepresentation = TypeDisplayRepresentation(name: "Server Address")

    static let caseDisplayRepresentations: [ServerAddressTargetAppEnum: DisplayRepresentation] = [
        .primary: "Primary Address",
        .alternate: "Alternate Address",
        .toggle: "Other Address"
    ]

    var coreTarget: SystemAddressTarget {
        switch self {
        case .primary: return .primary
        case .alternate: return .alternate
        case .toggle: return .toggle
        }
    }
}

// MARK: - Equalizer Preset App Entity

struct EqualizerPresetAppEntity: AppEntity {
    static let typeDisplayRepresentation = TypeDisplayRepresentation(name: "Equalizer Preset")
    static let defaultQuery = EqualizerPresetEntityQuery()

    let id: UUID
    let name: String
    let gainDB: Double

    var displayRepresentation: DisplayRepresentation {
        DisplayRepresentation(
            title: "\(name)",
            subtitle: "Preamp \(EqualizerBandDescriptor.formatDB(gainDB))"
        )
    }

    init(preset: EqualizerPreset) {
        self.id = preset.id
        self.name = preset.name
        self.gainDB = preset.gainDB
    }
}

struct EqualizerPresetEntityQuery: EntityStringQuery {
    func entities(for identifiers: [UUID]) async throws -> [EqualizerPresetAppEntity] {
        await MainActor.run {
            let wanted = Set(identifiers)
            return MusicModel.shared.equalizer.presets
                .filter { wanted.contains($0.id) }
                .map(EqualizerPresetAppEntity.init(preset:))
        }
    }

    func entities(matching string: String) async throws -> [EqualizerPresetAppEntity] {
        await MainActor.run {
            let trimmed = string.trimmingCharacters(in: .whitespacesAndNewlines)
            let presets = MusicModel.shared.equalizer.presets
            guard !trimmed.isEmpty else {
                return presets.map(EqualizerPresetAppEntity.init(preset:))
            }
            let needle = SiriMediaResolver.normalize(trimmed)
            return presets
                .filter { SiriMediaResolver.normalize($0.name).contains(needle) }
                .map(EqualizerPresetAppEntity.init(preset:))
        }
    }

    func suggestedEntities() async throws -> [EqualizerPresetAppEntity] {
        await MainActor.run {
            MusicModel.shared.equalizer.presets.map(EqualizerPresetAppEntity.init(preset:))
        }
    }
}

// MARK: - Current Track Info App Entity

struct CurrentTrackAppEntity: AppEntity {
    static let typeDisplayRepresentation = TypeDisplayRepresentation(name: "Track Info")
    static let defaultQuery = CurrentTrackEntityQuery()

    let id: String

    @Property(title: "Title")
    var title: String

    @Property(title: "Artist")
    var artist: String

    @Property(title: "Album")
    var albumTitle: String

    @Property(title: "Duration (Seconds)")
    var durationSeconds: Double

    @Property(title: "Position (Seconds)")
    var positionSeconds: Double

    @Property(title: "Playing")
    var isPlaying: Bool

    @Property(title: "Favorite")
    var isFavorite: Bool

    @Property(title: "Downloaded")
    var isDownloaded: Bool

    @Property(title: "Format")
    var formatSummary: String?

    @Property(title: "Now Playing URL")
    var nowPlayingURL: URL

    var displayRepresentation: DisplayRepresentation {
        DisplayRepresentation(
            title: "\(title)",
            subtitle: "\(artist) — \(albumTitle)"
        )
    }

    init(id: String, info: SystemCurrentTrackInfo) {
        self.id = id
        self.title = info.title
        self.artist = info.artist
        self.albumTitle = info.albumTitle
        self.durationSeconds = info.durationSeconds
        self.positionSeconds = info.positionSeconds
        self.isPlaying = info.isPlaying
        self.isFavorite = info.isFavorite
        self.isDownloaded = info.isDownloaded
        self.formatSummary = info.formatSummary
        self.nowPlayingURL = info.nowPlayingURL
    }
}

struct CurrentTrackEntityQuery: EntityQuery {
    func entities(for identifiers: [String]) async throws -> [CurrentTrackAppEntity] {
        guard let result = try? await SystemActionsCoordinator.shared.currentTrackResult(),
              identifiers.contains(result.identifier) else { return [] }
        return [CurrentTrackAppEntity(id: result.identifier, info: result.info)]
    }

    func suggestedEntities() async throws -> [CurrentTrackAppEntity] {
        guard let result = try? await SystemActionsCoordinator.shared.currentTrackResult() else { return [] }
        return [CurrentTrackAppEntity(id: result.identifier, info: result.info)]
    }
}
#endif
