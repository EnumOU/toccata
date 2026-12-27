import Foundation

/// Preference keys shared by album detail views for optional metadata presentation.
public enum AlbumMetadataPreferences: Sendable {
    public static let groupClassicalMovementsKey = "toccata.album.groupClassicalMovements"
    public static let defaultGroupClassicalMovements = false
}

/// A single track row inside an album presentation, preserving the exact playback index
/// into `AlbumPresentation.orderedSongs` so visual order always matches playback order.
public struct AlbumTrackItem: Identifiable, Hashable, Sendable {
    public let id: String
    public let song: Song
    public let playbackIndex: Int
    public let discNumber: Int
    public let trackNumber: Int?
    public let displayTitle: String
    public let movementOrdinal: Int?
    public let duration: Double
    public let jellyfinTrack: JellyfinTrack?
    public let syncedTrack: SyncedTrack?

    public var isUnnumbered: Bool { trackNumber == nil }

    public var formattedTrackNumber: String {
        trackNumber.map(String.init) ?? "–"
    }

    public init(
        id: String,
        song: Song,
        playbackIndex: Int,
        discNumber: Int,
        trackNumber: Int?,
        displayTitle: String,
        movementOrdinal: Int? = nil,
        duration: Double,
        jellyfinTrack: JellyfinTrack? = nil,
        syncedTrack: SyncedTrack? = nil
    ) {
        self.id = id
        self.song = song
        self.playbackIndex = playbackIndex
        self.discNumber = discNumber
        self.trackNumber = trackNumber
        self.displayTitle = displayTitle
        self.movementOrdinal = movementOrdinal
        self.duration = duration
        self.jellyfinTrack = jellyfinTrack
        self.syncedTrack = syncedTrack
    }
}

/// A contiguous group of classical movements belonging to the same work and recording.
public struct ClassicalWorkGroup: Identifiable, Hashable, Sendable {
    public let id: String
    public let title: String
    public let items: [AlbumTrackItem]
    public let totalDuration: Double

    public var firstPlaybackIndex: Int {
        items.first?.playbackIndex ?? 0
    }

    public var durationSummary: String? {
        MetadataDurationFormatter.formatSummary(totalDuration)
    }

    public init(id: String, title: String, items: [AlbumTrackItem]) {
        self.id = id
        self.title = title
        self.items = items
        self.totalDuration = items.reduce(0.0) { $0 + max(0, $1.duration) }
    }
}

/// A visual row element inside an album disc section: either a standalone track or a classical work group.
public enum AlbumDiscContent: Identifiable, Hashable, Sendable {
    case track(AlbumTrackItem)
    case work(ClassicalWorkGroup)

    public var id: String {
        switch self {
        case let .track(item): "track:\(item.id)"
        case let .work(group): "work:\(group.id)"
        }
    }

    public var items: [AlbumTrackItem] {
        switch self {
        case let .track(item): [item]
        case let .work(group): group.items
        }
    }
}

/// Tracks belonging to a single disc of an album.
public struct AlbumDiscSection: Identifiable, Hashable, Sendable {
    public let id: Int
    public let discNumber: Int
    public let items: [AlbumTrackItem]
    public let content: [AlbumDiscContent]
    public let totalDuration: Double

    public var title: String { String(localized: "Disc \(discNumber)") }

    public var durationSummary: String? {
        MetadataDurationFormatter.formatSummary(totalDuration)
    }

    public var summaryLine: String {
        let count = MetadataCountFormatter.songs(items.count)
        if let durationSummary {
            return "\(count) · \(durationSummary)"
        }
        return count
    }

    public init(discNumber: Int, items: [AlbumTrackItem], content: [AlbumDiscContent]) {
        self.id = discNumber
        self.discNumber = discNumber
        self.items = items
        self.content = content
        self.totalDuration = items.reduce(0.0) { $0 + max(0, $1.duration) }
    }
}

