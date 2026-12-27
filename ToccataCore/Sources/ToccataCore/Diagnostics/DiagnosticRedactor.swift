import Foundation

/// Allow-list error classifier and defense-in-depth redactor for Toccata diagnostics.
///
/// Primary guarantee:
/// - `DiagnosticEvent` and `SyncDiagnosticError` accept only closed enums and validated numeric fields.
/// - `classifyError(_:)` converts arbitrary Swift/Foundation/Jellyfin errors into closed codes and
///   discards arbitrary `localizedDescription`, `userInfo`, URLs, headers, and server payloads.
///
/// Defense-in-depth guarantee:
/// - `redactFreeTextForSafety(_:)` scrubs any accidental secrets, private URLs, IP addresses,
///   hostnames, credentials, emails, local filesystem user paths, or signing material before export.
public enum DiagnosticRedactor {

    // MARK: - Strict Input Sanitizers

    /// Accepts only strict numeric dotted versions (`1.2`, `10.10.7`, `27.2.1`); otherwise `"unknown"`.
    public static func sanitizeVersion(_ raw: String?) -> String {
        guard let raw else { return "unknown" }
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, trimmed.count <= 24 else { return "unknown" }
        let parts = trimmed.split(separator: ".", omittingEmptySubsequences: false)
        guard (1...4).contains(parts.count) else { return "unknown" }
        for part in parts {
            guard !part.isEmpty, part.count <= 6, part.allSatisfy(\.isASCII), part.allSatisfy(\.isNumber) else {
                return "unknown"
            }
        }
        return trimmed
    }

    /// Accepts only digits-only build numbers (`1`, `42`, `20261214`); otherwise `"unknown"`.
    public static func sanitizeBuildNumber(_ raw: String?) -> String {
        guard let raw else { return "unknown" }
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, trimmed.count <= 16, trimmed.allSatisfy(\.isASCII), trimmed.allSatisfy(\.isNumber) else {
            return "unknown"
        }
        return trimmed
    }

    // MARK: - Error Classification (Discards Arbitrary Error Text)

    /// Structured classification result produced from an arbitrary `Error` without retaining raw text.
    public struct ClassifiedSyncError: Hashable, Sendable {
        public let syncError: SyncDiagnosticError
        public let extraFields: [DiagnosticField]

        public init(syncError: SyncDiagnosticError, extraFields: [DiagnosticField] = []) {
            self.syncError = syncError
            self.extraFields = extraFields
        }
    }

    /// Maps an arbitrary `Error` into an allow-listed `SyncDiagnosticError` and numeric/enum fields.
    /// Never retains `localizedDescription`, `NSUnderlyingError`, URLs, hosts, tokens, or payloads.
    public static func classifyError(
        _ error: any Error,
        itemType: SyncDiagnosticItemType? = nil,
        pageIndex: Int? = nil,
        timestamp: Date = Date()
    ) -> ClassifiedSyncError {
        if error is CancellationError {
            let syncError = SyncDiagnosticError(
                timestamp: timestamp,
                kind: .cancelled,
                itemType: itemType,
                pageIndex: pageIndex,
                transportFailure: .cancelled
            )
            return ClassifiedSyncError(syncError: syncError, extraFields: [])
        }

        if let jfError = error as? JellyfinClientError {
            return classifyJellyfinError(jfError, itemType: itemType, pageIndex: pageIndex, timestamp: timestamp)
        }

        if let urlError = error as? URLError {
            return classifyURLError(urlError, itemType: itemType, pageIndex: pageIndex, timestamp: timestamp)
        }

        if let decodingError = error as? DecodingError {
            let decodingKind: DecodingFailureKind = switch decodingError {
            case .keyNotFound: .missingKey
            case .typeMismatch: .typeMismatch
            case .dataCorrupted: .corruptedData
            case .valueNotFound: .valueNotFound
            @unknown default: .unexpectedSchema
            }
            let syncError = SyncDiagnosticError(
                timestamp: timestamp,
                kind: .invalidResponse,
                itemType: itemType,
                pageIndex: pageIndex
            )
            return ClassifiedSyncError(syncError: syncError, extraFields: [.decodingFailure(decodingKind)])
        }

        let nsError = error as NSError
        if nsError.domain == NSURLErrorDomain {
            let bridged = URLError(URLError.Code(rawValue: nsError.code))
            return classifyURLError(bridged, itemType: itemType, pageIndex: pageIndex, timestamp: timestamp)
        }
        if nsError.domain == NSCocoaErrorDomain {
            let storageCodes: Set<Int> = [
                NSFileWriteOutOfSpaceError,
                NSFileWriteNoPermissionError,
                NSFileWriteVolumeReadOnlyError,
                NSFileWriteUnknownError
            ]
            if storageCodes.contains(nsError.code) {
                let syncError = SyncDiagnosticError(
                    timestamp: timestamp,
                    kind: .storageFailure,
                    itemType: itemType,
                    pageIndex: pageIndex
                )
                return ClassifiedSyncError(syncError: syncError)
            }
        }

        let fallbackKind: SyncDiagnosticErrorKind = itemType != nil ? .partialItemTypeFailure : .unknown
        let syncError = SyncDiagnosticError(
            timestamp: timestamp,
            kind: fallbackKind,
            itemType: itemType,
            pageIndex: pageIndex
        )
        return ClassifiedSyncError(syncError: syncError)
    }

