import SwiftUI
import ToccataCore
#if os(iOS)
import UIKit
#elseif os(macOS)
import AppKit
#endif

struct HomeFeedKey: Equatable {
    let accountGeneration: UUID
    let libraryRevision: UUID
    let eligibleSongIDs: Set<Song.ID>
    let recentSources: [RecentPlaybackSource]
    let recentlyPlayedIDs: [Album.ID]
    let isOffline: Bool
    let favorites: Set<Song.ID>
    let downloads: Set<Song.ID>
    let ignoredSongIDs: Set<Song.ID>
    let excludedLibrarySongIDs: Set<Song.ID>

    func hasSameMembership(as other: Self) -> Bool {
        accountGeneration == other.accountGeneration
            && eligibleSongIDs == other.eligibleSongIDs
            && isOffline == other.isOffline
            && favorites == other.favorites
            && downloads == other.downloads
            && ignoredSongIDs == other.ignoredSongIDs
            && excludedLibrarySongIDs == other.excludedLibrarySongIDs
    }
}

@MainActor
final class HomeFeedCache {
    private(set) var key: HomeFeedKey?
    private(set) var snapshot = HomeFeedSnapshot.empty

    private struct Pending {
        let key: HomeFeedKey
        let worker: Task<HomeFeedSnapshot, Error>
        var waiters: Set<UUID> = []
    }
    private var pending: Pending?

    func snapshot(
        for requestedKey: HomeFeedKey,
        isCurrent: () -> Bool,
        makeInput: () -> HomeFeedInput
    ) async -> HomeFeedSnapshot? {
        guard !Task.isCancelled, isCurrent() else { return nil }
        if pending?.key != requestedKey {
            pending?.worker.cancel()
            pending = nil
        }
        if key == requestedKey { return snapshot }

        // Let bursts of download and playback updates settle before capturing the library.
        if pending == nil, key != nil {
            do { try await Task.sleep(for: .milliseconds(100)) } catch { return nil }
            guard !Task.isCancelled, isCurrent() else { return nil }
            if key == requestedKey { return snapshot }
        }

        let worker: Task<HomeFeedSnapshot, Error>
        if let pending, pending.key == requestedKey {
            worker = pending.worker
        } else {
            pending?.worker.cancel()
            let input = makeInput()
            worker = Task.detached(priority: .userInitiated) {
                try HomeFeedBuilder.buildCancellable(from: input)
            }
            pending = Pending(key: requestedKey, worker: worker)
        }
        let waiter = UUID()
        pending?.waiters.insert(waiter)
        defer { release(waiter) }
        let result = await withTaskCancellationHandler {
            try? await worker.value
        } onCancel: {
            Task { @MainActor in self.release(waiter) }
        }
        guard let result, !Task.isCancelled, pending?.worker == worker, isCurrent() else { return nil }
        key = requestedKey
        snapshot = result
        return result
    }

    // A destination can still need the same build after the root disappears.
    private func release(_ waiter: UUID) {
        guard pending?.waiters.remove(waiter) != nil, pending?.waiters.isEmpty == true else { return }
        pending?.worker.cancel()
        pending = nil
    }

    func clear() {
        pending?.worker.cancel()
        pending = nil
        key = nil
        snapshot = .empty
    }
}

@MainActor
private extension MusicModel {
    var homeFeedKey: HomeFeedKey {
        HomeFeedKey(
            accountGeneration: accountGeneration,
            libraryRevision: libraryRevision,
            eligibleSongIDs: eligibleSongIDs,
            recentSources: recentSources,
            recentlyPlayedIDs: recentlyPlayed.map(\.id),
            isOffline: isOffline,
            favorites: favorites,
            downloads: downloadedSongIDs,
            ignoredSongIDs: ignoredSongIDs,
            excludedLibrarySongIDs: excludedLibrarySongIDs
        )
    }

    func homeFeed(for key: HomeFeedKey) async -> HomeFeedSnapshot? {
        await homeFeedCache.snapshot(for: key, isCurrent: { self.homeFeedKey == key }, makeInput: makeHomeFeedInput)
    }

    func makeHomeFeedInput() -> HomeFeedInput {
        HomeFeedInput(
            library: library,
            eligibleSongIDs: isOffline ? eligibleSongIDs.intersection(downloadedSongIDs) : eligibleSongIDs,
            syncedTracksByItemID: catalog?.syncedTracksByItemID ?? [:],
            syncedAlbums: librarySync.cachedAlbums,
            syncedArtists: librarySync.cachedArtists,
            syncedPlaylists: librarySync.cachedPlaylists,
            recentSources: recentSources,
            recentlyPlayedAlbums: recentlyPlayed,
            favoriteSongIDs: favorites,
            downloadedSongIDs: downloadedSongIDs
        )
    }
}

