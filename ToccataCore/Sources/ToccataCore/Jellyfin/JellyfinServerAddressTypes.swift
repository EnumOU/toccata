import Foundation

/// Validation and normalization helpers for Jellyfin server identities.
public enum JellyfinServerIdentity: Sendable {
    /// Returns a trimmed, validated server identifier, or `nil` if the value is empty,
    /// contains only hyphens/whitespace, or uses the unverified `"unknown"` fallback.
    public static func normalizedServerID(_ raw: String?) -> String? {
        guard let raw else { return nil }
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        let compact = canonicalToken(trimmed)
        guard !compact.isEmpty, compact != "unknown" else {
            return nil
        }
        return trimmed
    }

    /// Canonical case- and hyphen-insensitive comparison key for Jellyfin GUIDs/IDs.
    public static func canonicalID(_ raw: String?) -> String? {
        guard let normalized = normalizedServerID(raw) else { return nil }
        return canonicalToken(normalized)
    }

    /// Returns `true` when `raw` is a usable Jellyfin server identity.
    public static func isValidServerID(_ raw: String?) -> Bool {
        normalizedServerID(raw) != nil
    }

    /// Compares two server IDs after validating both are non-empty and not `"unknown"`.
    public static func matches(_ lhs: String?, _ rhs: String?) -> Bool {
        guard let left = canonicalID(lhs), let right = canonicalID(rhs) else {
            return false
        }
        return left == right
    }

    fileprivate static func canonicalToken(_ raw: String) -> String {
        raw.trimmingCharacters(in: .whitespacesAndNewlines)
            .replacingOccurrences(of: "-", with: "")
            .lowercased()
    }
}

/// Stable account identity keyed by Jellyfin `(serverID, userID)`, independent of server URL/hostname.
public struct JellyfinAccountScope: Hashable, Codable, Sendable, CustomStringConvertible, CustomDebugStringConvertible {
    public let serverID: String
    public let userID: String

    public init(serverID: String, userID: String) {
        self.serverID = serverID.trimmingCharacters(in: .whitespacesAndNewlines)
        self.userID = userID.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// Creates a validated account scope from an active session, returning `nil` when either
    /// `serverID` is empty/`"unknown"` or `userID` is empty.
    public init?(session: JellyfinSession) {
        guard let validServerID = JellyfinServerIdentity.normalizedServerID(session.serverID) else {
            return nil
        }
        let trimmedUserID = session.userID.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedUserID.isEmpty else {
            return nil
        }
        self.serverID = validServerID
        self.userID = trimmedUserID
    }

    /// Whether this scope contains a verified server ID and a non-empty user ID.
    public var isValid: Bool {
        JellyfinServerIdentity.isValidServerID(serverID) && !userID.isEmpty
    }

    /// Collision-free persistence key derived solely from canonical `serverID` and `userID`.
    public var storageKey: String {
        let canonicalServer = JellyfinServerIdentity.canonicalToken(serverID)
        let canonicalUser = JellyfinServerIdentity.canonicalToken(userID)
        return "\(canonicalServer.utf8.count):\(canonicalServer)|\(canonicalUser.utf8.count):\(canonicalUser)"
    }

    /// Creates a library/download item key under this account scope.
    public func itemKey(itemID: String) -> JellyfinScopedItemKey {
        JellyfinScopedItemKey(scope: self, itemID: itemID)
    }

    public static func == (lhs: JellyfinAccountScope, rhs: JellyfinAccountScope) -> Bool {
        JellyfinServerIdentity.canonicalToken(lhs.serverID) == JellyfinServerIdentity.canonicalToken(rhs.serverID)
            && JellyfinServerIdentity.canonicalToken(lhs.userID) == JellyfinServerIdentity.canonicalToken(rhs.userID)
    }

    public func hash(into hasher: inout Hasher) {
        hasher.combine(JellyfinServerIdentity.canonicalToken(serverID))
        hasher.combine(JellyfinServerIdentity.canonicalToken(userID))
    }

    public var description: String {
        "JellyfinAccountScope(serverID: <redacted>, userID: <redacted>)"
    }

    public var debugDescription: String { description }
}

/// Stable library and download record identity keyed by `(serverID, userID, itemID)`.
/// Switching between primary and alternate addresses for the same server keeps this key identical.
public struct JellyfinScopedItemKey: Hashable, Codable, Sendable, CustomStringConvertible, CustomDebugStringConvertible {
    public let scope: JellyfinAccountScope
    public let itemID: String

