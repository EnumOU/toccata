import SwiftUI
import ToccataCore

/// Supported stream cache budget choices presented in Settings and Offline cache controls.
enum OfflineStreamCacheLimitOption: Int64, CaseIterable, Identifiable {
    static let preferenceKey = "toccata.streamCache.maxBytes"

    static func makeStore() -> StreamCacheStore {
        let saved = UserDefaults.standard.integer(forKey: preferenceKey)
        let limit = OfflineStreamCacheLimitOption(rawValue: Int64(saved)) ?? .mb512
        return StreamCacheStore(configuration: .init(maxBytes: limit.rawValue))
    }

    case mb128 = 134_217_728
    case mb256 = 268_435_456
    case mb512 = 536_870_912
    case gb1 = 1_073_741_824
    case gb2 = 2_147_483_648

    var id: Int64 { rawValue }

    var label: String {
        switch self {
        case .mb128: "128 MB"
        case .mb256: "256 MB"
        case .mb512: "512 MB"
        case .gb1: "1 GB"
        case .gb2: "2 GB"
        }
    }

    static func nearest(to bytes: Int64) -> OfflineStreamCacheLimitOption {
        allCases.min { abs($0.rawValue - bytes) < abs($1.rawValue - bytes) } ?? .mb512
    }
}

/// Settings-ready section for inspecting, sizing, and clearing the separate on-disk stream cache
/// without deleting explicit downloads or persisted album/artist artwork.
struct OfflineStreamCacheControlsSection: View {
    let streamCache: StreamCacheStore
    let scope: AccountScope?
    var artworkStore: OfflineArtworkStore? = AlbumArtworkStore.shared.diskStore
    var downloadedSongCount: Int? = nil
    var onCleared: (() -> Void)? = nil

    var body: some View {
        OfflineStreamCacheControlsContent(
            streamCache: streamCache,
            scope: scope,
            artworkStore: artworkStore,
            downloadedSongCount: downloadedSongCount,
            onCleared: onCleared
        )
        .id(scope)
    }
}

private struct OfflineStreamCacheControlsContent: View {
    let streamCache: StreamCacheStore
    let scope: AccountScope?
    let artworkStore: OfflineArtworkStore?
    let downloadedSongCount: Int?
    let onCleared: (() -> Void)?

    @State private var stats: StreamCacheStats?
    @State private var artworkStats: OfflineArtworkStats?
    @State private var selectedLimit: OfflineStreamCacheLimitOption = .mb512
    @State private var applyingLimit = false
    @State private var isLoading = false
    @State private var isClearing = false
    @State private var showClearConfirmation = false
    @State private var statusMessage: String?

    var body: some View {
        Section {
            if let scope {
                LabeledContent("Cached Streams") {
                    if isLoading && stats == nil {
                        ProgressView()
                            .controlSize(.small)
                    } else if let stats {
                        Text(summaryText(for: stats))
                            .foregroundStyle(.secondary)
                            .monospacedDigit()
                    } else {
                        Text("Empty")
                            .foregroundStyle(.secondary)
                    }
                }

                if let artworkStats {
                    LabeledContent("Offline Artwork") {
                        Text(artworkSummaryText(for: artworkStats))
                            .foregroundStyle(.secondary)
                            .monospacedDigit()
                    }
                }

                if let downloadedSongCount {
                    LabeledContent("Saved Music") {
                        Text(BrowseMetadataFormatter.songCount(downloadedSongCount))
                            .foregroundStyle(.secondary)
                            .monospacedDigit()
                    }
                }

                Picker("Stream Cache Limit", selection: Binding(
                    get: { selectedLimit },
                    set: { newLimit in
                        guard !applyingLimit, newLimit != selectedLimit else { return }
                        applyingLimit = true
                        selectedLimit = newLimit
                        Task { await applyLimit(newLimit, scope: scope) }
                    }
                )) {
                    ForEach(OfflineStreamCacheLimitOption.allCases) { option in
                        Text(option.label).tag(option)
                    }
                }
                .disabled(applyingLimit || isLoading || isClearing)

                Button(role: .destructive) {
                    showClearConfirmation = true
                } label: {
                    HStack {
                        Label("Clear Stream Cache", systemImage: "trash")
                        if isClearing {
                            Spacer()
                            ProgressView()
                                .controlSize(.small)
                        }
                    }
                }
                .disabled(applyingLimit || isClearing || (stats?.isEmpty ?? true))
                .confirmationDialog(
                    "Clear Stream Cache?",
                    isPresented: $showClearConfirmation,
                    titleVisibility: .visible
                ) {
                    Button("Clear Stream Cache", role: .destructive) {
                        Task { await clearCache(for: scope) }
                    }
                    Button("Cancel", role: .cancel) {}
                } message: {
                    Text("Removes replaceable cached streams to free storage. Your explicit downloads and offline artwork are kept.")
                }

                if let statusMessage {
                    Text(statusMessage)
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                }
            } else {
                Text("Sign in to inspect and manage cached streams for your account.")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
            }
        } header: {
            Text("Stream Cache")
        } footer: {
            Text("Toccata can replay cached songs without streaming them again. Clearing the cache keeps your downloads and artwork.")
        }
        .task(id: scope) {
            await refreshStats()
        }
    }