/// Complete, playback-aligned presentation model for `AlbumView`.
public struct AlbumPresentation: Equatable, Sendable {
    public let album: Album
    public let releaseYear: String?
    public let releaseDateDisplay: String?
    public let description: String?
    public let genres: [String]
    public let totalDuration: Double
    public let durationSummary: String?
    public let discSections: [AlbumDiscSection]
    public let orderedSongs: [Song]
    public let showsDiscHeaders: Bool
    public let hasDetectableClassicalWorks: Bool
    public let isGroupingClassicalMovements: Bool
    public let hasUnnumberedTracks: Bool
    public let fallbackArtwork: FallbackArtworkStyle

    public var headerSummary: String {
        var parts: [String] = []
        if let releaseYear, !releaseYear.isEmpty {
            parts.append(releaseYear)
        }
        if showsDiscHeaders {
            parts.append(discSections.count == 1
                ? String(localized: "1 disc")
                : String(localized: "\(discSections.count) discs"))
        }
        let songCount = orderedSongs.count
        parts.append(MetadataCountFormatter.songs(songCount))
        if let durationSummary {
            parts.append(durationSummary)
        }
        return parts.joined(separator: " · ")
    }

    public var footerSummary: String {
        let songCount = orderedSongs.count
        let countText = MetadataCountFormatter.songs(songCount)
        if let durationSummary {
            return "\(countText), \(durationSummary)"
        }
        return countText
    }
}

public enum AlbumPresentationBuilder: Sendable {
    private struct TrackOrder: Comparable {
        let disc: Int
        let number: Int?
        let title: String
        let id: String
        let index: Int

        init(disc: Int, number: Int, title: String, id: String, index: Int) {
            self.disc = max(1, disc)
            self.number = number > 0 ? number : nil
            self.title = title
            self.id = id
            self.index = index
        }

        static func < (lhs: Self, rhs: Self) -> Bool {
            if lhs.disc != rhs.disc { return lhs.disc < rhs.disc }
            if lhs.number != rhs.number {
                guard let left = lhs.number else { return false }
                guard let right = rhs.number else { return true }
                return left < right
            }
            let order = lhs.title.localizedStandardCompare(rhs.title)
            if order != .orderedSame { return order == .orderedAscending }
            if lhs.title != rhs.title { return lhs.title < rhs.title }
            if lhs.id != rhs.id { return lhs.id < rhs.id }
            return lhs.index < rhs.index
        }
    }

    private struct OrderedEntry {
        let order: TrackOrder
        let song: Song
        let jellyfinTrack: JellyfinTrack?
        let syncedTrack: SyncedTrack?

        var duration: Double {
            MetadataDurationFormatter.knownDuration(jellyfinTrack?.durationSeconds ?? song.duration)
        }
    }

    static func orderTracks(_ tracks: [JellyfinTrack]) -> [JellyfinTrack] {
        tracks.enumerated().map { index, track in
            (track, TrackOrder(disc: track.discNumber, number: track.trackNumber,
                               title: track.title, id: track.id, index: index))
        }.sorted { $0.1 < $1.1 }.map { $0.0 }
    }

    /// Deterministically orders album songs by disc number, numbered tracks before unnumbered (`0`),
    /// natural title comparison, stable recording ID tie-break, and original index tie-break.
    public static func orderSongs(
        _ songs: [Song],
        tracksBySongID: [Song.ID: JellyfinTrack] = [:],
        syncedTracksByItemID: [String: SyncedTrack] = [:]
    ) -> [Song] {
        orderedEntries(songs, tracksBySongID: tracksBySongID, syncedTracksByItemID: syncedTracksByItemID).map(\.song)
    }

