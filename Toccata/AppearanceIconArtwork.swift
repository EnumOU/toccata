#if os(iOS)
import SwiftUI

enum AppearanceAppIcon: String, CaseIterable {
    // iOS saves the catalog names. Preserve existing selections across artwork changes.
    case runout = "AppIcon"
    case sideA = "AppIcon-Sleeve"
    case gatefold = "AppIcon-AfterHours"

    var alternateName: String? { self == .runout ? nil : rawValue }

    var title: String {
        switch self {
        case .runout: String(localized: "Runout (Default)")
        case .sideA: String(localized: "Side A")
        case .gatefold: String(localized: "Gatefold")
        }
    }

    var preview: ImageResource {
        switch self {
        case .runout: .runoutIconPreview
        case .sideA: .sideAIconPreview
        case .gatefold: .gatefoldIconPreview
        }
    }
}
#endif
