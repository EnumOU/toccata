import SwiftUI
import ToccataCore
#if os(iOS)
import UIKit
#elseif os(macOS)
import AppKit
#endif

/// Account controls shared by the standalone sign-in sheet and Settings.
struct JellyfinAccountSection: View {
    private enum SignInMethod: String, CaseIterable, Identifiable {
        case password = "Password"
        case quickConnect = "Quick Connect"

        var id: String { rawValue }
    }

    let account: JellyfinAccountController
    @Environment(MusicModel.self) private var music
    @Environment(\.colorScheme) private var scheme
    @State private var addressText: String
    @FocusState private var editingAddress: Bool

    @State private var signInMethod: SignInMethod = .password
    @State private var username = ""
    @Binding private var password: String
    @State private var remoteQuickConnectCode = ""
    @State private var copiedCode = false

    init(account: JellyfinAccountController, password: Binding<String>) {
        _password = password
        self.account = account
        let current = try? account.serverConfiguration.makeServerAddress()
        _addressText = State(initialValue: current?.baseURL.absoluteString ?? "")
    }

    private var addressBinding: Binding<String> {
        Binding {
            addressText
        } set: { text in
            addressText = text
            // An incomplete edit must invalidate any in-flight check or Quick
            // Connect request before it can finish against the previous host.
            account.serverConfiguration = (try? JellyfinServerConfiguration(serverURL: text)) ?? .init()
        }
    }

    private var hasValidAddress: Bool {
        guard let parsed = try? JellyfinServerConfiguration(serverURL: addressText) else { return false }
        return account.serverConfiguration == parsed
    }

    var body: some View {
        Group {
            if let session = account.session {
                signedInAccountSection(session: session)
            } else {
                signedOutServerSection
                signedOutSignInSection
            }
        }
        .onChange(of: signInMethod) { _, newValue in
            if newValue != .quickConnect {
                account.cancelQuickConnectSignIn()
            }
        }
    }

    // MARK: - Signed-In Account Summary

    @ViewBuilder private func signedInAccountSection(session: JellyfinSession) -> some View {
        Section {
            HStack(alignment: .center, spacing: 12) {
                VStack(alignment: .leading, spacing: 2) {
                    Text(session.serverName)
                        .font(.headline)
                    Text("Signed in as \(session.userName)")
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                }
                Spacer(minLength: 8)
                connectionStatusBadge
            }

            if let error = account.errorMessage {
                errorRow(message: error) {
                    Task { await account.checkConnection() }
                }
            } else {
                Button("Check Connection", systemImage: "arrow.clockwise") {
                    Task { await account.checkConnection() }
                }
                .disabled(account.connectionState.isBusy)
            }
        }

        Section {
            NavigationLink {
                Form {
                    Section {
                        LabeledContent("Server Version", value: session.serverVersion)
                        LabeledContent("Server Address", value: session.serverAddress.baseURL.absoluteString)
                    }
                    JellyfinAddressSection(session: session, client: music.jellyfinClient) { next in
                        try await music.useVerifiedAddress(next, replacing: session)
                    }
                    .id(music.accountGeneration)
                }
                .formStyle(.grouped)
                .navigationTitle("Server Addresses")
            } label: {
                Label("Server Addresses", systemImage: "network")
            }
            NavigationLink {
                Form { authorizeDeviceSection }
                    .formStyle(.grouped)
                    .navigationTitle("Quick Connect")
            } label: {
                LabeledContent {
                    if let enabled = account.serverInfo?.quickConnectEnabled {
                        Text(enabled ? "Enabled" : "Disabled")
                    }
                } label: {
                    Label("Quick Connect", systemImage: "qrcode")
                }
            }
        }
    }

    // MARK: - Signed-In: Authorize Another Device via Quick Connect

    private var authorizeDeviceSection: some View {
        Section {
            TextField("Quick Connect Code", text: $remoteQuickConnectCode, prompt: Text("6-digit code"))
                #if os(iOS)
                .textInputAutocapitalization(.characters)
                .keyboardType(.asciiCapable)
                #endif
                .autocorrectionDisabled()
                .disabled(account.quickConnectAuthorizationState == .authorizing)
                .onChange(of: remoteQuickConnectCode) { _, _ in
                    if case .failed = account.quickConnectAuthorizationState {
                        account.resetQuickConnectAuthorizationState()
                    }
                }
                .onSubmit {
                    submitQuickConnectAuthorization()
                }

            HStack(spacing: 10) {
                Button {
                    submitQuickConnectAuthorization()
                } label: {
                    Label("Authorize Device", systemImage: "checkmark.shield")
                }
                .buttonStyle(.borderedProminent)
                .disabled(
                    account.quickConnectAuthorizationState == .authorizing
                        || JellyfinClient.normalizeQuickConnectCode(remoteQuickConnectCode).isEmpty
                )

                if account.quickConnectAuthorizationState == .authorizing {
                    Spacer()
                    ProgressView().controlSize(.small)
                }
            }

            switch account.quickConnectAuthorizationState {
            case .idle, .authorizing:
                EmptyView()
            case let .authorized(code):
                Label("Authorized device code \(code).", systemImage: "checkmark.circle.fill")
                    .font(.subheadline)
                    .foregroundStyle(.green)
            case let .failed(message):
                errorRow(message: message) {
                    submitQuickConnectAuthorization()
                }
            }
        } header: {
            Text("Authorize Another Device")
        } footer: {
            Text("Enter the Quick Connect code displayed on another Jellyfin client to sign it in as your account.")
        }
    }

