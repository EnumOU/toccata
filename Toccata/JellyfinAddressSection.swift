import SwiftUI
import ToccataCore

/// Settings `Form` section for managing a Jellyfin account's primary and optional alternate
/// server addresses and manually switching between them after unauthenticated server identity verification.
struct JellyfinAddressSection: View {
    let session: JellyfinSession
    let client: JellyfinClient
    let onSwitch: @MainActor (JellyfinSession) async throws -> Void

    let manager: JellyfinServerAddressManager
    @State private var model: JellyfinAddressSectionModel?

    init(
        session: JellyfinSession,
        client: JellyfinClient,
        manager: JellyfinServerAddressManager = .shared,
        onSwitch: @escaping @MainActor (JellyfinSession) async throws -> Void
    ) {
        self.session = session
        self.client = client
        self.onSwitch = onSwitch
        self.manager = manager
    }

    var body: some View {
        if let model {
            AddressControls(session: session, client: client, onSwitch: onSwitch, model: model)
        } else {
            ProgressView().task {
                if model == nil {
                    model = JellyfinAddressSectionModel(session: session, manager: manager)
                }
            }
        }
    }
}

private struct AddressControls: View {
    let session: JellyfinSession
    let client: JellyfinClient
    let onSwitch: @MainActor (JellyfinSession) async throws -> Void
    @Bindable var model: JellyfinAddressSectionModel

    var body: some View {
        Section {
            activeConnectionRow
            primaryAddressRow
            alternateAddressControls
            switchControls
            feedbackRows
        } header: {
            Text("Server Addresses")
        } footer: {
            Text("Before switching addresses, Toccata verifies the server's public identity without sending your credentials. Switching keeps your library, queue, playback position, and downloads.")
        }
        .onChange(of: session) { _, newSession in
            model.sync(with: newSession)
        }
        .onDisappear {
            model.cancelSwitch()
        }
    }

    private var activeConnectionRow: some View {
        HStack {
            VStack(alignment: .leading, spacing: 2) {
                Text(session.serverName)
                    .font(.headline)
                    .lineLimit(1)
                Text("Jellyfin \(session.serverVersion)")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
            Spacer(minLength: 8)
            Text(model.activeSlot.displayName)
                .font(.caption.weight(.semibold))
                .padding(.horizontal, 8)
                .padding(.vertical, 3)
                .background(Color.accentColor.opacity(0.15), in: .capsule)
                .foregroundStyle(Color.accentColor)
                .accessibilityLabel("Active address: \(model.activeSlot.displayName)")
        }
    }

    private var primaryAddressRow: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack {
                Text("Primary Address")
                    .font(.subheadline.weight(.medium))
                if model.activeSlot == .primary {
                    Text("Active")
                        .font(.caption2.weight(.semibold))
                        .foregroundStyle(.secondary)
                }
            }
            if model.activeSlot == .alternate {
                addressField(String(localized: "Primary Address"), text: $model.primaryAddressInput, prompt: "https://primary.example/jellyfin")
                    .disabled(!model.canEditPrimary)
                    .onSubmit { model.savePrimaryAddress(for: session) }
                if model.canSavePrimary {
                    Button("Save Primary") { model.savePrimaryAddress(for: session) }
                        .buttonStyle(.borderedProminent)
                        .controlSize(.small)
                    Text("Save the primary address before switching to it.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            } else {
                Text(model.primaryDisplayAddress.isEmpty ? session.serverAddress.displayString : model.primaryDisplayAddress)
                    .font(.caption.monospaced())
                    .foregroundStyle(.secondary)
                    .textSelection(.enabled)
            }
        }
    }

    @ViewBuilder
    private var alternateAddressControls: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Text("Alternate Address")
                    .font(.subheadline.weight(.medium))
                if model.activeSlot == .alternate {
                    Text("Active")
                        .font(.caption2.weight(.semibold))
                        .foregroundStyle(.secondary)
                }
            }

            addressField(String(localized: "Alternate Address"), text: $model.alternateAddressInput, prompt: "https://alternate.example/jellyfin")
            .disabled(!model.canEditAlternate)
            .onSubmit { model.saveAlternateAddress(for: session) }

            if model.activeSlot == .alternate {
                Text("Switch to the primary address to edit or remove the alternate address.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            } else if model.hasUnsavedAlternateChanges {
                Text("Save the alternate address before switching to it.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            if model.canEditAlternate && (model.canSaveAlternate || model.canRemoveAlternate) {
                HStack(spacing: 10) {
                    if model.canSaveAlternate {
                        Button("Save Alternate") {
                            model.saveAlternateAddress(for: session)
                        }
                        .buttonStyle(.borderedProminent)
                        .controlSize(.small)
                    }
                    if model.canRemoveAlternate {
                        Button("Remove", role: .destructive) {
                            model.removeAlternateAddress(for: session)
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                    }
                }
            }
        }
    }

    private func addressField(_ title: String, text: Binding<String>, prompt: String) -> some View {
        TextField(title, text: text, prompt: Text(prompt))
            .labelsHidden()
            .accessibilityLabel(title)
            .textContentType(.URL)
            #if os(iOS)
            .keyboardType(.URL)
            .textInputAutocapitalization(.never)
            #endif
            .autocorrectionDisabled()
    }

    @ViewBuilder
    private var switchControls: some View {
        if model.isSwitching {
            HStack(spacing: 10) {
                ProgressView()
                    .controlSize(.small)
                Text("Verifying \(model.switchingTargetSlot?.displayName.lowercased() ?? "target") server…")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                Spacer(minLength: 8)
                Button("Cancel", role: .cancel) {
                    model.cancelSwitch()
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
            }
        } else if model.configuration?.canSwitch == true {
            let target = model.targetSwitchSlot
            Button {
                model.switchAddress(
                    to: target,
                    session: session,
                    client: client,
                    onSwitch: onSwitch
                )
            } label: {
                Label(
                    "Switch to \(target.displayName) Address",
                    systemImage: "arrow.left.arrow.right"
                )
            }
            .disabled(!model.canSwitchAddress)
        }
    }

    @ViewBuilder
    private var feedbackRows: some View {
        if let error = model.errorMessage {
            Label(error, systemImage: "exclamationmark.triangle.fill")
                .font(.caption)
                .foregroundStyle(.red)
        }
        if let status = model.statusMessage {
            Label(status, systemImage: "checkmark.circle.fill")
                .font(.caption)
                .foregroundStyle(.secondary)
        }
    }
}
