import SwiftUI
import ToccataCore

struct ArtistView: View {
    @Environment(MusicModel.self) private var music
    let artist: String
    var fallbackAlbum: Album?

    // Keep library observation here. Queue ticks and local UI state invalidate
    // only the content below, leaving the selection and ranking intact.
    var body: some View {
        let selection = ArtistDetailSelection(
            artist: artist, library: music.library, fallbackAlbum: fallbackAlbum,
            eligibleSongIDs: music.eligibleSongIDs
        )
        ArtistDetailContent(
            artist: artist, albums: selection.albums, allSongs: selection.songs,
            topSongs: BrowseEngine.topTracks(
                forArtist: artist, in: selection.songs, metadata: music.browseMetadata
            ),
            model: music.artistPresentation(for: artist, albums: selection.albums, songs: selection.songs)
        )
        .modifier(DetailPlaybackModifier())
    }
}

private struct ArtistDetailContent: View {
    @Environment(\.detailCurrentSong) private var currentSong
    @Environment(\.detailIsPlaying) private var isPlaying
    @Environment(MusicModel.self) private var music
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var artworkPalette: AlbumArtworkColorPalette?
    @State private var inspectedSong: Song?

    let artist: String
    let albums: [Album]
    let allSongs: [Song]
    let topSongs: [Song]
    let model: ArtistPresentation

    private var isCurrentArtist: Bool {
        NowPlayingMatcher.isCurrentArtist(artist, queueCurrent: currentSong)
    }

    private var currentArtistAccessibilityValue: String {
        guard isCurrentArtist else { return "" }
        return isPlaying ? String(localized: "Now playing") : String(localized: "Current artist, paused")
    }

    var body: some View {
        List {
            if !albums.isEmpty || !allSongs.isEmpty {
                headerSection(model)
                    .listRowSeparator(.hidden)
                    .listRowInsets(EdgeInsets())
                    .listRowBackground(Color.clear)

                if let description = model.description {
                    Section("About") {
                        ExpandableDescriptionView(text: description)
                            .padding(.vertical, 4)
                            .listRowSeparator(.hidden)
                    }
                }

                if !albums.isEmpty {
                    Section("Albums") {
                        ScrollView(.horizontal) {
                            LazyHStack(alignment: .top, spacing: 14) {
                                ForEach(albums) { album in
                                    AlbumTile(album: album)
                                        .frame(width: 152)
                                }
                            }
                            .padding(.vertical, 4)
                        }
                        .scrollIndicators(.hidden)
                        .contentMargins(.horizontal, 20, for: .scrollContent)
                        .listRowInsets(EdgeInsets(top: 4, leading: 0, bottom: 12, trailing: 0))
                        .listRowSeparator(.hidden)
                    }
                }

                if !topSongs.isEmpty {
                    Section {
                        SongRows(
                            songs: topSongs,
                            playbackSource: .artist(artist),
                            onShowInfo: { inspectedSong = $0 }
                        )
                        if allSongs.count > topSongs.count {
                            NavigationLink {
                                BrowseSongsView(
                                    title: "\(artist) · Songs",
                                    songs: allSongs,
                                    source: .artist(artist),
                                    enableTrackSearch: true
                                )
                            } label: {
                                Text("See All \(allSongs.count) Songs")
                                    .foregroundStyle(Color.accentColor)
                                    .font(.subheadline.weight(.semibold))
                            }
                        }
                    } header: {
                        Text(allSongs.count > topSongs.count ? "Top Songs" : "Songs")
                    }
                }
            }
        }
        .listStyle(.plain)
        .navigationTitle(artist)
        .sheet(item: $inspectedSong) { song in
            TrackInfoSheet(song: song)
        }
        #if os(iOS)
        .navigationBarTitleDisplayMode(.inline)
        #endif
        .overlay {
            if albums.isEmpty && allSongs.isEmpty {
                ContentUnavailableView(
                    "No music for \(artist)",
                    systemImage: "music.mic",
                    description: Text("Sync your Jellyfin library to browse this artist's albums and songs.")
                )
            }
        }
        .toolbar {
            if !allSongs.isEmpty {
                ToolbarItem {
                    Menu("Artist Actions", systemImage: "ellipsis") {
                        ArtistActions(artist: artist, songs: allSongs, albums: albums)
                    }
                }
            }
        }
    }

