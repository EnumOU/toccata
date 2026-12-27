import Foundation

/// Presentation arrangement for album and playlist detail headers across iPad and Mac widths.
public enum GalleryHeaderLayoutStyle: String, Equatable, Sendable {
    case stacked
    case sideBySide
}

/// Deterministic layout metrics for detail views (Album / Playlist) across window widths and Dynamic Type sizes.
public struct GalleryDetailLayoutMetrics: Equatable, Sendable {
    public let headerStyle: GalleryHeaderLayoutStyle
    public let coverSize: Double
    public let horizontalPadding: Double
    public let stacksActionButtons: Bool
    public let usesAccessibilityRowLayout: Bool
    public let trackNumberColumnWidth: Double

    public init(
        headerStyle: GalleryHeaderLayoutStyle,
        coverSize: Double,
        horizontalPadding: Double,
        stacksActionButtons: Bool,
        usesAccessibilityRowLayout: Bool,
        trackNumberColumnWidth: Double
    ) {
        self.headerStyle = headerStyle
        self.coverSize = coverSize
        self.horizontalPadding = horizontalPadding
        self.stacksActionButtons = stacksActionButtons
        self.usesAccessibilityRowLayout = usesAccessibilityRowLayout
        self.trackNumberColumnWidth = trackNumberColumnWidth
    }
}

/// Responsive sidebar sizing metrics for `NavigationSplitView`.
public struct GallerySidebarLayoutMetrics: Equatable, Sendable {
    public let minWidth: Double
    public let idealWidth: Double
    public let maxWidth: Double
    public let labelLineLimit: Int

    public init(
        minWidth: Double,
        idealWidth: Double,
        maxWidth: Double,
        labelLineLimit: Int
    ) {
        self.minWidth = minWidth
        self.idealWidth = idealWidth
        self.maxWidth = maxWidth
        self.labelLineLimit = labelLineLimit
    }
}

/// Pure, unit-testable adaptive layout rules for Gallery on iPhone, resizable iPad windows, and Mac.
public enum GalleryLayoutPolicy: Sendable {
    /// Computes adaptive header and row layout metrics for `AlbumView`.
    public static func albumLayout(
        availableWidth: Double,
        isAccessibilityTextSize: Bool
    ) -> GalleryDetailLayoutMetrics {
        let width = max(0, availableWidth)
        let sideBySideThreshold: Double = isAccessibilityTextSize ? 820 : 620
        let headerStyle: GalleryHeaderLayoutStyle = width >= sideBySideThreshold ? .sideBySide : .stacked

        let coverSize: Double
        switch headerStyle {
        case .sideBySide:
            let proportional = width * 0.28
            let cap: Double = isAccessibilityTextSize ? 210 : 240
            coverSize = min(cap, max(176, proportional))
        case .stacked:
            let proportional = width > 0 ? width * 0.62 : 218
            let cap: Double = isAccessibilityTextSize ? 210 : 218
            coverSize = min(cap, max(150, proportional))
        }

        let horizontalPadding: Double = width >= 700 ? 28 : 20
        let stacksActions = shouldStackActionButtons(
            availableWidth: headerStyle == .sideBySide ? max(0, width - coverSize - horizontalPadding * 2 - 24) : width - horizontalPadding * 2,
            isAccessibilityTextSize: isAccessibilityTextSize
        )

        return GalleryDetailLayoutMetrics(
            headerStyle: headerStyle,
            coverSize: coverSize,
            horizontalPadding: horizontalPadding,
            stacksActionButtons: stacksActions,
            usesAccessibilityRowLayout: isAccessibilityTextSize,
            trackNumberColumnWidth: isAccessibilityTextSize ? 40 : 28
        )
    }

    /// Computes adaptive header and row layout metrics for `BrowsePlaylistDetailView`.
    public static func playlistLayout(
        availableWidth: Double,
        isAccessibilityTextSize: Bool
    ) -> GalleryDetailLayoutMetrics {
        let width = max(0, availableWidth)
        let sideBySideThreshold: Double = isAccessibilityTextSize ? 820 : 620
        let headerStyle: GalleryHeaderLayoutStyle = width >= sideBySideThreshold ? .sideBySide : .stacked

        let coverSize: Double
        switch headerStyle {
        case .sideBySide:
            let proportional = width * 0.26
            let cap: Double = isAccessibilityTextSize ? 196 : 220
            coverSize = min(cap, max(160, proportional))
        case .stacked:
            let proportional = width > 0 ? width * 0.56 : 200
            let cap: Double = isAccessibilityTextSize ? 190 : 210
            coverSize = min(cap, max(136, proportional))
        }

        let horizontalPadding: Double = width >= 700 ? 28 : 20
        let stacksActions = shouldStackActionButtons(
            availableWidth: headerStyle == .sideBySide ? max(0, width - coverSize - horizontalPadding * 2 - 24) : width - horizontalPadding * 2,
            isAccessibilityTextSize: isAccessibilityTextSize
        )

        return GalleryDetailLayoutMetrics(
            headerStyle: headerStyle,
            coverSize: coverSize,
            horizontalPadding: horizontalPadding,
            stacksActionButtons: stacksActions,
            usesAccessibilityRowLayout: isAccessibilityTextSize,
            trackNumberColumnWidth: isAccessibilityTextSize ? 40 : 28
        )
    }

    /// Determines whether Play & Shuffle primary action buttons should stack vertically to prevent label clipping.
    public static func shouldStackActionButtons(
        availableWidth: Double,
        isAccessibilityTextSize: Bool
    ) -> Bool {
        isAccessibilityTextSize || (availableWidth > 0 && availableWidth < 270)
    }

    /// Adaptive grid tile minimum width for album and playlist grids across Dynamic Type sizes.
    public static func gridMinimumColumnWidth(
        availableWidth: Double,
        isAccessibilityTextSize: Bool
    ) -> Double {
        if isAccessibilityTextSize {
            return availableWidth > 0 && availableWidth < 400 ? 150 : 185
        }
        return availableWidth >= 900 ? 156 : 138
    }

    /// Adaptive sidebar column sizing so labels remain legible at large Dynamic Type sizes.
    public static func sidebarMetrics(
        scaledBaseWidth: Double,
        isAccessibilityTextSize: Bool
    ) -> GallerySidebarLayoutMetrics {
        let minWidth: Double = isAccessibilityTextSize ? 220 : 200
        let maxWidth: Double = isAccessibilityTextSize ? 380 : 320
        let idealWidth = min(maxWidth, max(minWidth, scaledBaseWidth))
        return GallerySidebarLayoutMetrics(
            minWidth: minWidth,
            idealWidth: idealWidth,
            maxWidth: maxWidth,
            labelLineLimit: isAccessibilityTextSize ? 2 : 1
        )
    }
}
