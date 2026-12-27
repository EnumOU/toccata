import Foundation

/// Conservatively parses classical work/movement titles and groups only contiguous,
/// compatible movements within a single disc without reordering tracks or merging
/// unrelated recordings.
public enum ClassicalMovementParser: Sendable {
    public struct ParsedTitle: Equatable, Sendable {
        public let workTitle: String
        public let normalizedWorkKey: String
        public let movementTitle: String
        public let movementOrdinal: Int?
        public let hasStrongWorkMarker: Bool
        public let isBareRomanOne: Bool

        public init(
            workTitle: String,
            normalizedWorkKey: String,
            movementTitle: String,
            movementOrdinal: Int?,
            hasStrongWorkMarker: Bool,
            isBareRomanOne: Bool = false
        ) {
            self.workTitle = workTitle
            self.normalizedWorkKey = normalizedWorkKey
            self.movementTitle = movementTitle
            self.movementOrdinal = movementOrdinal
            self.hasStrongWorkMarker = hasStrongWorkMarker
            self.isBareRomanOne = isBareRomanOne
        }
    }

    private enum SeparatorKind {
        case colon
        case typographicDash
        case spacedHyphen
    }

    private static let disallowedPrefixes: Set<String> = [
        "track", "disc", "disk", "cd", "side", "bonus", "live", "demo",
        "part", "chapter", "episode", "intro", "outro", "interlude"
    ]

    private static let classicalWorkKeywords: [String] = [
        "symphony", "sinfonia", "sinfonie", "symphonie",
        "concerto", "konzert", "sonata", "sonate",
        "quartet", "quartett", "quintet", "quintett", "sextet", "septet", "octet", "trio", "duo",
        "suite", "partita", "variations", "variationen",
        "mass", "messe", "requiem", "cantata", "kantate", "oratorio", "oratorium",
        "nocturne", "etude", "étude", "etudes", "études",
        "prelude", "prélude", "preludes", "préludes", "fugue", "impromptu",
        "rhapsody", "serenade", "divertimento", "overture", "ouvertüre", "ouverture",
        "fantasia", "fantasie", "ballade", "mazurka", "polonaise", "waltz", "valse",
        "rondo", "scherzo", "intermezzo", "brandenburg", "goldberg",
        "four seasons", "well-tempered", "wohltemperierte",
        "messiah", "stabat mater", "magnificat", "vespers", "passion", "lieder"
    ]

    private static let cataloguePatterns: [String] = [
        #"\bop(?:\.\s*|\s+)\d+\b"#,
        #"\bbwv\s*\d+"#,
        #"\bk(?:\.\s*|\s+)\d+\b"#,
        #"\bkv\.?\s*\d+"#,
        #"\bhob\.?\s*[ivx\d]+"#,
        #"\brv\.?\s*\d+"#,
        #"\bwoo\.?\s*\d+"#,
        #"\bhwv\.?\s*\d+"#,
        #"\btwv\.?\s*\d+"#,
        #"\bsz\.?\s*\d+"#,
        #"\bwwv\.?\s*\d+"#,
        #"\btrv\.?\s*\d+"#,
        #"\bbuxwv\.?\s*\d+"#,
        #"\bwab\.?\s*\d+"#,
        #"\bd(?:\.\s*|\s+)\d+\b"#,
        #"\bs(?:\.\s*|\s+)\d+\b"#
    ]