    public init(scope: JellyfinAccountScope, itemID: String) {
        self.scope = scope
        self.itemID = itemID.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    public init?(session: JellyfinSession, itemID: String) {
        guard let scope = JellyfinAccountScope(session: session) else { return nil }
        let trimmedItemID = itemID.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedItemID.isEmpty else { return nil }
        self.scope = scope
        self.itemID = trimmedItemID
    }

    public var canonicalKey: String {
        "\(scope.storageKey)|\(itemID.utf8.count):\(itemID)"
    }

    public var description: String {
        "JellyfinScopedItemKey(itemID: \(itemID))"
    }

    public var debugDescription: String { description }
}

/// Configured address slot for a Jellyfin server account.
public enum JellyfinAddressSlot: String, CaseIterable, Codable, Hashable, Sendable, Identifiable {
    case primary
    case alternate

    public var id: Self { self }

    public var displayName: String {
        switch self {
        case .primary: String(localized: "Primary")
        case .alternate: String(localized: "Alternate")
        }
    }

    public var opposite: JellyfinAddressSlot {
        switch self {
        case .primary: .alternate
        case .alternate: .primary
        }
    }
}

/// Scoped primary and optional alternate server addresses for a single Jellyfin account.
/// Contains no credentials and redacts addresses in log descriptions.
public struct JellyfinServerAddressConfiguration: Equatable, Hashable, Sendable, CustomStringConvertible, CustomDebugStringConvertible {
    public let scope: JellyfinAccountScope
    public let primary: JellyfinServerAddress
    public let alternate: JellyfinServerAddress?
    public let activeSlot: JellyfinAddressSlot

    public init(
        scope: JellyfinAccountScope,
        primary: JellyfinServerAddress,
        alternate: JellyfinServerAddress? = nil,
        activeSlot: JellyfinAddressSlot = .primary
    ) {
        self.scope = scope
        self.primary = primary
        self.alternate = alternate
        self.activeSlot = (activeSlot == .alternate && alternate != nil) ? .alternate : .primary
    }

    public var activeAddress: JellyfinServerAddress {
        switch activeSlot {
        case .primary:
            return primary
        case .alternate:
            return alternate ?? primary
        }
    }

    public var inactiveSlot: JellyfinAddressSlot {
        activeSlot.opposite
    }

    public var inactiveAddress: JellyfinServerAddress? {
        address(for: inactiveSlot)
    }

    public var canSwitch: Bool {
        alternate != nil
    }

    public func address(for slot: JellyfinAddressSlot) -> JellyfinServerAddress? {
        switch slot {
        case .primary: primary
        case .alternate: alternate
        }
    }

    public var description: String {
        let altSummary = alternate?.redactedSummary ?? "none"
        return "JellyfinServerAddressConfiguration(active: \(activeSlot.rawValue), primary: \(primary.redactedSummary), alternate: \(altSummary))"
    }

    public var debugDescription: String { description }
}

/// Verified public identity returned by `GET /System/Info/Public` without authentication.
public struct JellyfinPublicServerIdentity: Equatable, Hashable, Sendable, CustomStringConvertible, CustomDebugStringConvertible {
    public let serverID: String
    public let serverName: String?
    public let version: String?
    public let address: JellyfinServerAddress

    public init(
        serverID: String,
        serverName: String?,
        version: String?,
        address: JellyfinServerAddress
    ) {
        self.serverID = serverID
        self.serverName = serverName
        self.version = version
        self.address = address
    }

    public var description: String {
        "JellyfinPublicServerIdentity(name: \(serverName ?? "Unknown"), version: \(version ?? "Unknown"), address: \(address.redactedSummary))"
    }

    public var debugDescription: String { description }
}

/// Outcome of a verified address transition.
public struct JellyfinAddressSwitchResult: Equatable, Sendable {
    public let scope: JellyfinAccountScope
    public let previousSession: JellyfinSession
    public let session: JellyfinSession
    public let configuration: JellyfinServerAddressConfiguration
    public let verifiedIdentity: JellyfinPublicServerIdentity

    public init(
        scope: JellyfinAccountScope,
        previousSession: JellyfinSession,
        session: JellyfinSession,
        configuration: JellyfinServerAddressConfiguration,
        verifiedIdentity: JellyfinPublicServerIdentity
    ) {
        self.scope = scope
        self.previousSession = previousSession
        self.session = session
        self.configuration = configuration
        self.verifiedIdentity = verifiedIdentity
    }