/// A pushed destination observes the current feed while the Home root is offscreen.
struct HomeFeedDestination<Content: View>: View {
    @Environment(MusicModel.self) private var music
    @State private var key: HomeFeedKey?
    @State private var snapshot = HomeFeedSnapshot.empty
    @ViewBuilder let content: (HomeFeedSnapshot, Bool) -> Content

    var body: some View {
        let currentKey = music.homeFeedKey
        let sharedCache = music.homeFeedCache
        let displayedKey = key ?? sharedCache.key
        let displayedSnapshot = key != nil ? snapshot : sharedCache.snapshot
        Group {
            if displayedKey?.hasSameMembership(as: currentKey) == true {
                content(displayedSnapshot, music.canStartInstantMix)
            } else {
                ProgressView("Loading music…")
            }
        }
        .task(id: currentKey) {
            guard let rebuilt = await music.homeFeed(for: currentKey),
                  !Task.isCancelled, currentKey == music.homeFeedKey else { return }
            snapshot = rebuilt
            key = currentKey
        }
    }
}

struct HomeView: View {
    @Environment(\.colorScheme) private var scheme
    @Environment(MusicModel.self) private var music
    @State private var showSettings = false
    @State private var cachedKey: HomeFeedKey?
    @State private var cachedSnapshot = HomeFeedSnapshot.empty
    @State private var randomAlbumID: Album.ID?
    @State private var discoveryChoice = HomeAlbumDiscoveryChoice.surpriseMe
    @State private var discoveryHistory = HomeAlbumDiscoveryHistory()
    @State private var showSignIn = false
    @State private var instantMixNotice: String?

