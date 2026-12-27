import Foundation

/// Severity level for structured diagnostic events.
public enum DiagnosticLevel: String, Codable, Hashable, Sendable, CaseIterable {
    case info
    case warning
    case error
}

/// High-level subsystem that emitted a diagnostic event.
public enum DiagnosticCategory: String, Codable, Hashable, Sendable, CaseIterable {
    case sync
    case connection
    case playback
    case transfer
    case account
    case diagnostics
}

/// Closed allow-list of structured diagnostic event codes.
/// Arbitrary free-form messages are intentionally disallowed.
public enum DiagnosticEventCode: String, Codable, Hashable, Sendable, CaseIterable {
    case syncStarted = "sync.started"
    case syncPageCompleted = "sync.page_completed"
    case syncItemTypeFailed = "sync.item_type_failed"
    case syncCompleted = "sync.completed"
    case syncFailed = "sync.failed"
    case syncCancelled = "sync.cancelled"
    case syncRetried = "sync.retried"

    case signOutStarted = "account.sign_out.started"
    case signOutStepCompleted = "account.sign_out.step_completed"
    case signOutStepFailed = "account.sign_out.step_failed"
    case signOutCompleted = "account.sign_out.completed"
    case accountSessionActivated = "account.session.activated"
    case staleCallbackDropped = "account.stale_callback_dropped"

    case playbackStoppedForSignOut = "playback.stopped_for_sign_out"
    case transfersCancelledForSignOut = "transfer.cancelled_for_sign_out"

    case logExported = "diagnostics.log_exported"
    case logsCleared = "diagnostics.logs_cleared"
    case supportDraftPrepared = "diagnostics.support_draft_prepared"
}

/// Closed allow-list of item types isolated during Jellyfin library synchronization.
public enum SyncDiagnosticItemType: String, Codable, Hashable, Sendable, CaseIterable, Identifiable {
    case albums
    case artists
    case tracks
    case playlists
    case genres
    case favorites
    case artwork
    case metadata
    case unknown

    public var id: String { rawValue }

    public var displayName: String {
        switch self {
        case .albums: String(localized: "Albums")
        case .artists: String(localized: "Artists")
        case .tracks: String(localized: "Tracks")
        case .playlists: String(localized: "Playlists")
        case .genres: String(localized: "Genres")
        case .favorites: String(localized: "Favorites")
        case .artwork: String(localized: "Artwork")
        case .metadata: String(localized: "Metadata")
        case .unknown: String(localized: "Library Items")
        }
    }
}

/// Closed allow-list of URL schemes that may appear in diagnostics.
public enum SanitizedScheme: String, Codable, Hashable, Sendable {
    case http
    case https
    case unknown

    public init(rawScheme: String?) {
        switch rawScheme?.lowercased() {
        case "http": self = .http
        case "https": self = .https
        default: self = .unknown
        }
    }
}

/// Closed allow-list of transport-level failure categories (never raw error text or URLs).
public enum TransportFailureKind: String, Codable, Hashable, Sendable {
    case offline
    case timeout
    case dnsLookupFailed = "dns_lookup_failed"
    case cannotConnect = "cannot_connect"
    case tlsHandshakeFailed = "tls_handshake_failed"
    case cancelled
    case other
}

/// Closed allow-list of payload decoding failure categories (never raw keys/paths or payload excerpts).
public enum DecodingFailureKind: String, Codable, Hashable, Sendable {
    case missingKey = "missing_key"
    case typeMismatch = "type_mismatch"
    case corruptedData = "corrupted_data"
    case valueNotFound = "value_not_found"
    case unexpectedSchema = "unexpected_schema"
}

/// Closed allow-list of sign-out cleanup steps.
public enum SignOutCleanupStep: String, Codable, Hashable, Sendable, CaseIterable, Identifiable {
    case invalidateEpoch = "invalidate_epoch"
    case cancelSync = "cancel_sync"
    case cancelTransfers = "cancel_transfers"
    case stopPlayback = "stop_playback"
    case clearCredentials = "clear_credentials"
    case clearSearchState = "clear_search_state"
    case clearWidgetState = "clear_widget_state"
    case clearAccountStorage = "clear_account_storage"
    case clearDiagnosticsActivity = "clear_diagnostics_activity"
    case notifyServerLogout = "notify_server_logout"

