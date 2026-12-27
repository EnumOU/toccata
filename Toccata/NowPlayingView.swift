import AVKit
import SwiftUI
import ToccataCore

struct NowPlayingView: View {
    @Environment(MusicModel.self) private var music

    var body: some View {
        // Observe progress outside the native menu. Rebuilding its items while
        // AppKit tracks the pointer can interrupt an open submenu.
        if let entry = music.queue.currentEntry {
            NowPlayingContent(
                song: entry.song,
                finishAlbumEntryID: music.canFinishCurrentAlbum ? entry.id : nil
            )
        }
    }
}

private struct NowPlayingContent: View {
    let song: Song
    let finishAlbumEntryID: PlaybackQueue.Entry.ID?
    @State private var mixError: String?

    private enum Panel: Identifiable {
        case queue
        case account
        case equalizer
        case delivery
        case album(Album)
        case artist(name: String, fallbackAlbum: Album)

        var id: String {
            switch self {
            case .queue: "queue"
            case .account: "account"
            case .equalizer: "equalizer"
            case .delivery: "delivery"
            case let .album(album): "album:\(album.id)"
            case let .artist(name, _): "artist:\(name)"
            }
        }
    }

    @Environment(MusicModel.self) private var music
    @Environment(\.dismiss) private var dismiss
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.colorSchemeContrast) private var contrast
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var panel: Panel?
    @State private var showLyrics = false
    @State private var lyricsController = LyricsReaderController()
    @State private var backgroundImage: PlatformImage?
    @State private var artworkPalette: AlbumArtworkColorPalette?
    @State private var loadedArtworkID: String?

    private var imageTag: String? {
        music.primaryImageTag(for: song.album.id)
    }

    private var artworkTaskID: String {
        "\(song.album.id)|\(music.accountGeneration.uuidString)|\(music.libraryRevision.uuidString)|\(imageTag ?? "")"
    }

    private var resolvedBackgroundImage: PlatformImage? {
        _ = AlbumArtworkStore.shared.cacheRevision
        if let bundled = AlbumArtworkStore.shared.bundledImage(for: song.album.id) {
            return bundled
        }
        if let cached = AlbumArtworkStore.shared.cachedImage(
            for: song.album.id,
            session: music.jellyfinSession,
            imageTag: imageTag,
            pixelSize: 600
        ) {
            return cached
        }
        return loadedArtworkID == artworkTaskID ? backgroundImage : nil
    }

    private var resolvedPalette: AlbumArtworkColorPalette? {
        AlbumArtworkStore.shared.cachedPalette(for: song.album.id, session: music.jellyfinSession)
            ?? (loadedArtworkID == artworkTaskID ? artworkPalette : nil)
    }

    var body: some View {
        GeometryReader { proxy in
            let size = proxy.size
            let wide = size.width > 640 && size.width > size.height * 0.88
            let tight = size.height < (wide ? 510 : 725)
            VStack(spacing: 0) {
                header.padding(.horizontal, 12)
                if showLyrics {
                    if wide {
                        HStack(alignment: .center, spacing: 28) {
                            ScrollView {
                                VStack(spacing: tight ? 14 : 20) {
                                    artwork
                                        .frame(maxWidth: max(150, min(280, size.height - 340)))
                                    controls(compact: true)
                                        .frame(maxWidth: 380)
                                }
                                .frame(maxWidth: .infinity, minHeight: max(0, size.height - 70))
                            }
                            .scrollBounceBehavior(.basedOnSize)
                            .scrollIndicators(.hidden)
                            .frame(maxWidth: 390)

                            NowPlayingLyricsPanel(
                                controller: lyricsController,
                                song: song,
                                compact: false,
                                onClose: toggleLyrics
                            )
                            .padding(.vertical, 8)
                            .frame(maxWidth: 540, maxHeight: .infinity)
                        }
                        .padding(.horizontal, 28)
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                    } else {
                        VStack(spacing: 12) {
                            NowPlayingLyricsPanel(
                                controller: lyricsController,
                                song: song,
                                compact: true,
                                onClose: toggleLyrics
                            )
                            .frame(maxWidth: 520, maxHeight: .infinity)

                            compactLyricsFooter
                                .frame(maxWidth: 520)
                        }
                        .padding(.horizontal, 20)
                        .padding(.bottom, 12)
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                    }
                } else {
                    ScrollView {
                        if wide {
                            HStack(spacing: 36) {
                                artwork
                                    .frame(width: max(150, min(size.width * 0.42, size.height - 100)))
                                controls(compact: tight).frame(maxWidth: 440)
                            }
                            .padding(.horizontal, 32)
                            .frame(maxWidth: .infinity, minHeight: max(0, size.height - 50))
                        } else {
                            VStack(spacing: tight ? 16 : 24) {
                                Spacer(minLength: 0)
                                artwork
                                    .frame(maxWidth: max(190, min(520, size.height - (tight ? 375 : 420))))
                                controls(compact: tight)
                                Spacer(minLength: 0)
                            }
                            .frame(maxWidth: 520, minHeight: max(0, size.height - 50))
                            .padding(.horizontal, 28)
                            .frame(maxWidth: .infinity)
                        }
                    }
                    .scrollBounceBehavior(.basedOnSize)
                    .scrollIndicators(.hidden)
                }
            }
        }
        .foregroundStyle(playerStyle.ink)
        .tint(playerStyle.ink)
        .background {
            atmosphereBackground
                .ignoresSafeArea()
        }
        .modifier(LyricsReaderLifecycle(
            controller: lyricsController,
            isVisible: showLyrics,
            isCovered: panel != nil || music.libraryEditing.activeSheet != nil
        ))
        .task(id: artworkTaskID) {
            let requestID = artworkTaskID
            let albumID = song.album.id
            let fallbackTrackID = song.album.tracks.first?.jellyfinID
            backgroundImage = nil
            loadedArtworkID = requestID
            artworkPalette = AlbumArtworkStore.shared.cachedPalette(for: albumID, session: music.jellyfinSession)

            let loaded = await AlbumArtworkStore.shared.loadImage(
                for: albumID,
                session: music.jellyfinSession,
                client: music.jellyfinClient,
                generation: music.accountGeneration,
                libraryRevision: music.libraryRevision,
                imageTag: imageTag,
                fallbackItemID: fallbackTrackID,
                pixelSize: 600
            )
            guard !Task.isCancelled, requestID == artworkTaskID else { return }
            backgroundImage = loaded

            if let loaded {
                let extracted = await AlbumArtworkStore.shared.loadPalette(
                    for: albumID,
                    image: loaded,
                    session: music.jellyfinSession
                )
                guard !Task.isCancelled, requestID == artworkTaskID else { return }
                withAnimation(reduceMotion ? nil : .easeInOut(duration: 0.35)) {
                    artworkPalette = extracted
                }
            }
        }
        .galleryFeedback(enabled: panel == nil)
        .libraryEditingHost(enabled: panel == nil)
        .instantMixFeedback(error: $mixError)
        .sheet(item: $panel) { panel in
            switch panel {
            case .queue: QueueView()
            case .account: JellyfinAccountSheet()
            case .equalizer: EqualizerView()
            case .delivery:
                NavigationStack {
                    List {
                        if let report = music.currentDeliveryReport {
                            Section("Verified Media Delivery") {
                                DeliveryReportRows(report: report)
                                LabeledContent("Output Route", value: music.currentOutputRoute)
                            }
                        } else {
                            ContentUnavailableView(
                                "No delivery report yet",
                                systemImage: "waveform.path",
                                description: Text("Start playback to inspect the active stream or file path.")
                            )
                        }
                    }
                    .navigationTitle("Playback Path")
                    .toolbar {
                        ToolbarItem(placement: .confirmationAction) {
                            Button("Done") { self.panel = nil }
                        }
                    }
                }
                #if os(macOS)
                .frame(width: 460, height: 420)
                #endif
            case let .album(targetAlbum):
                NavigationStack {
                    AlbumView(album: targetAlbum)
                        .toolbar {
                            ToolbarItem(placement: .confirmationAction) {
                                Button("Done") { self.panel = nil }
                            }
                        }
                }
                .environment(nil as GalleryWindowSession?)
                .galleryFeedback()
                .libraryEditingHost()
                #if os(macOS)
                .frame(width: 540, height: 580)
                #endif
            case let .artist(artistName, fallbackAlbum):
                NavigationStack {
                    ArtistView(artist: artistName, fallbackAlbum: fallbackAlbum)
                        .toolbar {
                            ToolbarItem(placement: .confirmationAction) {
                                Button("Done") { self.panel = nil }
                            }
                        }
                }
                .environment(nil as GalleryWindowSession?)
                .galleryFeedback()
                .libraryEditingHost()
                #if os(macOS)
                .frame(width: 540, height: 580)
                #endif
            }
        }
    }

    private var playerStyle: AppearancePlayerStyle {
        .init(colorScheme: colorScheme, contrast: contrast)
    }

    private var atmosphereBackground: some View {
        playerStyle.background(
            image: resolvedBackgroundImage, palette: resolvedPalette,
            reduceTransparency: reduceTransparency
        )
    }

    private var header: some View {
        HStack(spacing: 8) {
            PlayerButton(title: String(localized: "Close Player"), symbol: "chevron.down") { dismiss() }
                .keyboardShortcut(.cancelAction)

            Button {
                panel = .album(music.resolveAlbum(for: song))
            } label: {
                MarqueeText(
                    text: song.album.title,
                    font: .subheadline.weight(.semibold),
                    alignment: .center,
                    spacing: 28,
                    initialPause: 2.2,
                    pointsPerSecond: 26
                )
                .frame(minHeight: 44)
                .contentShape(.rect)
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Album: \(song.album.title)")
            .accessibilityHint("Opens album view")

            if music.sleepTimer.choice != nil {
                SleepTimerMenu(compact: true)
                    .menuStyle(.borderlessButton)
                    .menuIndicator(.hidden)
                    .fixedSize()
            }

            SongActionsMenu(
                song: song, finishAlbumEntryID: finishAlbumEntryID,
                panel: $panel, mixError: $mixError
            )
        }
        .padding(.top, 6)
    }

    private struct SongActionsMenu: View {
        @Environment(MusicModel.self) private var music
        let song: Song
        let finishAlbumEntryID: PlaybackQueue.Entry.ID?
        @Binding var panel: Panel?
        @Binding var mixError: String?

        #if os(iOS)
        @State private var isPresented = false
        private static let maximumHeight: CGFloat = 580
        @State private var contentHeight = Self.maximumHeight
        #endif

        var body: some View {
            #if os(iOS)
            // Long system menus can snap back to the top during playback on iPhone.
            // Keep the scroll position in a dedicated view while actions are visible.
            Button { isPresented = true } label: { icon }
                .buttonStyle(.plain)
                .popover(isPresented: $isPresented) {
                    ScrollView {
                        VStack(alignment: .leading, spacing: 0) {
                            songActions
                            Divider().padding(.vertical, 6)
                            Text("Up Next")
                                .font(.subheadline.weight(.semibold))
                                .foregroundStyle(.secondary)
                                .padding(.vertical, 4)
                            queueActions
                            Divider().padding(.vertical, 6)
                            playbackActions
                        }
                        .buttonStyle(SongActionStyle(isPresented: $isPresented))
                        .padding(.horizontal, 18)
                        .padding(.vertical, 12)
                        .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { contentHeight = $0 }
                    }
                    .scrollBounceBehavior(.basedOnSize)
                    .frame(idealWidth: 300, idealHeight: min(contentHeight, Self.maximumHeight))
                    .presentationCompactAdaptation(.popover)
                    .foregroundStyle(.primary)
                    .tint(.primary)
                }
            #else
            Menu {
                songActions
                Section("Up Next") { queueActions }
                Divider()
                playbackActions
            } label: { icon }
            .menuStyle(.borderlessButton)
            .menuIndicator(.hidden)
            .fixedSize()
            #endif
        }

        private var icon: some View {
            Image(systemName: "ellipsis").font(.title3.bold())
                .frame(width: 44, height: 44)
                .contentShape(.rect)
                .accessibilityLabel("Song Actions")
        }

        @ViewBuilder private var songActions: some View {
            LibraryEditingSongMenuSection(song: song)
            SaveMusicAction(songs: [song], label: String(localized: "Track"))
            if music.canStartInstantMix, music.eligibleSongIDs.contains(song.id),
               let seed = InstantMixSeed.forSong(song) {
                StartInstantMixButton(seed: seed, error: $mixError)
            }
            if song.track.jellyfinID != nil {
                let album = music.resolveAlbum(for: song)
                Menu("Album Actions", systemImage: "square.stack") {
                    AlbumLibraryActions(album: album)
                    DownloadButton(album: album)
                }
                #if os(iOS)
                .labelStyle(SubmenuLabelStyle())
                #endif
            }
            IgnoreSongAction(song: song)
        }

        @ViewBuilder private var queueActions: some View {
            QueueActions(songs: [song])
            if let finishAlbumEntryID {
                Button("Finish This Album", systemImage: "music.note.list") {
                    music.finishCurrentAlbum(after: finishAlbumEntryID)
                }
            }
        }

        @ViewBuilder private var playbackActions: some View {
            Button("Equalizer", systemImage: "slider.vertical.3") {
                panel = .equalizer
            }
            SleepTimerMenu()
                #if os(iOS)
                .labelStyle(SubmenuLabelStyle())
                #endif
            Button("Playback Path", systemImage: "waveform.path") {
                panel = .delivery
            }
        }
    }

    #if os(iOS)
    private struct SubmenuLabelStyle: LabelStyle {
        func makeBody(configuration: Configuration) -> some View {
            HStack {
                Label(configuration)
                    .labelStyle(.titleAndIcon)
                Spacer(minLength: 4)
                Image(systemName: "chevron.forward")
                    .font(.caption.bold())
                    .foregroundStyle(.secondary)
                    .accessibilityHidden(true)
            }
            .padding(.vertical, 8)
            .frame(minHeight: 44)
            .contentShape(.rect)
        }
    }

    private struct SongActionStyle: PrimitiveButtonStyle {
        @Binding var isPresented: Bool

        func makeBody(configuration: Configuration) -> some View {
            Button(role: configuration.role) {
                isPresented = false
                configuration.trigger()
            } label: {
                configuration.label
                    .padding(.vertical, 8)
                    .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
                    .contentShape(.rect)
            }
            .buttonStyle(.plain)
            .foregroundStyle(configuration.role == .destructive ? Color.red : Color.primary)
        }
    }
    #endif

    private var artwork: some View {
        Cover(album: song.album, radius: 16, pixelSize: 600)
            .shadow(color: .black.opacity(0.3), radius: 20, y: 12)
            .gesture(
                DragGesture(minimumDistance: 24).onEnded { value in
                    if value.translation.height > 70 && abs(value.translation.width) < value.translation.height {
                        dismiss()
                    }
                }
            )
    }

    private func controls(compact: Bool) -> some View {
        VStack(spacing: compact ? 10 : 16) {
            HStack(spacing: 12) {
                VStack(alignment: .leading, spacing: 3) {
                    MarqueeText(
                        text: song.title,
                        font: .title2.bold(),
                        alignment: .leading,
                        reducedMotionLineLimit: 2,
                        spacing: 36,
                        initialPause: 1.8,
                        pointsPerSecond: 32
                    )

                    Button {
                        panel = .artist(name: song.artist, fallbackAlbum: music.resolveAlbum(for: song))
                    } label: {
                        HStack(spacing: 4) {
                            ViewThatFits(in: .horizontal) {
                                Text(song.artist).font(.body).fixedSize()
                                MarqueeText(
                                    text: song.artist,
                                    font: .body,
                                    alignment: .leading,
                                    spacing: 30,
                                    initialPause: 2.2,
                                    pointsPerSecond: 28
                                )
                            }
                            Image(systemName: "chevron.forward")
                                .font(.caption.bold())
                                .accessibilityHidden(true)
                        }
                        .frame(minHeight: 44, alignment: .topLeading)
                        .padding(.top, 3)
                        .foregroundStyle(playerStyle.ink.opacity(0.82))
                        .contentShape(.rect)
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("Artist: \(song.artist)")
                    .accessibilityHint("Opens artist view")

                    statusBadges
                }
                Spacer(minLength: 0)
                FavoriteButton(song: song, iconButton: true)
                    .font(.title2)
                    .labelStyle(.iconOnly)
                    .buttonStyle(.plain)
            }

            if let failure = music.playbackFailure {
                playbackErrorBanner(failure)
            }

            SeekBar()
            Transport(compact: compact, activeTint: playerStyle.ink)
            VolumeSlider()
                .foregroundStyle(playerStyle.ink.opacity(0.85))

            bottomActionBar
        }
    }

    private var compactLyricsFooter: some View {
        VStack(spacing: 8) {
            SeekBar()
            Transport(compact: true, activeTint: playerStyle.ink)
            VolumeSlider(compact: true)
            bottomActionBar
        }
    }

    private var bottomActionBar: some View {
        HStack(spacing: 6) {
            PlayerButton(
                title: showLyrics ? String(localized: "Hide Lyrics") : String(localized: "Lyrics"),
                symbol: showLyrics ? "quote.bubble.fill" : "quote.bubble",
                active: showLyrics,
                activeTint: playerStyle.ink,
                inactiveOpacity: 0.8
            ) { toggleLyrics() }
            .keyboardShortcut("l", modifiers: .command)
            Spacer(minLength: 4)
            OutputPicker()
            Spacer(minLength: 4)
            PlayerButton(title: String(localized: "Up Next"), symbol: "list.bullet") { panel = .queue }
        }
    }

    private func toggleLyrics() {
        withAnimation(reduceMotion ? nil : .easeInOut(duration: 0.25)) {
            showLyrics.toggle()
        }
    }

    @ViewBuilder
    private var statusBadges: some View {
        if case let .recovering(attempt, limit, _) = music.streamRecovery {
            Label("Reconnecting (\(attempt) of \(limit))", systemImage: "arrow.triangle.2.circlepath")
                .font(.caption.weight(.semibold))
        } else if music.engineState == .loading {
            HStack(spacing: 5) {
                ProgressView().controlSize(.mini).tint(playerStyle.ink)
                Text("Loading")
            }
            .font(.caption.weight(.semibold))
        } else if let report = music.currentDeliveryReport,
                  !report.verified || report.actualMethod == .transcoded || report.actualMethod == .unknown {
            Button {
                panel = .delivery
            } label: {
                Label(report.actualMethod.rawValue, systemImage: report.verified ? "waveform.path" : "exclamationmark.triangle.fill")
                    .font(.caption.weight(.semibold))
                    .frame(minHeight: 44)
                    .contentShape(.rect)
            }
            .buttonStyle(.plain)
        }
    }

    private func playbackErrorBanner(_ failure: PlaybackFailureInfo) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                Image(systemName: "exclamationmark.triangle.fill")
                    .foregroundStyle(.orange)
                    .accessibilityHidden(true)
                Text(failure.message)
                    .font(.footnote)
                    .foregroundStyle(playerStyle.ink)
                    .fixedSize(horizontal: false, vertical: true)
            }

            HStack(spacing: 8) {
                if failure.requiresAccountAttention {
                    Button("Retry") { music.retryCurrentPlayback() }
                        .buttonStyle(.bordered)
                    Button("Account") { panel = .account }
                        .buttonStyle(.borderedProminent)
                } else {
                    if let next = music.queue.upcoming.first {
                        Button("Next") { music.queue.jump(to: next.id) }
                            .buttonStyle(.bordered)
                    }
                    Button("Retry") { music.retryCurrentPlayback() }
                        .buttonStyle(.borderedProminent)
                }
            }
            .tint(Color.accentColor)
            .frame(maxWidth: .infinity, alignment: .trailing)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 9)
        .background(playerStyle.surface.opacity(0.65), in: .rect(cornerRadius: 12))
        .overlay {
            RoundedRectangle(cornerRadius: 12)
                .strokeBorder(.orange.opacity(0.55), lineWidth: 1)
        }
        .accessibilityElement(children: .contain)
    }
}

