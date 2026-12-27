import Foundation
import Testing
@testable import ToccataCore

private struct LeakyCustomError: Error, LocalizedError {
    var errorDescription: String? {
        """
        Failed connecting to https://music.private-home.ts.net:8443/jf?api_key=SUPERSECRETTOKEN123456
        Authorization: MediaBrowser Client="Toccata", Token="deadbeefcafebabe0123456789abcdef"
        User: alice@example.com at 192.168.1.42 (/Users/alice/Library/Application Support/Toccata)
        -----BEGIN TEST DATA-----
        synthetic fixture
        -----END TEST DATA-----
        Apple Development: Alice Example (TEAM123456)
        """
    }
}

@Suite("Structured Diagnostics, Redaction, Export & Support Drafts")
struct DiagnosticsTests {
    @Test func stalledSubscriberReceivesLatestConcurrentStateAndClears() async {
        let store = DiagnosticLogStore(isLoggingEnabled: true)
        var iterator = store.updates().makeAsyncIterator()
        DispatchQueue.concurrentPerform(iterations: 100) { _ in
            store.record(level: .info, category: .sync, code: .syncPageCompleted)
        }
        let latest = await iterator.next()
        #expect(latest == store.snapshot())
        store.clearAccountActivity()
        let cleared = await iterator.next()
        #expect(cleared?.events.isEmpty == true)
    }



    @Test("Sanitized version and build wrappers reject arbitrary text and sensitive payloads")
    func versionAndBuildSanitization() {
        #expect(SanitizedVersion(raw: "0.1.0").value == "0.1.0")
        #expect(SanitizedVersion(raw: "27.2.1").value == "27.2.1")
        #expect(SanitizedVersion(raw: "10.10.7.1").value == "10.10.7.1")
        #expect(SanitizedVersion(raw: "10.10.7-alice-home.ts.net").value == "unknown")
        #expect(SanitizedVersion(raw: "https://192.168.1.10").value == "unknown")
        #expect(SanitizedVersion(raw: nil).value == "unknown")

        #expect(SanitizedBuildNumber(raw: "42").value == "42")
        #expect(SanitizedBuildNumber(raw: "20261214").value == "20261214")
        #expect(SanitizedBuildNumber(raw: "42-TEAM123").value == "unknown")
        #expect(SanitizedBuildNumber(raw: "").value == "unknown")
    }

    @Test("Decoded environment metadata cannot bypass the export and support draft allow-list")
    func decodedEnvironmentIsSanitized() throws {
        let input = """
        {"appName":"SyntheticSigningTeam123/OpaquePassword","appVersion":"192.168.10.83",
         "buildNumber":"SyntheticSigningTeam123","platform":"iOS","osVersion":"27.2"}
        """
        let environment = try JSONDecoder().decode(DiagnosticEnvironmentContext.self, from: Data(input.utf8))
        let report = DiagnosticLogStore().exportReport(context: environment)
        let draft = SupportEmailDraftBuilder.makeDraft(
            configuration: DiagnosticsConfiguration(), environment: environment,
            includeRedactedLogs: true, report: report
        )
        for output in [report.plainText, report.jsonString, draft.subject, draft.body, draft.mailtoURL?.absoluteString ?? ""] {
            #expect(!output.contains("SyntheticSigningTeam123"))
            #expect(!output.contains("OpaquePassword"))
            #expect(!output.contains("192.168.10.83"))
        }
        #expect(environment.appName == "Toccata")
        #expect(report.jsonString.contains("\"appName\" : \"Toccata\""))
    }

