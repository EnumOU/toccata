import AppIntents
import SwiftUI
#if os(macOS)
import Sparkle
#endif

@main
struct ToccataApp: App {
    #if os(macOS)
    @NSApplicationDelegateAdaptor(GalleryMacAppDelegate.self) private var macDelegate
    private let updater = MacAppUpdates.controller
    #elseif os(iOS)
    @UIApplicationDelegateAdaptor(ToccataSiriAppDelegate.self) private var siriDelegate
    #endif
    private let music = MusicModel.shared
    @Environment(\.scenePhase) private var scenePhase

    init() {
        SystemLibraryBackgroundRefreshScheduler.shared.register {
            await MusicModel.shared.refreshLibraryInBackground()
        }
    }

    private var gallery: some View {
        GallerySceneRoot()
            #if os(iOS)
            .task { await EnumSupportSections.observeTips() }
            #endif
            .environment(music)
            .task {
                await music.restoreAccount()
                SpotlightIndexer.shared.startObserving(music)
            }
            .onChange(of: music.equalizer.presets, initial: true) {
                ToccataShortcutsProvider.updateAppShortcutParameters()
            }
            .galleryAppearance()
            #if os(macOS)
            .frame(minWidth: 740, minHeight: 540)
            .onReceive(NotificationCenter.default.publisher(for: NSApplication.willTerminateNotification)) { _ in
                music.saveQueue()
            }
            #endif
    }

    // The Mac has one shared Gallery selection and one playback queue.
    // Reopening this scene reveals that selection without creating a second window.
    @SceneBuilder private var galleryScene: some Scene {
        #if os(macOS)
        Window("Toccata", id: GalleryWindowSceneID.main) { gallery }
            .defaultSize(width: 1160, height: 820)
        #else
        WindowGroup(id: GalleryWindowSceneID.main) { gallery }
        #endif
    }

    var body: some Scene {
        galleryScene
            .onChange(of: scenePhase, initial: true) { _, phase in
                #if os(iOS)
                music.downloadTransfers.setForeground(phase == .active)
                #endif
                if phase != .active { music.saveQueue() }
                if phase == .active, music.isOffline {
                    Task { await music.restoreAccount() }
                }
                music.librarySync.handleScenePhaseChange(phase)
            }
            .commands {
                GalleryWindowCommands(music: music)
                #if os(macOS)
                CommandGroup(after: .help) {
                    Link("Get help", destination: EnumSupport.help)
                    Link("Send feedback", destination: EnumSupport.feedback)
                }
                if let updater {
                    CommandGroup(after: .appInfo) {
                        CheckForUpdatesButton(controller: updater)
                    }
                }
                #endif
            }

        #if os(macOS)
        Settings {
            SettingsView(updater: updater?.updater)
                .environment(music)
                .frame(minWidth: 480, idealWidth: 530, minHeight: 450, idealHeight: 640)
        }
        #endif
    }
}

private struct GallerySceneRoot: View {
    #if os(macOS)
    private let window = GalleryWindowSession.shared
    #else
    @State private var window = GalleryWindowSession()
    #endif

    var body: some View {
        GalleryView(windowSession: window)
            .modifier(GalleryLinkHandling(window: window))
            .focusedSceneValue(window)
    }
}