private struct OutputPicker: View {
    @Environment(MusicModel.self) private var music

    var body: some View {
        ViewThatFits(in: .horizontal) {
            HStack(spacing: 6) {
                Image(systemName: "airplayaudio")
                Text(music.currentOutputRoute)
            }
            .fixedSize(horizontal: true, vertical: false)
            Image(systemName: "airplayaudio")
        }
        .font(.subheadline.weight(.medium))
        .padding(.horizontal, 14)
        .padding(.vertical, 9)
        .frame(minWidth: 44, minHeight: 44)
        .accessibilityHidden(true)
        .overlay {
            SystemRoutePicker()
                .frame(height: 44)
                .accessibilityValue(music.currentOutputRoute)
        }
        .help(music.currentOutputRoute)
    }
}

#if os(iOS)
private struct SystemRoutePicker: UIViewRepresentable {
    func makeUIView(context: Context) -> AVRoutePickerView {
        let view = AVRoutePickerView()
        view.tintColor = .clear
        view.activeTintColor = .clear
        return view
    }
    func updateUIView(_ uiView: AVRoutePickerView, context: Context) {}
}
#else
private struct SystemRoutePicker: NSViewRepresentable {
    func makeNSView(context: Context) -> AVRoutePickerView {
        let view = AVRoutePickerView()
        view.isRoutePickerButtonBordered = false
        view.setRoutePickerButtonColor(.clear, for: .normal)
        return view
    }
    func updateNSView(_ nsView: AVRoutePickerView, context: Context) {}
}
#endif

#Preview {
    NowPlayingView().environment(MusicModel())
}
