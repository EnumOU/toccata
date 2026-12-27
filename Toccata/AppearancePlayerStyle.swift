import SwiftUI

struct AppearancePlayerStyle {
    let colorScheme: ColorScheme
    let contrast: ColorSchemeContrast

    var ink: Color { colorScheme == .dark ? .white : .black }
    var surface: Color { colorScheme == .dark ? .black : .white }
    var controlFill: Color { ink.opacity(contrast == .increased ? 0.09 : 0.07) }

    func background(
        image: PlatformImage?,
        palette: AlbumArtworkColorPalette?,
        reduceTransparency: Bool
    ) -> some View {
        return ZStack {
            LinearGradient(
                colors: [
                    wash(palette?.primary),
                    wash(palette?.secondary)
                ],
                startPoint: .topLeading,
                endPoint: .bottomTrailing
            )

            if !reduceTransparency, let image {
                Image(platformImage: image)
                    .resizable()
                    .scaledToFill()
                    .scaleEffect(1.45)
                    .blur(radius: 64, opaque: true)
                    .opacity(contrast == .increased ? 0.03 : 0.08)
            }
        }
        .accessibilityHidden(true)
    }

    private func wash(_ color: AlbumArtworkColorPalette.RGBA?) -> Color {
        let isDark = colorScheme == .dark
        let base = isDark ? 0.04 : 1.0
        let strength = contrast == .increased ? 0.12 : 0.20
        let tint = color ?? .init(red: 0.93, green: 0.35, blue: 0.25)

        // Bound each sRGB channel, including with near-black or near-white covers.
        return Color(
            red: base + (tint.red - base) * strength,
            green: base + (tint.green - base) * strength,
            blue: base + (tint.blue - base) * strength
        )
    }
}
