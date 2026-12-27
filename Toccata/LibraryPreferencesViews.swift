import SwiftUI
import ToccataCore

// MARK: - Settings Form Section

/// Reusable SwiftUI `Form` component for device-only library visibility preferences,
/// Jellyfin multi-library toggles, and ignored track restoration.
///
/// Place directly inside Settings `Form` alongside `SettingsLibrarySyncSection`.
struct LibraryPreferencesSection: View {
    @Bindable var controller: LibraryPreferencesController

    var body: some View {
        displayPreferencesSection
        if controller.hasActiveSession || !controller.libraries.isEmpty {
            musicLibrariesSection
        }
    }

    private var displayPreferencesSection: some View {
        Section {
            Toggle("Hide Empty Playlists", isOn: $controller.hideEmptyPlaylists)
            Toggle("Hide Artists Without Albums", isOn: $controller.hideArtistsWithoutAlbums)

            NavigationLink {
                IgnoredTracksManagementView(controller: controller)
            } label: {
                LabeledContent("Ignored Tracks") {
                    Text(
                        controller.ignoredTracks.isEmpty
                            ? "None"
                            : "\(controller.ignoredTracks.count)"
                    )
                    .foregroundStyle(.secondary)
                }
            }

            if let errorMessage = controller.lastErrorMessage {
                HStack(alignment: .top, spacing: 8) {
                    Label(errorMessage, systemImage: "exclamationmark.triangle.fill")
                        .font(.caption)
                        .foregroundStyle(.orange)
                    Spacer(minLength: 8)
                    Button("Dismiss") {
                        controller.dismissError()
                    }
                    .font(.caption)
                }
            }
        } header: {
            Text("Library Preferences")
        } footer: {
            Text("These settings stay on this device for the current account and apply across browsing, Shuffle All, Instant Mix, and CarPlay.")
        }
    }

    private var musicLibrariesSection: some View {
        Section {
            if controller.libraries.isEmpty {
                if controller.isLoadingLibraries {
                    HStack(spacing: 10) {
                        ProgressView()
                        Text("Loading Jellyfin music libraries…")
                            .foregroundStyle(.secondary)
                    }
                } else {
                    Text("No Jellyfin music libraries discovered yet.")
                        .foregroundStyle(.secondary)
                }
            } else {
                ForEach(controller.libraries) { library in
                    Toggle(isOn: libraryToggleBinding(for: library.id)) {
                        VStack(alignment: .leading, spacing: 2) {
                            Text(library.name)
                            if let trackCount = controller.trackCount(for: library.id) {
                                Text("^[\(trackCount) song](inflect: true)")
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            }
                        }
                    }
                }

                if controller.allLibrariesDisabled {
                    VStack(alignment: .leading, spacing: 6) {
                        Label(
                            "All music libraries are currently disabled.",
                            systemImage: "exclamationmark.circle"
                        )
                        .font(.caption)
                        .foregroundStyle(.orange)

                        Button("Enable All Libraries") {
                            controller.enableAllLibraries()
                        }
                        .font(.subheadline)
                    }
                    .padding(.vertical, 2)
                }
            }

            if controller.isLoadingLibraries {
                if !controller.libraries.isEmpty {
                    HStack(spacing: 10) {
                        ProgressView()
                        Text("Refreshing music libraries…")
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                    }
                }
            } else {
                Button {
                    Task {
                        await controller.refreshMusicLibraries()
                    }
                } label: {
                    Label("Refresh Music Libraries", systemImage: "arrow.clockwise")
                }
                .disabled(!controller.hasActiveSession)
            }

            if let refreshError = controller.lastLibraryRefreshError {
                Label(refreshError, systemImage: "exclamationmark.triangle.fill")
                    .font(.caption)
                    .foregroundStyle(.orange)
            }
        } header: {
            Text("Music Libraries")
        } footer: {
            Text("Disable a Jellyfin music library to hide its tracks from browsing, Shuffle All, Instant Mix, and CarPlay without removing anything from your server.")
        }
    }

    private func libraryToggleBinding(for libraryID: String) -> Binding<Bool> {
        Binding(
            get: { controller.isLibraryEnabled(libraryID) },
            set: { controller.setLibrary(libraryID, enabled: $0) }
        )
    }
}

// MARK: - Ignored Tracks Management

/// Full management view for reviewing and restoring ignored tracks individually or all at once.
struct IgnoredTracksManagementView: View {
    let controller: LibraryPreferencesController

    @State private var searchText = ""
    @State private var showRestoreAllConfirmation = false