    var body: some View {
        let currentKey = music.homeFeedKey
        // A new revision rebuilds the feed, but the current shelves can stay on screen
        // while the same account and songs are still eligible.
        let isCurrent = cachedKey?.hasSameMembership(as: currentKey) == true
        let showsSyncProgress = music.jellyfinSession != nil && music.librarySync.showsHomeProgress
        let home = isCurrent ? cachedSnapshot : .empty
        let listenLaterAlbums = music.listenLaterAlbums(in: home)
        let activeRandomAlbum = home.resolveRandomAlbum(currentID: randomAlbumID)
        let canStartInstantMix = music.canStartInstantMix
        let albumSeed = canStartInstantMix ? activeRandomAlbum.flatMap { home.instantMixSeed(for: $0) } : nil
        let songSeed = canStartInstantMix ? music.queue.current.flatMap { home.instantMixSeed(for: $0) } : nil

        GeometryReader { proxy in
            let width = proxy.size.width
            let gutter: CGFloat = width > 620 ? 28 : 20
            let available = width - 2 * gutter

            ScrollView {
                VStack(alignment: .leading, spacing: 20) {
                    if music.jellyfinSession != nil {
                        HomeLibrarySyncBanner(controller: music.librarySync)
                            .padding(.horizontal, gutter)
                    }

                    if music.isOffline {
                        VStack(alignment: .leading, spacing: 10) {
                            Label("Jellyfin is offline", systemImage: "wifi.slash")
                                .font(.headline)
                            HStack {
                                NavigationLink("Downloads") {
                                    OfflineLibraryView(streamCache: music.streamCache)
                                }
                                Button("Reconnect") { Task { await music.restoreAccount() } }
                            }
                            .buttonStyle(.bordered)
                        }
                        .padding(.horizontal, gutter)
                    }

                    if let randomAlbum = activeRandomAlbum {
                        FeaturedAlbum(
                            album: randomAlbum,
                            eligibleSongs: home.eligibleSongsByAlbumID[randomAlbum.id] ?? [],
                            discoveryChoices: Set(home.albumDiscovery.keys.filter { home.albumDiscovery[$0]?.isEmpty == false }),
                            discoveryCaption: discoveryCaption(for: randomAlbum, in: home),
                            width: available,
                            instantMixSeed: albumSeed,
                            onRoll: rollAlbum,
                            onStartInstantMix: { startInstantMix(seed: $0) }
                        )
                        .padding(.horizontal, gutter)
                    } else if !showsSyncProgress && (!isCurrent || isLoadingLibrary) {
                        HomeLoadingIndicator()
                    } else if music.libraryScope == nil {
                        #if os(macOS)
                        welcome
                            .padding(.horizontal, gutter)
                            .frame(maxWidth: .infinity)
                        #else
                        ContentUnavailableView {
                            Label("Your music library", systemImage: "music.note.house")
                        } description: {
                            Text("Sign in to Jellyfin to browse your music, or open an audio file on this device.")
                        } actions: {
                            VStack(spacing: 12) {
                                Button("Sign In") { showSignIn = true }
                                    .foregroundStyle(Color.onAccent(in: scheme))
                                    .buttonStyle(.borderedProminent)
                                    .controlSize(.large)
                                OpenLocalAudioButton()
                                    .buttonStyle(.bordered)
                                    .controlSize(.large)
                            }
                        }
                        .padding(.horizontal, gutter)
                        .padding(.vertical, 32)
                        #endif
                    } else if home.isEmpty && !showsSyncProgress {
                        ContentUnavailableView(
                            "No playable music",
                            systemImage: "music.note.house",
                            description: Text("Sync your Jellyfin library or adjust library exclusions to populate Home.")
                        )
                        .padding(.horizontal, gutter)
                        .padding(.vertical, 32)
                    }

                    if music.isLoadingInstantMix {
                        ProgressView("Instant Mix")
                            .frame(maxWidth: .infinity)
                    } else if let instantMixNotice {
                        HomeInstantMixNoticeBanner(message: instantMixNotice) {
                            self.instantMixNotice = nil
                        }
                        .padding(.horizontal, gutter)
                    }

                    if !home.recentlyPlayedSources.isEmpty {
                        HomeRecentSourcesShelf(
                            sources: home.recentlyPlayedSources,
                            canStartInstantMix: canStartInstantMix,
                            width: available,
                            gutter: gutter,
                            onStartInstantMix: { startInstantMix(seed: $0) }
                        )
                    }

                    if !listenLaterAlbums.isEmpty {
                        HomeAlbumsShelf(
                            kind: .listenLater,
                            albums: listenLaterAlbums,
                            snapshot: home,
                            canStartInstantMix: canStartInstantMix,
                            width: available,
                            gutter: gutter,
                            onStartInstantMix: { startInstantMix(seed: $0) }
                        )
                    }

                    if !home.recentAlbums.isEmpty {
                        HomeAlbumsShelf(
                            kind: .recent,
                            albums: home.recentAlbums,
                            snapshot: home,
                            canStartInstantMix: canStartInstantMix,
                            width: available,
                            gutter: gutter,
                            onStartInstantMix: { startInstantMix(seed: $0) }
                        )
                    }

                    if !home.recentPlaylists.isEmpty {
                        HomePlaylistsShelf(
                            playlists: home.recentPlaylists,
                            snapshot: home,
                            canStartInstantMix: canStartInstantMix,
                            width: available,
                            gutter: gutter,
                            onStartInstantMix: { startInstantMix(seed: $0) }
                        )
                    }

                    if !home.recentGenres.isEmpty {
                        HomeGenresShelf(
                            genres: home.recentGenres,
                            snapshot: home,
                            canStartInstantMix: canStartInstantMix,
                            width: available,
                            gutter: gutter,
                            onStartInstantMix: { startInstantMix(seed: $0) }
                        )
                    }

                    if !home.downloadedAlbums.isEmpty {
                        HomeAlbumsShelf(
                            kind: .downloads,
                            albums: home.downloadedAlbums,
                            snapshot: home,
                            canStartInstantMix: canStartInstantMix,
                            width: available,
                            gutter: gutter,
                            onStartInstantMix: { startInstantMix(seed: $0) }
                        )
                    }

                    if !home.favoriteSongs.isEmpty {
                        HomeFavoritesShelf(
                            songs: home.favoriteSongs,
                            snapshot: home,
                            canStartInstantMix: canStartInstantMix,
                            width: available,
                            gutter: gutter,
                            onStartInstantMix: { startInstantMix(seed: $0) }
                        )
                    }
                }
                #if os(macOS)
                .padding(.top, music.libraryScope == nil ? 24 : 8)
                #else
                .padding(.top, 8)
                #endif
                .padding(.bottom, 24)
            }
            #if os(macOS)
            .defaultScrollAnchor(music.libraryScope == nil ? .center : .top, for: .alignment)
            #endif
            .librarySyncRefreshable(controller: music.librarySync)
        }
        .navigationTitle("Home")
        #if os(iOS)
        .toolbarTitleDisplayMode(.inlineLarge)
        #endif
        .toolbar {
            #if os(macOS)
            if music.jellyfinSession != nil {
                ToolbarItem(placement: .primaryAction) {
                    HomeLibrarySyncButton(controller: music.librarySync)
                }
                ToolbarSpacer(.fixed, placement: .primaryAction)
            }
            #endif
            if !home.isEmpty {
                #if os(iOS)
                ToolbarItemGroup(placement: .primaryAction) {
                    Button("Shuffle All", systemImage: "shuffle") { startQuickShuffle(.allSongs) }
                        .disabled(!home.quickShuffleAll.isAvailable)
                    Menu("Quick Shuffle", systemImage: "chevron.down") {
                        shuffleMenu(home, album: albumSeed, song: songSeed)
                    }
                    .menuIndicator(.hidden)
                }
                ToolbarSpacer(.fixed, placement: .primaryAction)
                #else
                ToolbarItem(placement: .primaryAction) {
                    Menu {
                        shuffleMenu(home, album: albumSeed, song: songSeed)
                    } label: {
                        Label("Shuffle", systemImage: "shuffle")
                    } primaryAction: {
                        startQuickShuffle(.allSongs)
                    }
                }
                #endif
            }
            #if os(iOS)
            ToolbarItem(placement: .primaryAction) {
                Button("Settings", systemImage: "gearshape") { showSettings = true }
            }
            #endif
        }
        #if os(iOS)
        .sheet(isPresented: $showSettings) { SettingsView() }
        #endif
        .sheet(isPresented: $showSignIn) { JellyfinAccountSheet() }
        .task(id: currentKey) {
            guard cachedKey != currentKey else { return }
            await refreshCachedSnapshot(for: currentKey)
        }
        .onChange(of: music.accountGeneration) {
            instantMixNotice = nil
            randomAlbumID = nil
            discoveryChoice = .surpriseMe
            discoveryHistory = HomeAlbumDiscoveryHistory()
        }
    }

