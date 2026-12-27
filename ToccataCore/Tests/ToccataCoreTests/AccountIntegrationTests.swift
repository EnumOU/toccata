import Foundation
import Testing
import ToccataCore

private actor RedirectedIdentity: HTTPTransport {
    let responseURL: URL
    private(set) var requests: [URLRequest] = []

    init(_ url: URL) { responseURL = url }

    func data(for request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        requests.append(request)
        let body = Data(#"{"Id":"original","ServerName":"Music","Version":"12.4.0"}"#.utf8)
        let response = try #require(HTTPURLResponse(url: responseURL, statusCode: 200, httpVersion: nil, headerFields: nil))
        return (body, response)
    }

    func stream(for request: URLRequest) async throws -> HTTPResponseChunkStream {
        throw URLError(.unsupportedURL)
    }
}

@Suite struct AccountIntegrationTests {
    @Test(arguments: ["https://first.example/music", "https://second.example/different"])
    func redirectedIdentityCannotAuthorizeAnotherEndpoint(_ finalBase: String) async throws {
        let final = try JellyfinServerAddress(rawString: finalBase)
        let candidate = try JellyfinServerAddress(rawString: "https://second.example/music")
        let transport = RedirectedIdentity(try final.endpointURL(path: "/System/Info/Public"))
        let client = JellyfinClient(transport: transport)
        let session = JellyfinSession(serverAddress: candidate, serverID: "original", serverName: "Music",
                                      serverVersion: "12.4.0", userID: "one", userName: "Demo",
                                      accessToken: "fixture", deviceID: "test", deviceName: "Test")
        let manager = JellyfinServerAddressManager(store: InMemoryJellyfinServerAddressStore())
        let rejection: JellyfinAddressSwitchError = final.baseURL.host == candidate.baseURL.host
            ? .redirectRejected : .crossOriginRedirectRejected
        await #expect(throws: rejection) {
            try await manager.verifyPublicIdentity(at: candidate, expectedServerID: "original", using: client)
        }
        await #expect(throws: JellyfinClientError.serverIdentityMismatch) {
            try await client.validateSession(session)
        }
        let requests = await transport.requests
        #expect(requests.count == 2)
        #expect(requests.allSatisfy { $0.value(forHTTPHeaderField: "Authorization") == nil })
    }

    @Test func syncDiagnosticsDiscardUntrustedTextAndResolveOnlyCompletedTypes() throws {
        let log = DiagnosticLogStore(isLoggingEnabled: true)
        let failure = LibrarySyncFailure(itemType: .tracks, code: .httpStatus(503),
                                         message: "private-message https://unlisted.example/?token=fixture")
        func report(_ type: LibrarySyncItemType, failure: LibrarySyncFailure? = nil) -> LibrarySyncReport {
            let state = LibrarySyncTypeState(itemType: type, phase: failure == nil ? .completed : .failed,
                                             pagesCompleted: 1, failure: failure)
            return LibrarySyncReport(scope: .init(serverID: "private-server", userID: "private-user"),
                                     trigger: .manualSettings, outcome: failure == nil ? .succeeded : .partialFailure,
                                     startedAt: .now, finishedAt: .now, typeStates: [type: state],
                                     orderedTypes: [type], failures: [failure].compactMap { $0 }, countsAfterSync: .empty)
        }
        log.recordLibrarySync(report(.tracks, failure: failure))
        log.recordLibrarySync(report(.albums))
        let error = try #require(log.snapshot().activeSyncErrors.first)
        #expect(error.kind == .serverError && error.itemType == .tracks)
        #expect(error.httpStatus == 503 && error.pageIndex == 1)
        #expect(error.summary.contains("Page 2"))
        let banner = LibrarySyncFailure.sanitized(itemType: .tracks, code: .httpStatus(503), pageStartIndex: 250)
        #expect(banner.message.contains("item 251"))
        let export = log.exportReport(context: .current())
        for text in [export.jsonString, export.plainText] {
            #expect(text.contains("503"))
            for value in ["private-message", "private-server", "private-user", "unlisted.example", "fixture"] {
                #expect(!text.contains(value))
            }
        }
        log.recordLibrarySync(report(.tracks))
        #expect(log.snapshot().activeSyncErrors.isEmpty)
    }
}
