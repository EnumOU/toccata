import Foundation
import SwiftUI
import ToccataCore

// MARK: - Playback Time Formatting

enum PlaybackTimeFormatter {
    static func format(_ seconds: Double) -> String {
        guard seconds.isFinite else { return "0:00" }
        let total = max(0, Int(seconds.rounded(.down)))
        let hours = total / 3600
        let minutes = (total % 3600) / 60
        let secs = total % 60
        if hours > 0 {
            return String(format: "%d:%02d:%02d", hours, minutes, secs)
        }
        return String(format: "%d:%02d", minutes, secs)
    }

    static func formatRemaining(elapsed: Double, duration: Double) -> String {
        let safeDuration = duration.isFinite ? max(0, duration) : 0
        let safeElapsed = elapsed.isFinite ? max(0, elapsed) : 0
        let remaining = max(0, safeDuration - safeElapsed)
        return "−" + format(remaining)
    }

    static func spoken(_ seconds: Double) -> String {
        let wholeSeconds = seconds.isFinite ? max(0, seconds.rounded(.down)) : 0
        return Duration.seconds(wholeSeconds).formatted(
            .units(allowed: [.hours, .minutes, .seconds], width: .wide)
        )
    }
}

// MARK: - Scrolling Title (Marquee) Metrics & View

/// Pure, unit-testable marquee scroll geometry and timing calculation.
struct MarqueeScrollMetrics: Equatable, Sendable {
    let isOverflowing: Bool
    let shouldScroll: Bool
    let travelDistance: CGFloat
    let scrollDuration: Double

    init(
        textWidth: CGFloat,
        containerWidth: CGFloat,
        spacing: CGFloat = 36,
        pointsPerSecond: Double = 32,
        reduceMotion: Bool = false
    ) {
        let overflowing = containerWidth > 0 && textWidth > containerWidth + 1.5
        self.isOverflowing = overflowing
        self.shouldScroll = overflowing && !reduceMotion
        if overflowing {
            let distance = textWidth + max(16, spacing)
            self.travelDistance = distance
            self.scrollDuration = max(1.0, Double(distance) / max(8, pointsPerSecond))
        } else {
            self.travelDistance = 0
            self.scrollDuration = 0
        }
    }
}

/// Platform-adaptive scrolling title view for compact and full player surfaces.
///
/// - Renders as plain static text when the title fits within the available width.
/// - Smoothly scrolls long titles with leading/trailing soft fades when Reduce Motion is off.
/// - Measures natural single-line width in `.background` and draws the scrolling pair in `.overlay`
///   so sibling controls in compact bars are never pushed off-screen.
/// - Disables continuous scrolling when Reduce Motion is enabled and exposes only a single
///   accessibility label so VoiceOver never reads duplicate marquee text.
struct MarqueeText: View {
    let text: String
    let font: Font
    var alignment: HorizontalAlignment = .leading
    var reducedMotionLineLimit: Int = 1
    var spacing: CGFloat = 36
    var initialPause: Double = 1.8
    var pointsPerSecond: Double = 32

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.layoutDirection) private var layoutDirection
    @State private var containerWidth: CGFloat = 0
    @State private var textWidth: CGFloat = 0
    @State private var offset: CGFloat = 0
    @State private var isAnimatingScroll = false

    private var metrics: MarqueeScrollMetrics {
        MarqueeScrollMetrics(
            textWidth: textWidth,
            containerWidth: containerWidth,
            spacing: spacing,
            pointsPerSecond: pointsPerSecond,
            reduceMotion: reduceMotion
        )
    }

    private var frameAlignment: Alignment {
        switch alignment {
        case .center: .center
        case .trailing: .trailing
        default: .leading
        }
    }

    private var scrollTaskID: String {
        "\(text)|\(Int(containerWidth.rounded()))|\(Int(textWidth.rounded()))|\(reduceMotion)|\(scenePhase == .active)|\(layoutDirection)"
    }

    var body: some View {
        // Base Text establishes layout height and shrinks cleanly to available width.
        Text(text)
            .font(font)
            .lineLimit(reduceMotion ? reducedMotionLineLimit : 1)
            .truncationMode(.tail)
            .multilineTextAlignment(alignment == .center ? .center : .leading)
            .opacity(metrics.shouldScroll ? 0 : 1)
            .frame(maxWidth: .infinity, alignment: frameAlignment)
            .overlay {
                if metrics.shouldScroll {
                    Color.clear
                        .overlay(alignment: .leading) {
                            HStack(spacing: max(16, spacing)) {
                                Text(text)
                                    .font(font)
                                    .lineLimit(1)
                                    .fixedSize(horizontal: true, vertical: false)
                                Text(text)
                                    .font(font)
                                    .lineLimit(1)
                                    .fixedSize(horizontal: true, vertical: false)
                                    .accessibilityHidden(true)
                            }
                            .offset(x: offset)
                            .fixedSize(horizontal: true, vertical: false)
                        }
                        .clipped()
                        .mask(edgeFadeMask)
                }
            }
            .background {
                // Hidden single-line probe for exact natural width across Dynamic Type changes
                // without influencing the layout width of the container.
                Text(text)
                    .font(font)
                    .lineLimit(1)
                    .fixedSize(horizontal: true, vertical: false)
                    .hidden()
                    .accessibilityHidden(true)
                    .onGeometryChange(for: CGFloat.self) { proxy in
                        proxy.size.width
                    } action: { newWidth in
                        if abs(newWidth - textWidth) > 0.5 {
                            textWidth = newWidth
                        }
                    }
            }
            .onGeometryChange(for: CGFloat.self) { proxy in
                proxy.size.width
            } action: { newWidth in
                if abs(newWidth - containerWidth) > 0.5 {
                    containerWidth = newWidth
                }
            }
            .task(id: scrollTaskID) {
                resetScroll()
                guard metrics.shouldScroll, scenePhase == .active else { return }

                let travel = metrics.travelDistance
                let duration = metrics.scrollDuration

                while !Task.isCancelled {
                    do {
                        try await Task.sleep(for: .seconds(initialPause))
                    } catch {
                        break
                    }
                    guard !Task.isCancelled else { break }

                    isAnimatingScroll = true
                    withAnimation(.linear(duration: duration)) {
                        offset = layoutDirection == .rightToLeft ? travel : -travel
                    }

                    do {
                        try await Task.sleep(for: .seconds(duration))
                    } catch {
                        break
                    }
                    guard !Task.isCancelled else { break }

                    resetScroll()
                }
            }
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(text)
            .help(metrics.isOverflowing ? text : "")
    }

    private func resetScroll() {
        var transaction = Transaction(animation: nil)
        transaction.disablesAnimations = true
        withTransaction(transaction) {
            offset = 0
            isAnimatingScroll = false
        }
    }

    private var edgeFadeMask: some View {
        let fadeFraction = containerWidth > 0 ? min(0.12, 16 / containerWidth) : 0.08
        return LinearGradient(
            stops: [
                .init(color: isAnimatingScroll ? .clear : .black, location: 0),
                .init(color: .black, location: fadeFraction),
                .init(color: .black, location: max(fadeFraction, 1 - fadeFraction)),
                .init(color: .clear, location: 1)
            ],
            startPoint: .leading,
            endPoint: .trailing
        )
    }
}