    // MARK: - Signed-Out: Server Configuration & Status

    @ViewBuilder private var signedOutServerSection: some View {
        if account.hasRestorableSession {
            Section {
                Button("Retry Saved Session") {
                    Task { await account.retryRestore() }
                }
                .disabled(account.connectionState.isBusy)
            } footer: {
                Text("A saved session is waiting for server identity verification.")
            }
        }

        Section {
            TextField("Server Address", text: addressBinding, prompt: Text(verbatim: "music.example.com/jellyfin"))
                #if os(macOS)
                .labelsHidden()
                .accessibilityLabel("Server Address")
                .multilineTextAlignment(.leading)
                #endif
                .textContentType(.URL)
                #if os(iOS)
                .keyboardType(.URL)
                .textInputAutocapitalization(.never)
                #endif
                .autocorrectionDisabled()
                .focused($editingAddress)
                .onSubmit { editingAddress = false }

            if hasValidAddress {
                Button {
                    Task { await account.checkConnection() }
                } label: {
                    HStack {
                        Text("Test Connection")
                        Spacer()
                        if account.connectionState == .checkingServer || account.connectionState == .restoring {
                            ProgressView().controlSize(.small)
                        } else if let info = account.serverInfo {
                            Label(info.name, systemImage: "checkmark.circle")
                                .foregroundStyle(.secondary)
                        }
                    }
                    .contentShape(.rect)
                }
                .disabled(account.connectionState.isBusy)
            }
        } header: {
            Text("Server Address")
        } footer: {
            if !addressText.isEmpty && !hasValidAddress && !editingAddress {
                Label("Enter a valid server address without credentials.", systemImage: "exclamationmark.triangle")
                    .foregroundStyle(.red)
            } else {
                Text("HTTPS is used by default. Include the port and base path if needed.")
            }
        }
    }

    // MARK: - Signed-Out: Password & Quick Connect Sign-In

    private var signedOutSignInSection: some View {
        Section {
            Picker("Sign-In Method", selection: $signInMethod) {
                ForEach(SignInMethod.allCases) { method in
                    Text(LocalizedStringKey(method.rawValue)).tag(method)
                }
            }
            .modifier(AdaptivePicker())

            switch signInMethod {
            case .password:
                passwordSignInControls
            case .quickConnect:
                quickConnectSignInControls
            }

            if let error = account.errorMessage, !showsQuickConnectFailure {
                errorRow(message: error) {
                    if account.hasRestorableSession {
                        Task { await account.retryRestore() }
                    } else if signInMethod == .password && canSubmitPassword {
                        submitPasswordSignIn()
                    } else {
                        Task { await account.checkConnection() }
                    }
                }
            }
        } footer: {
            if signInMethod == .password {
                Text("Passwords are never saved. Only the Jellyfin access token and session metadata are stored in Keychain.")
            } else if account.quickConnectState == .idle {
                Text("Use a device already signed in to Jellyfin to approve your code.")
            }
        }
    }

    @ViewBuilder
    private var passwordSignInControls: some View {
        TextField("Username", text: $username)
            .textContentType(.username)
            #if os(iOS)
            .textInputAutocapitalization(.never)
            #endif
            .autocorrectionDisabled()

        SecureField("Password", text: $password)
            .textContentType(.password)
            .onSubmit {
                submitPasswordSignIn()
            }

        Button(action: submitPasswordSignIn) {
            HStack {
                if account.connectionState == .authenticating {
                    ProgressView().controlSize(.small)
                }
                Text("Sign In")
            }
            .foregroundStyle(Color.onAccent(in: scheme))
            .frame(maxWidth: .infinity)
        }
        .buttonStyle(.borderedProminent)
        .controlSize(.large)
        .disabled(!canSubmitPassword)
    }

