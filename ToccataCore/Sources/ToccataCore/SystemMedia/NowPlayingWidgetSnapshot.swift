import CoreGraphics
import CryptoKit
import Foundation
import os
#if canImport(ImageIO)
import ImageIO
#endif
#if canImport(UniformTypeIdentifiers)
import UniformTypeIdentifiers
#endif

/// Cover-derived Gallery atmosphere palette serialized for WidgetKit backgrounds.
public struct WidgetArtworkPalette: Hashable, Sendable, Codable {
    public struct RGB: Hashable, Sendable, Codable {
        public let red: Double
        public let green: Double
        public let blue: Double

        public init(red: Double, green: Double, blue: Double) {
            self.red = min(max(0, red), 1)
            self.green = min(max(0, green), 1)
            self.blue = min(max(0, blue), 1)
        }
    }

    public let primary: RGB
    public let secondary: RGB

    public init(primary: RGB, secondary: RGB) {
        self.primary = primary
        self.secondary = secondary
    }
}

/// Guard tying a shared widget write to either an active authenticated session token or a signed-out epoch.
///
/// Prevents stale async callbacks from writing account A's track or artwork after sign-out or account switch.
public enum SystemMediaWriteGuard: Equatable, Sendable {
    case authenticated(AccountSessionToken)
    case signedOut(epoch: UInt64)

    public var accountStorageKey: String? {
        switch self {
        case let .authenticated(token): token.scope.storageKey
        case .signedOut: nil
        }
    }

    public var epoch: UInt64 {
        switch self {
        case let .authenticated(token): token.epoch
        case let .signedOut(epoch): epoch
        }
    }

    public func isValid(in tracker: SessionEpochTracker) -> Bool {
        switch self {
        case let .authenticated(token):
            tracker.isValid(token)
        case let .signedOut(epoch):
            tracker.activeScope == nil && tracker.currentEpoch == epoch
        }
    }
}

/// Versioned, account-safe Now Playing snapshot shared between the host app and `ToccataWidget`.
///
/// Security:
/// - Contains no server URLs, usernames, tokens, or absolute filesystem paths.
/// - Uses opaque `accountStorageKey` (SHA-256) and validated relative `artworkFilename`.
/// - Always restricts `deepLinkURL` to a validated `SystemMediaDeepLink` (`toccata://now-playing`).
public struct NowPlayingWidgetSnapshot: Hashable, Sendable, Codable {
    public static let currentSchemaVersion = 1

    public let schemaVersion: Int
    public let accountStorageKey: String?
    public let sessionEpoch: UInt64
    public let trackID: String
    public let trackTitle: String
    public let artistName: String
    public let albumTitle: String
    public let duration: Double
    public let elapsed: Double
    public let playbackState: SystemPlaybackState
    public let isBuffering: Bool
    public let isFavorite: Bool
    public let canFavorite: Bool
    public let isAtQueueEnd: Bool
    public let repeatMode: PlaybackQueue.RepeatMode
    public let queueIndex: Int
    public let queueCount: Int
    public let artworkFilename: String?
    public let artworkKey: String?
    public let palette: WidgetArtworkPalette?
    public let updatedAt: Date
    public let deepLinkURL: URL

    public init(
        schemaVersion: Int = NowPlayingWidgetSnapshot.currentSchemaVersion,
        accountStorageKey: String?,
        sessionEpoch: UInt64,
        trackID: String,
        trackTitle: String,
        artistName: String,
        albumTitle: String,
        duration: Double,
        elapsed: Double,
        playbackState: SystemPlaybackState,
        isBuffering: Bool = false,
        isFavorite: Bool = false,
        canFavorite: Bool = false,
        isAtQueueEnd: Bool = false,
        repeatMode: PlaybackQueue.RepeatMode = .off,
        queueIndex: Int = 0,
        queueCount: Int = 1,
        artworkFilename: String? = nil,
        artworkKey: String? = nil,
        palette: WidgetArtworkPalette? = nil,
        updatedAt: Date = Date(),
        deepLinkURL: URL = SystemMediaDeepLink.nowPlayingURL
    ) {
        let safeDuration = duration.isFinite ? max(0, duration) : 0
        let safeElapsed = elapsed.isFinite ? min(max(0, elapsed), safeDuration) : 0
        let validatedLink = SystemMediaDeepLink(url: deepLinkURL)?.url ?? SystemMediaDeepLink.nowPlayingURL
        let validatedFilename = artworkFilename.flatMap(Self.validatedSafeFilename)

        self.schemaVersion = schemaVersion
        self.accountStorageKey = accountStorageKey
        self.sessionEpoch = sessionEpoch
        self.trackID = trackID
        self.trackTitle = trackTitle
        self.artistName = artistName
        self.albumTitle = albumTitle
        self.duration = safeDuration
        self.elapsed = safeElapsed
        self.playbackState = playbackState
        self.isBuffering = isBuffering
        self.isFavorite = isFavorite
        self.canFavorite = canFavorite
        self.isAtQueueEnd = isAtQueueEnd
        self.repeatMode = repeatMode
        self.queueIndex = max(0, queueIndex)
        self.queueCount = max(1, queueCount)
        self.artworkFilename = validatedFilename
        self.artworkKey = artworkKey
        self.palette = palette
        self.updatedAt = updatedAt
        self.deepLinkURL = validatedLink
    }