    private static let classicalMovementTerms: [String] = [
        "allegro", "allegretto", "adagio", "adagietto", "andante", "andantino",
        "presto", "prestissimo", "largo", "larghetto", "lento", "moderato",
        "vivace", "vivo", "grave", "maestoso", "scherzo", "scherzando",
        "menuetto", "menuet", "minuet", "rondo", "rondeau", "finale",
        "prelude", "prélude", "fugue", "fuga", "fughetta",
        "allemande", "courante", "corrente", "sarabande", "gigue", "giga",
        "gavotte", "bourrée", "bourree", "passepied", "loure",
        "aria", "arietta", "overture", "ouvertüre", "ouverture",
        "kyrie", "gloria", "credo", "sanctus", "benedictus", "agnus dei",
        "dies irae", "introitus", "lacrimosa", "offertorium", "communio",
        "intermezzo", "nocturne", "variation", "var.", "cadenza", "postlude",
        "toccata", "fantasia", "passacaglia", "chaconne", "lament",
        "romanza", "romance", "canzonetta", "barcarolle", "berceuse",
        "polonaise", "waltz", "valse", "march", "marche", "marcia",
        "pastorale", "recitative", "recitativo", "chorus", "chorale",
        "sinfonia", "agitato", "appassionato", "cantabile", "dolce",
        "espressivo", "giocoso", "molto", "non troppo", "piu", "più",
        "poco", "tempo", "tema", "theme", "introduction", "introduzione",
        "prologue", "epilogue", "coda", "entree", "entrée", "hornpipe",
        "air", "badinerie", "siciliana", "siciliano", "tarantella",
        "humoresque", "elegy", "elegie", "élégie", "impromptu",
        "assai", "con brio", "con moto", "sostenuto", "tranquillo",
        "sehr", "langsam", "lebhaft", "rasch", "mäßig", "très", "lent", "vif", "modéré"
    ]

    /// Parses a single track title conservatively into `(workTitle, movementTitle)` if it
    /// clearly matches a classical work/movement naming pattern.
    public static func parse(_ rawTitle: String) -> ParsedTitle? {
        let title = collapseWhitespace(rawTitle)
        guard title.count >= 6 else { return nil }

        let candidates = splitCandidates(in: title)
        // Prefer splits with an explicit punctuated movement ordinal first, then other valid splits.
        var fallbackCandidate: ParsedTitle?
        for (workRaw, movementRaw, kind) in candidates {
            if let parsed = evaluate(workRaw: workRaw, movementRaw: movementRaw, separator: kind) {
                if parsed.movementOrdinal != nil, !parsed.isBareRomanOne {
                    return parsed
                }
                if fallbackCandidate == nil {
                    fallbackCandidate = parsed
                }
            }
        }
        return fallbackCandidate
    }

    /// Parses strict uppercase Roman numerals from `I` (1) through `XXXIX` (39).
    public static func romanNumeralValue(_ token: String) -> Int? {
        guard !token.isEmpty, token.count <= 7 else { return nil }
        let values: [Character: Int] = ["I": 1, "V": 5, "X": 10]
        var total = 0
        var prev = 0
        for char in token.reversed() {
            guard let val = values[char] else { return nil }
            if val < prev {
                total -= val
            } else {
                total += val
                prev = val
            }
        }
        guard (1...39).contains(total), canonicalRoman(total) == token else {
            return nil
        }
        return total
    }

    private static func canonicalRoman(_ number: Int) -> String {
        let table: [(Int, String)] = [
            (10, "X"), (9, "IX"), (5, "V"), (4, "IV"), (1, "I")
        ]
        var remaining = number
        var output = ""
        for (val, sym) in table {
            while remaining >= val {
                output += sym
                remaining -= val
            }
        }
        return output
    }

    private static func splitCandidates(in title: String) -> [(String, String, SeparatorKind)] {
        var results: [(String, String, SeparatorKind)] = []

        // Preserve separator priority. Treat titles with excessive splits as ambiguous
        // instead of repeatedly copying and testing every possible prefix.
        let separators: [(String, SeparatorKind)] = [
            (":", .colon), (" – ", .typographicDash), (" — ", .typographicDash), (" - ", .spacedHyphen)
        ]
        for (separator, kind) in separators {
            var start = title.startIndex
            while let range = title.range(of: separator, range: start..<title.endIndex) {
                let left = String(title[..<range.lowerBound]).trimmingCharacters(in: .whitespaces)
                let right = String(title[range.upperBound...]).trimmingCharacters(in: .whitespaces)
                if !left.isEmpty, !right.isEmpty {
                    guard results.count < 16 else { return [] }
                    results.append((left, right, kind))
                }
                start = range.upperBound
            }
        }
        return results
    }