    @Test("Sync reports retain unrelated and cancelled errors and resolve a successful type-specific retry")
    func scopedRetryDiagnostics() throws {
        let store = DiagnosticLogStore()
        let now = Date(timeIntervalSince1970: 1_797_280_000)

        func report(
            phase: LibrarySyncTypeState.Phase, type: LibrarySyncItemType, outcome: LibrarySyncOutcome,
            failure: LibrarySyncFailure? = nil
        ) -> LibrarySyncReport {
            LibrarySyncReport(
                scope: LibraryScope(serverID: "synthetic-server-ID", userID: "synthetic-user-ID"),
                trigger: .manualSettings, outcome: outcome, startedAt: now, finishedAt: now,
                typeStates: [type: LibrarySyncTypeState(itemType: type, phase: phase, pagesCompleted: 1)],
                orderedTypes: [type], failures: failure.map { [$0] } ?? [], countsAfterSync: .empty
            )
        }

        store.recordLibrarySync(report(phase: .failed, type: .tracks, outcome: .failed, failure: LibrarySyncFailure(
            itemType: .tracks, code: .httpStatus(503), message: "opaque server response", occurredAt: now
        )))
        let failure = try #require(store.snapshot().activeSyncErrors.first)
        #expect(failure.itemType == .tracks)
        #expect(failure.httpStatus == 503)
        #expect(failure.pageIndex == 1)
        #expect(failure.summary.contains("Page 2"))
        #expect(!failure.summary.contains("opaque server response"))
        #expect(failure.correctiveActions.contains(.retrySync))
        store.recordLibrarySync(report(phase: .completed, type: .albums, outcome: .succeeded))
        store.recordLibrarySync(report(phase: .cancelled, type: .tracks, outcome: .cancelled, failure: LibrarySyncFailure(
            itemType: .tracks, code: .cancelled, message: "", occurredAt: now
        )))
        #expect(store.snapshot().activeSyncErrors == [failure])
        store.recordLibrarySync(report(phase: .completed, type: .tracks, outcome: .succeeded))
        #expect(store.snapshot().activeSyncErrors.isEmpty)
    }

    @Test("Error classifier maps Jellyfin, URL, Decoding, and arbitrary errors without retaining raw text")
    func errorClassificationDiscardsRawText() {
        let leakyURLError = URLError(
            .timedOut,
            userInfo: [
                NSURLErrorFailingURLErrorKey: URL(string: "https://secret-host.ts.net:8920/jellyfin/Users/u123/Items?api_key=SECRET999")!,
                NSLocalizedDescriptionKey: "The request to https://192.168.4.15:8096 timed out for alice@private.home"
            ]
        )
        let urlClassified = DiagnosticRedactor.classifyError(leakyURLError, itemType: .albums, pageIndex: 3)
        #expect(urlClassified.syncError.kind == .timeout)
        #expect(urlClassified.syncError.itemType == .albums)
        #expect(urlClassified.syncError.pageIndex == 3)
        #expect(urlClassified.syncError.transportFailure == .timeout)
        #expect(urlClassified.syncError.correctiveActions.contains(.retrySync))
        #expect(urlClassified.syncError.correctiveActions.contains(.switchServerAddress))
        #expect(!urlClassified.syncError.summary.contains("secret-host"))
        #expect(!urlClassified.syncError.summary.contains("SECRET999"))
        #expect(!urlClassified.syncError.summary.contains("192.168.4.15"))
        #expect(urlClassified.extraFields.contains(.urlErrorCode(URLError.timedOut.rawValue)))

        let unauthorized = DiagnosticRedactor.classifyError(JellyfinClientError.invalidCredentials, itemType: .tracks)
        #expect(unauthorized.syncError.kind == .unauthorized)
        #expect(unauthorized.syncError.httpStatus == 401)
        #expect(unauthorized.syncError.isRetryable == false)
        #expect(unauthorized.syncError.correctiveActions.contains(.signInAgain))

        let http503 = DiagnosticRedactor.classifyError(JellyfinClientError.httpError(503), itemType: .playlists, pageIndex: 1)
        #expect(http503.syncError.kind == .serverError)
        #expect(http503.syncError.httpStatus == 503)
        #expect(http503.syncError.isRetryable == true)
        #expect(http503.syncError.correctiveActions.contains(.retrySync))

        let tlsErr = DiagnosticRedactor.classifyError(URLError(.serverCertificateUntrusted))
        #expect(tlsErr.syncError.kind == .tlsFailure)
        #expect(tlsErr.syncError.transportFailure == .tlsHandshakeFailed)
        #expect(tlsErr.syncError.correctiveActions.contains(.verifyServerTLSAndAddress))

        let offlineErr = DiagnosticRedactor.classifyError(URLError(.notConnectedToInternet))
        #expect(offlineErr.syncError.kind == .networkOffline)
        #expect(offlineErr.syncError.correctiveActions.contains(.checkNetworkConnection))

        let decodingErr = DecodingError.dataCorrupted(
            .init(codingPath: [], debugDescription: "Invalid JSON from https://nas.local/jf token=abc12345")
        )
        let decodedClassified = DiagnosticRedactor.classifyError(decodingErr, itemType: .artists)
        #expect(decodedClassified.syncError.kind == .invalidResponse)
        #expect(decodedClassified.extraFields.contains(.decodingFailure(.corruptedData)))
        #expect(!decodedClassified.syncError.summary.contains("nas.local"))

        let customClassified = DiagnosticRedactor.classifyError(LeakyCustomError(), itemType: .albums)
        #expect(customClassified.syncError.kind == .partialItemTypeFailure)
        #expect(customClassified.syncError.correctiveActions.contains(.retryFailedItemTypes))
        #expect(!customClassified.syncError.summary.contains("SUPERSECRETTOKEN"))
        #expect(!customClassified.syncError.summary.contains("alice"))
        #expect(!customClassified.syncError.summary.contains("PRIVATE KEY"))
    }