    /// Creates a widget snapshot directly from a `NowPlayingTrackState`.
    public init(
        state: NowPlayingTrackState,
        artworkFilename: String? = nil,
        palette: WidgetArtworkPalette? = nil,
        updatedAt: Date = Date()
    ) {
        self.init(
            accountStorageKey: state.accountStorageKey,
            sessionEpoch: state.sessionEpoch,
            trackID: state.trackID,
            trackTitle: state.title,
            artistName: state.artist,
            albumTitle: state.albumTitle,
            duration: state.duration,
            elapsed: state.elapsed,
            playbackState: state.playbackState,
            isBuffering: state.isBuffering,
            isFavorite: state.favoriteState.isFavorite,
            canFavorite: state.favoriteState.isToggleable,
            isAtQueueEnd: state.isAtQueueEnd,
            repeatMode: state.repeatMode,
            queueIndex: state.queueIndex,
            queueCount: state.queueCount,
            artworkFilename: artworkFilename,
            artworkKey: state.artworkKey.opaqueDigest,
            palette: palette,
            updatedAt: updatedAt,
            deepLinkURL: SystemMediaDeepLink.nowPlayingURL
        )
    }

    public var isActivelyProgressing: Bool {
        playbackState == .playing && !isBuffering && duration > 0 && elapsed < duration
    }

    /// Estimated timestamp at which the current track will finish if playback continues uninterrupted.
    public var estimatedEndDate: Date? {
        guard isActivelyProgressing else { return nil }
        return updatedAt.addingTimeInterval(max(0, duration - elapsed))
    }

    /// Estimated start date of the current track for live WidgetKit progress intervals.
    public var estimatedStartDate: Date? {
        guard isActivelyProgressing else { return nil }
        return updatedAt.addingTimeInterval(-elapsed)
    }

    /// Projects the elapsed position at `date`, clamped to `[0, duration]`.
    public func projectedElapsed(at date: Date) -> Double {
        guard isActivelyProgressing else { return elapsed }
        let delta = max(0, date.timeIntervalSince(updatedAt))
        return min(duration, elapsed + delta)
    }

    /// Returns a copy with updated playback state/position (used when a timeline advances past `estimatedEndDate`).
    public func transitionedToEnded(at date: Date) -> NowPlayingWidgetSnapshot {
        let queueEnds = repeatMode == .off && queueIndex >= queueCount - 1
        return NowPlayingWidgetSnapshot(
            schemaVersion: schemaVersion,
            accountStorageKey: accountStorageKey,
            sessionEpoch: sessionEpoch,
            trackID: trackID,
            trackTitle: trackTitle,
            artistName: artistName,
            albumTitle: albumTitle,
            duration: duration,
            elapsed: duration,
            playbackState: queueEnds ? .ended : .paused,
            isBuffering: false,
            isFavorite: isFavorite,
            canFavorite: canFavorite,
            isAtQueueEnd: queueEnds,
            repeatMode: repeatMode,
            queueIndex: queueIndex,
            queueCount: queueCount,
            artworkFilename: artworkFilename,
            artworkKey: artworkKey,
            palette: palette,
            updatedAt: date,
            deepLinkURL: deepLinkURL
        )
    }

