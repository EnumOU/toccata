#if os(iOS)
import Observation
import SwiftUI
import UIKit

@MainActor
@Observable
private final class AppearanceAppIconSelection {
    static let shared = AppearanceAppIconSelection()
    private(set) var currentName = UIApplication.shared.alternateIconName
    private(set) var isChanging = false

    private init() {}

    var isSupported: Bool { UIApplication.shared.supportsAlternateIcons }

    func refresh() {
        currentName = UIApplication.shared.alternateIconName
    }

    func select(_ icon: AppearanceAppIcon) async throws {
        guard isSupported, !isChanging, icon.alternateName != currentName else { return }
        isChanging = true
        defer {
            refresh()
            isChanging = false
        }
        try await UIApplication.shared.setAlternateIconName(icon.alternateName)
    }
}

struct AppearanceAppIconSection: View {
    @Environment(\.scenePhase) private var scenePhase
    @State private var showsIconError = false
    private let selection = AppearanceAppIconSelection.shared

    var body: some View {
        if selection.isSupported {
            Section("App Icon") {
                ForEach(AppearanceAppIcon.allCases, id: \.self) { icon in
                    iconRow(icon)
                }
            }
            .onChange(of: scenePhase, initial: true) {
                if scenePhase == .active { selection.refresh() }
            }
            .alert("Couldn’t Change App Icon", isPresented: $showsIconError) {
                Button("OK", role: .cancel) {}
            } message: {
                Text("Try selecting the icon again.")
            }
        }
    }

    private func iconRow(_ icon: AppearanceAppIcon) -> some View {
        let isSelected = icon.alternateName == selection.currentName

        return Button {
            Task {
                do {
                    try await selection.select(icon)
                } catch {
                    showsIconError = true
                }
            }
        } label: {
            HStack(spacing: 12) {
                Image(icon.preview)
                    .resizable()
                    .frame(width: 40, height: 40)
                    .clipShape(.rect(cornerRadius: 9))
                    .accessibilityHidden(true)
                Text(icon.title)
                    .fixedSize(horizontal: false, vertical: true)
                Spacer(minLength: 8)
                if isSelected {
                    Image(systemName: "checkmark")
                        .foregroundStyle(Color.accentColor)
                }
            }
            .foregroundStyle(.primary)
            .frame(minHeight: 44)
            .contentShape(.rect)
        }
        .buttonStyle(.plain)
        .disabled(selection.isChanging)
        .accessibilityLabel(icon.title)
        .accessibilityAddTraits(isSelected ? .isSelected : [])
    }
}
#endif