    private static func classifyJellyfinError(
        _ error: JellyfinClientError,
        itemType: SyncDiagnosticItemType?,
        pageIndex: Int?,
        timestamp: Date
    ) -> ClassifiedSyncError {
        switch error {
        case .invalidServerAddress:
            return ClassifiedSyncError(
                syncError: SyncDiagnosticError(
                    timestamp: timestamp,
                    kind: .endpointNotFound,
                    itemType: itemType,
                    pageIndex: pageIndex
                )
            )
        case .emptyCredentials, .invalidCredentials, .userIdentityMismatch, .sessionExpired:
            return ClassifiedSyncError(
                syncError: SyncDiagnosticError(
                    timestamp: timestamp,
                    kind: .unauthorized,
                    itemType: itemType,
                    httpStatus: 401,
                    pageIndex: pageIndex
                )
            )
        case .endpointNotFound:
            return ClassifiedSyncError(
                syncError: SyncDiagnosticError(
                    timestamp: timestamp,
                    kind: .endpointNotFound,
                    itemType: itemType,
                    httpStatus: 404,
                    pageIndex: pageIndex
                )
            )
        case let .httpError(code):
            let kind: SyncDiagnosticErrorKind
            switch code {
            case 401, 403: kind = .unauthorized
            case 404: kind = .endpointNotFound
            case 408: kind = .timeout
            case 429: kind = .rateLimited
            case 500...599: kind = .serverError
            default: kind = itemType != nil ? .partialItemTypeFailure : .unknown
            }
            return ClassifiedSyncError(
                syncError: SyncDiagnosticError(
                    timestamp: timestamp,
                    kind: kind,
                    itemType: itemType,
                    httpStatus: code,
                    pageIndex: pageIndex
                )
            )
        case .invalidResponse:
            return ClassifiedSyncError(
                syncError: SyncDiagnosticError(
                    timestamp: timestamp,
                    kind: .invalidResponse,
                    itemType: itemType,
                    pageIndex: pageIndex
                ),
                extraFields: [.decodingFailure(.unexpectedSchema)]
            )
        case .serverIdentityMismatch, .crossOriginRedirectBlocked:
            return ClassifiedSyncError(syncError: SyncDiagnosticError(
                timestamp: timestamp, kind: .serverIdentityMismatch, itemType: itemType, pageIndex: pageIndex
            ))
        case .keychainFailure:
            return ClassifiedSyncError(syncError: SyncDiagnosticError(
                timestamp: timestamp, kind: .storageFailure, itemType: itemType, pageIndex: pageIndex
            ))
        case .directPlayNotSupported, .transcodingNotPermitted, .quickConnectDisabled, .quickConnectExpired,
             .quickConnectAuthorizationFailed, .quickConnectCodeInvalid:
            return ClassifiedSyncError(
                syncError: SyncDiagnosticError(
                    timestamp: timestamp,
                    kind: .unknown,
                    itemType: itemType,
                    pageIndex: pageIndex
                )
            )
        case .networkFailure:
            return ClassifiedSyncError(
                syncError: SyncDiagnosticError(
                    timestamp: timestamp,
                    kind: .serverUnreachable,
                    itemType: itemType,
                    pageIndex: pageIndex,
                    transportFailure: .cannotConnect
                )
            )
        }
    }

