import Foundation

/// Shared by the library lists, album and artist detail views.
public enum MetadataCountFormatter {
    public static func songs(_ count: Int) -> String {
        count == 1 ? String(localized: "1 song") : String(localized: "\(count) songs")
    }

    public static func albums(_ count: Int) -> String {
        count == 1 ? String(localized: "1 album") : String(localized: "\(count) albums")
    }
}

public enum AudioMetadataFormatter {
    public static func sampleRate(_ hz: Double, locale: Locale = .current) -> String {
        let whole = hz.truncatingRemainder(dividingBy: 1000) == 0
        return String(format: whole ? "%.0f kHz" : "%.1f kHz", locale: locale, hz / 1000)
    }

    public static func channels(_ count: Int) -> String {
        String(localized: "\(count) ch")
    }
}

// MARK: - Duration & File Size Formatting

public enum MetadataDurationFormatter: Sendable {
    static func knownDuration(_ seconds: Double) -> Double {
        seconds.isFinite && seconds > 0 ? seconds : 0
    }

    /// Formats an individual track duration as `m:ss` or `h:mm:ss`.
    public static func formatTrack(_ seconds: Double) -> String {
        guard let total = Int(exactly: knownDuration(seconds).rounded(.down)) else { return "0:00" }
        let hours = total / 3600
        let minutes = (total % 3600) / 60
        let secs = total % 60
        if hours > 0 {
            return "\(hours):\(String(format: "%02d", minutes)):\(String(format: "%02d", secs))"
        }
        return String(format: "%d:%02d", minutes, secs)
    }

    /// Formats an album, disc, work, or artist total duration for metadata summaries.
    public static func formatSummary(_ seconds: Double) -> String? {
        guard seconds.isFinite, seconds > 0,
              let totalMinutes = Int(exactly: (seconds / 60).rounded()) else { return nil }
        if totalMinutes < 1 {
            return String(localized: "< 1 min")
        }
        let hours = totalMinutes / 60
        let minutes = totalMinutes % 60
        if hours == 0 {
            return String(localized: "\(minutes) min")
        }
        if minutes == 0 {
            return String(localized: "\(hours) hr")
        }
        return String(localized: "\(hours) hr \(minutes) min")
    }

    /// Formats a byte count using Apple's standard file size style.
    public static func formatFileSize(_ bytes: Int64) -> String? {
        guard bytes > 0 else { return nil }
        return ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file)
    }
}

// MARK: - Release Date & Year Formatting

public enum MetadataDateFormatter: Sendable {
    private static let validYearRange = 1000...2999

    /// Parses an ISO-8601 timestamp (`YYYY-MM-DDTHH:mm:ssZ` with optional fractional seconds)
    /// or plain calendar date (`YYYY-MM-DD`) in UTC so calendar dates never shift by timezone.
    public static func parseISO8601Date(_ raw: String?) -> Date? {
        guard let trimmed = raw?.trimmingCharacters(in: .whitespacesAndNewlines),
              !trimmed.isEmpty
        else {
            return nil
        }

        if let date = parseCalendarDatePrefix(trimmed) {
            return date
        }

        return JellyfinDateParser.parse(trimmed)
    }

    /// Extracts a plausible 4-digit year from an ISO-8601 string or plain year text.
    public static func extractYear(from raw: String?) -> Int? {
        guard let trimmed = raw?.trimmingCharacters(in: .whitespacesAndNewlines),
              trimmed.count >= 4
        else {
            return nil
        }
        let prefix = String(trimmed.prefix(4))
        guard prefix.allSatisfy(\.isASCII), prefix.allSatisfy(\.isNumber),
              let year = Int(prefix), validYearRange.contains(year)
        else {
            return nil
        }
        // Reject strings like "20215" where the 5th character is also a digit.
        if trimmed.count > 4 {
            let fifth = trimmed[trimmed.index(trimmed.startIndex, offsetBy: 4)]
            if fifth.isNumber {
                return nil
            }
        }
        return year
    }

    public static func validatedYear(_ year: Int?) -> Int? {
        guard let year, validYearRange.contains(year) else { return nil }
        return year
    }

    /// Formats a release date for display, preserving the exact UTC calendar day for ISO dates,
    /// and falling back cleanly to a 4-digit release year when only a year is known.
    public static func formatReleaseDate(
        _ raw: String?,
        productionYear: Int? = nil,
        locale: Locale = .current
    ) -> String? {
        if let date = parseISO8601Date(raw) {
            var calendar = Calendar(identifier: .gregorian)
            calendar.timeZone = TimeZone(secondsFromGMT: 0) ?? .gmt
            let style = Date.FormatStyle(date: .long, time: .omitted, locale: locale, calendar: calendar,
                                         timeZone: calendar.timeZone)
                .year().month(.wide).day()
            return date.formatted(style)
        }
        if let year = extractYear(from: raw) ?? validatedYear(productionYear) {
            return String(year)
        }
        return nil
    }

