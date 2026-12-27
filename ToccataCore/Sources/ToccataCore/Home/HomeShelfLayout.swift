/// A Home shelf can stop on any cover. Paging goes to the adjacent group of
/// covers, backing up the last group just enough to fill the available width.
public struct HomeShelfLayout: Equatable, Sendable {
    public static let spacing = 14.0
    public let columns: Int
    public let itemCount: Int
    public let visibleIndices: Range<Int>

    public init(availableWidth: Double, itemCount: Int, firstVisibleIndex: Int, isAccessibilityTextSize: Bool) {
        // Aim for 156 pt covers, allowing the covers to grow or shrink together.
        let targetWidth = isAccessibilityTextSize ? 236.0 : 156.0
        let idealColumns = (max(0, availableWidth) + Self.spacing) / (targetWidth + Self.spacing)
        columns = max(1, Int(idealColumns.rounded()))
        self.itemCount = itemCount
        let start = min(max(0, firstVisibleIndex), max(0, itemCount - columns))
        visibleIndices = start..<min(start + columns, itemCount)
    }

    public var lastStart: Int { max(0, itemCount - columns) }

    public func coverStride(in viewportWidth: Double) -> Double {
        (viewportWidth + Self.spacing) / Double(columns)
    }

    /// Use the system's projected resting point, but make the first cover easier to reach on iPad.
    public func snapOffset(from origin: Double, proposed: Double, viewportWidth: Double) -> Double {
        let stride = coverStride(in: viewportWidth)
        let start = (origin / stride).rounded()
        var end = (proposed / stride).rounded()
        if end == start {
            let threshold = min(32, stride / 4)
            // An interrupted flick can start between covers. Count only movement past the cover.
            if proposed >= max(origin, start * stride) + threshold {
                end += 1
            } else if proposed <= min(origin, start * stride) - threshold {
                end -= 1
            }
        }
        return min(max(0, end), Double(lastStart)) * stride
    }

    public var previousPage: Int? {
        let start = visibleIndices.lowerBound
        return start > 0 ? (start - 1) / columns * columns : nil
    }

    public var nextPage: Int? {
        let start = visibleIndices.lowerBound
        return start < lastStart ? min((start / columns + 1) * columns, lastStart) : nil
    }
}
