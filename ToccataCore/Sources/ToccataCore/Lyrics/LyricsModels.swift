import Foundation

/// Whether a lyrics document contains time-synchronized cues or plain text lines.
public enum LyricsKind: String, Codable, Hashable, Sendable {
    case timed
    case plain
}

/// Optional metadata returned by Jellyfin's `/Audio/{itemId}/Lyrics` endpoint.
public struct LyricsMetadata: Codable, Hashable, Sendable {
    public let artist: String?
    public let album: String?
    public let title: String?
    public let author: String?
    public let by: String?
    public let creator: String?
    public let version: String?
    public let lengthSeconds: Double?
    public let offsetTicks: Int64?
    public let isSynced: Bool?
    public let language: String?

    public static let empty = LyricsMetadata()

    public init(
        artist: String? = nil,
        album: String? = nil,
        title: String? = nil,
        author: String? = nil,
        by: String? = nil,
        creator: String? = nil,
        version: String? = nil,
        lengthSeconds: Double? = nil,
        offsetTicks: Int64? = nil,
        isSynced: Bool? = nil,
        language: String? = nil
    ) {
        self.artist = artist
        self.album = album
        self.title = title
        self.author = author
        self.by = by
        self.creator = creator
        self.version = version
        self.lengthSeconds = lengthSeconds
        self.offsetTicks = offsetTicks
        self.isSynced = isSynced
        self.language = language
    }
}

/// A single line or timed instrumental break in a song's lyrics.
public struct LyricsLine: Identifiable, Codable, Hashable, Sendable {
    public let id: String
    public let index: Int
    public let text: String
    public let startTimeSeconds: Double?
    public let isInstrumentalBreak: Bool

    public init(
        index: Int,
        text: String,
        startTimeSeconds: Double? = nil,
        isInstrumentalBreak: Bool = false
    ) {
        self.id = "line-\(index)"
        self.index = index
        self.text = text
        if let startTimeSeconds, startTimeSeconds.isFinite {
            self.startTimeSeconds = max(0, startTimeSeconds)
        } else {
            self.startTimeSeconds = nil
        }
        self.isInstrumentalBreak = isInstrumentalBreak
    }

    public var isBlank: Bool {
        isInstrumentalBreak || text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }
}

/// Normalized, cacheable lyrics document for one Jellyfin track.
///
/// Security: stores no server URLs, hostnames, credentials, or raw account identifiers.
public struct LyricsDocument: Codable, Hashable, Sendable {
    public let itemID: String
    public let kind: LyricsKind
    public let metadata: LyricsMetadata
    public let lines: [LyricsLine]
    public let fetchedAt: Date

    public init(
        itemID: String,
        kind: LyricsKind,
        metadata: LyricsMetadata = .empty,
        lines: [LyricsLine],
        fetchedAt: Date = Date()
    ) {
        self.itemID = LyricsItemIDValidator.stripJellyfinPrefix(itemID)
        self.kind = kind
        self.metadata = metadata
        self.lines = lines
        self.fetchedAt = fetchedAt
    }

    public var isTimed: Bool { kind == .timed }

    public var hasDisplayableContent: Bool {
        lines.contains { !$0.isBlank }
    }

    /// Returns the index of the active timed line for `position` (in seconds), or `nil`
    /// if the lyrics are unsynced, empty, or `position` precedes the first timestamp.
    public func activeLineIndex(at position: Double, tolerance: Double = 0.001) -> Int? {
        guard isTimed, !lines.isEmpty, position.isFinite else { return nil }
        let target = max(0, position) + max(0, tolerance)

        // Binary search for the last line with startTimeSeconds <= target.
        var low = 0
        var high = lines.count - 1
        var candidate: Int?

        while low <= high {
            let mid = low + (high - low) / 2
            let lineTime = lines[mid].startTimeSeconds ?? 0
            if lineTime <= target {
                candidate = mid
                low = mid + 1
            } else {
                high = mid - 1
            }
        }

        return candidate
    }

    /// Returns the active timed line at `position`, or `nil` for plain lyrics or pre-intro positions.
    public func activeLine(at position: Double, tolerance: Double = 0.001) -> LyricsLine? {
        guard let idx = activeLineIndex(at: position, tolerance: tolerance) else { return nil }
        return lines[idx]
    }

    /// Computes a clamped playback seek position in seconds for tapping `line`, or `nil` for plain/non-timed lines.
    public func seekTarget(for line: LyricsLine, trackDuration: Double? = nil) -> Double? {
        guard isTimed, lines.contains(line),
              !line.isBlank, let start = line.startTimeSeconds, start.isFinite else {
            return nil
        }
        let clampedLow = max(0, start)
        if let trackDuration, trackDuration.isFinite, trackDuration > 0 {
            return min(clampedLow, trackDuration)
        }
        return clampedLow
    }