    /// Validates that a relative artwork filename cannot escape the shared artwork directory.
    public static func validatedSafeFilename(_ candidate: String) -> String? {
        let trimmed = candidate.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty,
              trimmed != ".",
              trimmed != "..",
              !trimmed.contains("/"),
              !trimmed.contains("\\"),
              !trimmed.contains(".."),
              !trimmed.contains("\0") else {
            return nil
        }
        return trimmed
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let schemaVersion = try container.decode(Int.self, forKey: .schemaVersion)
        let accountStorageKey = try container.decodeIfPresent(String.self, forKey: .accountStorageKey)
        let sessionEpoch = try container.decode(UInt64.self, forKey: .sessionEpoch)
        let trackID = try container.decode(String.self, forKey: .trackID)
        let trackTitle = try container.decode(String.self, forKey: .trackTitle)
        let artistName = try container.decode(String.self, forKey: .artistName)
        let albumTitle = try container.decode(String.self, forKey: .albumTitle)
        let duration = try container.decode(Double.self, forKey: .duration)
        let elapsed = try container.decode(Double.self, forKey: .elapsed)
        let playbackState = try container.decode(SystemPlaybackState.self, forKey: .playbackState)
        let isBuffering = try container.decodeIfPresent(Bool.self, forKey: .isBuffering) ?? false
        let isFavorite = try container.decodeIfPresent(Bool.self, forKey: .isFavorite) ?? false
        let canFavorite = try container.decodeIfPresent(Bool.self, forKey: .canFavorite) ?? false
        let isAtQueueEnd = try container.decodeIfPresent(Bool.self, forKey: .isAtQueueEnd) ?? false
        let repeatMode = try container.decodeIfPresent(PlaybackQueue.RepeatMode.self, forKey: .repeatMode) ?? .off
        let queueIndex = try container.decodeIfPresent(Int.self, forKey: .queueIndex) ?? 0
        let queueCount = try container.decodeIfPresent(Int.self, forKey: .queueCount) ?? 1
        let artworkFilename = try container.decodeIfPresent(String.self, forKey: .artworkFilename)
        let artworkKey = try container.decodeIfPresent(String.self, forKey: .artworkKey)
        let palette = try container.decodeIfPresent(WidgetArtworkPalette.self, forKey: .palette)
        let updatedAt = try container.decode(Date.self, forKey: .updatedAt)
        let rawURL = try container.decodeIfPresent(URL.self, forKey: .deepLinkURL) ?? SystemMediaDeepLink.nowPlayingURL

        self.init(
            schemaVersion: schemaVersion,
            accountStorageKey: accountStorageKey,
            sessionEpoch: sessionEpoch,
            trackID: trackID,
            trackTitle: trackTitle,
            artistName: artistName,
            albumTitle: albumTitle,
            duration: duration,
            elapsed: elapsed,
            playbackState: playbackState,
            isBuffering: isBuffering,
            isFavorite: isFavorite,
            canFavorite: canFavorite,
            isAtQueueEnd: isAtQueueEnd,
            repeatMode: repeatMode,
            queueIndex: queueIndex,
            queueCount: queueCount,
            artworkFilename: artworkFilename,
            artworkKey: artworkKey,
            palette: palette,
            updatedAt: updatedAt,
            deepLinkURL: rawURL
        )
    }
}

/// Decides when a snapshot update warrants calling `WidgetCenter.shared.reloadTimelines(ofKind:)`,
/// preserving Apple's daily reload budget by ignoring routine playback-tick updates.
public enum NowPlayingWidgetReloadPolicy {
    public static func shouldReloadTimeline(
        previous: NowPlayingWidgetSnapshot?,
        next: NowPlayingWidgetSnapshot?,
        seekDivergenceThreshold: TimeInterval = 2.5
    ) -> Bool {
        switch (previous, next) {
        case (nil, nil):
            return false
        case (nil, .some), (.some, nil):
            return true
        case let (.some(old), .some(new)):
            if old.accountStorageKey != new.accountStorageKey
                || old.sessionEpoch != new.sessionEpoch
                || old.trackID != new.trackID
                || old.trackTitle != new.trackTitle
                || old.artistName != new.artistName
                || old.albumTitle != new.albumTitle
                || old.playbackState != new.playbackState
                || old.isBuffering != new.isBuffering
                || old.isFavorite != new.isFavorite
                || old.canFavorite != new.canFavorite
                || old.isAtQueueEnd != new.isAtQueueEnd
                || old.repeatMode != new.repeatMode
                || old.queueIndex != new.queueIndex
                || old.queueCount != new.queueCount
                || old.artworkFilename != new.artworkFilename
                || old.artworkKey != new.artworkKey
                || old.palette != new.palette
                || abs(old.duration - new.duration) > 1.0 {
                return true
            }
            let expectedElapsed = old.projectedElapsed(at: new.updatedAt)
            if !old.isActivelyProgressing {
                return new.elapsed != expectedElapsed
            }
            return abs(new.elapsed - expectedElapsed) > seekDivergenceThreshold
        }
    }
}

/// Pure, unit-testable WidgetKit timeline planner shared by `ToccataWidget` and `ToccataCoreTests`.
public struct NowPlayingWidgetTimelinePlan: Equatable, Sendable {
    public struct Entry: Equatable, Sendable {
        public let date: Date
        public let snapshot: NowPlayingWidgetSnapshot?

        public init(date: Date, snapshot: NowPlayingWidgetSnapshot?) {
            self.date = date
            self.snapshot = snapshot
        }
    }

    public enum RefreshPolicy: Equatable, Sendable {
        /// No scheduled reload needed; host app pushes reloads on playback/account transitions.
        case never
        /// Reload after the final entry (for example, when an actively playing track reaches its end).
        case atEnd
    }

    public let entries: [Entry]
    public let refreshPolicy: RefreshPolicy

    public init(entries: [Entry], refreshPolicy: RefreshPolicy) {
        self.entries = entries
        self.refreshPolicy = refreshPolicy
    }
}