    private static func classifyURLError(
        _ error: URLError,
        itemType: SyncDiagnosticItemType?,
        pageIndex: Int?,
        timestamp: Date
    ) -> ClassifiedSyncError {
        let (kind, transportKind): (SyncDiagnosticErrorKind, TransportFailureKind)
        switch error.code {
        case .cancelled:
            (kind, transportKind) = (.cancelled, .cancelled)
        case .notConnectedToInternet, .dataNotAllowed, .internationalRoamingOff:
            (kind, transportKind) = (.networkOffline, .offline)
        case .timedOut:
            (kind, transportKind) = (.timeout, .timeout)
        case .cannotFindHost, .dnsLookupFailed:
            (kind, transportKind) = (.serverUnreachable, .dnsLookupFailed)
        case .cannotConnectToHost, .networkConnectionLost:
            (kind, transportKind) = (.serverUnreachable, .cannotConnect)
        case .secureConnectionFailed,
             .serverCertificateHasBadDate,
             .serverCertificateUntrusted,
             .serverCertificateHasUnknownRoot,
             .serverCertificateNotYetValid,
             .clientCertificateRejected,
             .clientCertificateRequired:
            (kind, transportKind) = (.tlsFailure, .tlsHandshakeFailed)
        default:
            (kind, transportKind) = (.serverUnreachable, .other)
        }

        let syncError = SyncDiagnosticError(
            timestamp: timestamp,
            kind: kind,
            itemType: itemType,
            pageIndex: pageIndex,
            transportFailure: transportKind
        )
        return ClassifiedSyncError(
            syncError: syncError,
            extraFields: [.urlErrorCode(error.code.rawValue)]
        )
    }

    // MARK: - Defense-in-Depth Text Redaction & Sensitivity Checks

    private struct RedactionRule: Sendable {
        let pattern: String
        let replacement: String
        let options: NSRegularExpression.Options
    }