    private var filteredTracks: [IgnoredTrackRecord] {
        let query = searchText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !query.isEmpty else { return controller.ignoredTracks }
        return controller.ignoredTracks.filter { record in
            record.title.localizedStandardContains(query)
                || record.artist.localizedStandardContains(query)
                || record.albumTitle.localizedStandardContains(query)
        }
    }

    var body: some View {
        let tracks = filteredTracks
        List {
            ForEach(tracks) { record in
                HStack(spacing: 12) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(record.title)
                            .font(.body.weight(.medium))
                            .lineLimit(1)
                        Text(subtitle(for: record))
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    }
                    Spacer(minLength: 8)
                    Button("Restore") {
                        controller.restoreTrack(record.songID)
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                }
                .padding(.vertical, 2)
                .swipeActions(edge: .trailing, allowsFullSwipe: true) {
                    Button {
                        controller.restoreTrack(record.songID)
                    } label: {
                        Label("Restore", systemImage: "eye")
                    }
                    .tint(.accentColor)
                }
            }
        }
        .navigationTitle("Ignored Tracks")
        #if os(iOS)
        .navigationBarTitleDisplayMode(.inline)
        #endif
        .searchable(text: $searchText, prompt: "Filter ignored tracks")
        .overlay {
            if controller.ignoredTracks.isEmpty {
                ContentUnavailableView(
                    "No Ignored Tracks",
                    systemImage: "eye",
                    description: Text("Tracks you ignore are hidden from browsing, Shuffle All, Instant Mix, and CarPlay. Restore them here at any time.")
                )
            } else if tracks.isEmpty {
                ContentUnavailableView.search(text: searchText)
            }
        }
        .toolbar {
            if !controller.ignoredTracks.isEmpty {
                ToolbarItem {
                    Button("Restore All") {
                        showRestoreAllConfirmation = true
                    }
                }
            }
        }
        .confirmationDialog(
            "Restore All Ignored Tracks?",
            isPresented: $showRestoreAllConfirmation,
            titleVisibility: .visible
        ) {
            Button("Restore All (\(controller.ignoredTracks.count))") {
                controller.restoreAllIgnoredTracks()
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("All ignored tracks will reappear in browsing, Shuffle All, Instant Mix, and CarPlay.")
        }
    }

    private func subtitle(for record: IgnoredTrackRecord) -> String {
        let parts = [record.artist, record.albumTitle]
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
        return parts.joined(separator: " · ")
    }
}

// MARK: - Reusable Favorite & Ignore Controls

/// Reusable heart button for toolbars, detail headers, and rows across songs, albums, artists, and playlists.
struct FavoriteToggleButton: View {
    let isFavorite: Bool
    var isPending: Bool = false
    var itemLabel: String? = nil
    let action: () -> Void

    private var accessibilityTitle: String {
        if let itemLabel, !itemLabel.isEmpty {
            return isFavorite ? String(localized: "Remove \(itemLabel) from Favorites") : String(localized: "Favorite \(itemLabel)")
        }
        return isFavorite ? String(localized: "Remove from Favorites") : String(localized: "Favorite")
    }

    var body: some View {
        Button(action: action) {
            Image(systemName: isFavorite ? "heart.fill" : "heart")
                .foregroundStyle(isFavorite ? Color.accentColor : Color.secondary)
                .opacity(isPending ? 0.65 : 1.0)
        }
        .accessibilityLabel(accessibilityTitle)
        .accessibilityAddTraits(isFavorite ? .isSelected : [])
        .help(accessibilityTitle)
    }
}

/// Reusable context-menu or overflow-menu action for toggling favorite state on any Jellyfin item.
struct FavoriteMenuAction: View {
    let isFavorite: Bool
    var itemLabel: String? = nil
    let action: () -> Void

    private var title: String {
        if let itemLabel, !itemLabel.isEmpty {
            return isFavorite ? String(localized: "Unfavorite \(itemLabel)") : String(localized: "Favorite \(itemLabel)")
        }
        return isFavorite ? String(localized: "Remove from Favorites") : String(localized: "Favorite")
    }

    var body: some View {
        Button(action: action) {
            Label(title, systemImage: isFavorite ? "heart.slash" : "heart")
        }
    }
}

/// Reusable context-menu or overflow-menu action for ignoring or restoring a single track.
struct IgnoreTrackMenuAction: View {
    let isIgnored: Bool
    let action: () -> Void

    var body: some View {
        Button(role: isIgnored ? nil : .destructive, action: action) {
            Label(
                isIgnored ? "Restore Track" : "Ignore Track",
                systemImage: isIgnored ? "eye" : "eye.slash"
            )
        }
    }
}