/// Builds deterministic WidgetKit timelines with automatic end-of-track staleness downgrading.
public enum NowPlayingWidgetTimelinePlanner {
    public static func makePlan(
        snapshot: NowPlayingWidgetSnapshot?,
        now: Date = Date()
    ) -> NowPlayingWidgetTimelinePlan {
        guard let snapshot else {
            return NowPlayingWidgetTimelinePlan(
                entries: [.init(date: now, snapshot: nil)],
                refreshPolicy: .never
            )
        }

        guard snapshot.isActivelyProgressing, let endDate = snapshot.estimatedEndDate else {
            return NowPlayingWidgetTimelinePlan(
                entries: [.init(date: now, snapshot: snapshot)],
                refreshPolicy: .never
            )
        }

        // If the app stopped updating (e.g. crashed or terminated) and the track's estimated end
        // has already passed, downgrade immediately so the widget does not claim "Playing" indefinitely.
        if now >= endDate {
            let ended = snapshot.transitionedToEnded(at: endDate)
            return NowPlayingWidgetTimelinePlan(
                entries: [.init(date: now, snapshot: ended)],
                refreshPolicy: .never
            )
        }

        let endEntry = snapshot.transitionedToEnded(at: endDate)
        return NowPlayingWidgetTimelinePlan(
            entries: [
                .init(date: now, snapshot: snapshot),
                .init(date: endDate, snapshot: endEntry)
            ],
            refreshPolicy: .atEnd
        )
    }
}

/// Validates and downscales widget artwork so extensions stay well within WidgetKit's memory budget.
public enum WidgetArtworkProcessor {
    public static let defaultMaxPixelDimension = 400
    public static let defaultMaxByteCount = 512 * 1024

