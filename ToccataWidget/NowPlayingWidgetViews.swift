import CoreGraphics
import ImageIO
import SwiftUI
import ToccataCore
import WidgetKit

// MARK: - Gallery Theme Constants

private enum WidgetGalleryTheme {
    static let coralDark = Color(red: 1.0, green: 0.4588, blue: 0.3490)
    static let coralLight = Color(red: 0.9294, green: 0.3137, blue: 0.2000)
    static let fallbackTop = Color(red: 0.16, green: 0.13, blue: 0.15)
    static let fallbackBottom = Color(red: 0.08, green: 0.07, blue: 0.09)

    static func atmosphereColors(for palette: WidgetArtworkPalette?) -> [Color] {
        guard let palette else {
            return [fallbackTop, fallbackBottom]
        }
        return [background(palette.primary), background(palette.secondary), fallbackBottom]
    }

    /// Keep even a white cover dark enough for the artist and coral progress bar.
    private static func background(_ rgb: WidgetArtworkPalette.RGB) -> Color {
        let brightest = max(rgb.red, rgb.green, rgb.blue)
        let scale = 0.30 / max(0.44, brightest)
        return Color(red: rgb.red * scale, green: rgb.green * scale, blue: rgb.blue * scale)
    }
}

private extension WidgetRenderingMode {
    var statusColor: Color { self == .fullColor ? .white : .accentColor }
    var primaryTextColor: Color { self == .fullColor ? .white : .primary }
    var secondaryTextColor: Color { self == .fullColor ? .white.opacity(0.86) : .secondary }
}

// MARK: - Root Entry View

struct NowPlayingWidgetEntryView: View {
    let entry: NowPlayingWidgetEntry

    @Environment(\.widgetFamily) private var family
    @Environment(\.widgetRenderingMode) private var renderingMode

    var body: some View {
        content
            .widgetURL(entry.deepLinkURL)
            .containerBackground(for: .widget) {
                backgroundView
            }
            .accessibilityElement(children: .combine)
            .accessibilityLabel(accessibilitySummary)
    }

    @ViewBuilder
    private var content: some View {
        switch family {
        case .systemSmall:
            SmallNowPlayingWidgetView(entry: entry)
        case .systemMedium:
            MediumNowPlayingWidgetView(entry: entry)
        case .systemLarge:
            LargeNowPlayingWidgetView(entry: entry)
        #if os(iOS)
        case .accessoryRectangular:
            AccessoryRectangularNowPlayingView(entry: entry)
        case .accessoryCircular:
            AccessoryCircularNowPlayingView(entry: entry)
        case .accessoryInline:
            AccessoryInlineNowPlayingView(entry: entry)
        #endif
        default:
            MediumNowPlayingWidgetView(entry: entry)
        }
    }

    @ViewBuilder
    private var backgroundView: some View {
        #if os(iOS)
        let isAccessory = family == .accessoryRectangular
            || family == .accessoryCircular
            || family == .accessoryInline
        #else
        let isAccessory = false
        #endif

        if isAccessory || renderingMode != .fullColor {
            Color.clear
        } else {
            LinearGradient(
                colors: WidgetGalleryTheme.atmosphereColors(for: entry.snapshot?.palette),
                startPoint: .topLeading,
                endPoint: .bottomTrailing
            )
        }
    }

    private var accessibilitySummary: String {
        guard let snapshot = entry.snapshot else {
            return String(localized: "Toccata, nothing playing. Activate to open Now Playing.")
        }
        let status = WidgetStatusDescriptor.label(for: snapshot)
        if snapshot.isFavorite {
            return String(localized: "\(snapshot.trackTitle) by \(snapshot.artistName), \(status), favorited. Activate to open Toccata.")
        }
        return String(localized: "\(snapshot.trackTitle) by \(snapshot.artistName), \(status). Activate to open Toccata.")
    }
}

// MARK: - System Small

private struct SmallNowPlayingWidgetView: View {
    let entry: NowPlayingWidgetEntry
    @Environment(\.widgetRenderingMode) private var renderingMode