    @Test("Exported logs from a failed sync exclude secrets, private URLs, identifying data, and signing material")
    func exportedReportFromFailedSyncIsStrictlyRedacted() throws {
        let store = DiagnosticLogStore(isLoggingEnabled: true)
        let fixedDate = Date(timeIntervalSince1970: 1_797_280_000)

        store.record(
            level: .info,
            category: .sync,
            code: .syncStarted,
            fields: [
                .scheme(.https),
                .hasBasePath(true),
                .serverVersion(SanitizedVersion(raw: "10.10.7"))
            ],
            timestamp: fixedDate
        )
        store.record(
            level: .info,
            category: .sync,
            code: .syncPageCompleted,
            fields: [
                .itemType(.albums),
                .pageIndex(0),
                .pageSize(100),
                .itemCount(100),
                .durationMilliseconds(245)
            ],
            timestamp: fixedDate.addingTimeInterval(1)
        )
        store.recordSyncFailure(LeakyCustomError(), itemType: .albums, pageIndex: 1, timestamp: fixedDate.addingTimeInterval(2))
        store.recordSyncFailure(
            URLError(
                .cannotConnectToHost,
                userInfo: [NSURLErrorFailingURLErrorKey: URL(string: "http://10.0.1.99:8096/jellyfin/Users/user42/Items")!]
            ),
            itemType: .playlists,
            pageIndex: 0,
            timestamp: fixedDate.addingTimeInterval(3)
        )

        let context = DiagnosticEnvironmentContext(
            appVersion: "0.1.0",
            buildNumber: "1",
            platform: .macOS,
            osVersion: "27.2.1"
        )
        let report = store.exportReport(
            context: context,
            options: DiagnosticExportOptions(includeEventLogs: true, includeActiveSyncErrors: true),
            now: fixedDate.addingTimeInterval(4)
        )

        #expect(report.syncErrorCount == 2)
        #expect(report.eventCount == 4)
        #expect(report.suggestedTextFilename.hasPrefix("toccata-diagnostics-"))
        #expect(report.suggestedTextFilename.hasSuffix(".txt"))
        #expect(report.suggestedJSONFilename.hasSuffix(".json"))

        // Verify structured sync diagnostics and corrective actions appear in plain text and JSON.
        #expect(report.plainText.contains("sync_error_kind=partial_item_type_failure"))
        #expect(report.plainText.contains("item_type=albums"))
        #expect(report.plainText.contains("sync_error_kind=server_unreachable"))
        #expect(report.plainText.contains("item_type=playlists"))
        #expect(report.plainText.contains("retry_failed_item_types"))
        #expect(report.plainText.contains("server_version=10.10.7"))

        // Verify JSON decodes cleanly as the structured schema.
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        let decodedPayload = try decoder.decode(RedactedDiagnosticReport.Payload.self, from: report.jsonData)
        #expect(decodedPayload.schemaVersion == 1)
        #expect(decodedPayload.activeSyncErrors.count == 2)
        #expect(decodedPayload.events.count == 4)

        // Verify ZERO leaked secrets, private addresses, identities, or signing material.
        let forbiddenTokens = [
            "private-home.ts.net",
            "SUPERSECRETTOKEN",
            "deadbeefcafebabe",
            "alice",
            "192.168.1.42",
            "10.0.1.99",
            "user42",
            "synthetic fixture",
            "Apple Development",
            "TEAM123456",
            "/Users/"
        ]
        for token in forbiddenTokens {
            #expect(!report.plainText.contains(token), "Plain text leaked \(token)")
            #expect(!report.jsonString.contains(token), "JSON leaked \(token)")
        }
        #expect(DiagnosticRedactor.containsSensitivePattern(report.plainText) == false)
        #expect(DiagnosticRedactor.containsSensitivePattern(report.jsonString) == false)
    }