    private var isLoadingLibrary: Bool {
        music.account.connectionState == .restoring || music.signingOut
            || (music.libraryScope != nil && music.catalog == nil && music.librarySync.storageErrorMessage == nil)
    }

    #if os(macOS)
    private var welcome: some View {
        VStack(spacing: 20) {
            VStack(spacing: 8) {
                Image(nsImage: NSApp.applicationIconImage)
                    .resizable()
                    .frame(width: 88, height: 88)
                    .accessibilityHidden(true)
                Text("Welcome to Toccata")
                    .font(.largeTitle.bold())
                    .accessibilityAddTraits(.isHeader)
                Text("Sign in to Jellyfin to browse your music, or open an audio file on this device.")
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            VStack(spacing: 8) {
                Button("Sign In") { showSignIn = true }
                    .buttonStyle(.borderedProminent)
                    .keyboardShortcut(.defaultAction)
                OpenLocalAudioButton()
                    .buttonStyle(.bordered)
            }
            .controlSize(.large)
            .buttonSizing(.flexible)
            .frame(maxWidth: 216)
        }
        .multilineTextAlignment(.center)
        .frame(maxWidth: 340)
    }
    #endif

    // MARK: - Snapshot & Actions

    private func refreshCachedSnapshot(for key: HomeFeedKey) async {
        guard let rebuilt = await music.homeFeed(for: key),
              !Task.isCancelled, key == music.homeFeedKey else { return }
        let keepSelection = cachedKey?.accountGeneration == key.accountGeneration
            && rebuilt.eligibleAlbums.contains { $0.id == randomAlbumID }
        let resolved: Album?
        if keepSelection {
            resolved = rebuilt.resolveRandomAlbum(currentID: randomAlbumID)
        } else {
            var generator = SystemRandomNumberGenerator()
            resolved = discoveryHistory.pick(from: rebuilt.albumDiscovery[.surpriseMe] ?? [], using: &generator)?.album
            discoveryChoice = .surpriseMe
        }
        cachedSnapshot = rebuilt
        cachedKey = key
        if let resolved {
            randomAlbumID = resolved.id
            if music.featured != resolved {
                music.featured = resolved
            }
        } else {
            randomAlbumID = nil
        }
    }

    private func rollAlbum(_ choice: HomeAlbumDiscoveryChoice) {
        guard !music.signingOut, cachedKey == music.homeFeedKey else { return }
        var generator = SystemRandomNumberGenerator()
        guard let next = discoveryHistory.pick(
            from: cachedSnapshot.albumDiscovery[choice] ?? [], using: &generator
        ) else { return }
        discoveryChoice = choice
        randomAlbumID = next.album.id
        music.featured = next.album
    }

    private func discoveryCaption(for album: Album, in home: HomeFeedSnapshot) -> LocalizedStringKey? {
        guard discoveryChoice != .surpriseMe,
              let candidate = home.discoveryCandidate(for: album.id, in: discoveryChoice)
        else { return nil }

        switch discoveryChoice {
        case .rediscover:
            return candidate.date.map { "Last played in \($0, format: .dateTime.month(.wide).year())" }
        case .recentlyAdded:
            return candidate.date.map { "Added in \($0, format: .dateTime.month(.wide).year())" }
        case .neverPlayed: return "Never Played"
        case .favorites: return "From Your Favorites"
        case .surpriseMe: return nil
        }
    }

    @ViewBuilder
    private func shuffleMenu(_ home: HomeFeedSnapshot, album: InstantMixSeed?, song: InstantMixSeed?) -> some View {
        ForEach(HomeQuickShuffleKind.allCases) { kind in
            Button(kind.title, systemImage: kind.symbolName) { startQuickShuffle(kind) }
                .disabled(!home.quickShufflePlan(for: kind).isAvailable)
        }
        ShuffleAlbumsButton(albums: home.eligibleAlbums)
        if album != nil || song != nil {
            Section("Instant Mix") {
                if let album {
                    Button(album.displayTitle, systemImage: "square.stack") { startInstantMix(seed: album) }
                }
                if let song, song != album {
                    Button(song.displayTitle, systemImage: "music.note") { startInstantMix(seed: song) }
                }
            }
            .disabled(music.isLoadingInstantMix)
        } else if music.canStartInstantMix, let seed = home.defaultInstantMixSeed(currentSong: nil, featuredAlbum: nil) {
            Button("Start Instant Mix from \(seed.displayTitle)", systemImage: "sparkles") {
                startInstantMix(seed: seed)
            }
            .disabled(music.isLoadingInstantMix)
        }
    }

    private func startQuickShuffle(_ kind: HomeQuickShuffleKind) {
        guard !music.signingOut, cachedKey?.hasSameMembership(as: music.homeFeedKey) == true else { return }
        let plan = cachedSnapshot.quickShufflePlan(for: kind)
        guard plan.isAvailable else { return }
        music.play(plan.songs, from: 0, shuffled: true, source: kind.playbackSource)
    }

    private func startInstantMix(seed: InstantMixSeed) {
        instantMixNotice = nil
        music.startInstantMix(seed: seed) { instantMixNotice = $0 }
    }
}

/// Avoid flashing a spinner when verification and the local catalog load finish quickly.
private struct HomeLoadingIndicator: View {
    @State private var isVisible = false