    private static func evaluate(
        workRaw: String,
        movementRaw: String,
        separator: SeparatorKind
    ) -> ParsedTitle? {
        let work = collapseWhitespace(workRaw)
        let movement = collapseWhitespace(movementRaw)
        guard work.count >= 4, !movement.isEmpty else { return nil }

        let normalizedWork = work.lowercased()
        if disallowedPrefixes.contains(String(normalizedWork.prefix(while: { $0.isLetter }))) {
            return nil
        }

        let hasStrongWork = hasClassicalWorkMarker(in: normalizedWork)
        let ordinalInfo = parseMovementOrdinal(from: movement, hasStrongWork: hasStrongWork)
        let hasClassicalTerm = startsWithClassicalMovementTerm(ordinalInfo.remainder)
            || startsWithClassicalMovementTerm(movement)

        switch separator {
        case .colon, .typographicDash:
            if let ordinal = ordinalInfo.ordinal {
                if ordinalInfo.isBareRomanOne {
                    // Reject "Title: I Love You" unless followed by a classical movement term
                    // or classical work marker.
                    guard hasClassicalTerm || hasStrongWork else { return nil }
                }
                return ParsedTitle(
                    workTitle: work,
                    normalizedWorkKey: normalizedWork,
                    movementTitle: movement,
                    movementOrdinal: ordinal,
                    hasStrongWorkMarker: hasStrongWork,
                    isBareRomanOne: ordinalInfo.isBareRomanOne
                )
            }
            // Without an explicit ordinal, require BOTH a classical work marker and a classical movement term.
            guard hasStrongWork, hasClassicalTerm else { return nil }
            return ParsedTitle(
                workTitle: work,
                normalizedWorkKey: normalizedWork,
                movementTitle: movement,
                movementOrdinal: nil,
                hasStrongWorkMarker: true
            )

        case .spacedHyphen:
            // Spaced hyphens appear often in non-classical tracks ("Artist - Title", "Song - 1. Radio Edit").
            // Require either a punctuated Roman numeral, an explicit classical movement keyword (Mov./Variation/Act),
            // or a classical work marker paired with an ordinal or classical movement term.
            if ordinalInfo.isRoman, !ordinalInfo.isBareRomanOne, let ordinal = ordinalInfo.ordinal {
                return ParsedTitle(
                    workTitle: work,
                    normalizedWorkKey: normalizedWork,
                    movementTitle: movement,
                    movementOrdinal: ordinal,
                    hasStrongWorkMarker: hasStrongWork
                )
            }
            if ordinalInfo.isExplicitMovementKeyword, let ordinal = ordinalInfo.ordinal {
                return ParsedTitle(
                    workTitle: work,
                    normalizedWorkKey: normalizedWork,
                    movementTitle: movement,
                    movementOrdinal: ordinal,
                    hasStrongWorkMarker: hasStrongWork
                )
            }
            guard hasStrongWork, (ordinalInfo.ordinal != nil || hasClassicalTerm) else {
                return nil
            }
            if ordinalInfo.isBareRomanOne, !hasClassicalTerm {
                return nil
            }
            return ParsedTitle(
                workTitle: work,
                normalizedWorkKey: normalizedWork,
                movementTitle: movement,
                movementOrdinal: ordinalInfo.ordinal,
                hasStrongWorkMarker: true,
                isBareRomanOne: ordinalInfo.isBareRomanOne
            )
        }
    }

    private struct OrdinalMatch {
        let ordinal: Int?
        let remainder: String
        let isRoman: Bool
        let isBareRomanOne: Bool
        let isExplicitMovementKeyword: Bool
    }