    @ViewBuilder
    private var quickConnectSignInControls: some View {
        switch account.quickConnectState {
        case .idle:
            Button {
                copiedCode = false
                account.startQuickConnectSignIn()
            } label: {
                Text("Generate Code")
                    .foregroundStyle(Color.onAccent(in: scheme))
                    .frame(maxWidth: .infinity)
            }
            .buttonStyle(.borderedProminent)
            .controlSize(.large)
            .disabled(account.connectionState.isBusy || !hasValidAddress)

        case .initiating:
            HStack {
                ProgressView().controlSize(.small)
                Text("Requesting Quick Connect code…")
                    .foregroundStyle(.secondary)
                Spacer()
                Button("Cancel") {
                    account.cancelQuickConnectSignIn()
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
            }

        case let .awaitingApproval(code):
            VStack(alignment: .leading, spacing: 10) {
                HStack(alignment: .center) {
                    Text(formattedCode(code))
                        .font(.system(.title, design: .monospaced).weight(.bold))
                        .textSelection(.enabled)
                        .accessibilityLabel("Quick Connect code \(code)")
                    Spacer()
                    Button {
                        copyToPasteboard(code)
                        copiedCode = true
                    } label: {
                        Label(copiedCode ? "Copied" : "Copy", systemImage: copiedCode ? "checkmark" : "doc.on.doc")
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                }

                Text("Open Jellyfin on a signed-in device, go to Quick Connect, and enter this code.")
                    .font(.caption)
                    .foregroundStyle(.secondary)

                HStack(spacing: 10) {
                    ProgressView().controlSize(.small)
                    Text("Waiting for approval…")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    Spacer()
                    Button("Cancel", role: .cancel) {
                        account.cancelQuickConnectSignIn()
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                }
            }
            .padding(.vertical, 4)

        case .completing:
            HStack {
                ProgressView().controlSize(.small)
                Text("Completing Quick Connect sign-in…")
                    .foregroundStyle(.secondary)
                Spacer()
                Button("Cancel") {
                    account.cancelQuickConnectSignIn()
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
            }

        case let .failed(message):
            errorRow(message: message) {
                copiedCode = false
                account.startQuickConnectSignIn()
            }
        }
    }

    // MARK: - Helpers

    private var showsQuickConnectFailure: Bool {
        guard signInMethod == .quickConnect, case .failed = account.quickConnectState else { return false }
        return true
    }

    private var canSubmitPassword: Bool {
        !account.connectionState.isBusy
            && hasValidAddress
            && !username.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            && !password.isEmpty
    }

    private var connectionStatusBadge: some View {
        HStack(spacing: 6) {
            if account.connectionState.isBusy {
                ProgressView()
                    .controlSize(.mini)
            } else {
                Circle()
                    .fill(statusColor)
                    .frame(width: 8, height: 8)
            }
            Text(account.connectionState.statusLabel)
                .font(.caption.weight(.semibold))
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 4)
        .background(statusColor.opacity(0.14), in: .capsule)
        .foregroundStyle(statusColor)
    }

    private var statusColor: Color {
        switch account.connectionState {
        case .connected:
            return .green
        case .serverReachable:
            return .blue
        case .checkingServer, .restoring, .authenticating, .awaitingQuickConnect:
            return .orange
        case .failed:
            return .red
        case .disconnected:
            return .secondary
        }
    }

    private func errorRow(message: String, retryAction: @escaping () -> Void) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Label(message, systemImage: "exclamationmark.triangle.fill")
                .font(.caption)
                .foregroundStyle(.red)
            Button("Retry", action: retryAction)
                .buttonStyle(.bordered)
                .controlSize(.small)
                .disabled(account.connectionState.isBusy)
        }
    }

    private func submitPasswordSignIn() {
        guard canSubmitPassword else { return }
        let submittedUser = username
        let submittedPassword = password
        Task {
            let succeeded = await account.signInWithPassword(
                username: submittedUser,
                password: submittedPassword
            )
            if succeeded {
                username = ""
                password = ""
            }
        }
    }

    private func submitQuickConnectAuthorization() {
        guard account.quickConnectAuthorizationState != .authorizing else { return }
        let submittedCode = remoteQuickConnectCode
        Task {
            let succeeded = await account.authorizeQuickConnectCode(submittedCode)
            if succeeded {
                remoteQuickConnectCode = ""
            }
        }
    }

    private func formattedCode(_ code: String) -> String {
        guard code.count == 6 else { return code }
        let idx = code.index(code.startIndex, offsetBy: 3)
        return "\(code[..<idx]) \(code[idx...])"
    }

    private func copyToPasteboard(_ value: String) {
        #if os(iOS)
        UIPasteboard.general.string = value
        #elseif os(macOS)
        let pb = NSPasteboard.general
        pb.clearContents()
        pb.setString(value, forType: .string)
        #endif
    }
}
