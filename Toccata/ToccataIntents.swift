#if canImport(AppIntents)
import AppIntents
import Foundation
import ToccataCore

// MARK: - Quick Play Intent

struct QuickPlayIntent: AudioPlaybackIntent {
    static let title: LocalizedStringResource = "Quick Play"
    static let description = IntentDescription(
        "Start playback in Toccata by resuming, shuffling all songs, favorites, or downloads, or playing a random, recent, or most-played selection."
    )
    static let openAppWhenRun = false

    @Parameter(title: "Mode", default: .shuffleAll)
    var mode: QuickPlayOptionAppEnum

    static var parameterSummary: some ParameterSummary {
        Summary("Quick Play \(\.$mode)")
    }

    func perform() async throws -> some IntentResult & ProvidesDialog {
        let outcome = try await SystemActionsCoordinator.shared.performQuickPlay(mode.coreMode)
        return .result(dialog: IntentDialog(stringLiteral: outcome.spokenSummary))
    }
}

// MARK: - Named Play Intent

struct PlayNamedMediaIntent: AudioPlaybackIntent {
    static let title: LocalizedStringResource = "Play in Toccata"
    static let description = IntentDescription(
        "Play or queue a named song, album, artist, playlist, or genre from your active Toccata library."
    )
    static let openAppWhenRun = false

    @Parameter(title: "Name")
    var query: String

    @Parameter(title: "Kind", default: .any)
    var kind: MediaPlayKindAppEnum

    @Parameter(title: "Shuffle")
    var shuffled: Bool?

    @Parameter(title: "Queue Placement", default: .playNow)
    var placement: QueuePlacementAppEnum

    static var parameterSummary: some ParameterSummary {
        Summary("Play \(\.$query)") {
            \.$kind
            \.$shuffled
            \.$placement
        }
    }

    func perform() async throws -> some IntentResult & ProvidesDialog {
        let outcome = try await SystemActionsCoordinator.shared.performNamedPlay(
            query: query,
            kind: kind.coreKind,
            shuffled: shuffled,
            placement: placement.corePlacement
        )
        return .result(dialog: IntentDialog(stringLiteral: outcome.spokenSummary))
    }
}

// MARK: - Current Track Info Intent

struct GetCurrentTrackInfoIntent: AppIntent {
    static let title: LocalizedStringResource = "Get Current Track Info"
    static let description = IntentDescription(
        "Returns details about the currently loaded or playing track in Toccata."
    )
    static let openAppWhenRun = false

    func perform() async throws -> some IntentResult & ReturnsValue<CurrentTrackAppEntity> & ProvidesDialog {
        let (info, identifier) = try await SystemActionsCoordinator.shared.currentTrackResult()
        let entity = CurrentTrackAppEntity(id: identifier, info: info)
        return .result(value: entity, dialog: IntentDialog(stringLiteral: info.spokenSummary))
    }
}

// MARK: - Equalizer Preset Intent

struct SelectEqualizerPresetIntent: AppIntent {
    static let title: LocalizedStringResource = "Select Equalizer Preset"
    static let description = IntentDescription(
        "Applies a saved six-band equalizer preset in Toccata without interrupting your playback queue."
    )
    static let openAppWhenRun = false

    @Parameter(title: "Preset")
    var preset: EqualizerPresetAppEntity

    @Parameter(title: "Enable Equalizer", default: true)
    var enableEqualizer: Bool

    static var parameterSummary: some ParameterSummary {
        Summary("Select Equalizer Preset \(\.$preset)") {
            \.$enableEqualizer
        }
    }

    func perform() async throws -> some IntentResult & ProvidesDialog {
        let applied = try await SystemActionsCoordinator.shared.selectEqualizerPreset(
            id: preset.id,
            name: preset.name,
            enableEqualizer: enableEqualizer
        )
        return .result(dialog: IntentDialog("Selected equalizer preset \"\(applied.name)\"."))
    }
}

// MARK: - Verified Primary / Alternate Server Address Switching Intent

struct SwitchServerAddressIntent: AppIntent {
    static let title: LocalizedStringResource = "Switch Server Address"
    static let description = IntentDescription(
        "Switches between your primary and alternate Jellyfin server addresses after verifying server identity, preserving your library, downloads, and queue."
    )
    static let openAppWhenRun = false

    @Parameter(title: "Target Address", default: .toggle)
    var target: ServerAddressTargetAppEnum

    static var parameterSummary: some ParameterSummary {
        Summary("Switch Server Address to \(\.$target)")
    }

    func perform() async throws -> some IntentResult & ProvidesDialog {
        let summary = try await SystemActionsCoordinator.shared.switchServerAddress(to: target.coreTarget)
        return .result(dialog: IntentDialog(stringLiteral: summary.message))
    }
}

// MARK: - App Shortcuts Provider

struct ToccataShortcutsProvider: AppShortcutsProvider {
    static var shortcutTileColor: ShortcutTileColor { .orange }

    static var appShortcuts: [AppShortcut] {
        AppShortcut(
            intent: QuickPlayIntent(),
            phrases: [
                "Quick play in \(.applicationName)",
                "\(\.$mode) in \(.applicationName)"
            ],
            shortTitle: "Quick Play",
            systemImageName: "play.circle.fill"
        )
        AppShortcut(
            intent: PlayNamedMediaIntent(),
            phrases: [
                "Play music in \(.applicationName)"
            ],
            shortTitle: "Play in Toccata",
            systemImageName: "music.note"
        )
        AppShortcut(
            intent: GetCurrentTrackInfoIntent(),
            phrases: [
                "What's playing in \(.applicationName)",
                "Current track info in \(.applicationName)"
            ],
            shortTitle: "Current Track",
            systemImageName: "info.circle"
        )
        AppShortcut(
            intent: SelectEqualizerPresetIntent(),
            phrases: [
                "Select equalizer preset in \(.applicationName)",
                "Use \(\.$preset) in \(.applicationName)"
            ],
            shortTitle: "Equalizer Preset",
            systemImageName: "slider.vertical.3"
        )
        AppShortcut(
            intent: SwitchServerAddressIntent(),
            phrases: [
                "Switch server address in \(.applicationName)",
                "Use \(\.$target) in \(.applicationName)"
            ],
            shortTitle: "Switch Address",
            systemImageName: "arrow.left.arrow.right.circle"
        )
    }
}
#endif
