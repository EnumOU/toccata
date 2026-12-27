import Foundation
import Synchronization

/// Coordinates scoped primary/alternate Jellyfin server addresses and unauthenticated
/// public server identity verification prior to reusing an authenticated session.
public final class JellyfinServerAddressManager: Sendable {
    public static let shared = JellyfinServerAddressManager(store: UserDefaultsJellyfinServerAddressStore.shared)

    public let store: any JellyfinServerAddressStoring
    // Each pending switch retains its place until its caller has finished, even after invalidation.
    private let transitions = Mutex<[JellyfinAccountScope: Transition]>([:])

    private enum Transition {
        case verifying, committing, invalidated
    }

    public init(store: any JellyfinServerAddressStoring = UserDefaultsJellyfinServerAddressStore.shared) {
        self.store = store
    }

    // MARK: - Scoped Configuration

    /// Loads the scoped address configuration for `session`, reconciling the active slot
    /// with `session.serverAddress` without mutating stored credentials or other accounts.
    public func configuration(for session: JellyfinSession) throws -> JellyfinServerAddressConfiguration {
        let scope = try validatedScope(for: session)
        guard let stored = store.configuration(for: scope) else {
            return JellyfinServerAddressConfiguration(
                scope: scope,
                primary: session.serverAddress,
                alternate: nil,
                activeSlot: .primary
            )
        }

        if session.serverAddress.isEquivalent(to: stored.primary) {
            return JellyfinServerAddressConfiguration(
                scope: scope,
                primary: stored.primary,
                alternate: stored.alternate,
                activeSlot: .primary
            )
        }

        if let alternate = stored.alternate, session.serverAddress.isEquivalent(to: alternate) {
            return JellyfinServerAddressConfiguration(
                scope: scope,
                primary: stored.primary,
                alternate: alternate,
                activeSlot: .alternate
            )
        }

        // Session was re-authenticated at a new address not matching prior primary/alternate.
        let preservedAlternate = stored.alternate.flatMap {
            $0.isEquivalent(to: session.serverAddress) ? nil : $0
        }
        return JellyfinServerAddressConfiguration(
            scope: scope,
            primary: session.serverAddress,
            alternate: preservedAlternate,
            activeSlot: .primary
        )
    }

    /// Saves or updates the scoped alternate address for `session`.
    /// Validates syntax, port/base path, absence of embedded credentials, and non-equivalence with primary.
    /// Does not require network connectivity and never sends credentials.
    @discardableResult
    public func saveAlternateAddress(
        _ rawString: String,
        for session: JellyfinSession
    ) throws -> JellyfinServerAddressConfiguration {
        try transitions.withLock { transitions in
            let current = try configuration(for: session)
            try Self.requireEditable(transitions[current.scope])
            let parsed = try parseAddress(rawString)

            if parsed.isEquivalent(to: current.primary) {
                throw JellyfinAddressSwitchError.duplicateAddress
            }
            if current.activeSlot == .alternate, !parsed.isEquivalent(to: current.activeAddress) {
                throw JellyfinAddressSwitchError.cannotModifyActiveAddress
            }

            let updated = JellyfinServerAddressConfiguration(
                scope: current.scope,
                primary: current.primary,
                alternate: parsed,
                activeSlot: current.activeSlot
            )
            try store.save(updated)
            if transitions[current.scope] == .verifying { transitions[current.scope] = .invalidated }
            return updated
        }
    }

    /// Removes the scoped alternate address for `session`.
    /// Disallowed while the alternate address is actively in use so the session stays consistent.
    @discardableResult
    public func removeAlternateAddress(for session: JellyfinSession) throws -> JellyfinServerAddressConfiguration {
        try transitions.withLock { transitions in
            let current = try configuration(for: session)
            try Self.requireEditable(transitions[current.scope])
            if current.activeSlot == .alternate {
                throw JellyfinAddressSwitchError.cannotModifyActiveAddress
            }
            let updated = JellyfinServerAddressConfiguration(
                scope: current.scope,
                primary: current.primary,
                alternate: nil,
                activeSlot: .primary
            )
            try store.save(updated)
            if transitions[current.scope] == .verifying { transitions[current.scope] = .invalidated }
            return updated
        }
    }