    public var id: String { rawValue }

    public var displayName: String {
        switch self {
        case .invalidateEpoch: String(localized: "Invalidate Active Session")
        case .cancelSync: String(localized: "Cancel Library Sync")
        case .cancelTransfers: String(localized: "Cancel Active Transfers")
        case .stopPlayback: String(localized: "Stop Playback")
        case .clearCredentials: String(localized: "Remove Credentials")
        case .clearSearchState: String(localized: "Clear Search State")
        case .clearWidgetState: String(localized: "Clear Widget State")
        case .clearAccountStorage: String(localized: "Clear Account Storage")
        case .clearDiagnosticsActivity: String(localized: "Clear Account Diagnostics")
        case .notifyServerLogout: String(localized: "Notify Server Sign-Out")
        }
    }
}

/// Outcome of an individual sign-out cleanup step.
public enum CleanupStepOutcome: String, Codable, Hashable, Sendable {
    case succeeded
    case skipped
    case failed
}

/// Closed allow-list of Apple platforms for non-identifying environment headers.
public enum SanitizedPlatform: String, Codable, Hashable, Sendable {
    case iOS
    case iPadOS
    case macOS
    case unknown
}

/// Numeric-only version wrapper (e.g. `0.1.0`, `27.2.1`, `10.10.7`). Rejects arbitrary text.
public struct SanitizedVersion: Hashable, Sendable, Codable, CustomStringConvertible {
    public let value: String

    public init(raw: String?) {
        self.value = DiagnosticRedactor.sanitizeVersion(raw)
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.singleValueContainer()
        let raw = try container.decode(String.self)
        self.value = DiagnosticRedactor.sanitizeVersion(raw)
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.singleValueContainer()
        try container.encode(value)
    }

    public var description: String { value }
}

/// Digits-only build number wrapper. Rejects arbitrary text or git/signing identifiers.
public struct SanitizedBuildNumber: Hashable, Sendable, Codable, CustomStringConvertible {
    public let value: String

    public init(raw: String?) {
        self.value = DiagnosticRedactor.sanitizeBuildNumber(raw)
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.singleValueContainer()
        let raw = try container.decode(String.self)
        self.value = DiagnosticRedactor.sanitizeBuildNumber(raw)
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.singleValueContainer()
        try container.encode(value)
    }

    public var description: String { value }
}

/// Allow-listed structured diagnostic metadata fields.
/// Every case accepts only closed enums, validated numbers, or booleans so secrets,
/// URLs, hosts, usernames, tokens, signing material, and arbitrary error text cannot enter.
public enum DiagnosticField: Hashable, Sendable {
    case itemType(SyncDiagnosticItemType)
    case httpStatus(Int)
    case pageIndex(Int)
    case pageSize(Int)
    case itemCount(Int)
    case retryAttempt(Int)
    case durationMilliseconds(Int)
    case serverVersion(SanitizedVersion)
    case scheme(SanitizedScheme)
    case hasBasePath(Bool)
    case urlErrorCode(Int)
    case transportFailure(TransportFailureKind)
    case decodingFailure(DecodingFailureKind)
    case syncErrorKind(SyncDiagnosticErrorKind)
    case cleanupStep(SignOutCleanupStep)
    case cleanupOutcome(CleanupStepOutcome)
    case sessionEpoch(UInt64)
    case redactedExportIncludeLogs(Bool)

