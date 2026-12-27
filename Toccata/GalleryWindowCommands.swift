import SwiftUI
import ToccataCore
#if os(macOS)
import AppKit
#endif

#if os(macOS)
/// Bridges macOS Dock-reopen events and menu actions to the single main Gallery window scene
/// so closing the window leaves audio playing in `MusicModel.shared` and reopening restores state.
@MainActor
final class GalleryWindowReopenController {
    static let shared = GalleryWindowReopenController()

    private var openMainWindowAction: (@MainActor () -> Void)?

    func register(openMainWindow: @escaping @MainActor () -> Void) {
        openMainWindowAction = openMainWindow
    }

    /// Activates the singleton Gallery scene, including when another scene is visible.
    @discardableResult
    func reopenMainWindow() -> Bool {
        guard let openMainWindowAction else { return false }
        NSApplication.shared.activate(ignoringOtherApps: true)
        openMainWindowAction()
        return true
    }
}

/// Keeps the Mac app running when the last window closes so playback continues uninterrupted,
/// and reopens the main Gallery window when the Dock icon is clicked.
final class GalleryMacAppDelegate: NSObject, NSApplicationDelegate {
    private var spaceMonitor: Any?

    func applicationDidFinishLaunching(_ notification: Notification) {
        // Decide before menu dispatch, with the live field editor (including secure fields).
        spaceMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { event in
            guard event.charactersIgnoringModifiers == " ",
                  event.modifierFlags.intersection([.command, .control, .option, .shift]).isEmpty,
                  let window = event.window, window == NSApp.keyWindow, window == NSApp.mainWindow,
                  window.attachedSheet == nil, window.sheetParent == nil,
                  !(window.firstResponder is NSTextInputClient),
                  GalleryWindowSession.shared.allowsUnmodifiedSpacePlaybackShortcut,
                  MusicModel.shared.hasUserQueue else { return event }
            if !event.isARepeat { MusicModel.shared.queue.togglePlayback() }
            return nil
        }
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        false
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows _: Bool) -> Bool {
        let handled = MainActor.assumeIsolated {
            GalleryWindowReopenController.shared.reopenMainWindow()
        }
        return !handled
    }
}
#endif

/// Native menu bar and hardware-keyboard commands for macOS and iPadOS Gallery windows.
struct GalleryWindowCommands: Commands {
    let music: MusicModel
    @FocusedValue(GalleryWindowSession.self) private var focusedWindow
    private var windowSession: GalleryWindowSession { focusedWindow ?? .shared }

    #if os(macOS)
    @Environment(\.openWindow) private var openWindow
    #endif

    init(music: MusicModel) {
        self.music = music
    }

    var body: some Commands {
        #if os(macOS)
        CommandGroup(replacing: .newItem) {
            Button("Open Main Window") {
                openMainWindow()
            }
            .keyboardShortcut("0", modifiers: .command)
        }
        #endif

        CommandMenu("Playback") {
            PlaybackMenuItems(
                music: music,
                windowSession: windowSession,
                ensureMainWindowVisible: ensureMainWindowVisible
            )
        }

        CommandMenu("Navigate") {
            Button("Search…") {
                ensureMainWindowVisible()
                windowSession.requestSearchFocus()
            }
            .keyboardShortcut("f", modifiers: .command)

            Button("Search Songs…") {
                ensureMainWindowVisible()
                windowSession.requestTrackSearchFocus()
            }
            .keyboardShortcut("f", modifiers: [.command, .option])

            Divider()

            Button("Home") { selectAndReveal(.home) }
                .keyboardShortcut("1", modifiers: .command)
            Button("Search") { selectAndReveal(.search) }
                .keyboardShortcut("2", modifiers: .command)
            Button("Albums") { selectAndReveal(.albums) }
                .keyboardShortcut("3", modifiers: .command)
            Button("Artists") { selectAndReveal(.artists) }
                .keyboardShortcut("4", modifiers: .command)
            Button("Songs") { selectAndReveal(.songs) }
                .keyboardShortcut("5", modifiers: .command)
            Button("Playlists") { selectAndReveal(.playlists) }
                .keyboardShortcut("6", modifiers: .command)
        }
    }

    // Keep changing labels and availability inside the Playback menu. Rebuilding
    // Commands while AppKit tracks a menu can remove its standard View and Window items.
    private struct PlaybackMenuItems: View {
        let music: MusicModel
        let windowSession: GalleryWindowSession
        let ensureMainWindowVisible: @MainActor () -> Void

        var body: some View {
            Button(music.isQueuePlaying ? String(localized: "Pause") : String(localized: "Play")) {
                music.queue.togglePlayback()
            }
            #if os(macOS)
            .disabled(!music.hasUserQueue)
            #else
            .keyboardShortcut(.space, modifiers: [])
            .disabled(!music.hasUserQueue || !windowSession.allowsUnmodifiedSpacePlaybackShortcut)
            #endif

            Button("Next Song") {
                music.queue.next()
            }
            .keyboardShortcut(.rightArrow, modifiers: .command)
            .disabled(!music.hasUserQueue)

            Button("Previous Song") {
                music.queue.previous()
            }
            .keyboardShortcut(.leftArrow, modifiers: .command)
            .disabled(!music.hasUserQueue)

            Divider()

            Button("Shuffle Library") {
                music.play(music.shuffleLibrarySongs, shuffled: true)
            }
            .keyboardShortcut("s", modifiers: [.command, .shift])
            .disabled(!music.canShuffleLibrary)

            Divider()

            Button(windowSession.isQueuePresented ? String(localized: "Hide Queue") : String(localized: "Show Queue")) {
                ensureMainWindowVisible()
                windowSession.toggleQueue()
            }
            .keyboardShortcut("u", modifiers: [.command, .option])
            .disabled(!music.hasUserQueue)

            Button(windowSession.isPlayerPresented
                ? String(localized: "Hide Now Playing") : String(localized: "Show Now Playing")) {
                ensureMainWindowVisible()
                windowSession.togglePlayer()
            }
            .keyboardShortcut("p", modifiers: [.command, .option])
            .disabled(!music.hasUserQueue)

            Button(windowSession.isEqualizerPresented
                ? String(localized: "Hide Equalizer") : String(localized: "Show Equalizer")) {
                ensureMainWindowVisible()
                windowSession.toggleEqualizer()
            }
            .keyboardShortcut("e", modifiers: [.command, .option])
        }
    }

    private func selectAndReveal(_ section: GallerySection) {
        ensureMainWindowVisible()
        windowSession.selectSection(section)
    }

    private func ensureMainWindowVisible() {
        #if os(macOS)
        openMainWindow()
        #endif
    }

    #if os(macOS)
    private func openMainWindow() {
        NSApplication.shared.activate(ignoringOtherApps: true)
        openWindow(id: GalleryWindowSceneID.main)
    }
    #endif
}