    /// Updates the scoped primary address while the alternate address is currently active.
    @discardableResult
    public func savePrimaryAddress(
        _ rawString: String,
        for session: JellyfinSession
    ) throws -> JellyfinServerAddressConfiguration {
        try transitions.withLock { transitions in
            let current = try configuration(for: session)
            try Self.requireEditable(transitions[current.scope])
            let parsed = try parseAddress(rawString)

            if let alternate = current.alternate, parsed.isEquivalent(to: alternate) {
                throw JellyfinAddressSwitchError.duplicateAddress
            }
            if current.activeSlot == .primary, !parsed.isEquivalent(to: current.activeAddress) {
                throw JellyfinAddressSwitchError.cannotModifyActiveAddress
            }

            let updated = JellyfinServerAddressConfiguration(
                scope: current.scope,
                primary: parsed,
                alternate: current.alternate,
                activeSlot: current.activeSlot
            )
            try store.save(updated)
            if transitions[current.scope] == .verifying { transitions[current.scope] = .invalidated }
            return updated
        }
    }

    // MARK: - Unauthenticated Server Identity Verification

    /// Verifies that `address` serves the same Jellyfin server (`expectedServerID`) using an
    /// unauthenticated `GET /System/Info/Public` request. Never sends tokens, headers, or cookies.
    public func verifyPublicIdentity(
        at address: JellyfinServerAddress,
        expectedServerID: String,
        expectedServerName: String? = nil,
        using client: JellyfinClient
    ) async throws -> JellyfinPublicServerIdentity {
        try await verifyPublicIdentity(
            at: address,
            expectedServerID: expectedServerID,
            expectedServerName: expectedServerName,
            transport: client.transport
        )
    }

    /// Verifies that `address` serves the same Jellyfin server (`expectedServerID`) using an
    /// unauthenticated `GET /System/Info/Public` request. An injected transport must
    /// return redirect responses without following them.
    public func verifyPublicIdentity(
        at address: JellyfinServerAddress,
        expectedServerID: String,
        expectedServerName: String? = nil,
        transport: any HTTPTransport
    ) async throws -> JellyfinPublicServerIdentity {
        guard let normalizedExpectedID = JellyfinServerIdentity.normalizedServerID(expectedServerID) else {
            throw JellyfinAddressSwitchError.missingExpectedServerIdentity
        }
        if Task.isCancelled {
            throw JellyfinAddressSwitchError.cancelled
        }

        let infoURL: URL
        do {
            infoURL = try address.endpointURL(path: "/System/Info/Public")
        } catch let error as JellyfinClientError {
            throw mapClientError(error)
        } catch {
            throw JellyfinAddressSwitchError.invalidServerAddress("Unable to construct server verification URL.")
        }

        // Strictly unauthenticated request: no Authorization header, no token headers, no query secrets, no cookies.
        var request = URLRequest(url: infoURL)
        request.httpMethod = "GET"
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        request.httpShouldHandleCookies = false

        let data: Data
        let response: HTTPURLResponse
        do {
            (data, response) = try await transport.dataWithoutRedirects(for: request)
        } catch is CancellationError {
            throw JellyfinAddressSwitchError.cancelled
        } catch let error as HTTPTransportError {
            if case .cancelled = error {
                throw JellyfinAddressSwitchError.cancelled
            }
            throw JellyfinAddressSwitchError.networkFailure
        } catch let error as URLError where error.code == .cancelled {
            throw JellyfinAddressSwitchError.cancelled
        } catch let error as JellyfinAddressSwitchError {
            throw error
        } catch let error as JellyfinClientError {
            throw mapClientError(error)
        } catch {
            if Task.isCancelled {
                throw JellyfinAddressSwitchError.cancelled
            }
            throw JellyfinAddressSwitchError.networkFailure
        }

        if Task.isCancelled {
            throw JellyfinAddressSwitchError.cancelled
        }

        // Prevent a hostile alternate host from spoofing identity by redirecting
        // the unauthenticated public info check to the real server's origin.
        if let responseURL = response.url, !HTTPRedirectPolicy.isSameOrigin(infoURL, responseURL) {
            throw JellyfinAddressSwitchError.crossOriginRedirectRejected
        }
        if (300...399).contains(response.statusCode) {
            if let location = response.value(forHTTPHeaderField: "Location"),
               let destination = URL(string: location, relativeTo: infoURL)?.absoluteURL,
               !HTTPRedirectPolicy.isSameOrigin(infoURL, destination) {
                throw JellyfinAddressSwitchError.crossOriginRedirectRejected
            }
            throw JellyfinAddressSwitchError.redirectRejected
        }

        guard (200...299).contains(response.statusCode) else {
            if response.statusCode == 404 {
                throw JellyfinAddressSwitchError.endpointNotFound
            }
            throw JellyfinAddressSwitchError.httpError(response.statusCode)
        }

        // A redirect proves the identity of the final URL, not of the address
        // that would receive the existing token on the next request.
        guard let responseURL = response.url else { throw JellyfinAddressSwitchError.invalidResponse }
        guard responseURL == infoURL else { throw JellyfinAddressSwitchError.redirectRejected }
        let decoded: PublicSystemInfoResponse
        do {
            decoded = try JSONDecoder().decode(PublicSystemInfoResponse.self, from: data)
        } catch {
            throw JellyfinAddressSwitchError.invalidResponse
        }

        guard let destinationID = JellyfinServerIdentity.normalizedServerID(decoded.Id) else {
            throw JellyfinAddressSwitchError.missingDestinationServerIdentity
        }

        let cleanActualName = cleanedOptionalString(decoded.ServerName)
        let cleanVersion = cleanedOptionalString(decoded.Version)

        guard JellyfinServerIdentity.matches(normalizedExpectedID, destinationID) else {
            throw JellyfinAddressSwitchError.serverIdentityMismatch(
                expectedServerName: cleanedOptionalString(expectedServerName),
                actualServerName: cleanActualName
            )
        }

        if Task.isCancelled {
            throw JellyfinAddressSwitchError.cancelled
        }

        return JellyfinPublicServerIdentity(
            serverID: destinationID,
            serverName: cleanActualName,
            version: cleanVersion,
            address: address
        )
    }

