import Foundation
import CryptoKit
import Observation
#if os(iOS)
import UIKit
#endif

/// Observable account coordinator managing Jellyfin server configuration, connection checks,
/// password sign-in, bidirectional Quick Connect, Keychain session persistence, and identity
/// validation on restore.
@MainActor @Observable
public final class JellyfinAccountController {
    public enum ConnectionState: Equatable, Sendable {
        case disconnected
        case checkingServer
        case serverReachable(JellyfinServerInfo)
        case restoring
        case authenticating
        case awaitingQuickConnect(code: String)
        case connected(JellyfinServerInfo)
        case failed(String)

        public var statusLabel: String {
            switch self {
            case .disconnected: return String(localized: "Not Connected")
            case .checkingServer: return String(localized: "Checking Server…")
            case .serverReachable: return String(localized: "Server Reachable")
            case .restoring: return String(localized: "Verifying Saved Session…")
            case .authenticating: return String(localized: "Signing In…")
            case .awaitingQuickConnect: return String(localized: "Waiting for Quick Connect Approval…")
            case .connected: return String(localized: "Connected")
            case .failed: return String(localized: "Connection Error")
            }
        }

        public var isBusy: Bool {
            switch self {
            case .checkingServer, .restoring, .authenticating, .awaitingQuickConnect:
                return true
            case .disconnected, .serverReachable, .connected, .failed:
                return false
            }
        }
    }

    public enum QuickConnectSignInState: Equatable, Sendable {
        case idle
        case initiating
        case awaitingApproval(code: String)
        case completing
        case failed(String)

        public var isActive: Bool {
            switch self {
            case .initiating, .awaitingApproval, .completing:
                return true
            case .idle, .failed:
                return false
            }
        }

        public var activeCode: String? {
            if case let .awaitingApproval(code) = self {
                return code
            }
            return nil
        }
    }

    public enum QuickConnectAuthorizationState: Equatable, Sendable {
        case idle
        case authorizing
        case authorized(code: String)
        case failed(String)
    }

    @ObservationIgnored public let client: JellyfinClient
    @ObservationIgnored private let addressManager: JellyfinServerAddressManager
    @ObservationIgnored private let sessionStore: any JellyfinSessionStore
    @ObservationIgnored private let deviceNameProvider: @MainActor () -> String
    @ObservationIgnored private let quickConnectPollInterval: Duration
    @ObservationIgnored private let quickConnectTimeout: Duration
    @ObservationIgnored private let maxTransientPollFailures: Int
    @ObservationIgnored private let sleepOperation: @Sendable (Duration) async throws -> Void

    /// Current verified Jellyfin session, or `nil` when signed out or awaiting identity verification.
    public private(set) var session: JellyfinSession?

    /// Editable server configuration (protocol, host, optional port, optional base path).
    public var serverConfiguration: JellyfinServerConfiguration = JellyfinServerConfiguration() {
        didSet {
            guard session == nil, serverConfiguration != oldValue else { return }
            _ = beginAuthOperation()
            serverInfo = nil
            errorMessage = nil
            connectionState = .disconnected
        }
    }

    /// Current high-level connection state for display in Settings and sign-in controls.
    public private(set) var connectionState: ConnectionState = .disconnected

    /// Most recently fetched server info (name, version, Quick Connect availability).
    public private(set) var serverInfo: JellyfinServerInfo?

    /// State of the Quick Connect sign-in flow (this device signing in).
    public private(set) var quickConnectState: QuickConnectSignInState = .idle

    /// State of authorizing another client's Quick Connect code from a signed-in session.
    public private(set) var quickConnectAuthorizationState: QuickConnectAuthorizationState = .idle

    /// Latest actionable error message (redacted; never contains secrets or hostnames).
    public private(set) var errorMessage: String?

    /// True when a saved Keychain session exists but could not yet be validated (for example, offline).
    public private(set) var hasRestorableSession = false