    var body: some View {
        ProgressView("Loading music…")
            .frame(maxWidth: .infinity)
            .opacity(isVisible ? 1 : 0)
            .accessibilityHidden(!isVisible)
            .task {
                try? await Task.sleep(for: .milliseconds(300))
                if !Task.isCancelled { isVisible = true }
            }
    }
}

private struct HomeInstantMixNoticeBanner: View {
    let message: String
    let onDismiss: () -> Void

    var body: some View {
        HStack(spacing: 10) {
            Image(systemName: "sparkles")
                .foregroundStyle(Color.accentColor)
            Text(message)
                .font(.caption)
                .foregroundStyle(.secondary)
                .frame(maxWidth: .infinity, alignment: .leading)
            Button("Dismiss", systemImage: "xmark") {
                onDismiss()
            }
            .labelStyle(.iconOnly)
            .font(.caption.weight(.semibold))
            .foregroundStyle(.secondary)
            .buttonStyle(.plain)
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
        .background(.regularMaterial, in: .rect(cornerRadius: 14))
        .overlay {
            RoundedRectangle(cornerRadius: 14)
                .strokeBorder(.primary.opacity(0.08), lineWidth: 0.5)
        }
    }
}

private struct FeaturedAlbum: View {
    @Environment(MusicModel.self) private var music
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    @Environment(\.dynamicTypeSize) private var typeSize
    let album: Album
    let eligibleSongs: [Song]
    let discoveryChoices: Set<HomeAlbumDiscoveryChoice>
    let discoveryCaption: LocalizedStringKey?
    let width: CGFloat
    let instantMixSeed: InstantMixSeed?
    let onRoll: (HomeAlbumDiscoveryChoice) -> Void
    let onStartInstantMix: (InstantMixSeed) -> Void

