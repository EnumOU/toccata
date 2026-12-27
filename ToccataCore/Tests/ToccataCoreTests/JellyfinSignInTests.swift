import Foundation
import Testing
@testable import ToccataCore

// MARK: - Test Doubles

private final class LockedBox<Value: Sendable>: @unchecked Sendable {
    private let lock = NSLock()
    private var storage: Value

    init(_ initial: Value) {
        self.storage = initial
    }

    var value: Value {
        get { lock.withLock { storage } }
        set { lock.withLock { storage = newValue } }
    }

    @discardableResult
    func withLock<R>(_ body: (inout Value) -> R) -> R {
        lock.withLock { body(&storage) }
    }
}

private final class AuthMockTransport: HTTPTransport, @unchecked Sendable {
    typealias Handler = @Sendable (URLRequest) async throws -> (Data, HTTPURLResponse)

    private let lock = NSLock()
    private var _requests: [URLRequest] = []
    private let handler: Handler

    var recordedRequests: [URLRequest] {
        lock.withLock { _requests }
    }

    init(handler: @escaping Handler) {
        self.handler = handler
    }

    func data(for request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        lock.withLock { _requests.append(request) }
        return try await handler(request)
    }

    func stream(for request: URLRequest) async throws -> HTTPResponseChunkStream {
        lock.withLock { _requests.append(request) }
        let url = request.url ?? URL(string: "https://example.invalid")!
        let resp = HTTPURLResponse(url: url, statusCode: 404, httpVersion: nil, headerFields: nil)!
        return HTTPResponseChunkStream(response: resp, chunks: AsyncThrowingStream { $0.finish() })
    }
}

private final class MultipartTestURLProtocol: URLProtocol, @unchecked Sendable {
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        let response = HTTPURLResponse(
            url: request.url!, statusCode: 200, httpVersion: "HTTP/1.1", headerFields: ["Content-Type": "audio/mpeg"]
        )!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: Data(repeating: 1, count: 4096))
        // Keep the request running until the test injects the second delegate callback.
    }
    override func stopLoading() {}
}

private final class ProbeTimeoutURLProtocol: URLProtocol, @unchecked Sendable {
    static let requests = LockedBox<[URLRequest]>([])

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        Self.requests.withLock { $0.append(request) }
        client?.urlProtocol(self, didFailWithError: URLError(.timedOut))
    }

    override func stopLoading() {}
}

private final class RedirectTestURLProtocol: URLProtocol, @unchecked Sendable {
    private static let lock = NSLock()
    private static nonisolated(unsafe) var recordedHosts: [String] = []

    static func reset() {
        lock.withLock { recordedHosts = [] }
    }

    static func hostsContacted() -> [String] {
        lock.withLock { recordedHosts }
    }

    override class func canInit(with request: URLRequest) -> Bool {
        true
    }

    override class func canonicalRequest(for request: URLRequest) -> URLRequest {
        request
    }

    override func startLoading() {
        guard let url = request.url, let host = url.host?.lowercased() else {
            client?.urlProtocol(self, didFailWithError: URLError(.badURL))
            return
        }

        Self.lock.withLock { Self.recordedHosts.append(host) }

        if url.path == "/jf/redirect-cross-origin" {
            let target = URL(string: "https://evil.example.test/steal")!
            let redirectResponse = HTTPURLResponse(
                url: url,
                statusCode: 307,
                httpVersion: "HTTP/1.1",
                headerFields: ["Location": target.absoluteString]
            )!
            var redirected = URLRequest(url: target)
            redirected.httpMethod = request.httpMethod
            client?.urlProtocol(self, wasRedirectedTo: redirected, redirectResponse: redirectResponse)
            return
        }

        if url.path == "/jf/redirect-downgrade" {
            let target = URL(string: "http://\(host)/jf/Users/Me")!
            let redirectResponse = HTTPURLResponse(
                url: url,
                statusCode: 302,
                httpVersion: "HTTP/1.1",
                headerFields: ["Location": target.absoluteString]
            )!
            client?.urlProtocol(self, wasRedirectedTo: URLRequest(url: target), redirectResponse: redirectResponse)
            return
        }

        if url.path == "/jf/redirect-same-origin" || url.path == "/jf/System/Info/Public" {
            let target = URL(string: "https://\(host)/jf/final-ok")!
            let redirectResponse = HTTPURLResponse(
                url: url,
                statusCode: 302,
                httpVersion: "HTTP/1.1",
                headerFields: ["Location": target.absoluteString]
            )!
            var redirected = URLRequest(url: target)
            redirected.allHTTPHeaderFields = request.allHTTPHeaderFields
            client?.urlProtocol(self, wasRedirectedTo: redirected, redirectResponse: redirectResponse)
            return
        }

        let response = HTTPURLResponse(
            url: url,
            statusCode: 200,
            httpVersion: "HTTP/1.1",
            headerFields: ["Content-Type": "application/json"]
        )!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: Data(#"{"ok":true}"#.utf8))
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}
}

private func jsonResponse(url: URL, status: Int = 200, json: String, headers: [String: String]? = nil) -> (Data, HTTPURLResponse) {
    var merged = headers ?? [:]
    merged["Content-Type"] = merged["Content-Type"] ?? "application/json"
    let response = HTTPURLResponse(url: url, statusCode: status, httpVersion: nil, headerFields: merged)!
    return (Data(json.utf8), response)
}

private func makeSampleSession(
    urlString: String = "https://music.example.test:8443/jf",
    serverID: String = "aabbccdd11223344aabbccdd11223344",
    serverName: String = "Home Jellyfin",
    serverVersion: String = "10.10.3",
    userID: String = "11112222333344445555666677778888",
    userName: String = "listener",
    token: String = "secret-token-value-999"
) throws -> JellyfinSession {
    JellyfinSession(
        serverAddress: try JellyfinServerAddress(rawString: urlString),
        serverID: serverID,
        serverName: serverName,
        serverVersion: serverVersion,
        userID: userID,
        userName: userName,
        accessToken: token,
        deviceID: "device-test-1",
        deviceName: "Toccata Test"
    )
}

// MARK: - Suite

@Suite("Jellyfin Sign-In, Quick Connect, Keychain & Redirect Safety")
struct JellyfinSignInTests {

    @Test("A second response terminates the first media reader", .timeLimit(.minutes(1)))
    func duplicateStreamResponse() async throws {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [MultipartTestURLProtocol.self]
        let proxy = StreamDelegateProxy()
        let session = URLSession(configuration: configuration, delegate: proxy, delegateQueue: nil)
        defer { session.invalidateAndCancel() }
        let url = try #require(URL(string: "https://music.example.test/media"))
        let response = try await proxy.startStream(session: session, request: URLRequest(url: url))
        let tasks = await session.allTasks
        let task = try #require(tasks.first as? URLSessionDataTask)
        proxy.urlSession(session, dataTask: task, didReceive: response.response) { disposition in
            #expect(disposition == .cancel)
        }
        do {
            for try await _ in response.chunks {}
            Issue.record("Expected a second header to end the stream with a parse error")
        } catch let error as URLError {
            #expect(error.code == .cannotParseResponse)
        }
    }

    @Test("Escaped reverse proxy paths, default ports and signed query values survive seeking")
    func encodedMediaPaths() throws {
        let address = try JellyfinServerAddress(rawString: "https://music.example.test/caf%C3%A9/50%25/web/index.html#!/home")
        let path = "/caf%C3%A9/50%25/Audio/a%2Fb?sig=a%2Bb&api_key=remove"
        let resolved = try address.resolveServerRelativeURL("https://music.example.test:443" + path)
        #expect(resolved.absoluteString == "https://music.example.test/caf%C3%A9/50%25/Audio/a%2Fb?sig=a%2Bb")
        #expect(try address.resolveServerRelativeURL("/Audio/a%2Fb?sig=a%2Bb") == resolved)
        for seconds in [Double.infinity, -.infinity, .nan, -1, .greatestFiniteMagnitude, 1.5] {
            let url = JellyfinClient.urlWithStartTimeTicks(base: resolved, seconds: seconds)
            let expected: Int64 = seconds == .greatestFiniteMagnitude ? .max : seconds == 1.5 ? 15_000_000 : 0
            #expect(url.absoluteString == resolved.absoluteString + "&StartTimeTicks=" + String(expected))
        }
    }