    /// Builds a complete album presentation whose displayed disc sections and optional classical
    /// movement groups match `orderedSongs` 1:1 without ever reordering across grouping toggles.
    public static func build(
        album: Album,
        syncedAlbum: SyncedAlbum? = nil,
        tracksBySongID: [Song.ID: JellyfinTrack] = [:],
        syncedTracksByItemID: [String: SyncedTrack] = [:],
        groupClassicalMovements: Bool = AlbumMetadataPreferences.defaultGroupClassicalMovements,
        locale: Locale = .current
    ) -> AlbumPresentation {
        let sorted = orderedEntries(
            album.songs,
            tracksBySongID: tracksBySongID,
            syncedTracksByItemID: syncedTracksByItemID
        )

        var orderedSongs: [Song] = []
        orderedSongs.reserveCapacity(sorted.count)

        var itemsByDisc: [Int: [AlbumTrackItem]] = [:]
        var discOrder: [Int] = []

        for (playbackIndex, entry) in sorted.enumerated() {
            orderedSongs.append(entry.song)
            let item = AlbumTrackItem(
                id: "\(playbackIndex)|\(entry.song.id)",
                song: entry.song,
                playbackIndex: playbackIndex,
                discNumber: entry.order.disc,
                trackNumber: entry.order.number,
                displayTitle: entry.song.title,
                duration: entry.duration,
                jellyfinTrack: entry.jellyfinTrack,
                syncedTrack: entry.syncedTrack
            )
            if itemsByDisc[entry.order.disc] == nil {
                discOrder.append(entry.order.disc)
            }
            itemsByDisc[entry.order.disc, default: []].append(item)
        }

        var hasDetectableClassicalWorks = false
        let discSections: [AlbumDiscSection] = discOrder.map { discNumber in
            let discItems = itemsByDisc[discNumber] ?? []
            let groupedContent = buildClassicalContent(for: discItems, discNumber: discNumber)
            if groupedContent.contains(where: {
                if case .work = $0 { return true }
                return false
            }) {
                hasDetectableClassicalWorks = true
            }
            let activeContent: [AlbumDiscContent] = groupClassicalMovements
                ? groupedContent
                : discItems.map { .track($0) }
            return AlbumDiscSection(discNumber: discNumber, items: discItems, content: activeContent)
        }

        let resolvedYearInt = resolveReleaseYear(
            album: album,
            syncedAlbum: syncedAlbum,
            entries: sorted
        )
        let releaseYear = resolvedYearInt.map(String.init)
        let releaseDateDisplay = resolveReleaseDateDisplay(
            resolvedYear: resolvedYearInt,
            entries: sorted,
            locale: locale
        )

        let description = MetadataTextNormalizer.normalizeDescription(syncedAlbum?.overview)
        let genres = collectGenres(syncedAlbum: syncedAlbum, entries: sorted)

        let tracksDuration = discSections.reduce(0.0) { $0 + $1.totalDuration }
        let totalDuration = tracksDuration > 0
            ? tracksDuration
            : MetadataDurationFormatter.knownDuration(syncedAlbum?.durationSeconds ?? 0)
        let durationSummary = MetadataDurationFormatter.formatSummary(totalDuration)
        let showsDiscHeaders = discSections.count > 1 || (discSections.first?.discNumber ?? 1) > 1
        let hasUnnumberedTracks = sorted.contains { $0.order.number == nil }
        let fallbackArtwork = FallbackArtworkStyle.forAlbum(
            id: album.id,
            title: album.title,
            artist: album.artist
        )

        return AlbumPresentation(
            album: album,
            releaseYear: releaseYear,
            releaseDateDisplay: releaseDateDisplay,
            description: description,
            genres: genres,
            totalDuration: totalDuration,
            durationSummary: durationSummary,
            discSections: discSections,
            orderedSongs: orderedSongs,
            showsDiscHeaders: showsDiscHeaders,
            hasDetectableClassicalWorks: hasDetectableClassicalWorks,
            isGroupingClassicalMovements: groupClassicalMovements && hasDetectableClassicalWorks,
            hasUnnumberedTracks: hasUnnumberedTracks,
            fallbackArtwork: fallbackArtwork
        )
    }

