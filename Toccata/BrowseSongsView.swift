import SwiftUI
import ToccataCore

/// Sortable, letter-indexed song browser supporting Play/Shuffle in displayed order,
/// per-view sort options, inline track search, and fast off-main-actor sorting for large libraries.
struct BrowseSongsView: View {
    @Environment(MusicModel.self) private var music
    @Environment(GalleryWindowSession.self) private var windowSession: GalleryWindowSession?

    let title: String
    var compactFilter: Binding<Bool>?
    let songs: [Song]
    var source: RecentPlaybackSource? = nil
    var emptyTitle: String = String(localized: "No songs")
    var emptySymbol: String = "music.note"
    var emptyDescription: String = String(localized: "Sync your Jellyfin library to browse songs.")
    var enableTrackSearch: Bool = false
    var usesWindowSearch = false

    @State private var sort: BrowseSongSort = .title
    @State private var direction: BrowseSortDirection = BrowseSongSort.title.defaultDirection
    @State private var sorted: (key: SortKey, list: BrowseIndexedList<BrowseSongItem>)?
    @State private var filtered: (key: FilterKey, list: BrowseIndexedList<BrowseSongItem>)?
    @State private var localTrackQuery = ""
    @State private var isTrackSearchPresented = false

    private var trackQueryBinding: Binding<String> {
        if enableTrackSearch, usesWindowSearch, let windowSession {
            return windowSession.songSearchQueryBinding
        }
        return $localTrackQuery
    }