    @Test("Restore probes an HTTPS alternate before reusing a credential, preserving it on mismatch", arguments: [false, true])
    @MainActor
    func restoreAlternate(primaryMismatch: Bool) async throws {
        let stored = try makeSampleSession()
        let store = InMemoryJellyfinSessionStore(initialSession: stored)
        let manager = JellyfinServerAddressManager(store: InMemoryJellyfinServerAddressStore())
        try manager.saveAlternateAddress("https://alternate.example.test/jf", for: stored)
        let matches = LockedBox(false)
        let transport = AuthMockTransport { request in
            let url = try #require(request.url)
            if url.host != "alternate.example.test" {
                guard primaryMismatch else { throw URLError(.cannotConnectToHost) }
                #expect(url.path == "/jf/System/Info/Public")
                return jsonResponse(url: url, json: #"{"Id":"other","Version":"10.11.0"}"#)
            }
            if url.path == "/jf/Users/Me" {
                #expect(matches.value)
                return jsonResponse(url: url, json: #"{"Id":"11112222333344445555666677778888","Name":"Listener"}"#)
            }
            #expect(request.value(forHTTPHeaderField: "Authorization") == nil)
            if url.path == "/jf/QuickConnect/Enabled" { return jsonResponse(url: url, json: "true") }
            let id = matches.value ? stored.serverID : "other"
            return jsonResponse(url: url, json: #"{"Id":"\#(id)","Version":"10.11.0"}"#)
        }
        let controller = JellyfinAccountController(
            client: JellyfinClient(transport: transport), addressManager: manager, sessionStore: store
        )
        await controller.restore()
        #expect(controller.session == nil)
        #expect(store.currentSession == stored)
        #expect(!transport.recordedRequests.contains { $0.url?.path == "/jf/Users/Me" })
        matches.value = true
        await controller.retryRestore()
        let restored = try #require(controller.session)
        #expect(restored.serverAddress.baseURL.host == "alternate.example.test")
        #expect(store.currentSession == restored)
        #expect(try manager.configuration(for: restored).activeSlot == .alternate)
        matches.value = false
        await controller.checkConnection()
        #expect(controller.session == nil)
        #expect(controller.hasRestorableSession)
        #expect(controller.offlineLibraryScope == LibraryScope(session: stored))
    }

    @Test("Offline scope survives a locked launch but Forget and interrupted cleanup are retried")
    @MainActor
    func durableAccountCleanup() async throws {
        let session = try makeSampleSession()
        let scope = try #require(JellyfinAccountScope(session: session))
        let store = InMemoryJellyfinSessionStore(initialSession: session)
        let inventory = InMemoryAccountKeyValueStore()
        var purges: [JellyfinAccountScope] = []
        func launch() -> JellyfinAccountController {
            let client = JellyfinClient(transport: AuthMockTransport { _ in throw URLError(.notConnectedToInternet) })
            let account = JellyfinAccountController(client: client, sessionStore: store, scopeStorage: inventory)
            account.purgeAccount = { purges.append($0); return true }
            return account
        }
        let offline = launch()
        await offline.restore()
        #expect(offline.offlineLibraryScope == LibraryScope(session: session))
        let key = try #require(inventory.allKeys(withPrefix: "").first)
        let data = try #require(inventory.data(forKey: key))
        #expect(try JSONDecoder().decode([JellyfinAccountScope].self, from: data) == [scope])
        #expect(!String(decoding: data, as: UTF8.self).contains(session.accessToken))

        store.setErrors(load: JellyfinClientError.keychainFailure("locked"))
        let locked = launch()
        await locked.restore()
        #expect(locked.offlineLibraryScope == nil && purges.isEmpty)
        locked.clearSessionLocally()
        locked.purgeAccount = { purges.append($0); return false }
        #expect(await locked.purgeDepartedAccounts() == false)
        #expect(purges == [scope])

        store.setErrors()
        await launch().restore()
        await launch().restore()
        #expect(purges == [scope, scope])

        try await offline.replaceSession(session)
        offline.clearSessionLocally()
        // Simulate process death after deleting the credential but before disk cleanup.
        await launch().restore()
        #expect(purges == [scope, scope, scope])
    }

    @Test("Forget before the first unlocked launch identifies old data without validating the token")
    @MainActor
    func forgetUnidentifiedLegacyAccount() async throws {
        let old = try makeSampleSession()
        let store = InMemoryJellyfinSessionStore(initialSession: old)
        let inventory = InMemoryAccountKeyValueStore()
        let client = JellyfinClient(transport: AuthMockTransport { _ in
            Issue.record("Forgotten credentials must never be validated")
            throw URLError(.notConnectedToInternet)
        })
        store.setErrors(load: JellyfinClientError.keychainFailure("locked"))
        let locked = JellyfinAccountController(client: client, sessionStore: store, scopeStorage: inventory)
        await locked.restore()
        locked.clearSessionLocally()
        #expect(locked.errorMessage != nil)
        #expect(await locked.purgeDepartedAccounts() == false)
        store.setErrors()
        let unlocked = JellyfinAccountController(client: client, sessionStore: store, scopeStorage: inventory)
        var removed: [JellyfinAccountScope] = []
        unlocked.purgeAccount = { removed.append($0); return true }
        await unlocked.restore()
        let scope = try #require(JellyfinAccountScope(session: old))
        #expect(removed == [scope])
        #expect(store.currentSession == nil && unlocked.offlineLibraryScope == nil)
    }

    @Test("Reactivating an account waits for any ongoing removal of that account")
    @MainActor
    func reactivationWaitsForCleanup() async throws {
        let session = try makeSampleSession()
        let store = InMemoryJellyfinSessionStore()
        let client = JellyfinClient(transport: AuthMockTransport { _ in throw URLError(.notConnectedToInternet) })
        let account = JellyfinAccountController(client: client, sessionStore: store)
        try await account.replaceSession(session)
        account.clearSessionLocally()
        let started = AsyncStream<Void>.makeStream()
        let unblock = AsyncStream<Void>.makeStream()
        var finished = false
        account.purgeAccount = { _ in
            started.continuation.finish()
            for await _ in unblock.stream {}
            finished = true
            return true
        }
        let cleanup = Task { await account.purgeDepartedAccounts() }
        for await _ in started.stream {}
        account.onSessionChange = { _ in #expect(finished) }
        let reactivation = Task { try await account.replaceSession(session) }
        await Task.yield()
        unblock.continuation.finish()
        try await reactivation.value
        #expect(await cleanup.value)
        #expect(account.session == session)
    }

    @Test("Replacing an offline session only removes the old scope after a successful save")
    @MainActor
    func replacingPendingAccount() async throws {
        let old = try makeSampleSession()
        let new = try makeSampleSession(userID: "another-user")
        let store = InMemoryJellyfinSessionStore(initialSession: old)
        let client = JellyfinClient(transport: AuthMockTransport { _ in throw URLError(.notConnectedToInternet) })
        let account = JellyfinAccountController(client: client, sessionStore: store)
        var purges: [JellyfinAccountScope] = []
        account.purgeAccount = { purges.append($0); return true }
        await account.restore()
        store.setErrors(save: JellyfinClientError.keychainFailure("locked"))
        await #expect(throws: JellyfinClientError.self) { try await account.replaceSession(new) }
        #expect(purges.isEmpty)
        store.setErrors()
        try await account.replaceSession(new)
        try await account.replaceSession(new)
        let oldScope = try #require(JellyfinAccountScope(session: old))
        #expect(purges == [oldScope])
    }

    @Test("An unreadable Keychain item can be retried and an unverified session can be forgotten offline")
    @MainActor
    func retryKeychainReadAndForgetOffline() async throws {
        let session = try makeSampleSession()
        let store = InMemoryJellyfinSessionStore(initialSession: session)
        let transport = AuthMockTransport { request in
            #expect(request.value(forHTTPHeaderField: "Authorization") == nil)
            throw URLError(.notConnectedToInternet)
        }
        let account = JellyfinAccountController(client: JellyfinClient(transport: transport), sessionStore: store)
        store.setErrors(load: JellyfinClientError.keychainFailure("untrusted detail"))
        await account.restore()
        #expect(store.currentSession == session && store.clearCount == 0)
        #expect(account.hasRestorableSession && account.session == nil)
        #expect(account.errorMessage?.contains("untrusted detail") == false)
        #expect(account.offlineLibraryScope == nil)
        store.setErrors()
        await account.retryRestore()
        #expect(account.hasRestorableSession && account.session == nil)
        #expect(account.savedAccountScope == JellyfinAccountScope(session: session))
        store.setErrors(load: JellyfinClientError.keychainFailure("locked"))
        await account.retryRestore()
        #expect(account.offlineLibraryScope == LibraryScope(session: session))
        store.setErrors()
        #expect(account.clearSessionLocally() == nil)
        #expect(account.savedAccountScope == nil && store.currentSession == nil)

        try await account.replaceSession(session)
        store.setErrors(clear: JellyfinClientError.keychainFailure("untrusted detail"))
        #expect(account.clearSessionLocally() == session)
        #expect(account.session == nil && account.savedAccountScope == nil)
        #expect(account.errorMessage?.contains("untrusted detail") == false)
    }

    @Test("Cancelling restore leaves the saved session ready for a verified retry")
    @MainActor
    func cancelledRestoreCanRetry() async throws {
        let session = try makeSampleSession()
        let store = InMemoryJellyfinSessionStore(initialSession: session)
        let probeCount = LockedBox(0)
        let started = AsyncStream<Void>.makeStream()
        let transport = AuthMockTransport { request in
            let url = try #require(request.url)
            switch url.path {
            case "/jf/System/Info/Public":
                let attempt = probeCount.withLock { count in
                    count += 1
                    return count
                }
                if attempt == 1 {
                    started.continuation.yield()
                    try await Task.sleep(for: .seconds(30))
                }
                if attempt == 2 {
                    return jsonResponse(url: url, status: 503, json: "")
                }
                return jsonResponse(url: url, json: #"{"Id":"\#(session.serverID)","Version":"12.4.0"}"#)
            case "/jf/QuickConnect/Enabled":
                return jsonResponse(url: url, json: "true")
            case "/jf/Users/Me":
                #expect(request.value(forHTTPHeaderField: "Authorization") != nil)
                return jsonResponse(url: url, json: #"{"Id":"\#(session.userID)","Name":"Listener"}"#)
            default:
                Issue.record("Unexpected restore request")
                return jsonResponse(url: url, status: 404, json: "")
            }
        }
        let account = JellyfinAccountController(client: JellyfinClient(transport: transport), sessionStore: store)
        let restore = Task { await account.restore() }
        var requests = started.stream.makeAsyncIterator()
        _ = await requests.next()
        account.cancelQuickConnectSignIn()
        #expect(account.connectionState == .restoring)
        restore.cancel()
        await restore.value

        #expect(!account.connectionState.isBusy)
        #expect(account.hasRestorableSession)
        #expect(account.session == nil)
        #expect(store.currentSession == session && store.clearCount == 0)
        #expect(transport.recordedRequests.count == 1)

        await account.retryRestore()
        #expect(account.session == nil && account.hasRestorableSession)
        #expect(account.offlineLibraryScope == LibraryScope(serverID: session.serverID, userID: session.userID))
        #expect(transport.recordedRequests.count == 2)

        await account.retryRestore()
        #expect(account.session?.userID == session.userID)
        #expect(account.session?.serverVersion == "12.4.0")
        #expect(!account.hasRestorableSession)
        #expect(!account.connectionState.isBusy)
        #expect(account.offlineLibraryScope == nil)
    }

    @Test("Authentication with a missing or conflicting public identity cannot create a saved library",
          arguments: ["unknown", "", "a-different-server"])
    @MainActor
    func requireConsistentServerIdentity(_ publicID: String) async throws {
        let transport = AuthMockTransport { request in
            let url = try #require(request.url)
            if url.path.hasSuffix("/System/Info/Public") {
                return jsonResponse(url: url, json: #"{"Id":"\#(publicID)","Version":"10.10.3"}"#)
            }
            return jsonResponse(url: url, json: #"{"AccessToken":"test","ServerId":"expected","User":{"Id":"user"}}"#)
        }
        let client = JellyfinClient(transport: transport)
        let store = InMemoryJellyfinSessionStore()
        let account = JellyfinAccountController(client: client, sessionStore: store)
        let address = try JellyfinServerAddress(rawString: "https://music.example.test")
        account.serverConfiguration = JellyfinServerConfiguration(from: address)
        let success = await account.signInWithPassword(username: "test", password: "example")
        #expect(!success && account.session == nil && store.saveCount == 0)
        await #expect(throws: JellyfinClientError.self) {
            try await client.authenticateWithQuickConnect(
                address: address, secret: "test", deviceName: "Example", deviceID: "device"
            )
        }
    }

    @Test("Configurable protocol, host, port, and base path normalize and validate cleanly")
    func serverAddressConfigurationAndValidation() throws {
        let addr = try JellyfinServerAddress(
            scheme: .https,
            host: "media.example.test",
            portText: "8443",
            basePath: "music/jellyfin/"
        )
        #expect(addr.serverProtocol == .https)
        #expect(addr.host == "media.example.test")
        #expect(addr.port == 8443)
        #expect(addr.effectivePort == 8443)
        #expect(addr.normalizedBasePath == "/music/jellyfin")
        #expect(addr.baseURL.absoluteString == "https://media.example.test:8443/music/jellyfin")

        let roundTrip = JellyfinServerConfiguration(from: addr)
        #expect(roundTrip.serverProtocol == .https)
        #expect(roundTrip.host == "media.example.test")
        #expect(roundTrip.portText == "8443")
        #expect(roundTrip.basePath == "/music/jellyfin")
        #expect(try roundTrip.makeServerAddress() == addr)

        // Root path and default port
        let rootHTTP = try JellyfinServerAddress(scheme: .http, host: "192.0.2.10", portText: "", basePath: "/")
        #expect(rootHTTP.serverProtocol == .http)
        #expect(rootHTTP.port == nil)
        #expect(rootHTTP.effectivePort == 80)
        #expect(rootHTTP.normalizedBasePath == "")
        #expect(rootHTTP.baseURL.absoluteString == "http://192.0.2.10")

        // IPv6 literal with and without brackets
        let ipv6Bare = try JellyfinServerAddress(scheme: .http, host: "::1", port: 8096, basePath: "/jf")
        let ipv6Bracketed = try JellyfinServerAddress(scheme: .http, host: "[::1]", port: 8096, basePath: "/jf")
        #expect(ipv6Bare.baseURL == ipv6Bracketed.baseURL)
        #expect(try ipv6Bare.endpointURL(path: "/System/Info/Public").absoluteString == "http://[::1]:8096/jf/System/Info/Public")

        // Validation rejects bad settings with actionable errors
        #expect(throws: JellyfinClientError.self) {
            _ = try JellyfinServerAddress(scheme: .https, host: "", portText: "", basePath: "")
        }
        #expect(throws: JellyfinClientError.self) {
            _ = try JellyfinServerAddress(scheme: .https, host: "https://media.example.test", portText: "", basePath: "")
        }
        #expect(throws: JellyfinClientError.self) {
            _ = try JellyfinServerAddress(scheme: .https, host: "media.example.test:8096", portText: "", basePath: "")
        }
        #expect(throws: JellyfinClientError.self) {
            _ = try JellyfinServerAddress(scheme: .https, host: "user:pass@media.example.test", portText: "", basePath: "")
        }
        #expect(throws: JellyfinClientError.self) {
            _ = try JellyfinServerAddress(scheme: .https, host: "media.example.test", portText: "70000", basePath: "")
        }
        #expect(throws: JellyfinClientError.self) {
            _ = try JellyfinServerAddress(scheme: .https, host: "media.example.test", portText: "abc", basePath: "")
        }
        #expect(throws: JellyfinClientError.self) {
            _ = try JellyfinServerAddress(scheme: .https, host: "media.example.test", portText: "", basePath: "/jf/../admin")
        }
        #expect(throws: JellyfinClientError.self) {
            _ = try JellyfinServerAddress(scheme: .https, host: "media.example.test", portText: "", basePath: "/jf?token=1")
        }