    public var key: String {
        switch self {
        case .itemType: "item_type"
        case .httpStatus: "http_status"
        case .pageIndex: "page_index"
        case .pageSize: "page_size"
        case .itemCount: "item_count"
        case .retryAttempt: "retry_attempt"
        case .durationMilliseconds: "duration_ms"
        case .serverVersion: "server_version"
        case .scheme: "scheme"
        case .hasBasePath: "has_base_path"
        case .urlErrorCode: "url_error_code"
        case .transportFailure: "transport_failure"
        case .decodingFailure: "decoding_failure"
        case .syncErrorKind: "sync_error_kind"
        case .cleanupStep: "cleanup_step"
        case .cleanupOutcome: "cleanup_outcome"
        case .sessionEpoch: "session_epoch"
        case .redactedExportIncludeLogs: "include_logs"
        }
    }

    public var renderedValue: String {
        switch self {
        case let .itemType(type):
            return type.rawValue
        case let .httpStatus(code):
            return (100...599).contains(code) ? String(code) : "invalid"
        case let .pageIndex(index):
            return String(max(0, index))
        case let .pageSize(size):
            return String(max(0, size))
        case let .itemCount(count):
            return String(max(0, count))
        case let .retryAttempt(attempt):
            return String(max(0, attempt))
        case let .durationMilliseconds(ms):
            return String(max(0, ms))
        case let .serverVersion(version):
            return version.value
        case let .scheme(scheme):
            return scheme.rawValue
        case let .hasBasePath(flag):
            return flag ? "true" : "false"
        case let .urlErrorCode(code):
            return String(code)
        case let .transportFailure(kind):
            return kind.rawValue
        case let .decodingFailure(kind):
            return kind.rawValue
        case let .syncErrorKind(kind):
            return kind.rawValue
        case let .cleanupStep(step):
            return step.rawValue
        case let .cleanupOutcome(outcome):
            return outcome.rawValue
        case let .sessionEpoch(epoch):
            return String(epoch)
        case let .redactedExportIncludeLogs(flag):
            return flag ? "true" : "false"
        }
    }
}

extension DiagnosticField: Codable {
    private enum CodingKeys: String, CodingKey {
        case key
        case value
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(key, forKey: .key)
        try container.encode(renderedValue, forKey: .value)
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let key = try container.decode(String.self, forKey: .key)
        let value = try container.decode(String.self, forKey: .value)

        switch key {
        case "item_type":
            self = .itemType(SyncDiagnosticItemType(rawValue: value) ?? .unknown)
        case "http_status":
            self = .httpStatus(Int(value) ?? 0)
        case "page_index":
            self = .pageIndex(Int(value) ?? 0)
        case "page_size":
            self = .pageSize(Int(value) ?? 0)
        case "item_count":
            self = .itemCount(Int(value) ?? 0)
        case "retry_attempt":
            self = .retryAttempt(Int(value) ?? 0)
        case "duration_ms":
            self = .durationMilliseconds(Int(value) ?? 0)
        case "server_version":
            self = .serverVersion(SanitizedVersion(raw: value))
        case "scheme":
            self = .scheme(SanitizedScheme(rawScheme: value))
        case "has_base_path":
            self = .hasBasePath(value == "true")
        case "url_error_code":
            self = .urlErrorCode(Int(value) ?? 0)
        case "transport_failure":
            self = .transportFailure(TransportFailureKind(rawValue: value) ?? .other)
        case "decoding_failure":
            self = .decodingFailure(DecodingFailureKind(rawValue: value) ?? .unexpectedSchema)
        case "sync_error_kind":
            self = .syncErrorKind(SyncDiagnosticErrorKind(rawValue: value) ?? .unknown)
        case "cleanup_step":
            self = .cleanupStep(SignOutCleanupStep(rawValue: value) ?? .invalidateEpoch)
        case "cleanup_outcome":
            self = .cleanupOutcome(CleanupStepOutcome(rawValue: value) ?? .failed)
        case "session_epoch":
            self = .sessionEpoch(UInt64(value) ?? 0)
        case "include_logs":
            self = .redactedExportIncludeLogs(value == "true")
        default:
            throw DecodingError.dataCorruptedError(
                forKey: .key,
                in: container,
                debugDescription: "Unknown diagnostic field key."
            )
        }
    }
}