    private var isCurrent: Bool {
        NowPlayingMatcher.isCurrentAlbum(album, queueCurrent: music.queue.current)
    }

    var body: some View {
        Group {
            if width >= 540 || typeSize.isAccessibilitySize {
                fullCoverLayout
            } else {
                banner
            }
        }
        .multilineTextAlignment(.leading)
    }

    private func albumLink<Content: View>(@ViewBuilder label: () -> Content) -> some View {
        NavigationLink {
            HomeAlbumDestination(albumID: album.id)
        } label: {
            label()
        }
        .buttonStyle(.plain)
        .accessibilityLabel("Random album, \(album.title) by \(album.artist)")
        .accessibilityValue(isCurrent ? (music.queue.isPlaying ? "Now playing" : "Current album, paused") : "")
        .contextMenu {
            HomeAlbumContextActions(
                album: album,
                eligibleSongs: eligibleSongs,
                instantMixSeed: instantMixSeed,
                onStartInstantMix: onStartInstantMix
            )
        }
    }

    private func play() {
        if music.isOffline {
            music.playDownloaded(eligibleSongs, source: .album(album.id))
        } else {
            music.play(eligibleSongs, source: .album(album.id))
        }
    }

    private func pick(_ choice: HomeAlbumDiscoveryChoice) {
        withAnimation(reduceMotion ? nil : .easeInOut(duration: 0.3)) { onRoll(choice) }
    }

    private var discoveryButtons: some View {
        ForEach(HomeAlbumDiscoveryChoice.allCases) { choice in
            Button(choice.title) { pick(choice) }
                .disabled(!discoveryChoices.contains(choice))
        }
    }

    private func dice<Content: View>(@ViewBuilder label: () -> Content) -> some View {
        HStack(spacing: 0) {
            Button(action: { pick(.surpriseMe) }, label: label)
                .buttonStyle(.plain)
                .accessibilityLabel("Surprise Me")
                .contextMenu { discoveryButtons }
                .accessibilityActions { discoveryButtons }
            Divider().frame(height: 18)
            Menu {
                discoveryButtons
            } label: {
                Label("Album Discovery", systemImage: "chevron.down")
                    .labelStyle(.iconOnly)
                    .font(.subheadline.weight(.semibold))
                    #if os(macOS)
                    .frame(width: 32, height: 28)
                    #else
                    .frame(width: 44, height: 44)
                    #endif
                    .contentShape(.rect)
            }
            .menuStyle(.borderlessButton)
            .menuIndicator(.hidden)
            .fixedSize()
            .help("Album Discovery")
            #if os(macOS)
            .keyboardShortcut("d", modifiers: [.command, .shift])
            #endif
        }
    }

    @ViewBuilder
    private var caption: some View {
        if let discoveryCaption {
            Text(discoveryCaption)
                .font(.subheadline)
                .lineLimit(2)
        }
    }

    private var banner: some View {
        albumLink {
            ZStack(alignment: .bottomLeading) {
                Color.clear.frame(height: min(320, max(210, width * 0.72)))
                VStack(alignment: .leading, spacing: 3) {
                    Text(album.title)
                        .font(.largeTitle.bold())
                        .lineLimit(2)
                        .minimumScaleFactor(0.75)
                    Text(album.artist)
                        .font(.body.weight(.medium))
                        .lineLimit(2)
                    caption
                }
                .foregroundStyle(.white)
                .padding(.trailing, 66)
                .padding(20)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background {
                    LinearGradient(colors: [.clear, .black.opacity(0.65), .black.opacity(0.82)],
                                   startPoint: .top, endPoint: .bottom)
                        .padding(.top, -64)
                }
                .padding(.top, 56)
            }
            .background {
                CoverArtworkFill(album: album, pixelSize: 600)
                    .id(album.id)
                    .transition(.opacity)
            }
            .clipShape(.rect(cornerRadius: 22))
            .contentShape(.rect(cornerRadius: 22))
        }
        .overlay(alignment: .topLeading) { ListenLaterBadge(album: album).padding(6) }
        .overlay(alignment: .topTrailing) {
            dice {
                Image(systemName: "dice")
                    .font(.title3.weight(.medium))
                    .frame(width: 44, height: 44)
                    .contentShape(.rect)
            }
            .foregroundStyle(.white)
            .tint(.white)
            .background(.black.opacity(0.54), in: .capsule)
            .padding(12)
        }
        .overlay(alignment: .bottomTrailing) {
            Button(action: play) {
                Image(systemName: "play.fill")
                    .font(.title3.bold())
                    .frame(width: 52, height: 52)
                    .foregroundStyle(.black)
                    .background(.white, in: .circle)
            }
            .buttonStyle(.plain)
            .disabled(eligibleSongs.isEmpty)
            .accessibilityLabel("Play \(album.title)")
            .padding(18)
        }
    }

