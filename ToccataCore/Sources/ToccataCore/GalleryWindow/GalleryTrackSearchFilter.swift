import Foundation

/// Pure, multi-token, case- and diacritic-insensitive track filter for in-view song search (Mac & iPad).
/// Preserves original occurrence indices while re-indexing `displayedIndex` contiguously for queue playback.
public enum GalleryTrackSearchFilter: Sendable {
    private static let posixLocale = Locale(identifier: "en_US_POSIX")

    /// Filters sorted `BrowseSongItem` entries against `query`, matching across title, sort name,
    /// artist, album title, album artist, release year, and genres.
    public static func filter(
        _ items: [BrowseSongItem],
        query: String
    ) -> [BrowseSongItem] {
        filter(items, query: query, checkCancellation: {})
    }

    @concurrent public static func matches(
        in items: [BrowseSongItem], query: String
    ) async throws -> [BrowseSongItem] {
        try filter(items, query: query, checkCancellation: Task.checkCancellation)
    }

    private static func filter(
        _ items: [BrowseSongItem], query: String, checkCancellation: () throws -> Void
    ) rethrows -> [BrowseSongItem] {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return items }

        let foldedQuery = normalize(trimmed)
        let tokens = foldedQuery.split(whereSeparator: { $0.isWhitespace }).map(String.init)
        guard !tokens.isEmpty else { return items }

        var matched: [BrowseSongItem] = []
        matched.reserveCapacity(min(items.count, 128))

        for item in items {
            try checkCancellation()
            guard matches(item: item, tokens: tokens) else { continue }
            matched.append(
                BrowseSongItem(
                    originalIndex: item.originalIndex,
                    displayedIndex: matched.count,
                    song: item.song,
                    sortName: item.sortName,
                    playCount: item.playCount,
                    releaseDate: item.releaseDate,
                    releaseYear: item.releaseYear,
                    lastPlayedDate: item.lastPlayedDate,
                    dateCreated: item.dateCreated,
                    genres: item.genres,
                    isFavorite: item.isFavorite,
                    discNumber: item.discNumber
                )
            )
        }
        return matched
    }

    private static func matches(item: BrowseSongItem, tokens: [String]) -> Bool {
        var fields: [String] = [
            item.song.title,
            item.sortName,
            item.song.artist,
            item.song.album.title,
            item.song.album.artist,
            item.song.album.year
        ]
        if let releaseYear = item.releaseYear {
            fields.append(String(releaseYear))
        }
        if !item.genres.isEmpty {
            fields.append(contentsOf: item.genres)
        }
        let normalizedFields = fields.map(normalize).filter { !$0.isEmpty }
        return tokens.allSatisfy { token in
            normalizedFields.contains { $0.contains(token) }
        }
    }

    private static func normalize(_ text: String) -> String {
        text.trimmingCharacters(in: .whitespacesAndNewlines)
            .folding(options: [.diacriticInsensitive, .caseInsensitive], locale: posixLocale)
    }
}