    /// Builds a deduplicated translation batch plan skipping blank and instrumental lines.
    public func translationBatchPlan() -> LyricsTranslationBatchPlan {
        LyricsTranslationBatchPlan(document: self)
    }
}

/// Validates and normalizes Jellyfin track item IDs before building paths or cache keys.
public enum LyricsItemIDValidator: Sendable {
    public static func stripJellyfinPrefix(_ raw: String) -> String {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.hasPrefix("jf:") {
            return String(trimmed.dropFirst(3)).trimmingCharacters(in: .whitespacesAndNewlines)
        }
        return trimmed
    }

    public static func validatedItemID(_ raw: String) throws -> String {
        let cleaned = stripJellyfinPrefix(raw)
        guard !cleaned.isEmpty,
              !cleaned.contains("/"),
              !cleaned.contains("\\"),
              !cleaned.contains("?"),
              !cleaned.contains("#"),
              !cleaned.contains(".."),
              cleaned.rangeOfCharacter(from: .whitespacesAndNewlines) == nil
        else {
            throw JellyfinClientError.invalidResponse("Invalid lyrics item identifier.")
        }
        return cleaned
    }
}

/// Result returned by a single Jellyfin `/Audio/{itemId}/Lyrics` request.
public enum LyricsFetchResult: Equatable, Hashable, Sendable {
    case available(LyricsDocument)
    case missing
}

/// Where a loaded lyrics outcome originated.
public enum LyricsLoadSource: String, Codable, Equatable, Hashable, Sendable {
    case remote
    case cache
}

/// Outcome returned by `LyricsService.loadLyrics(...)`.
public enum LyricsLoadResult: Equatable, Hashable, Sendable {
    case available(LyricsDocument, source: LyricsLoadSource)
    case missing(source: LyricsLoadSource)
    case unavailableOffline
}

/// Cache lookup strategy when loading lyrics for a track.
public enum LyricsCachePolicy: Equatable, Hashable, Sendable {
    /// Serve cached available lyrics immediately; hit remote on miss or stale negative cache.
    case cacheFirst
    /// Never perform network I/O; consult only the account's offline disk cache.
    case cacheOnly
    /// Fetch fresh lyrics from Jellyfin; fall back to cached available lyrics on transient failures.
    case refreshRemote
}

/// Persisted on-disk cache state for one track.
public enum CachedLyricsStatus: Codable, Equatable, Hashable, Sendable {
    case available(LyricsDocument)
    case missing
}

/// Persisted on-disk cache record for a track's lyrics under an account scope.
public struct CachedLyricsRecord: Codable, Equatable, Hashable, Sendable {
    public static let currentSchemaVersion = 1

    public let schemaVersion: Int
    public let itemID: String
    public let status: CachedLyricsStatus
    public let cachedAt: Date

    public init(
        itemID: String,
        status: CachedLyricsStatus,
        cachedAt: Date = Date(),
        schemaVersion: Int = CachedLyricsRecord.currentSchemaVersion
    ) {
        self.schemaVersion = schemaVersion
        self.itemID = LyricsItemIDValidator.stripJellyfinPrefix(itemID)
        self.status = status
        self.cachedAt = cachedAt
    }
}

/// Summary statistics for an account's durable offline lyrics store.
public struct OfflineLyricsStats: Equatable, Hashable, Sendable {
    public let scope: AccountScope
    public let entryCount: Int
    public let availableCount: Int
    public let missingCount: Int
    public let totalBytes: Int64

    public init(
        scope: AccountScope,
        entryCount: Int,
        availableCount: Int,
        missingCount: Int,
        totalBytes: Int64
    ) {
        self.scope = scope
        self.entryCount = entryCount
        self.availableCount = availableCount
        self.missingCount = missingCount
        self.totalBytes = totalBytes
    }
}

/// Summary returned by a batch lyrics prefetch pass.
public struct LyricsPrefetchReport: Equatable, Hashable, Sendable {
    public let fetched: Int
    public let missing: Int
    public let skippedCached: Int
    public let failed: Int

    public static let empty = LyricsPrefetchReport(fetched: 0, missing: 0, skippedCached: 0, failed: 0)

    public init(fetched: Int, missing: Int, skippedCached: Int, failed: Int) {
        self.fetched = fetched
        self.missing = missing
        self.skippedCached = skippedCached
        self.failed = failed
    }
}