    /// Validates image bytes and produces a widget-safe JPEG representation bounded in pixels and bytes.
    public static func prepareWidgetArtworkData(
        from rawData: Data,
        maxPixelDimension: Int = defaultMaxPixelDimension,
        maxByteCount: Int = defaultMaxByteCount
    ) -> Data? {
        guard !rawData.isEmpty else { return nil }
        #if canImport(ImageIO)
        guard let source = CGImageSourceCreateWithData(rawData as CFData, nil),
              CGImageSourceGetCount(source) > 0 else {
            return nil
        }

        let targetPixels = max(64, maxPixelDimension)
        let thumbnailOptions: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceThumbnailMaxPixelSize: targetPixels,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceShouldCacheImmediately: true
        ]
        guard let cgImage = CGImageSourceCreateThumbnailAtIndex(source, 0, thumbnailOptions as CFDictionary) else {
            return nil
        }
        return encodeJPEG(cgImage: cgImage, maxByteCount: maxByteCount)
        #else
        return rawData.count <= maxByteCount ? rawData : nil
        #endif
    }

    #if canImport(ImageIO)
    /// Downscales a `CGImage` to a widget-safe pixel ceiling and encodes it as bounded JPEG data.
    public static func prepareWidgetArtworkData(
        from cgImage: CGImage,
        maxPixelDimension: Int = defaultMaxPixelDimension,
        maxByteCount: Int = defaultMaxByteCount
    ) -> Data? {
        let targetPixels = max(64, maxPixelDimension)
        let width = cgImage.width
        let height = cgImage.height
        guard width > 0, height > 0 else { return nil }

        let maxSide = max(width, height)
        let resized: CGImage
        if maxSide > targetPixels {
            let scale = Double(targetPixels) / Double(maxSide)
            let dstWidth = max(1, Int((Double(width) * scale).rounded()))
            let dstHeight = max(1, Int((Double(height) * scale).rounded()))
            guard let colorSpace = CGColorSpace(name: CGColorSpace.sRGB),
                  let context = CGContext(
                      data: nil,
                      width: dstWidth,
                      height: dstHeight,
                      bitsPerComponent: 8,
                      bytesPerRow: 0,
                      space: colorSpace,
                      bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
                  ) else {
                return nil
            }
            context.interpolationQuality = .high
            context.draw(cgImage, in: CGRect(x: 0, y: 0, width: dstWidth, height: dstHeight))
            guard let scaledImage = context.makeImage() else { return nil }
            resized = scaledImage
        } else {
            resized = cgImage
        }
        return encodeJPEG(cgImage: resized, maxByteCount: maxByteCount)
    }

    public static func encodeJPEG(
        cgImage: CGImage,
        maxByteCount: Int = defaultMaxByteCount
    ) -> Data? {
        let qualities: [CGFloat] = [0.82, 0.68, 0.52, 0.38]
        for quality in qualities {
            let output = NSMutableData()
            let uti: CFString
            #if canImport(UniformTypeIdentifiers)
            uti = UTType.jpeg.identifier as CFString
            #else
            uti = "public.jpeg" as CFString
            #endif
            guard let destination = CGImageDestinationCreateWithData(output, uti, 1, nil) else {
                return nil
            }
            let props: [CFString: Any] = [kCGImageDestinationLossyCompressionQuality: quality]
            CGImageDestinationAddImage(destination, cgImage, props as CFDictionary)
            guard CGImageDestinationFinalize(destination) else { continue }
            if output.length <= maxByteCount || quality == qualities.last {
                return output as Data
            }
        }
        return nil
    }

    /// Extracts a darkened Gallery atmosphere palette from validated image bytes.
    public static func extractPalette(from imageData: Data) -> WidgetArtworkPalette? {
        guard !imageData.isEmpty,
              let source = CGImageSourceCreateWithData(imageData as CFData, nil),
              CGImageSourceGetCount(source) > 0,
              let cgImage = CGImageSourceCreateThumbnailAtIndex(
                  source,
                  0,
                  [
                      kCGImageSourceCreateThumbnailFromImageAlways: true,
                      kCGImageSourceThumbnailMaxPixelSize: 32,
                      kCGImageSourceCreateThumbnailWithTransform: true
                  ] as CFDictionary
              ) else {
            return nil
        }
        return extractPalette(from: cgImage)
    }

    public static func extractPalette(from cgImage: CGImage) -> WidgetArtworkPalette? {
        let sampleSize = 12
        let bytesPerPixel = 4
        let bytesPerRow = sampleSize * bytesPerPixel
        var pixels = [UInt8](repeating: 0, count: sampleSize * bytesPerRow)

        let drawn = pixels.withUnsafeMutableBytes { buffer -> Bool in
            guard let colorSpace = CGColorSpace(name: CGColorSpace.sRGB),
                  let context = CGContext(
                      data: buffer.baseAddress,
                      width: sampleSize,
                      height: sampleSize,
                      bitsPerComponent: 8,
                      bytesPerRow: bytesPerRow,
                      space: colorSpace,
                      bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
                  ) else {
                return false
            }

            context.interpolationQuality = .low
            context.draw(cgImage, in: CGRect(x: 0, y: 0, width: sampleSize, height: sampleSize))
            return true
        }
        guard drawn else { return nil }

        struct Candidate {
            let r: Double
            let g: Double
            let b: Double
            let score: Double
        }

        var sumR = 0.0
        var sumG = 0.0
        var sumB = 0.0
        var count = 0.0
        var candidates: [Candidate] = []

        for idx in stride(from: 0, to: pixels.count, by: bytesPerPixel) {
            let alpha = Double(pixels[idx + 3]) / 255.0
            guard alpha > 0.25 else { continue }
            let r = min(1.0, Double(pixels[idx]) / 255.0 / alpha)
            let g = min(1.0, Double(pixels[idx + 1]) / 255.0 / alpha)
            let b = min(1.0, Double(pixels[idx + 2]) / 255.0 / alpha)

            sumR += r
            sumG += g
            sumB += b
            count += 1

            let maxC = max(r, g, b)
            let minC = min(r, g, b)
            let saturation = maxC > 0 ? (maxC - minC) / maxC : 0
            let luminance = 0.2126 * r + 0.7152 * g + 0.0722 * b
            guard luminance > 0.08 && luminance < 0.92 else { continue }

            let midLuminanceWeight = 1.0 - abs(luminance - 0.45)
            let score = (saturation * 0.72 + 0.28) * max(0.15, midLuminanceWeight)
            candidates.append(Candidate(r: r, g: g, b: b, score: score))
        }

        guard count > 0 else { return nil }

        let avg = WidgetArtworkPalette.RGB(red: sumR / count, green: sumG / count, blue: sumB / count)
        let sorted = candidates.sorted { $0.score > $1.score }
        let first = sorted.first.map { WidgetArtworkPalette.RGB(red: $0.r, green: $0.g, blue: $0.b) } ?? avg
        let second = sorted.first(where: { candidate in
            let dr = candidate.r - first.red
            let dg = candidate.g - first.green
            let db = candidate.b - first.blue
            return (dr * dr + dg * dg + db * db) > 0.09
        }).map { WidgetArtworkPalette.RGB(red: $0.r, green: $0.g, blue: $0.b) } ?? avg

        return WidgetArtworkPalette(
            primary: darkened(first, maxLuminance: 0.44),
            secondary: darkened(second, maxLuminance: 0.26)
        )
    }

    private static func darkened(_ color: WidgetArtworkPalette.RGB, maxLuminance: Double) -> WidgetArtworkPalette.RGB {
        let luminance = 0.2126 * color.red + 0.7152 * color.green + 0.0722 * color.blue
        guard luminance > maxLuminance, luminance > 0 else { return color }
        let factor = maxLuminance / luminance
        return WidgetArtworkPalette.RGB(
            red: color.red * factor,
            green: color.green * factor,
            blue: color.blue * factor
        )
    }
    #endif
}

/// Thread-safe, atomic, account-isolated shared storage for the Now Playing widget snapshot and artwork.
///
/// Guarantees:
/// - Writes are guarded by `SessionEpochTracker` (when provided) and `SystemMediaWriteGuard` so stale
///   callbacks after sign-out or account switch are rejected before touching disk.
/// - Snapshot JSON and artwork bytes are written atomically inside the shared App Group directory
///   (or an injected directory URL in tests).
/// - Orphaned artwork files from previous tracks or accounts are pruned automatically.
/// - `clearAll()` removes both the snapshot file and all cached widget artwork files and notifies
///   the timeline reload callback.
public final class NowPlayingWidgetSnapshotStore: Sendable {
    public static let snapshotFilename = "now-playing-snapshot.json"
    public static let artworkDirectoryName = "artwork"

