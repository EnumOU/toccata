import SwiftUI
import ToccataCore

// MARK: - Primary Transfer Queue & Downloaded Storage Management View

struct DownloadManifestUnavailableView: View {
    let controller: DownloadTransferController
    let recoveryID: UUID
    @State private var confirmReset = false
    @State private var working = false

    var body: some View {
        ContentUnavailableView {
            Label("Downloads", systemImage: "exclamationmark.triangle")
        } description: {
            Text("Downloads are paused because the download list could not be read. Your files have been kept.")
            if let message = controller.statusErrorMessage {
                Text(message)
            }
        } actions: {
            Button("Retry") { recover() }
            Button("Delete All Downloads", role: .destructive) { confirmReset = true }
        }
        .disabled(working)
        .confirmationDialog("Delete All Downloads?", isPresented: $confirmReset, titleVisibility: .visible) {
            Button("Delete All Downloads", role: .destructive) { recover(discardConfirmed: true) }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("If the list is still unreadable, this removes all downloads and pending transfers for this account from this device. You can download the music again.")
        }
    }

    private func recover(discardConfirmed: Bool = false) {
        working = true
        Task {
            await controller.recoverManifest(recoveryID, discardConfirmed: discardConfirmed)
            working = false
        }
    }
}

/// Lists active, queued, waiting, failed, and completed offline downloads with live progress,
/// sizes, individual cancellation/retry/removal, and confirmation-gated delete-all.
struct DownloadTransferView: View {
    let controller: DownloadTransferController
    @State private var showDeleteAllConfirmation = false