/// Closed taxonomy of sync errors surfaced to the user with corrective actions.
public enum SyncDiagnosticErrorKind: String, Codable, Hashable, Sendable, CaseIterable {
    case unauthorized
    case serverUnreachable = "server_unreachable"
    case networkOffline = "network_offline"
    case timeout
    case tlsFailure = "tls_failure"
    case endpointNotFound = "endpoint_not_found"
    case serverError = "server_error"
    case rateLimited = "rate_limited"
    case partialItemTypeFailure = "partial_item_type_failure"
    case invalidResponse = "invalid_response"
    case serverIdentityMismatch = "server_identity_mismatch"
    case storageFailure = "storage_failure"
    case cancelled
    case unknown
}

/// Actionable recovery step presented alongside a sync error.
public enum SyncCorrectiveAction: String, Codable, Hashable, Sendable, CaseIterable, Identifiable {
    case retrySync = "retry_sync"
    case retryFailedItemTypes = "retry_failed_item_types"
    case signInAgain = "sign_in_again"
    case switchServerAddress = "switch_server_address"
    case openServerSettings = "open_server_settings"
    case verifyServerAddressAndBasePath = "verify_server_address_and_base_path"
    case verifyServerTLSAndAddress = "verify_server_tls_and_address"
    case checkNetworkConnection = "check_network_connection"
    case checkServerStatus = "check_server_status"
    case checkServerVersion = "check_server_version"
    case freeDeviceStorage = "free_device_storage"
    case exportDiagnostics = "export_diagnostics"

    public var id: String { rawValue }

    public var title: String {
        switch self {
        case .retrySync: String(localized: "Retry Sync")
        case .retryFailedItemTypes: String(localized: "Retry Failed Items")
        case .signInAgain: String(localized: "Sign In Again")
        case .switchServerAddress: String(localized: "Switch Server Address")
        case .openServerSettings: String(localized: "Review Server Settings")
        case .verifyServerAddressAndBasePath: String(localized: "Check Address & Base Path")
        case .verifyServerTLSAndAddress: String(localized: "Check HTTPS Certificate")
        case .checkNetworkConnection: String(localized: "Check Network Connection")
        case .checkServerStatus: String(localized: "Check Jellyfin Server")
        case .checkServerVersion: String(localized: "Verify Jellyfin Version")
        case .freeDeviceStorage: String(localized: "Free Device Storage")
        case .exportDiagnostics: String(localized: "Export Redacted Logs")
        }
    }

    public var guidance: String {
        switch self {
        case .retrySync:
            return String(localized: "Run library synchronization again. Existing synced records remain intact until a scan completes.")
        case .retryFailedItemTypes:
            return String(localized: "Retry only the library item type that failed without discarding other synced sections.")
        case .signInAgain:
            return String(localized: "Your Jellyfin session expired or was revoked. Sign in again to refresh credentials.")
        case .switchServerAddress:
            return String(localized: "Switch to your alternate Jellyfin server address if the active network cannot reach this one.")
        case .openServerSettings:
            return String(localized: "Open server connection settings to verify protocol, host, port, and base path.")
        case .verifyServerAddressAndBasePath:
            return String(localized: "Confirm the configured Jellyfin server address and reverse-proxy base path match your server.")
        case .verifyServerTLSAndAddress:
            return String(localized: "Verify that your server's TLS certificate is valid and trusted by this device.")
        case .checkNetworkConnection:
            return String(localized: "Verify Wi-Fi, cellular, or local network access and try again.")
        case .checkServerStatus:
            return String(localized: "Confirm the Jellyfin server is running and healthy, then retry.")
        case .checkServerVersion:
            return String(localized: "Check that your Jellyfin server version is up to date and returning standard API responses.")
        case .freeDeviceStorage:
            return String(localized: "Free local storage space so Toccata can save updated library records.")
        case .exportDiagnostics:
            return String(localized: "Export redacted diagnostic logs to inspect sync event codes or share with support.")
        }
    }

