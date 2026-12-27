import SwiftUI
import ToccataCore
import UniformTypeIdentifiers

/// Build only when the share service requests the payload.
private struct DiagnosticShare: Transferable {
    let store: DiagnosticLogStore
    let context: DiagnosticEnvironmentContext
    let options: DiagnosticExportOptions
    let json: Bool

    static var transferRepresentation: some TransferRepresentation {
        DataRepresentation(exportedContentType: .utf8PlainText) { item in
            let report = item.store.exportReport(context: item.context, options: item.options)
            return Data((item.json ? report.jsonString : report.plainText).utf8)
        }
    }
}

/// Exportable plain-text or JSON document containing strictly redacted Toccata diagnostics.
struct DiagnosticLogDocument: FileDocument {
    static let readableContentTypes: [UTType] = [.plainText, .json]

    let content: String

    init(report: RedactedDiagnosticReport, asJSON: Bool = false) {
        self.content = asJSON ? report.jsonString : report.plainText
    }

    init(configuration: ReadConfiguration) throws {
        if let data = configuration.file.regularFileContents,
           let text = String(data: data, encoding: .utf8) {
            self.content = DiagnosticRedactor.redactFreeTextForSafety(text)
        } else {
            self.content = ""
        }
    }

    func fileWrapper(configuration: WriteConfiguration) throws -> FileWrapper {
        let safeText = DiagnosticRedactor.redactFreeTextForSafety(content)
        return FileWrapper(regularFileWithContents: Data(safeText.utf8))
    }
}

/// Keep presentations on the diagnostics form even when its support rows are offscreen.
struct DiagnosticsSection: View {
    @Environment(MusicModel.self) private var music
    @Bindable var model: DiagnosticsModel

    @State private var exportFormat: ExportFormat = .plainText
    @State private var isExporting = false
    @State private var showClearLogsConfirmation = false

    enum ExportFormat: String, CaseIterable, Identifiable {
        case plainText = "Plain Text"
        case json = "JSON"

        var id: Self { self }
        var contentType: UTType { self == .json ? .json : .plainText }
    }

    var body: some View {
        Form {
            Section {
                LabeledContent("App Version", value: model.environmentContext.appVersion.value)
                LabeledContent("Build Number", value: model.environmentContext.buildNumber.value)
            }
            Section { LabeledContent("Audio Route", value: music.currentOutputRoute) }
            syncIssuesSection
            redactedLogsSection
            supportAndReleaseNotesSection
            #if os(macOS)
            EnumSupportSections(directDownload: MacAppUpdates.controller != nil)
            #endif
        }
        .sheet(item: $model.reviewAccount) { action in
            NavigationStack {
                AccountSettings(guidance: action.guidance)
                .formStyle(.grouped)
                .navigationTitle(action.title)
                .toolbar {
                    ToolbarItem(placement: .confirmationAction) {
                        Button("Done") { model.reviewAccount = nil }
                    }
                }
            }
            #if os(macOS)
            .frame(minWidth: 480, minHeight: 450)
            #endif
        }
        .modifier(DiagnosticExporter(model: model, format: exportFormat, presented: $isExporting))
        .confirmationDialog(
            "Clear Diagnostic Logs?",
            isPresented: $showClearLogsConfirmation,
            titleVisibility: .visible
        ) {
            Button("Clear Logs", role: .destructive) {
                model.clearLogs()
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("This removes buffered redacted diagnostic events from this device.")
        }
    }

    // MARK: - Sync Errors & Corrective Actions

    @ViewBuilder
    private var syncIssuesSection: some View {
        Section {
            if model.activeSyncErrors.isEmpty {
                Label("No sync errors", systemImage: "checkmark.circle")
                    .foregroundStyle(.secondary)
            } else {
                ForEach(model.activeSyncErrors) { error in
                    SyncDiagnosticErrorRow(
                        error: error,
                        isRetrying: model.isRetryingSync,
                        onAction: { action in
                            if action == .exportDiagnostics {
                                isExporting = true
                            } else {
                                Task { await model.performCorrectiveAction(action, for: error) }
                            }
                        }
                    )
                }
            }

            if let notice = model.statusNotice {
                Text(notice)
                    .font(.footnote)
                    .foregroundStyle(.secondary)
            }
        } header: {
            Text("Sync Diagnostics")
        } footer: {
            Text("Sync errors preserve previously synchronized library data and exclude private addresses or credentials.")
        }
    }

    // MARK: - Optional Redacted Logs & User-Controlled Export

    @ViewBuilder
    private var redactedLogsSection: some View {
        Section {
            Toggle("Record Redacted Logs", isOn: $model.isLoggingEnabled)

            NavigationLink {
                DiagnosticLogViewer(
                    model: model,
                    format: exportFormat
                )
            } label: {
                LabeledContent("Recorded Events", value: "\(model.events.count)")
            }

            Picker("Export Format", selection: $exportFormat) {
                ForEach(ExportFormat.allCases) { format in
                    Text(LocalizedStringKey(format.rawValue)).tag(format)
                }
            }

            Button("Export Redacted Logs…", systemImage: "square.and.arrow.up") {
                isExporting = true
            }

            let shareReport = DiagnosticShare(
                store: model.logStore,
                context: model.environmentContext,
                options: DiagnosticExportOptions(
                    includeEventLogs: model.isLoggingEnabled || !model.events.isEmpty,
                    includeActiveSyncErrors: true
                ),
                json: exportFormat == .json
            )
            ShareLink(
                item: shareReport,
                subject: Text("Toccata Redacted Diagnostics"),
                preview: SharePreview("Toccata Redacted Diagnostics")
            ) {
                Label("Share Redacted Logs", systemImage: "square.and.arrow.up.on.square")
            }

            Button("Copy Redacted Logs", systemImage: "doc.on.doc") {
                let report = model.makeExportReport()
                let text = exportFormat == .json ? report.jsonString : report.plainText
                model.copyToPasteboard(text, notice: String(localized: "Copied redacted diagnostics to clipboard."))
            }

            Button("Clear Logs", systemImage: "trash", role: .destructive) {
                showClearLogsConfirmation = true
            }
            .disabled(model.events.isEmpty)
        } header: {
            Text("Diagnostics & Logs")
        } footer: {
            Text("Optional logs store only allow-listed event codes, HTTP statuses, and sanitized versions. Passwords, access tokens, private server URLs, usernames, and signing material are never recorded.")
        }
    }

    // MARK: - Support Email & Release Notes

    @ViewBuilder
    private var supportAndReleaseNotesSection: some View {
        Section {
            Toggle("Include Redacted Logs in Support Email", isOn: $model.includeLogsInSupportEmail)

            NavigationLink {
                SupportEmailDraftView(model: model)
                    .id(model.accountActivityGeneration)
            } label: {
                Label("Draft Support Email", systemImage: "envelope")
            }
            if let address = model.configuration.supportEmailAddress {
                LabeledContent("Support Address", value: address)
                    .font(.footnote)
                    .foregroundStyle(.secondary)
            }

            Link(destination: model.configuration.releaseNotesURL) {
                Label("Release Notes", systemImage: "arrow.up.right.square")
            }
        } header: {
            Text("Support & Release Notes")
        } footer: {
            if model.configuration.supportEmailAddress == nil {
                Text("Review the draft and choose a recipient in your mail app.")
            } else {
                Text("Preview the draft before opening it in your mail app.")
            }
        }
    }
}

private struct DiagnosticExporter: ViewModifier {
    let model: DiagnosticsModel
    let format: DiagnosticsSection.ExportFormat
    @Binding var presented: Bool
    @State private var exportDocument: DiagnosticLogDocument?
    @State private var exportFilename = ""
    @State private var isExporting = false

