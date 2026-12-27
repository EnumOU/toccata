import Foundation

/// Fast, pure ISO8601 and release-year parser for library browsing and sorting.
///
/// Handles full ISO8601 timestamps (including Jellyfin/.NET 7-digit fractional seconds
/// and timezone offsets), `YYYY-MM-DD`, `YYYY-MM`, and bare `YYYY` strings without
/// allocating `DateFormatter` or `ISO8601DateFormatter` instances.
public enum BrowseDateParser: Sendable {
    /// Extracts a 4-digit year from an ISO8601 date string or plain year string.
    public static func parseYear(_ raw: String?) -> Int? {
        guard let raw else { return nil }
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.count >= 4 else { return nil }
        let bytes = Array(trimmed.utf8)
        guard let year = parseDigits(bytes, start: 0, count: 4), (1...9999).contains(year) else {
            return nil
        }
        if bytes.count > 4 {
            let next = bytes[4]
            guard next == UInt8(ascii: "-") || next == UInt8(ascii: "/") || next == UInt8(ascii: " ") else {
                return nil
            }
        }
        return year
    }

    /// Parses an ISO8601 timestamp or partial date (`YYYY`, `YYYY-MM`, `YYYY-MM-DD`) into
    /// UTC epoch seconds (seconds since 1970-01-01T00:00:00Z).
    public static func parseTimestamp(_ raw: String?) -> Double? {
        guard let raw else { return nil }
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        let bytes = Array(trimmed.utf8)
        let count = bytes.count

        guard count >= 4, let year = parseDigits(bytes, start: 0, count: 4), (1...9999).contains(year) else {
            return nil
        }

        var idx = 4
        var month = 1
        var day = 1
        var hour = 0
        var minute = 0
        var second = 0
        var fractional = 0.0
        var tzOffsetSeconds = 0

        if idx < count {
            guard bytes[idx] == UInt8(ascii: "-") else { return nil }
            idx += 1
            guard idx + 2 <= count, let parsedMonth = parseDigits(bytes, start: idx, count: 2),
                  (1...12).contains(parsedMonth) else {
                return nil
            }
            month = parsedMonth
            idx += 2
        }

        if idx < count {
            guard bytes[idx] == UInt8(ascii: "-") else { return nil }
            idx += 1
            guard idx + 2 <= count, let parsedDay = parseDigits(bytes, start: idx, count: 2),
                  (1...daysInMonth(year: year, month: month)).contains(parsedDay) else {
                return nil
            }
            day = parsedDay
            idx += 2
        }

        if idx < count {
            let sep = bytes[idx]
            guard sep == UInt8(ascii: "T") || sep == UInt8(ascii: "t") || sep == UInt8(ascii: " ") else {
                return nil
            }
            idx += 1

            guard idx + 2 <= count, let h = parseDigits(bytes, start: idx, count: 2), (0...23).contains(h) else {
                return nil
            }
            hour = h
            idx += 2

            guard idx < count, bytes[idx] == UInt8(ascii: ":") else { return nil }
            idx += 1

            guard idx + 2 <= count, let m = parseDigits(bytes, start: idx, count: 2), (0...59).contains(m) else {
                return nil
            }
            minute = m
            idx += 2

            if idx < count, bytes[idx] == UInt8(ascii: ":") {
                idx += 1
                guard idx + 2 <= count, let s = parseDigits(bytes, start: idx, count: 2), (0...60).contains(s) else {
                    return nil
                }
                second = min(s, 59)
                idx += 2

                if idx < count, bytes[idx] == UInt8(ascii: ".") {
                    idx += 1
                    var scale = 0.1
                    var sawDigit = false
                    while idx < count {
                        let c = bytes[idx]
                        if c >= UInt8(ascii: "0") && c <= UInt8(ascii: "9") {
                            sawDigit = true
                            fractional += Double(c - UInt8(ascii: "0")) * scale
                            scale *= 0.1
                            idx += 1
                        } else {
                            break
                        }
                    }
                    guard sawDigit else { return nil }
                }
            }

            if idx < count {
                let tz = bytes[idx]
                if tz == UInt8(ascii: "Z") || tz == UInt8(ascii: "z") {
                    idx += 1
                } else if tz == UInt8(ascii: "+") || tz == UInt8(ascii: "-") {
                    let sign = tz == UInt8(ascii: "+") ? 1 : -1
                    idx += 1
                    guard idx + 2 <= count, let tzH = parseDigits(bytes, start: idx, count: 2), (0...23).contains(tzH) else {
                        return nil
                    }
                    idx += 2
                    var tzM = 0
                    if idx < count {
                        if bytes[idx] == UInt8(ascii: ":") {
                            idx += 1
                        }
                        guard idx + 2 <= count, let parsedTzM = parseDigits(bytes, start: idx, count: 2), (0...59).contains(parsedTzM) else {
                            return nil
                        }
                        tzM = parsedTzM
                        idx += 2
                    }
                    tzOffsetSeconds = sign * (tzH * 3600 + tzM * 60)
                } else {
                    return nil
                }
            }

            guard idx == count else { return nil }
        }

        let days = daysSinceUnixEpoch(year: year, month: month, day: day)
        let wholeSeconds = days * 86_400 + Int64(hour * 3600 + minute * 60 + second - tzOffsetSeconds)
        return Double(wholeSeconds) + fractional
    }

    private static func parseDigits(_ bytes: [UInt8], start: Int, count: Int) -> Int? {
        var value = 0
        for offset in 0..<count {
            let byte = bytes[start + offset]
            guard byte >= UInt8(ascii: "0") && byte <= UInt8(ascii: "9") else { return nil }
            value = value * 10 + Int(byte - UInt8(ascii: "0"))
        }
        return value
    }

    private static func isLeapYear(_ year: Int) -> Bool {
        (year % 4 == 0 && year % 100 != 0) || (year % 400 == 0)
    }

    private static func daysInMonth(year: Int, month: Int) -> Int {
        switch month {
        case 1, 3, 5, 7, 8, 10, 12: return 31
        case 4, 6, 9, 11: return 30
        case 2: return isLeapYear(year) ? 29 : 28
        default: return 0
        }
    }

    /// Howard Hinnant's civil-from-date algorithm for proleptic Gregorian days since 1970-01-01.
    private static func daysSinceUnixEpoch(year: Int, month: Int, day: Int) -> Int64 {
        let adjustedYear = Int64(month <= 2 ? year - 1 : year)
        let era = (adjustedYear >= 0 ? adjustedYear : adjustedYear - 399) / 400
        let yoe = adjustedYear - era * 400
        let adjustedMonth = Int64(month > 2 ? month - 3 : month + 9)
        let doy = (153 * adjustedMonth + 2) / 5 + Int64(day) - 1
        let doe = yoe * 365 + yoe / 4 - yoe / 100 + doy
        return era * 146_097 + doe - 719_468
    }
}