    /// Local cleanup also works when an offline session has never been validated.
    /// No credentials or address are exposed until restoration succeeds.
    public private(set) var savedAccountScope: JellyfinAccountScope?

    /// Local metadata and explicit downloads may reopen when session validation is unavailable.
    /// This identity carries no address or credentials and cannot authorize requests.
    public private(set) var offlineLibraryScope: LibraryScope?
    @ObservationIgnored public var onOfflineLibraryChange: (@MainActor (LibraryScope?) -> Void)?

    /// Parent notification hook invoked on the main actor whenever `session` changes.
    @ObservationIgnored public var onSessionChange: (@MainActor (JellyfinSession?) -> Void)?

    /// Keep a non-secret inventory until every store confirms removal. A successful
    /// Keychain read protects the saved scope even when validation is offline.
    @ObservationIgnored public var purgeAccount: (@MainActor (JellyfinAccountScope) async -> Bool)?
    @ObservationIgnored private let scopeStorage: any AccountKeyValueStore
    @ObservationIgnored private var cleanupTask: Task<Bool, Never>?
    private static let scopeKey = "jellyfin.localAccountScopes.v1"
    private static let forgetKey = "jellyfin.forgetUnidentifiedSession.v1"

    // A first launch after upgrading may have neither a readable Keychain
    // nor a scope inventory. Never validate the old token after Forget.
    private func readSavedSession() throws -> JellyfinSession? {
        let saved = try sessionStore.loadSession()
        guard scopeStorage.data(forKey: Self.forgetKey) != nil else { return saved }
        if let saved { remember(saved) }
        try sessionStore.clearSession()
        scopeStorage.set(nil, forKey: Self.forgetKey)
        return nil
    }

    private var localScopes: Set<JellyfinAccountScope> {
        get {
            guard let data = scopeStorage.data(forKey: Self.scopeKey) else { return [] }
            return (try? JSONDecoder().decode(Set<JellyfinAccountScope>.self, from: data)) ?? []
        }
        set {
            scopeStorage.set(try? JSONEncoder().encode(newValue), forKey: Self.scopeKey)
        }
    }

    private func remember(_ session: JellyfinSession) {
        if let scope = JellyfinAccountScope(session: session), !localScopes.contains(scope) {
            localScopes.insert(scope)
        }
    }

    /// Called after authoritative restore, replacement, or explicit local sign-out.
    /// On interruption the next restore can repeat any unfinished operation.
    @discardableResult
    public func purgeDepartedAccounts() async -> Bool {
        while let cleanupTask { _ = await cleanupTask.value }
        guard !hasRestorableSession || savedAccountScope != nil else { return false }
        let pending = localScopes.filter { $0.isValid && $0 != savedAccountScope }
        guard !pending.isEmpty else { return scopeStorage.data(forKey: Self.forgetKey) == nil }
        guard let purgeAccount else { return false }
        let task = Task { @MainActor in
            defer { cleanupTask = nil }
            var complete = true
            for scope in pending where scope != savedAccountScope {
                if await purgeAccount(scope) {
                    localScopes.remove(scope)
                } else {
                    complete = false
                }
            }
            return complete
        }
        cleanupTask = task
        return await task.value
    }

    @ObservationIgnored private var authGeneration: UInt64 = 0
    @ObservationIgnored private var authorizationGeneration: UInt64 = 0
    @ObservationIgnored private var quickConnectTask: Task<Void, Never>?

    internal var activeQuickConnectTask: Task<Void, Never>? { quickConnectTask }

    public var isQuickConnectPolling: Bool {
        quickConnectState.isActive
    }