    // MARK: - Verified Switching

    /// Switches `session` to `slot` (`.primary` or `.alternate`) after verifying the destination
    /// server's public identity unauthenticated. Reuses existing account credentials and identity
    /// only after verification succeeds. The commit callback must check cancellation before
    /// changing the active session and return success once the session has been persisted.
    /// A callback that throws must leave the session unchanged.
    public func switchSession(
        _ session: JellyfinSession,
        to slot: JellyfinAddressSlot,
        using client: JellyfinClient,
        onCommit: (@Sendable (JellyfinSession) async throws -> Void)? = nil
    ) async throws -> JellyfinAddressSwitchResult {
        if Task.isCancelled {
            throw JellyfinAddressSwitchError.cancelled
        }

        let scope = try validatedScope(for: session)
        let (current, previousRecord, targetAddress) = try transitions.withLock { transitions in
            guard transitions[scope] == nil else {
                throw JellyfinAddressSwitchError.switchInProgress
            }
            let current = try configuration(for: session)
            guard let targetAddress = current.address(for: slot) else {
                throw JellyfinAddressSwitchError.alternateAddressNotConfigured
            }
            let record = store.configuration(for: scope)
            transitions[scope] = .verifying
            return (current, record, targetAddress)
        }
        defer { transitions.withLock { transitions in transitions[scope] = nil } }

        let verifiedIdentity = try await verifyPublicIdentity(
            at: targetAddress,
            expectedServerID: session.serverID,
            expectedServerName: session.serverName,
            transport: client.transport
        )

        if Task.isCancelled {
            throw JellyfinAddressSwitchError.cancelled
        }

        let switchedSession = JellyfinSession(
            serverAddress: targetAddress,
            serverID: session.serverID,
            serverName: verifiedIdentity.serverName ?? session.serverName,
            serverVersion: verifiedIdentity.version ?? session.serverVersion,
            userID: session.userID,
            userName: session.userName,
            accessToken: session.accessToken,
            deviceID: session.deviceID,
            deviceName: session.deviceName
        )

        let updatedConfig = JellyfinServerAddressConfiguration(
            scope: scope,
            primary: current.primary,
            alternate: current.alternate,
            activeSlot: slot
        )
        try transitions.withLock { transitions in
            guard !Task.isCancelled else { throw JellyfinAddressSwitchError.cancelled }
            guard transitions[scope] == .verifying, store.configuration(for: scope) == previousRecord else {
                throw JellyfinAddressSwitchError.staleTransition
            }
            try store.save(updatedConfig)
            transitions[scope] = .committing
        }

        if let onCommit {
            do {
                try Task.checkCancellation()
                guard transitions.withLock({ $0[scope] == .committing }) else {
                    throw JellyfinAddressSwitchError.staleTransition
                }
                try await onCommit(switchedSession)
            } catch {
                // Roll back our write only if sign-out or another owner has not replaced it.
                try? transitions.withLock { transitions in
                    if transitions[scope] == .committing, store.configuration(for: scope) == updatedConfig {
                        if let previousRecord {
                            try store.save(previousRecord)
                        } else {
                            store.removeConfiguration(for: scope)
                        }
                    }
                }
                if error is CancellationError || Task.isCancelled {
                    throw JellyfinAddressSwitchError.cancelled
                }
                if let error = error as? JellyfinAddressSwitchError { throw error }
                throw JellyfinAddressSwitchError.commitFailed(error.localizedDescription)
            }
        }

        // After the callback succeeds, cancellation must not roll back a persisted session.
        guard transitions.withLock({ $0[scope] == .committing }) else {
            throw JellyfinAddressSwitchError.staleTransition
        }

        return JellyfinAddressSwitchResult(
            scope: current.scope,
            previousSession: session,
            session: switchedSession,
            configuration: updatedConfig,
            verifiedIdentity: verifiedIdentity
        )
    }

