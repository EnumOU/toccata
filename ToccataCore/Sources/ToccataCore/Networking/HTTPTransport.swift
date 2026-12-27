import Foundation

/// A streaming HTTP response yielding incremental body chunks as they arrive.
public struct HTTPResponseChunkStream: Sendable {
    public let response: HTTPURLResponse
    public let chunks: AsyncThrowingStream<Data, Error>

    public init(response: HTTPURLResponse, chunks: AsyncThrowingStream<Data, Error>) {
        self.response = response
        self.chunks = chunks
    }
}

/// Injectable HTTP transport used by both Jellyfin API calls and incremental audio decoders.
public protocol HTTPTransport: Sendable {
    func data(for request: URLRequest) async throws -> (Data, HTTPURLResponse)
    /// Return the first HTTP response. A redirect cannot establish the identity of the original endpoint.
    func dataWithoutRedirects(for request: URLRequest) async throws -> (Data, HTTPURLResponse)
    func stream(for request: URLRequest) async throws -> HTTPResponseChunkStream
    func artworkStream(for request: URLRequest) async throws -> HTTPResponseChunkStream
}

public extension HTTPTransport {
    func artworkStream(for request: URLRequest) async throws -> HTTPResponseChunkStream {
        try await stream(for: request)
    }

    /// Transports that follow redirects must override this method.
    func dataWithoutRedirects(for request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        try await data(for: request)
    }
}

public enum HTTPTransportError: Error, LocalizedError, Equatable, Sendable {
    case nonHTTPResponse
    case cancelled
    case httpStatus(Int, String?)
    case crossOriginRedirectBlocked

    public var errorDescription: String? {
        switch self {
        case .nonHTTPResponse:
            return String(localized: "Received an invalid non-HTTP response.")
        case .cancelled:
            return String(localized: "The network request was cancelled.")
        case let .httpStatus(code, message):
            if let message, !message.isEmpty {
                return String(localized: "Server returned HTTP \(code): \(message)")
            }
            return String(localized: "Server returned HTTP \(code).")
        case .crossOriginRedirectBlocked:
            return String(localized: "Blocked a redirect to a different server origin for a credential-bearing request.")
        }
    }
}

/// Evaluates HTTP redirects so credential-bearing requests never cross origins
/// (scheme, host, or effective port).
public enum HTTPRedirectPolicy: Sendable {
    public struct Origin: Hashable, Sendable {
        public let scheme: String
        public let host: String
        public let port: Int

        public init(scheme: String, host: String, port: Int) {
            self.scheme = scheme
            self.host = host
            self.port = port
        }
    }

    public enum RedirectDecision: Equatable, Sendable {
        case allow(URLRequest)
        case blockCrossOrigin
    }

    private static let sensitiveHeaderNames: Set<String> = [
        "authorization",
        "proxy-authorization",
        "x-emby-authorization",
        "x-emby-token",
        "x-mediabrowser-token",
        "cookie"
    ]

    private static let sensitiveQueryNames: Set<String> = [
        "secret",
        "token",
        "api_key",
        "apikey",
        "access_token"
    ]

    public static func origin(for url: URL) -> Origin? {
        guard let components = URLComponents(url: url, resolvingAgainstBaseURL: true),
              let rawScheme = components.scheme?.lowercased(),
              rawScheme == "http" || rawScheme == "https",
              let rawHost = components.host?.lowercased(),
              !rawHost.isEmpty else {
            return nil
        }
        let defaultPort = (rawScheme == "https") ? 443 : 80
        let effectivePort = components.port ?? defaultPort
        return Origin(scheme: rawScheme, host: rawHost, port: effectivePort)
    }

    public static func isSameOrigin(_ lhs: URL, _ rhs: URL) -> Bool {
        guard let leftOrigin = origin(for: lhs),
              let rightOrigin = origin(for: rhs) else {
            return false
        }
        return leftOrigin == rightOrigin
    }

    public static func isCredentialBearing(_ request: URLRequest) -> Bool {
        if let headers = request.allHTTPHeaderFields {
            for (name, value) in headers {
                if sensitiveHeaderNames.contains(name.lowercased()),
                   !value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    return true
                }
            }
        }
        if let url = request.url,
           let queryItems = URLComponents(url: url, resolvingAgainstBaseURL: true)?.queryItems {
            for item in queryItems {
                if sensitiveQueryNames.contains(item.name.lowercased()),
                   let value = item.value, !value.isEmpty {
                    return true
                }
            }
        }
        if let method = request.httpMethod?.uppercased(),
           method == "POST" || method == "PUT" || method == "PATCH",
           let body = request.httpBody, !body.isEmpty {
            return true
        }
        return false
    }

    public static func decision(
        originalRequest: URLRequest?,
        currentRequest: URLRequest?,
        proposedRequest: URLRequest
    ) -> RedirectDecision {
        let carriesCredentials =
            (originalRequest.map(isCredentialBearing) ?? false)
            || (currentRequest.map(isCredentialBearing) ?? false)
            || isCredentialBearing(proposedRequest)

        guard carriesCredentials else {
            return .allow(proposedRequest)
        }

        guard let proposedURL = proposedRequest.url else {
            return .blockCrossOrigin
        }

        if let originalURL = originalRequest?.url, !isSameOrigin(originalURL, proposedURL) {
            return .blockCrossOrigin
        }
        if let currentURL = currentRequest?.url, !isSameOrigin(currentURL, proposedURL) {
            return .blockCrossOrigin
        }
        guard originalRequest?.url != nil || currentRequest?.url != nil else {
            return .blockCrossOrigin
        }
        return .allow(proposedRequest)
    }
}

