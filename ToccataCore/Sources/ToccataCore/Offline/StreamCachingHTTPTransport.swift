import Foundation
import os

/// Injectable `HTTPTransport` wrapper for `AudioPlaybackEngine` that tees live audio
/// stream chunks directly to `StreamCacheStore` on disk as the decoder pulls them.
///
/// Guarantees:
/// - Pull-driven `AsyncThrowingStream(unfolding:)` preserves exact upstream/downstream backpressure.
/// - Writes each chunk incrementally to a staging `FileHandle` (no whole-track RAM buffering).
/// - Uses the single live HTTP response already opened by `AudioPlaybackEngine` (no duplicate download).
/// - Strips its internal correlation header before forwarding requests to `upstream`.
/// - Skips caching for byte-range requests, seeked transcodes (`StartTimeTicks > 0`), and non-200 responses.
/// - Disk or validation errors never interrupt live audio playback.
public final class StreamCachingHTTPTransport: HTTPTransport, Sendable {
    static let internalTokenHeader = "X-Toccata-Stream-Cache-Token"

    private struct BindingRecord: Sendable {
        let descriptor: StreamCacheRequestDescriptor
        let createdAt: Date
    }

    private struct BindingState: Sendable {
        var byToken: [String: BindingRecord] = [:]
    }

    public let upstream: any HTTPTransport
    public let cache: StreamCacheStore

    private let bindings = OSAllocatedUnfairLock(initialState: BindingState())
    private let maxBindings: Int
    private let pendingCommits = DispatchGroup()

    /// Wait for cache work submitted by completed streams. Playback never needs this barrier.
    func waitForPendingCommits() async {
        await withCheckedContinuation { continuation in
            pendingCommits.notify(queue: .global()) { continuation.resume() }
        }
    }

    public init(
        upstream: any HTTPTransport,
        cache: StreamCacheStore,
        maxBindings: Int = 256
    ) {
        self.upstream = upstream
        self.cache = cache
        self.maxBindings = max(16, maxBindings)
    }

    // MARK: - Request Binding API

    /// Binds an `AudioStreamRequest` to its cache descriptor so streaming it through
    /// `AudioPlaybackEngine` will incrementally tee and cache the complete audio file.
    public func bind(
        _ request: AudioStreamRequest,
        scope: AccountScope,
        track: JellyfinTrack
    ) -> AudioStreamRequest {
        let descriptor = StreamCacheRequestDescriptor(scope: scope, track: track, request: request)
        return bind(request, descriptor: descriptor)
    }

    /// Binds an `AudioStreamRequest` using an explicit `StreamCacheRequestDescriptor`.
    public func bind(
        _ request: AudioStreamRequest,
        descriptor: StreamCacheRequestDescriptor
    ) -> AudioStreamRequest {
        let token = UUID().uuidString
        let record = BindingRecord(descriptor: descriptor, createdAt: Date())
        bindings.withLock { state in
            state.byToken[token] = record
            pruneLocked(&state)
        }

        var headers = request.headers
        headers[Self.internalTokenHeader] = token

        return AudioStreamRequest(
            url: request.url,
            headers: headers,
            seekURLBuilder: request.seekURLBuilder,
            fileTypeHint: request.fileTypeHint,
            expectedDuration: request.expectedDuration,
            requestedMode: request.requestedMode,
            negotiatedMethod: request.negotiatedMethod,
            sourceContainer: request.sourceContainer,
            sourceCodec: request.sourceCodec,
            sourceBitrate: request.sourceBitrate,
            expectedContentLength: request.expectedContentLength,
            negotiatedTranscodeContainer: request.negotiatedTranscodeContainer,
            negotiatedTranscodeCodec: request.negotiatedTranscodeCodec,
            selectedQuality: request.selectedQuality,
            sourceSampleRate: request.sourceSampleRate,
            sourceChannels: request.sourceChannels,
            targetOutputChannels: request.targetOutputChannels,
            directPlayEligibleAtMaximum: request.directPlayEligibleAtMaximum,
            selectionNotes: request.selectionNotes
        )
    }

    /// Removes all pending request bindings belonging to `scope` (for sign-out or cache clear).
    public func unbind(scope: AccountScope) {
        bindings.withLock { state in
            state.byToken = state.byToken.filter { $0.value.descriptor.scope != scope }
        }
    }