    var body: some View {
        Group {
            if let id = controller.manifestRecoveryID {
                DownloadManifestUnavailableView(controller: controller, recoveryID: id)
                    .id(id)
            } else if !controller.hasDownloadsOrTransfers {
                ContentUnavailableView(
                    "No Downloads",
                    systemImage: "arrow.down.circle",
                    description: Text(controller.statusErrorMessage ?? String(localized: "Download songs, albums, or playlists to listen offline at your preferred download quality."))
                )
            } else {
                List {
                    summarySection
                    if controller.hasPendingTransfers {
                        pendingTransfersSection
                    }
                    if controller.hasFailedTransfers {
                        failedTransfersSection
                    }
                    if !controller.downloads.isEmpty {
                        completedDownloadsSection
                    }
                    dangerZoneSection
                }
                #if os(iOS)
                .listStyle(.insetGrouped)
                #else
                .listStyle(.inset)
                #endif
            }
        }
        .navigationTitle("Transfers")
        .toolbar {
            if controller.hasFailedTransfers {
                ToolbarItem(placement: .automatic) {
                    Button {
                        Task { await controller.retryAllFailed() }
                    } label: {
                        Label("Retry Failed", systemImage: "arrow.clockwise")
                    }
                }
            }
            if controller.hasDownloadsOrTransfers {
                ToolbarItem(placement: .automatic) {
                    Button(role: .destructive) {
                        showDeleteAllConfirmation = true
                    } label: {
                        Label("Delete All", systemImage: "trash")
                    }
                }
            }
        }
        .confirmationDialog(
            "Delete All Downloads?",
            isPresented: $showDeleteAllConfirmation,
            titleVisibility: .visible
        ) {
            Button("Delete All Downloads", role: .destructive) {
                Task { await controller.removeAllDownloads(confirmed: true) }
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text(deleteAllMessage)
        }
    }

    private var deleteAllMessage: String {
        let count = controller.completedCount
        let pending = controller.pendingCount
        let tracks = count == 1 ? String(localized: "one downloaded track") : String(localized: "\(count) downloaded tracks")
        let transfers = pending == 1 ? String(localized: "one pending transfer") : String(localized: "\(pending) pending transfers")
        if count == 0 { return String(localized: "This will cancel and clear all pending and failed transfers.") }
        let size = controller.formattedTotalDownloadedSize
        if pending == 0 {
            return String(localized: "This will remove \(tracks) (\(size)) from this device.")
        }
        return String(localized: "This will cancel \(transfers) and remove \(tracks) (\(size)) from this device.")
    }

    private var summarySection: some View {
        Section {
            HStack(spacing: 16) {
                VStack(alignment: .leading, spacing: 2) {
                    Text("Downloaded")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    Text("^[\(controller.completedCount) track](inflect: true)")
                        .font(.headline.monospacedDigit())
                }
                Spacer()
                VStack(alignment: .trailing, spacing: 2) {
                    Text("Storage Used")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    Text(controller.formattedTotalDownloadedSize)
                        .font(.headline.monospacedDigit())
                }
            }
            .padding(.vertical, 2)

            if controller.hasPendingTransfers {
                VStack(alignment: .leading, spacing: 6) {
                    HStack {
                        let isWaiting = controller.waitingForConnectionCount == controller.pendingCount
                        Text(isWaiting ? "Waiting for Connection" : "Transfer Queue")
                            .font(.subheadline.weight(.medium))
                        Spacer()
                        Text("^[\(controller.pendingCount) pending](inflect: true)")
                            .font(.caption.monospacedDigit())
                            .foregroundStyle(.secondary)
                    }

                    if let progress = controller.overallPendingProgress {
                        ProgressView(value: progress, total: 1.0)
                            .progressViewStyle(.linear)
                            .tint(Color.accentColor)
                    } else if controller.activeCount > 0 {
                        ProgressView()
                            .progressViewStyle(.linear)
                            .tint(Color.accentColor)
                    }

                    HStack {
                        if let expected = controller.totalPendingExpectedBytes, expected > 0 {
                            Text("\(DownloadTransferController.formatProgressBytes(controller.totalPendingBytesReceived)) of \(DownloadTransferController.formatByteCount(expected))")
                                .font(.caption.monospacedDigit())
                                .foregroundStyle(.secondary)
                        } else if controller.totalPendingBytesReceived > 0 {
                            Text("\(DownloadTransferController.formatProgressBytes(controller.totalPendingBytesReceived)) received")
                                .font(.caption.monospacedDigit())
                                .foregroundStyle(.secondary)
                        }
                        Spacer()
                    }
                }
                .padding(.vertical, 2)
            }

            #if os(iOS)
            if controller.hasAttachedSession && controller.pendingCount > 0 {
                Text("Keep Toccata open while downloading. Transfers may pause when the app is in the background.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            #endif
            if !controller.hasAttachedSession && controller.pendingCount > 0 {
                Label(
                    "Offline mode: completed downloads remain playable. Pending transfers will resume automatically when your server reconnects.",
                    systemImage: "wifi.slash"
                )
                .font(.caption)
                .foregroundStyle(.secondary)
            }

            if let errorMessage = controller.statusErrorMessage {
                Label(errorMessage, systemImage: "exclamationmark.triangle.fill")
                    .font(.caption)
                    .foregroundStyle(.orange)
            }
        } header: {
            Text("Summary")
        }
    }

    private var pendingTransfersSection: some View {
        Section {
            ForEach(controller.pendingTransfers) { transfer in
                DownloadTransferRow(
                    transfer: transfer,
                    onCancel: { Task { await controller.cancelTransfer(itemID: transfer.id) } },
                    onRetry: { Task { await controller.retryTransfer(itemID: transfer.id) } }
                )
            }
        } header: {
            HStack {
                Text("Queue (\(controller.pendingCount))")
                Spacer()
                if controller.hasAttachedSession && controller.waitingForConnectionCount > 0 {
                    Button("Resume Waiting") {
                        Task { await controller.resumePendingTransfers() }
                    }
                    .font(.caption.weight(.medium))
                    .textCase(nil)
                }
                if controller.pendingCount > 1 {
                    Button("Cancel All", role: .destructive) {
                        Task { await controller.cancelAllTransfers() }
                    }
                    .font(.caption.weight(.medium))
                    .textCase(nil)
                }
            }
        }
    }

    private var failedTransfersSection: some View {
        Section {
            ForEach(controller.failedTransfers) { transfer in
                DownloadTransferRow(
                    transfer: transfer,
                    onCancel: { Task { await controller.cancelTransfer(itemID: transfer.id) } },
                    onRetry: { Task { await controller.retryTransfer(itemID: transfer.id) } }
                )
            }
        } header: {
            HStack {
                Text("Failed (\(controller.failedCount))")
                Spacer()
                Button("Retry All") {
                    Task { await controller.retryAllFailed() }
                }
                .font(.caption.weight(.medium))
                .textCase(nil)
                .disabled(!controller.hasAttachedSession)
            }
        }
    }

    private var completedDownloadsSection: some View {
        Section {
            ForEach(controller.downloads) { record in
                DownloadedTrackRow(record: record) {
                    Task { await controller.removeDownload(itemID: record.id) }
                }
                .swipeActions(edge: .trailing, allowsFullSwipe: true) {
                    Button("Remove", systemImage: "trash", role: .destructive) {
                        Task { await controller.removeDownload(itemID: record.id) }
                    }
                }
            }
        } header: {
            Text("Downloaded Tracks (\(controller.completedCount))")
        }
    }

    private var dangerZoneSection: some View {
        Section {
            Button(role: .destructive) {
                showDeleteAllConfirmation = true
            } label: {
                Label("Delete All Downloads", systemImage: "trash")
            }
        }
    }
}

// MARK: - Transfer & Completed Track Rows

private struct DownloadTransferRow: View {
    let transfer: DownloadTransferRecord
    let onCancel: () -> Void
    let onRetry: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(alignment: .top, spacing: 10) {
                VStack(alignment: .leading, spacing: 2) {
                    Text(transfer.track.title)
                        .font(.body.weight(.medium))
                        .lineLimit(1)
                    Text("\(transfer.track.artist) · \(transfer.track.albumTitle)")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }

                Spacer(minLength: 8)

                HStack(spacing: 8) {
                    if transfer.state == .failed {
                        Button(action: onRetry) {
                            Image(systemName: "arrow.clockwise.circle.fill")
                                .font(.title3)
                                .foregroundStyle(Color.accentColor)
                        }
                        .buttonStyle(.plain)
                        .help("Retry download")
                        .accessibilityLabel("Retry \(transfer.track.title)")
                    }

                    Button(role: .destructive, action: onCancel) {
                        Image(systemName: "xmark.circle.fill")
                            .font(.title3)
                            .foregroundStyle(.secondary)
                    }
                    .buttonStyle(.plain)
                    .help("Cancel download")
                    .accessibilityLabel("Cancel \(transfer.track.title)")
                }
            }

            if transfer.state == .downloading || transfer.state == .validating {
                if let fraction = transfer.fractionCompleted {
                    ProgressView(value: fraction, total: 1.0)
                        .progressViewStyle(.linear)
                        .tint(Color.accentColor)
                } else {
                    ProgressView()
                        .progressViewStyle(.linear)
                        .tint(Color.accentColor)
                }
            }

            HStack(spacing: 6) {
                Text(statusDetail)
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(transfer.state == .failed ? .orange : .secondary)
                Spacer()
                Text(transfer.requestedQuality.shortTitle)
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            }

            if transfer.state == .failed, let failure = transfer.failure {
                Text(failure.message)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                if let suggestion = failure.recoverySuggestion {
                    Text(suggestion)
                        .font(.caption2)
                        .foregroundStyle(.tertiary)
                }
            }
        }
        .padding(.vertical, 3)
    }

    private var statusDetail: String {
        switch transfer.state {
        case .queued:
            return String(localized: "Queued")
        case .waitingForConnection:
            if transfer.bytesReceived > 0, let expected = transfer.expectedBytes {
                return String(localized: "Waiting for connection · \(DownloadTransferController.formatProgressBytes(transfer.bytesReceived)) / \(DownloadTransferController.formatByteCount(expected))")
            }
            return String(localized: "Waiting for connection")
        case .downloading:
            if let expected = transfer.expectedBytes, expected > 0 {
                let percent = Int(((transfer.fractionCompleted ?? 0) * 100).rounded())
                return "\(DownloadTransferController.formatProgressBytes(transfer.bytesReceived)) / \(DownloadTransferController.formatByteCount(expected)) (\(percent)%)"
            }
            if transfer.bytesReceived > 0 {
                return String(localized: "Downloading · \(DownloadTransferController.formatProgressBytes(transfer.bytesReceived))")
            }
            return String(localized: "Starting download…")
        case .validating:
            return String(localized: "Validating audio file…")
        case .failed:
            return String(localized: "Download failed")
        }
    }
}

private struct DownloadedTrackRow: View {
    let record: DownloadedTrackRecord
    let onRemove: () -> Void