/// Default `URLSession`-backed transport that streams chunks directly via `URLSessionDataDelegate`
/// without buffering entire responses in memory, and prevents credential-bearing requests from
/// following redirects across origins.
public final class URLSessionHTTPTransport: HTTPTransport, @unchecked Sendable {
    private let session: URLSession
    // A paused media stream must not occupy a connection from the API session.
    private let artworkSession: URLSession
    private let artworkProxy = StreamDelegateProxy()
    private let streamSession: URLSession
    private let delegateProxy: StreamDelegateProxy

    public init(configuration: URLSessionConfiguration = .ephemeral) {
        let proxy = StreamDelegateProxy()
        let config = configuration
        config.urlCache = nil
        config.requestCachePolicy = .reloadIgnoringLocalCacheData
        config.httpCookieStorage = nil
        config.httpShouldSetCookies = false
        config.urlCredentialStorage = nil
        self.delegateProxy = proxy
        self.session = URLSession(configuration: config)
        self.artworkSession = URLSession(configuration: config, delegate: artworkProxy, delegateQueue: nil)
        self.streamSession = URLSession(configuration: config, delegate: proxy, delegateQueue: nil)
    }

    deinit {
        session.invalidateAndCancel()
        streamSession.invalidateAndCancel()
        artworkSession.invalidateAndCancel()
    }

    public func data(for request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        try await data(for: request, followRedirects: true)
    }

    public func dataWithoutRedirects(for request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        try await data(for: request, followRedirects: false)
    }

    private func data(for request: URLRequest, followRedirects: Bool) async throws -> (Data, HTTPURLResponse) {
        let redirectGuard = DataTaskRedirectGuard(followRedirects: followRedirects)
        let data: Data
        let response: URLResponse
        do {
            (data, response) = try await session.data(for: request, delegate: redirectGuard)
        } catch {
            guard let redirect = redirectGuard.blockedResponse else { throw error }
            (data, response) = (Data(), redirect)
        }
        try Task.checkCancellation()
        if followRedirects, redirectGuard.blockedResponse != nil {
            throw HTTPTransportError.crossOriginRedirectBlocked
        }
        guard let http = response as? HTTPURLResponse else { throw HTTPTransportError.nonHTTPResponse }
        return (data, http)
    }

    public func artworkStream(for request: URLRequest) async throws -> HTTPResponseChunkStream {
        try await artworkProxy.startStream(session: artworkSession, request: request)
    }

    public func stream(for request: URLRequest) async throws -> HTTPResponseChunkStream {
        try await delegateProxy.startStream(session: streamSession, request: request)
    }
}

private final class DataTaskRedirectGuard: NSObject, URLSessionTaskDelegate, @unchecked Sendable {
    private let lock = NSLock()
    private let followRedirects: Bool
    private var _blockedResponse: HTTPURLResponse?

    init(followRedirects: Bool) {
        self.followRedirects = followRedirects
    }

    var blockedResponse: HTTPURLResponse? {
        lock.withLock { _blockedResponse }
    }

    func urlSession(
        _ session: URLSession,
        task: URLSessionTask,
        willPerformHTTPRedirection response: HTTPURLResponse,
        newRequest request: URLRequest,
        completionHandler: @escaping (URLRequest?) -> Void
    ) {
        if followRedirects, case let .allow(allowedRequest) = HTTPRedirectPolicy.decision(
            originalRequest: task.originalRequest,
            currentRequest: task.currentRequest,
            proposedRequest: request
        ) {
            completionHandler(allowedRequest)
            return
        }
        // The headers are sufficient to reject the redirect. Don't wait for its response body.
        lock.withLock { _blockedResponse = response }
        completionHandler(nil)
        task.cancel()
    }
}

final class StreamDelegateProxy: NSObject, URLSessionDataDelegate, @unchecked Sendable {
    private final class ActiveStream {
        var responseContinuation: CheckedContinuation<HTTPResponseChunkStream, Error>?
        weak var body: StreamBody?
        var didBlockCrossOriginRedirect = false
    }

    private let lock = NSLock()
    private var streams: [Int: ActiveStream] = [:]