// MARK: - Current-Track / Album / Artist Highlight Matching

enum NowPlayingMatcher {
    static func isCurrentSong(_ song: Song, queueCurrent: Song?) -> Bool {
        song.id == queueCurrent?.id
    }

    static func isCurrentAlbum(_ album: Album, queueCurrent: Song?) -> Bool {
        album.id == queueCurrent?.album.id
    }

    static func isCurrentArtist(_ artist: String, queueCurrent: Song?) -> Bool {
        let target = artist.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let queueCurrent, !target.isEmpty else { return false }
        let trackArtist = queueCurrent.artist.trimmingCharacters(in: .whitespacesAndNewlines)
        let albumArtist = queueCurrent.album.artist.trimmingCharacters(in: .whitespacesAndNewlines)
        return target.localizedCaseInsensitiveCompare(trackArtist) == .orderedSame
            || target.localizedCaseInsensitiveCompare(albumArtist) == .orderedSame
    }
}

/// Animated waveform badge shown on currently playing songs, albums, and artists.
struct PlayingIndicator: View {
    let isPlaying: Bool
    var size: CGFloat = 14
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        Image(systemName: "waveform")
            .font(.system(size: size, weight: .semibold))
            .symbolEffect(.variableColor.iterative, options: .repeating, isActive: isPlaying && !reduceMotion)
            .accessibilityHidden(true)
    }
}

// MARK: - Lightweight UI Lookup Helpers on MusicModel

extension MusicModel {
    func resolveAlbum(for song: Song) -> Album {
        albumsByID[song.album.id] ?? song.album
    }

    func topSongs(forArtist artist: String, limit: Int = 10) -> [Song] {
        BrowseEngine.topTracks(forArtist: artist, in: library.songs, metadata: browseMetadata, limit: limit)
    }

    func primaryImageTag(for albumID: String) -> String? {
        guard let itemID = AlbumArtworkRequestBuilder.jellyfinItemID(from: albumID) else {
            return nil
        }
        return browseMetadata.syncedAlbumsByID[itemID]?.primaryImageTag
            ?? catalog?.browseMetadata.syncedAlbumsByID[itemID]?.primaryImageTag
    }

    func retryCurrentPlayback() {
        if queue.isPlaying, let entry = queue.currentEntry {
            queue.jump(to: entry.id)
        } else {
            queue.resume()
        }
    }
}

extension PlaybackQueue.RepeatMode {
    var galleryLabel: String {
        switch self {
        case .off: String(localized: "Off")
        case .all: String(localized: "All")
        case .one: String(localized: "One")
        }
    }

    var galleryNextLabel: String {
        switch self {
        case .off: Self.all.galleryLabel
        case .all: Self.one.galleryLabel
        case .one: Self.off.galleryLabel
        }
    }
}
