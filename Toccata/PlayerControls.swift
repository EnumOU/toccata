import SwiftUI
import ToccataCore

struct PlayerButton: View {
    let title: String
    let symbol: String
    var size: CGFloat = 20
    var active = false
    var activeTint: Color? = nil
    var inactiveOpacity: Double = 1.0
    var helpText: String? = nil
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            Image(systemName: symbol)
                .font(.system(size: size, weight: .semibold))
                .foregroundStyle(active ? (activeTint ?? .primary) : .primary.opacity(inactiveOpacity))
                .contentTransition(.symbolEffect(.replace))
                .frame(width: max(44, size + 12), height: max(44, size + 12))
                .background(
                    active ? (activeTint ?? Color.primary).opacity(0.22) : .clear,
                    in: .rect(cornerRadius: 13)
                )
                .contentShape(.rect)
        }
        .buttonStyle(.plain)
        .accessibilityLabel(title)
        .help(helpText ?? title)
    }
}

private struct CurrentSongButton: View {
    @Environment(MusicModel.self) private var music
    @Environment(GalleryWindowSession.self) private var windowSession: GalleryWindowSession?
    let showPlayer: () -> Void
    var onShowQueue: (() -> Void)? = nil
    var size: CGFloat = 38
    var showArtist = true

    private var isBuffering: Bool {
        music.engineState == .loading
    }

    private var accessibilityStatus: String {
        if let error = music.playbackErrorMessage {
            return String(localized: "Playback error: \(error)")
        }
        if isBuffering {
            return String(localized: "Loading")
        }
        return music.queue.isPlaying ? String(localized: "Playing") : String(localized: "Paused")
    }

    var body: some View {
        if let song = music.queue.current {
            button(for: song)
        }
    }

    private func button(for song: Song) -> some View {
        Button(action: showPlayer) {
            HStack(spacing: 10) {
                Cover(album: song.album, radius: 7, pixelSize: 160)
                    .frame(width: size, height: size)
                    .overlay {
                        if isBuffering {
                            RoundedRectangle(cornerRadius: 7)
                                .fill(.black.opacity(0.35))
                            ProgressView()
                                .controlSize(.small)
                                .tint(.white)
                        } else if music.playbackErrorMessage != nil {
                            RoundedRectangle(cornerRadius: 7)
                                .fill(.black.opacity(0.42))
                            Image(systemName: "exclamationmark.triangle.fill")
                                .font(.caption.bold())
                                .foregroundStyle(.orange)
                        }
                    }

                VStack(alignment: .leading, spacing: 1) {
                    MarqueeText(
                        text: song.title,
                        font: .subheadline.weight(.semibold),
                        alignment: .leading,
                        spacing: 28,
                        initialPause: 2.0,
                        pointsPerSecond: 28
                    )
                    if showArtist {
                        if let errorMessage = music.playbackErrorMessage {
                            Text(errorMessage)
                                .font(.caption)
                                .foregroundStyle(.orange)
                                .lineLimit(1)
                        } else {
                            MarqueeText(
                                text: song.artist,
                                font: .caption,
                                alignment: .leading,
                                spacing: 28,
                                initialPause: 2.4,
                                pointsPerSecond: 26
                            )
                            .foregroundStyle(.secondary)
                        }
                    }
                }
                Spacer(minLength: 0)
            }
            .frame(minHeight: 44)
            .contentShape(.rect)
        }
        .buttonStyle(.plain)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Now Playing, \(song.title) by \(song.artist)")
        .accessibilityValue(accessibilityStatus)
        .accessibilityHint("Opens full player")
        .help(music.playbackErrorMessage ?? String(localized: "Open Now Playing"))
        .contextMenu {
            Button(music.queue.isPlaying ? "Pause" : "Play", systemImage: music.queue.isPlaying ? "pause.fill" : "play.fill") {
                music.queue.togglePlayback()
            }
            Button("Previous", systemImage: "backward.fill") { music.queue.previous() }
            Button("Next", systemImage: "forward.fill") { music.queue.next() }
            Divider()
            Button(music.queue.isShuffled ? "Turn Shuffle Off" : "Shuffle", systemImage: "shuffle") {
                music.queue.toggleShuffle()
            }
            Button(repeatMenuTitle, systemImage: music.queue.repeatMode == .one ? "repeat.1" : "repeat") {
                music.cycleRepeat()
            }
            Divider()
            if let onShowQueue {
                Button("Show Queue", systemImage: "list.bullet", action: onShowQueue)
            } else if let windowSession {
                Button("Show Queue", systemImage: "list.bullet") {
                    windowSession.toggleQueue()
                }
            }
            FavoriteButton(song: song)
            QueueActions(songs: [song])
            if let windowSession {
                let resolvedAlbum = music.resolveAlbum(for: song)
                Divider()
                Button("Track Info", systemImage: "info.circle") {
                    windowSession.inspectSong(song)
                }
                Button("Go to Album", systemImage: "square.stack") {
                    windowSession.openAlbum(resolvedAlbum)
                }
                Button("Go to Artist", systemImage: "music.mic") {
                    windowSession.openArtist(song.artist, fallbackAlbum: resolvedAlbum)
                }
            }
        }
    }

