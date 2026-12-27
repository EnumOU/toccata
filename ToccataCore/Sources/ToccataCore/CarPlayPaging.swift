import Foundation

extension CarPlayListPage {
    /// Keep the first items immediately accessible. Split the remainder into
    /// named ranges, reusing the same CPListTemplate at every level. Row indices
    /// always refer to the full, ordered source, including playlist duplicates.
    static func build(
        route: CarPlayRoute,
        title: String,
        emptyTitle: String,
        count: Int,
        limits: CarPlayLimits,
        secondSection: (start: Int, title: String)? = nil,
        row: (Int) -> CarPlayRow
    ) -> Self {
        let capacity = limits.maximumItemCount
        guard count > 0, capacity > 0, limits.maximumSectionCount > 0 else {
            return Self(route: route.list, title: title, emptyTitle: emptyTitle, sections: [])
        }
        let all = 0..<count
        var route = route
        var indices = all
        var parent: CarPlayRoute?
        if case let .range(previous, requested) = route {
            indices = requested.clamped(to: all)
            if indices.isEmpty || count <= capacity {
                // A sync or a new vehicle limit can invalidate a previously visible range.
                indices = all
                route = route.list
            } else {
                parent = previous
            }
        }

        func link(_ text: String, _ symbol: String, _ destination: CarPlayRoute, detail: String? = nil) -> CarPlayRow {
            CarPlayRow(title: text, detail: detail, icon: .symbol(symbol), action: .open(destination))
        }

        var rows: [CarPlayRow] = []
        var bar: [CarPlayRow] = []
        if capacity <= 2 {
            let start = min(indices.lowerBound, count - 1)
            let end = min(start + capacity, count)
            rows = (start..<end).map(row)
            if start > 0 {
                let lower = max(0, start - capacity)
                let back: CarPlayRoute = lower == 0 ? route.list : .range(parent: route.list, indices: lower..<start)
                bar.append(link(String(localized: "Previous"), "chevron.left", back))
            }
            if end < count {
                bar.append(link(String(localized: "Next"), "chevron.right", .range(parent: route.list, indices: end..<count)))
            }
        } else if let parent {
            rows.append(link(String(localized: "Back"), "arrow.uturn.backward", parent))
            let slots = capacity - 1
            if indices.count <= slots {
                rows += indices.map(row)
            } else {
                // A balanced subdivision bounds the number of taps even on a large library.
                let size = max(slots, 1 + (indices.count - 1) / slots)
                for start in stride(from: indices.lowerBound, to: indices.upperBound, by: size) {
                    let end = min(start + size, indices.upperBound)
                    if end == start + 1 {
                        rows.append(row(start))
                    } else {
                        let first = row(start)
                        let last = row(end - 1)
                        let label = "\(first.title) – \(last.title)"
                        let detail: String
                        if case let .selectSong(_, from, _, _) = first.action,
                           case let .selectSong(_, to, _, _) = last.action {
                            detail = "\(from + 1)–\(to + 1)"
                        } else {
                            detail = "\(start + 1)–\(end)"
                        }
                        rows.append(link(label, "list.bullet", .range(parent: route, indices: start..<end),
                                         detail: detail))
                    }
                }
            }
        } else if count > capacity {
            let start = capacity - 1
            rows = (0..<start).map(row)
            rows.append(link(String(localized: "More"), "ellipsis", .range(parent: route, indices: start..<count),
                             detail: row(start).title))
        } else {
            rows = all.map(row)
        }

        let sections: [CarPlaySection]
        if let secondSection, limits.maximumSectionCount > 1, route == route.list,
           secondSection.start > 0, secondSection.start < rows.count {
            sections = [
                CarPlaySection(rows: Array(rows.prefix(secondSection.start))),
                CarPlaySection(header: secondSection.title, rows: Array(rows.dropFirst(secondSection.start)))
            ]
        } else {
            sections = [CarPlaySection(rows: rows)]
        }
        return Self(route: route, title: title, emptyTitle: emptyTitle, sections: sections, barActions: bar)
    }
}