    func startStream(session: URLSession, request: URLRequest) async throws -> HTTPResponseChunkStream {
        let task = session.dataTask(with: request)
        let active = ActiveStream()

        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                lock.lock()
                active.responseContinuation = continuation
                streams[task.taskIdentifier] = active
                lock.unlock()
                task.resume()
            }
        } onCancel: {
            task.cancel()
        }
    }

    func urlSession(
        _ session: URLSession,
        task: URLSessionTask,
        willPerformHTTPRedirection response: HTTPURLResponse,
        newRequest request: URLRequest,
        completionHandler: @escaping (URLRequest?) -> Void
    ) {
        switch HTTPRedirectPolicy.decision(
            originalRequest: task.originalRequest,
            currentRequest: task.currentRequest,
            proposedRequest: request
        ) {
        case let .allow(allowedRequest):
            completionHandler(allowedRequest)
        case .blockCrossOrigin:
            lock.lock()
            streams[task.taskIdentifier]?.didBlockCrossOriginRedirect = true
            lock.unlock()
            completionHandler(nil)
            task.cancel()
        }
    }

    func urlSession(
        _ session: URLSession,
        dataTask: URLSessionDataTask,
        didReceive response: URLResponse,
        completionHandler: @escaping (URLSession.ResponseDisposition) -> Void
    ) {
        lock.lock()
        // A multipart response cannot replace the body already handed to the reader.
        if let active = streams[dataTask.taskIdentifier], active.responseContinuation == nil {
            streams.removeValue(forKey: dataTask.taskIdentifier)
            let body = active.body
            lock.unlock()
            body?.finish(URLError(.cannotParseResponse))
            completionHandler(.cancel)
            return
        }
        let blocked = streams[dataTask.taskIdentifier]?.didBlockCrossOriginRedirect ?? false
        if blocked {
            let active = streams.removeValue(forKey: dataTask.taskIdentifier)
            lock.unlock()
            active?.responseContinuation?.resume(throwing: HTTPTransportError.crossOriginRedirectBlocked)
            active?.responseContinuation = nil
            completionHandler(.cancel)
            return
        }
        lock.unlock()

        guard let http = response as? HTTPURLResponse else {
            lock.lock()
            let active = streams.removeValue(forKey: dataTask.taskIdentifier)
            lock.unlock()
            active?.responseContinuation?.resume(throwing: HTTPTransportError.nonHTTPResponse)
            active?.responseContinuation = nil
            completionHandler(.cancel)
            return
        }

        let body = StreamBody(task: dataTask)
        let stream = AsyncThrowingStream<Data, Error>(unfolding: { try await body.next() })

        lock.lock()
        guard let active = streams[dataTask.taskIdentifier] else {
            lock.unlock()
            completionHandler(.cancel)
            return
        }
        active.body = body
        let responseContinuation = active.responseContinuation
        active.responseContinuation = nil
        lock.unlock()

        responseContinuation?.resume(returning: HTTPResponseChunkStream(response: http, chunks: stream))
        completionHandler(.allow)
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        guard !data.isEmpty else { return }
        lock.lock()
        let body = streams[dataTask.taskIdentifier]?.body
        lock.unlock()
        body?.receive(data)
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        lock.lock()
        let active = streams.removeValue(forKey: task.taskIdentifier)
        lock.unlock()
        guard let active else { return }

        if let responseContinuation = active.responseContinuation {
            active.responseContinuation = nil
            if active.didBlockCrossOriginRedirect {
                responseContinuation.resume(throwing: HTTPTransportError.crossOriginRedirectBlocked)
            } else if let error {
                responseContinuation.resume(throwing: error)
            } else {
                responseContinuation.resume(throwing: HTTPTransportError.nonHTTPResponse)
            }
            return
        }

        active.body?.finish(error)
    }
}

/// Each audio request has one consumer. Pause the network task when the decoder falls behind.
/// Dropping chunks would change file offsets and corrupt compressed audio.
private final class StreamBody: @unchecked Sendable {
    private let task: URLSessionDataTask
    private let lock = NSLock()
    private var chunks: [Data] = []
    private var bytes = 0
    private var suspended = false
    private var waiter: CheckedContinuation<Data?, Error>?
    private var end: Result<Data?, Error>?

    init(task: URLSessionDataTask) { self.task = task }

    deinit { task.cancel() }

    func receive(_ data: Data) {
        lock.lock()
        defer { lock.unlock() }
        guard end == nil else { return }
        if let waiter {
            self.waiter = nil
            waiter.resume(returning: data)
        } else {
            chunks.append(data)
            bytes += data.count
            if !suspended && bytes >= 512 * 1024 {
                suspended = true
                task.suspend()
            }
        }
    }

    func finish(_ error: Error?) {
        lock.lock()
        defer { lock.unlock() }
        guard end == nil else { return }
        let result: Result<Data?, Error> = error.map { .failure($0) } ?? .success(nil)
        end = result
        waiter?.resume(with: result)
        waiter = nil
    }

    func next() async throws -> Data? {
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                lock.lock()
                defer { lock.unlock() }
                if Task.isCancelled {
                    continuation.resume(throwing: CancellationError())
                } else if !chunks.isEmpty {
                    let chunk = chunks.removeFirst()
                    bytes -= chunk.count
                    if suspended && bytes <= 256 * 1024 {
                        suspended = false
                        task.resume()
                    }
                    continuation.resume(returning: chunk)
                } else if let end {
                    continuation.resume(with: end)
                } else {
                    waiter = continuation
                }
            }
        } onCancel: {
            self.finish(CancellationError())
            self.task.cancel()
        }
    }
}
