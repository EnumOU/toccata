import SwiftUI
import ToccataCore
import WidgetKit

struct NowPlayingWidget: Widget {
    let kind: String = NowPlayingWidgetKind.nowPlaying

    var body: some WidgetConfiguration {
        StaticConfiguration(kind: kind, provider: NowPlayingWidgetProvider()) { entry in
            NowPlayingWidgetEntryView(entry: entry)
        }
        .configurationDisplayName("Now Playing")
        .description("See what is playing in Toccata and open the player.")
        .contentMarginsDisabled()
        .supportedFamilies(Self.supportedFamilies)
    }

    private static var supportedFamilies: [WidgetFamily] {
        #if os(iOS)
        [
            .systemSmall,
            .systemMedium,
            .systemLarge,
            .accessoryRectangular,
            .accessoryCircular,
            .accessoryInline
        ]
        #elseif os(macOS)
        [
            .systemSmall,
            .systemMedium,
            .systemLarge
        ]
        #else
        [
            .systemSmall,
            .systemMedium,
            .systemLarge
        ]
        #endif
    }
}
