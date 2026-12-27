#if os(macOS)
import Sparkle
import SwiftUI

@MainActor
enum MacAppUpdates {
    static let controller: SPUStandardUpdaterController? = {
        guard let feed = Bundle.main.object(forInfoDictionaryKey: "SUFeedURL") as? String,
              let url = URL(string: feed), url.scheme == "https", url.host() != nil,
              let key = Bundle.main.object(forInfoDictionaryKey: "SUPublicEDKey") as? String,
              Data(base64Encoded: key)?.count == 32 else { return nil }

        return SPUStandardUpdaterController(
            startingUpdater: true, updaterDelegate: nil, userDriverDelegate: nil
        )
    }()
}

struct CheckForUpdatesButton: View {
    let controller: SPUStandardUpdaterController
    @State private var canCheckForUpdates = false

    var body: some View {
        Button("Check for Updates…") { controller.checkForUpdates(nil) }
            .disabled(!canCheckForUpdates)
            .onReceive(controller.updater.publisher(for: \.canCheckForUpdates)) {
                canCheckForUpdates = $0
            }
    }
}

struct MacUpdateSettings: View {
    let updater: SPUUpdater
    @State private var automaticallyChecksForUpdates = false
    @State private var automaticallyDownloadsUpdates = false

    var body: some View {
        Form {
            Toggle("Automatically check for updates", isOn: Binding(
                get: { automaticallyChecksForUpdates },
                set: { updater.automaticallyChecksForUpdates = $0 }
            ))
            Toggle("Automatically install updates", isOn: Binding(
                get: { automaticallyDownloadsUpdates },
                set: { updater.automaticallyDownloadsUpdates = $0 }
            ))
            .disabled(!automaticallyChecksForUpdates)
        }
        .onReceive(updater.publisher(for: \.automaticallyChecksForUpdates)) {
            automaticallyChecksForUpdates = $0
        }
        .onReceive(updater.publisher(for: \.automaticallyDownloadsUpdates)) {
            automaticallyDownloadsUpdates = $0
        }
    }
}
#endif