    private struct State: Sendable {
        var lastPublished: NowPlayingWidgetSnapshot?
        var highestAcceptedEpoch: UInt64 = 0
    }

    public let directoryURL: URL?
    private let epochTracker: SessionEpochTracker?
    private let onTimelineReloadNeeded: (@Sendable () -> Void)?
    private let state = OSAllocatedUnfairLock(initialState: State())

    public init(
        directoryURL: URL?,
        epochTracker: SessionEpochTracker? = nil,
        onTimelineReloadNeeded: (@Sendable () -> Void)? = nil
    ) {
        self.directoryURL = directoryURL
        self.epochTracker = epochTracker
        self.onTimelineReloadNeeded = onTimelineReloadNeeded
    }

    /// Creates a store backed by the App Group resolved from `Info.plist` key `ToccataAppGroupIdentifier`.
    public static func sharedFromBundle(
        bundle: Bundle = .main,
        epochTracker: SessionEpochTracker? = nil,
        onTimelineReloadNeeded: (@Sendable () -> Void)? = nil
    ) -> NowPlayingWidgetSnapshotStore {
        NowPlayingWidgetSnapshotStore(
            directoryURL: SystemMediaSharedContainer.sharedDirectoryURL(bundle: bundle),
            epochTracker: epochTracker,
            onTimelineReloadNeeded: onTimelineReloadNeeded
        )
    }

    public var snapshotFileURL: URL? {
        directoryURL?.appendingPathComponent(Self.snapshotFilename, isDirectory: false)
    }

    public var artworkDirectoryURL: URL? {
        directoryURL?.appendingPathComponent(Self.artworkDirectoryName, isDirectory: true)
    }

    /// Publishes a widget snapshot (and optional artwork bytes) only if `writeGuard` is still valid.
    ///
    /// - Parameters:
    ///   - snapshot: Snapshot to persist. Its `accountStorageKey` and `sessionEpoch` must match `writeGuard`.
    ///   - artworkData: Optional raw image bytes to validate, downscale, and persist alongside the snapshot.
    ///     When `nil` and `preserveExistingArtworkIfSameKey` is `true`, an already-persisted artwork file
    ///     for the same `(accountStorageKey, artworkKey)` is retained without rewriting disk.
    ///   - writeGuard: Session epoch guard preventing stale post-sign-out or cross-account writes.
    ///   - preserveExistingArtworkIfSameKey: Keeps existing artwork when only playback state/time changed.
    /// - Returns: `true` if persisted; `false` if rejected as stale or if storage is unavailable.
    @discardableResult
    public func publish(
        _ snapshot: NowPlayingWidgetSnapshot,
        artworkData: Data? = nil,
        writeGuard: SystemMediaWriteGuard,
        preserveExistingArtworkIfSameKey: Bool = true
    ) -> Bool {
        guard directoryURL != nil else { return false }
        let prepared = artworkData.flatMap { WidgetArtworkProcessor.prepareWidgetArtworkData(from: $0) }
        return commit(
            .playback(snapshot, preserveArtwork: artworkData == nil && preserveExistingArtworkIfSameKey),
            artwork: prepared,
            writeGuard: writeGuard
        )
    }

    /// Merge a completed cover into the latest playback state, never into a copy
    /// captured before image processing. Playback may have advanced in the meantime.
    @discardableResult
    public func attachArtwork(
        _ artworkData: Data,
        forArtworkKey artworkKey: String,
        palette: WidgetArtworkPalette? = nil,
        writeGuard: SystemMediaWriteGuard
    ) -> Bool {
        guard directoryURL != nil, let prepared = WidgetArtworkProcessor.prepareWidgetArtworkData(from: artworkData) else {
            return false
        }
        return commit(.artwork(key: artworkKey, palette: palette), artwork: prepared, writeGuard: writeGuard)
    }

    #if canImport(ImageIO)
    /// Call off the main actor. Prepare the original image exactly once before merging.
    @discardableResult
    public func attachArtwork(
        _ image: CGImage,
        forArtworkKey artworkKey: String,
        writeGuard: SystemMediaWriteGuard
    ) -> Bool {
        guard directoryURL != nil, !Task.isCancelled,
              let prepared = WidgetArtworkProcessor.prepareWidgetArtworkData(from: image),
              !Task.isCancelled else { return false }
        let palette = WidgetArtworkProcessor.extractPalette(from: image)
        guard !Task.isCancelled else { return false }
        return commit(.artwork(key: artworkKey, palette: palette), artwork: prepared, writeGuard: writeGuard)
    }
    #endif

    private enum Update: Sendable {
        case playback(NowPlayingWidgetSnapshot, preserveArtwork: Bool)
        case artwork(key: String, palette: WidgetArtworkPalette?)
    }

