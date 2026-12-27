import SwiftUI

/// A translated segment can be wider than its English equivalent. Keep the
/// full label available as a menu when all the segments won't fit together.
struct AdaptivePicker: ViewModifier {
    @Environment(\.dynamicTypeSize) private var textSize

    func body(content: Content) -> some View {
        ViewThatFits(in: .horizontal) {
            if !textSize.isAccessibilitySize {
                content
                    .pickerStyle(.segmented)
                    .fixedSize(horizontal: true, vertical: false)
            }
            content.pickerStyle(.menu)
        }
        .frame(maxWidth: .infinity)
    }
}