    /// Removes all pending request bindings across all scopes.
    public func unbindAll() {
        bindings.withLock { state in
            state.byToken.removeAll()
        }
    }

    // MARK: - HTTPTransport

    public func data(for request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        let cleaned = stripInternalHeader(from: request)
        return try await upstream.data(for: cleaned)
    }

    public func dataWithoutRedirects(for request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        try await upstream.dataWithoutRedirects(for: stripInternalHeader(from: request))
    }

    public func stream(for request: URLRequest) async throws -> HTTPResponseChunkStream {
        let descriptor = resolveDescriptor(for: request)
        let generation: UInt64?
        if let descriptor {
            generation = await cache.currentGeneration(for: descriptor.scope)
        } else {
            generation = nil
        }
        let cleanedRequest = stripInternalHeader(from: request)
        let upstreamStream = try await upstream.stream(for: cleanedRequest)

        guard let descriptor, let generation,
              resolveDescriptor(for: request) != nil,
              Self.isCacheableRequest(cleanedRequest, response: upstreamStream.response) else {
            return upstreamStream
        }

        let contentType = upstreamStream.response.value(forHTTPHeaderField: "Content-Type")
        let httpContentLength = Self.parseContentLength(from: upstreamStream.response)

        let ticket: StreamCacheStore.StagingTicket?
        do {
            ticket = try await cache.beginStaging(
                for: descriptor,
                contentType: contentType,
                responseURL: upstreamStream.response.url ?? cleanedRequest.url,
                expectedGeneration: generation
            )
        } catch {
            ticket = nil
        }

        guard let ticket,
              let tee = StreamCacheTeeSession(
                  cache: cache,
                  ticket: ticket,
                  descriptor: descriptor,
                  httpContentLength: httpContentLength
              ) else {
            return upstreamStream
        }

        // Box the iterator behind a single-consumer unfolding closure so backpressure is preserved 1:1.
        let iteratorBox = UncheckedIteratorBox(upstreamStream.chunks.makeAsyncIterator())
        let teedChunks = AsyncThrowingStream<Data, Error>(unfolding: { [pendingCommits] in
            try await withTaskCancellationHandler {
                do {
                    if let chunk = try await iteratorBox.next() {
                        tee.append(chunk)
                        return chunk
                    } else {
                        tee.finishCleanEOF(pendingCommits: pendingCommits)
                        return nil
                    }
                } catch {
                    tee.abort()
                    throw error
                }
            } onCancel: {
                tee.abort()
            }
        })

        return HTTPResponseChunkStream(response: upstreamStream.response, chunks: teedChunks)
    }

    // MARK: - Private Helpers

    private func resolveDescriptor(for request: URLRequest) -> StreamCacheRequestDescriptor? {
        guard let token = request.value(forHTTPHeaderField: Self.internalTokenHeader) else { return nil }
        return bindings.withLock { $0.byToken[token]?.descriptor }
    }

    private func stripInternalHeader(from request: URLRequest) -> URLRequest {
        guard request.value(forHTTPHeaderField: Self.internalTokenHeader) != nil else {
            return request
        }
        var copy = request
        copy.setValue(nil, forHTTPHeaderField: Self.internalTokenHeader)
        return copy
    }

    private func pruneLocked(_ state: inout BindingState) {
        let cutoff = Date().addingTimeInterval(-3600)
        if state.byToken.count > maxBindings {
            state.byToken = state.byToken.filter { $0.value.createdAt >= cutoff }
            if state.byToken.count > maxBindings {
                let sortedKeys = state.byToken.sorted { $0.value.createdAt < $1.value.createdAt }.map(\.key)
                let removeCount = state.byToken.count - maxBindings
                for key in sortedKeys.prefix(removeCount) {
                    state.byToken.removeValue(forKey: key)
                }
            }
        }
    }

    private static func isCacheableRequest(_ request: URLRequest, response: HTTPURLResponse) -> Bool {
        // Must be HTTP 200 OK full body (never 206 partial or error status).
        guard response.statusCode == 200,
              response.value(forHTTPHeaderField: "Content-Range") == nil else { return false }

        // Only GET requests are cacheable.
        if let method = request.httpMethod?.uppercased(), method != "GET" {
            return false
        }

        // Never cache partial byte-range requests.
        if let range = request.value(forHTTPHeaderField: "Range"),
           !range.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return false
        }