    private func commit(_ update: Update, artwork: Data?, writeGuard: SystemMediaWriteGuard) -> Bool {
        guard let directoryURL, let snapshotFileURL, let artworkDirectoryURL else { return false }

        // Serialize the read, merge and atomic replacement with sign-out and other
        // publishers. A nil result rejects the update. A Bool requests a timeline reload.
        let reload: Bool? = state.withLock { locked in
            let previous = locked.lastPublished
            let next: NowPlayingWidgetSnapshot
            var palette: WidgetArtworkPalette?
            var filename: String?
            switch update {
            case let .playback(snapshot, preserveArtwork):
                next = snapshot
                filename = snapshot.artworkFilename
                palette = snapshot.palette
                if preserveArtwork, let previous,
                   previous.accountStorageKey == snapshot.accountStorageKey,
                   previous.sessionEpoch == snapshot.sessionEpoch,
                   (previous.artworkKey ?? previous.trackID) == (snapshot.artworkKey ?? snapshot.trackID) {
                    filename = previous.artworkFilename ?? filename
                    palette = palette ?? previous.palette
                }
            case let .artwork(key, newPalette):
                guard let current = previous ?? loadSnapshot(), current.artworkKey == key else { return nil }
                next = current
                palette = newPalette ?? current.palette
            }
            guard isWriteAllowedLocked(locked, snapshot: next, writeGuard: writeGuard) else { return nil }
            if artwork != nil {
                filename = Self.makeArtworkFilename(
                    accountStorageKey: next.accountStorageKey, artworkKey: next.artworkKey ?? next.trackID
                )
            }
            let normalized = NowPlayingWidgetSnapshot(
                accountStorageKey: next.accountStorageKey, sessionEpoch: next.sessionEpoch,
                trackID: next.trackID, trackTitle: next.trackTitle,
                artistName: next.artistName, albumTitle: next.albumTitle,
                duration: next.duration, elapsed: next.elapsed, playbackState: next.playbackState,
                isBuffering: next.isBuffering, isFavorite: next.isFavorite, canFavorite: next.canFavorite,
                isAtQueueEnd: next.isAtQueueEnd, repeatMode: next.repeatMode,
                queueIndex: next.queueIndex, queueCount: next.queueCount,
                artworkFilename: filename, artworkKey: next.artworkKey, palette: palette,
                updatedAt: next.updatedAt, deepLinkURL: next.deepLinkURL
            )
            let needsReload = NowPlayingWidgetReloadPolicy.shouldReloadTimeline(previous: previous, next: normalized)
            // WidgetKit projects elapsed time from the persisted timestamp. Avoid a
            // filesystem write per audio tick, including while the lyrics view is open.
            if !needsReload, artwork == nil, let previous,
               abs(previous.projectedElapsed(at: next.updatedAt) - next.elapsed) < 0.5 {
                return false
            }
            do {
                let fm = FileManager.default
                try fm.createDirectory(at: directoryURL, withIntermediateDirectories: true)
                if let artwork, let filename {
                    try fm.createDirectory(at: artworkDirectoryURL, withIntermediateDirectories: true)
                    try artwork.write(to: artworkDirectoryURL.appendingPathComponent(filename), options: .atomic)
                }
                let encoder = JSONEncoder()
                encoder.dateEncodingStrategy = .secondsSince1970
                try encoder.encode(normalized).write(to: snapshotFileURL, options: .atomic)
                if previous == nil || filename != previous?.artworkFilename {
                    Self.pruneArtworkDirectory(at: artworkDirectoryURL, keeping: filename)
                }
                locked.highestAcceptedEpoch = max(locked.highestAcceptedEpoch, writeGuard.epoch)
                locked.lastPublished = normalized
                return needsReload
            } catch {
                return nil
            }
        }
        guard let reload else { return false }
        if reload { onTimelineReloadNeeded?() }
        return true
    }

    /// Loads the persisted snapshot from disk, verifying schema version and optional account/epoch expectations.
    ///
    /// Safe to call from both the host app and the separate `ToccataWidget` extension process.
    public func loadSnapshot(
        expectedAccountStorageKey: String? = nil,
        requireMatchingAccountKey: Bool = false
    ) -> NowPlayingWidgetSnapshot? {
        guard let snapshotFileURL,
              let data = try? Data(contentsOf: snapshotFileURL) else {
            return nil
        }

        let decoder = Self.snapshotDecoder()
        guard let decoded = try? decoder.decode(NowPlayingWidgetSnapshot.self, from: data),
              decoded.schemaVersion == NowPlayingWidgetSnapshot.currentSchemaVersion else {
            return nil
        }

        if let epochTracker {
            if let activeScope = epochTracker.activeScope {
                guard decoded.accountStorageKey == activeScope.storageKey,
                      decoded.sessionEpoch == epochTracker.currentEpoch else {
                    return nil
                }
            } else if decoded.accountStorageKey != nil {
                // Signed out in-process: never surface a previous signed-in account's snapshot.
                return nil
            }
        }

        if requireMatchingAccountKey {
            guard decoded.accountStorageKey == expectedAccountStorageKey else {
                return nil
            }
        }

        return decoded
    }

