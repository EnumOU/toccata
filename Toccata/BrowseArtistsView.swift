import SwiftUI
import ToccataCore

/// Sortable, letter-indexed artists browser that navigates to `ArtistView`
/// and exposes Play / Shuffle / Top Tracks actions per artist.
struct BrowseArtistsView: View {
    @Environment(MusicModel.self) private var music

    let title: String
    var compactFilter: Binding<Bool>?
    var artistsOverride: [BrowseArtistItem]? = nil
    var emptyTitle: String = String(localized: "No artists")
    var emptySymbol: String = "music.mic"
    var emptyDescription: String = String(localized: "Sync your Jellyfin library to browse artists.")

    @State private var sort: BrowseArtistSort = .name
    @State private var direction: BrowseSortDirection = BrowseArtistSort.name.defaultDirection
    @State private var completedKey: ComputeKey?
    @State private var computed = BrowseIndexedList<BrowseArtistItem>(items: [])

    private struct ComputeKey: Equatable, Sendable {
        let account: UUID
        let libraryRevision: UUID
        let overrideItems: [BrowseArtistItem]?
        let sort: BrowseArtistSort
        let direction: BrowseSortDirection
    }

    private var computeKey: ComputeKey {
        ComputeKey(
            account: music.accountGeneration,
            libraryRevision: music.libraryRevision,
            overrideItems: artistsOverride,
            sort: sort,
            direction: direction
        )
    }

    @concurrent private static func results(
        for key: ComputeKey, library: Library, aggregated: [BrowseArtistItem]?, metadata: BrowseMetadataSnapshot
    ) async -> BrowseIndexedList<BrowseArtistItem> {
        if let artists = key.overrideItems ?? aggregated {
            let sorted = BrowseEngine.sortArtists(artists, by: key.sort, direction: key.direction)
            return BrowseIndexedList(
                items: sorted, direction: key.direction, indexedBy: key.sort.supportsLetterIndex ? \.sortName : nil
            )
        }
        return BrowseEngine.indexedArtists(in: library, metadata: metadata, sort: key.sort, direction: key.direction)
    }

    var body: some View {
        let key = computeKey
        let indexed = completedKey?.account == key.account
            ? computed : BrowseIndexedList(items: [])
        let items = indexed.items

        BrowseList(indexed: indexed, header: {}) { artist in
            BrowseArtistRow(artist: artist, showPlayCount: sort == .playCount)
        }
        .navigationTitle(title)
        .overlay {
            let isLoading = completedKey != key
            if items.isEmpty && !isLoading {
                ContentUnavailableView(
                    emptyTitle,
                    systemImage: emptySymbol,
                    description: Text(emptyDescription)
                )
            } else if items.isEmpty {
                ProgressView("Loading artists…")
            }
        }
        .toolbar {
            BrowseOptionsToolbar(
                hasItems: !items.isEmpty || completedKey != key,
                favoritesOnly: compactFilter
            ) {
                BrowseSortMenu(
                    title: String(localized: "Sort artists"),
                    selection: $sort,
                    direction: $direction,
                    defaultDirection: \.defaultDirection
                )
            }
        }
        .task(id: key) {
            guard !Task.isCancelled, completedKey != key else { return }
            let reusable = completedKey?.libraryRevision == key.libraryRevision && completedKey?.overrideItems == nil
            let result = await Self.results(for: key, library: music.library, aggregated: reusable ? computed.items : nil,
                                            metadata: music.makeBrowseMetadataSnapshot())
            guard !Task.isCancelled, key == computeKey else { return }
            computed = result
            completedKey = key
        }
    }
}