    public init(
        client: JellyfinClient,
        addressManager: JellyfinServerAddressManager = .shared,
        sessionStore: any JellyfinSessionStore = KeychainJellyfinSessionStore(),
        scopeStorage: any AccountKeyValueStore = InMemoryAccountKeyValueStore(),
        deviceName: String? = nil,
        quickConnectPollInterval: Duration = .seconds(2),
        quickConnectTimeout: Duration = .seconds(600),
        maxTransientPollFailures: Int = 3,
        sleep: (@Sendable (Duration) async throws -> Void)? = nil
    ) {
        self.client = client
        self.addressManager = addressManager
        self.sessionStore = sessionStore
        self.scopeStorage = scopeStorage
        self.deviceNameProvider = {
            if let deviceName, !deviceName.isEmpty {
                return deviceName
            }
            return Self.defaultDeviceName()
        }
        self.quickConnectPollInterval = quickConnectPollInterval
        self.quickConnectTimeout = quickConnectTimeout
        self.maxTransientPollFailures = max(0, maxTransientPollFailures)
        self.sleepOperation = sleep ?? { duration in
            try await Task.sleep(for: duration)
        }
    }

    // MARK: - Session Restore & Verified Replacement

    /// Loads any saved session from Keychain and validates both server identity and user identity
    /// before exposing it via `session`.
    public func restore() async {
        while let cleanupTask { _ = await cleanupTask.value }
        guard !Task.isCancelled else { return }
        // Foreground and background restores must not replace an interactive sign-in.
        switch connectionState {
        case .authenticating, .awaitingQuickConnect:
            return
        default:
            break
        }
        errorMessage = nil

        let stored: JellyfinSession?
        do {
            stored = try readSavedSession()
        } catch {
            _ = beginAuthOperation()
            // A cold background launch can precede the device's first unlock.
            // Keep an already-open library on retry without assuming an identity on cold launch.
            hasRestorableSession = true
            setSession(nil, offline: offlineLibraryScope)
            let message = String(localized: "Couldn’t read the saved sign-in. Unlock the device and retry, or forget the saved session.")
            errorMessage = message
            connectionState = .failed(message)
            return
        }

        guard let stored else {
            _ = beginAuthOperation()
            hasRestorableSession = false
            serverInfo = nil
            setSession(nil)
            connectionState = .disconnected
            await purgeDepartedAccounts()
            return
        }

        remember(stored)
        // Populate server settings for display/retry, but DO NOT expose `session` until verified.
        serverConfiguration = JellyfinServerConfiguration(from: stored.serverAddress)
        let generation = beginAuthOperation()
        savedAccountScope = JellyfinAccountScope(session: stored)
        hasRestorableSession = true
        connectionState = .restoring

        do {
            let validated = try await validateSavedSession(stored, generation: generation)
            try Task.checkCancellation()
            guard isCurrentGeneration(generation) else { return }

            // Best-effort refresh of stored metadata (server version/name/user name).
            if validated.session != stored {
                try? sessionStore.saveSession(validated.session)
            }

            serverConfiguration = JellyfinServerConfiguration(from: validated.session.serverAddress)
            serverInfo = validated.serverInfo
            hasRestorableSession = false
            errorMessage = nil
            connectionState = .connected(validated.serverInfo)
            setSession(validated.session)
        } catch is CancellationError {
            if isCurrentGeneration(generation) { restoreIdleConnectionState() }
        } catch {
            guard isCurrentGeneration(generation) else { return }
            let failure = error as? JellyfinClientError ?? .networkFailure
            switch failure {
            case .userIdentityMismatch, .sessionExpired, .invalidCredentials:
                // The verified server rejected the token or returned a different user.
                try? sessionStore.clearSession()
                hasRestorableSession = false
                setSession(nil)
            default:
                // An inconclusive check permits local access only. Keep the token inactive.
                hasRestorableSession = true
                setSession(nil, offline: savedAccountScope.map {
                    LibraryScope(serverID: $0.serverID, userID: $0.userID)
                })
            }
            let message = failure.localizedDescription
            errorMessage = message
            connectionState = .failed(message)
        }
        await purgeDepartedAccounts()
    }