    public var systemImage: String {
        switch self {
        case .retrySync, .retryFailedItemTypes: "arrow.clockwise"
        case .signInAgain: "person.badge.key"
        case .switchServerAddress: "arrow.left.arrow.right"
        case .openServerSettings, .verifyServerAddressAndBasePath: "server.rack"
        case .verifyServerTLSAndAddress: "lock.trianglebadge.exclamationmark"
        case .checkNetworkConnection: "wifi.exclamationmark"
        case .checkServerStatus: "exclamationmark.icloud"
        case .checkServerVersion: "info.circle"
        case .freeDeviceStorage: "internaldrive"
        case .exportDiagnostics: "square.and.arrow.up"
        }
    }

    /// Indicates whether the UI should render this corrective action as an interactive trigger button.
    public var isExecutable: Bool {
        switch self {
        case .retrySync, .retryFailedItemTypes, .signInAgain, .switchServerAddress, .openServerSettings, .exportDiagnostics:
            return true
        case .verifyServerAddressAndBasePath, .verifyServerTLSAndAddress, .checkNetworkConnection, .checkServerStatus, .checkServerVersion, .freeDeviceStorage:
            return false
        }
    }
}

/// Sanitized, structured sync error suitable for both UI display and redacted log export.
/// Never stores raw server responses, private URLs, credentials, or arbitrary error descriptions.
public struct SyncDiagnosticError: Identifiable, Hashable, Sendable, Codable {
    public let id: UUID
    public let timestamp: Date
    public let kind: SyncDiagnosticErrorKind
    public let itemType: SyncDiagnosticItemType?
    public let httpStatus: Int?
    public let pageIndex: Int?
    public let transportFailure: TransportFailureKind?

    public init(
        id: UUID = UUID(),
        timestamp: Date = Date(),
        kind: SyncDiagnosticErrorKind,
        itemType: SyncDiagnosticItemType? = nil,
        httpStatus: Int? = nil,
        pageIndex: Int? = nil,
        transportFailure: TransportFailureKind? = nil
    ) {
        self.id = id
        self.timestamp = timestamp
        self.kind = kind
        self.itemType = itemType
        if let httpStatus, (100...599).contains(httpStatus) {
            self.httpStatus = httpStatus
        } else {
            self.httpStatus = nil
        }
        self.pageIndex = pageIndex.map { max(0, $0) }
        self.transportFailure = transportFailure
    }

    public var isRetryable: Bool {
        switch kind {
        case .serverUnreachable, .networkOffline, .timeout, .serverError, .rateLimited,
             .partialItemTypeFailure, .invalidResponse, .storageFailure, .cancelled, .unknown:
            return true
        case .unauthorized, .tlsFailure, .endpointNotFound, .serverIdentityMismatch:
            return false
        }
    }

    public var title: String {
        let base: String = switch kind {
        case .unauthorized: String(localized: "Authentication Required")
        case .serverUnreachable: String(localized: "Server Unreachable")
        case .networkOffline: String(localized: "Device Offline")
        case .timeout: String(localized: "Sync Timed Out")
        case .tlsFailure: String(localized: "Secure Connection Failed")
        case .endpointNotFound: String(localized: "Jellyfin Endpoint Not Found")
        case .serverError: String(localized: "Server Returned an Error")
        case .rateLimited: String(localized: "Server Rate Limit Reached")
        case .partialItemTypeFailure: String(localized: "Partial Sync Failure")
        case .invalidResponse: String(localized: "Unexpected Server Response")
        case .serverIdentityMismatch: String(localized: "Server Identity Mismatch")
        case .storageFailure: String(localized: "Local Storage Error")
        case .cancelled: String(localized: "Sync Cancelled")
        case .unknown: String(localized: "Sync Failed")
        }
        if let itemType {
            return String(localized: "\(base) (\(itemType.displayName))")
        }
        return base
    }