    func body(content: Content) -> some View {
        content
            .onChange(of: presented) {
                guard presented else { return }
                presented = false
                let report = model.makeExportReport()
                exportDocument = DiagnosticLogDocument(report: report, asJSON: format == .json)
                exportFilename = format == .json ? report.suggestedJSONFilename : report.suggestedTextFilename
                isExporting = true
            }
            .fileExporter(
                isPresented: $isExporting,
                document: exportDocument,
                contentType: format.contentType,
                defaultFilename: exportFilename
            ) { result in
                exportDocument = nil
                switch result {
                case .success:
                    model.statusNotice = String(localized: "Exported redacted diagnostics.")
                case let .failure(error):
                    if (error as NSError).code != NSUserCancelledError {
                        model.statusNotice = String(localized: "Could not save diagnostics file. Use Share or Copy instead.")
                    }
                }
            }
            .onChange(of: model.accountActivityGeneration) {
                isExporting = false
                exportDocument = nil
            }
    }
}

/// Compact inline banner for displaying the latest sync error in Home or Library screens.
struct SyncErrorBannerView: View {
    let errors: [SyncDiagnosticError]
    var isRetrying: Bool = false
    var onAction: (_ action: SyncCorrectiveAction, _ error: SyncDiagnosticError) -> Void

    var body: some View {
        if let latest = errors.first {
            VStack(alignment: .leading, spacing: 8) {
                HStack(alignment: .top, spacing: 10) {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .foregroundStyle(.orange)
                        .accessibilityHidden(true)
                    VStack(alignment: .leading, spacing: 3) {
                        Text(latest.title)
                            .font(.subheadline.weight(.semibold))
                        Text(latest.summary)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                        if errors.count > 1 {
                            Text("+\(errors.count - 1) additional sync issue(s)")
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                        }
                    }
                    Spacer(minLength: 0)
                }

                let executable = latest.correctiveActions.filter(\.isExecutable).prefix(2)
                if !executable.isEmpty {
                    HStack(spacing: 8) {
                        ForEach(Array(executable)) { action in
                            Button {
                                onAction(action, latest)
                            } label: {
                                Label(action.title, systemImage: action.systemImage)
                                    .font(.caption.weight(.medium))
                            }
                            .buttonStyle(.bordered)
                            .controlSize(.small)
                            .disabled(isRetrying && (action == .retrySync || action == .retryFailedItemTypes))
                        }
                    }
                }
            }
            .padding(12)
            .background(.regularMaterial, in: .rect(cornerRadius: 12))
            .accessibilityElement(children: .contain)
        }
    }
}

// MARK: - Supporting Views

private struct SyncDiagnosticErrorRow: View {
    let error: SyncDiagnosticError
    let isRetrying: Bool
    let onAction: (SyncCorrectiveAction) -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                Image(systemName: "exclamationmark.triangle.fill")
                    .foregroundStyle(.orange)
                    .accessibilityHidden(true)
                Text(error.title)
                    .font(.subheadline.weight(.semibold))
                Spacer(minLength: 0)
                Text(error.timestamp, style: .time)
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            }