    private static func orderedEntries(
        _ songs: [Song],
        tracksBySongID: [Song.ID: JellyfinTrack],
        syncedTracksByItemID: [String: SyncedTrack]
    ) -> [OrderedEntry] {
        songs.enumerated().map { index, song in
            let syncedTrack = song.track.jellyfinID.flatMap { syncedTracksByItemID[$0] }
            let effectiveJF = tracksBySongID[song.id] ?? syncedTrack?.track
            return OrderedEntry(
                order: TrackOrder(disc: effectiveJF?.discNumber ?? 1,
                                  number: effectiveJF?.trackNumber ?? song.track.number,
                                  title: song.title, id: effectiveJF?.id ?? song.track.jellyfinID ?? song.id,
                                  index: index),
                song: song,
                jellyfinTrack: effectiveJF,
                syncedTrack: syncedTrack
            )
        }.sorted { $0.order < $1.order }
    }

    private static func buildClassicalContent(
        for discItems: [AlbumTrackItem],
        discNumber: Int
    ) -> [AlbumDiscContent] {
        guard discItems.count >= 2 else {
            return discItems.map { .track($0) }
        }

        let parsedItems: [(item: AlbumTrackItem, parsed: ClassicalMovementParser.ParsedTitle?)] = discItems.map { item in
            (item, ClassicalMovementParser.parse(item.song.title))
        }

        var result: [AlbumDiscContent] = []
        var idx = 0

        while idx < parsedItems.count {
            let current = parsedItems[idx]
            guard let startParsed = current.parsed else {
                result.append(.track(current.item))
                idx += 1
                continue
            }

            var run: [(item: AlbumTrackItem, parsed: ClassicalMovementParser.ParsedTitle)] = [(current.item, startParsed)]
            var lastOrdinal = startParsed.movementOrdinal
            var nextIdx = idx + 1

            while nextIdx < parsedItems.count {
                let candidate = parsedItems[nextIdx]
                guard let candidateParsed = candidate.parsed,
                      let previous = run.last,
                      canExtendClassicalRun(previous: previous, candidate: (candidate.item, candidateParsed),
                                            lastOrdinal: lastOrdinal)
                else {
                    break
                }
                run.append((candidate.item, candidateParsed))
                lastOrdinal = candidateParsed.movementOrdinal ?? lastOrdinal
                nextIdx += 1
            }

            if run.count >= 2, isValidClassicalGroup(run) {
                let workItems = run.map { pair in
                    AlbumTrackItem(
                        id: pair.item.id,
                        song: pair.item.song,
                        playbackIndex: pair.item.playbackIndex,
                        discNumber: pair.item.discNumber,
                        trackNumber: pair.item.trackNumber,
                        displayTitle: pair.parsed.movementTitle,
                        movementOrdinal: pair.parsed.movementOrdinal,
                        duration: pair.item.duration,
                        jellyfinTrack: pair.item.jellyfinTrack,
                        syncedTrack: pair.item.syncedTrack
                    )
                }
                let groupID = "d\(discNumber)-\(workItems[0].playbackIndex)-\(startParsed.normalizedWorkKey)"
                result.append(.work(ClassicalWorkGroup(id: groupID, title: startParsed.workTitle, items: workItems)))
            } else {
                for pair in run {
                    result.append(.track(pair.item))
                }
            }

            idx = nextIdx
        }

        return result
    }

