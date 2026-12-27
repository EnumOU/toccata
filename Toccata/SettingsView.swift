import SwiftUI
import ToccataCore
#if os(macOS)
import Sparkle
#endif

struct SettingsView: View {
    @Environment(MusicModel.self) private var music
    @Environment(\.dismiss) private var dismiss
    @AppStorage(GalleryTheme.storageKey) private var theme = GalleryTheme.system
    @State private var showEqualizer = false
    #if os(macOS)
    var updater: SPUUpdater? = nil
    #endif

    var body: some View {
        settingsContent.galleryFeedback(showsLibraryFeedback: false)
    }

    private var settingsContent: some View {
        #if os(macOS)
        TabView {
            Tab("Account", systemImage: "person.crop.circle") {
                NavigationStack { AccountSettings() }
            }
            Tab("Playback", systemImage: "play.circle") {
                Form {
                    PlaybackQualitySection()
                    playbackSection
                }
            }
            Tab("Library", systemImage: "music.note.list") {
                NavigationStack {
                    if music.libraryScope != nil {
                        Form {
                            librarySections
                            storageSections
                        }
                    } else {
                        ContentUnavailableView(
                            "Library", systemImage: "music.note.list",
                            description: Text("Sign in to Jellyfin to manage sync and downloads.")
                        )
                    }
                }
            }
            Tab("Appearance", systemImage: "circle.lefthalf.filled") {
                Form { AppearanceSection() }
            }
            if let updater {
                Tab("Updates", systemImage: "arrow.down.circle") {
                    MacUpdateSettings(updater: updater)
                }
            }
            Tab("Advanced", systemImage: "gearshape.2") {
                NavigationStack { diagnostics }
            }
        }
        .formStyle(.grouped)
        .galleryAppearance()
        #else
        NavigationStack {
            Form {
                Section {
                    NavigationLink {
                        AccountSettings()
                            .navigationTitle("Jellyfin Account")
                    } label: {
                        HStack(spacing: 12) {
                            Image(systemName: "person.crop.circle.fill")
                                .font(.largeTitle)
                                .foregroundStyle(.tint)
                                .accessibilityHidden(true)
                            VStack(alignment: .leading, spacing: 3) {
                                Text("Jellyfin Account").font(.headline)
                                accountSummary.font(.subheadline).foregroundStyle(.secondary)
                            }
                        }
                        .padding(.vertical, 4)
                    }
                }
                playbackSection
                if music.libraryScope != nil {
                    Section("Library") {
                        NavigationLink {
                            Form { librarySections }
                                .navigationTitle("Library & Sync")
                        } label: {
                            LabeledContent {
                                syncSummary
                            } label: {
                                Label("Library & Sync", systemImage: "arrow.triangle.2.circlepath")
                            }
                        }
                        NavigationLink {
                            Form { storageSections }
                                .navigationTitle("Downloads & Storage")
                        } label: {
                            LabeledContent {
                                if music.downloadTransfers.totalDownloadedBytes > 0 {
                                    Text(music.downloadTransfers.formattedTotalDownloadedSize)
                                }
                            } label: {
                                Label("Downloads & Storage", systemImage: "arrow.down.circle")
                            }
                        }
                    }
                }
                Section {
                    NavigationLink {
                        Form { AppearanceSection() }
                            .navigationTitle("Appearance")
                    } label: {
                        LabeledContent {
                            Text(theme.title)
                        } label: {
                            Label("Appearance", systemImage: "circle.lefthalf.filled")
                        }
                    }
                    NavigationLink {
                        diagnostics
                            .navigationTitle("Diagnostics")
                    } label: {
                        Label("Diagnostics", systemImage: "stethoscope")
                    }
                }
                EnumSupportSections()
            }
            .formStyle(.grouped)
            .navigationTitle("Settings")
            .toolbarTitleDisplayMode(.inlineLarge)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button(role: .confirm) { dismiss() }
                }
            }
        }
        .galleryAppearance()
        #endif
    }

    private var syncSummary: Text {
        let sync = music.librarySync
        if music.isOffline { return Text("Offline") }
        if sync.isSyncing { return Text("Syncing Library") }
        if sync.hasSyncFailures { return Text("Sync incomplete") }
        if sync.lastCompletedSyncDate != nil { return Text("Synced") }
        return Text(sync.statusSummary)
    }

    private var accountSummary: Text {
        if let session = music.jellyfinSession {
            return Text(verbatim: "\(session.userName) · \(session.serverName)")
        } else if music.signingOut {
            return Text("Signing out…")
        } else if music.isOffline {
            return Text("Offline")
        } else if music.account.hasRestorableSession {
            return Text("Retry Saved Session")
        }
        return Text("Sign in to Jellyfin")
    }

    private var playbackSection: some View {
        Section("Playback") {
            #if os(iOS)
            NavigationLink {
                Form { PlaybackQualitySection() }
                    .navigationTitle("Playback Quality")
            } label: {
                Label("Playback Quality", systemImage: "waveform")
            }
            #endif
            Button("Equalizer & Gain", systemImage: "slider.horizontal.3") {
                showEqualizer = true
            }
            .sheet(isPresented: $showEqualizer) { EqualizerView() }
            OpenLocalAudioButton()
            ForEach(music.importedLocalFiles) { file in
                Button {
                    music.playImportedLocalFile(file)
                } label: {
                    HStack {
                        Label(file.title, systemImage: "music.note")
                        Spacer()
                        Text(PlaybackTimeFormatter.format(file.duration))
                            .monospacedDigit()
                            .foregroundStyle(.secondary)
                    }
                }
            }
        }
    }

    @ViewBuilder private var librarySections: some View {
        if music.libraryScope != nil {
            if music.jellyfinSession != nil {
                SettingsLibrarySyncSection(controller: music.librarySync)
            }
            Section {
                LabeledContent("Library Source", value: music.isOffline ? String(localized: "Offline Library") : String(localized: "Synced Jellyfin Library"))
                LabeledContent("Albums", value: "\(music.library.albums.count)")
                LabeledContent("Songs", value: "\(music.library.songs.count)")
            }
            LibraryPreferencesSection(controller: music.libraryPreferences)
        }
    }

    @ViewBuilder private var storageSections: some View {
        if music.libraryScope != nil {
            SettingsDownloadsSection(controller: music.downloadTransfers)
            OfflineStreamCacheControlsSection(
                streamCache: music.streamCache, scope: music.downloadTransfers.activeScope,
                downloadedSongCount: music.downloadedSongIDs.count
            )
        }
    }

    @ViewBuilder private var diagnostics: some View {
        DiagnosticsSection(model: music.diagnostics)
            .id(music.accountGeneration)
    }
}
