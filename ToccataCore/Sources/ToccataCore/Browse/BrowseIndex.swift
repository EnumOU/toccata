import Foundation

/// A–Z + `#` alphabet indexing for fast jumps in the library.
public enum BrowseLetterIndex: Sendable {
    public static let alphabet: [String] = [
        "A", "B", "C", "D", "E", "F", "G", "H", "I", "J", "K", "L", "M",
        "N", "O", "P", "Q", "R", "S", "T", "U", "V", "W", "X", "Y", "Z", "#"
    ]

    private static let posixLocale = Locale(identifier: "en_US_POSIX")

    /// Maps a display or sort string to its index bucket (`"A"`...`"Z"`, or `"#"` for
    /// digits, punctuation, non-Latin scripts, and empty strings).
    public static func letter(for text: String) -> String {
        guard let initial = text.first(where: { !$0.isWhitespace }) else { return "#" }
        let folded = String(initial).folding(
            options: [.diacriticInsensitive, .caseInsensitive, .widthInsensitive], locale: posixLocale
        )
        guard let scalar = folded.unicodeScalars.first else { return "#" }
        if scalar.value >= 97 && scalar.value <= 122 {
            return String(UnicodeScalar(scalar.value - 32)!)
        }
        return "#"
    }

    /// Sort rank placing `A`–`Z` (`0...25`) before `#` (`26`), matching Apple Music / iOS list conventions.
    public static func alphabetRank(for letter: String) -> Int {
        guard let scalar = letter.unicodeScalars.first, scalar.value >= 65 && scalar.value <= 90 else {
            return 26
        }
        return Int(scalar.value - 65)
    }

    /// Ordering for grouping items and resolving requests for missing letters.
    public static func indexTitles(direction: BrowseSortDirection) -> [String] {
        direction == .ascending ? alphabet : Array(alphabet.reversed())
    }
}

/// A single letter-indexed section inside a browsable list.
public struct BrowseIndexSection<Item: Sendable>: Identifiable, Sendable {
    public let id: String
    public let letter: String
    /// Slices retain the shared flat buffer and use its original indices.
    public let items: ArraySlice<Item>
    public let startIndex: Int

    public init(letter: String, items: [Item], startIndex: Int) {
        self.init(letter: letter, slice: items[...], startIndex: startIndex)
    }

    fileprivate init(letter: String, slice: ArraySlice<Item>, startIndex: Int) {
        self.id = letter
        self.letter = letter
        self.items = slice
        self.startIndex = startIndex
    }
}

/// Flattened and letter-sectioned representation of an indexed browse list.
public struct BrowseIndexedList<Item: Sendable>: Sendable {
    public let items: [Item]
    public let sections: [BrowseIndexSection<Item>]
    /// Only the sections in the list, in display order. Each title is a scroll target.
    public let indexTitles: [String]
    public let populatedLetters: Set<String>
    private let orderedAlphabet: [String]
    private let sectionIndexByLetter: [String: Int]

    public init(
        items: [Item],
        sections: [BrowseIndexSection<Item>],
        indexTitles orderedAlphabet: [String]
    ) {
        self.items = items
        // Public callers can supply stale section ranges. Keep the flat rows usable.
        var next = 0
        let valid = sections.allSatisfy { section in
            guard section.startIndex == next, section.items.count <= items.count - next else { return false }
            next += section.items.count
            return true
        }
        let sections = valid && next == items.count ? sections : []
        self.sections = sections
        self.orderedAlphabet = orderedAlphabet
        self.indexTitles = sections.map(\.id)
        self.populatedLetters = Set(indexTitles)
        var lookup: [String: Int] = [:]
        lookup.reserveCapacity(sections.count)
        for (offset, section) in sections.enumerated() {
            lookup[section.letter] = offset
        }
        self.sectionIndexByLetter = lookup
    }

    /// Keep a non-alphabetical order intact, with no jump targets.
    public init(items: [Item]) {
        self.init(items: items, sections: [], indexTitles: [])
    }

    /// Only name-based sorts supply a field to index.
    public init(items: [Item], direction: BrowseSortDirection, indexedBy name: KeyPath<Item, String>?) {
        guard let name else {
            self.init(items: items)
            return
        }
        self = Self.build(from: items, direction: direction) { BrowseLetterIndex.letter(for: $0[keyPath: name]) }
    }

    /// Change the row model while retaining section boundaries and jump targets.
    func map<Row>(_ transform: (Item) -> Row) -> BrowseIndexedList<Row> {
        let rows = items.map(transform)
        let groups = sections.map { section in
            let start = section.startIndex
            return BrowseIndexSection(
                letter: section.letter,
                slice: rows[start..<(start + section.items.count)],
                startIndex: start
            )
        }
        return BrowseIndexedList<Row>(items: rows, sections: groups, indexTitles: orderedAlphabet)
    }

    /// Preserve the input order within each letter, then flatten in alphabet order.
    public static func build(
        from items: [Item],
        direction: BrowseSortDirection,
        letterExtractor: (Item) -> String
    ) -> BrowseIndexedList<Item> {
        build(from: items, direction: direction, item: { $0 }, letterExtractor: letterExtractor)
    }

    static func build<Record>(
        from records: [Record],
        direction: BrowseSortDirection,
        item: (Record) -> Item,
        letterExtractor: (Record) -> String
    ) -> BrowseIndexedList<Item> {
        let titles = BrowseLetterIndex.indexTitles(direction: direction)
        guard !records.isEmpty else {
            return BrowseIndexedList(items: [], sections: [], indexTitles: titles)
        }

        // Group lightweight offsets first. Taking a slice while still appending
        // would force a copy of the entire array at every section boundary.
        var buckets: [String: [Int]] = [:]
        for offset in records.indices {
            buckets[letterExtractor(records[offset]), default: []].append(offset)
        }
        var flattened: [Item] = []
        flattened.reserveCapacity(records.count)
        for letter in titles {
            guard let offsets = buckets[letter] else { continue }
            for offset in offsets { flattened.append(item(records[offset])) }
        }
        var start = 0
        let sections = titles.compactMap { letter -> BrowseIndexSection<Item>? in
            guard let count = buckets[letter]?.count else { return nil }
            defer { start += count }
            return BrowseIndexSection(letter: letter, slice: flattened[start..<(start + count)], startIndex: start)
        }
        return BrowseIndexedList(items: flattened, sections: sections, indexTitles: titles)
    }

    /// A request for a missing letter advances to the next section in sort order,
    /// falling back to the last section if there are no more matches.
    public func targetSectionID(for requestedLetter: String) -> String? {
        guard !sections.isEmpty else { return nil }
        if sectionIndexByLetter[requestedLetter] != nil {
            return requestedLetter
        }
        guard let requestedPos = orderedAlphabet.firstIndex(of: requestedLetter) else {
            return sections.first?.id
        }
        for candidate in orderedAlphabet.dropFirst(requestedPos + 1) {
            if sectionIndexByLetter[candidate] != nil {
                return candidate
            }
        }
        return sections.last?.id
    }

    /// Returns the flat displayed index of the first item in the resolved jump target section.
    public func firstItemIndex(for requestedLetter: String) -> Int? {
        guard let targetID = targetSectionID(for: requestedLetter),
              let sectionOffset = sectionIndexByLetter[targetID] else {
            return nil
        }
        return sections[sectionOffset].startIndex
    }
}
