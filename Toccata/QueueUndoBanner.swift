import SwiftUI
import ToccataCore

private struct GalleryFeedback: ViewModifier {
    @Environment(MusicModel.self) private var music
    let enabled: Bool
    let showsLibraryFeedback: Bool
    #if os(macOS)
    @Environment(\.undoManager) private var undoManager
    @State private var registration = QueueUndoRegistration()
    #endif

    func body(content: Content) -> some View {
        content.overlay(alignment: .bottom) {
            if enabled {
                VStack(spacing: 8) {
                    if showsLibraryFeedback, let feedback = music.libraryEditing.feedback {
                        LibraryEditingFeedbackBanner(feedback: feedback) {
                            music.libraryEditing.dismissFeedback()
                        }
                    }
                    if let offer = music.queueUndo {
                        QueueUndoBanner(offer: offer)
                    }
                }
                .padding(.horizontal, 12)
                .padding(.bottom, 12)
                .animation(.easeInOut(duration: 0.18), value: music.libraryEditing.feedback?.id)
                .animation(.easeInOut(duration: 0.18), value: music.queueUndo?.id)
            }
        }
        #if os(macOS)
        .onChange(of: enabled ? music.queueUndo?.id : nil, initial: true) {
            registration.remove()
            if enabled, let offer = music.queueUndo {
                registration.install(offer, music: music, manager: undoManager)
            }
        }
        .onDisappear { registration.remove() }
        #endif
    }
}

private struct QueueUndoBanner: View {
    @Environment(MusicModel.self) private var music
    let offer: PlaybackQueueUndo

    var body: some View {
        let message: LocalizedStringResource = switch offer.action {
        case .replace: "Queue replaced."
        case .clearUpcoming: "Up Next cleared."
        }
        ViewThatFits(in: .horizontal) {
            HStack(spacing: 16) {
                Text(message).fixedSize()
                undoButton(offer)
            }
            VStack(spacing: 4) {
                Text(message)
                undoButton(offer)
            }
        }
        .font(.subheadline)
        .padding(.horizontal, 16)
        .background(.regularMaterial, in: .rect(cornerRadius: 18))
        .shadow(color: .black.opacity(0.14), radius: 8, y: 3)
        .accessibilityElement(children: .contain)
        .onChange(of: offer.id, initial: true) {
            music.announceQueueUndo(id: offer.id, message: String(localized: message))
        }
    }

    private func undoButton(_ offer: PlaybackQueueUndo) -> some View {
        Button {
            music.undoQueueEdit(id: offer.id)
        } label: {
            Text("Undo")
                .fontWeight(.semibold)
                .frame(minWidth: 44, minHeight: 44)
                .contentShape(.rect)
        }
        .buttonStyle(.borderless)
    }
}

#if os(macOS)
/// NSObject preserves target identity when UndoManager removes the expired
/// action without touching the window's other edits.
@MainActor
private final class QueueUndoRegistration: NSObject {
    private weak var manager: UndoManager?

    func install(_ offer: PlaybackQueueUndo, music: MusicModel, manager: UndoManager?) {
        guard let manager else { return }
        self.manager = manager
        let id = offer.id
        manager.registerUndo(withTarget: self) { [weak music] _ in
            music?.undoQueueEdit(id: id)
        }
        manager.setActionName(offer.action == .replace
            ? String(localized: "Replace Queue") : String(localized: "Clear Up Next"))
    }

    func remove() {
        manager?.removeAllActions(withTarget: self)
        manager = nil
    }
}
#endif

extension View {
    func galleryFeedback(enabled: Bool = true, showsLibraryFeedback: Bool = true) -> some View {
        modifier(GalleryFeedback(enabled: enabled, showsLibraryFeedback: showsLibraryFeedback))
    }
}
