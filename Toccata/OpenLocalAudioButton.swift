import SwiftUI
import UniformTypeIdentifiers

struct OpenLocalAudioButton: View {
    @Environment(MusicModel.self) private var music
    @State private var choosingFile = false

    var body: some View {
        Button("Open Local File", systemImage: "folder") { choosingFile = true }
            .fileImporter(isPresented: $choosingFile, allowedContentTypes: [.audio]) { result in
                switch result {
                case .success(let url):
                    music.importAndPlayLocalFile(url: url)
                case .failure(let error):
                    music.localFileNotice = error.localizedDescription
                }
            }

        if let notice = music.localFileNotice {
            Label(notice, systemImage: "exclamationmark.triangle")
                .font(.caption)
                .foregroundStyle(.secondary)
        }
    }
}