    // MARK: - Sign-Out Cleanup

    /// Removes stored primary/alternate addresses for `session`'s `(serverID, userID)` scope.
    /// Call during sign-out so a subsequent account does not see or inherit the prior account's addresses.
    public func clearAddresses(for session: JellyfinSession) {
        guard let scope = JellyfinAccountScope(session: session) else { return }
        clearAddresses(for: scope)
    }

    /// Removes stored primary/alternate addresses for `scope`.
    public func clearAddresses(for scope: JellyfinAccountScope) {
        transitions.withLock { transitions in
            if transitions[scope] != nil { transitions[scope] = .invalidated }
            store.removeConfiguration(for: scope)
        }
    }

    /// Removes all stored server address configurations across all scopes.
    public func clearAllAddresses() {
        transitions.withLock { transitions in
            for scope in Array(transitions.keys) {
                transitions[scope] = .invalidated
            }
            store.removeAllConfigurations()
        }
    }

    /// Convenience sign-out cleanup using the shared manager and default store.
    public static func clearStoredAddresses(for session: JellyfinSession) {
        shared.clearAddresses(for: session)
    }

    // MARK: - Internal Helpers

    private func validatedScope(for session: JellyfinSession) throws -> JellyfinAccountScope {
        guard let scope = JellyfinAccountScope(session: session) else {
            throw JellyfinAddressSwitchError.missingExpectedServerIdentity
        }
        return scope
    }

    private func parseAddress(_ rawString: String) throws -> JellyfinServerAddress {
        do {
            return try JellyfinServerAddress(userInput: rawString)
        } catch let error as JellyfinClientError {
            throw mapClientError(error)
        } catch {
            throw JellyfinAddressSwitchError.invalidServerAddress("Enter a valid http:// or https:// server URL.")
        }
    }

    private func mapClientError(_ error: JellyfinClientError) -> JellyfinAddressSwitchError {
        switch error {
        case let .invalidServerAddress(reason):
            return .invalidServerAddress(reason)
        case .endpointNotFound:
            return .endpointNotFound
        case let .httpError(code):
            return .httpError(code)
        case .networkFailure:
            return .networkFailure
        default:
            return .invalidResponse
        }
    }

    private func cleanedOptionalString(_ value: String?) -> String? {
        guard let value else { return nil }
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }

    private static func requireEditable(_ transition: Transition?) throws {
        if transition == .committing {
            throw JellyfinAddressSwitchError.switchInProgress
        }
    }
}

private struct PublicSystemInfoResponse: Decodable {
    let Id: String?
    let ServerName: String?
    let Version: String?
}