    /// Track activity timestamps represent instants. Preserve date-only values as calendar days.
    public static func formatShortDate(
        _ raw: String?, locale: Locale = .current, timeZone: TimeZone = .current
    ) -> String? {
        let instant = JellyfinDateParser.parse(raw)
        guard let date = instant ?? parseISO8601Date(raw) else { return nil }
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = instant == nil ? .gmt : timeZone
        let style = Date.FormatStyle(date: .abbreviated, time: .omitted, locale: locale, calendar: calendar,
                                     timeZone: calendar.timeZone)
            .year().month(.abbreviated).day()
        return date.formatted(style)
    }

    /// Formats a span of release years as `"2021"` or `"2015–2023"`.
    public static func formatYearSpan(_ years: [Int]) -> String? {
        let valid = years.filter { validYearRange.contains($0) }
        guard let earliest = valid.min(), let latest = valid.max() else { return nil }
        return earliest == latest ? "\(earliest)" : "\(earliest)–\(latest)"
    }

    private static func parseCalendarDatePrefix(_ trimmed: String) -> Date? {
        // Match leading YYYY-MM-DD (standalone or followed by 'T' or space).
        let chars = Array(trimmed)
        guard chars.count >= 10,
              chars[4] == "-",
              chars[7] == "-"
        else {
            return nil
        }
        if chars.count > 10, chars[10] != "T", chars[10] != "t", chars[10] != " " {
            return nil
        }
        let yearStr = String(chars[0..<4])
        let monthStr = String(chars[5..<7])
        let dayStr = String(chars[8..<10])
        guard yearStr.allSatisfy(\.isNumber),
              monthStr.allSatisfy(\.isNumber),
              dayStr.allSatisfy(\.isNumber),
              let year = Int(yearStr), validYearRange.contains(year),
              let month = Int(monthStr), (1...12).contains(month),
              let day = Int(dayStr), (1...31).contains(day)
        else {
            return nil
        }
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(secondsFromGMT: 0) ?? .gmt
        var components = DateComponents()
        components.year = year
        components.month = month
        components.day = day
        components.hour = 12 // Noon UTC avoids any accidental day boundary rounding.
        guard let date = calendar.date(from: components) else { return nil }
        let verified = calendar.dateComponents([.year, .month, .day], from: date)
        guard verified.year == year, verified.month == month, verified.day == day else {
            return nil
        }
        return date
    }
}

// MARK: - Description Normalization

public enum MetadataTextNormalizer: Sendable {
    /// Normalizes Jellyfin album and artist overviews, stripping basic HTML markup and collapsing
    /// excessive whitespace while preserving readable paragraph breaks.
    public static func normalizeDescription(_ raw: String?) -> String? {
        guard var text = raw?.trimmingCharacters(in: .whitespacesAndNewlines),
              !text.isEmpty
        else {
            return nil
        }

        text = text
            .replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\r", with: "\n")

        // Convert common HTML line/paragraph breaks before stripping remaining tags.
        text = text.replacingOccurrences(
            of: #"(?i)<br\s*/?>"#,
            with: "\n",
            options: .regularExpression
        )
        text = text.replacingOccurrences(
            of: #"(?i)</p>\s*<p[^>]*>"#,
            with: "\n\n",
            options: .regularExpression
        )
        text = text.replacingOccurrences(
            of: #"(?i)</?p(?:\s[^>]*)?>"#,
            with: "\n",
            options: .regularExpression
        )
        text = text.replacingOccurrences(
            of: #"(?i)</?[a-z][a-z0-9:-]*(?:\s[^<>]*+|/?)>"#,
            with: "",
            options: .regularExpression
        )

        let entities: [(String, String)] = [
            ("&nbsp;", " "),
            ("&lt;", "<"),
            ("&gt;", ">"),
            ("&quot;", "\""),
            ("&#39;", "'"),
            ("&apos;", "'"),
            ("&ndash;", "–"),
            ("&mdash;", "—"),
            ("&amp;", "&")
        ]
        for (entity, replacement) in entities {
            text = text.replacingOccurrences(of: entity, with: replacement)
        }

        let cleanedLines = text
            .components(separatedBy: "\n")
            .map { $0.trimmingCharacters(in: .whitespaces) }

        var paragraphs: [String] = []
        var blankRun = 0
        for line in cleanedLines {
            if line.isEmpty {
                blankRun += 1
                if blankRun == 1, !paragraphs.isEmpty {
                    paragraphs.append("")
                }
            } else {
                blankRun = 0
                paragraphs.append(line)
            }
        }
        while paragraphs.last == "" {
            paragraphs.removeLast()
        }

        let result = paragraphs.joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
        return result.isEmpty ? nil : result
    }
}