    private func validateSavedSession(_ stored: JellyfinSession, generation: UInt64) async throws -> JellyfinValidatedSession {
        do {
            return try await client.validateSession(stored)
        } catch let failure as JellyfinClientError where failure == .networkFailure || failure == .serverIdentityMismatch {
            // An unverified fallback must not erase the saved login or downgrade transport.
            try Task.checkCancellation()
            guard isCurrentGeneration(generation),
                  let configuration = try? addressManager.configuration(for: stored),
                  let address = configuration.inactiveAddress,
                  address.baseURL.scheme == "https" else { throw failure }
            let candidate = JellyfinSession(
                serverAddress: address, serverID: stored.serverID, serverName: stored.serverName,
                serverVersion: stored.serverVersion, userID: stored.userID, userName: stored.userName,
                accessToken: stored.accessToken, deviceID: stored.deviceID, deviceName: stored.deviceName
            )
            do {
                // validateSession verifies the public endpoint before sending any credentials.
                return try await client.validateSession(candidate)
            } catch {
                try Task.checkCancellation()
                throw failure
            }
        }
    }

    /// Retries validating a saved Keychain session (for example, after regaining connectivity).
    public func retryRestore() async {
        await restore()
    }

    /// Replaces the active session after an externally verified address change (for example,
    /// switching between primary and alternate hostnames for the same server).
    public func replaceSession(_ session: JellyfinSession, replacing source: JellyfinSession? = nil) async throws {
        while let cleanupTask { _ = await cleanupTask.value }
        try Task.checkCancellation()
        if let source {
            guard self.session == source else { throw JellyfinAddressSwitchError.staleTransition }
            guard source.serverID == session.serverID, source.userID == session.userID,
                  source.deviceID == session.deviceID, source.accessToken == session.accessToken
            else { throw JellyfinClientError.invalidCredentials }
        }
        guard !session.serverID.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              !session.userID.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              !session.accessToken.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              !session.deviceID.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw JellyfinClientError.invalidResponse("Replacement session is missing required identity or token fields.")
        }

        // Persist first so a Keychain failure never leaves memory and storage out of sync.
        let session = try saveReplacingSession(session)