    private var fullCoverLayout: some View {
        Group {
            if typeSize.isAccessibilitySize && width < 660 {
                VStack(alignment: .leading, spacing: 16) {
                    featureHeading
                    albumLink {
                        ViewThatFits(in: .horizontal) {
                            HStack(spacing: 16) {
                                featureCover(size: 112)
                                featureMetadata.fixedSize()
                            }
                            VStack(alignment: .leading, spacing: 12) {
                                featureCover(size: min(205, width * 0.6))
                                featureMetadata
                            }
                        }
                    }
                    featureActions
                }
            } else {
                HStack(spacing: 28) {
                    albumLink { featureCover(size: min(205, width * 0.29)) }
                    VStack(alignment: .leading, spacing: 12) {
                        featureHeading
                        albumLink { featureMetadata }
                        featureActions
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
            }
        }
        .padding(20)
        .background {
            ZStack {
                Color.secondary.opacity(0.08)
                if !reduceTransparency {
                    CoverArtworkFill(album: album, pixelSize: 600, showsMonogram: false)
                        .blur(radius: 48)
                        .opacity(0.2)
                }
            }
        }
        .clipShape(.rect(cornerRadius: 24))
    }

    private func featureCover(size: CGFloat) -> some View {
        Cover(album: album, radius: 14, pixelSize: 600)
            .frame(width: size, height: size)
            .overlay(alignment: .topTrailing) { ListenLaterBadge(album: album) }
            .shadow(color: .black.opacity(0.18), radius: 9, y: 5)
    }

    private var featureHeading: some View {
        Text("Random Album")
            .font(.subheadline)
            .foregroundStyle(.secondary)
    }

    private var featureMetadata: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(album.title).font(.largeTitle.bold())
            Text(album.artist).font(.title3)
            caption.foregroundStyle(.secondary)
        }
        .fixedSize(horizontal: false, vertical: true)
    }

    private var featureActions: some View {
        ViewThatFits(in: .horizontal) {
            HStack(spacing: 12) {
                playbackButtons
                discoveryAction
            }
            .fixedSize()

            VStack(alignment: .leading, spacing: 12) {
                ViewThatFits(in: .horizontal) {
                    HStack(spacing: 12) { playbackButtons }.fixedSize()
                    VStack(alignment: .leading, spacing: 12) { playbackButtons }
                }
                discoveryAction
            }
        }
        .playbackActionStyle()
    }

    private var discoveryAction: some View {
        dice {
            Label("Surprise Me", systemImage: "dice")
                .padding(.leading, 14)
                .padding(.trailing, 10)
                #if os(macOS)
                .font(.body)
                .frame(minHeight: 28)
                #else
                .frame(minHeight: 50)
                #endif
                .contentShape(.rect)
        }
        .tint(.primary)
        .background(Color.secondary.opacity(0.14), in: .capsule)
    }

    @ViewBuilder private var playbackButtons: some View {
        Button("Play", systemImage: "play.fill", action: play)
            .modifier(PrimaryPlaybackAction())
            .disabled(eligibleSongs.isEmpty)
        if let instantMixSeed {
            Button("Instant Mix", systemImage: "sparkles") {
                onStartInstantMix(instantMixSeed)
            }
            .disabled(music.isLoadingInstantMix)
        }
    }
}

private extension HomeAlbumDiscoveryChoice {
    var title: LocalizedStringKey {
        switch self {
        case .surpriseMe: "Surprise Me"
        case .rediscover: "Rediscover"
        case .neverPlayed: "Never Played"
        case .recentlyAdded: "Recently Added"
        case .favorites: "From Your Favorites"
        }
    }
}

struct CoverArtworkFill: View {
    @Environment(MusicModel.self) private var music
    let album: Album
    var pixelSize: Int = 512
    var showsMonogram = true
    @State private var remoteImage: PlatformImage?