            Text(error.summary)
                .font(.footnote)
                .foregroundStyle(.secondary)

            let executableActions = error.correctiveActions.filter(\.isExecutable)
            if !executableActions.isEmpty {
                HStack(spacing: 8) {
                    ForEach(executableActions) { action in
                        Button {
                            onAction(action)
                        } label: {
                            Label(action.title, systemImage: action.systemImage)
                                .font(.caption.weight(.medium))
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                        .disabled(isRetrying && (action == .retrySync || action == .retryFailedItemTypes))
                    }
                }
            }

            let guidanceActions = error.correctiveActions.filter { !$0.isExecutable }
            ForEach(guidanceActions) { action in
                Label(action.guidance, systemImage: action.systemImage)
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
        .padding(.vertical, 4)
    }
}

private struct DiagnosticLogViewer: View {
    @Bindable var model: DiagnosticsModel
    let format: DiagnosticsSection.ExportFormat
    @State private var isExporting = false

    var body: some View {
        List {
            if model.events.isEmpty {
                ContentUnavailableView(
                    "No Diagnostic Events",
                    systemImage: "doc.text",
                    description: Text(
                        model.isLoggingEnabled
                            ? "Sanitized sync and lifecycle events will appear here."
                            : "Enable Record Redacted Logs to capture structured sync events."
                    )
                )
            } else {
                ForEach(model.events.reversed()) { event in
                    VStack(alignment: .leading, spacing: 4) {
                        HStack {
                            Text(event.code.rawValue)
                                .font(.caption.monospaced().weight(.semibold))
                            Spacer()
                            Text(event.level.rawValue.uppercased())
                                .font(.caption2.weight(.semibold))
                                .foregroundStyle(color(for: event.level))
                        }
                        if !event.fields.isEmpty {
                            Text(event.fields.map { "\($0.key)=\($0.renderedValue)" }.joined(separator: " · "))
                                .font(.caption2.monospaced())
                                .foregroundStyle(.secondary)
                        }
                        Text(DiagnosticTimestampFormatter.string(from: event.timestamp))
                            .font(.caption2.monospacedDigit())
                            .foregroundStyle(.tertiary)
                    }
                    .padding(.vertical, 2)
                }
            }
        }
        .modifier(DiagnosticExporter(model: model, format: format, presented: $isExporting))
        .navigationTitle("Redacted Logs")
        .toolbar {
            ToolbarItem(placement: .primaryAction) {
                Button("Export", systemImage: "square.and.arrow.up") {
                    isExporting = true
                }
            }
        }
    }

    private func color(for level: DiagnosticLevel) -> Color {
        switch level {
        case .info: .secondary
        case .warning: .orange
        case .error: .red
        }
    }
}

private struct SupportEmailDraftView: View {
    let model: DiagnosticsModel
    @Environment(\.openURL) private var openURL
    @State private var draft: SupportEmailDraft?
    @State private var showMailUnavailable = false

    var body: some View {
        Form {
            if let draft {
                Section("Draft Details") {
                    LabeledContent("To", value: draft.recipient ?? String(localized: "Choose in Mail"))
                    LabeledContent("Subject", value: draft.subject)
                    LabeledContent("Redacted Logs", value: draft.includesRedactedLogs ? String(localized: "Included") : String(localized: "Excluded"))
                }

                Section("Message Preview") {
                    Text(draft.body)
                        .font(.caption.monospaced())
                        .textSelection(.enabled)
                }

                Section {
                    if let url = draft.mailtoURL {
                        Button("Open in Mail App", systemImage: "envelope") {
                            openURL(url) { accepted in
                                showMailUnavailable = !accepted
                            }
                        }
                    }
                    Button("Copy Support Draft", systemImage: "doc.on.doc") {
                        model.copyToPasteboard(draft.body, notice: String(localized: "Copied support draft to clipboard."))
                    }
                    ShareLink(item: draft.body, subject: Text(draft.subject)) {
                        Label("Share Support Draft", systemImage: "square.and.arrow.up")
                    }
                }
            }
        }
        .formStyle(.grouped)
        .navigationTitle("Support Draft")
        .alert("Could Not Open Mail", isPresented: $showMailUnavailable) {
            Button("OK", role: .cancel) {}
        } message: {
            Text("Copy the draft to paste it into your mail app.")
        }
        .task {
            if draft == nil { draft = model.makeSupportEmailDraft() }
        }
    }
}