    private func refreshStats() async {
        guard let scope else {
            stats = nil
            artworkStats = nil
            return
        }
        isLoading = true
        let currentStats = await streamCache.stats(for: scope)
        let currentArtwork = await artworkStore?.stats(for: scope)
        guard !Task.isCancelled else { return }
        stats = currentStats
        artworkStats = currentArtwork
        selectedLimit = OfflineStreamCacheLimitOption.nearest(to: currentStats.maxBytes)
        isLoading = false
    }

    private func applyLimit(_ option: OfflineStreamCacheLimitOption, scope: AccountScope) async {
        statusMessage = nil
        do {
            try await streamCache.setMaxBytes(option.rawValue, enforcingIn: [scope])
            UserDefaults.standard.set(option.rawValue, forKey: OfflineStreamCacheLimitOption.preferenceKey)
        } catch {
            statusMessage = String(localized: "Could not update stream cache limit.")
        }
        let current = await streamCache.stats(for: scope)
        selectedLimit = OfflineStreamCacheLimitOption.nearest(to: current.maxBytes)
        stats = current
        applyingLimit = false
    }

    private func clearCache(for scope: AccountScope) async {
        isClearing = true
        statusMessage = nil
        do {
            try await streamCache.clear(scope: scope)
            stats = await streamCache.stats(for: scope)
            if let artworkStore {
                artworkStats = await artworkStore.stats(for: scope)
            }
            statusMessage = String(localized: "Stream cache cleared. Your downloads and artwork are still available.")
            onCleared?()
        } catch {
            statusMessage = String(localized: "Could not clear stream cache.")
        }
        isClearing = false
    }

    private func summaryText(for stats: StreamCacheStats) -> String {
        guard !stats.isEmpty else { return String(localized: "Empty") }
        let formattedSize = Self.byteFormatter.string(fromByteCount: stats.totalBytes)
        let trackPart = stats.entryCount == 1 ? String(localized: "1 track") : String(localized: "\(stats.entryCount) tracks")
        return "\(formattedSize) · \(trackPart)"
    }

    private func artworkSummaryText(for stats: OfflineArtworkStats) -> String {
        guard stats.entryCount > 0 else { return String(localized: "None saved") }
        let formattedSize = Self.byteFormatter.string(fromByteCount: stats.totalBytes)
        let itemPart = stats.uniqueItemCount == 1 ? String(localized: "1 image") : String(localized: "\(stats.uniqueItemCount) images")
        return "\(formattedSize) · \(itemPart)"
    }

    private static let byteFormatter: ByteCountFormatter = {
        let formatter = ByteCountFormatter()
        formatter.allowedUnits = [.useKB, .useMB, .useGB]
        formatter.countStyle = .file
        return formatter
    }()
}

/// Standalone sheet or destination view presenting stream cache controls.
struct OfflineStreamCacheControlsView: View {
    @Environment(\.dismiss) private var dismiss

    let streamCache: StreamCacheStore
    let scope: AccountScope?
    var artworkStore: OfflineArtworkStore? = AlbumArtworkStore.shared.diskStore
    var downloadedSongCount: Int? = nil
    var showsDoneButton: Bool = false
    var onCleared: (() -> Void)? = nil

    var body: some View {
        Form {
            OfflineStreamCacheControlsSection(
                streamCache: streamCache,
                scope: scope,
                artworkStore: artworkStore,
                downloadedSongCount: downloadedSongCount,
                onCleared: onCleared
            )
        }
        #if os(macOS)
        .formStyle(.grouped)
        .frame(minWidth: 420, idealWidth: 460, minHeight: 320, idealHeight: 380)
        #endif
        .navigationTitle("Stream Cache")
        #if os(iOS)
        .navigationBarTitleDisplayMode(.inline)
        #endif
        .toolbar {
            if showsDoneButton {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") { dismiss() }
                }
            }
        }
    }
}
