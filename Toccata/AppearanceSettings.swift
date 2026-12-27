import SwiftUI
#if os(iOS)
import UIKit
#endif

enum GalleryTheme: String, CaseIterable {
    static let storageKey = "appearance"

    // Preserve values written by earlier versions of Settings.
    case system = "System"
    case light = "Light"
    case dark = "Dark"

    var title: String {
        switch self {
        case .system: String(localized: "System")
        case .light: String(localized: "Light")
        case .dark: String(localized: "Dark")
        }
    }

    var colorScheme: ColorScheme? {
        switch self {
        case .system: nil
        case .light: .light
        case .dark: .dark
        }
    }
}

private struct GalleryAppearanceModifier: ViewModifier {
    @AppStorage(GalleryTheme.storageKey) private var theme = GalleryTheme.system

    func body(content: Content) -> some View {
        content.preferredColorScheme(theme.colorScheme)
    }
}

extension View {
    func galleryAppearance() -> some View {
        modifier(GalleryAppearanceModifier())
    }
}

struct AppearanceSection: View {
    @AppStorage(GalleryTheme.storageKey) private var theme = GalleryTheme.system

    var body: some View {
        Section {
            Picker("Theme", selection: $theme) {
                ForEach(GalleryTheme.allCases, id: \.self) { theme in
                    Text(theme.title).tag(theme)
                }
            }
        }
        #if os(iOS)
        AppearanceAppIconSection()
        #endif
    }
}