    public var summary: String {
        var details: String = switch kind {
        case .unauthorized:
            String(localized: "The Jellyfin server rejected the current session. Sign in again to resume syncing.")
        case .serverUnreachable:
            String(localized: "Toccata could not connect to the configured Jellyfin server.")
        case .networkOffline:
            String(localized: "No network connection is available to reach your Jellyfin server.")
        case .timeout:
            String(localized: "The Jellyfin server did not finish responding before the request timed out.")
        case .tlsFailure:
            String(localized: "A secure HTTPS connection to the server could not be established.")
        case .endpointNotFound:
            String(localized: "The expected Jellyfin API endpoint was not found. Check the configured address and base path.")
        case .serverError:
            String(localized: "The Jellyfin server reported an internal error while preparing library items.")
        case .rateLimited:
            String(localized: "The server temporarily limited sync requests. Wait briefly and retry.")
        case .partialItemTypeFailure:
            String(localized: "Some library items could not be synchronized. Previously synced data was kept.")
        case .invalidResponse:
            String(localized: "The server returned library data that Toccata could not decode.")
        case .serverIdentityMismatch:
            String(localized: "The selected address belongs to a different Jellyfin server than the active account.")
        case .storageFailure:
            String(localized: "Toccata could not write synchronized library records to local storage.")
        case .cancelled:
            String(localized: "Synchronization stopped before completing.")
        case .unknown:
            String(localized: "An unexpected sync error occurred. Previously synced data was preserved.")
        }

        var qualifiers: [String] = []
        if let httpStatus {
            qualifiers.append(String(localized: "HTTP \(httpStatus)"))
        }
        if let pageIndex {
            qualifiers.append(String(localized: "Page \(pageIndex + 1)"))
        }
        if !qualifiers.isEmpty {
            details += " [\(qualifiers.joined(separator: " · "))]"
        }
        return details
    }

    public var correctiveActions: [SyncCorrectiveAction] {
        switch kind {
        case .unauthorized:
            return [.signInAgain, .openServerSettings]
        case .serverUnreachable:
            return [.retrySync, .switchServerAddress, .checkNetworkConnection]
        case .networkOffline:
            return [.checkNetworkConnection, .retrySync]
        case .timeout:
            return [.retrySync, .switchServerAddress]
        case .tlsFailure:
            return [.verifyServerTLSAndAddress, .openServerSettings]
        case .endpointNotFound:
            return [.verifyServerAddressAndBasePath, .openServerSettings]
        case .serverError:
            return [.retrySync, .checkServerStatus, .exportDiagnostics]
        case .rateLimited:
            return [.retrySync]
        case .partialItemTypeFailure:
            return itemType != nil ? [.retryFailedItemTypes, .retrySync] : [.retrySync]
        case .invalidResponse:
            return [.checkServerVersion, .retrySync, .exportDiagnostics]
        case .serverIdentityMismatch:
            return [.switchServerAddress, .verifyServerAddressAndBasePath]
        case .storageFailure:
            return [.freeDeviceStorage, .retrySync]
        case .cancelled:
            return [.retrySync]
        case .unknown:
            return [.retrySync, .exportDiagnostics]
        }
    }

    /// Converts this sync error into allow-listed diagnostic fields for structured logging.
    public func diagnosticFields() -> [DiagnosticField] {
        var result: [DiagnosticField] = [.syncErrorKind(kind)]
        if let itemType {
            result.append(.itemType(itemType))
        }
        if let httpStatus {
            result.append(.httpStatus(httpStatus))
        }
        if let pageIndex {
            result.append(.pageIndex(pageIndex))
        }
        if let transportFailure {
            result.append(.transportFailure(transportFailure))
        }
        return result
    }
}

/// A single allow-listed, sanitized diagnostic event.
public struct DiagnosticEvent: Identifiable, Hashable, Sendable, Codable, CustomStringConvertible, CustomDebugStringConvertible {
    public let id: UUID
    public let timestamp: Date
    public let level: DiagnosticLevel
    public let category: DiagnosticCategory
    public let code: DiagnosticEventCode
    public let fields: [DiagnosticField]

