import SwiftUI
import ToccataCore

// Use the measured scroll viewport, which excludes any permanent vertical scrollbar.
private struct ShelfViewport: Equatable {
    let firstIndex: Int
    let stride: CGFloat
}

#if os(iOS)
private struct PadShelfSnap: ScrollTargetBehavior {
    let layout: HomeShelfLayout

    func updateTarget(_ target: inout ScrollTarget, context: TargetContext) {
        // Explicit targets from the page buttons and keyboard already identify a cover.
        guard target.anchor == nil else { return }
        target.rect.origin.x = layout.snapOffset(
            from: context.originalTarget.rect.minX,
            proposed: target.rect.minX,
            viewportWidth: context.containerSize.width
        )
    }
}
#endif

/// Shared by the artwork rows on Home. The heading opens the complete collection.
struct HomeShelf<Item: Identifiable, Destination: View, Tile: View>: View where Item.ID: Sendable {
    let title: String
    let items: ArraySlice<Item>
    let width: CGFloat
    let gutter: CGFloat
    @ViewBuilder let destination: () -> Destination
    @ViewBuilder let tile: (Int, Item) -> Tile

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.dynamicTypeSize) private var typeSize
    @Environment(\.layoutDirection) private var direction
    @State private var position = ScrollPosition(idType: Item.ID.self)
    @State private var viewport = ShelfViewport(firstIndex: 0, stride: 1)
    @State private var isHovering = false
    @State private var isScrolling = false
    @FocusState private var isFocused: Bool
    #if os(macOS)
    @Environment(\.isFocusEffectEnabled) private var tileFocusEffectsEnabled
    @GestureState private var dragOrigin: Int?
    #endif

    var body: some View {
        let page = HomeShelfLayout(
            availableWidth: width,
            itemCount: items.count,
            firstVisibleIndex: viewport.firstIndex,
            isAccessibilityTextSize: typeSize.isAccessibilitySize
        )
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 8) {
                NavigationLink(destination: destination) {
                    HStack(spacing: 5) {
                        Text(title).font(.title2.bold())
                        Image(systemName: "chevron.forward")
                            .font(.headline.weight(.bold))
                            .foregroundStyle(.secondary)
                    }
                    .frame(minHeight: 44)
                    .contentShape(.rect)
                }
                .buttonStyle(.plain)
                .accessibilityAddTraits(.isHeader)
                .layoutPriority(1)

                Spacer(minLength: 0)
                if page.lastStart > 0 {
                    pagingControls(page)
                }
            }

            ScrollView(.horizontal) {
                LazyHStack(alignment: .top, spacing: HomeShelfLayout.spacing) {
                    ForEach(items.enumerated(), id: \.element.id) { index, item in
                        tile(index, item)
                            .containerRelativeFrame(.horizontal, count: page.columns, spacing: HomeShelfLayout.spacing)
                    }
                }
                .scrollTargetLayout()
                #if os(macOS)
                // Keep keyboard focus visible on individual tiles when hiding the shelf ring.
                .environment(\.isFocusEffectEnabled, tileFocusEffectsEnabled)
                #endif
            }
            .scrollIndicators(.never, axes: .horizontal)
            .scrollBounceBehavior(.basedOnSize, axes: .horizontal)
            .scrollTargetBehavior(snapBehavior(for: page))
            .scrollPosition($position, anchor: .leading)
            .onChange(of: page.columns) {
                // Keep the leading cover in place when a resize adds or removes columns.
                scroll(to: page.visibleIndices.lowerBound, in: page, animated: false)
            }
            .onScrollGeometryChange(for: ShelfViewport.self) { geometry in
                let stride = page.coverStride(in: geometry.containerSize.width)
                let offset = geometry.contentOffset.x + geometry.contentInsets.leading
                return ShelfViewport(firstIndex: Int((offset / stride).rounded()), stride: stride)
            } action: { _, visible in
                viewport = visible
            }
            .onScrollPhaseChange { _, phase in isScrolling = phase.isScrolling }
            .mask {
                if isScrolling && !reduceMotion {
                    LinearGradient(
                        stops: [
                            .init(color: .clear, location: 0), .init(color: .black, location: 0.04),
                            .init(color: .black, location: 0.96), .init(color: .clear, location: 1)
                        ],
                        startPoint: .leading, endPoint: .trailing
                    )
                } else {
                    Color.black
                }
            }
            #if os(macOS)
            .highPriorityGesture(mouseDrag(page), isEnabled: page.lastStart > 0)
            #endif
            .focusable(page.lastStart > 0)
            .focused($isFocused)
            #if os(macOS)
            .focusEffectDisabled()
            #endif
        }
        .onHover { isHovering = $0 }
        .onKeyPress(keys: [.leftArrow, .rightArrow, .pageUp, .pageDown, .home, .end]) { key in
            guard page.lastStart > 0, key.modifiers.intersection([.command, .option, .control, .shift]).isEmpty else {
                return .ignored
            }
            switch key.key {
            case .leftArrow, .rightArrow:
                let forward = (key.key == .rightArrow) == (direction == .leftToRight)
                scroll(to: page.visibleIndices.lowerBound + (forward ? 1 : -1), in: page)
            case .pageUp: scroll(to: page.previousPage, in: page)
            case .pageDown: scroll(to: page.nextPage, in: page)
            case .home: scroll(to: 0, in: page)
            case .end: scroll(to: page.lastStart, in: page)
            default: return .ignored
            }
            return .handled
        }
        .padding(.horizontal, gutter)
    }

    private func snapBehavior(for page: HomeShelfLayout) -> some ScrollTargetBehavior {
        #if os(iOS)
        if UIDevice.current.userInterfaceIdiom == .pad {
            return AnyScrollTargetBehavior(PadShelfSnap(layout: page))
        }
        #endif
        return AnyScrollTargetBehavior(.viewAligned(anchor: .leading))
    }

    @ViewBuilder
    private func pagingControls(_ page: HomeShelfLayout) -> some View {
        let range = page.visibleIndices
        let label = range.count == 1
            ? Text("\(range.upperBound) of \(page.itemCount)")
            : Text("\(range.lowerBound + 1)–\(range.upperBound) of \(page.itemCount)")
        let showRange = isHovering || isFocused || isScrolling
        ViewThatFits(in: .horizontal) {
            label.font(.caption)
                .monospacedDigit()
                .foregroundStyle(.secondary)
                .fixedSize()
            Color.clear.frame(width: 0, height: 0)
        }
        .opacity(showRange ? 1 : 0)
        .animation(reduceMotion ? nil : .easeInOut(duration: 0.15), value: showRange)
        .accessibilityHidden(true)

        HStack(spacing: 0) {
            pageButton("Previous page of \(title)", symbol: "chevron.backward", target: page.previousPage, in: page)
                .accessibilityValue(label)
            Divider().frame(height: 14)
            pageButton("Next page of \(title)", symbol: "chevron.forward", target: page.nextPage, in: page)
                .accessibilityValue(label)
        }
        .fixedSize()
        .background(Color.primary.opacity(0.055), in: .capsule)
    }

    private func pageButton(_ name: LocalizedStringKey, symbol: String, target: Int?, in page: HomeShelfLayout) -> some View {
        Button {
            scroll(to: target, in: page)
        } label: {
            Image(systemName: symbol)
                .font(.subheadline.weight(.semibold))
                #if os(macOS)
                .frame(width: 30, height: 26)
                #else
                .frame(width: 44, height: 44)
                #endif
                .contentShape(.rect)
        }
        .buttonStyle(.plain)
        .accessibilityLabel(name)
        .help(name)
        .disabled(target == nil)
    }

    private func scroll(to index: Int?, in page: HomeShelfLayout, animated: Bool = true) {
        guard let index, !items.isEmpty else { return }
        let item = items[items.startIndex + min(max(index, 0), page.lastStart)]
        withAnimation(reduceMotion || !animated ? nil : .smooth(duration: 0.28)) {
            position.scrollTo(id: item.id, anchor: .leading)
        }
    }

    #if os(macOS)
    // Keep trackpad scrolling native. Only a deliberate mouse drag takes over from a tile click.
    private func mouseDrag(_ page: HomeShelfLayout) -> some Gesture {
        let stride = viewport.stride
        let sign: CGFloat = direction == .leftToRight ? -1 : 1
        return DragGesture(minimumDistance: 6, coordinateSpace: .global)
            .updating($dragOrigin) { _, origin, _ in
                if origin == nil { origin = page.visibleIndices.lowerBound }
            }
            .onChanged { value in
                let start = dragOrigin ?? page.visibleIndices.lowerBound
                let x = CGFloat(start) * stride + sign * value.translation.width
                position.scrollTo(x: min(max(x, 0), CGFloat(page.lastStart) * stride))
            }
            .onEnded { value in
                guard let start = dragOrigin else { return }
                let delta = Int((sign * value.translation.width / stride).rounded())
                scroll(to: start + delta, in: page)
            }
    }
    #endif
}
