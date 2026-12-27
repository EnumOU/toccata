import Foundation

/// Configuration for project release notes and an optional, explicitly configured support mailbox.
///
/// Never invents a placeholder email address when none is configured.
public struct DiagnosticsConfiguration: Hashable, Sendable {
    public static let defaultReleaseNotesURL = URL(string: "https://github.com/EnumOU/toccata/releases")!

    /// Info.plist key for overriding the release notes URL.
    public static let releaseNotesInfoKey = "ToccataReleaseNotesURL"
    /// Info.plist key for configuring a support email address.
    public static let supportEmailInfoKey = "ToccataSupportEmail"

    public let releaseNotesURL: URL
    public let supportEmailAddress: String?

    public init(
        releaseNotesURL: URL = DiagnosticsConfiguration.defaultReleaseNotesURL,
        supportEmailAddress: String? = nil
    ) {
        self.releaseNotesURL = Self.validatedHTTPURL(releaseNotesURL) ?? Self.defaultReleaseNotesURL
        self.supportEmailAddress = Self.validatedEmailAddress(supportEmailAddress)
    }

    /// Loads configuration from `Bundle` Info.plist keys, falling back to project GitHub Releases
    /// and no support address (`nil`) when unset or invalid.
    public static func fromBundle(_ bundle: Bundle = .main) -> DiagnosticsConfiguration {
        let info = bundle.infoDictionary
        let rawReleaseURL = (info?[releaseNotesInfoKey] as? String).flatMap(URL.init(string:))
        let releaseURL = rawReleaseURL.flatMap(validatedHTTPURL) ?? defaultReleaseNotesURL
        let supportEmail = validatedEmailAddress(info?[supportEmailInfoKey] as? String)
        return DiagnosticsConfiguration(
            releaseNotesURL: releaseURL,
            supportEmailAddress: supportEmail
        )
    }

    public static func validatedEmailAddress(_ raw: String?) -> String? {
        guard let raw else { return nil }
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, trimmed.count <= 254 else { return nil }
        let mailbox = #"\A[A-Za-z0-9_+-]+(?:\.[A-Za-z0-9_+-]+)*@(?:[A-Za-z0-9](?:[A-Za-z0-9-]*[A-Za-z0-9])?\.)+[A-Za-z0-9](?:[A-Za-z0-9-]*[A-Za-z0-9])?\z"#
        guard trimmed.range(of: mailbox, options: .regularExpression) != nil else {
            return nil
        }
        return trimmed
    }

    private static func validatedHTTPURL(_ url: URL) -> URL? {
        guard let scheme = url.scheme?.lowercased(), scheme == "https" || scheme == "http",
              let host = url.host, !host.isEmpty, url.user == nil, url.password == nil else {
            return nil
        }
        return url
    }
}

/// Prepared user-controlled support email draft. Never sends email automatically.
public struct SupportEmailDraft: Identifiable, Hashable, Sendable {
    public let id: UUID
    public let recipient: String?
    public let subject: String
    public let body: String
    public let includesRedactedLogs: Bool
    public let attachedReport: RedactedDiagnosticReport?
    public let mailtoURL: URL?

    public init(
        id: UUID = UUID(),
        recipient: String?,
        subject: String,
        body: String,
        includesRedactedLogs: Bool,
        attachedReport: RedactedDiagnosticReport?,
        mailtoURL: URL?
    ) {
        self.id = id
        self.recipient = recipient
        self.subject = subject
        self.body = body
        self.includesRedactedLogs = includesRedactedLogs
        self.attachedReport = attachedReport
        self.mailtoURL = mailtoURL
    }

    public var isMailtoAvailable: Bool {
        mailtoURL != nil
    }
}

/// Builds a sanitized support email draft and optional `mailto:` URL.
public enum SupportEmailDraftBuilder {
    /// Conservative cap for inline `mailto:` body length so Apple Mail and macOS/iOS URL handlers accept it.
    public static let maxMailtoBodyLength = 4_000

    public static func makeDraft(
        configuration: DiagnosticsConfiguration,
        environment: DiagnosticEnvironmentContext,
        includeRedactedLogs: Bool,
        report: RedactedDiagnosticReport?
    ) -> SupportEmailDraft {
        let subject = DiagnosticRedactor.redactFreeTextForSafety("Toccata Support (\(environment.appVersion.value))")

        var sections: [String] = [
            "Please describe the issue you encountered:",
            "",
            "",
            "---",
            "Environment (redacted):",
            "App: \(environment.appName) \(environment.appVersion.value) (\(environment.buildNumber.value))",
            "Platform: \(environment.platform.rawValue) \(environment.osVersion.value)"
        ]

        let includedReport: RedactedDiagnosticReport? = includeRedactedLogs ? report : nil
        if let includedReport {
            sections.append("")
            sections.append("Redacted Diagnostics (\(includedReport.syncErrorCount) sync errors, \(includedReport.eventCount) events):")
            sections.append(includedReport.plainText.trimmingCharacters(in: .whitespacesAndNewlines))
        } else {
            sections.append("Diagnostics: Not included (user opted out).")
        }

        let rawBody = sections.joined(separator: "\n")
        let safeBody = DiagnosticRedactor.redactFreeTextForSafety(rawBody)

        // A personal build can open a draft with a blank To field.
        let mailtoURL = buildMailtoURL(
            recipient: configuration.supportEmailAddress ?? "", subject: subject, body: safeBody
        )

        return SupportEmailDraft(
            recipient: configuration.supportEmailAddress,
            subject: subject,
            body: safeBody,
            includesRedactedLogs: includeRedactedLogs && includedReport != nil,
            attachedReport: includedReport,
            mailtoURL: mailtoURL
        )
    }

    private static func buildMailtoURL(recipient: String, subject: String, body: String) -> URL? {
        let mailtoBody: String
        if body.count > maxMailtoBodyLength {
            let truncated = String(body.prefix(maxMailtoBodyLength))
            mailtoBody = truncated + "\n\n[Truncated for mail link. Attach the exported diagnostics file to share the full log.]"
        } else {
            mailtoBody = body
        }

        var components = URLComponents()
        components.scheme = "mailto"
        components.path = recipient
        components.queryItems = [
            URLQueryItem(name: "subject", value: subject),
            URLQueryItem(name: "body", value: mailtoBody)
        ]
        return components.url
    }
}
