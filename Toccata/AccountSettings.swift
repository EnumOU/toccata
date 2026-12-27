import SwiftUI
import ToccataCore

struct JellyfinAccountSheet: View {
    @Environment(MusicModel.self) private var music
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            AccountSettings()
                .formStyle(.grouped)
                .navigationTitle(music.jellyfinSession == nil ? Text("Sign in to Jellyfin") : Text("Jellyfin Account"))
                #if os(iOS)
                .toolbarTitleDisplayMode(.inlineLarge)
                #endif
                .toolbar {
                    ToolbarItem(placement: .cancellationAction) {
                        Button(role: .close) { dismiss() }
                    }
                }
        }
        .galleryAppearance()
        .onChange(of: music.jellyfinSession != nil) { _, connected in
            if connected { dismiss() }
        }
        #if os(macOS)
        .frame(minWidth: 480, idealWidth: 520, minHeight: 420, idealHeight: 520)
        #endif
    }
}

struct AccountSettings: View {
    @Environment(MusicModel.self) private var music

    var guidance: String? = nil
    @State private var password = ""

    var body: some View {
        Form {
            if let guidance {
                Section { Text(guidance).foregroundStyle(.secondary) }
            }
            accountSections
        }
        .onDisappear {
            password = ""
            music.account.cancelQuickConnectSignIn()
        }
        .onChange(of: music.accountGeneration) { password = "" }
    }

    @ViewBuilder private var accountSections: some View {
        if music.signingOut {
            Section { ProgressView("Signing out…") }
        } else {
            JellyfinAccountSection(account: music.account, password: $password)
                .id(music.accountGeneration)
            if music.jellyfinSession != nil || music.account.hasRestorableSession {
                RemoveAccountSection(forgetSession: music.jellyfinSession == nil)
                    .id(music.accountGeneration)
            }
        }
    }
}

private struct RemoveAccountSection: View {
    @Environment(MusicModel.self) private var music
    let forgetSession: Bool
    @State private var confirming = false

    var body: some View {
        let generation = music.accountGeneration
        let title: LocalizedStringKey = forgetSession ? "Forget Saved Session" : "Sign Out"
        Section {
            Button(title, role: .destructive) { confirming = true }
                .alert(
                    forgetSession ? "Forget Saved Session?" : "Sign Out of Jellyfin?",
                    isPresented: $confirming
                ) {
                    Button(title, role: .destructive) {
                        Task {
                            guard music.accountGeneration == generation else { return }
                            await music.signOutOfJellyfin()
                        }
                    }
                    Button("Cancel", role: .cancel) {}
                } message: {
                    let count = music.downloadTransfers.completedCount
                    if count > 0 {
                        Text("Playback and transfers will stop. ^[\(count) downloaded songs](inflect: true) will be removed from this device. Your Jellyfin library won’t change.")
                    } else {
                        Text("Playback and transfers will stop. Downloads for this account will be removed from this device. Your Jellyfin library won’t change.")
                    }
                }
        } footer: {
            Text("Signing out removes this account’s downloads from this device.")
        }
    }
}

struct PlaybackQualitySection: View {
    @Environment(MusicModel.self) private var music

    var body: some View {
        @Bindable var music = music
        @Bindable var downloads = music.downloadTransfers
        Section {
            qualityPicker("Wi-Fi", selection: $music.streamingSettings.wifiQuality)
            qualityPicker("Cellular", selection: $music.streamingSettings.cellularQuality)
            qualityPicker("Downloads", selection: $downloads.downloadQuality)
        } header: {
            #if os(macOS)
            Text("Playback Quality")
            #endif
        } footer: {
            Text("Original plays compatible files directly. Lower limits may require Jellyfin to transcode the audio. Download quality applies to new downloads.")
        }
    }

    private func qualityPicker(_ label: LocalizedStringKey, selection: Binding<StreamingQuality>) -> some View {
        Picker(label, selection: selection) {
            ForEach(StreamingQuality.playbackChoices) { quality in
                Text(quality.title).tag(quality)
            }
        }
        .pickerStyle(.menu)
    }
}