    var body: some View {
        if let snapshot = entry.snapshot {
            VStack(alignment: .leading, spacing: 5) {
                HStack(alignment: .top) {
                    WidgetArtworkView(artworkData: entry.artworkData, cornerRadius: 10)
                        .aspectRatio(1, contentMode: .fit)
                        .frame(maxWidth: 60, maxHeight: 60)
                    Spacer(minLength: 6)
                    VStack(alignment: .trailing, spacing: 6) {
                        Image(systemName: WidgetStatusDescriptor.symbol(for: snapshot))
                            .font(.system(size: 13, weight: .semibold))
                            .foregroundStyle(renderingMode.statusColor)
                            .widgetAccentable()
                        if snapshot.isFavorite {
                            Image(systemName: "heart.fill")
                                .font(.system(size: 11, weight: .semibold))
                                .foregroundStyle(renderingMode.statusColor)
                                .widgetAccentable()
                        }
                    }
                }

                Spacer(minLength: 0)

                VStack(alignment: .leading, spacing: 2) {
                    Text(snapshot.trackTitle)
                        .font(.system(.subheadline, design: .default, weight: .semibold))
                        .foregroundStyle(renderingMode.primaryTextColor)
                        .lineLimit(2)
                    Text(snapshot.artistName)
                        .font(.caption)
                        .foregroundStyle(renderingMode.secondaryTextColor)
                        .lineLimit(1)
                }

                WidgetProgressBar(snapshot: snapshot, entryDate: entry.date)
            }
            .padding(14)
        } else {
            IdleNowPlayingWidgetView(compact: true)
                .padding(14)
        }
    }
}

// MARK: - System Medium

private struct MediumNowPlayingWidgetView: View {
    let entry: NowPlayingWidgetEntry
    @Environment(\.widgetRenderingMode) private var renderingMode