    private var repeatMenuTitle: String {
        String(localized: "Repeat: \(music.queue.repeatMode.galleryLabel) (Switch to \(music.queue.repeatMode.galleryNextLabel))")
    }
}

struct MiniPlayer: View {
    @Environment(MusicModel.self) private var music
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    let showPlayer: () -> Void
    #if os(iOS)
    @Environment(\.tabViewBottomAccessoryPlacement) private var accessoryPlacement
    #endif

    private var isInlineAccessory: Bool {
        #if os(iOS)
        return accessoryPlacement == .inline
        #else
        return false
        #endif
    }

    var body: some View {
        // A tab accessory has one row of space even when the bar is expanded.
        HStack(spacing: 0) {
            CurrentSongButton(
                showPlayer: showPlayer,
                size: isInlineAccessory ? 32 : 36,
                showArtist: !isInlineAccessory && dynamicTypeSize <= .xLarge
            )
            .frame(maxWidth: .infinity, alignment: .leading)
            if isInlineAccessory {
                PlayButton(size: 19)
            } else {
                PlayButton(size: 21)
                PlayerButton(title: String(localized: "Next"), symbol: "forward.fill", size: 19) {
                    music.queue.next()
                }
            }
        }
        .padding(.horizontal, 10)
    }
}

struct PlayerBar: View {
    @Environment(MusicModel.self) private var music
    let showPlayer: () -> Void
    let showQueue: () -> Void

    private var queueHelpText: String {
        #if os(macOS)
        String(localized: "Up Next (⌥⌘U)")
        #else
        String(localized: "Up Next")
        #endif
    }

    var body: some View {
        ViewThatFits(in: .horizontal) {
            // Wide iPad / native Mac bar with full synchronized controls.
            HStack(spacing: 14) {
                CurrentSongButton(showPlayer: showPlayer, onShowQueue: showQueue, size: 46)
                    .frame(minWidth: 160, maxWidth: 250)

                HStack(spacing: 0) {
                    ShuffleButton(size: 15, activeTint: .accentColor)
                    PlayerButton(title: String(localized: "Previous"), symbol: "backward.fill", size: 17) {
                        music.queue.previous()
                    }
                    PlayButton(size: 23)
                    PlayerButton(title: String(localized: "Next"), symbol: "forward.fill", size: 17) {
                        music.queue.next()
                    }
                    RepeatButton(size: 15, activeTint: .accentColor)
                }

                SeekBar(layout: .inline)
                    .frame(minWidth: 180)

                HStack(spacing: 2) {
                    if let errorMessage = music.playbackErrorMessage {
                        PlayerButton(title: String(localized: "Playback Error"), symbol: "exclamationmark.triangle.fill", size: 16, active: true, activeTint: .orange, action: showPlayer)
                            .help(errorMessage)
                    }
                    if let song = music.queue.current {
                        FavoriteButton(song: song, iconButton: true)
                            .labelStyle(.iconOnly)
                            .buttonStyle(.plain)
                            .font(.title3)
                    }
                    VolumeSlider(compact: true)
                        .frame(width: 148)
                    PlayerButton(title: String(localized: "Up Next"), symbol: "list.bullet", size: 18, helpText: queueHelpText, action: showQueue)
                }
            }

            // Medium iPad portrait / narrower Mac window with popover volume.
            HStack(spacing: 12) {
                CurrentSongButton(showPlayer: showPlayer, onShowQueue: showQueue, size: 44)
                    .frame(minWidth: 140, maxWidth: 220)

                HStack(spacing: 0) {
                    PlayerButton(title: String(localized: "Previous"), symbol: "backward.fill", size: 16) {
                        music.queue.previous()
                    }
                    PlayButton(size: 22)
                    PlayerButton(title: String(localized: "Next"), symbol: "forward.fill", size: 16) {
                        music.queue.next()
                    }
                }

                SeekBar(layout: .inline)
                    .frame(minWidth: 140)

                HStack(spacing: 0) {
                    if let errorMessage = music.playbackErrorMessage {
                        PlayerButton(title: String(localized: "Playback Error"), symbol: "exclamationmark.triangle.fill", size: 15, active: true, activeTint: .orange, action: showPlayer)
                            .help(errorMessage)
                    }
                    ShuffleButton(size: 15, activeTint: .accentColor)
                    RepeatButton(size: 15, activeTint: .accentColor)
                    VolumePopoverButton()
                    PlayerButton(title: String(localized: "Up Next"), symbol: "list.bullet", size: 17, helpText: queueHelpText, action: showQueue)
                }
            }

            // Narrow split-screen fallback.
            HStack(spacing: 0) {
                MiniPlayer(showPlayer: showPlayer)
                PlayerButton(title: String(localized: "Up Next"), symbol: "list.bullet", helpText: queueHelpText, action: showQueue)
            }
        }
        .padding(.horizontal, 18)
        .padding(.vertical, 8)
        .background(.bar)
        .overlay(alignment: .top) { Divider() }
    }
}

