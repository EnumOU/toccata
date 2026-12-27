import SwiftUI
import ToccataCore

struct QueueView: View {
    @Environment(MusicModel.self) private var music
    @Environment(\.dismiss) private var dismiss
    @State private var showHistory = false
    #if os(iOS)
    @State private var editMode = EditMode.inactive
    private var showsClear: Bool { editMode.isEditing }
    #else
    private var showsClear: Bool { true }
    #endif

    var body: some View {
        let history = music.queue.history
        let upcoming = music.queue.upcoming
        NavigationStack {
            List {
                if showHistory && !history.isEmpty {
                    Section("History") {
                        ForEach(history) { entry in
                            Button {
                                music.queue.jump(to: entry.id)
                            } label: {
                                row(for: entry.song)
                                    .opacity(0.75)
                                    .contentShape(.rect)
                            }
                            .buttonStyle(.plain)
                            .contextMenu {
                                Button("Play Now", systemImage: "play.fill") {
                                    music.queue.jump(to: entry.id)
                                }
                                Divider()
                                QueueActions(songs: [entry.song])
                                FavoriteButton(song: entry.song)
                                SongLibraryActions(song: entry.song)
                            }
                        }
                    }
                }

                if let current = music.queue.current {
                    Section("Now Playing") {
                        HStack(spacing: 8) {
                            row(for: current, isCurrent: true)
                            PlayButton(size: 19)
                        }
                        .contextMenu {
                            if music.queue.isAtEnd {
                                Button("Replay Queue", systemImage: "arrow.counterclockwise") {
                                    music.queue.replay()
                                }
                            } else {
                                Button(
                                    music.queue.isPlaying ? "Pause" : "Play",
                                    systemImage: music.queue.isPlaying ? "pause.fill" : "play.fill"
                                ) {
                                    music.queue.togglePlayback()
                                }
                            }
                            Divider()
                            QueueActions(songs: [current])
                            Button("Play Top Tracks Next", systemImage: "text.line.first.and.arrowtriangle.forward") {
                                music.enqueueArtistTopTracks(current.artist, next: true)
                            }
                            Button("Play Top Tracks Later", systemImage: "text.line.last.and.arrowtriangle.forward") {
                                music.enqueueArtistTopTracks(current.artist, next: false)
                            }
                            Divider()
                            FavoriteButton(song: current)
                            SongLibraryActions(song: current, current: true)
                        }
                    }
                }

                Section {
                    if upcoming.isEmpty {
                        HStack {
                            Text(music.queue.isAtEnd ? "End of queue" : "No more songs")
                                .foregroundStyle(.secondary)
                            Spacer()
                            if music.queue.isAtEnd {
                                Button("Replay Queue", systemImage: "arrow.counterclockwise") {
                                    music.queue.replay()
                                }
                                .buttonStyle(.bordered)
                                .controlSize(.small)
                            }
                        }
                    } else {
                        let firstUpcomingID = upcoming.first?.id
                        ForEach(upcoming) { entry in
                            HStack(spacing: 4) {
                                Button {
                                    music.queue.jump(to: entry.id)
                                } label: {
                                    row(for: entry.song).contentShape(.rect)
                                }
                                .buttonStyle(.plain)

                                #if os(macOS)
                                Button("Remove", systemImage: "minus.circle") {
                                    music.queue.remove(entry.id)
                                }
                                .foregroundStyle(.secondary)
                                .buttonStyle(.plain)
                                .labelStyle(.iconOnly)
                                .frame(width: 44, height: 44)
                                .accessibilityLabel("Remove \(entry.song.title) from queue")
                                #endif
                            }
                            .swipeActions(edge: .trailing, allowsFullSwipe: true) {
                                Button("Remove", systemImage: "trash", role: .destructive) {
                                    music.queue.remove(entry.id)
                                }
                            }
                            .contextMenu {
                                Button("Play Now", systemImage: "play.fill") {
                                    music.queue.jump(to: entry.id)
                                }
                                if entry.id != firstUpcomingID {
                                    Button("Move to Top", systemImage: "arrow.up.to.line") {
                                        music.queue.moveUpcoming(id: entry.id, toUpcomingOffset: 0)
                                    }
                                }
                                Divider()
                                QueueActions(songs: [entry.song])
                                FavoriteButton(song: entry.song)
                                SongLibraryActions(song: entry.song)
                                Divider()
                                Button("Remove from Queue", systemImage: "trash", role: .destructive) {
                                    music.queue.remove(entry.id)
                                }
                            }
                        }
                        .onMove { source, destination in
                            let base = upcoming.startIndex
                            let movingIDs = source.compactMap { offset -> PlaybackQueue.Entry.ID? in
                                guard offset >= 0, offset < upcoming.count else { return nil }
                                return upcoming[base + offset].id
                            }
                            let anchorID: PlaybackQueue.Entry.ID? = (destination >= 0 && destination < upcoming.count)
                                ? upcoming[base + destination].id
                                : nil
                            music.queue.moveUpcoming(ids: movingIDs, before: anchorID)
                        }
                        .onDelete { offsets in
                            let base = upcoming.startIndex
                            let ids = offsets.compactMap { offset -> PlaybackQueue.Entry.ID? in
                                guard offset >= 0, offset < upcoming.count else { return nil }
                                return upcoming[base + offset].id
                            }
                            music.queue.removeUpcoming(ids: ids)
                        }
                    }
                } header: {
                    HStack(spacing: 4) {
                        Text(BrowseMetadataFormatter.songCount(upcoming.count))
                        Spacer()
                        ShuffleButton(size: 14, activeTint: .accentColor)
                        RepeatButton(size: 14, activeTint: .accentColor)
                        if showsClear && !upcoming.isEmpty {
                            Button("Clear", role: .destructive) { music.clearUpcomingWithUndo() }
                                .buttonStyle(.borderless)
                                .padding(.leading, 4)
                        }
                    }
                    .textCase(nil)
                }
            }
            .listStyle(.plain)
            .navigationTitle("Up Next")
            #if os(iOS)
            .toolbarTitleDisplayMode(.inlineLarge)
            .environment(\.editMode, $editMode)
            .onChange(of: upcoming.isEmpty) { _, empty in
                if empty { editMode = .inactive }
            }
            #endif
            .toolbar {
                if !history.isEmpty {
                    ToolbarItem(placement: .automatic) {
                        Button {
                            showHistory.toggle()
                        } label: {
                            Label(
                                showHistory ? "Hide History" : "Show History",
                                systemImage: "clock.arrow.circlepath"
                            )
                        }
                        .tint(showHistory ? .accentColor : nil)
                    }
                }
                #if os(iOS)
                if !upcoming.isEmpty && !editMode.isEditing {
                    ToolbarItem {
                        Button("Edit") { withAnimation { editMode = .active } }
                    }
                }
                #endif
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") {
                        #if os(iOS)
                        if editMode.isEditing {
                            withAnimation { editMode = .inactive }
                            return
                        }
                        #endif
                        dismiss()
                    }
                }
            }
        }
        .galleryFeedback()
        .libraryEditingHost()
        #if os(macOS)
        .frame(width: 460, height: 540)
        #endif
    }

    private func row(for song: Song, isCurrent: Bool = false) -> some View {
        HStack(spacing: 12) {
            Cover(album: song.album, radius: 6, pixelSize: 160).frame(width: 44)
            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 6) {
                    if isCurrent {
                        PlayingIndicator(isPlaying: music.queue.isPlaying, size: 12)
                            .foregroundStyle(Color.accentColor)
                    }
                    Text(song.title)
                        .fontWeight(.medium)
                        .foregroundStyle(isCurrent ? Color.accentColor : .primary)
                }
                Text(song.artist)
                    .foregroundStyle(.secondary)
                    .font(.subheadline)
            }
            .lineLimit(1)
            Spacer(minLength: 4)
            Text(PlaybackTimeFormatter.format(song.duration))
                .font(.caption.monospacedDigit())
                .foregroundStyle(.secondary)
        }
    }
}