    @Test("Defense-in-depth redactor scrubs URLs, IPs, tokens, headers, emails, paths, and signing material")
    func defenseInDepthRedactorScrubsAllSensitiveClasses() {
        // A nonfunctional token-shaped string exercises the redactor.
        let segment = String(repeating: "x", count: 12)
        let jwtFixture = "eyJ" + [segment, segment, segment].joined(separator: ".")
        let sample = """
        Header: MediaBrowser Client="Toccata", Token="sample-header"
        JWT: Bearer \(jwtFixture)
        URL: https://jellyfin.mybox.ts.net:8443/music?api_key=mysecretkey&pw=hunter2
        LAN: 192.168.50.10:8096 and nas.local:8096 and fe80::1ff:fe23:4567:890a
        Mail: listener@example.org
        Path: /Users/fixturelistener/Library/Containers/org.example.toccata/Data
        Mobile: /var/mobile/Containers/Data/Application/12345/Documents
        Team: DEVELOPMENT_TEAM=AB12CD34EF
        Identity: Apple Distribution: Example Org (AB12CD34EF)
        -----BEGIN CERTIFICATE-----
        MIIDXTCCAkWgAwIBAgIJALa8testcertdata
        -----END CERTIFICATE-----
        RawHex: 0123456789abcdef0123456789abcdef01234567
        """

        #expect(DiagnosticRedactor.containsSensitivePattern(sample) == true)
        let scrubbed = DiagnosticRedactor.redactFreeTextForSafety(sample)
        #expect(DiagnosticRedactor.containsSensitivePattern(scrubbed) == false)

        for secret in [
            "sample-header",
            jwtFixture,
            "mybox.ts.net",
            "mysecretkey",
            "hunter2",
            "192.168.50.10",
            "nas.local",
            "fe80::1ff",
            "listener@example.org",
            "fixturelistener",
            "AB12CD34EF",
            "MIIDXTCCAkWg",
            "0123456789abcdef0123456789abcdef"
        ] {
            #expect(!scrubbed.contains(secret), "Scrubbed text still contained \(secret)")
        }
    }

    @Test("Optional logging stays off by default, enforces bounded ring buffer, and honors export choices")
    func optionalLoggingAndRingBufferBehavior() {
        let store = DiagnosticLogStore(isLoggingEnabled: false, maxEntries: 3)
        store.record(level: .info, category: .sync, code: .syncStarted)
        #expect(store.snapshot().events.isEmpty)

        // Active sync errors remain visible for UI recovery even when verbose log recording is off.
        store.recordSyncFailure(JellyfinClientError.endpointNotFound, itemType: .albums)
        #expect(store.snapshot().activeSyncErrors.count == 1)
        #expect(store.snapshot().events.isEmpty)

        // Enable logging and exceed maxEntries to verify FIFO eviction.
        store.setLoggingEnabled(true)
        for page in 0..<5 {
            store.record(
                level: .info,
                category: .sync,
                code: .syncPageCompleted,
                fields: [.pageIndex(page)]
            )
        }
        let events = store.snapshot().events
        #expect(events.count == 3)
        #expect(events.first?.fields == [.pageIndex(2)])
        #expect(events.last?.fields == [.pageIndex(4)])

        // User-controlled export with includeEventLogs == false omits event history.
        let context = DiagnosticEnvironmentContext(appVersion: "0.1.0", buildNumber: "1", platform: .iOS, osVersion: "26.0")
        let noLogsReport = store.exportReport(
            context: context,
            options: DiagnosticExportOptions(includeEventLogs: false, includeActiveSyncErrors: true)
        )
        #expect(noLogsReport.eventCount == 0)
        #expect(noLogsReport.syncErrorCount == 1)
        #expect(noLogsReport.plainText.contains("Events: omitted by user choice"))

        // Resolving item type clears that sync error.
        store.clearSyncErrors(for: .albums)
        #expect(store.snapshot().activeSyncErrors.isEmpty)
    }