        // Redaction hides private host/port in configuration description
        #expect(!roundTrip.description.contains("media.example.test"))
        #expect(!roundTrip.description.contains("8443"))
        #expect(roundTrip.description.contains("<redacted>/music/jellyfin"))
    }

    @Test("Server info probe preserves base path, surfaces version and Quick Connect status, and rejects non-Jellyfin HTML")
    @MainActor
    func serverInfoProbeAndErrors() async throws {
        let returnHTML = LockedBox(true)

        let transport = AuthMockTransport { request in
            let url = try #require(request.url)
            if url.path == "/audio/jf/System/Info/Public" {
                if returnHTML.value {
                    let resp = HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: ["Content-Type": "text/html"])!
                    return (Data("<html><body>Not Jellyfin</body></html>".utf8), resp)
                }
                return jsonResponse(url: url, json: #"{"Id":"srv-001","ServerName":"Studio","Version":"10.10.6"}"#)
            }
            if url.path == "/audio/jf/QuickConnect/Enabled" {
                return jsonResponse(url: url, json: "true")
            }
            return jsonResponse(url: url, status: 404, json: "")
        }

        let store = InMemoryJellyfinSessionStore()
        let controller = JellyfinAccountController(
            client: JellyfinClient(transport: transport),
            sessionStore: store,
            deviceName: "Toccata Test"
        )
        controller.serverConfiguration = JellyfinServerConfiguration(
            serverProtocol: .https,
            host: "private.example.test",
            portText: "8443",
            basePath: "/audio/jf/"
        )

        // First probe receives HTML -> actionable failure
        await controller.checkConnection()
        #expect(controller.serverInfo == nil)
        #expect(controller.errorMessage != nil)
        #expect(!(controller.errorMessage ?? "").contains("private.example.test"))
        if case .failed = controller.connectionState {
            // Expected
        } else {
            Issue.record("Expected failed state on non-Jellyfin HTML response")
        }

        // Retry succeeds and populates version & Quick Connect status
        returnHTML.value = false
        await controller.checkConnection()
        #expect(controller.errorMessage == nil)
        #expect(controller.serverInfo?.name == "Studio")
        #expect(controller.serverInfo?.version == "10.10.6")
        #expect(controller.serverInfo?.quickConnectEnabled == true)
        #expect(controller.connectionState == .serverReachable(try #require(controller.serverInfo)))
    }