    private var trimmedTrackQuery: String {
        guard enableTrackSearch else { return "" }
        return trackQueryBinding.wrappedValue.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private var isFiltering: Bool {
        enableTrackSearch && !trimmedTrackQuery.isEmpty
    }

    private struct SortKey: Equatable, Sendable {
        let generation: UUID
        let libraryRevision: UUID
        let songs: [Song]
        let sort: BrowseSongSort
        let direction: BrowseSortDirection

        @concurrent func results(metadata: BrowseMetadataSnapshot) async -> BrowseIndexedList<BrowseSongItem> {
            BrowseEngine.indexedSongs(songs, by: sort, direction: direction, metadata: metadata)
        }
    }

    private struct FilterKey: Equatable {
        let sortKey: SortKey
        let query: String
    }

    private var sortKey: SortKey {
        SortKey(
            generation: music.accountGeneration,
            libraryRevision: music.libraryRevision,
            songs: songs,
            sort: sort,
            direction: direction
        )
    }

    var body: some View {
        let key = sortKey
        let base = sorted?.key == key ? sorted?.list : nil
        let filterKey = FilterKey(sortKey: key, query: trimmedTrackQuery)
        // Keep the last rows visible during filtering, including the first keystroke.
        let matches = isFiltering ? filtered.flatMap { key.generation == $0.key.sortKey.generation ? $0.list : nil } : nil
        let previous = sorted.flatMap { key.generation == $0.key.generation ? $0.list : nil }
        let result = matches ?? previous
        let indexed = songs.isEmpty ? BrowseIndexedList(items: []) : result ?? BrowseIndexedList(items: [])
        let items = indexed.items

        contentList(indexed)
            .navigationTitle(title)
            .overlay {
                if songs.isEmpty {
                    ContentUnavailableView(
                        emptyTitle,
                        systemImage: emptySymbol,
                        description: Text(emptyDescription)
                    )
                } else if isFiltering && items.isEmpty && filtered?.key == filterKey {
                    ContentUnavailableView.search(text: trimmedTrackQuery)
                } else if result == nil {
                    ProgressView(isFiltering ? "Searching songs…" : "Sorting songs…")
                }
            }
            .toolbar {
                BrowseOptionsToolbar(hasItems: !songs.isEmpty, favoritesOnly: compactFilter) {
                    BrowseSortMenu(
                        title: String(localized: "Sort songs"),
                        selection: $sort,
                        direction: $direction,
                        defaultDirection: \.defaultDirection
                    )
                }
            }
            .modifier(
                TrackSearchModifier(
                    enabled: enableTrackSearch,
                    query: trackQueryBinding,
                    isPresented: $isTrackSearchPresented,
                    focusGeneration: usesWindowSearch ? windowSession?.songSearchFocusGeneration ?? 0 : 0,
                    consumePendingFocus: {
                        usesWindowSearch && (windowSession?.consumePendingSongSearchFocus() ?? false)
                    },
                    isSongsSelected: {
                        usesWindowSearch && windowSession?.selectedSection == .songs
                    },
                    onFocusChanged: { focused in
                        windowSession?.setTextInputFocused(focused)
                    }
                )
            )
            .onDisappear {
                if enableTrackSearch && isTrackSearchPresented {
                    isTrackSearchPresented = false
                    windowSession?.setTextInputFocused(false)
                }
            }
            .task(id: key) {
                guard !Task.isCancelled, sorted?.key != key else { return }
                let list = await key.results(metadata: music.makeBrowseMetadataSnapshot())
                guard !Task.isCancelled, key == sortKey else { return }
                sorted = (key, list)
            }
            .task(id: base == nil || !isFiltering ? nil : filterKey) {
                guard isFiltering else {
                    filtered = nil
                    return
                }
                guard let base, filtered?.key != filterKey else { return }
                if base.items.count > 400 {
                    do { try await Task.sleep(for: .milliseconds(75)) } catch { return }
                }
                guard let items = try? await GalleryTrackSearchFilter.matches(
                    in: base.items, query: filterKey.query
                ), !Task.isCancelled, key == sortKey, filterKey.query == trimmedTrackQuery else { return }
                filtered = (filterKey, BrowseIndexedList(items: items))
            }
    }

    private func contentList(_ indexed: BrowseIndexedList<BrowseSongItem>) -> some View {
        let items = indexed.items
        return BrowseList(indexed: indexed) {
            if !items.isEmpty {
                BrowsePlayShuffleHeader(
                    songCount: items.count,
                    secondarySummary: songSummary(items: items),
                    onPlay: {
                        music.execute(BrowseEngine.playRequest(for: items, startingAt: 0, shuffled: false, source: source))
                    },
                    onShuffle: {
                        music.execute(BrowseEngine.playRequest(for: items, startingAt: 0, shuffled: true, source: source))
                    }
                )
                .listRowSeparator(.hidden, edges: .top)
            }
        } row: { item in
            BrowseSongRow(
                item: item,
                contextualDetail: BrowseMetadataFormatter.contextualDetail(for: item, sort: sort)
            ) {
                music.execute(BrowseEngine.playRequest(
                    for: items,
                    startingAt: item.displayedIndex,
                    shuffled: false,
                    source: source
                ))
            }
        }
    }

    private func songSummary(items: [BrowseSongItem]) -> String {
        let countText: String
        if isFiltering {
            countText = items.count == 1 ? String(localized: "1 matching song") : String(localized: "\(items.count) matching songs")
        } else {
            countText = BrowseMetadataFormatter.songCount(items.count)
        }
        let totalDuration = items.reduce(0.0) { $0 + $1.song.duration }
        let durationText = BrowseMetadataFormatter.durationSummary(totalDuration)
        return durationText.isEmpty ? countText : "\(countText) · \(durationText)"
    }
}

private struct TrackSearchModifier: ViewModifier {
    @FocusState private var searchFocused: Bool
    let enabled: Bool
    let query: Binding<String>
    @Binding var isPresented: Bool
    let focusGeneration: Int
    let consumePendingFocus: () -> Bool
    let isSongsSelected: () -> Bool
    let onFocusChanged: (Bool) -> Void

    @ViewBuilder
    func body(content: Content) -> some View {
        if enabled {
            content
                #if os(macOS)
                .searchable(
                    text: query,
                    isPresented: $isPresented,
                    placement: .toolbar,
                    prompt: "Search songs, artists, albums"
                )
                #else
                .searchable(
                    text: query,
                    isPresented: $isPresented,
                    prompt: "Search songs, artists, albums"
                )
                #endif
                .searchFocused($searchFocused)
                .onAppear {
                    activateIfPending()
                }
                .onChange(of: focusGeneration) {
                    activateIfPending()
                }
                .onChange(of: searchFocused) { _, focused in
                    onFocusChanged(focused)
                }
                .onDisappear { onFocusChanged(false) }
        } else {
            content
        }
    }

    private func activateIfPending() {
        guard consumePendingFocus() else { return }
        isPresented = true
        Task { @MainActor in
            await Task.yield()
            if isSongsSelected() {
                searchFocused = true
            }
        }
    }
}