struct PlayButton: View {
    @Environment(MusicModel.self) private var music
    let size: CGFloat

    private var label: String {
        if music.queue.isPlaying { return String(localized: "Pause") }
        return music.queue.isAtEnd ? String(localized: "Replay") : String(localized: "Play")
    }

    var body: some View {
        let playing = music.queue.isPlaying
        PlayerButton(title: label, symbol: playing ? "pause.fill" : "play.fill", size: size) {
            music.queue.togglePlayback()
        }
    }
}

struct ShuffleButton: View {
    @Environment(MusicModel.self) private var music
    var size: CGFloat = 18
    var activeTint: Color? = nil

    var body: some View {
        PlayerButton(
            title: String(localized: "Shuffle"),
            symbol: "shuffle",
            size: size,
            active: music.queue.isShuffled,
            activeTint: activeTint,
            inactiveOpacity: 0.72
        ) {
            music.queue.toggleShuffle()
        }
        .accessibilityValue(music.queue.isShuffled ? "On" : "Off")
        .accessibilityHint("Toggles shuffle for upcoming songs")
    }
}

struct RepeatButton: View {
    @Environment(MusicModel.self) private var music
    var size: CGFloat = 18
    var activeTint: Color? = nil

    var body: some View {
        PlayerButton(
            title: String(localized: "Repeat"),
            symbol: music.queue.repeatMode == .one ? "repeat.1" : "repeat",
            size: size,
            active: music.queue.repeatMode != .off,
            activeTint: activeTint,
            inactiveOpacity: 0.72,
            helpText: String(localized: "Repeat: \(music.queue.repeatMode.galleryLabel)")
        ) {
            music.cycleRepeat()
        }
        .accessibilityValue(music.queue.repeatMode.galleryLabel)
        .accessibilityHint("Switches repeat to \(music.queue.repeatMode.galleryNextLabel)")
    }
}

struct SeekBar: View {
    enum Layout {
        case compact, inline, full
    }

    @Environment(MusicModel.self) private var music
    var layout: Layout = .full

    var body: some View {
        if let entryID = music.queue.currentEntry?.id {
            PlaybackPositionSlider(entryID: entryID, layout: layout)
                .id(entryID)
        }
    }
}

private struct PlaybackPositionSlider: View {
    @Environment(MusicModel.self) private var music
    @State private var pendingSeek: GalleryPlaybackSeek?
    @State private var isEditing = false
    let entryID: PlaybackQueue.Entry.ID
    let layout: SeekBar.Layout

    var body: some View {
        let duration = music.playbackDuration
        let canSeek = duration.isFinite && duration > 0
        let displayed = pendingSeek?.position ?? music.playbackPosition
        let elapsed = Text(PlaybackTimeFormatter.format(displayed)).accessibilityHidden(true)
        let remaining = Text(PlaybackTimeFormatter.formatRemaining(elapsed: displayed, duration: duration))
            .accessibilityHidden(true)
        let slider = Slider(
            value: Binding(
                get: { pendingSeek?.position ?? music.playbackPosition },
                set: { position in
                    guard entryID == music.queue.currentEntry?.id else { return }
                    pendingSeek = GalleryPlaybackSeek(entryID: entryID, position: position, duration: duration)
                }
            ),
            in: 0...(canSeek ? duration : 1),
            onEditingChanged: { editing in
                isEditing = editing
                if !editing { commitSeek() }
            }
        )
        .disabled(!canSeek)
        .sliderThumbVisibility(.hidden)
        .accessibilityLabel("Playback position")
        .accessibilityValue(
            Text("\(PlaybackTimeFormatter.spoken(displayed)) of \(PlaybackTimeFormatter.spoken(duration))")
        )

        Group {
            switch layout {
            case .compact:
                slider.controlSize(.mini)
            case .inline:
                HStack(spacing: 8) {
                    elapsed
                    slider
                    remaining
                }
            case .full:
                VStack(spacing: 2) {
                    slider
                    HStack {
                        elapsed
                        Spacer()
                        remaining
                    }
                }
            }
        }
        .font(.caption.monospacedDigit())
        .foregroundStyle(.secondary)
        // Keyboard and accessibility adjustments can update the binding without an edit callback.
        .task(id: isEditing ? nil : pendingSeek) { [pendingSeek, isEditing] in
            guard let pendingSeek, !isEditing else { return }
            await Task.yield()
            guard !Task.isCancelled, !self.isEditing, self.pendingSeek == pendingSeek else { return }
            commitSeek()
        }
        .onDisappear {
            if !isEditing { commitSeek() }
        }
    }

