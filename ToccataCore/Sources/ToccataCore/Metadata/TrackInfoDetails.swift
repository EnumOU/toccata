import Foundation

/// Structured metadata displayed in the Track Info inspector for both Jellyfin and local songs.
public struct TrackInfoDetails: Equatable, Sendable {
    public let title: String
    public let artist: String
    public let albumTitle: String
    public let albumArtist: String
    public let discNumber: Int?
    public let trackNumber: Int?
    public let durationDisplay: String
    public let exactDurationSeconds: Double
    public let releaseDateDisplay: String?
    public let genres: [String]
    public let playCount: Int?
    public let lastPlayedDisplay: String?
    public let dateAddedDisplay: String?
    public let isFavorite: Bool

    public let container: String?
    public let codec: String?
    public let bitrateDisplay: String?
    public let sampleRateDisplay: String?
    public let channelsDisplay: String?
    public let fileSizeDisplay: String?
    public let normalizationGainDisplay: String?
    public let formatSummary: String?

    public let sourceLabel: String
    public let jellyfinItemID: String?
    public let fallbackArtwork: FallbackArtworkStyle

    public var hasAudioDetails: Bool {
        container != nil
            || codec != nil
            || bitrateDisplay != nil
            || sampleRateDisplay != nil
            || channelsDisplay != nil
            || fileSizeDisplay != nil
            || normalizationGainDisplay != nil
    }

    public var trackNumberDisplay: String {
        trackNumber.map(String.init) ?? String(localized: "Unnumbered")
    }

    public var showsAlbumArtist: Bool {
        let trimmedAlbumArtist = albumArtist.trimmingCharacters(in: .whitespacesAndNewlines)
        let trimmedArtist = artist.trimmingCharacters(in: .whitespacesAndNewlines)
        return !trimmedAlbumArtist.isEmpty
            && trimmedAlbumArtist.localizedCaseInsensitiveCompare(trimmedArtist) != .orderedSame
    }
}

public enum TrackInfoBuilder: Sendable {
    public static func build(
        song: Song,
        jellyfinTrack: JellyfinTrack? = nil,
        syncedTrack: SyncedTrack? = nil,
        syncedAlbum: SyncedAlbum? = nil,
        isFavorite: Bool? = nil,
        locale: Locale = .current
    ) -> TrackInfoDetails {
        let effectiveJF = jellyfinTrack ?? syncedTrack?.track
        let discNumber: Int?
        let trackNumber: Int?

        if let effectiveJF {
            discNumber = effectiveJF.discNumber > 0 ? effectiveJF.discNumber : 1
            trackNumber = effectiveJF.trackNumber > 0 ? effectiveJF.trackNumber : nil
        } else {
            discNumber = nil
            trackNumber = song.track.number > 0 ? song.track.number : nil
        }

        let exactDuration = MetadataDurationFormatter.knownDuration(effectiveJF?.durationSeconds ?? song.duration)
        let durationDisplay = MetadataDurationFormatter.formatTrack(exactDuration)

        let fallbackYear = MetadataDateFormatter.validatedYear(effectiveJF?.productionYear)
            ?? MetadataDateFormatter.validatedYear(syncedAlbum?.productionYear)
            ?? MetadataDateFormatter.extractYear(from: song.album.year)
        let releaseDateDisplay = MetadataDateFormatter.formatReleaseDate(
            syncedTrack?.releaseDate,
            productionYear: fallbackYear,
            locale: locale
        )

        let genres = collectGenres(
            trackGenres: syncedTrack?.genres ?? [],
            albumGenres: syncedAlbum?.genres ?? []
        )

        let container = effectiveJF?.container?
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .nonEmpty?
            .uppercased()
        let codec = effectiveJF?.codec?
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .nonEmpty?
            .uppercased()

        let bitrateDisplay: String? = effectiveJF?.bitrate.flatMap { bps in
            guard bps > 0 else { return nil }
            return "\(Int((Double(bps) / 1000.0).rounded())) kbps"
        }

        let sampleRateDisplay: String? = effectiveJF?.sampleRate.flatMap { hz in
            guard hz > 0 else { return nil }
            return AudioMetadataFormatter.sampleRate(Double(hz), locale: locale)
        }

        let channelsDisplay: String? = effectiveJF?.channels.flatMap { count in
            guard count > 0 else { return nil }
            switch count {
            case 1: return String(localized: "Mono (1 ch)")
            case 2: return String(localized: "Stereo (2 ch)")
            case 6: return String(localized: "5.1 (6 ch)")
            case 8: return String(localized: "7.1 (8 ch)")
            default: return String(localized: "\(count) channels")
            }
        }

        let fileSizeDisplay = effectiveJF?.sizeBytes.flatMap(MetadataDurationFormatter.formatFileSize)
        let normalizationGainDisplay: String? = effectiveJF?.normalizationGainDB.flatMap { gain in
            guard gain.isFinite else { return nil }
            return String(format: "%+.1f dB", locale: locale, gain)
        }

        let formatSummary = effectiveJF?.formatSummary(locale: locale).nonEmpty
        let itemID = effectiveJF?.id ?? song.track.jellyfinID
        let sourceLabel = itemID != nil ? String(localized: "Jellyfin Library") : String(localized: "Local Audio")

        let fallbackArtwork = FallbackArtworkStyle.forAlbum(
            id: song.album.id,
            title: song.album.title,
            artist: song.album.artist
        )

        return TrackInfoDetails(
            title: song.title,
            artist: song.artist,
            albumTitle: song.album.title,
            albumArtist: song.album.artist,
            discNumber: discNumber,
            trackNumber: trackNumber,
            durationDisplay: durationDisplay,
            exactDurationSeconds: exactDuration,
            releaseDateDisplay: releaseDateDisplay,
            genres: genres,
            playCount: syncedTrack?.playCount,
            lastPlayedDisplay: MetadataDateFormatter.formatShortDate(syncedTrack?.lastPlayedDate, locale: locale),
            dateAddedDisplay: MetadataDateFormatter.formatShortDate(syncedTrack?.dateCreated, locale: locale),
            isFavorite: isFavorite ?? syncedTrack?.isFavorite ?? false,
            container: container,
            codec: codec,
            bitrateDisplay: bitrateDisplay,
            sampleRateDisplay: sampleRateDisplay,
            channelsDisplay: channelsDisplay,
            fileSizeDisplay: fileSizeDisplay,
            normalizationGainDisplay: normalizationGainDisplay,
            formatSummary: formatSummary,
            sourceLabel: sourceLabel,
            jellyfinItemID: itemID,
            fallbackArtwork: fallbackArtwork
        )
    }

    private static func collectGenres(trackGenres: [String], albumGenres: [String]) -> [String] {
        var result: [String] = []
        var seen = Set<String>()
        let cleanedTrackGenres = trackGenres.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
        for raw in (cleanedTrackGenres.isEmpty ? albumGenres : cleanedTrackGenres) {
            let cleaned = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !cleaned.isEmpty else { continue }
            if seen.insert(cleaned.lowercased()).inserted {
                result.append(cleaned)
            }
        }
        return result
    }
}

private extension String {
    var nonEmpty: String? {
        isEmpty ? nil : self
    }
}