        let info = JellyfinServerInfo(
            id: session.serverID,
            name: session.serverName,
            version: session.serverVersion,
            productName: serverInfo?.productName,
            startupWizardCompleted: serverInfo?.startupWizardCompleted,
            quickConnectEnabled: serverInfo?.quickConnectEnabled
        )
        serverConfiguration = JellyfinServerConfiguration(from: session.serverAddress)
        _ = beginAuthOperation()
        serverInfo = info
        hasRestorableSession = false
        errorMessage = nil
        connectionState = .connected(info)
        setSession(session)
        await purgeDepartedAccounts()
    }

    /// Immediately clears local credentials from Keychain, invalidates any in-flight authentication,
    /// restore, or Quick Connect polling, clears local session state, notifies `onSessionChange(nil)`
    /// if a session was active, and returns the previous session so the parent can perform remote logout
    /// and cleanup.
    @discardableResult
    public func clearSessionLocally() -> JellyfinSession? {
        _ = beginAuthOperation()

        let removalFailed: Bool
        do {
            if savedAccountScope == nil && localScopes.isEmpty && hasRestorableSession {
                // Preserve the only means of locating pre-upgrade data until unlock.
                scopeStorage.set(Data([1]), forKey: Self.forgetKey)
                _ = try readSavedSession()
            } else {
                try sessionStore.clearSession()
            }
            removalFailed = false
        } catch {
            removalFailed = true
        }
        let previous = session
        savedAccountScope = nil
        hasRestorableSession = false
        serverInfo = nil
        errorMessage = removalFailed ? String(localized: "Signed out. Unlock the device and reopen Toccata to finish removing the saved sign-in.") : nil
        connectionState = .disconnected
        setSession(nil)
        return previous
    }

    // Keep at most one reusable device per server address. The slot is empty while a
    // login is in flight, active, saved offline or awaiting logout acknowledgement.
    private func reusableDeviceKey(_ address: JellyfinServerAddress) -> String {
        let digest = SHA256.hash(data: Data(address.baseURL.absoluteString.utf8))
        return "jellyfin.loggedOutDevice.v1." + Data(digest).base64EncodedString()
    }

    private func takeDeviceID(for address: JellyfinServerAddress) -> String {
        let key = reusableDeviceKey(address)
        guard let data = scopeStorage.data(forKey: key) else { return UUID().uuidString }
        scopeStorage.set(nil, forKey: key)
        return UUID(uuidString: String(decoding: data, as: UTF8.self))?.uuidString ?? UUID().uuidString
    }

    /// The caller has already detached the session and finished outgoing playback reports.
    public func finishSignOut(_ previous: JellyfinSession) async {
        guard session?.accessToken != previous.accessToken,
              await client.logoutConfirmed(previous),
              session?.deviceID != previous.deviceID,
              UUID(uuidString: previous.deviceID) != nil else { return }
        scopeStorage.set(Data(previous.deviceID.utf8), forKey: reusableDeviceKey(previous.serverAddress))
    }

    // MARK: - Server Probe

    /// Validates the current `serverConfiguration` (or active session address) and queries
    /// `/System/Info/Public` and `/QuickConnect/Enabled` to show connection status and version.
    public func checkConnection() async {
        guard !Task.isCancelled else { return }
        let generation = beginAuthOperation(preserveSession: true)
        errorMessage = nil

        let address: JellyfinServerAddress
        do {
            address = try session?.serverAddress ?? serverConfiguration.makeServerAddress()
        } catch {
            guard isCurrentGeneration(generation) else { return }
            let message = error.localizedDescription
            errorMessage = message
            if session == nil {
                connectionState = .failed(message)
            }
            return
        }

        if session == nil {
            connectionState = .checkingServer
        }

        do {
            let info = try await client.fetchServerInfo(address: address, checkQuickConnect: true)
            try Task.checkCancellation()
            guard isCurrentGeneration(generation) else { return }
            if let session, !JellyfinServerIdentity.matches(session.serverID, info.id) {
                throw JellyfinClientError.serverIdentityMismatch
            }
            serverInfo = info
            errorMessage = nil
            if let currentSession = session {
                let updatedSession = JellyfinSession(
                    serverAddress: currentSession.serverAddress,
                    serverID: currentSession.serverID,
                    serverName: info.name,
                    serverVersion: info.version,
                    userID: currentSession.userID,
                    userName: currentSession.userName,
                    accessToken: currentSession.accessToken,
                    deviceID: currentSession.deviceID,
                    deviceName: currentSession.deviceName
                )
                if updatedSession != currentSession {
                    try? sessionStore.saveSession(updatedSession)
                    setSession(updatedSession)
                }
                connectionState = .connected(info)
            } else {
                connectionState = .serverReachable(info)
            }
        } catch is CancellationError {
            if isCurrentGeneration(generation) { restoreIdleConnectionState() }
        } catch {
            guard isCurrentGeneration(generation) else { return }
            let message = error.localizedDescription
            errorMessage = message
            connectionState = .failed(message)
            if session != nil, let failure = error as? JellyfinClientError, failure == .serverIdentityMismatch {
                // Do not continue authenticated traffic to an endpoint whose identity changed.
                hasRestorableSession = true
                serverInfo = nil
                setSession(nil, offline: savedAccountScope.map { LibraryScope(serverID: $0.serverID, userID: $0.userID) })
            }
        }
    }

    // MARK: - Password Sign-In

    /// Signs in with username and password using `serverConfiguration`, saves the resulting
    /// access token to Keychain (never the password), and notifies `onSessionChange`.
    @discardableResult
    public func signInWithPassword(username: String, password: String) async -> Bool {
        guard !Task.isCancelled else { return false }
        let generation = beginAuthOperation()
        errorMessage = nil

        let address: JellyfinServerAddress
        do {
            address = try serverConfiguration.makeServerAddress()
        } catch {
            guard isCurrentGeneration(generation) else { return false }
            let message = error.localizedDescription
            errorMessage = message
            connectionState = .failed(message)
            return false
        }

        connectionState = .authenticating

        do {
            let newSession = try await client.authenticate(
                address: address,
                username: username,
                password: password,
                deviceName: deviceNameProvider(),
                deviceID: takeDeviceID(for: address)
            )
            var committed = false
            defer {
                if !committed, session?.accessToken != newSession.accessToken {
                    Task { await finishSignOut(newSession) }
                }
            }
            guard isCurrentGeneration(generation) else { return false }

            let info = JellyfinServerInfo(
                id: newSession.serverID,
                name: newSession.serverName,
                version: newSession.serverVersion,
                quickConnectEnabled: try? await client.isQuickConnectEnabled(address: address)
            )
            while let cleanupTask { _ = await cleanupTask.value }
            try Task.checkCancellation()
            guard isCurrentGeneration(generation) else { return false }
            let persisted = try persistSignIn(newSession)
            committed = true
            serverInfo = info
            hasRestorableSession = false
            errorMessage = nil
            connectionState = .connected(info)
            setSession(persisted)
            await purgeDepartedAccounts()
            return true
        } catch is CancellationError {
            if isCurrentGeneration(generation) { restoreIdleConnectionState() }
            return false
        } catch {
            guard isCurrentGeneration(generation) else { return false }
            let message = error.localizedDescription
            errorMessage = message
            connectionState = .failed(message)
            return false
        }
    }

    // MARK: - Quick Connect Sign-In (This Device)

    /// Starts Quick Connect initiation, polling, and secret-to-session exchange.
    /// Call `cancelQuickConnectSignIn()` on view dismissal or method change to stop polling.
    public func startQuickConnectSignIn() {
        let generation = beginAuthOperation()
        errorMessage = nil

        let address: JellyfinServerAddress
        do {
            address = try serverConfiguration.makeServerAddress()
        } catch {
            let message = error.localizedDescription
            errorMessage = message
            quickConnectState = .failed(message)
            connectionState = .failed(message)
            return
        }

        quickConnectState = .initiating
        connectionState = .authenticating
        let deviceName = deviceNameProvider()

        quickConnectTask = Task { [weak self] in
            guard let self else { return }
            await self.runQuickConnectFlow(
                address: address,
                deviceName: deviceName,
                generation: generation
            )
        }
    }

    /// Cancels any active Quick Connect initiation or polling immediately.
    public func cancelQuickConnectSignIn() {
        guard quickConnectState.isActive else { return }
        _ = beginAuthOperation()
        restoreIdleConnectionState()
    }

    private func runQuickConnectFlow(
        address: JellyfinServerAddress,
        deviceName: String,
        generation: UInt64
    ) async {
        defer {
            if isCurrentGeneration(generation) {
                quickConnectTask = nil
            }
        }

        do {
            let initiated = try await client.initiateQuickConnect(
                address: address,
                deviceName: deviceName,
                deviceID: takeDeviceID(for: address)
            )
            guard isCurrentGeneration(generation) else { return }
            try Task.checkCancellation()

            let clock = ContinuousClock()
            let deadline = clock.now.advanced(by: quickConnectTimeout)
            quickConnectState = .awaitingApproval(code: initiated.code)
            connectionState = .awaitingQuickConnect(code: initiated.code)

            if serverInfo == nil {
                let info = try? await client.fetchServerInfo(address: address, checkQuickConnect: false)
                guard isCurrentGeneration(generation) else { return }
                try Task.checkCancellation()
                if let info {
                    serverInfo = JellyfinServerInfo(
                        id: info.id,
                        name: info.name,
                        version: info.version,
                        productName: info.productName,
                        startupWizardCompleted: info.startupWizardCompleted,
                        quickConnectEnabled: true
                    )
                }
            }

            var authenticated = initiated.authenticated
            var transientFailures = 0

            while !authenticated {
                guard isCurrentGeneration(generation) else { return }
                try Task.checkCancellation()
                let remaining = clock.now.duration(to: deadline)
                guard remaining > .zero else {
                    throw JellyfinClientError.quickConnectExpired
                }

                try await sleepOperation(min(quickConnectPollInterval, remaining))
                guard isCurrentGeneration(generation) else { return }
                try Task.checkCancellation()
                guard clock.now < deadline else { throw JellyfinClientError.quickConnectExpired }

                do {
                    let status = try await client.pollQuickConnect(
                        address: address,
                        secret: initiated.secret
                    )
                    transientFailures = 0
                    authenticated = status.authenticated
                } catch let error as JellyfinClientError {
                    if Self.isTransientPollError(error), transientFailures < maxTransientPollFailures {
                        transientFailures += 1
                        continue
                    }
                    throw error
                }
            }

            guard isCurrentGeneration(generation) else { return }
            try Task.checkCancellation()
            guard clock.now < deadline else { throw JellyfinClientError.quickConnectExpired }
            quickConnectState = .completing
            connectionState = .authenticating

            let newSession = try await client.authenticateWithQuickConnect(
                address: address,
                secret: initiated.secret,
                deviceName: initiated.deviceName,
                deviceID: initiated.deviceID
            )
            var committed = false
            defer {
                if !committed, session?.accessToken != newSession.accessToken {
                    Task { await finishSignOut(newSession) }
                }
            }
            guard isCurrentGeneration(generation) else { return }
            try Task.checkCancellation()

            let info = JellyfinServerInfo(
                id: newSession.serverID,
                name: newSession.serverName,
                version: newSession.serverVersion,
                quickConnectEnabled: true
            )
            while let cleanupTask { _ = await cleanupTask.value }
            try Task.checkCancellation()
            guard isCurrentGeneration(generation) else { return }
            let persisted = try persistSignIn(newSession)
            committed = true
            serverInfo = info
            hasRestorableSession = false
            errorMessage = nil
            quickConnectState = .idle
            connectionState = .connected(info)
            setSession(persisted)
            await purgeDepartedAccounts()
        } catch is CancellationError {
            if isCurrentGeneration(generation) {
                quickConnectState = .idle
                restoreIdleConnectionState()
            }
        } catch {
            guard isCurrentGeneration(generation), !Task.isCancelled else { return }
            let message = error.localizedDescription
            errorMessage = message
            quickConnectState = .failed(message)
            connectionState = .failed(message)
        }
    }

    // MARK: - Quick Connect Authorize Another Device (Signed-In State)

    /// Authorizes another client's Quick Connect code using the currently signed-in session.
    @discardableResult
    public func authorizeQuickConnectCode(_ code: String) async -> Bool {
        guard !Task.isCancelled, quickConnectAuthorizationState != .authorizing else { return false }
        guard let activeSession = session else {
            let message = JellyfinClientError.sessionExpired.localizedDescription
            quickConnectAuthorizationState = .failed(message)
            errorMessage = message
            return false
        }

        let normalized = JellyfinClient.normalizeQuickConnectCode(code)
        guard JellyfinClient.isValidQuickConnectCode(normalized) else {
            let message = JellyfinClientError.quickConnectCodeInvalid.localizedDescription
            quickConnectAuthorizationState = .failed(message)
            return false
        }

        let generation = authorizationGeneration
        quickConnectAuthorizationState = .authorizing

        do {
            try await client.authorizeQuickConnect(session: activeSession, code: normalized)
            try Task.checkCancellation()
            guard authorizationGeneration == generation else { return false }
            quickConnectAuthorizationState = .authorized(code: normalized)
            return true
        } catch is CancellationError {
            if authorizationGeneration == generation { resetQuickConnectAuthorizationState() }
            return false
        } catch {
            guard authorizationGeneration == generation else { return false }
            quickConnectAuthorizationState = .failed(error.localizedDescription)
            return false
        }
    }

    public func resetQuickConnectAuthorizationState() {
        authorizationGeneration &+= 1
        quickConnectAuthorizationState = .idle
    }

    public func clearError() {
        errorMessage = nil
        if case .failed = connectionState {
            restoreIdleConnectionState()
        }
    }

    // MARK: - Internals

    private func beginAuthOperation(preserveSession: Bool = false) -> UInt64 {
        authGeneration &+= 1
        quickConnectTask?.cancel()
        quickConnectTask = nil
        quickConnectState = .idle
        if !preserveSession {
            resetQuickConnectAuthorizationState()
        }
        return authGeneration
    }

    private func isCurrentGeneration(_ generation: UInt64) -> Bool {
        authGeneration == generation
    }

    private func restoreIdleConnectionState() {
        if let info = serverInfo {
            connectionState = session != nil ? .connected(info) : .serverReachable(info)
        } else {
            connectionState = .disconnected
        }
    }

    private func saveReplacingSession(_ incoming: JellyfinSession) throws -> JellyfinSession {
        // A sign-in may win the race with launch restore. Preserve keys only for the same account.
        var scope = savedAccountScope
        if scope == nil, let old = try readSavedSession() {
            remember(old)
            scope = JellyfinAccountScope(session: old)
        }
        var session = incoming
        if let scope, JellyfinIdentity.sameStorageID(scope.serverID, incoming.serverID),
           JellyfinIdentity.sameStorageID(scope.userID, incoming.userID) {
            session = JellyfinSession(
                serverAddress: incoming.serverAddress, serverID: scope.serverID,
                serverName: incoming.serverName, serverVersion: incoming.serverVersion,
                userID: scope.userID, userName: incoming.userName, accessToken: incoming.accessToken,
                deviceID: incoming.deviceID, deviceName: incoming.deviceName
            )
        }
        try sessionStore.saveSession(session)
        remember(session)
        return session
    }

    private func persistSignIn(_ incoming: JellyfinSession) throws -> JellyfinSession {
        do {
            let previous = self.session
            let session = try saveReplacingSession(incoming)
            // Do not revoke an active login until the replacement is safely persisted.
            if let previous, previous.accessToken != session.accessToken {
                Task { await finishSignOut(previous) }
            }
            return session
        } catch {
            throw JellyfinClientError.keychainFailure("Unlock the device and try signing in again.")
        }
    }

    private func setSession(_ newSession: JellyfinSession?, offline: LibraryScope? = nil) {
        let changed = session != newSession
        let offlineChanged = offlineLibraryScope != offline
        offlineLibraryScope = offline
        session = newSession
        if let newSession {
            savedAccountScope = JellyfinAccountScope(session: newSession)
        } else if !hasRestorableSession {
            savedAccountScope = nil
        }
        if changed {
            onSessionChange?(newSession)
        }
        if offlineChanged { onOfflineLibraryChange?(offline) }
    }

    private static func isTransientPollError(_ error: JellyfinClientError) -> Bool {
        switch error {
        case .networkFailure:
            return true
        case let .httpError(code):
            return (500...599).contains(code)
        default:
            return false
        }
    }

    private static func defaultDeviceName() -> String {
        #if os(iOS)
        return UIDevice.current.userInterfaceIdiom == .pad ? "Toccata iPad" : "Toccata iPhone"
        #elseif os(macOS)
        return "Toccata Mac"
        #else
        return "Toccata"
        #endif
    }
}