    /// Loads validated artwork bytes referenced by `snapshot` from the shared artwork directory.
    public func loadArtworkData(for snapshot: NowPlayingWidgetSnapshot) -> Data? {
        guard let artworkDirectoryURL,
              let filename = snapshot.artworkFilename.flatMap(NowPlayingWidgetSnapshot.validatedSafeFilename) else {
            return nil
        }
        let fileURL = artworkDirectoryURL.appendingPathComponent(filename, isDirectory: false)
        guard FileManager.default.fileExists(atPath: fileURL.path) else {
            return nil
        }
        return try? Data(contentsOf: fileURL)
    }

    /// Returns `true` if any snapshot or artwork file currently exists on disk (useful for sign-out tests).
    public func hasPersistedArtifacts() -> Bool {
        let fm = FileManager.default
        if let snapshotFileURL, fm.fileExists(atPath: snapshotFileURL.path) {
            return true
        }
        if let artworkDirectoryURL,
           let contents = try? fm.contentsOfDirectory(atPath: artworkDirectoryURL.path),
           !contents.isEmpty {
            return true
        }
        return false
    }

    /// Purges any on-disk snapshot/artwork belonging to a different account or stale epoch
    /// when a new account activates.
    public func purgeStaleArtifacts(forActiveAccountStorageKey activeKey: String?, epoch: UInt64) {
        if let existing = readRawSnapshotFromDisk() {
            if existing.accountStorageKey != activeKey || existing.sessionEpoch != epoch {
                clearAll(advanceEpochFloorTo: epoch)
            }
        } else if hasPersistedArtifacts() {
            clearAll(advanceEpochFloorTo: epoch)
        }
    }

    /// Removes the persisted snapshot and all shared artwork files, and requests a widget timeline reload.
    public func clearAll(
        advanceEpochFloorTo epochFloor: UInt64? = nil,
        forceTimelineReload: Bool = true
    ) {
        let hadState: Bool = state.withLock { locked in
            let existed = locked.lastPublished != nil || hasPersistedArtifacts()
            locked.lastPublished = nil
            if let epochFloor {
                locked.highestAcceptedEpoch = max(locked.highestAcceptedEpoch, epochFloor)
            } else if let trackerEpoch = epochTracker?.currentEpoch {
                locked.highestAcceptedEpoch = max(locked.highestAcceptedEpoch, trackerEpoch)
            }
            let fm = FileManager.default
            if let snapshotFileURL, fm.fileExists(atPath: snapshotFileURL.path) {
                try? fm.removeItem(at: snapshotFileURL)
            }
            if let artworkDirectoryURL, fm.fileExists(atPath: artworkDirectoryURL.path) {
                try? fm.removeItem(at: artworkDirectoryURL)
            }
            return existed
        }

        if forceTimelineReload || hadState {
            onTimelineReloadNeeded?()
        }
    }

    // MARK: - Private Helpers

    private func isWriteAllowedLocked(
        _ locked: State,
        snapshot: NowPlayingWidgetSnapshot,
        writeGuard: SystemMediaWriteGuard
    ) -> Bool {
        guard snapshot.accountStorageKey == writeGuard.accountStorageKey,
              snapshot.sessionEpoch == writeGuard.epoch else {
            return false
        }
        if let epochTracker {
            guard writeGuard.isValid(in: epochTracker) else {
                return false
            }
        }
        guard writeGuard.epoch >= locked.highestAcceptedEpoch else {
            return false
        }
        return true
    }

    private static func snapshotDecoder() -> JSONDecoder {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .custom { decoder in
            let value = try decoder.singleValueContainer()
            if let seconds = try? value.decode(Double.self) {
                return Date(timeIntervalSince1970: seconds)
            }
            // Existing schema 1 snapshots used whole-second ISO 8601 strings.
            return try Date(try value.decode(String.self), strategy: .iso8601)
        }
        return decoder
    }

    private func readRawSnapshotFromDisk() -> NowPlayingWidgetSnapshot? {
        guard let snapshotFileURL,
              let data = try? Data(contentsOf: snapshotFileURL) else {
            return nil
        }
        let decoder = Self.snapshotDecoder()
        return try? decoder.decode(NowPlayingWidgetSnapshot.self, from: data)
    }

    private static func makeArtworkFilename(accountStorageKey: String?, artworkKey: String) -> String {
        let material = "\(accountStorageKey ?? "local")\u{0000}\(artworkKey)"
        let digest = SHA256.hash(data: Data(material.utf8))
        let hex = digest.prefix(16).map { String(format: "%02x", $0) }.joined()
        return "cover-\(hex).jpg"
    }

    private static func pruneArtworkDirectory(at directoryURL: URL, keeping keptFilename: String?) {
        let fm = FileManager.default
        guard let entries = try? fm.contentsOfDirectory(atPath: directoryURL.path) else { return }
        for entry in entries where entry != keptFilename {
            try? fm.removeItem(at: directoryURL.appendingPathComponent(entry, isDirectory: false))
        }
    }
}