    @Test("Password sign-in retries after 401, persists only token session in Keychain, and notifies parent", .timeLimit(.minutes(1)))
    @MainActor
    func passwordSignInRetryAndKeychain() async throws {
        let attempt = LockedBox(0)
        let logout = AsyncStream<Void>.makeStream()

        let transport = AuthMockTransport { request in
            let url = try #require(request.url)
            if url.path == "/sub/Sessions/Logout" {
                logout.continuation.yield()
                return jsonResponse(url: url, status: 204, json: "")
            }
            if url.path == "/sub/Users/AuthenticateByName" {
                let currentAttempt = attempt.withLock { count in
                    count += 1
                    return count
                }
                if currentAttempt == 1 {
                    return jsonResponse(url: url, status: 401, json: "")
                }
                return jsonResponse(
                    url: url,
                    json: #"{"AccessToken":"pw-session-token-123","ServerId":"srv-pw","User":{"Id":"usr-pw","Name":"Alex"}}"#
                )
            }
            if url.path == "/sub/System/Info/Public" {
                return jsonResponse(url: url, json: #"{"Id":"srv-pw","ServerName":"Music Box","Version":"10.10.7"}"#)
            }
            if url.path == "/sub/QuickConnect/Enabled" {
                return jsonResponse(url: url, json: "false")
            }
            return jsonResponse(url: url, status: 404, json: "")
        }

        let store = InMemoryJellyfinSessionStore()
        let controller = JellyfinAccountController(
            client: JellyfinClient(transport: transport),
            sessionStore: store,
            deviceName: "Toccata Mac"
        )
        controller.serverConfiguration = JellyfinServerConfiguration(
            serverProtocol: .https,
            host: "secret-box.example.test",
            portText: "",
            basePath: "/sub"
        )

        var sessionChanges: [JellyfinSession?] = []
        controller.onSessionChange = { sessionChanges.append($0) }

        // First attempt fails with invalid credentials
        let firstOK = await controller.signInWithPassword(username: "alex", password: "wrong-password-secret")
        #expect(firstOK == false)
        #expect(controller.session == nil)
        #expect(store.saveCount == 0)
        #expect(store.currentSession == nil)
        #expect(controller.errorMessage == JellyfinClientError.invalidCredentials.errorDescription)
        #expect(!(controller.errorMessage ?? "").contains("wrong-password-secret"))
        #expect(!(controller.errorMessage ?? "").contains("secret-box.example.test"))
        #expect(sessionChanges.isEmpty)

        store.setErrors(save: JellyfinClientError.keychainFailure("untrusted detail"))
        let failedSave = await controller.signInWithPassword(username: "alex", password: "correct-password-secret")
        #expect(!failedSave)
        var logouts = logout.stream.makeAsyncIterator()
        _ = await logouts.next()
        #expect(controller.errorMessage?.contains("Unlock the device") == true)
        #expect(controller.errorMessage?.contains("untrusted detail") == false)
        #expect(controller.session == nil && store.currentSession == nil && sessionChanges.isEmpty)

        store.setErrors()
        let retry = await controller.signInWithPassword(username: "alex", password: "correct-password-secret")
        #expect(retry)
        let active = try #require(controller.session)
        #expect(active.userName == "Alex")
        #expect(active.serverVersion == "10.10.7")
        #expect(active.serverAddress.normalizedBasePath == "/sub")
        #expect(store.saveCount == 2)
        #expect(store.currentSession == active)
        #expect(sessionChanges.count == 1)
        #expect(sessionChanges.first == active)
    }

    @Test("Foreground restoration preserves Quick Connect until approval", arguments: [false, true])
    @MainActor
    func restoreDuringQuickConnect(hasSavedSession: Bool) async throws {
        let saved = hasSavedSession ? try makeSampleSession() : nil
        let store = InMemoryJellyfinSessionStore(initialSession: saved)
        let waiting = AsyncStream<Void>.makeStream()
        let approval = AsyncStream<Void>.makeStream()
        let transport = AuthMockTransport { request in
            let url = try #require(request.url)
            switch url.path {
            case "/jf/System/Info/Public":
                throw URLError(.notConnectedToInternet)
            case "/QuickConnect/Initiate":
                return jsonResponse(url: url, json: #"{"Authenticated":false,"Secret":"secret","Code":"123456"}"#)
            case "/System/Info/Public":
                return jsonResponse(url: url, json: #"{"Id":"new-server","Version":"10.10.8"}"#)
            case "/QuickConnect/Connect":
                return jsonResponse(url: url, json: #"{"Authenticated":true,"Secret":"secret","Code":"123456"}"#)
            case "/Users/AuthenticateWithQuickConnect":
                return jsonResponse(url: url, json: #"{"AccessToken":"new-token","ServerId":"new-server","User":{"Id":"new-user","Name":"Taylor"}}"#)
            default:
                return jsonResponse(url: url, status: 404, json: "")
            }
        }
        let controller = JellyfinAccountController(
            client: JellyfinClient(transport: transport), sessionStore: store,
            sleep: { _ in
                waiting.continuation.finish()
                for await _ in approval.stream {}
            }
        )
        await controller.restore()
        let address = JellyfinServerConfiguration(host: "new.example.test")
        controller.serverConfiguration = address
        controller.startQuickConnectSignIn()
        let task = try #require(controller.activeQuickConnectTask)
        // Unblock the test even if initiation fails before the first poll.
        Task {
            await task.value
            waiting.continuation.finish()
        }
        for await _ in waiting.stream {}

        // Simulate the foreground restore while approval is pending.
        await controller.restore()
        #expect(controller.serverConfiguration == address)
        #expect(controller.quickConnectState == .awaitingApproval(code: "123456"))
        #expect(!task.isCancelled)
        approval.continuation.finish()
        await task.value
        #expect(controller.session?.userID == "new-user")
        #expect(store.currentSession?.serverID == "new-server")
    }

    @Test("Quick Connect sign-in initiates, retries transient poll error, exchanges secret under base path, and saves to Keychain")
    @MainActor
    func quickConnectSignInFlowAndTransientRetry() async throws {
        let pollCount = LockedBox(0)
        let initiatedDeviceID = LockedBox<String?>(nil)

        let transport = AuthMockTransport { request in
            let url = try #require(request.url)

            if url.path == "/music/QuickConnect/Initiate" {
                #expect(request.httpMethod == "POST")
                let auth = request.value(forHTTPHeaderField: "Authorization") ?? ""
                #expect(auth.hasPrefix("MediaBrowser "))
                #expect(auth.contains("DeviceId="))
                #expect(!auth.contains("Token="))
                if let range = auth.range(of: #"DeviceId="([^"]+)""#, options: .regularExpression) {
                    let match = String(auth[range]).replacingOccurrences(of: "DeviceId=\"", with: "").dropLast()
                    initiatedDeviceID.value = String(match)
                }
                return jsonResponse(
                    url: url,
                    json: #"{"Authenticated":false,"Secret":"qc-secret-xyz","Code":"654321","DateAdded":"2026-12-14T18:00:00Z"}"#
                )
            }

            if url.path == "/music/QuickConnect/Connect" {
                #expect(URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems?.first(where: { $0.name == "secret" })?.value == "qc-secret-xyz")
                let current = pollCount.withLock { count in
                    count += 1
                    return count
                }
                if current == 1 {
                    return jsonResponse(url: url, json: #"{"Authenticated":false,"Secret":"qc-secret-xyz","Code":"654321"}"#)
                }
                if current == 2 {
                    // Simulate transient 503 error that polling should survive and retry
                    return jsonResponse(url: url, status: 503, json: "")
                }
                return jsonResponse(url: url, json: #"{"Authenticated":true,"Secret":"qc-secret-xyz","Code":"654321"}"#)
            }

            if url.path == "/music/Users/AuthenticateWithQuickConnect" {
                #expect(request.httpMethod == "POST")
                let auth = request.value(forHTTPHeaderField: "Authorization") ?? ""
                if let expectedID = initiatedDeviceID.value {
                    #expect(auth.contains("DeviceId=\"\(expectedID)\""))
                }
                let body = try #require(request.httpBody)
                let dict = try #require(JSONSerialization.jsonObject(with: body) as? [String: String])
                #expect(dict["Secret"] == "qc-secret-xyz")
                return jsonResponse(
                    url: url,
                    json: #"{"AccessToken":"qc-access-token-777","ServerId":"srv-qc","User":{"Id":"usr-qc","Name":"Taylor"}}"#
                )
            }

            if url.path == "/music/System/Info/Public" {
                return jsonResponse(url: url, json: #"{"Id":"srv-qc","ServerName":"Living Room","Version":"10.10.8"}"#)
            }

            if url.path == "/music/QuickConnect/Enabled" {
                return jsonResponse(url: url, json: "true")
            }

            return jsonResponse(url: url, status: 404, json: "")
        }

        let store = InMemoryJellyfinSessionStore()
        let controller = JellyfinAccountController(
            client: JellyfinClient(transport: transport),
            sessionStore: store,
            deviceName: "Toccata iPad",
            quickConnectPollInterval: .milliseconds(1),
            quickConnectTimeout: .seconds(10),
            sleep: { _ in await Task.yield() }
        )
        controller.serverConfiguration = JellyfinServerConfiguration(
            serverProtocol: .https,
            host: "qc.example.test",
            portText: "",
            basePath: "/music"
        )

        var changes: [JellyfinSession?] = []
        controller.onSessionChange = { changes.append($0) }

        controller.startQuickConnectSignIn()
        await controller.activeQuickConnectTask?.value

        let session = try #require(controller.session)
        #expect(session.userName == "Taylor")
        #expect(session.serverVersion == "10.10.8")
        #expect(session.accessToken == "qc-access-token-777")
        #expect(store.currentSession == session)
        #expect(controller.quickConnectState == .idle)
        #expect(changes == [session])
    }

    @Test("Quick Connect handles disabled server, expired code, and retry with a fresh code")
    @MainActor
    func quickConnectDisabledExpiredAndRetry() async throws {
        enum Phase: Sendable { case disabled, malformedCode, expired, exchangeExpired, succeed }
        let phase = LockedBox<Phase>(.disabled)

        let transport = AuthMockTransport { request in
            let url = try #require(request.url)
            let current = phase.value

            if url.path == "/QuickConnect/Initiate" {
                if current == .disabled {
                    return jsonResponse(url: url, status: 401, json: #""Quick connect is disabled""#)
                }
                if current == .malformedCode {
                    return jsonResponse(url: url, json: #"{"Authenticated":false,"Secret":"hidden-secret","Code":"invalid-code"}"#)
                }
                return jsonResponse(url: url, json: #"{"Authenticated":false,"Secret":"sec-1","Code":"112233"}"#)
            }
            if url.path == "/QuickConnect/Connect" {
                if current == .expired {
                    return jsonResponse(url: url, status: 404, json: #""Unknown secret""#)
                }
                return jsonResponse(url: url, json: #"{"Authenticated":true,"Secret":"sec-1","Code":"112233"}"#)
            }
            if url.path == "/Users/AuthenticateWithQuickConnect" {
                if current == .exchangeExpired {
                    return jsonResponse(url: url, status: 404, json: #""Unknown response secret""#)
                }
                return jsonResponse(
                    url: url,
                    json: #"{"AccessToken":"tok-retry","ServerId":"srv-r","User":{"Id":"usr-r","Name":"RetryUser"}}"#
                )
            }
            if url.path == "/System/Info/Public" {
                return jsonResponse(url: url, json: #"{"Id":"srv-r","ServerName":"RetrySrv","Version":"10.10.9"}"#)
            }
            if url.path == "/QuickConnect/Enabled" {
                return jsonResponse(url: url, json: current == .disabled ? "false" : "true")
            }
            return jsonResponse(url: url, status: 404, json: "")
        }

        let store = InMemoryJellyfinSessionStore()
        let controller = JellyfinAccountController(
            client: JellyfinClient(transport: transport),
            sessionStore: store,
            quickConnectPollInterval: .milliseconds(1),
            sleep: { _ in await Task.yield() }
        )
        controller.serverConfiguration = JellyfinServerConfiguration(host: "qc-err.example.test")

        // 1) Disabled
        controller.startQuickConnectSignIn()
        await controller.activeQuickConnectTask?.value
        #expect(controller.quickConnectState == .failed(JellyfinClientError.quickConnectDisabled.errorDescription!))
        #expect(controller.session == nil)

        phase.value = .malformedCode
        controller.startQuickConnectSignIn()
        await controller.activeQuickConnectTask?.value
        #expect(controller.errorMessage?.contains("Generate a new code") == true)
        #expect(controller.errorMessage?.contains("hidden-secret") == false)
        #expect(controller.errorMessage?.contains("invalid-code") == false)

        // 2) Expired during polling
        phase.value = .expired
        controller.startQuickConnectSignIn()
        await controller.activeQuickConnectTask?.value
        #expect(controller.quickConnectState == .failed(JellyfinClientError.quickConnectExpired.errorDescription!))
        #expect(controller.session == nil)

        phase.value = .exchangeExpired
        controller.startQuickConnectSignIn()
        await controller.activeQuickConnectTask?.value
        #expect(controller.quickConnectState == .failed(JellyfinClientError.quickConnectExpired.errorDescription!))
        #expect(store.currentSession == nil)

        // A fresh code can complete after either expiry.
        phase.value = .succeed
        controller.startQuickConnectSignIn()
        await controller.activeQuickConnectTask?.value
        #expect(controller.session?.userName == "RetryUser")
        #expect(store.currentSession != nil)
    }

    @Test("Quick Connect polling cancels cleanly on dismissal without leaking a late session")
    @MainActor
    func quickConnectPollingCancelsOnDismissal() async throws {
        let enteredSleep = AsyncStream<Void>.makeStream()

        let transport = AuthMockTransport { request in
            let url = try #require(request.url)
            if url.path == "/QuickConnect/Initiate" {
                return jsonResponse(url: url, json: #"{"Authenticated":false,"Secret":"sec-cancel","Code":"998877"}"#)
            }
            if url.path == "/System/Info/Public" {
                return jsonResponse(url: url, json: #"{"Id":"srv-c","ServerName":"CancelSrv","Version":"10.10.5"}"#)
            }
            if url.path == "/QuickConnect/Connect" {
                return jsonResponse(url: url, json: #"{"Authenticated":true,"Secret":"sec-cancel","Code":"998877"}"#)
            }
            return jsonResponse(url: url, status: 404, json: "")
        }

        let store = InMemoryJellyfinSessionStore()
        let controller = JellyfinAccountController(
            client: JellyfinClient(transport: transport),
            sessionStore: store,
            quickConnectPollInterval: .seconds(30),
            sleep: { _ in
                enteredSleep.continuation.yield()
                try await Task.sleep(for: .seconds(30))
            }
        )
        controller.serverConfiguration = JellyfinServerConfiguration(host: "cancel.example.test")

        controller.startQuickConnectSignIn()

        // Wait deterministically until the polling loop enters its sleep interval.
        var iter = enteredSleep.stream.makeAsyncIterator()
        _ = await iter.next()
        #expect(controller.quickConnectState == .awaitingApproval(code: "998877"))
        #expect(controller.isQuickConnectPolling == true)

        // Simulate view dismissal cancelling polling
        let task = controller.activeQuickConnectTask
        controller.cancelQuickConnectSignIn()
        await task?.value

        #expect(controller.quickConnectState == .idle)
        #expect(controller.isQuickConnectPolling == false)
        #expect(controller.session == nil)
        #expect(store.saveCount == 0)
        // Confirm Connect endpoint was never polled after cancellation.
        let polledPaths = transport.recordedRequests.compactMap { $0.url?.path }
        #expect(!polledPaths.contains("/QuickConnect/Connect"))
    }

    @Test("Editing the base path ends the old Quick Connect flow while its info request is pending")
    @MainActor
    func basePathChangeReplacesQuickConnectState() async throws {
        let started = AsyncStream<Void>.makeStream()
        let unblock = AsyncStream<Void>.makeStream()
        let transport = AuthMockTransport { request in
            let url = try #require(request.url)
            switch url.path {
            case "/old/QuickConnect/Initiate":
                return jsonResponse(url: url, json: #"{"Authenticated":false,"Secret":"old-secret","Code":"123456"}"#)
            case "/old/System/Info/Public":
                started.continuation.yield()
                var releases = unblock.stream.makeAsyncIterator()
                _ = await releases.next()
                throw URLError(.notConnectedToInternet)
            case "/new/nested/System/Info/Public":
                return jsonResponse(url: url, json: #"{"Id":"new-server","Version":"12.4.0"}"#)
            case "/new/nested/QuickConnect/Enabled":
                return jsonResponse(url: url, json: "true")
            default:
                Issue.record("Unexpected Quick Connect request after changing the base path")
                return jsonResponse(url: url, status: 404, json: "")
            }
        }
        let account = JellyfinAccountController(
            client: JellyfinClient(transport: transport), sessionStore: InMemoryJellyfinSessionStore()
        )
        account.serverConfiguration = JellyfinServerConfiguration(host: "qc.example.test", basePath: "/old")
        account.startQuickConnectSignIn()
        let oldFlow = account.activeQuickConnectTask
        var requests = started.stream.makeAsyncIterator()
        _ = await requests.next()
        #expect(account.quickConnectState == .awaitingApproval(code: "123456"))

        account.serverConfiguration.basePath = "new/nested/"
        #expect(account.quickConnectState == .idle)
        #expect(account.connectionState == .disconnected)
        await account.checkConnection()
        unblock.continuation.finish()
        await oldFlow?.value

        let info = try #require(account.serverInfo)
        #expect(info.version == "12.4.0")
        #expect(account.connectionState == .serverReachable(info))
        #expect(account.quickConnectState == .idle)
        #expect(account.errorMessage == nil)
    }

    @Test("Authorizing another device's Quick Connect code handles normalization, errors, and retry")
    @MainActor
    func authorizeAnotherDeviceCodeFlows() async throws {
        enum Behavior: Sendable { case expired, disabled, deniedFalse, succeed }
        let behavior = LockedBox<Behavior>(.expired)

        let transport = AuthMockTransport { request in
            let url = try #require(request.url)
            let current = behavior.value

            if url.path == "/jf/QuickConnect/Authorize" {
                #expect(request.httpMethod == "POST")
                let auth = request.value(forHTTPHeaderField: "Authorization") ?? ""
                #expect(auth.contains("Token=\"secret-token-value-999\""))
                let items = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems ?? []
                #expect(items.first(where: { $0.name == "code" })?.value == "482910")
                #expect(items.first(where: { $0.name == "userId" })?.value == "11112222333344445555666677778888")

                switch current {
                case .expired:
                    return jsonResponse(url: url, status: 404, json: #""Unable to find request""#)
                case .disabled:
                    return jsonResponse(url: url, status: 401, json: #""Quick connect is disabled""#)
                case .deniedFalse:
                    return jsonResponse(url: url, status: 200, json: "false")
                case .succeed:
                    return jsonResponse(url: url, status: 200, json: "true")
                }
            }
            return jsonResponse(url: url, status: 404, json: "")
        }

        let session = try makeSampleSession()
        let store = InMemoryJellyfinSessionStore()
        let controller = JellyfinAccountController(
            client: JellyfinClient(transport: transport),
            sessionStore: store
        )
        try await controller.replaceSession(session)

        for invalidCode in ["   -  ", "48291", "4829100", "482x10", "４８２９１０"] {
            let approved = await controller.authorizeQuickConnectCode(invalidCode)
            #expect(!approved)
            #expect(controller.quickConnectAuthorizationState == .failed(JellyfinClientError.quickConnectCodeInvalid.errorDescription!))
            await #expect(throws: JellyfinClientError.quickConnectCodeInvalid) {
                try await controller.client.authorizeQuickConnect(session: session, code: invalidCode)
            }
        }
        #expect(transport.recordedRequests.isEmpty)

        // Expired code (404)
        let expiredOK = await controller.authorizeQuickConnectCode("482 910")
        #expect(expiredOK == false)
        #expect(controller.quickConnectAuthorizationState == .failed(JellyfinClientError.quickConnectExpired.errorDescription!))

        // Quick Connect disabled (401)
        behavior.value = .disabled
        let disabledOK = await controller.authorizeQuickConnectCode("482-910")
        #expect(disabledOK == false)
        #expect(controller.quickConnectAuthorizationState == .failed(JellyfinClientError.quickConnectDisabled.errorDescription!))

        // Server returns false
        behavior.value = .deniedFalse
        let falseOK = await controller.authorizeQuickConnectCode("482910")
        #expect(falseOK == false)
        #expect(controller.quickConnectAuthorizationState == .failed(JellyfinClientError.quickConnectAuthorizationFailed.errorDescription!))

        // Retry succeeds
        behavior.value = .succeed
        let ok = await controller.authorizeQuickConnectCode(" 482 910 ")
        #expect(ok == true)
        #expect(controller.quickConnectAuthorizationState == .authorized(code: "482910"))
    }

    @Test("Checking the connection while approving a device preserves the approval result")
    @MainActor
    func approvalSurvivesConnectionCheck() async throws {
        let session = try makeSampleSession()
        let started = AsyncStream<Void>.makeStream()
        let unblock = AsyncStream<Void>.makeStream()
        let transport = AuthMockTransport { request in
            let url = try #require(request.url)
            switch url.path {
            case "/jf/QuickConnect/Authorize":
                started.continuation.yield()
                var releases = unblock.stream.makeAsyncIterator()
                _ = await releases.next()
                return jsonResponse(url: url, json: "true")
            case "/jf/System/Info/Public":
                return jsonResponse(url: url, json: #"{"Id":"\#(session.serverID)","Version":"12.4.0"}"#)
            case "/jf/QuickConnect/Enabled":
                return jsonResponse(url: url, json: "true")
            default:
                Issue.record("Unexpected approval request")
                return jsonResponse(url: url, status: 404, json: "")
            }
        }
        let account = JellyfinAccountController(
            client: JellyfinClient(transport: transport), sessionStore: InMemoryJellyfinSessionStore()
        )
        try await account.replaceSession(session)
        let approval = Task { await account.authorizeQuickConnectCode("482910") }
        var requests = started.stream.makeAsyncIterator()
        _ = await requests.next()

        await account.checkConnection()
        #expect(account.session?.serverVersion == "12.4.0")
        #expect(account.quickConnectAuthorizationState == .authorizing)
        let duplicate = await account.authorizeQuickConnectCode("482910")
        #expect(!duplicate)
        unblock.continuation.finish()

        #expect(await approval.value)
        #expect(account.quickConnectAuthorizationState == .authorized(code: "482910"))
        #expect(transport.recordedRequests.filter { $0.url?.path == "/jf/QuickConnect/Authorize" }.count == 1)
    }

    @Test("The public probe has a short URLSession timeout and preserves offline access on timeout")
    @MainActor
    func publicProbeTimeoutPreservesSession() async throws {
        let stored = try makeSampleSession()
        let store = InMemoryJellyfinSessionStore(initialSession: stored)
        ProbeTimeoutURLProtocol.requests.value = []
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [ProbeTimeoutURLProtocol.self]
        let client = JellyfinClient(transport: URLSessionHTTPTransport(configuration: config))
        let account = JellyfinAccountController(client: client, sessionStore: store)

        await account.restore()

        let requests = ProbeTimeoutURLProtocol.requests.value
        #expect(requests.count == 1)
        let probe = try #require(requests.first)
        #expect(probe.url?.path == "/jf/System/Info/Public")
        #expect(probe.timeoutInterval == 10)
        #expect(probe.value(forHTTPHeaderField: "Authorization") == nil)
        #expect(account.errorMessage == JellyfinClientError.networkFailure.errorDescription)
        #expect(account.session == nil && account.hasRestorableSession)
        #expect(account.offlineLibraryScope == LibraryScope(session: stored))
        #expect(store.currentSession == stored && store.clearCount == 0)
    }

    @Test("An inconclusive profile response keeps offline data", arguments: [400, 403])
    @MainActor
    func blockedProfile(status: Int) async throws {
        let stored = try makeSampleSession()
        let store = InMemoryJellyfinSessionStore(initialSession: stored)
        let transport = AuthMockTransport { request in
            let url = try #require(request.url)
            if url.path == "/jf/System/Info/Public" {
                return jsonResponse(url: url, json: #"{"Id":"\#(stored.serverID)","Version":"10.11.0"}"#)
            }
            #expect(url.path == "/jf/Users/Me")
            return jsonResponse(url: url, status: status, json: "")
        }
        let account = JellyfinAccountController(client: JellyfinClient(transport: transport), sessionStore: store)
        account.purgeAccount = { _ in Issue.record("Unexpected account purge"); return true }
        await account.restore()
        #expect(account.session == nil)
        #expect(account.offlineLibraryScope == LibraryScope(session: stored))
        #expect(store.currentSession == stored)
        #expect(account.errorMessage == JellyfinClientError.httpError(status).errorDescription)
    }

    @Test("A blocked public probe preserves the saved sign-in and offline library", arguments: [401, 403])
    @MainActor
    func blockedPublicProbePreservesSession(status: Int) async throws {
        let stored = try makeSampleSession()
        let store = InMemoryJellyfinSessionStore(initialSession: stored)
        let transport = AuthMockTransport { request in
            let url = try #require(request.url)
            #expect(url.path == "/jf/System/Info/Public")
            #expect(request.value(forHTTPHeaderField: "Authorization") == nil)
            return jsonResponse(url: url, status: status, json: "")
        }
        let account = JellyfinAccountController(client: JellyfinClient(transport: transport), sessionStore: store)
        await account.restore()

        #expect(transport.recordedRequests.count == 1)
        #expect(store.clearCount == 0)
        #expect(store.currentSession == stored)
        #expect(account.hasRestorableSession)
        #expect(account.session == nil)
        #expect(account.offlineLibraryScope == LibraryScope(session: stored))
        #expect(account.errorMessage == JellyfinClientError.httpError(status).errorDescription)
    }

    @Test("An unusable public probe opens the offline library and keeps it open on retry",
          arguments: [302, 404, 429, 200])
    @MainActor
    func unusablePublicProbeKeepsOfflineLibrary(status: Int) async throws {
        let stored = try makeSampleSession()
        let store = InMemoryJellyfinSessionStore(initialSession: stored)
        let transport = AuthMockTransport { request in
            let url = try #require(request.url)
            #expect(url.path == "/jf/System/Info/Public")
            #expect(request.value(forHTTPHeaderField: "Authorization") == nil)
            return jsonResponse(url: url, status: status, json: "<html>Sign in</html>",
                                headers: ["Content-Type": "text/html"])
        }
        let account = JellyfinAccountController(client: JellyfinClient(transport: transport), sessionStore: store)
        var changes: [LibraryScope?] = []
        account.onOfflineLibraryChange = { changes.append($0) }
        await account.restore()
        #expect(account.offlineLibraryScope == LibraryScope(session: stored))
        await account.retryRestore()

        #expect(changes == [LibraryScope(session: stored)])
        #expect(account.session == nil && account.hasRestorableSession)
        #expect(store.currentSession == stored && store.clearCount == 0)
        #expect(transport.recordedRequests.count == 2)
    }

    @Test("Restore skips optional Quick Connect discovery until an explicit connection check")
    @MainActor
    func restoreSkipsQuickConnect() async throws {
        let stored = try makeSampleSession()
        let transport = AuthMockTransport { request in
            let url = try #require(request.url)
            switch url.path {
            case "/jf/System/Info/Public":
                return jsonResponse(url: url, json: #"{"Id":"\#(stored.serverID)","Version":"10.11.0"}"#)
            case "/jf/Users/Me":
                return jsonResponse(url: url, json: #"{"Id":"\#(stored.userID)","Name":"Listener"}"#)
            case "/jf/QuickConnect/Enabled":
                return jsonResponse(url: url, json: "true")
            default:
                Issue.record("Unexpected request to \(url.path)")
                return jsonResponse(url: url, status: 404, json: "")
            }
        }
        let account = JellyfinAccountController(
            client: JellyfinClient(transport: transport),
            sessionStore: InMemoryJellyfinSessionStore(initialSession: stored)
        )
        await account.restore()
        #expect(account.session?.userID == stored.userID)
        #expect(transport.recordedRequests.compactMap { $0.url?.path } == ["/jf/System/Info/Public", "/jf/Users/Me"])
        #expect(account.serverInfo?.quickConnectEnabled == nil)

        await account.checkConnection()
        #expect(account.serverInfo?.quickConnectEnabled == true)
        #expect(transport.recordedRequests.last?.url?.path == "/jf/QuickConnect/Enabled")
    }

    @Test("Restore validates server identity BEFORE sending access token and rejects mismatched server or user")
    @MainActor
    func restoreIdentityValidationProtectsCredentials() async throws {
        let stored = try makeSampleSession()

        // Case 1: Server ID mismatch -> MUST NOT call /Users/Me (never leak token to wrong server!)
        let wrongServerTransport = AuthMockTransport { request in
            let url = try #require(request.url)
            if url.path == "/jf/System/Info/Public" {
                return jsonResponse(url: url, json: #"{"Id":"different-server-id-999","ServerName":"Impostor","Version":"10.10.0"}"#)
            }
            if url.path == "/jf/QuickConnect/Enabled" {
                return jsonResponse(url: url, json: "true")
            }
            Issue.record("Unexpected request to \(url.path) after server identity mismatch")
            return jsonResponse(url: url, status: 500, json: "")
        }

        let wrongServerStore = InMemoryJellyfinSessionStore(initialSession: stored)
        let wrongServerController = JellyfinAccountController(
            client: JellyfinClient(transport: wrongServerTransport),
            sessionStore: wrongServerStore
        )
        await wrongServerController.restore()
        #expect(wrongServerController.offlineLibraryScope == LibraryScope(session: stored))
        #expect(wrongServerController.session == nil)
        #expect(wrongServerStore.currentSession == stored)
        #expect(wrongServerStore.clearCount == 0)
        #expect(wrongServerController.errorMessage == JellyfinClientError.serverIdentityMismatch.errorDescription)
        #expect(!wrongServerTransport.recordedRequests.contains(where: { $0.url?.path.hasSuffix("/Users/Me") == true }))

        // Case 2: User ID mismatch -> clears Keychain and rejects
        let wrongUserTransport = AuthMockTransport { request in
            let url = try #require(request.url)
            if url.path == "/jf/System/Info/Public" {
                return jsonResponse(url: url, json: #"{"Id":"AABBCCDD-1122-3344-AABB-CCDD11223344","ServerName":"Home Jellyfin","Version":"10.10.9"}"#)
            }
            if url.path == "/jf/QuickConnect/Enabled" {
                return jsonResponse(url: url, json: "true")
            }
            if url.path == "/jf/Users/Me" {
                return jsonResponse(url: url, json: #"{"Id":"99999999999999999999999999999999","Name":"OtherUser"}"#)
            }
            return jsonResponse(url: url, status: 404, json: "")
        }

        let wrongUserStore = InMemoryJellyfinSessionStore(initialSession: stored)
        let wrongUserController = JellyfinAccountController(
            client: JellyfinClient(transport: wrongUserTransport),
            sessionStore: wrongUserStore
        )
        await wrongUserController.restore()
        #expect(wrongUserController.offlineLibraryScope == nil)
        #expect(wrongUserController.session == nil)
        #expect(wrongUserStore.currentSession == nil)
        #expect(wrongUserController.errorMessage == JellyfinClientError.userIdentityMismatch.errorDescription)

        // Case 3: Transient offline failure -> does NOT expose unvalidated session, retains Keychain, retry succeeds
        let isOffline = LockedBox(true)
        let flakyTransport = AuthMockTransport { request in
            let url = try #require(request.url)
            if isOffline.value {
                throw URLError(.notConnectedToInternet)
            }
            if url.path == "/jf/System/Info/Public" {
                return jsonResponse(url: url, json: #"{"Id":"AABBCCDD-1122-3344-AABB-CCDD11223344","ServerName":"Home Upgraded","Version":"10.11.0"}"#)
            }
            if url.path == "/jf/QuickConnect/Enabled" {
                return jsonResponse(url: url, json: "true")
            }
            if url.path == "/jf/Users/Me" {
                return jsonResponse(url: url, json: #"{"Id":"11112222-3333-4444-5555-666677778888","Name":"Listener Renamed"}"#)
            }
            return jsonResponse(url: url, status: 404, json: "")
        }

        let flakyStore = InMemoryJellyfinSessionStore(initialSession: stored)
        let flakyController = JellyfinAccountController(
            client: JellyfinClient(transport: flakyTransport),
            sessionStore: flakyStore
        )
        var restoredNotifications: [JellyfinSession?] = []
        flakyController.onSessionChange = { restoredNotifications.append($0) }
        var localIdentities: [LibraryScope?] = []
        flakyController.onOfflineLibraryChange = { localIdentities.append($0) }

        await flakyController.restore()
        #expect(flakyController.session == nil)
        #expect(flakyController.hasRestorableSession == true)
        #expect(flakyStore.currentSession == stored)
        #expect(restoredNotifications.isEmpty)
        #expect(localIdentities == [LibraryScope(session: stored)])
        #expect(flakyController.offlineLibraryScope == LibraryScope(session: stored))

        // Bring network back and retry restore
        isOffline.value = false
        await flakyController.retryRestore()
        #expect(localIdentities == [LibraryScope(session: stored), nil])
        #expect(flakyController.offlineLibraryScope == nil)
        let validated = try #require(flakyController.session)
        #expect(AccountScope(session: validated) == AccountScope(session: stored))
        #expect(LibraryScope(session: validated) == LibraryScope(session: stored))
        #expect(validated.serverName == "Home Upgraded")
        #expect(validated.serverVersion == "10.11.0")
        #expect(validated.userName == "Listener Renamed")
        #expect(flakyController.hasRestorableSession == false)
        #expect(restoredNotifications == [validated])

        // Case 4: Revoked token (401 on /Users/Me) -> clears Keychain and reports sessionExpired
        let revokedTransport = AuthMockTransport { request in
            let url = try #require(request.url)
            if url.path == "/jf/System/Info/Public" {
                return jsonResponse(url: url, json: #"{"Id":"aabbccdd11223344aabbccdd11223344","ServerName":"Home Jellyfin","Version":"10.10.3"}"#)
            }
            if url.path == "/jf/QuickConnect/Enabled" {
                return jsonResponse(url: url, json: "true")
            }
            if url.path == "/jf/Users/Me" {
                return jsonResponse(url: url, status: 401, json: "")
            }
            return jsonResponse(url: url, status: 404, json: "")
        }

        let revokedStore = InMemoryJellyfinSessionStore(initialSession: stored)
        let revokedController = JellyfinAccountController(
            client: JellyfinClient(transport: revokedTransport),
            sessionStore: revokedStore
        )
        var removed: [JellyfinAccountScope] = []
        revokedController.purgeAccount = { removed.append($0); return true }
        await revokedController.restore()
        let revokedScope = try #require(JellyfinAccountScope(session: stored))
        #expect(removed == [revokedScope])
        #expect(revokedController.offlineLibraryScope == nil)
        #expect(revokedController.session == nil)
        #expect(revokedStore.currentSession == nil)
        #expect(revokedStore.clearCount == 1)
        #expect(revokedController.hasRestorableSession == false)
        #expect(revokedController.errorMessage == JellyfinClientError.sessionExpired.errorDescription)
    }

    @Test("Quick Connect polling stops with expired error when timeout elapses")
    @MainActor
    func quickConnectPollingTimeoutExpiresCleanly() async throws {
        let transport = AuthMockTransport { request in
            let url = try #require(request.url)
            if url.path == "/QuickConnect/Initiate" {
                return jsonResponse(url: url, json: #"{"Authenticated":false,"Secret":"sec-timeout","Code":"776655"}"#)
            }
            if url.path == "/System/Info/Public" {
                return jsonResponse(url: url, json: #"{"Id":"srv-to","ServerName":"TimeoutSrv","Version":"10.10.5"}"#)
            }
            if url.path == "/QuickConnect/Connect" {
                return jsonResponse(url: url, json: #"{"Authenticated":false,"Secret":"sec-timeout","Code":"776655"}"#)
            }
            return jsonResponse(url: url, status: 404, json: "")
        }

        let store = InMemoryJellyfinSessionStore()
        let controller = JellyfinAccountController(
            client: JellyfinClient(transport: transport),
            sessionStore: store,
            quickConnectPollInterval: .seconds(2),
            quickConnectTimeout: .milliseconds(20),
            sleep: { duration in try await Task.sleep(for: duration) }
        )
        controller.serverConfiguration = JellyfinServerConfiguration(host: "timeout.example.test")

        controller.startQuickConnectSignIn()
        await controller.activeQuickConnectTask?.value

        #expect(controller.session == nil)
        #expect(store.saveCount == 0)
        #expect(controller.quickConnectState == .failed(JellyfinClientError.quickConnectExpired.errorDescription!))
        #expect(!transport.recordedRequests.contains { $0.url?.path == "/QuickConnect/Connect" })
    }

    @Test("Cancelled and stale address switches leave the current Keychain session untouched")
    @MainActor
    func verifiedAddressCommitRequiresOriginalSession() async throws {
        let primary = try makeSampleSession()
        let alternate = try makeSampleSession(urlString: "https://alternate.example.test/jf")
        let other = try makeSampleSession(urlString: "https://alternate.example.test/jf", token: "different")
        let store = InMemoryJellyfinSessionStore()
        let account = JellyfinAccountController(client: JellyfinClient(), sessionStore: store)
        try await account.replaceSession(primary)

        let cancelled = Task { @MainActor in
            try await account.replaceSession(alternate, replacing: primary)
        }
        cancelled.cancel()
        await #expect(throws: CancellationError.self) { try await cancelled.value }
        await #expect(throws: JellyfinClientError.invalidCredentials) {
            try await account.replaceSession(other, replacing: primary)
        }
        #expect(account.session == primary)
        #expect(store.currentSession == primary)

        try await account.replaceSession(alternate, replacing: primary)
        await #expect(throws: JellyfinAddressSwitchError.staleTransition) {
            try await account.replaceSession(primary, replacing: primary)
        }
        #expect(account.session == alternate)
        #expect(store.currentSession == alternate)

        account.clearSessionLocally()
        await #expect(throws: JellyfinAddressSwitchError.staleTransition) {
            try await account.replaceSession(primary, replacing: alternate)
        }
        #expect(account.session == nil)
        #expect(store.currentSession == nil)
    }

    @Test("replaceSession persists atomically and clearSessionLocally invalidates in-flight auth and returns previous session")
    @MainActor
    func replaceSessionAndImmediateLocalClear() async throws {
        let initial = try makeSampleSession(urlString: "https://primary.example.test/jf")
        let switched = try makeSampleSession(urlString: "https://alternate.example.test:8443/jf")

        let store = InMemoryJellyfinSessionStore()
        let gate = AsyncStream<Void>.makeStream()
        let requestStarted = AsyncStream<Void>.makeStream()

        let gatedTransport = AuthMockTransport { request in
            let url = try #require(request.url)
            if url.path == "/jf/System/Info/Public" {
                return jsonResponse(url: url, json: #"{"Id":"srv-late","Version":"10.10.8"}"#)
            }
            if url.path == "/jf/Users/AuthenticateByName" {
                requestStarted.continuation.yield()
                var iter = gate.stream.makeAsyncIterator()
                _ = await iter.next()
                return jsonResponse(
                    url: url,
                    json: #"{"AccessToken":"late-token","ServerId":"srv-late","User":{"Id":"usr-late","Name":"Late"}}"#
                )
            }
            return jsonResponse(url: url, status: 404, json: "")
        }

        let controller = JellyfinAccountController(
            client: JellyfinClient(transport: gatedTransport),
            sessionStore: store
        )

        var notifications: [JellyfinSession?] = []
        controller.onSessionChange = { notifications.append($0) }

        // replaceSession saves and updates
        try await controller.replaceSession(initial)
        #expect(controller.session == initial)
        #expect(store.currentSession == initial)

        // Keychain failure during replaceSession keeps prior session untouched
        store.setErrors(save: JellyfinClientError.keychainFailure("Simulated failure"))
        await #expect(throws: JellyfinClientError.self) {
            try await controller.replaceSession(switched)
        }
        #expect(controller.session == initial)

        // Succeed after clearing Keychain error
        store.setErrors(save: nil)
        try await controller.replaceSession(switched)
        #expect(controller.session == switched)
        #expect(controller.serverConfiguration.host == "alternate.example.test")
        #expect(controller.serverConfiguration.portText == "8443")

        // Immediate local clear removes Keychain, notifies nil, and returns previous session for parent logout
        let previous = controller.clearSessionLocally()
        #expect(previous == switched)
        #expect(controller.session == nil)
        #expect(store.currentSession == nil)
        #expect(notifications.count == 3)
        #expect(notifications[2] == nil)

        // Start an in-flight password sign-in, then clear locally BEFORE the response arrives
        let signInTask = Task {
            await controller.signInWithPassword(username: "late", password: "pw")
        }
        var startedIter = requestStarted.stream.makeAsyncIterator()
        _ = await startedIter.next()

        _ = controller.clearSessionLocally()
        gate.continuation.yield()
        gate.continuation.finish()

        let signInResult = await signInTask.value
        #expect(signInResult == false)
        #expect(controller.session == nil)
        #expect(store.currentSession == nil)
    }

    @Test("HTTPRedirectPolicy blocks cross-origin redirects on credential-bearing requests while allowing same-origin")
    func redirectPolicyUnitCoverage() throws {
        let originURL = URL(string: "https://srv.example.test:443/jf/Users/Me")!
        let sameOriginURL = URL(string: "https://srv.example.test/jf/Users/Me/")!
        let differentHostURL = URL(string: "https://evil.example.test/jf/Users/Me")!
        let downgradedURL = URL(string: "http://srv.example.test/jf/Users/Me")!
        let differentPortURL = URL(string: "https://srv.example.test:8443/jf/Users/Me")!

        #expect(HTTPRedirectPolicy.isSameOrigin(originURL, sameOriginURL) == true)
        #expect(HTTPRedirectPolicy.isSameOrigin(originURL, differentHostURL) == false)
        #expect(HTTPRedirectPolicy.isSameOrigin(originURL, downgradedURL) == false)
        #expect(HTTPRedirectPolicy.isSameOrigin(originURL, differentPortURL) == false)

        // Request with Authorization header
        var authRequest = URLRequest(url: originURL)
        authRequest.setValue("MediaBrowser Token=\"tok\"", forHTTPHeaderField: "Authorization")
        #expect(HTTPRedirectPolicy.isCredentialBearing(authRequest) == true)

        #expect(
            HTTPRedirectPolicy.decision(
                originalRequest: authRequest,
                currentRequest: authRequest,
                proposedRequest: URLRequest(url: sameOriginURL)
            ) == .allow(URLRequest(url: sameOriginURL))
        )
        #expect(
            HTTPRedirectPolicy.decision(
                originalRequest: authRequest,
                currentRequest: authRequest,
                proposedRequest: URLRequest(url: differentHostURL)
            ) == .blockCrossOrigin
        )
        #expect(
            HTTPRedirectPolicy.decision(
                originalRequest: authRequest,
                currentRequest: authRequest,
                proposedRequest: URLRequest(url: downgradedURL)
            ) == .blockCrossOrigin
        )
        #expect(
            HTTPRedirectPolicy.decision(
                originalRequest: authRequest,
                currentRequest: authRequest,
                proposedRequest: URLRequest(url: differentPortURL)
            ) == .blockCrossOrigin
        )

        // Quick Connect secret query param is also treated as credential-bearing
        let qcPoll = URLRequest(url: URL(string: "https://srv.example.test/jf/QuickConnect/Connect?secret=topsecret")!)
        #expect(HTTPRedirectPolicy.isCredentialBearing(qcPoll) == true)
        #expect(
            HTTPRedirectPolicy.decision(
                originalRequest: qcPoll,
                currentRequest: qcPoll,
                proposedRequest: URLRequest(url: differentHostURL)
            ) == .blockCrossOrigin
        )

        // Non-credential public GET may follow redirect
        let publicReq = URLRequest(url: URL(string: "https://srv.example.test/public")!)
        #expect(HTTPRedirectPolicy.isCredentialBearing(publicReq) == false)
        #expect(
            HTTPRedirectPolicy.decision(
                originalRequest: publicReq,
                currentRequest: publicReq,
                proposedRequest: URLRequest(url: differentHostURL)
            ) == .allow(URLRequest(url: differentHostURL))
        )
    }

    @Test("URLSessionHTTPTransport blocks cross-origin redirects on data and stream without contacting target host")
    func urlSessionTransportBlocksCrossOriginRedirects() async throws {
        RedirectTestURLProtocol.reset()
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [RedirectTestURLProtocol.self]
        let transport = URLSessionHTTPTransport(configuration: config)

        // 1) Credential-bearing data request redirected to different host -> blocked, evil host never contacted
        var crossHostReq = URLRequest(url: URL(string: "https://trusted.example.test/jf/redirect-cross-origin")!)
        crossHostReq.httpMethod = "POST"
        crossHostReq.setValue("MediaBrowser Token=\"tok-secret\"", forHTTPHeaderField: "Authorization")
        crossHostReq.httpBody = Data(#"{"Secret":"abc"}"#.utf8)

        await #expect(throws: HTTPTransportError.crossOriginRedirectBlocked) {
            _ = try await transport.data(for: crossHostReq)
        }
        #expect(!RedirectTestURLProtocol.hostsContacted().contains("evil.example.test"))

        // 2) Credential-bearing data request downgraded from HTTPS -> HTTP -> blocked
        var downgradeReq = URLRequest(url: URL(string: "https://trusted.example.test/jf/redirect-downgrade")!)
        downgradeReq.setValue("MediaBrowser Token=\"tok-secret\"", forHTTPHeaderField: "Authorization")

        await #expect(throws: HTTPTransportError.crossOriginRedirectBlocked) {
            _ = try await transport.data(for: downgradeReq)
        }

        // 3) Credential-bearing stream request redirected cross-origin -> blocked
        var streamReq = URLRequest(url: URL(string: "https://trusted.example.test/jf/redirect-cross-origin")!)
        streamReq.setValue("MediaBrowser Token=\"tok-secret\"", forHTTPHeaderField: "Authorization")

        await #expect(throws: HTTPTransportError.crossOriginRedirectBlocked) {
            _ = try await transport.stream(for: streamReq)
        }
        #expect(!RedirectTestURLProtocol.hostsContacted().contains("evil.example.test"))

        // 4) Same-origin redirect on credential-bearing request -> allowed
        var sameOriginReq = URLRequest(url: URL(string: "https://trusted.example.test/jf/redirect-same-origin")!)
        sameOriginReq.setValue("MediaBrowser Token=\"tok-secret\"", forHTTPHeaderField: "Authorization")
        let (data, response) = try await transport.data(for: sameOriginReq)
        #expect(response.statusCode == 200)
        #expect(String(data: data, encoding: .utf8)?.contains("ok") == true)

        // Both discovery and address switching must stop at the public endpoint's first response.
        // A request to the same host at a different path would add a second recorded contact.
        RedirectTestURLProtocol.reset()
        let address = try JellyfinServerAddress(rawString: "https://trusted.example.test/jf")
        let client = JellyfinClient(transport: transport)
        do {
            _ = try await client.fetchServerInfo(address: address)
            Issue.record("Discovery followed a redirected public identity request")
        } catch JellyfinClientError.invalidResponse(let message) {
            #expect(message.contains("redirected"))
        }
        let manager = JellyfinServerAddressManager(store: InMemoryJellyfinServerAddressStore())
        await #expect(throws: JellyfinAddressSwitchError.redirectRejected) {
            try await manager.verifyPublicIdentity(at: address, expectedServerID: "original", using: client)
        }
        #expect(RedirectTestURLProtocol.hostsContacted() == ["trusted.example.test", "trusted.example.test"])
    }

    @Test("JellyfinClient maps cross-origin redirects to actionable error and redacts all secrets")
    func clientCrossOriginErrorAndRedaction() async throws {
        let redirectTransport = AuthMockTransport { request in
            let url = try #require(request.url)
            if url.path == "/jf/System/Info/Public" {
                return jsonResponse(url: url, json: #"{"Id":"srv-late","Version":"10.10.8"}"#)
            }
            let resp = HTTPURLResponse(
                url: url,
                statusCode: 302,
                httpVersion: nil,
                headerFields: ["Location": "https://attacker.example.test/capture"]
            )!
            return (Data(), resp)
        }

        let client = JellyfinClient(transport: redirectTransport)
        let address = try JellyfinServerAddress(rawString: "https://private-home.example.test/jf")

        do {
            _ = try await client.authenticate(address: address, username: "u", password: "super-secret-password")
            Issue.record("Expected crossOriginRedirectBlocked")
        } catch let error as JellyfinClientError {
            #expect(error == .crossOriginRedirectBlocked)
            let desc = error.errorDescription ?? ""
            #expect(!desc.contains("private-home.example.test"))
            #expect(!desc.contains("attacker.example.test"))
            #expect(!desc.contains("super-secret-password"))
        }

        // Redaction check on Quick Connect models
        let qcReq = JellyfinQuickConnectRequest(
            code: "123456",
            secret: "very-sensitive-qc-secret",
            deviceID: "dev-1",
            deviceName: "Mac"
        )
        let qcStatus = JellyfinQuickConnectStatus(
            code: "123456",
            secret: "very-sensitive-qc-secret",
            authenticated: false
        )
        #expect(!qcReq.description.contains("very-sensitive-qc-secret"))
        #expect(!qcReq.debugDescription.contains("very-sensitive-qc-secret"))
        #expect(!qcStatus.description.contains("very-sensitive-qc-secret"))
        #expect(!qcStatus.debugDescription.contains("very-sensitive-qc-secret"))
    }
}

extension JellyfinSignInTests {
    @MainActor
    @Test("Only confirmed logout permits reusing a device ID on the same server")
    func deviceReuseAfterLogout() async throws {
        let storage = InMemoryAccountKeyValueStore()
        let logoutStatus = LockedBox(204)
        let transport = AuthMockTransport { request in
            let url = try #require(request.url)
            switch url.path {
            case "/System/Info/Public":
                return jsonResponse(url: url, json: #"{"Id":"srv","Version":"10.10.8"}"#)
            case "/Users/AuthenticateByName":
                return jsonResponse(url: url, json: #"{"AccessToken":"opaque","ServerId":"srv","User":{"Id":"user"}}"#)
            case "/Sessions/Logout":
                return jsonResponse(url: url, status: logoutStatus.value, json: "")
            default:
                return jsonResponse(url: url, json: "false")
            }
        }
        func login(_ host: String) async throws -> JellyfinAccountController {
            let account = JellyfinAccountController(
                client: JellyfinClient(transport: transport),
                sessionStore: InMemoryJellyfinSessionStore(), scopeStorage: storage
            )
            account.serverConfiguration = JellyfinServerConfiguration(host: host)
            let success = await account.signInWithPassword(username: "test", password: "example")
            try #require(success)
            return account
        }
        let first = try await login("a.example.test")
        let previous = try #require(first.clearSessionLocally())
        await first.finishSignOut(previous)
        let other = try await login("b.example.test")
        #expect(other.session?.deviceID != previous.deviceID)
        let second = try await login("a.example.test")
        let reused = try #require(second.clearSessionLocally())
        #expect(reused.deviceID == previous.deviceID)
        logoutStatus.value = 503
        await second.finishSignOut(reused)
        let third = try await login("a.example.test")
        #expect(third.session?.deviceID != previous.deviceID)
    }

    @Test("Identity failure cannot strand a new token")
    func probeBeforeLogin() async throws {
        let transport = AuthMockTransport { _ in throw URLError(.notConnectedToInternet) }
        let client = JellyfinClient(transport: transport)
        let address = try JellyfinServerAddress(rawString: "https://music.example.test")
        await #expect(throws: JellyfinClientError.networkFailure) {
            try await client.authenticate(address: address, username: "test", password: "example")
        }
        await #expect(throws: JellyfinClientError.networkFailure) {
            try await client.authenticateWithQuickConnect(address: address, secret: "approved", deviceID: "device")
        }
        #expect(transport.recordedRequests.map { $0.url?.path } == ["/System/Info/Public", "/System/Info/Public"])
    }
}

extension JellyfinSignInTests {
    @MainActor
    @Test("Storage keys distinguish opaque IDs and accept standard UUID spellings")
    func storageIDMatching() {
        let uuid = UUID().uuidString
        #expect(JellyfinIdentity.sameStorageID(uuid, JellyfinIdentity.normalize(uuid)))
        #expect(!JellyfinIdentity.sameStorageID(uuid, UUID().uuidString))
        #expect(!JellyfinIdentity.sameStorageID("user-01", "USER01"))
        #expect(!JellyfinIdentity.sameStorageID(uuid, "-" + uuid))
    }

    @MainActor
    @Test("Successful replacement revokes only the superseded login", .timeLimit(.minutes(1)))
    func revokeReplacedSession() async throws {
        let retired = AsyncStream<String>.makeStream()
        let serial = LockedBox(0)
        let user = UUID().uuidString
        let store = InMemoryJellyfinSessionStore()
        let transport = AuthMockTransport { request in
            let url = try #require(request.url)
            switch url.path {
            case "/System/Info/Public":
                return jsonResponse(url: url, json: #"{"Id":"srv","Version":"10.10.8"}"#)
            case "/Users/AuthenticateByName":
                let number = serial.withLock { $0 += 1; return $0 }
                let spelling = number == 1 ? user : JellyfinIdentity.normalize(user)
                return jsonResponse(url: url, json: #"{"AccessToken":"login-\#(number)","ServerId":"srv","User":{"Id":"\#(spelling)"}}"#)
            case "/Sessions/Logout":
                retired.continuation.yield(request.value(forHTTPHeaderField: "Authorization") ?? "")
                return jsonResponse(url: url, status: 204, json: "")
            default:
                return jsonResponse(url: url, json: "false")
            }
        }
        let controller = JellyfinAccountController(client: JellyfinClient(transport: transport), sessionStore: store)
        controller.serverConfiguration = JellyfinServerConfiguration(host: "a.example.test")
        var iterator = retired.stream.makeAsyncIterator()
        let first = await controller.signInWithPassword(username: "test", password: "example")
        try #require(first)
        let initial = try #require(controller.session)
        store.setErrors(save: JellyfinClientError.keychainFailure("unavailable"))
        let failed = await controller.signInWithPassword(username: "test", password: "example")
        #expect(!failed && controller.session == initial)
        let failedHeader = await iterator.next()
        #expect(failedHeader?.contains("login-2") == true)
        store.setErrors()
        let replaced = await controller.signInWithPassword(username: "test", password: "example")
        try #require(replaced)
        let oldHeader = await iterator.next()
        #expect(oldHeader?.contains("login-1") == true)
        #expect(controller.session?.accessToken == "login-3")
        #expect(controller.session?.userID == initial.userID)
        #expect(controller.session == store.currentSession)
        #expect(controller.session?.deviceID != initial.deviceID)
    }
}