    private func headerSection(_ model: ArtistPresentation) -> some View {
        let leadAlbum = albums.first ?? allSongs.first?.album
        return VStack(spacing: 14) {
            ArtistHeaderArtwork(
                presentation: model,
                leadAlbum: leadAlbum,
                onPaletteLoaded: { palette in
                    withAnimation(reduceMotion ? nil : .easeInOut(duration: 0.3)) {
                        artworkPalette = palette
                    }
                }
            )
            .shadow(color: .black.opacity(0.16), radius: 12, y: 6)
            .overlay(alignment: .bottomTrailing) {
                if isCurrentArtist {
                    PlayingIndicator(isPlaying: isPlaying, size: 13)
                        .foregroundStyle(.white)
                        .padding(7)
                        .background(Color.accentColor, in: .circle)
                        .shadow(color: .black.opacity(0.22), radius: 4, y: 2)
                }
            }

            VStack(spacing: 4) {
                Text(artist)
                    .font(.title2.bold())
                    .accessibilityValue(currentArtistAccessibilityValue)
                    .multilineTextAlignment(.center)
                Text(model.summaryLine)
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
                MetadataGenresLine(genres: model.genres)
                    .padding(.top, 2)
            }

            BrowsePlayShuffleHeader(
                songCount: allSongs.count,
                onPlay: { music.play(allSongs, source: .artist(artist)) },
                onShuffle: { music.play(allSongs, shuffled: true, source: .artist(artist)) },
                shuffleAlbums: ShuffleAlbumsButton(albums: albums, source: .artist(artist))
            )
            .frame(maxWidth: 420)

            ViewThatFits(in: .horizontal) {
                HStack(spacing: 12) { queueButtons }
                VStack(spacing: 10) { queueButtons }
            }
            .playbackActionStyle()
            .frame(maxWidth: 420)
        }
        .padding(.horizontal, 20)
        .padding(.top, 18)
        .padding(.bottom, 18)
        .frame(maxWidth: .infinity)
        .background {
            MusicDetailHeaderBackdrop(palette: artworkPalette, fallback: model.fallbackArtwork)
        }
    }

    @ViewBuilder private var queueButtons: some View {
        Button {
            music.enqueueArtistTopTracks(artist, next: true)
        } label: {
            Label("Top Tracks Next", systemImage: "text.line.first.and.arrowtriangle.forward")
                .frame(maxWidth: .infinity)
        }

        Button {
            music.enqueueArtistTopTracks(artist, next: false)
        } label: {
            Label("Top Tracks Later", systemImage: "text.line.last.and.arrowtriangle.forward")
                .frame(maxWidth: .infinity)
        }
    }
}

struct ArtistActions: View {
    @Environment(MusicModel.self) private var music
    let artist: String
    let songs: [Song]
    let albums: [Album]

    var body: some View {
        ArtistFavoriteAction(artist: artist)
        Button("Play Artist", systemImage: "play.fill") {
            music.play(songs, source: .artist(artist))
        }
        Button("Shuffle Artist", systemImage: "shuffle") {
            music.play(songs, shuffled: true, source: .artist(artist))
        }
        ShuffleAlbumsButton(albums: albums, source: .artist(artist))
        Divider()
        Button("Play Top Tracks Next", systemImage: "text.line.first.and.arrowtriangle.forward") {
            music.enqueueArtistTopTracks(artist, next: true)
        }
        Button("Play Top Tracks Later", systemImage: "text.line.last.and.arrowtriangle.forward") {
            music.enqueueArtistTopTracks(artist, next: false)
        }
        Divider()
        QueueActions(songs: songs)
    }
}