    var body: some View {
        HStack(spacing: 12) {
            Image(systemName: "arrow.down.circle.fill")
                .foregroundStyle(Color.accentColor)
                .font(.title3)

            VStack(alignment: .leading, spacing: 2) {
                Text(record.track.title)
                    .font(.body)
                    .lineLimit(1)
                Text("\(record.track.artist) · \(record.track.albumTitle)")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                Text("\(record.formatSummary) · \(DownloadTransferController.formatByteCount(record.fileSizeBytes))")
                    .font(.caption2.monospacedDigit())
                    .foregroundStyle(.tertiary)
                    .lineLimit(1)
            }

            Spacer(minLength: 8)

            Button(role: .destructive, action: onRemove) {
                Image(systemName: "trash")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
            }
            .buttonStyle(.plain)
            .help("Remove downloaded track")
            .accessibilityLabel("Remove \(record.track.title)")
        }
        .padding(.vertical, 2)
    }
}

// MARK: - Reusable Controls for Song, Album & Playlist Menus / Headers

/// Reusable SwiftUI action button for downloading, cancelling, retrying, or removing a track, album, or playlist.
struct DownloadTransferActionButton: View {
    let controller: DownloadTransferController
    let tracks: [JellyfinTrack]
    let itemLabel: String

    init(
        controller: DownloadTransferController,
        track: JellyfinTrack,
        itemLabel: String = String(localized: "Track")
    ) {
        self.controller = controller
        self.tracks = [track]
        self.itemLabel = itemLabel
    }