    private var imageTag: String? {
        music.primaryImageTag(for: album.id)
    }

    private var resolvedImage: PlatformImage? {
        _ = AlbumArtworkStore.shared.cacheRevision
        if let cached = AlbumArtworkStore.shared.cachedImage(
            for: album.id,
            session: music.jellyfinSession,
            imageTag: imageTag,
            pixelSize: pixelSize
        ) {
            return cached
        }
        return remoteImage
    }

    private var loadTaskID: String {
        "\(album.id)|\(music.accountGeneration.uuidString)|\(music.libraryRevision.uuidString)|\(imageTag ?? "")|\(pixelSize)"
    }

    var body: some View {
        Group {
            if let image = resolvedImage {
                Image(platformImage: image)
                    .resizable()
                    .scaledToFill()
            } else {
                fallbackArtwork
            }
        }
        .task(id: loadTaskID) {
            remoteImage = nil
            guard AlbumArtworkStore.shared.bundledImage(for: album.id) == nil else { return }
            let loaded = await AlbumArtworkStore.shared.loadImage(
                for: album.id,
                session: music.jellyfinSession,
                client: music.jellyfinClient,
                generation: music.accountGeneration,
                libraryRevision: music.libraryRevision,
                imageTag: imageTag,
                fallbackItemID: album.tracks.first?.jellyfinID,
                pixelSize: pixelSize
            )
            if !Task.isCancelled {
                remoteImage = loaded
            }
        }
    }

    private var fallbackArtwork: some View {
        let style = FallbackArtworkStyle.forAlbum(id: album.id, title: album.title, artist: album.artist)
        return LinearGradient(
            colors: [style.primary.swiftUIColor, style.secondary.swiftUIColor],
            startPoint: .topLeading,
            endPoint: .bottomTrailing
        )
        .overlay {
            if showsMonogram { fallbackSymbol(style) }
        }
    }

    private func fallbackSymbol(_ style: FallbackArtworkStyle) -> some View {
        GeometryReader { proxy in
            let size = min(proxy.size.width, proxy.size.height)
            Group {
                if album.id.hasPrefix("jf:"), !style.monogram.isEmpty {
                    Text(style.monogram)
                } else {
                    Image(systemName: style.symbolName)
                }
            }
            .font(.system(size: max(1, size * 0.32), weight: .semibold, design: .rounded))
            .foregroundStyle(.white.opacity(0.86))
            .frame(width: proxy.size.width, height: proxy.size.height)
            .accessibilityHidden(true)
        }
    }
}

struct Cover: View {
    @Environment(MusicModel.self) private var music
    let album: Album
    var radius: CGFloat = 12
    var pixelSize: Int = 512

    static func hasBundledArtwork(for albumID: String) -> Bool {
        #if os(iOS)
        return UIImage(named: albumID) != nil
        #elseif os(macOS)
        return NSImage(named: albumID) != nil
        #else
        return false
        #endif
    }

    var body: some View {
        Color.clear
            .aspectRatio(1, contentMode: .fit)
            .overlay {
                CoverArtworkFill(album: album, pixelSize: pixelSize)
            }
            .clipped()
            .clipShape(.rect(cornerRadius: radius))
            .overlay {
                RoundedRectangle(cornerRadius: radius)
                    .strokeBorder(.primary.opacity(0.08), lineWidth: 0.5)
            }
            .accessibilityHidden(true)
    }
}

struct AlbumTile: View {
    @Environment(MusicModel.self) private var music
    let album: Album

    private var isCurrent: Bool {
        NowPlayingMatcher.isCurrentAlbum(album, queueCurrent: music.queue.current)
    }

    var body: some View {
        let current = isCurrent
        NavigationLink {
            AlbumView(album: album)
        } label: {
            VStack(alignment: .leading, spacing: 0) {
                Cover(album: album, pixelSize: 360)
                    .overlay(alignment: .topTrailing) { ListenLaterBadge(album: album) }
                    .padding(.bottom, 8)
                GalleryTileTitle(title: album.title, isCurrent: current)
                Text(album.artist)
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
            }
            .lineLimit(1)
            .minimumScaleFactor(0.86)
            .contentShape(.rect)
        }
        .buttonStyle(.plain)
        .accessibilityValue(current ? (music.queue.isPlaying ? "Now playing" : "Current album, paused") : "")
        .contextMenu { AlbumActions(album: album) }
    }
}

#Preview {
    NavigationStack { HomeView() }.environment(MusicModel())
}
