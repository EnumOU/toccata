import SwiftUI
import ToccataCore

// MARK: - Home Controls

/// Keep the refresh control in place during automatic updates on Mac.
struct HomeLibrarySyncButton: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    let controller: LibrarySyncController

    var body: some View {
        if controller.isSyncing {
            Menu {
                Text(controller.statusSummary)
                Button("Cancel Sync", systemImage: "xmark.circle") {
                    controller.cancelSync()
                }
                .help("Cancel library sync")
            } label: {
                Label("Syncing Library", systemImage: "arrow.trianglehead.2.clockwise.rotate.90")
                    .symbolEffect(.rotate, options: .repeating, isActive: !reduceMotion)
            }
            .menuIndicator(.hidden)
            .help(controller.statusSummary)
            .accessibilityValue(controller.statusSummary)
        } else {
            Button {
                Task {
                    await controller.refresh(trigger: .manualHome)
                }
            } label: {
                Label(
                    "Refresh Library",
                    systemImage: controller.hasSyncFailures
                        ? "exclamationmark.arrow.trianglehead.2.clockwise.rotate.90"
                        : "arrow.clockwise"
                )
            }
            .disabled(!controller.hasActiveSession)
            .help(controller.hasActiveSession ? "Sync Jellyfin library" : "Connect to Jellyfin to sync")
        }
    }
}

/// Reserve space on Home for imports, Home refreshes and actionable failures.
struct HomeLibrarySyncBanner: View {
    let controller: LibrarySyncController

    var body: some View {
        if controller.showsHomeProgress {
            activeSyncCard
        } else if !controller.isSyncing && controller.hasSyncFailures {
            failureCard
        }
    }

    private var activeSyncCard: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .firstTextBaseline) {
                Label(
                    controller.activeTrigger == .initial || controller.progress?.isInitialSync == true
                        ? "Importing Library" : "Syncing Library",
                    systemImage: "arrow.trianglehead.2.clockwise.rotate.90"
                )
                .font(.subheadline.weight(.semibold))
                Spacer()
                Button("Cancel") {
                    controller.cancelSync()
                }
                .font(.subheadline.weight(.medium))
            }

            ProgressView(value: controller.progressFraction)
                .progressViewStyle(.linear)

            HStack(spacing: 8) {
                Text(controller.statusSummary)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                Spacer()
                if controller.isKeepingScreenAwake {
                    Label("Screen awake", systemImage: "sun.max")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                }
            }
        }
        .padding(14)
        .background(.regularMaterial, in: .rect(cornerRadius: 16))
        .overlay {
            RoundedRectangle(cornerRadius: 16)
                .strokeBorder(.primary.opacity(0.08), lineWidth: 0.5)
        }
    }

    private var failureCard: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .firstTextBaseline) {
                Label("Library Sync Incomplete", systemImage: "exclamationmark.triangle.fill")
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(.orange)
                Spacer()
                Button("Dismiss") {
                    controller.dismissFailures()
                }
                .font(.caption)
            }

            ForEach(controller.failures) { failure in
                Text(failure.message)
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            if controller.collectionRefreshFailed {
                Text("Couldn’t refresh album collections. Previously saved collections are still available.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            HStack {
                Button("Retry Failed") {
                    Task {
                        await controller.retryFailedTypes(trigger: .manualHome)
                    }
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.small)

                Button("Full Refresh") {
                    Task {
                        await controller.refresh(trigger: .manualHome)
                    }
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
            }
        }
        .padding(14)
        .background(.regularMaterial, in: .rect(cornerRadius: 16))
        .overlay {
            RoundedRectangle(cornerRadius: 16)
                .strokeBorder(.orange.opacity(0.35), lineWidth: 0.75)
        }
    }
}

extension View {
    /// Adds pull-to-refresh library sync support when an active Jellyfin session exists.
    func librarySyncRefreshable(controller: LibrarySyncController) -> some View {
        refreshable {
            guard controller.hasActiveSession else { return }
            await controller.refresh(trigger: .manualHome)
        }
    }
}

// MARK: - Settings Controls

/// Reusable Settings `Section` providing manual refresh, startup sync toggle,
/// background refresh toggle, live progress, cached counts, and per-type status/errors.
struct SettingsLibrarySyncSection: View {
    @Bindable var controller: LibrarySyncController

    var body: some View {
        Section {
            LabeledContent("Sync Status", value: controller.statusSummary)

            if controller.hasLocalLibrary {
                let counts = controller.counts
                LabeledContent("Local Library") {
                    Text("^[\(counts.tracks) songs](inflect: true) · ^[\(counts.albums) albums](inflect: true) · ^[\(counts.artists) artists](inflect: true) · ^[\(counts.playlists) playlists](inflect: true)")
                }
            }

            if controller.isSyncing {
                VStack(alignment: .leading, spacing: 6) {
                    ProgressView(value: controller.progressFraction)
                        .progressViewStyle(.linear)
                    if controller.isKeepingScreenAwake {
                        Text("Screen kept awake")
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                    }
                }
                .padding(.vertical, 2)

                Button("Cancel Sync", role: .destructive) {
                    controller.cancelSync()
                }
            } else {
                Button {
                    Task {
                        await controller.refresh(trigger: .manualSettings)
                    }
                } label: {
                    Label("Sync Library Now", systemImage: "arrow.clockwise")
                }
                .disabled(!controller.hasActiveSession)

                if controller.hasSyncFailures {
                    Button {
                        Task {
                            await controller.retryFailedTypes(trigger: .manualSettings)
                        }
                    } label: {
                        Label("Retry Failed Types", systemImage: "arrow.trianglehead.2.clockwise")
                    }
                    .disabled(!controller.hasActiveSession)
                }
            }

            Toggle(isOn: $controller.syncOnStartup) {
                Text("Sync on Startup")
                Text("Refreshes quietly if your library hasn’t synced successfully in the last hour.")
            }
            Toggle("Background Refresh", isOn: $controller.backgroundRefreshEnabled)

            if !controller.typeMetadata.isEmpty || !controller.failures.isEmpty {
                DisclosureGroup("Item Type Details") {
                    ForEach(LibrarySyncItemType.allCases) { itemType in
                        typeDetailRow(for: itemType)
                    }
                }
            }

            if let storageError = controller.storageErrorMessage {
                Label(storageError, systemImage: "externaldrive.badge.exclamationmark")
                    .font(.caption)
                    .foregroundStyle(.orange)
            }
        } header: {
            Text("Library Sync")
        } footer: {
            Text("If a sync stops early, your saved library stays available. Retry to pick up server changes.")
        }
    }

    @ViewBuilder
    private func typeDetailRow(for itemType: LibrarySyncItemType) -> some View {
        let activeFailure = controller.failures.first(where: { $0.itemType == itemType })
        let metadata = controller.typeMetadata[itemType]

        VStack(alignment: .leading, spacing: 3) {
            HStack {
                Text(itemType.displayName)
                    .font(.subheadline.weight(.medium))
                Spacer()
                if let failure = activeFailure {
                    Label("Failed", systemImage: "exclamationmark.triangle.fill")
                        .font(.caption)
                        .foregroundStyle(.orange)
                        .accessibilityLabel("\(itemType.displayName) failed: \(failure.message)")
                } else if let completedAt = metadata?.lastCompletedAt {
                    Text("\(metadata?.lastItemCount ?? 0) · \(completedAt.formatted(date: .omitted, time: .shortened))")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                } else {
                    Text("Not synced")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }

            if let message = activeFailure?.message ?? metadata?.lastErrorMessage {
                Text(message)
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
        .padding(.vertical, 2)
    }
}