    /// Verifies that the switched session kept server/user/device identity and access token intact.
    public var preservesAccountIdentity: Bool {
        JellyfinServerIdentity.matches(previousSession.serverID, session.serverID)
            && previousSession.userID == session.userID
            && previousSession.userName == session.userName
            && previousSession.accessToken == session.accessToken
            && previousSession.deviceID == session.deviceID
            && previousSession.deviceName == session.deviceName
    }
}

/// Errors produced while configuring, verifying, or switching Jellyfin server addresses.
/// Descriptions intentionally exclude raw hostnames, ports, paths, and credentials.
public enum JellyfinAddressSwitchError: Error, LocalizedError, Equatable, Sendable {
    case invalidServerAddress(String)
    case duplicateAddress
    case alternateAddressNotConfigured
    case cannotModifyActiveAddress
    case missingExpectedServerIdentity
    case missingDestinationServerIdentity
    case serverIdentityMismatch(expectedServerName: String?, actualServerName: String?)
    case crossOriginRedirectRejected
    case redirectRejected
    case endpointNotFound
    case httpError(Int)
    case invalidResponse
    case networkFailure
    case cancelled
    case switchInProgress
    case staleTransition
    case commitFailed(String)

    public var errorDescription: String? {
        switch self {
        case let .invalidServerAddress(reason):
            return reason
        case .duplicateAddress:
            return String(localized: "Alternate address must be different from the primary address.")
        case .alternateAddressNotConfigured:
            return String(localized: "Save an alternate server address before switching.")
        case .cannotModifyActiveAddress:
            return String(localized: "Switch to the other address before editing or removing the active address.")
        case .missingExpectedServerIdentity:
            return String(localized: "The active session does not have a verified server identity, so address switching is unavailable.")
        case .missingDestinationServerIdentity:
            return String(localized: "The target address did not report a valid Jellyfin server ID. Your session was kept unchanged.")
        case let .serverIdentityMismatch(expectedServerName, actualServerName):
            let expected = expectedServerName?.trimmingCharacters(in: .whitespacesAndNewlines)
            let actual = actualServerName?.trimmingCharacters(in: .whitespacesAndNewlines)
            if let actual, !actual.isEmpty, let expected, !expected.isEmpty, actual != expected {
                return String(localized: "That address belongs to \"\(actual)\" instead of \"\(expected)\". Your account and credentials were not shared.")
            }
            return String(localized: "That address belongs to a different Jellyfin server. Your account and credentials were not shared.")
        case .crossOriginRedirectRejected:
            return String(localized: "The target address redirected to a different server origin during verification. Your account and credentials were not shared.")
        case .redirectRejected:
            return String(localized: "The target address redirected during verification. Enter the final Jellyfin address directly.")
        case .endpointNotFound:
            return String(localized: "Jellyfin public server info was not found at that address. Check the port and base path.")
        case let .httpError(code):
            return String(localized: "The target address returned HTTP \(code) while verifying server identity.")
        case .invalidResponse:
            return String(localized: "The target address did not return a valid Jellyfin public server info response.")
        case .networkFailure:
            return String(localized: "Could not reach the target server address. Check your network connection, port, and base path.")
        case .cancelled:
            return String(localized: "Server address switch was cancelled.")
        case .switchInProgress:
            return String(localized: "A server address switch is already in progress.")
        case .staleTransition:
            return String(localized: "The session or server addresses changed during verification. Try switching again.")
        case let .commitFailed(reason):
            return reason
        }
    }
}

public extension JellyfinServerAddress {
    /// Non-redacted normalized URL string for Settings editing/display only.
    /// Do not log or include in diagnostics; use `redactedSummary` / `description` for logs.
    var displayString: String {
        baseURL.absoluteString
    }

    /// Compares scheme, host (case-insensitive), effective port, and exact normalized base path.
    func isEquivalent(to other: JellyfinServerAddress) -> Bool {
        let lhsScheme = baseURL.scheme?.lowercased()
        let rhsScheme = other.baseURL.scheme?.lowercased()
        guard lhsScheme == rhsScheme else { return false }

        let lhsHost = baseURL.host?.lowercased()
        let rhsHost = other.baseURL.host?.lowercased()
        guard lhsHost == rhsHost else { return false }

        let defaultPort = (lhsScheme == "https") ? 443 : 80
        let lhsPort = baseURL.port ?? defaultPort
        let rhsPort = other.baseURL.port ?? defaultPort
        guard lhsPort == rhsPort else { return false }

        return normalizedBasePath == other.normalizedBasePath
    }
}