    var body: some View {
        if let snapshot = entry.snapshot {
            HStack(spacing: 14) {
                WidgetArtworkView(artworkData: entry.artworkData, cornerRadius: 14)
                    .aspectRatio(1, contentMode: .fit)
                    .frame(maxHeight: .infinity)

                VStack(alignment: .leading, spacing: 6) {
                    HStack(spacing: 6) {
                        Label(
                            WidgetStatusDescriptor.label(for: snapshot),
                            systemImage: WidgetStatusDescriptor.symbol(for: snapshot)
                        )
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(renderingMode.statusColor)
                        .widgetAccentable()

                        Spacer(minLength: 4)

                        if snapshot.isFavorite {
                            Image(systemName: "heart.fill")
                                .font(.caption)
                                .foregroundStyle(renderingMode.statusColor)
                                .widgetAccentable()
                        }
                    }

                    Spacer(minLength: 0)

                    VStack(alignment: .leading, spacing: 2) {
                        Text(snapshot.trackTitle)
                            .font(.headline)
                            .foregroundStyle(renderingMode.primaryTextColor)
                            .lineLimit(2)
                        Text(snapshot.artistName)
                            .font(.subheadline)
                            .foregroundStyle(renderingMode.secondaryTextColor)
                            .lineLimit(1)
                    }

                    Spacer(minLength: 0)

                    WidgetProgressBar(snapshot: snapshot, entryDate: entry.date)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            .padding(14)
        } else {
            IdleNowPlayingWidgetView(compact: false)
                .padding(16)
        }
    }
}

// MARK: - System Large

private struct LargeNowPlayingWidgetView: View {
    let entry: NowPlayingWidgetEntry
    @Environment(\.widgetRenderingMode) private var renderingMode

    var body: some View {
        if let snapshot = entry.snapshot {
            VStack(alignment: .leading, spacing: 10) {
                HStack {
                    Label(
                        WidgetStatusDescriptor.label(for: snapshot),
                        systemImage: WidgetStatusDescriptor.symbol(for: snapshot)
                    )
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(renderingMode.statusColor)
                    .widgetAccentable()

                    Spacer()

                    if snapshot.queueCount > 1 {
                        Text("\(snapshot.queueIndex + 1) of \(snapshot.queueCount)")
                            .font(.caption2.monospacedDigit())
                            .foregroundStyle(renderingMode.secondaryTextColor)
                    }

                    if snapshot.isFavorite {
                        Image(systemName: "heart.fill")
                            .font(.caption)
                            .foregroundStyle(renderingMode.statusColor)
                            .widgetAccentable()
                    }
                }

                HStack {
                    Spacer(minLength: 0)
                    WidgetArtworkView(artworkData: entry.artworkData, cornerRadius: 16)
                        .aspectRatio(1, contentMode: .fit)
                        .frame(maxWidth: 184, maxHeight: 184)
                    Spacer(minLength: 0)
                }

                VStack(alignment: .leading, spacing: 3) {
                    Text(snapshot.trackTitle)
                        .font(.title3.weight(.semibold))
                        .foregroundStyle(renderingMode.primaryTextColor)
                        .lineLimit(2)
                    Text(snapshot.artistName)
                        .font(.subheadline)
                        .foregroundStyle(renderingMode.secondaryTextColor)
                        .lineLimit(1)
                }

                WidgetProgressBar(snapshot: snapshot, entryDate: entry.date)
            }
            .padding(16)
        } else {
            IdleNowPlayingWidgetView(compact: false)
                .padding(20)
        }
    }
}

// MARK: - iOS Lock Screen / StandBy Accessory Surfaces

#if os(iOS)
private struct AccessoryRectangularNowPlayingView: View {
    let entry: NowPlayingWidgetEntry

    var body: some View {
        if let snapshot = entry.snapshot {
            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 4) {
                    Image(systemName: WidgetStatusDescriptor.symbol(for: snapshot))
                        .font(.caption2.weight(.semibold))
                        .widgetAccentable()
                    Text(snapshot.trackTitle)
                        .font(.headline)
                        .lineLimit(1)
                    Spacer(minLength: 2)
                    if snapshot.isFavorite {
                        Image(systemName: "heart.fill")
                            .font(.caption2)
                            .widgetAccentable()
                    }
                }
                Text(snapshot.artistName)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                WidgetProgressBar(snapshot: snapshot, entryDate: entry.date, isAccessory: true)
            }
        } else {
            VStack(alignment: .leading, spacing: 2) {
                Label("Toccata", systemImage: "music.note")
                    .font(.headline)
                    .widgetAccentable()
                Text("Nothing Playing")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
    }
}

private struct AccessoryCircularNowPlayingView: View {
    let entry: NowPlayingWidgetEntry

    var body: some View {
        if let snapshot = entry.snapshot {
            let progress = snapshot.duration > 0
                ? min(1, max(0, snapshot.projectedElapsed(at: entry.date) / snapshot.duration))
                : 0
            let symbol = Image(systemName: WidgetStatusDescriptor.symbol(for: snapshot))
                .font(.body.weight(.semibold))
                .widgetAccentable()
            if snapshot.isActivelyProgressing,
               let start = snapshot.estimatedStartDate, let end = snapshot.estimatedEndDate,
               start < end, entry.date < end {
                ProgressView(timerInterval: start...end, countsDown: false) {
                    EmptyView()
                } currentValueLabel: {
                    symbol
                }
                .progressViewStyle(.circular)
            } else {
                Gauge(value: progress) { symbol }
                    .gaugeStyle(.accessoryCircularCapacity)
            }
        } else {
            ZStack {
                AccessoryWidgetBackground()
                Image(systemName: "music.note")
                    .font(.title3.weight(.semibold))
                    .widgetAccentable()
            }
        }
    }
}

private struct AccessoryInlineNowPlayingView: View {
    let entry: NowPlayingWidgetEntry

    var body: some View {
        if let snapshot = entry.snapshot {
            Label("\(snapshot.trackTitle) — \(snapshot.artistName)", systemImage: WidgetStatusDescriptor.symbol(for: snapshot))
        } else {
            Label("Toccata — Nothing Playing", systemImage: "music.note")
        }
    }
}
#endif

// MARK: - Idle / Signed-Out View

private struct IdleNowPlayingWidgetView: View {
    let compact: Bool
    @Environment(\.widgetRenderingMode) private var renderingMode

    var body: some View {
        VStack(alignment: .leading, spacing: compact ? 8 : 10) {
            Image(systemName: "music.note.list")
                .font(.system(size: compact ? 22 : 28, weight: .semibold))
                .foregroundStyle(renderingMode == .fullColor ? WidgetGalleryTheme.coralDark : .accentColor)
                .widgetAccentable()

            Spacer(minLength: 0)

            VStack(alignment: .leading, spacing: 3) {
                Text("Toccata")
                    .font(compact ? .subheadline.weight(.semibold) : .headline)
                    .foregroundStyle(renderingMode == .fullColor ? .white : .primary)
                Text(compact ? LocalizedStringKey("Nothing Playing") : LocalizedStringKey("Open Toccata to start listening."))
                    .font(.caption)
                    .foregroundStyle(renderingMode == .fullColor ? .white.opacity(0.7) : .secondary)
                    .lineLimit(2)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .leading)
    }
}

// MARK: - Shared Widget Components

private struct WidgetArtworkView: View {
    let artworkData: Data?
    let cornerRadius: CGFloat
    @Environment(\.widgetRenderingMode) private var renderingMode

    var body: some View {
        Group {
            if let cgImage = decodeCGImage(from: artworkData) {
                Image(decorative: cgImage, scale: 1.0)
                    .resizable()
                    .scaledToFill()
            } else {
                ZStack {
                    LinearGradient(
                        colors: renderingMode == .fullColor
                            ? [WidgetGalleryTheme.coralLight.opacity(0.75), Color(red: 0.20, green: 0.12, blue: 0.15)]
                            : [Color.primary.opacity(0.18), Color.primary.opacity(0.08)],
                        startPoint: .topLeading,
                        endPoint: .bottomTrailing
                    )
                    Image(systemName: "music.note")
                        .font(.title2.weight(.semibold))
                        .foregroundStyle(renderingMode == .fullColor ? .white.opacity(0.9) : .primary)
                }
            }
        }
        .clipShape(RoundedRectangle(cornerRadius: cornerRadius, style: .continuous))
        .overlay {
            RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
                .strokeBorder(.white.opacity(renderingMode == .fullColor ? 0.14 : 0.08), lineWidth: 0.5)
        }
    }

    private func decodeCGImage(from data: Data?) -> CGImage? {
        guard let data, !data.isEmpty,
              let source = CGImageSourceCreateWithData(data as CFData, nil),
              CGImageSourceGetCount(source) > 0 else {
            return nil
        }
        return CGImageSourceCreateImageAtIndex(source, 0, nil)
    }
}

private struct WidgetProgressBar: View {
    let snapshot: NowPlayingWidgetSnapshot
    let entryDate: Date
    var isAccessory = false
    @Environment(\.widgetRenderingMode) private var renderingMode

    var body: some View {
        if !isAccessory && renderingMode == .fullColor {
            // A native timer keeps advancing between timeline entries. Using
            // it as the mask also preserves the coral fill on inactive Macs.
            Capsule()
                .fill(.black.opacity(0.28))
                .overlay {
                    Capsule()
                        .fill(WidgetGalleryTheme.coralDark)
                        .mask { progress.tint(.white) }
                }
                .frame(height: 4)
        } else {
            progress.tint(isAccessory ? .primary : .accentColor)
        }
    }

    @ViewBuilder private var progress: some View {
        if snapshot.isActivelyProgressing,
           let start = snapshot.estimatedStartDate,
           let end = snapshot.estimatedEndDate,
           end > start,
           entryDate < end {
            ProgressView(timerInterval: start...end, countsDown: false) {
                EmptyView()
            } currentValueLabel: {
                EmptyView()
            }
            .progressViewStyle(.linear)
        } else {
            let fraction = snapshot.duration > 0
                ? min(1, max(0, snapshot.projectedElapsed(at: entryDate) / snapshot.duration))
                : 0
            ProgressView(value: fraction, total: 1.0)
                .progressViewStyle(.linear)
        }
    }
}

private enum WidgetStatusDescriptor {
    static func symbol(for snapshot: NowPlayingWidgetSnapshot) -> String {
        if snapshot.isAtQueueEnd || snapshot.playbackState == .ended {
            return "arrow.counterclockwise"
        }
        if snapshot.isBuffering {
            return "ellipsis.circle"
        }
        switch snapshot.playbackState {
        case .playing: return "waveform"
        case .paused: return "pause.fill"
        case .ended: return "arrow.counterclockwise"
        case .stopped: return "music.note"
        }
    }

    static func label(for snapshot: NowPlayingWidgetSnapshot) -> String {
        if snapshot.isAtQueueEnd || snapshot.playbackState == .ended {
            return String(localized: "Queue Ended")
        }
        if snapshot.isBuffering {
            return String(localized: "Buffering")
        }
        switch snapshot.playbackState {
        case .playing: return String(localized: "Now Playing")
        case .paused: return String(localized: "Paused")
        case .ended: return String(localized: "Queue Ended")
        case .stopped: return String(localized: "Toccata")
        }
    }
}