    private func commitSeek() {
        let target = pendingSeek?.target(in: music.queue, duration: music.playbackDuration)
        pendingSeek = nil
        if let target {
            music.queue.seek(to: target)
        }
    }
}

extension EnvironmentValues {
    @Entry var lastAudibleGalleryVolume: Binding<Double> = .constant(0.65)
}

struct VolumeSlider: View {
    @Environment(MusicModel.self) private var music
    @Environment(\.lastAudibleGalleryVolume) private var lastAudibleVolume
    var compact = false

    private var buttonSize: CGFloat {
        #if os(iOS)
        44
        #else
        30
        #endif
    }

    private var lowSymbol: String {
        if music.volume == 0 {
            return "speaker.slash.fill"
        }
        if compact {
            if music.volume < 0.34 { return "speaker.wave.1.fill" }
            if music.volume < 0.67 { return "speaker.wave.2.fill" }
            return "speaker.wave.3.fill"
        }
        return "speaker.fill"
    }

    var body: some View {
        @Bindable var music = music
        let percentage = Int((music.volume * 100).rounded())

        HStack(spacing: compact ? 6 : 12) {
            Button {
                toggleMute()
            } label: {
                Image(systemName: lowSymbol)
                    .contentTransition(.symbolEffect(.replace))
                    .frame(width: buttonSize, height: buttonSize)
                    .contentShape(.rect)
            }
            .buttonStyle(.plain)
            .accessibilityLabel(music.volume == 0 ? "Unmute" : "Mute")
            .help(music.volume == 0 ? "Unmute" : "Mute")

            Slider(value: $music.volume, in: 0...1)
                .sliderThumbVisibility(.hidden)
                .accessibilityLabel("Playback volume")
                .accessibilityValue("\(percentage) percent")

            if !compact {
                Button {
                    music.volume = 1.0
                } label: {
                    Image(systemName: "speaker.wave.3.fill")
                        .frame(width: buttonSize, height: buttonSize)
                        .contentShape(.rect)
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Maximum Volume")
                .help("Maximum Volume")
            }
        }
        .font(.footnote.weight(.semibold))
    }

    private func toggleMute() {
        if music.volume == 0 {
            music.volume = lastAudibleVolume.wrappedValue
        } else {
            lastAudibleVolume.wrappedValue = music.volume
            music.volume = 0
        }
    }
}

struct VolumePopoverButton: View {
    @Environment(MusicModel.self) private var music
    @State private var showPopover = false

    private var symbol: String {
        if music.volume == 0 { return "speaker.slash.fill" }
        if music.volume < 0.34 { return "speaker.wave.1.fill" }
        if music.volume < 0.67 { return "speaker.wave.2.fill" }
        return "speaker.wave.3.fill"
    }

    var body: some View {
        PlayerButton(title: String(localized: "Playback Volume"), symbol: symbol, size: 16) {
            showPopover.toggle()
        }
        .accessibilityValue("\(Int((music.volume * 100).rounded())) percent")
        .popover(isPresented: $showPopover, arrowEdge: .bottom) {
            VolumeSlider()
                .frame(width: 240)
                .padding(.horizontal, 14)
                .padding(.vertical, 10)
        }
    }
}

struct Transport: View {
    @Environment(MusicModel.self) private var music
    var compact = false
    var activeTint: Color? = nil

    var body: some View {
        HStack(spacing: 0) {
            ShuffleButton(size: 18, activeTint: activeTint)
            Spacer(minLength: 0)
            PlayerButton(title: String(localized: "Previous"), symbol: "backward.fill", size: compact ? 25 : 31) {
                music.queue.previous()
            }
            Spacer(minLength: 0)
            PlayButton(size: compact ? 35 : 44)
            Spacer(minLength: 0)
            PlayerButton(title: String(localized: "Next"), symbol: "forward.fill", size: compact ? 25 : 31) {
                music.queue.next()
            }
            Spacer(minLength: 0)
            RepeatButton(size: 18, activeTint: activeTint)
        }
    }
}