    private static func parseMovementOrdinal(from movement: String, hasStrongWork: Bool) -> OrdinalMatch {
        // 1. Explicit movement keywords: "Mov. 1", "Mvt. 2", "Movement III", "Variation 4", "Var. 1", "No. 2", "Nr. 3", "Part I", "Act II", "Scene 1"
        let keywordPattern = #"^(?i)(?:mov(?:ement)?\.?|mvt\.?|variation|var\.?|no\.?|nr\.?|part|pt\.?|act|scene)\s+([IVX]{1,7}|\d{1,2})(?:[\.\):\-–—]|\s|$)(.*)$"#
        if let match = firstRegexMatch(keywordPattern, in: movement),
           let numStr = match[1] {
            let ordinal = romanNumeralValue(numStr.uppercased()) ?? Int(numStr)
            if let ordinal, (1...99).contains(ordinal) {
                let remainder = (match[2] ?? "").trimmingCharacters(in: .whitespaces)
                return OrdinalMatch(
                    ordinal: ordinal,
                    remainder: remainder,
                    isRoman: romanNumeralValue(numStr.uppercased()) != nil,
                    isBareRomanOne: false,
                    isExplicitMovementKeyword: true
                )
            }
        }

        // 2. Punctuated Roman numeral: "I. Allegro", "II) Adagio", "III: Scherzo", "IV - Finale"
        let punctuatedRoman = #"^([IVX]{1,7})(?:[\.\):]|\s+[\-–—])\s*(.+)$"#
        if let match = firstRegexMatch(punctuatedRoman, in: movement),
           let roman = match[1],
           let value = romanNumeralValue(roman),
           let remainder = match[2]?.trimmingCharacters(in: .whitespaces),
           !remainder.isEmpty {
            return OrdinalMatch(
                ordinal: value,
                remainder: remainder,
                isRoman: true,
                isBareRomanOne: false,
                isExplicitMovementKeyword: false
            )
        }

        // 3. Punctuated Arabic movement number: "1. Allegro", "02. Adagio", "3) Presto"
        let punctuatedArabic = #"^0?([1-9]\d?)[\.\)]\s+(.+)$"#
        if let match = firstRegexMatch(punctuatedArabic, in: movement),
           let numStr = match[1],
           let value = Int(numStr), (1...99).contains(value),
           let remainder = match[2]?.trimmingCharacters(in: .whitespaces),
           !remainder.isEmpty {
            return OrdinalMatch(
                ordinal: value,
                remainder: remainder,
                isRoman: false,
                isBareRomanOne: false,
                isExplicitMovementKeyword: false
            )
        }

        // 4. Bare Roman numeral followed by space and movement title: "I Allegro", "II Adagio"
        let bareRoman = #"^([IVX]{1,7})\s+(.+)$"#
        if let match = firstRegexMatch(bareRoman, in: movement),
           let roman = match[1],
           let value = romanNumeralValue(roman),
           let remainder = match[2]?.trimmingCharacters(in: .whitespaces),
           !remainder.isEmpty,
           hasStrongWork || startsWithClassicalMovementTerm(remainder) {
            return OrdinalMatch(
                ordinal: value,
                remainder: remainder,
                isRoman: true,
                isBareRomanOne: roman == "I",
                isExplicitMovementKeyword: false
            )
        }

        return OrdinalMatch(
            ordinal: nil,
            remainder: movement,
            isRoman: false,
            isBareRomanOne: false,
            isExplicitMovementKeyword: false
        )
    }

    private static let workMarker: NSRegularExpression = {
        let keywords = classicalWorkKeywords.map(NSRegularExpression.escapedPattern(for:)).joined(separator: "|")
        let patterns = cataloguePatterns + [#"\b(?:"# + keywords + #")\b"#]
        return try! NSRegularExpression(pattern: patterns.joined(separator: "|"))
    }()

    private static func hasClassicalWorkMarker(in normalizedWork: String) -> Bool {
        workMarker.firstMatch(in: normalizedWork, range: NSRange(normalizedWork.startIndex..., in: normalizedWork)) != nil
    }

    private static func startsWithClassicalMovementTerm(_ text: String) -> Bool {
        let cleaned = text
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .trimmingCharacters(in: CharacterSet(charactersIn: "([\"'“”‘’–—-:"))
            .trimmingCharacters(in: .whitespaces)
            .lowercased()
        guard !cleaned.isEmpty else { return false }
        for term in classicalMovementTerms {
            if cleaned == term { return true }
            if cleaned.hasPrefix(term) {
                let nextIndex = cleaned.index(cleaned.startIndex, offsetBy: term.count)
                let nextChar = cleaned[nextIndex]
                if !nextChar.isLetter {
                    return true
                }
            }
        }
        return false
    }

    private static func firstRegexMatch(_ pattern: String, in text: String) -> [String?]? {
        guard let regex = try? NSRegularExpression(pattern: pattern) else { return nil }
        let nsRange = NSRange(text.startIndex..<text.endIndex, in: text)
        guard let match = regex.firstMatch(in: text, range: nsRange) else { return nil }
        return (0..<match.numberOfRanges).map { idx in
            let r = match.range(at: idx)
            guard r.location != NSNotFound, let swiftRange = Range(r, in: text) else { return nil }
            return String(text[swiftRange])
        }
    }

    private static func collapseWhitespace(_ raw: String) -> String {
        raw.components(separatedBy: .whitespacesAndNewlines)
            .filter { !$0.isEmpty }
            .joined(separator: " ")
    }
}