    public init(
        id: UUID = UUID(),
        timestamp: Date = Date(),
        level: DiagnosticLevel,
        category: DiagnosticCategory,
        code: DiagnosticEventCode,
        fields: [DiagnosticField] = []
    ) {
        self.id = id
        self.timestamp = timestamp
        self.level = level
        self.category = category
        self.code = code
        self.fields = fields
    }

    public var description: String {
        let iso = DiagnosticTimestampFormatter.string(from: timestamp)
        let fieldPart = fields.map { "\($0.key)=\($0.renderedValue)" }.joined(separator: " ")
        if fieldPart.isEmpty {
            return "[\(iso)] [\(level.rawValue.uppercased())] [\(category.rawValue)] \(code.rawValue)"
        }
        return "[\(iso)] [\(level.rawValue.uppercased())] [\(category.rawValue)] \(code.rawValue) \(fieldPart)"
    }

    public var debugDescription: String { description }
}

/// Non-identifying runtime environment header attached to exported diagnostic reports.
public struct DiagnosticEnvironmentContext: Hashable, Sendable, Codable {
    private enum CodingKeys: String, CodingKey {
        case appName, appVersion, buildNumber, platform, osVersion
    }

    public let appName: String
    public let appVersion: SanitizedVersion
    public let buildNumber: SanitizedBuildNumber
    public let platform: SanitizedPlatform
    public let osVersion: SanitizedVersion

    public init(
        appVersion: String?,
        buildNumber: String?,
        platform: SanitizedPlatform,
        osVersion: String?
    ) {
        self.appName = "Toccata"
        self.appVersion = SanitizedVersion(raw: appVersion)
        self.buildNumber = SanitizedBuildNumber(raw: buildNumber)
        self.platform = platform
        self.osVersion = SanitizedVersion(raw: osVersion)
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.appName = "Toccata"
        self.appVersion = try container.decode(SanitizedVersion.self, forKey: .appVersion)
        self.buildNumber = try container.decode(SanitizedBuildNumber.self, forKey: .buildNumber)
        self.platform = try container.decode(SanitizedPlatform.self, forKey: .platform)
        self.osVersion = try container.decode(SanitizedVersion.self, forKey: .osVersion)
    }

    /// Reads non-identifying version and platform metadata from the current runtime environment.
    public static func current(bundle: Bundle = .main, platform: SanitizedPlatform? = nil) -> DiagnosticEnvironmentContext {
        let info = bundle.infoDictionary
        let appVersion = info?["CFBundleShortVersionString"] as? String
        let buildNumber = info?["CFBundleVersion"] as? String

        let os = ProcessInfo.processInfo.operatingSystemVersion
        let osVersionString = os.patchVersion > 0
            ? "\(os.majorVersion).\(os.minorVersion).\(os.patchVersion)"
            : "\(os.majorVersion).\(os.minorVersion)"

        let resolvedPlatform: SanitizedPlatform
        if let platform {
            resolvedPlatform = platform
        } else {
            #if os(macOS)
            resolvedPlatform = .macOS
            #elseif os(iOS)
            resolvedPlatform = .iOS
            #else
            resolvedPlatform = .unknown
            #endif
        }

        return DiagnosticEnvironmentContext(
            appVersion: appVersion,
            buildNumber: buildNumber,
            platform: resolvedPlatform,
            osVersion: osVersionString
        )
    }
}

/// Thread-safe ISO-8601 UTC timestamp formatter for exported diagnostics.
public enum DiagnosticTimestampFormatter {
    public static func string(from date: Date) -> String {
        date.formatted(
            .iso8601
                .year()
                .month()
                .day()
                .time(includingFractionalSeconds: false)
                .timeSeparator(.colon)
        )
    }

    public static func filenameStamp(from date: Date) -> String {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(secondsFromGMT: 0) ?? .gmt
        let c = calendar.dateComponents([.year, .month, .day, .hour, .minute, .second], from: date)
        return String(
            format: "%04d%02d%02d-%02d%02d%02dZ",
            c.year ?? 1970,
            c.month ?? 1,
            c.day ?? 1,
            c.hour ?? 0,
            c.minute ?? 0,
            c.second ?? 0
        )
    }
}
