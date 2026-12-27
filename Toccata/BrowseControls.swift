import SwiftUI

/// A single choice among the visible library sections. Keep the title for
/// assistive technology even when the navigation bar already displays it.
struct BrowseScopePicker<Scope: Hashable>: View {
    @Environment(\.colorScheme) private var scheme
    @Environment(\.dynamicTypeSize) private var typeSize
    let title: LocalizedStringKey
    let options: [Scope]
    @Binding var selection: Scope
    let label: (Scope) -> Text

    var body: some View {
        ViewThatFits(in: .horizontal) {
            if !typeSize.isAccessibilitySize {
                HStack(spacing: 0) {
                    ForEach(options, id: \.self) { option in
                        segment(option)
                    }
                }
                .padding(2)
                .background(Color.secondary.opacity(0.14), in: .rect(cornerRadius: 9))
            }

            Picker(title, selection: $selection) {
                ForEach(options, id: \.self) { option in
                    label(option).tag(option)
                }
            }
            .pickerStyle(.menu)
            .labelsHidden()
        }
        .frame(maxWidth: CGFloat(options.count) * 105)
        .accessibilityElement(children: .contain)
        .accessibilityLabel(title)
    }

    private func segment(_ option: Scope) -> some View {
        let selected = option == selection
        return Button {
            selection = option
        } label: {
            // Reserve room for the check so changing scope never moves the
            // other options or makes the picker switch to its menu layout.
            HStack(spacing: 4) {
                Image(systemName: "checkmark")
                    .imageScale(.small)
                    .accessibilityHidden(true)
                label(option)
            }
            .font(.subheadline.weight(.semibold))
            .opacity(selected ? 1 : 0)
            .overlay {
                if !selected { label(option).font(.subheadline) }
            }
            .fixedSize()
            .padding(.horizontal, 6)
            .frame(maxWidth: .infinity, minHeight: segmentHeight)
            .foregroundStyle(selected ? Color.onAccent(in: scheme) : .primary)
            .background(selected ? Color.accentColor : .clear, in: .rect(cornerRadius: 7))
            .contentShape(.rect)
        }
        .buttonStyle(.plain)
        .accessibilityLabel(label(option))
        .accessibilityAddTraits(selected ? .isSelected : [])
    }

    private var segmentHeight: CGFloat {
        #if os(macOS)
        29
        #else
        44
        #endif
    }
}

extension View {
    /// Apply to content actions only. Toolbar buttons retain system sizing.
    func playbackActionStyle() -> some View {
        self
            .buttonStyle(.bordered)
            #if os(iOS)
            .tint(.primary)
            #endif
            .buttonBorderShape(.capsule)
            .controlSize(.large)
            .font(.headline)
    }
}

/// macOS adjusts the label when an inactive window loses its accent fill.
struct PrimaryPlaybackAction: ViewModifier {
    @Environment(\.colorScheme) private var scheme

    func body(content: Content) -> some View {
        content
            .buttonStyle(.borderedProminent)
            #if os(iOS)
            .tint(.accentColor)
            .foregroundStyle(Color.onAccent(in: scheme))
            #endif
    }
}