    init(
        controller: DownloadTransferController,
        tracks: [JellyfinTrack],
        itemLabel: String = String(localized: "Album")
    ) {
        self.controller = controller
        self.tracks = tracks
        self.itemLabel = itemLabel
    }

    var body: some View {
        let status = controller.status(for: tracks)
        switch status {
        case .notDownloaded:
            Button("Download \(itemLabel)", systemImage: "arrow.down.circle") {
                controller.enqueueTracks(tracks)
            }
            .disabled(tracks.isEmpty || controller.activeScope == nil)

        case let .downloading(completedCount, totalCount, _, _, _):
            let title = totalCount > 1
                ? String(localized: "Cancel \(itemLabel) Download (\(completedCount)/\(totalCount))")
                : String(localized: "Cancel \(itemLabel) Download")
            Button(title, systemImage: "xmark.circle", role: .destructive) {
                Task { await controller.cancelTransfers(itemIDs: tracks.map(\.id)) }
            }

            if completedCount > 0 { removeButton }

        case let .partiallyDownloaded(completedCount, totalCount):
            let remaining = max(1, totalCount - completedCount)
            Button("Download Remaining (\(remaining))", systemImage: "arrow.down.circle") {
                controller.enqueueTracks(tracks)
            }

            removeButton

        case let .failed(_, completedCount, _):
            Button("Retry \(itemLabel) Download", systemImage: "arrow.clockwise.circle") {
                controller.enqueueTracks(tracks)
            }
            if completedCount > 0 { removeButton }

        case .downloaded:
            removeButton
        }
    }

    private var removeButton: some View {
        Button("Remove \(itemLabel) Download", systemImage: "checkmark.circle.fill", role: .destructive) {
            Task { await controller.removeDownloads(for: tracks, cancelPending: true) }
        }
    }
}

// MARK: - Settings Section (Independent Download Quality & Storage Management)

/// Reusable Settings `Section` for configuring independent download quality, inspecting download
/// storage/queue status, opening `DownloadTransferView`, and deleting all downloads with confirmation.
struct SettingsDownloadsSection: View {
    @Bindable var controller: DownloadTransferController
    @State private var showDeleteAllConfirmation = false

    var body: some View {
        Section {
            if controller.downloadQuality != .maximum {
                Picker("Transcode Format", selection: $controller.preferredTranscodeCodec) {
                    ForEach(TranscodeAudioCodec.allCases) { codec in
                        Text(codec.displayName).tag(codec)
                    }
                }
            }

            LabeledContent("Downloaded Tracks", value: "\(controller.completedCount)")
            LabeledContent("Storage Used", value: controller.formattedTotalDownloadedSize)
            if controller.pendingCount > 0 || controller.failedCount > 0 {
                LabeledContent("Transfer Queue") {
                    Text(queueStatusLabel)
                        .foregroundStyle(controller.failedCount > 0 ? .orange : .secondary)
                }
            }

            NavigationLink {
                DownloadTransferView(controller: controller)
            } label: {
                Label("Manage Downloads & Transfers", systemImage: "arrow.down.circle")
            }

            if controller.hasDownloadsOrTransfers {
                Button(role: .destructive) {
                    showDeleteAllConfirmation = true
                } label: {
                    Label("Delete All Downloads", systemImage: "trash")
                }
            }
        } header: {
            Text("Downloads")
        }
        .confirmationDialog(
            "Delete All Downloads?",
            isPresented: $showDeleteAllConfirmation,
            titleVisibility: .visible
        ) {
            Button("Delete All Downloads", role: .destructive) {
                Task { await controller.removeAllDownloads(confirmed: true) }
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("This will remove all downloaded audio files (\(controller.formattedTotalDownloadedSize)) and cancel any pending transfers for this account.")
        }
    }

    private var queueStatusLabel: String {
        var parts: [String] = []
        if controller.pendingCount > 0 {
            parts.append("\(controller.pendingCount) pending")
        }
        if controller.failedCount > 0 {
            parts.append("\(controller.failedCount) failed")
        }
        return parts.joined(separator: " · ")
    }
}