    @Test("Release notes default to GitHub Releases and support email never invents a mailbox")
    func releaseNotesAndSupportEmailConfiguration() {
        let defaultConfig = DiagnosticsConfiguration()
        #expect(defaultConfig.releaseNotesURL.absoluteString == "https://github.com/EnumOU/toccata/releases")
        #expect(defaultConfig.supportEmailAddress == nil)

        let invalidEmailConfig = DiagnosticsConfiguration(supportEmailAddress: "not-an-email")
        #expect(invalidEmailConfig.supportEmailAddress == nil)
        #expect(DiagnosticsConfiguration(supportEmailAddress: "support,other@example.test").supportEmailAddress == nil)
        #expect(DiagnosticsConfiguration(supportEmailAddress: "support%0A@example.test").supportEmailAddress == nil)
        #expect(DiagnosticsConfiguration(supportEmailAddress: " support+mac@example.test ").supportEmailAddress == "support+mac@example.test")
        let credentialedURL = URL(string: "https://fake-user:fake-secret@example.test/releases")!
        #expect(DiagnosticsConfiguration(releaseNotesURL: credentialedURL).releaseNotesURL == defaultConfig.releaseNotesURL)

        let env = DiagnosticEnvironmentContext(appVersion: "0.1.0", buildNumber: "1", platform: .iPadOS, osVersion: "27.2")
        let unconfiguredDraft = SupportEmailDraftBuilder.makeDraft(
            configuration: defaultConfig,
            environment: env,
            includeRedactedLogs: false,
            report: nil
        )
        #expect(unconfiguredDraft.recipient == nil)
        #expect(unconfiguredDraft.mailtoURL?.scheme == "mailto")
        #expect(unconfiguredDraft.mailtoURL?.path == "")
        #expect(unconfiguredDraft.isMailtoAvailable)
        #expect(unconfiguredDraft.includesRedactedLogs == false)
        #expect(unconfiguredDraft.body.contains("Diagnostics: Not included"))

        // With an explicitly configured support address and opt-in redacted logs.
        let configured = DiagnosticsConfiguration(supportEmailAddress: "support@example.test")
        let store = DiagnosticLogStore(isLoggingEnabled: true)
        store.recordSyncFailure(JellyfinClientError.httpError(500), itemType: .tracks)
        let report = store.exportReport(context: env)

        let draftWithLogs = SupportEmailDraftBuilder.makeDraft(
            configuration: configured,
            environment: env,
            includeRedactedLogs: true,
            report: report
        )
        #expect(draftWithLogs.recipient == "support@example.test")
        #expect(draftWithLogs.isMailtoAvailable == true)
        #expect(draftWithLogs.includesRedactedLogs == true)
        #expect(draftWithLogs.mailtoURL?.scheme == "mailto")
        #expect(draftWithLogs.mailtoURL?.absoluteString.contains("support@example.test") == true)
        #expect(draftWithLogs.body.contains("sync_error_kind=server_error"))
        #expect(DiagnosticRedactor.containsSensitivePattern(draftWithLogs.body) == false)

        // With configured address but user opted OUT of logs.
        let draftWithoutLogs = SupportEmailDraftBuilder.makeDraft(
            configuration: configured,
            environment: env,
            includeRedactedLogs: false,
            report: report
        )
        #expect(draftWithoutLogs.includesRedactedLogs == false)
        #expect(draftWithoutLogs.attachedReport == nil)
        #expect(!draftWithoutLogs.body.contains("sync_error_kind=server_error"))
    }

    @Test("Support mailto URL truncates oversized logs cleanly and stream updates emit reactively")
    func supportMailtoTruncationAndReactiveUpdates() async {
        let store = DiagnosticLogStore(isLoggingEnabled: true, maxEntries: 120)
        var iterator = store.updates().makeAsyncIterator()
        let initial = await iterator.next()
        #expect(initial?.events.isEmpty == true)

        for i in 0..<80 {
            store.record(
                level: .info,
                category: .sync,
                code: .syncPageCompleted,
                fields: [.itemType(.tracks), .pageIndex(i), .pageSize(100), .itemCount(100), .durationMilliseconds(120)]
            )
        }
        let nextSnap = await iterator.next()
        #expect(nextSnap == store.snapshot())

        let env = DiagnosticEnvironmentContext(appVersion: "0.1.0", buildNumber: "1", platform: .macOS, osVersion: "27.2.1")
        let report = store.exportReport(context: env)
        #expect(report.plainText.count > SupportEmailDraftBuilder.maxMailtoBodyLength)

        let configured = DiagnosticsConfiguration(supportEmailAddress: "support@example.test")
        let draft = SupportEmailDraftBuilder.makeDraft(
            configuration: configured,
            environment: env,
            includeRedactedLogs: true,
            report: report
        )
        #expect(draft.mailtoURL != nil)
        let components = draft.mailtoURL.flatMap { URLComponents(url: $0, resolvingAgainstBaseURL: false) }
        let bodyParam = components?.queryItems?.first(where: { $0.name == "body" })?.value ?? ""
        #expect(bodyParam.contains("Truncated for mail link"))
        #expect(DiagnosticRedactor.containsSensitivePattern(draft.body) == false)
    }
}