        // Never cache seeked Jellyfin transcode streams (StartTimeTicks > 0).
        if let url = request.url,
           let queryItems = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems {
            for item in queryItems where item.name.lowercased() == "starttimeticks" {
                if let raw = item.value, let ticks = Int64(raw), ticks > 0 {
                    return false
                }
            }
        }

        return true
    }

    private static func parseContentLength(from response: HTTPURLResponse) -> Int64? {
        if let raw = response.value(forHTTPHeaderField: "Content-Length"),
           let value = Int64(raw.trimmingCharacters(in: .whitespacesAndNewlines)),
           value > 0 {
            return value
        }
        if response.expectedContentLength > 0 {
            return response.expectedContentLength
        }
        return nil
    }
}

/// Wraps an `AsyncThrowingStream.AsyncIterator` for use inside `AsyncThrowingStream(unfolding:)`
/// where only one pull executes at a time.
private final class UncheckedIteratorBox: @unchecked Sendable {
    private var iterator: AsyncThrowingStream<Data, Error>.AsyncIterator

    init(_ iterator: AsyncThrowingStream<Data, Error>.AsyncIterator) {
        self.iterator = iterator
    }

    func next() async throws -> Data? {
        try await iterator.next()
    }
}

/// Incremental disk-tee session writing chunks directly to a staging file handle
/// and atomically committing only on clean EOF.
private final class StreamCacheTeeSession: Sendable {
    private struct State: @unchecked Sendable {
        var handle: FileHandle?
        var bytesWritten: Int64 = 0
        var terminated: Bool = false
    }

    private let cache: StreamCacheStore
    private let ticket: StreamCacheStore.StagingTicket
    private let descriptor: StreamCacheRequestDescriptor
    private let httpContentLength: Int64?
    private let state: OSAllocatedUnfairLock<State>

    init?(
        cache: StreamCacheStore,
        ticket: StreamCacheStore.StagingTicket,
        descriptor: StreamCacheRequestDescriptor,
        httpContentLength: Int64?
    ) {
        guard let handle = try? FileHandle(forWritingTo: ticket.stagingURL) else {
            cache.discardStaging(ticket: ticket)
            return nil
        }
        self.cache = cache
        self.ticket = ticket
        self.descriptor = descriptor
        self.httpContentLength = httpContentLength
        self.state = OSAllocatedUnfairLock(initialState: State(handle: handle))
    }

    deinit {
        abort()
    }

    func append(_ chunk: Data) {
        guard !chunk.isEmpty else { return }
        let shouldRemoveFile = state.withLock { state -> Bool in
            guard !state.terminated, let handle = state.handle else { return false }
            let nextTotal = state.bytesWritten + Int64(chunk.count)
            if nextTotal > ticket.maxEntryBytes {
                try? handle.close()
                state.handle = nil
                state.terminated = true
                return true
            }
            do {
                try handle.write(contentsOf: chunk)
                state.bytesWritten = nextTotal
                return false
            } catch {
                try? handle.close()
                state.handle = nil
                state.terminated = true
                return true
            }
        }
        if shouldRemoveFile {
            cache.discardStaging(ticket: ticket)
        }
    }

    func finishCleanEOF(pendingCommits: DispatchGroup) {
        // Exactly one of EOF and abort takes ownership. Repeated pulls and deinit
        // must leave the file alone once the finalizer owns it.
        let result = state.withLock { state -> (FileHandle, Int64)? in
            guard !state.terminated, let handle = state.handle else { return nil }
            state.terminated = true
            state.handle = nil
            return (handle, state.bytesWritten)
        }
        guard let (handle, bytesWritten) = result else { return }
        guard !Task.isCancelled else {
            try? handle.close()
            cache.discardStaging(ticket: ticket)
            return
        }

        pendingCommits.enter()
        Task.detached(priority: .utility) { [cache, ticket, descriptor, httpContentLength] in
            defer { pendingCommits.leave() }
            do {
                try handle.close()
            } catch {
                cache.discardStaging(ticket: ticket)
                return
            }
            await cache.commitStaging(
                ticket: ticket,
                descriptor: descriptor,
                bytesWritten: bytesWritten,
                httpContentLength: httpContentLength
            )
        }
    }

    func abort() {
        let shouldCleanup = state.withLock { state -> Bool in
            guard !state.terminated else { return false }
            state.terminated = true
            try? state.handle?.close()
            state.handle = nil
            return true
        }
        if shouldCleanup {
            cache.discardStaging(ticket: ticket)
        }
    }
}