// MARK: - Deterministic Fallback Artwork Descriptor

/// Deterministic artwork-derived color pair and monogram used when an album or artist has
/// no remote or bundled image available.
public struct FallbackArtworkStyle: Equatable, Hashable, Sendable {
    public struct RGB: Equatable, Hashable, Sendable {
        public let red: Double
        public let green: Double
        public let blue: Double

        public init(red: Double, green: Double, blue: Double) {
            self.red = min(max(red, 0), 1)
            self.green = min(max(green, 0), 1)
            self.blue = min(max(blue, 0), 1)
        }
    }

    public let seed: String
    public let monogram: String
    public let symbolName: String
    public let primary: RGB
    public let secondary: RGB

    public init(
        seed: String,
        monogram: String,
        symbolName: String,
        primary: RGB,
        secondary: RGB
    ) {
        self.seed = seed
        self.monogram = monogram
        self.symbolName = symbolName
        self.primary = primary
        self.secondary = secondary
    }

    private static let palettePairs: [(RGB, RGB)] = [
        (RGB(red: 0.78, green: 0.34, blue: 0.27), RGB(red: 0.36, green: 0.14, blue: 0.13)), // Warm coral-terracotta
        (RGB(red: 0.24, green: 0.45, blue: 0.56), RGB(red: 0.11, green: 0.21, blue: 0.29)), // Slate teal
        (RGB(red: 0.55, green: 0.36, blue: 0.58), RGB(red: 0.24, green: 0.15, blue: 0.28)), // Plum
        (RGB(red: 0.33, green: 0.50, blue: 0.38), RGB(red: 0.15, green: 0.25, blue: 0.19)), // Forest sage
        (RGB(red: 0.70, green: 0.49, blue: 0.24), RGB(red: 0.34, green: 0.22, blue: 0.10)), // Ochre amber
        (RGB(red: 0.29, green: 0.38, blue: 0.58), RGB(red: 0.13, green: 0.18, blue: 0.31)), // Deep cobalt
        (RGB(red: 0.64, green: 0.31, blue: 0.42), RGB(red: 0.30, green: 0.13, blue: 0.20)), // Rosewood
        (RGB(red: 0.43, green: 0.46, blue: 0.31), RGB(red: 0.20, green: 0.22, blue: 0.14))  // Olive bronze
    ]

    public static func forAlbum(id: String, title: String, artist: String) -> FallbackArtworkStyle {
        let seed = [id, title, artist]
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() }
            .joined(separator: "|")
        let pair = palettePair(for: seed)
        let titleMonogram = makeMonogram(from: title)
        let monogram = titleMonogram.isEmpty ? makeMonogram(from: artist) : titleMonogram
        let symbol = id.hasPrefix("jf:") ? "music.note" : "waveform"
        return FallbackArtworkStyle(
            seed: seed,
            monogram: monogram,
            symbolName: symbol,
            primary: pair.0,
            secondary: pair.1
        )
    }

    public static func forArtist(id: String? = nil, name: String) -> FallbackArtworkStyle {
        let normalizedName = name.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let normalizedID = id?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() ?? ""
        let seed = "artist|\(normalizedID)|\(normalizedName)"
        let pair = palettePair(for: seed)
        return FallbackArtworkStyle(
            seed: seed,
            monogram: makeMonogram(from: name),
            symbolName: "music.mic",
            primary: pair.0,
            secondary: pair.1
        )
    }

    /// Stable FNV-1a 64-bit hash so fallback artwork colors remain identical across launches.
    private static func palettePair(for seed: String) -> (RGB, RGB) {
        var hash: UInt64 = 14_695_981_039_346_656_037
        for byte in seed.utf8 {
            hash ^= UInt64(byte)
            hash &*= 1_099_511_628_211
        }
        let index = Int(hash % UInt64(palettePairs.count))
        return palettePairs[index]
    }

    private static func makeMonogram(from raw: String) -> String {
        let words = raw
            .components(separatedBy: CharacterSet.alphanumerics.inverted)
            .filter { !$0.isEmpty }
        guard !words.isEmpty else { return "" }
        if words.count == 1 {
            return String(words[0].prefix(2)).uppercased()
        }
        let first = words[0].prefix(1)
        let second = words[1].prefix(1)
        return "\(first)\(second)".uppercased()
    }
}
