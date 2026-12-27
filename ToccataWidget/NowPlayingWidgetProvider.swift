import Foundation
import ToccataCore
import WidgetKit

struct NowPlayingWidgetEntry: TimelineEntry, Sendable {
    let date: Date
    let snapshot: NowPlayingWidgetSnapshot?
    let artworkData: Data?
    let isPlaceholder: Bool

    var deepLinkURL: URL {
        snapshot?.deepLinkURL ?? SystemMediaDeepLink.nowPlayingURL
    }

    static var galleryPlaceholder: NowPlayingWidgetEntry {
        let now = Date()
        return NowPlayingWidgetEntry(
            date: now,
            snapshot: NowPlayingWidgetSnapshot(
                accountStorageKey: nil,
                sessionEpoch: 0,
                trackID: "placeholder",
                trackTitle: "Midnight Prelude",
                artistName: "Toccata Ensemble",
                albumTitle: "Gallery Sessions",
                duration: 245,
                elapsed: 92,
                playbackState: .paused,
                isFavorite: true,
                canFavorite: true,
                isAtQueueEnd: false,
                queueIndex: 1,
                queueCount: 8,
                palette: WidgetArtworkPalette(
                    primary: .init(red: 0.34, green: 0.16, blue: 0.15),
                    secondary: .init(red: 0.14, green: 0.11, blue: 0.14)
                ),
                updatedAt: now
            ),
            artworkData: nil,
            isPlaceholder: true
        )
    }

    static var galleryPreview: NowPlayingWidgetEntry {
        let now = Date()
        return NowPlayingWidgetEntry(
            date: now,
            snapshot: NowPlayingWidgetSnapshot(
                accountStorageKey: nil,
                sessionEpoch: 0,
                trackID: "preview",
                trackTitle: "Midnight Prelude",
                artistName: "Toccata Ensemble",
                albumTitle: "Gallery Sessions",
                duration: 245,
                elapsed: 92,
                playbackState: .playing,
                isFavorite: true,
                canFavorite: true,
                isAtQueueEnd: false,
                queueIndex: 1,
                queueCount: 8,
                palette: WidgetArtworkPalette(
                    primary: .init(red: 0.34, green: 0.16, blue: 0.15),
                    secondary: .init(red: 0.14, green: 0.11, blue: 0.14)
                ),
                updatedAt: now
            ),
            artworkData: nil,
            isPlaceholder: false
        )
    }
}

struct NowPlayingWidgetProvider: TimelineProvider {
    private let bundle: Bundle

    init(bundle: Bundle = .main) {
        self.bundle = bundle
    }

    func placeholder(in context: Context) -> NowPlayingWidgetEntry {
        .galleryPlaceholder
    }

    func getSnapshot(in context: Context, completion: @escaping (NowPlayingWidgetEntry) -> Void) {
        let store = NowPlayingWidgetSnapshotStore.sharedFromBundle(bundle: bundle)
        if let snapshot = store.loadSnapshot() {
            let artworkData = store.loadArtworkData(for: snapshot)
            let plan = NowPlayingWidgetTimelinePlanner.makePlan(snapshot: snapshot, now: Date())
            let first = plan.entries.first
            completion(
                NowPlayingWidgetEntry(
                    date: first?.date ?? Date(),
                    snapshot: first?.snapshot,
                    artworkData: artworkData,
                    isPlaceholder: false
                )
            )
            return
        }

        if context.isPreview {
            completion(.galleryPreview)
        } else {
            completion(NowPlayingWidgetEntry(date: Date(), snapshot: nil, artworkData: nil, isPlaceholder: false))
        }
    }

    func getTimeline(in context: Context, completion: @escaping (Timeline<NowPlayingWidgetEntry>) -> Void) {
        let now = Date()
        let store = NowPlayingWidgetSnapshotStore.sharedFromBundle(bundle: bundle)
        let snapshot = store.loadSnapshot()
        let artworkData = snapshot.flatMap { store.loadArtworkData(for: $0) }

        let plan = NowPlayingWidgetTimelinePlanner.makePlan(snapshot: snapshot, now: now)
        let entries = plan.entries.map { planned in
            NowPlayingWidgetEntry(
                date: planned.date,
                snapshot: planned.snapshot,
                artworkData: planned.snapshot != nil ? artworkData : nil,
                isPlaceholder: false
            )
        }

        let policy: TimelineReloadPolicy = switch plan.refreshPolicy {
        case .never: .never
        case .atEnd: .atEnd
        }

        completion(Timeline(entries: entries, policy: policy))
    }
}