    private static func canExtendClassicalRun(
        previous: (item: AlbumTrackItem, parsed: ClassicalMovementParser.ParsedTitle),
        candidate: (item: AlbumTrackItem, parsed: ClassicalMovementParser.ParsedTitle),
        lastOrdinal: Int?
    ) -> Bool {
        guard previous.parsed.normalizedWorkKey == candidate.parsed.normalizedWorkKey else {
            return false
        }

        // Do not merge different performers / recordings.
        let prevArtist = previous.item.song.artist.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let nextArtist = candidate.item.song.artist.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard prevArtist == nextArtist else {
            return false
        }

        // Do not merge recordings from different release years or dates.
        let prevYear = MetadataDateFormatter.validatedYear(previous.item.jellyfinTrack?.productionYear)
            ?? MetadataDateFormatter.extractYear(from: previous.item.syncedTrack?.releaseDate)
        let nextYear = MetadataDateFormatter.validatedYear(candidate.item.jellyfinTrack?.productionYear)
            ?? MetadataDateFormatter.extractYear(from: candidate.item.syncedTrack?.releaseDate)
        if let prevYear, let nextYear, prevYear != nextYear {
            return false
        }

        let prevDate = previous.item.syncedTrack?.releaseDate?.trimmingCharacters(in: .whitespacesAndNewlines)
        let nextDate = candidate.item.syncedTrack?.releaseDate?.trimmingCharacters(in: .whitespacesAndNewlines)
        if let prevDate, !prevDate.isEmpty, let nextDate, !nextDate.isEmpty, prevDate != nextDate {
            return false
        }

        // Reject duplicate or backwards movement ordinals (e.g., two recordings of "I. Allegro").
        if let prevOrdinal = lastOrdinal,
           let nextOrdinal = candidate.parsed.movementOrdinal {
            guard nextOrdinal > prevOrdinal else { return false }
        }

        // If the previous item used a bare "I " ordinal without punctuation, require ordinal 2 next.
        if previous.parsed.isBareRomanOne {
            guard candidate.parsed.movementOrdinal == 2 else { return false }
        }

        return true
    }

    private static func isValidClassicalGroup(
        _ run: [(item: AlbumTrackItem, parsed: ClassicalMovementParser.ParsedTitle)]
    ) -> Bool {
        guard run.count >= 2 else { return false }
        // Require either a strong classical work marker or strictly increasing explicit movement ordinals.
        if run.contains(where: { $0.parsed.hasStrongWorkMarker }) {
            return true
        }
        let ordinals = run.compactMap(\.parsed.movementOrdinal)
        guard ordinals.count == run.count else { return false }
        for idx in 1..<ordinals.count where ordinals[idx] <= ordinals[idx - 1] {
            return false
        }
        return true
    }

    private static func resolveReleaseYear(
        album: Album,
        syncedAlbum: SyncedAlbum?,
        entries: [OrderedEntry]
    ) -> Int? {
        if let year = MetadataDateFormatter.validatedYear(syncedAlbum?.productionYear) {
            return year
        }
        if let year = MetadataDateFormatter.extractYear(from: album.year) {
            return year
        }
        for entry in entries {
            if let year = MetadataDateFormatter.validatedYear(entry.jellyfinTrack?.productionYear) {
                return year
            }
        }
        for entry in entries {
            if let year = MetadataDateFormatter.extractYear(from: entry.syncedTrack?.releaseDate) {
                return year
            }
        }
        return nil
    }

    private static func resolveReleaseDateDisplay(
        resolvedYear: Int?,
        entries: [OrderedEntry],
        locale: Locale
    ) -> String? {
        let releaseDates = entries.compactMap { entry -> String? in
            guard let raw = entry.syncedTrack?.releaseDate?.trimmingCharacters(in: .whitespacesAndNewlines),
                  !raw.isEmpty,
                  MetadataDateFormatter.parseISO8601Date(raw) != nil
            else {
                return nil
            }
            return raw
        }
        if let first = releaseDates.first {
            let uniqueDates = Set(releaseDates.map { String($0.prefix(10)) })
            if uniqueDates.count == 1,
               MetadataDateFormatter.extractYear(from: first) == resolvedYear {
                return MetadataDateFormatter.formatReleaseDate(first, productionYear: resolvedYear, locale: locale)
            }
        }
        return resolvedYear.map(String.init)
    }

    private static func collectGenres(
        syncedAlbum: SyncedAlbum?,
        entries: [OrderedEntry]
    ) -> [String] {
        var result: [String] = []
        var seen = Set<String>()

        func appendGenres(_ list: [String]) {
            for raw in list {
                let cleaned = raw.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !cleaned.isEmpty else { continue }
                let key = cleaned.lowercased()
                if seen.insert(key).inserted {
                    result.append(cleaned)
                }
            }
        }

        if let syncedAlbum {
            appendGenres(syncedAlbum.genres)
        }
        for entry in entries {
            if let syncedTrack = entry.syncedTrack {
                appendGenres(syncedTrack.genres)
            }
        }
        return result
    }
}