    private static let redactionRules: [RedactionRule] = [
        // PEM certificates, keys, CSRs, signing blocks
        RedactionRule(
            pattern: #"-----BEGIN [A-Z0-9 ]+-----[\s\S]*?-----END [A-Z0-9 ]+-----"#,
            replacement: "<redacted:signing-material>",
            options: []
        ),
        // Apple code signing identities & provisioning team markers
        RedactionRule(
            pattern: #"(?:Apple Development|Apple Distribution|iPhone Developer|iPhone Distribution|Mac Developer|3rd Party Mac Developer(?: Application| Installer)?):[^\n\r\"]+"#,
            replacement: "<redacted:signing-identity>",
            options: [.caseInsensitive]
        ),
        RedactionRule(
            pattern: #"\b(?:DEVELOPMENT_TEAM|PROVISIONING_PROFILE(?:_SPECIFIER)?|CODE_SIGN_IDENTITY|ApplicationIdentifierPrefix|TeamIdentifier)\s*[:=]\s*[^\s,;\"<>]+"#,
            replacement: "<redacted:signing-config>",
            options: [.caseInsensitive]
        ),
        // Authorization headers (MediaBrowser, Bearer, Basic)
        RedactionRule(
            pattern: #"(?i)\b(?:MediaBrowser|Bearer|Basic)\s+[A-Za-z0-9._~+/=\"',\-\s]{8,}"#,
            replacement: "<redacted:auth-header>",
            options: []
        ),
        // JWTs
        RedactionRule(
            pattern: #"\beyJ[A-Za-z0-9_-]{8,}\.[A-Za-z0-9_-]{8,}\.[A-Za-z0-9_-]{8,}\b"#,
            replacement: "<redacted:jwt>",
            options: []
        ),
        // Key-value secrets (token, api_key, password, secret, quick connect secret)
        RedactionRule(
            pattern: #"(?i)\b(?:access_?token|api_?key|x-emby-token|x-mediabrowser-token|token|password|passwd|pw|secret|quick_?connect_?secret|authorization)\s*[:=]\s*(?:\"[^\"]*\"|'[^']*'|[^\s&,;}\]]+)"#,
            replacement: "<redacted:credential>",
            options: []
        ),
        // URLs with schemes (except public GitHub project releases URL handled outside log payloads)
        RedactionRule(
            pattern: #"\b(?:https?|wss?|ftp|toccata)://[^\s\"'<>]+"#,
            replacement: "<redacted:url>",
            options: [.caseInsensitive]
        ),
        // Email addresses
        RedactionRule(
            pattern: #"\b[A-Z0-9._%+-]+@[A-Z0-9.-]+\.[A-Z]{2,}\b"#,
            replacement: "<redacted:email>",
            options: [.caseInsensitive]
        ),
        // Private/local domain hostnames (.local, .lan, .home, .internal, .ts.net, .arpa)
        RedactionRule(
            pattern: #"\b[a-z0-9](?:[a-z0-9-]{0,61}[a-z0-9])?(?:\.[a-z0-9](?:[a-z0-9-]{0,61}[a-z0-9])?)*\.(?:local|lan|home|home\.arpa|internal|intranet|corp|ts\.net)\b(?::\d{1,5})?"#,
            replacement: "<redacted:private-host>",
            options: [.caseInsensitive]
        ),
        // IPv4 addresses (optionally with port)
        RedactionRule(
            pattern: #"\b(?:(?:25[0-5]|2[0-4]\d|1?\d?\d)\.){3}(?:25[0-5]|2[0-4]\d|1?\d?\d)(?::\d{1,5})?\b"#,
            replacement: "<redacted:ip>",
            options: []
        ),
        // IPv6 literals (compressed or full)
        RedactionRule(
            pattern: #"\b(?:[0-9a-fA-F]{1,4}:){2,7}[0-9a-fA-F]{1,4}\b|(?:\bfe80::[0-9a-fA-F:]+\b)|(?:\bf[cd][0-9a-fA-F]{2}:[0-9a-fA-F:]+\b)"#,
            replacement: "<redacted:ipv6>",
            options: []
        ),
        // Local filesystem paths containing usernames or mobile container UUIDs
        RedactionRule(
            pattern: #"(?:/Users/[^/\s\"']+|/private/var/mobile/[^\s\"']+|/var/mobile/[^\s\"']+)"#,
            replacement: "<redacted:path>",
            options: []
        ),
        // Long opaque hex secrets / fingerprints / tokens (32+ hex chars, excluding UUIDs with hyphens)
        RedactionRule(
            pattern: #"\b[0-9a-fA-F]{32,}\b"#,
            replacement: "<redacted:hex-secret>",
            options: []
        )
    ]

    /// Defense-in-depth scrub pass over exported diagnostic text.
    public static func redactFreeTextForSafety(_ text: String) -> String {
        var output = text
        for rule in redactionRules {
            guard let regex = try? NSRegularExpression(pattern: rule.pattern, options: rule.options) else {
                continue
            }
            let range = NSRange(output.startIndex..<output.endIndex, in: output)
            output = regex.stringByReplacingMatches(in: output, options: [], range: range, withTemplate: rule.replacement)
        }
        return output
    }

    /// Returns `true` if `text` matches any known sensitive pattern (URLs, IPs, private hosts,
    /// credentials, emails, PEM/signing blocks, user paths, or long hex tokens).
    public static func containsSensitivePattern(_ text: String) -> Bool {
        for rule in redactionRules {
            guard let regex = try? NSRegularExpression(pattern: rule.pattern, options: rule.options) else {
                continue
            }
            let range = NSRange(text.startIndex..<text.endIndex, in: text)
            if regex.firstMatch(in: text, options: [], range: range) != nil {
                return true
            }
        }
        return false
    }
}
