import AudioToolbox
import AVFAudio
import Foundation

/// Common interface for local, HTTP-range, and progressive streaming audio decoders.
public protocol AudioTrackDecoder: AnyObject, Sendable {
    var sourceFormat: AVAudioFormat { get }
    var sourceFormatSummary: AudioFormatSummary { get }
    var duration: Double { get }
    var totalFrames: AVAudioFramePosition? { get }
    var currentFrame: AVAudioFramePosition { get }
    var canSeekNatively: Bool { get }
    var deliveryReport: PlaybackDeliveryReport { get }

    func readNextBuffer(frameCapacity: AVAudioFrameCount) throws -> AVAudioPCMBuffer?
    func seek(toFrame frame: AVAudioFramePosition) throws
    func cancel()
}

/// Helper for constructing standard non-interleaved Float32 formats including multichannel (>2ch).
enum PCMFormatFactory {
    static func makeFloat32Format(
        sampleRate: Double,
        channels: AVAudioChannelCount,
        channelLayout: AVAudioChannelLayout? = nil
    ) -> AVAudioFormat? {
        guard sampleRate > 0, channels > 0 else { return nil }
        if channels <= 2 {
            return AVAudioFormat(
                commonFormat: .pcmFormatFloat32,
                sampleRate: sampleRate,
                channels: channels,
                interleaved: false
            )
        }
        if let channelLayout, channelLayout.channelCount == channels {
            return AVAudioFormat(
                commonFormat: .pcmFormatFloat32,
                sampleRate: sampleRate,
                interleaved: false,
                channelLayout: channelLayout
            )
        }
        let standardTag: AudioChannelLayoutTag
        switch channels {
        case 3: standardTag = kAudioChannelLayoutTag_MPEG_3_0_A
        case 4: standardTag = kAudioChannelLayoutTag_Quadraphonic
        case 5: standardTag = kAudioChannelLayoutTag_MPEG_5_0_A
        case 6: standardTag = kAudioChannelLayoutTag_MPEG_5_1_A
        case 7: standardTag = kAudioChannelLayoutTag_MPEG_6_1_A
        case 8: standardTag = kAudioChannelLayoutTag_MPEG_7_1_C
        default: standardTag = kAudioChannelLayoutTag_DiscreteInOrder | channels
        }
        guard let fallbackLayout = AVAudioChannelLayout(layoutTag: standardTag)
            ?? AVAudioChannelLayout(layoutTag: kAudioChannelLayoutTag_DiscreteInOrder | channels) else {
            return nil
        }
        return AVAudioFormat(
            commonFormat: .pcmFormatFloat32,
            sampleRate: sampleRate,
            interleaved: false,
            channelLayout: fallbackLayout
        )
    }
}

/// The caller can cancel before the blocking initializer has a reader to wake.
final class StreamOpenCancellation: @unchecked Sendable {
    private let lock = NSLock()
    private var cancelled = false
    private var handler: (@Sendable () -> Void)?

    func register(_ handler: @escaping @Sendable () -> Void) {
        lock.lock()
        if cancelled {
            lock.unlock()
            handler()
        } else {
            self.handler = handler
            lock.unlock()
        }
    }

    func cancel() {
        lock.lock()
        cancelled = true
        let handler = self.handler
        self.handler = nil
        lock.unlock()
        handler?()
    }
}

/// Factory that opens local files, range-backed HTTP direct streams, or progressive transcoded streams.
public enum AudioDecoderFactory {
    // Core Audio callbacks and progressive header waits are synchronous. Keep these
    // waits off Swift's cooperative executor, including during fallback and retries.
    private static let openQueue = DispatchQueue(
        label: "ToccataCore.HTTPDecoderOpen", qos: .userInitiated, attributes: .concurrent
    )

    private static func openBlockingDecoder<Decoder: AudioTrackDecoder>(
        _ makeDecoder: @escaping @Sendable (StreamOpenCancellation) throws -> Decoder
    ) async throws -> Decoder {
        let cancellation = StreamOpenCancellation()
        return try await withTaskCancellationHandler {
            guard !Task.isCancelled else { throw AudioPlaybackError.cancelled }
            let result: Result<Decoder, Error> = await withCheckedContinuation { continuation in
                openQueue.async {
                    continuation.resume(returning: Result { try makeDecoder(cancellation) })
                }
            }
            // AudioFileOpenWithCallbacks may translate a cancelled read into a parse
            // error. Don't start a fallback or retry for a superseded open.
            guard !Task.isCancelled else { throw AudioPlaybackError.cancelled }
            return try result.get()
        } onCancel: {
            cancellation.cancel()
        }
    }

    public static func open(
        source: AudioTrackSource,
        transport: any HTTPTransport,
        outputRoute: String,
        recoveryPolicy: StreamRecoveryPolicy = .default,
        startPositionSeconds: Double = 0,
        onRecoveryEvent: (@Sendable (StreamRecoveryState) -> Void)? = nil
    ) async throws -> any AudioTrackDecoder {
        switch source {
        case let .localFile(url, _, expectedDuration):
            return try LocalFileAudioDecoder(url: url, expectedDuration: expectedDuration, outputRoute: outputRoute)
        case let .httpStream(request, _):
            let openResult = try await openInitialHTTPStream(
                request: request,
                transport: transport,
                recoveryPolicy: recoveryPolicy,
                startPositionSeconds: startPositionSeconds,
                onRecoveryEvent: onRecoveryEvent
            )
            let chunkStream = openResult.stream
            let status = chunkStream.response.statusCode
            let contentLength = parseContentLength(from: chunkStream.response)
            let acceptRanges = (chunkStream.response.value(forHTTPHeaderField: "Accept-Ranges") ?? "").lowercased()
            let supportsRanges = acceptRanges.contains("bytes") || status == 206

            // For direct streams with known Content-Length and byte-range support, prefer the
            // bounded LRU range-backed ExtAudioFile decoder (supports trailing M4A moov & exact seeking).
            if request.requestedMode == .directStream,
               let contentLength, contentLength > 0,
               supportsRanges {
                do {
                    return try await openBlockingDecoder { cancellation in
                        try HTTPRangeAudioDecoder(
                            request: request,
                            initialStream: chunkStream,
                            contentLength: contentLength,
                            supportsByteRanges: true,
                            transport: transport,
                            outputRoute: outputRoute,
                            recoveryPolicy: recoveryPolicy,
                            initialRecoveryAttempts: openResult.recoveryAttempts,
                            onRecoveryEvent: onRecoveryEvent,
                            openCancellation: cancellation
                        )
                    }
                } catch is CancellationError {
                    throw AudioPlaybackError.cancelled
                } catch AudioPlaybackError.cancelled {
                    throw AudioPlaybackError.cancelled
                } catch AudioPlaybackError.streamOpenFailed {
                    // Fall back to progressive stream decoder using a fresh stream only when ExtAudioFile
                    // cannot parse the format via callbacks (never mask range/network/HTTP failures).
                    let retryResult = try await openInitialHTTPStream(
                        request: request,
                        transport: transport,
                        recoveryPolicy: recoveryPolicy,
                        startPositionSeconds: startPositionSeconds,
                        initialAttemptsUsed: openResult.recoveryAttempts,
                        onRecoveryEvent: onRecoveryEvent
                    )
                    return try await openBlockingDecoder { cancellation in
                        try ProgressiveStreamAudioDecoder(
                            request: request,
                            initialStream: retryResult.stream,
                            contentLength: parseContentLength(from: retryResult.stream.response),
                            supportsByteRanges: supportsRanges,
                            transport: transport,
                            outputRoute: outputRoute,
                            startPositionSeconds: startPositionSeconds,
                            recoveryPolicy: recoveryPolicy,
                            initialRecoveryAttempts: retryResult.recoveryAttempts,
                            onRecoveryEvent: onRecoveryEvent,
                            openCancellation: cancellation
                        )
                    }
                }
            }

            // For forced/negotiated server-transcoded streams (or streams without byte-range support),
            // decode incrementally via AudioFileStream + AudioConverter, retrying boundedly if the
            // connection drops before initial audio headers arrive.
            return try await openProgressiveWithHeaderRecovery(
                request: request,
                firstStream: chunkStream,
                supportsByteRanges: supportsRanges,
                transport: transport,
                outputRoute: outputRoute,
                startPositionSeconds: startPositionSeconds,
                recoveryPolicy: recoveryPolicy,
                initialAttemptsUsed: openResult.recoveryAttempts,
                onRecoveryEvent: onRecoveryEvent
            )
        }
    }

    private static func openProgressiveWithHeaderRecovery(
        request: AudioStreamRequest,
        firstStream: HTTPResponseChunkStream,
        supportsByteRanges: Bool,
        transport: any HTTPTransport,
        outputRoute: String,
        startPositionSeconds: Double,
        recoveryPolicy: StreamRecoveryPolicy,
        initialAttemptsUsed: Int,
        onRecoveryEvent: (@Sendable (StreamRecoveryState) -> Void)?
    ) async throws -> ProgressiveStreamAudioDecoder {
        var currentStream = firstStream
        var attemptsUsed = max(0, initialAttemptsUsed)
        var didRecoverHeader = false

        while true {
            let contentLength = parseContentLength(from: currentStream.response)
            do {
                let decoder = try await openBlockingDecoder { [currentStream, attemptsUsed] cancellation in
                    try ProgressiveStreamAudioDecoder(
                        request: request,
                        initialStream: currentStream,
                        contentLength: contentLength,
                        supportsByteRanges: supportsByteRanges,
                        transport: transport,
                        outputRoute: outputRoute,
                        startPositionSeconds: startPositionSeconds,
                        recoveryPolicy: recoveryPolicy,
                        initialRecoveryAttempts: attemptsUsed,
                        onRecoveryEvent: onRecoveryEvent,
                        openCancellation: cancellation
                    )
                }
                if didRecoverHeader {
                    onRecoveryEvent?(.recovered(attempts: attemptsUsed))
                }
                return decoder
            } catch is CancellationError {
                throw AudioPlaybackError.cancelled
            } catch AudioPlaybackError.cancelled {
                throw AudioPlaybackError.cancelled
            } catch {
                let isPrematureHeaderDrop: Bool = {
                    if case let AudioPlaybackError.streamOpenFailed(_, ctx) = error {
                        return ctx.contains("Stream ended before audio headers") || ctx.contains("Timed out")
                    }
                    return StreamRecoveryPolicy.isRetryable(error: error)
                }()

                guard isPrematureHeaderDrop, attemptsUsed < recoveryPolicy.maxAttempts else {
                    if didRecoverHeader, isPrematureHeaderDrop {
                        throw StreamingPlaybackError.streamInterrupted(
                            attempts: attemptsUsed,
                            reason: PlaybackErrorMapper.sanitize(error.localizedDescription)
                        )
                    }
                    throw error
                }

                attemptsUsed += 1
                didRecoverHeader = true
                onRecoveryEvent?(
                    .recovering(
                        attempt: attemptsUsed,
                        maxAttempts: recoveryPolicy.maxAttempts,
                        resumePosition: startPositionSeconds
                    )
                )
                let delay = recoveryPolicy.delaySeconds(forAttempt: attemptsUsed)
                if delay > 0 {
                    try await Task.sleep(for: .nanoseconds(UInt64(delay * 1_000_000_000)))
                }
                let reopened = try await openInitialHTTPStream(
                    request: request,
                    transport: transport,
                    recoveryPolicy: recoveryPolicy,
                    startPositionSeconds: startPositionSeconds,
                    initialAttemptsUsed: attemptsUsed,
                    onRecoveryEvent: onRecoveryEvent
                )
                currentStream = reopened.stream
                attemptsUsed = reopened.recoveryAttempts
            }
        }
    }

    private static func openInitialHTTPStream(
        request: AudioStreamRequest,
        transport: any HTTPTransport,
        recoveryPolicy: StreamRecoveryPolicy,
        startPositionSeconds: Double,
        initialAttemptsUsed: Int = 0,
        onRecoveryEvent: (@Sendable (StreamRecoveryState) -> Void)?
    ) async throws -> (stream: HTTPResponseChunkStream, recoveryAttempts: Int) {
        var attemptsUsed = max(0, initialAttemptsUsed)
        var didRecover = false

        while true {
            try Task.checkCancellation()
            do {
                let chunkStream = try await transport.stream(for: request.makeURLRequest())
                let status = chunkStream.response.statusCode
                if (200...299).contains(status) {
                    if didRecover {
                        onRecoveryEvent?(.recovered(attempts: attemptsUsed))
                    }
                    return (chunkStream, attemptsUsed)
                }

                let statusError = httpStreamError(status: status, request: request)
                if StreamRecoveryPolicy.isRetryableHTTPStatus(status), attemptsUsed < recoveryPolicy.maxAttempts {
                    attemptsUsed += 1
                    didRecover = true
                    onRecoveryEvent?(.recovering(attempt: attemptsUsed, maxAttempts: recoveryPolicy.maxAttempts, resumePosition: startPositionSeconds))
                    let delay = recoveryPolicy.delaySeconds(forAttempt: attemptsUsed)
                    if delay > 0 {
                        try await Task.sleep(for: .nanoseconds(UInt64(delay * 1_000_000_000)))
                    }
                    continue
                }
                if didRecover, StreamRecoveryPolicy.isRetryableHTTPStatus(status) {
                    throw StreamingPlaybackError.streamInterrupted(
                        attempts: attemptsUsed,
                        reason: "HTTP \(status) while opening audio stream."
                    )
                }
                throw statusError
            } catch is CancellationError {
                throw AudioPlaybackError.cancelled
            } catch let error as AudioPlaybackError {
                throw error
            } catch let error as StreamingPlaybackError {
                throw error
            } catch {
                if StreamRecoveryPolicy.isRetryable(error: error), attemptsUsed < recoveryPolicy.maxAttempts {
                    attemptsUsed += 1
                    didRecover = true
                    onRecoveryEvent?(.recovering(attempt: attemptsUsed, maxAttempts: recoveryPolicy.maxAttempts, resumePosition: startPositionSeconds))
                    let delay = recoveryPolicy.delaySeconds(forAttempt: attemptsUsed)
                    if delay > 0 {
                        try await Task.sleep(for: .nanoseconds(UInt64(delay * 1_000_000_000)))
                    }
                    continue
                }
                if didRecover, StreamRecoveryPolicy.isRetryable(error: error) {
                    throw StreamingPlaybackError.streamInterrupted(
                        attempts: attemptsUsed,
                        reason: PlaybackErrorMapper.sanitize(error.localizedDescription)
                    )
                }
                throw error
            }
        }
    }

    fileprivate static func httpStreamError(status: Int, request: AudioStreamRequest) -> Error {
        if status == 403, request.negotiatedMethod == .transcoded, let quality = request.selectedQuality {
            return StreamingPlaybackError.transcodingDenied(
                reason: .accountPermissionDenied,
                sourceFormat: request.sourceCodec ?? request.sourceContainer,
                selectedQuality: quality,
                canDirectPlayAtMaximum: request.directPlayEligibleAtMaximum
            )
        }
        return AudioPlaybackError.httpStatus(status)
    }

    fileprivate static func parseContentLength(from response: HTTPURLResponse) -> Int64? {
        if let raw = response.value(forHTTPHeaderField: "Content-Length"),
           let value = Int64(raw.trimmingCharacters(in: .whitespaces)),
           value > 0 {
            return value
        }
        if response.expectedContentLength > 0 {
            return response.expectedContentLength
        }
        return nil
    }
}

// MARK: - Delivery Verification Helper

enum DeliveryVerifier {
    static func buildReport(
        request: AudioStreamRequest,
        httpStatusCode: Int,
        contentType: String?,
        contentLength: Int64?,
        supportsByteRanges: Bool,
        decodedFormat: AudioFormatSummary,
        bytesReceivedBeforeFirstRender: Int64,
        peakBufferedBytes: Int64,
        outputRoute: String,
        recoveryAttempts: Int = 0,
        recoveryNotes: [String] = []
    ) -> PlaybackDeliveryReport {
        let deliveredContainer = AudioFileTypeHints.containerName(forContentType: contentType)
            ?? containerName(forFormatID: decodedFormat.formatID)
        var notes: [String] = request.selectionNotes
        let actualMethod: DeliveryMethod
        let verified: Bool

        switch request.requestedMode {
        case .directStream:
            let sourceLower = request.sourceContainer?.lowercased()
            let deliveredLower = deliveredContainer?.lowercased()
            let unexpectedTranscode = (sourceLower != nil && deliveredLower != nil
                && sourceLower != deliveredLower
                && !compatibleContainers(sourceLower!, deliveredLower!))
            if request.negotiatedMethod == .directStream && !unexpectedTranscode {
                actualMethod = .directStream
                verified = true
                notes.append("Verified direct stream (HTTP \(httpStatusCode), \(decodedFormat.humanReadable)).")
                if supportsByteRanges {
                    notes.append("Server supports byte-range seeking.")
                }
            } else {
                actualMethod = unexpectedTranscode ? .transcoded : request.negotiatedMethod
                verified = false
                notes.append("Expected direct stream (\(sourceLower ?? "unknown")), observed \(deliveredLower ?? decodedFormat.formatID).")
            }

        case .transcoded:
            let expectedCodec = request.negotiatedTranscodeCodec?.lowercased()
                ?? request.negotiatedTranscodeContainer?.lowercased()
            let matchesExpected = matchesTranscodeFormat(expected: expectedCodec, deliveredContainer: deliveredContainer, formatID: decodedFormat.formatID)
            if request.negotiatedMethod == .transcoded && matchesExpected {
                actualMethod = .transcoded
                verified = true
                notes.append("Verified server transcode (HTTP \(httpStatusCode), \(decodedFormat.humanReadable)).")
                if contentLength == nil {
                    notes.append("Progressive chunked transfer (on-the-fly transcode).")
                }
            } else {
                actualMethod = request.negotiatedMethod
                verified = false
                notes.append("Expected transcoded \(expectedCodec ?? "stream"), observed \(deliveredContainer ?? decodedFormat.formatID).")
            }

        case .localFile, .unknown:
            actualMethod = request.negotiatedMethod
            verified = request.negotiatedMethod == request.requestedMode
        }

        if bytesReceivedBeforeFirstRender > 0 {
            notes.append("Playback started after \(bytesReceivedBeforeFirstRender) bytes received.")
        }
        if !recoveryNotes.isEmpty {
            notes.append(contentsOf: recoveryNotes)
        }

        return PlaybackDeliveryReport(
            requestedMode: request.requestedMode,
            negotiatedMethod: request.negotiatedMethod,
            actualMethod: actualMethod,
            verified: verified,
            sourceContainer: request.sourceContainer,
            sourceCodec: request.sourceCodec,
            sourceBitrate: request.sourceBitrate,
            deliveredContainer: deliveredContainer,
            deliveredContentType: contentType,
            httpStatusCode: httpStatusCode,
            supportsByteRanges: supportsByteRanges,
            contentLength: contentLength,
            decodedFormat: decodedFormat,
            bytesReceivedBeforeFirstRender: bytesReceivedBeforeFirstRender,
            peakBufferedBytes: peakBufferedBytes,
            outputRoute: outputRoute,
            selectedQuality: request.selectedQuality,
            sourceSampleRate: request.sourceSampleRate ?? Int(decodedFormat.sampleRate),
            sourceChannels: request.sourceChannels ?? decodedFormat.channelCount,
            outputChannels: request.targetOutputChannels ?? decodedFormat.channelCount,
            recoveryAttempts: recoveryAttempts,
            notes: notes
        )
    }

    private static func containerName(forFormatID formatID: String) -> String? {
        switch formatID.lowercased() {
        case "flac": return "flac"
        case ".mp3": return "mp3"
        case "aac", "aach", "aacp": return "aac"
        case "alac": return "m4a"
        case "lpcm": return "wav"
        default: return nil
        }
    }

    private static func compatibleContainers(_ a: String, _ b: String) -> Bool {
        let m4aGroup: Set<String> = ["m4a", "mp4", "alac", "aac", "m4b"]
        let wavGroup: Set<String> = ["wav", "wave", "lpcm", "pcm"]
        // Jellyfin can advertise every FFmpeg demuxer alias in one field.
        return a.split(separator: ",").contains { alias in
            let name = alias.trimmingCharacters(in: .whitespaces)
            return name == b || (m4aGroup.contains(name) && m4aGroup.contains(b))
                || (wavGroup.contains(name) && wavGroup.contains(b))
        }
    }

    private static func matchesTranscodeFormat(expected: String?, deliveredContainer: String?, formatID: String) -> Bool {
        guard let expected else { return true }
        let normalizedID = formatID.lowercased()
        let delivered = deliveredContainer?.lowercased()
        switch expected {
        case "mp3":
            return delivered == "mp3" || normalizedID == ".mp3"
        case "aac", "adts":
            return delivered == "aac" || delivered == "m4a" || normalizedID.hasPrefix("aac")
        case "flac":
            return delivered == "flac" || normalizedID == "flac"
        case "wav", "pcm":
            return delivered == "wav" || normalizedID == "lpcm"
        default:
            return delivered == expected || normalizedID == expected
        }
    }
}

// MARK: - Local File Decoder

public final class LocalFileAudioDecoder: AudioTrackDecoder, @unchecked Sendable {
    private let lock = NSLock()
    private let file: AVAudioFile
    private let adtsTiming: ADTSGaplessInfo?
    private var cancelled = false
    private let _sourceFormat: AVAudioFormat
    private let _sourceFormatSummary: AudioFormatSummary
    private let _duration: Double
    private let _totalFrames: AVAudioFramePosition
    private let _fileExtension: String
    private let _outputRoute: String
    private var _peakBufferedBytes: Int64 = 0

    public var sourceFormat: AVAudioFormat { _sourceFormat }
    public var sourceFormatSummary: AudioFormatSummary { _sourceFormatSummary }
    public var duration: Double { _duration }
    public var totalFrames: AVAudioFramePosition? { _totalFrames }
    public var canSeekNatively: Bool { true }

    public var currentFrame: AVAudioFramePosition {
        lock.lock()
        defer { lock.unlock() }
        return file.framePosition - (adtsTiming?.priming ?? 0)
    }

    public var deliveryReport: PlaybackDeliveryReport {
        lock.lock()
        let peak = _peakBufferedBytes
        lock.unlock()
        return PlaybackDeliveryReport(
            requestedMode: .localFile,
            negotiatedMethod: .localFile,
            actualMethod: .localFile,
            verified: true,
            sourceContainer: _fileExtension.isEmpty ? nil : _fileExtension,
            sourceCodec: _sourceFormatSummary.formatID,
            deliveredContainer: _fileExtension.isEmpty ? nil : _fileExtension,
            decodedFormat: _sourceFormatSummary,
            bytesReceivedBeforeFirstRender: 0,
            peakBufferedBytes: peak,
            outputRoute: _outputRoute,
            notes: ["Decoded locally via AVAudioFile (\(_sourceFormatSummary.humanReadable))."]
                + (adtsTiming.map { [$0.note] } ?? [])
        )
    }

    public init(url: URL, expectedDuration: Double? = nil, outputRoute: String = "Default") throws {
        guard url.isFileURL else {
            throw AudioPlaybackError.invalidFile("Not a local file URL.")
        }
        let opened: AVAudioFile
        do {
            opened = try AVAudioFile(forReading: url)
        } catch {
            throw AudioPlaybackError.invalidFile(error.localizedDescription)
        }
        self.file = opened
        self._sourceFormat = opened.processingFormat
        self._sourceFormatSummary = AudioFormatSummary(asbd: opened.fileFormat.streamDescription.pointee)
        self.adtsTiming = opened.fileFormat.streamDescription.pointee.mFormatID == kAudioFormatMPEG4AAC
            ? ADTSGaplessInfo.localFile(url, decodedFrames: opened.length) : nil
        if let adtsTiming { opened.framePosition = adtsTiming.priming }
        self._totalFrames = adtsTiming?.validFrames ?? opened.length
        let computedDuration = opened.fileFormat.sampleRate > 0
            ? Double(_totalFrames) / opened.fileFormat.sampleRate
            : 0
        self._duration = computedDuration > 0 ? computedDuration : (expectedDuration ?? 0)
        self._fileExtension = url.pathExtension.lowercased()
        self._outputRoute = outputRoute
    }

    public func readNextBuffer(frameCapacity: AVAudioFrameCount) throws -> AVAudioPCMBuffer? {
        lock.lock()
        defer { lock.unlock() }
        guard !cancelled else { return nil }
        let end = adtsTiming.map { $0.priming + $0.validFrames } ?? file.length
        let remaining = end - file.framePosition
        guard remaining > 0 else { return nil }
        let framesToRead = AVAudioFrameCount(min(Int64(frameCapacity), remaining))
        guard let buffer = AVAudioPCMBuffer(pcmFormat: _sourceFormat, frameCapacity: framesToRead) else {
            throw AudioPlaybackError.decodeFailed(-1, "Unable to allocate PCM buffer")
        }
        do {
            try file.read(into: buffer, frameCount: framesToRead)
        } catch {
            throw AudioPlaybackError.decodeFailed(-1, error.localizedDescription)
        }
        guard buffer.frameLength > 0 else { return nil }
        let bytes = Int64(buffer.frameLength) * Int64(_sourceFormat.channelCount) * Int64(MemoryLayout<Float>.size)
        if bytes > _peakBufferedBytes {
            _peakBufferedBytes = bytes
        }
        return buffer
    }

    public func seek(toFrame frame: AVAudioFramePosition) throws {
        lock.lock()
        defer { lock.unlock() }
        let clamped = min(max(frame, 0), adtsTiming?.validFrames ?? file.length)
        file.framePosition = clamped + (adtsTiming?.priming ?? 0)
    }

    public func cancel() {
        lock.lock()
        cancelled = true
        lock.unlock()
    }
}

/// Access under the owning decoder's condition lock. Keep lifetime diagnostics
/// separate from the retry limit and exponential backoff for the current outage.
private struct StreamRecoveryBudget {
    private(set) var attempts: Int
    private(set) var totalAttempts: Int
    private var bytesSinceAttempt = 0

    init(initialAttempts: Int) {
        attempts = max(0, initialAttempts)
        totalAttempts = attempts
    }

    mutating func consume(limit: Int) -> Int? {
        guard attempts < limit else { return nil }
        bytesSinceAttempt = 0
        attempts += 1
        totalAttempts += 1
        return attempts
    }

    mutating func recordProgress(bytes: Int) {
        guard attempts > 0 else { return }
        // Require 512 KiB after a single attempt. Short, repeated drops must
        // exhaust the budget even if each reconnect delivers some audio.
        bytesSinceAttempt += bytes
        if bytesSinceAttempt >= 512 * 1024 {
            attempts = 0
        }
    }
}

// MARK: - Bounded HTTP Range Reader & Decoder

final class BoundedHTTPRangeReader: @unchecked Sendable {
    let contentLength: Int64
    private let request: AudioStreamRequest
    private let transport: any HTTPTransport
    private let recoveryPolicy: StreamRecoveryPolicy
    private let onRecoveryEvent: (@Sendable (StreamRecoveryState) -> Void)?
    private let blockSize: Int
    private let maxCachedBlocks: Int
    private let prefetchAheadBytes: Int64

    private let condition = NSCondition()
    private var blocks: [Int: Data] = [:]
    private var accessOrder: [Int: UInt64] = [:]
    private var accessCounter: UInt64 = 0
    private var cachedBytes: Int64 = 0
    private var _peakBufferedBytes: Int64 = 0
    private var _totalBytesReceived: Int64 = 0

    private var streamCursor: Int64 = 0
    private var highestRequestedOffset: Int64 = 0
    private var streamEnded = false
    private var isRecoveringStream = false
    private var streamError: Error?
    private var _lastFatalError: Error?
    private var recoveryBudget: StreamRecoveryBudget
    private var _recoveryNotes: [String] = []
    private var cancelled = false
    private var seekEstimate: Int64?
    private var seekRangeEnd: Int64?
    private var openingContinuation: Int64?
    private var prefetchGeneration: UInt64 = 0
    private var ingestionGeneration: UInt64 = 0
    private var prefetchOpenTask: Task<Void, Never>?
    private var ingestionTask: Task<Void, Never>?
    private var capacitySignal: AsyncStream<Void>.Continuation?
    private var activeRangeFetchTask: Task<Void, Never>?
    private var completeFile: FileHandle?

    var totalBytesReceived: Int64 {
        condition.lock()
        defer { condition.unlock() }
        return _totalBytesReceived
    }

    var peakBufferedBytes: Int64 {
        condition.lock()
        defer { condition.unlock() }
        return _peakBufferedBytes
    }

    var fatalError: Error? {
        condition.lock()
        defer { condition.unlock() }
        return _lastFatalError
    }

    var recoveryAttempts: Int {
        condition.lock()
        defer { condition.unlock() }
        return recoveryBudget.totalAttempts
    }

    var recoveryNotes: [String] {
        condition.lock()
        defer { condition.unlock() }
        return _recoveryNotes
    }

    init(
        request: AudioStreamRequest,
        initialStream: HTTPResponseChunkStream,
        contentLength: Int64,
        transport: any HTTPTransport,
        recoveryPolicy: StreamRecoveryPolicy = .default,
        initialRecoveryAttempts: Int = 0,
        onRecoveryEvent: (@Sendable (StreamRecoveryState) -> Void)? = nil,
        blockSize: Int = 64 * 1024,
        maxCacheBytes: Int = 4 * 1024 * 1024,
        prefetchAheadBytes: Int64 = 512 * 1024
    ) {
        self.request = request
        self.contentLength = contentLength
        self.transport = transport
        self.recoveryPolicy = recoveryPolicy
        self.onRecoveryEvent = onRecoveryEvent
        self.recoveryBudget = StreamRecoveryBudget(initialAttempts: initialRecoveryAttempts)
        self.blockSize = blockSize
        self.maxCachedBlocks = max(8, maxCacheBytes / blockSize)
        self.prefetchAheadBytes = prefetchAheadBytes

        startIngestion(from: initialStream.chunks, startOffset: 0, expectedEndOffset: contentLength)
    }

    deinit {
        cancel()
    }

    func cancel() {
        condition.lock()
        cancelled = true
        let opening = prefetchOpenTask
        prefetchOpenTask = nil
        let task = ingestionTask
        ingestionTask = nil
        let rangeTask = activeRangeFetchTask
        activeRangeFetchTask = nil
        completeFile = nil
        condition.broadcast()
        condition.unlock()
        opening?.cancel()
        task?.cancel()
        rangeTask?.cancel()
    }

    private func estimatePosition(forByteOffset offset: Int64) -> Double {
        guard contentLength > 0, let expected = request.expectedDuration, expected > 0 else { return 0 }
        let ratio = min(1.0, max(0.0, Double(offset) / Double(contentLength)))
        return ratio * expected
    }

    private func consumeRecoveryAttemptLocked() -> Int? {
        guard !cancelled else { return nil }
        return recoveryBudget.consume(limit: recoveryPolicy.maxAttempts)
    }

    private func startIngestion(
        from chunks: AsyncThrowingStream<Data, Error>,
        startOffset: Int64,
        expectedEndOffset: Int64,
        generation: UInt64 = 0
    ) {
        condition.lock()
        guard !cancelled, generation == prefetchGeneration else {
            condition.unlock()
            return
        }
        let oldTask = ingestionTask
        ingestionGeneration = generation
        highestRequestedOffset = startOffset
        streamCursor = startOffset
        streamEnded = false
        isRecoveringStream = false
        streamError = nil
        // Buffer a single wakeup so a read between checking capacity and awaiting
        // the signal cannot be lost. Each generation owns its own cancellable stream.
        let (capacity, signal) = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingNewest(1))
        capacitySignal = signal
        ingestionTask = Task.detached(priority: .userInitiated) { [weak self, contentLength] in
            var wakeups = capacity.makeAsyncIterator()
            var activeChunks = chunks
            var cursor = startOffset
            var expectedEnd = min(contentLength, expectedEndOffset)
            var awaitingRecoveryProgress = false
            var latestRecoveryAttempt = 0

            while !Task.isCancelled && self?.isCancelled == false {
                var caughtError: Error?
                do {
                    for try await chunk in activeChunks {
                        guard !Task.isCancelled, self?.isCancelled == false else { return }
                        guard !chunk.isEmpty else { continue }

                        guard cursor < contentLength else { break }
                        // URLSession can coalesce several MiB into one callback after a
                        // suspension. Recheck the read-ahead limit within that callback
                        // so a single burst cannot evict audio the decoder still needs.
                        var pending = chunk
                        while !pending.isEmpty && cursor < contentLength {
                            while self?.shouldThrottleIngestion(cursor: cursor) == true {
                                guard await wakeups.next() != nil else { return }
                            }
                            guard let self, !Task.isCancelled, !self.isCancelled else { return }

                            let count = min(self.blockSize, pending.count, Int(self.contentLength - cursor))
                            self.storeSequentialBytes(pending.prefix(count), at: cursor, generation: generation)
                            pending = pending.dropFirst(count)
                            cursor += Int64(count)
                            if awaitingRecoveryProgress {
                                awaitingRecoveryProgress = false
                                self.onRecoveryEvent?(.recovered(attempts: latestRecoveryAttempt))
                            }
                        }
                    }
                } catch {
                    caughtError = error
                }

                guard let self, !Task.isCancelled, !self.isCancelled else { return }

                // A transport can fail after delivering the last byte. The complete file needs no resume.
                if cursor >= self.contentLength || (caughtError == nil && cursor >= expectedEnd) {
                    self.markStreamEnded(generation: generation, error: nil)
                    return
                }

                // Non-retryable error (e.g. auth/TLS/cancellation): fail immediately with 0 retries.
                if let caughtError, !StreamRecoveryPolicy.isRetryable(error: caughtError) {
                    self.markStreamEnded(generation: generation, error: caughtError, fatal: true)
                    return
                }

                let interruptionReason: String
                if let caughtError {
                    interruptionReason = PlaybackErrorMapper.sanitize(caughtError.localizedDescription)
                } else {
                    interruptionReason = "HTTP range stream ended prematurely at byte \(cursor) of \(expectedEnd)."
                }

                // Bounded recovery loop: resume from exact missing byte offset `cursor`.
                var resumed = false
                while !Task.isCancelled && !self.isCancelled {
                    let nextAttempt = self.condition.withLock { () -> Int? in
                        guard !self.cancelled, generation == self.ingestionGeneration else { return nil }
                        let nextAttempt = self.consumeRecoveryAttemptLocked()
                        let exhaustedCount = self.recoveryBudget.attempts
                        if nextAttempt != nil {
                            self.isRecoveringStream = true
                        } else {
                            self.isRecoveringStream = false
                            self.streamEnded = true
                            let finalErr = StreamingPlaybackError.streamInterrupted(
                                attempts: exhaustedCount,
                                reason: interruptionReason
                            )
                            self.streamError = finalErr
                            if self._lastFatalError == nil {
                                self._lastFatalError = finalErr
                            }
                        }
                        self.condition.broadcast()
                        return nextAttempt
                    }

                    guard let attempt = nextAttempt else {
                        return
                    }

                    let resumePos = self.estimatePosition(forByteOffset: cursor)
                    self.onRecoveryEvent?(
                        .recovering(
                            attempt: attempt,
                            maxAttempts: self.recoveryPolicy.maxAttempts,
                            resumePosition: resumePos
                        )
                    )

                    let delay = self.recoveryPolicy.delaySeconds(forAttempt: attempt)
                    if delay > 0 {
                        do {
                            try await Task.sleep(for: .nanoseconds(UInt64(delay * 1_000_000_000)))
                        } catch {
                            return
                        }
                    }
                    if Task.isCancelled || self.isCancelled { return }

                    let resumeRequest: URLRequest = cursor > 0
                        ? self.request.makeURLRequest(byteRange: cursor...(self.contentLength - 1))
                        : self.request.makeURLRequest()

                    do {
                        let nextStream = try await self.transport.stream(for: resumeRequest)
                        if cursor > 0 {
                            let parsed = try HTTPRangeResponseValidator.validateStreamResumeResponse(
                                response: nextStream.response,
                                expectedStartOffset: cursor,
                                expectedTotalLength: self.contentLength
                            )
                            expectedEnd = min(self.contentLength, parsed.end + 1)
                        } else {
                            let status = nextStream.response.statusCode
                            if status == 206 {
                                let parsed = try HTTPRangeResponseValidator.validateStreamResumeResponse(
                                    response: nextStream.response,
                                    expectedStartOffset: 0,
                                    expectedTotalLength: self.contentLength
                                )
                                expectedEnd = min(self.contentLength, parsed.end + 1)
                            } else if status == 200 {
                                expectedEnd = self.contentLength
                            } else {
                                throw AudioPlaybackError.httpStatus(status)
                            }
                        }

                        self.condition.withLock {
                            guard generation == self.ingestionGeneration else { return }
                            self.isRecoveringStream = false
                            self.streamEnded = false
                            self.streamError = nil
                            self._recoveryNotes.append("Resumed HTTP range stream at byte \(cursor) (attempt \(attempt)).")
                            self.condition.broadcast()
                        }

                        activeChunks = nextStream.chunks
                        awaitingRecoveryProgress = true
                        latestRecoveryAttempt = attempt
                        resumed = true
                        break
                    } catch is CancellationError {
                        return
                    } catch {
                        if Task.isCancelled || self.isCancelled { return }
                        if !StreamRecoveryPolicy.isRetryable(error: error) {
                            self.markStreamEnded(generation: generation, error: error, fatal: true)
                            return
                        }
                        // Retryable error while reopening: loop to next bounded attempt.
                    }
                }

                if !resumed {
                    return
                }
            }
        }

        condition.unlock()
        oldTask?.cancel()
    }

    fileprivate var isCancelled: Bool {
        condition.lock()
        defer { condition.unlock() }
        return cancelled
    }

    private func shouldThrottleIngestion(cursor: Int64) -> Bool {
        condition.lock()
        defer { condition.unlock() }
        return (cursor - highestRequestedOffset) > prefetchAheadBytes
    }

    private func storeSequentialBytes(_ data: Data, at offset: Int64, generation: UInt64) {
        condition.lock()
        defer {
            condition.broadcast()
            condition.unlock()
        }
        guard !cancelled, generation == ingestionGeneration else { return }
        recoveryBudget.recordProgress(bytes: data.count)
        _totalBytesReceived += Int64(data.count)
        writeIntoBlocksLocked(data, at: offset)
        streamCursor = max(streamCursor, offset + Int64(data.count))
    }

    private func markStreamEnded(generation: UInt64, error: Error?, fatal: Bool = false) {
        condition.lock()
        defer { condition.unlock() }
        guard !cancelled, generation == ingestionGeneration else { return }
        streamEnded = true
        isRecoveringStream = false
        if let error, !cancelled {
            streamError = error
            if fatal || _lastFatalError == nil {
                _lastFatalError = error
            }
        }
        condition.broadcast()
    }

    private func writeIntoBlocksLocked(_ data: Data, at offset: Int64) {
        var remaining = data.count
        var srcOffset = 0
        var fileOffset = offset

        while remaining > 0 {
            let blockIndex = Int(fileOffset / Int64(blockSize))
            let offsetInBlock = Int(fileOffset % Int64(blockSize))
            let spaceInBlock = blockSize - offsetInBlock
            let toCopy = min(remaining, spaceInBlock)

            // A cached block represents a contiguous prefix. If a separate range
            // read evicted that prefix, leave a miss for a validated range fetch.
            // Padding the missing bytes with zeros can make Core Audio signal EOF.
            defer {
                srcOffset += toCopy
                fileOffset += Int64(toCopy)
                remaining -= toCopy
            }
            var block = blocks[blockIndex] ?? Data()
            guard offsetInBlock <= block.count else { continue }
            let start = data.startIndex + srcOffset
            let previousCount = block.count
            block.replaceSubrange(offsetInBlock..<min(offsetInBlock + toCopy, previousCount),
                                  with: data[start..<(start + toCopy)])
            cachedBytes += Int64(block.count - previousCount)
            blocks[blockIndex] = block
            accessCounter += 1
            accessOrder[blockIndex] = accessCounter
            if cachedBytes > _peakBufferedBytes {
                _peakBufferedBytes = cachedBytes
            }

            evictIfNeededLocked(protecting: blockIndex)
        }
    }

    private func evictIfNeededLocked(protecting protectedBlock: Int) {
        while blocks.count > maxCachedBlocks {
            guard let victim = accessOrder
                .filter({ $0.key != protectedBlock })
                .min(by: { $0.value < $1.value })?.key else {
                break
            }
            if let removed = blocks.removeValue(forKey: victim) {
                cachedBytes -= Int64(removed.count)
            }
            accessOrder.removeValue(forKey: victim)
        }
    }

    /// Synchronous CoreAudio callback read path. Never called on the main thread.
    /// Never returns partial bytes with `noErr` on error, so CoreAudio never mistakes
    /// a mid-stream failure for clean track EOF.
    func read(at position: Int64, length: Int, into buffer: UnsafeMutableRawPointer) -> (bytesRead: Int, status: OSStatus) {
        guard position >= 0 else { return (0, kAudioFileInvalidFileError) }
        guard position < contentLength else { return (0, noErr) }
        let clampedLength = Int(min(Int64(length), contentLength - position))
        guard clampedLength > 0 else { return (0, noErr) }

        var totalCopied = 0
        var currentPos = position

        while totalCopied < clampedLength {
            let blockIndex = Int(currentPos / Int64(blockSize))
            let offsetInBlock = Int(currentPos % Int64(blockSize))
            let maxInBlock = min(blockSize - offsetInBlock, clampedLength - totalCopied)
            let expectedBlockEnd = min(Int64(blockIndex + 1) * Int64(blockSize), contentLength)
            let expectedBlockSize = Int(expectedBlockEnd - Int64(blockIndex) * Int64(blockSize))

            condition.lock()
            if cancelled {
                condition.unlock()
                return (0, kAudioFileOperationNotSupportedError)
            }
            if let file = completeFile {
                condition.unlock()
                let count = clampedLength - totalCopied
                let read = withExtendedLifetime(file) {
                    pread(file.fileDescriptor, buffer.advanced(by: totalCopied), count, currentPos)
                }
                return read == count ? (clampedLength, noErr) : (0, kAudioFileUnspecifiedError)
            }
            // The very next callback may arrive before the corrected stream opens.
            // Give it the same bounded wait as an active sequential read.
            if currentPos == openingContinuation {
                let deadline = Date().addingTimeInterval(min(2.0, recoveryPolicy.rangeRequestTimeoutSeconds))
                while !cancelled && currentPos == openingContinuation && condition.wait(until: deadline) {}
                if cancelled {
                    condition.unlock()
                    return (0, kAudioFileOperationNotSupportedError)
                }
            }
            // A metadata read near EOF must not advance the playback cursor and
            // let sequential prefetch drain the entire track behind our backs.
            if currentPos <= streamCursor + Int64(blockSize) {
                let wasThrottled = streamCursor - highestRequestedOffset > prefetchAheadBytes
                highestRequestedOffset = max(highestRequestedOffset, currentPos + Int64(maxInBlock))
                if wasThrottled && streamCursor - highestRequestedOffset <= prefetchAheadBytes {
                    capacitySignal?.yield()
                }
            }

            if let block = blocks[blockIndex], block.count >= offsetInBlock + maxInBlock {
                accessCounter += 1
                accessOrder[blockIndex] = accessCounter
                block.withUnsafeBytes { raw in
                    if let base = raw.baseAddress {
                        memcpy(buffer.advanced(by: totalCopied), base.advanced(by: offsetInBlock), maxInBlock)
                    }
                }
                // Only follow the decoder after it consumes the range. A short metadata
                // probe should not redirect read-ahead away from the audio.
                var superseded: Task<Void, Never>?
                if let end = seekRangeEnd, currentPos + Int64(maxInBlock) == end {
                    seekEstimate = nil
                    seekRangeEnd = nil
                    superseded = openPrefetchLocked(at: end)
                    openingContinuation = end
                }
                condition.unlock()
                superseded?.cancel()
                totalCopied += maxInBlock
                currentPos += Int64(maxInBlock)
                continue
            }

            // If sequential ingestion already failed fatally and cannot supply this block, abort read
            // immediately without issuing extra range requests or silently returning short data.
            if _lastFatalError != nil && streamEnded {
                condition.unlock()
                return (0, kAudioFileUnspecifiedError)
            }

            // If this offset is immediately ahead of the active sequential stream (including while it is
            // recovering with backoff), wait for incremental bytes instead of issuing duplicate requests.
            let nearActiveStream = !streamEnded
                && (currentPos >= streamCursor || (blocks[blockIndex]?.count ?? 0) > offsetInBlock)
                && currentPos <= streamCursor + Int64(blockSize)

            if nearActiveStream {
                let cursorBeforeWait = streamCursor
                let recoveryDeadline = Date().addingTimeInterval(
                    recoveryPolicy.rangeRequestTimeoutSeconds + recoveryPolicy.maxDelaySeconds * Double(max(1, recoveryPolicy.maxAttempts))
                )
                let normalWaitDeadline = Date().addingTimeInterval(min(2.0, recoveryPolicy.rangeRequestTimeoutSeconds))

                while !cancelled && !streamEnded {
                    if let block = blocks[blockIndex], block.count > offsetInBlock {
                        break
                    }
                    if streamCursor > cursorBeforeWait {
                        break
                    }
                    let sliceEnd = Date().addingTimeInterval(0.2)
                    let deadline = isRecoveringStream ? min(sliceEnd, recoveryDeadline) : min(sliceEnd, normalWaitDeadline)
                    if Date() >= deadline {
                        break
                    }
                    condition.wait(until: deadline)
                }

                let wasCancelled = cancelled
                let fatal = _lastFatalError
                let ended = streamEnded
                let progressed = streamCursor > cursorBeforeWait
                let stillRecovering = isRecoveringStream
                let partialBlock = blocks[blockIndex]
                condition.unlock()

                if wasCancelled {
                    return (0, kAudioFileOperationNotSupportedError)
                }
                if let partialBlock, partialBlock.count > offsetInBlock {
                    let avail = min(maxInBlock, partialBlock.count - offsetInBlock)
                    partialBlock.withUnsafeBytes { raw in
                        if let base = raw.baseAddress {
                            memcpy(buffer.advanced(by: totalCopied), base.advanced(by: offsetInBlock), avail)
                        }
                    }
                    totalCopied += avail
                    currentPos += Int64(avail)
                    continue
                }
                if fatal != nil && ended {
                    return (0, kAudioFileUnspecifiedError)
                }
                if (progressed || stillRecovering) && !ended {
                    continue
                }
                // Stream did not advance within wait window: fall through to explicit HTTP Range fetch.
            } else {
                condition.unlock()
            }

            // Non-sequential access (trailing moov atom, seek, or evicted block): fetch a validated byte range.
            let rangeStart = Int64(blockIndex) * Int64(blockSize)
            let fetchSpan = Int64(max(expectedBlockSize, 4 * blockSize))
            let rangeEnd = min(rangeStart + fetchSpan - 1, contentLength - 1)
            switch fetchRangeSynchronously(rangeStart...rangeEnd) {
            case let .success(.complete(file)):
                // A server ignoring Range supplied the entire file. Retire both
                // network producers and serve this and subsequent reads locally.
                condition.lock()
                guard !cancelled else {
                    condition.unlock()
                    return (0, kAudioFileOperationNotSupportedError)
                }
                completeFile = file
                _totalBytesReceived += contentLength
                prefetchGeneration &+= 1
                ingestionGeneration = prefetchGeneration
                let opening = prefetchOpenTask
                let ingesting = ingestionTask
                openingContinuation = nil
                condition.broadcast()
                condition.unlock()
                opening?.cancel()
                ingesting?.cancel()
            case let .success(.partial(fetched)):
                guard !fetched.isEmpty else {
                    condition.lock()
                    if _lastFatalError == nil && !cancelled {
                        _lastFatalError = StreamingPlaybackError.streamInterrupted(
                            attempts: recoveryBudget.attempts,
                            reason: "Empty HTTP range response at byte \(rangeStart)."
                        )
                    }
                    condition.unlock()
                    return (0, kAudioFileUnspecifiedError)
                }
                condition.lock()
                if !cancelled {
                    _totalBytesReceived += Int64(fetched.count)
                    writeIntoBlocksLocked(fetched, at: rangeStart)
                    // The frame-to-byte estimate can miss by an entire embedded cover.
                    // Continue after the validated bytes instead of streaming across the gap.
                    let nextOffset = rangeStart + Int64(fetched.count)
                    if let estimate = seekEstimate, nextOffset < contentLength,
                       abs(currentPos - estimate) > prefetchAheadBytes,
                       currentPos > streamCursor + Int64(blockSize) || currentPos < streamCursor - prefetchAheadBytes {
                        seekRangeEnd = nextOffset
                    }
                }
                condition.unlock()
            case let .failure(error):
                condition.lock()
                if !cancelled && _lastFatalError == nil {
                    _lastFatalError = error
                }
                condition.unlock()
                return (0, cancelled ? kAudioFileOperationNotSupportedError : kAudioFileUnspecifiedError)
            }
        }

        return (totalCopied, noErr)
    }

    /// Restarts sequential prefetch from a new byte offset after a user seek.
    func restartPrefetchIfNeeded(nearByteOffset byteOffset: Int64) {
        let clamped = min(max(byteOffset, 0), contentLength)
        guard clamped < contentLength else { return }

        condition.lock()
        let delta = abs(clamped - streamCursor)
        let shouldRestart = !cancelled && completeFile == nil && _lastFatalError == nil
            && (clamped >= streamCursor || delta > Int64(2 * blockSize) || streamEnded)
        seekEstimate = clamped
        seekRangeEnd = nil
        let superseded = shouldRestart ? openPrefetchLocked(at: clamped) : nil
        condition.unlock()
        superseded?.cancel()
    }

    // Keep the current ingestion active until the replacement response is validated.
    private func openPrefetchLocked(at offset: Int64) -> Task<Void, Never>? {
        let superseded = prefetchOpenTask
        openingContinuation = nil
        prefetchGeneration &+= 1
        let generation = prefetchGeneration
        let alignedStart = (offset / Int64(blockSize)) * Int64(blockSize)
        let rangeRequest: URLRequest = alignedStart > 0
            ? request.makeURLRequest(byteRange: alignedStart...(contentLength - 1))
            : request.makeURLRequest()
        prefetchOpenTask = Task.detached(priority: .userInitiated) { [weak self] in
            guard let self else { return }
            defer {
                self.condition.withLock {
                    if generation == self.prefetchGeneration {
                        self.openingContinuation = nil
                        self.condition.broadcast()
                    }
                }
            }
            do {
                let nextStream = try await self.transport.stream(for: rangeRequest)
                if alignedStart > 0 {
                    let parsed = try HTTPRangeResponseValidator.validateStreamResumeResponse(
                        response: nextStream.response,
                        expectedStartOffset: alignedStart,
                        expectedTotalLength: self.contentLength
                    )
                    self.startIngestion(
                        from: nextStream.chunks,
                        startOffset: alignedStart,
                        expectedEndOffset: min(self.contentLength, parsed.end + 1),
                        generation: generation
                    )
                } else {
                    let status = nextStream.response.statusCode
                    guard status == 200 || status == 206 else { return }
                    let endOffset: Int64
                    if status == 206 {
                        let parsed = try HTTPRangeResponseValidator.validateStreamResumeResponse(
                            response: nextStream.response,
                            expectedStartOffset: 0,
                            expectedTotalLength: self.contentLength
                        )
                        endOffset = min(self.contentLength, parsed.end + 1)
                    } else {
                        endOffset = self.contentLength
                    }
                    self.startIngestion(from: nextStream.chunks, startOffset: 0, expectedEndOffset: endOffset, generation: generation)
                }
            } catch {
                // Non-fatal for prefetch: individual validated range reads still satisfy CoreAudio callbacks.
            }
        }
        return superseded
    }

    private enum RangeBody {
        case partial(Data)
        case complete(FileHandle)
    }

    private static func readRangeBody(
        _ stream: HTTPResponseChunkStream, range: ClosedRange<Int64>, totalLength: Int64
    ) async throws -> RangeBody {
        let response = stream.response
        let invalid = StreamingPlaybackError.invalidRangeResponse(
            expectedOffset: range.lowerBound, statusCode: response.statusCode
        )
        if response.statusCode == 200 {
            if let raw = response.value(forHTTPHeaderField: "Content-Length"),
               Int64(raw.trimmingCharacters(in: .whitespaces)) != totalLength {
                throw invalid
            }
            // tmpfile unlinks the temporary file. The duplicate descriptor owns
            // the audio only until the reader is cancelled or released.
            guard let temporary = tmpfile() else { throw CocoaError(.fileWriteUnknown) }
            let descriptor = dup(fileno(temporary))
            fclose(temporary)
            guard descriptor >= 0 else { throw CocoaError(.fileWriteUnknown) }
            let file = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
            var remaining = totalLength
            for try await chunk in stream.chunks {
                try Task.checkCancellation()
                guard chunk.count <= remaining else { throw invalid }
                try file.write(contentsOf: chunk)
                remaining -= Int64(chunk.count)
            }
            guard remaining == 0 else { throw invalid }
            return .complete(file)
        }

        let parsed = try HTTPRangeResponseValidator.validateStreamResumeResponse(
            response: response, expectedStartOffset: range.lowerBound, expectedTotalLength: totalLength
        )
        guard parsed.end <= range.upperBound else { throw invalid }
        var body = Data()
        for try await chunk in stream.chunks {
            try Task.checkCancellation()
            guard chunk.count <= parsed.length - Int64(body.count) else { throw invalid }
            body.append(chunk)
        }
        let validated = try HTTPRangeResponseValidator.validateDataResponse(
            response: response, data: body, requestedRange: range, expectedTotalLength: totalLength
        )
        return .partial(validated)
    }

    private func fetchRangeSynchronously(_ range: ClosedRange<Int64>) -> Result<RangeBody, Error> {
        var didRetry = false
        var lastAttemptNumber = 0

        while true {
            if isCancelled {
                return .failure(AudioPlaybackError.cancelled)
            }

            let attemptResult = performSingleRangeFetch(range)
            switch attemptResult {
            case let .success(data):
                if didRetry {
                    condition.lock()
                    _recoveryNotes.append("Recovered HTTP byte-range fetch at byte \(range.lowerBound) (attempt \(lastAttemptNumber)).")
                    condition.unlock()
                    onRecoveryEvent?(.recovered(attempts: lastAttemptNumber))
                }
                return .success(data)

            case let .failure(error):
                if isCancelled || error is CancellationError {
                    return .failure(AudioPlaybackError.cancelled)
                }
                if !StreamRecoveryPolicy.isRetryable(error: error) {
                    return .failure(error)
                }

                let nextAttempt: Int?
                let exhaustedCount: Int
                condition.lock()
                nextAttempt = consumeRecoveryAttemptLocked()
                exhaustedCount = recoveryBudget.attempts
                condition.unlock()

                guard let attempt = nextAttempt else {
                    return .failure(
                        StreamingPlaybackError.streamInterrupted(
                            attempts: exhaustedCount,
                            reason: PlaybackErrorMapper.sanitize(error.localizedDescription)
                        )
                    )
                }

                didRetry = true
                lastAttemptNumber = attempt
                let resumePos = estimatePosition(forByteOffset: range.lowerBound)
                onRecoveryEvent?(
                    .recovering(
                        attempt: attempt,
                        maxAttempts: recoveryPolicy.maxAttempts,
                        resumePosition: resumePos
                    )
                )

                let delay = recoveryPolicy.delaySeconds(forAttempt: attempt)
                if delay > 0 {
                    let deadline = Date().addingTimeInterval(delay)
                    condition.lock()
                    while !cancelled && Date() < deadline {
                        condition.wait(until: deadline)
                    }
                    let wasCancelled = cancelled
                    condition.unlock()
                    if wasCancelled {
                        return .failure(AudioPlaybackError.cancelled)
                    }
                }
            }
        }
    }

    private func performSingleRangeFetch(_ range: ClosedRange<Int64>) -> Result<RangeBody, Error> {
        final class Box: @unchecked Sendable {
            var result: Result<RangeBody, Error>?
        }
        let box = Box()
        let urlRequest = request.makeURLRequest(byteRange: range)
        let transport = self.transport
        let totalLength = self.contentLength

        let task = Task.detached(priority: .userInitiated) { [weak self] in
            let outcome: Result<RangeBody, Error>
            do {
                let stream = try await transport.stream(for: urlRequest)
                outcome = .success(try await Self.readRangeBody(stream, range: range, totalLength: totalLength))
            } catch {
                outcome = .failure(error)
            }
            guard let self else { return }
            self.condition.withLock {
                box.result = outcome
                self.activeRangeFetchTask = nil
                self.condition.broadcast()
            }
        }

        condition.lock()
        activeRangeFetchTask = task
        let deadline = Date().addingTimeInterval(recoveryPolicy.rangeRequestTimeoutSeconds)
        while !cancelled && box.result == nil {
            if !condition.wait(until: deadline) {
                break
            }
        }
        let wasCancelled = cancelled
        let outcome = box.result
        if outcome == nil {
            activeRangeFetchTask = nil
        }
        condition.unlock()

        if wasCancelled {
            task.cancel()
            return .failure(AudioPlaybackError.cancelled)
        }
        if let outcome {
            return outcome
        }
        task.cancel()
        return .failure(URLError(.timedOut))
    }
}

public final class HTTPRangeAudioDecoder: AudioTrackDecoder, @unchecked Sendable {
    private let lock = NSLock()
    private let reader: BoundedHTTPRangeReader
    private let adtsTiming: ADTSGaplessInfo?
    private var audioFileID: AudioFileID?
    private var extAudioFile: ExtAudioFileRef?
    private let request: AudioStreamRequest
    private let httpStatusCode: Int
    private let deliveredContentType: String?
    private let supportsByteRanges: Bool
    private let outputRoute: String

    private let _sourceFormat: AVAudioFormat
    private let _sourceFormatSummary: AudioFormatSummary
    private let _totalFrames: AVAudioFramePosition
    private let _duration: Double
    private var _currentFrame: AVAudioFramePosition = 0
    private var _bytesReceivedBeforeFirstRender: Int64 = 0
    // A read holds the decoder lock while it waits on the reader. Cancellation
    // must wake that reader without waiting for the same lock.
    private var cancelled: Bool { reader.isCancelled }

    public var sourceFormat: AVAudioFormat { _sourceFormat }
    public var sourceFormatSummary: AudioFormatSummary { _sourceFormatSummary }
    public var duration: Double { _duration }
    public var totalFrames: AVAudioFramePosition? { _totalFrames > 0 ? _totalFrames : nil }
    public var canSeekNatively: Bool { true }

    public var currentFrame: AVAudioFramePosition {
        lock.lock()
        defer { lock.unlock() }
        return _currentFrame
    }

    public var deliveryReport: PlaybackDeliveryReport {
        lock.lock()
        let firstBytes = _bytesReceivedBeforeFirstRender
        lock.unlock()
        return DeliveryVerifier.buildReport(
            request: request,
            httpStatusCode: httpStatusCode,
            contentType: deliveredContentType,
            contentLength: reader.contentLength,
            supportsByteRanges: supportsByteRanges,
            decodedFormat: _sourceFormatSummary,
            bytesReceivedBeforeFirstRender: firstBytes,
            peakBufferedBytes: reader.peakBufferedBytes,
            outputRoute: outputRoute,
            recoveryAttempts: reader.recoveryAttempts,
            recoveryNotes: reader.recoveryNotes + (adtsTiming.map { [$0.note] } ?? [])
        )
    }

    init(
        request: AudioStreamRequest,
        initialStream: HTTPResponseChunkStream,
        contentLength: Int64,
        supportsByteRanges: Bool,
        transport: any HTTPTransport,
        outputRoute: String,
        recoveryPolicy: StreamRecoveryPolicy = .default,
        initialRecoveryAttempts: Int = 0,
        onRecoveryEvent: (@Sendable (StreamRecoveryState) -> Void)? = nil,
        openCancellation: StreamOpenCancellation? = nil
    ) throws {
        self.request = request
        self.httpStatusCode = initialStream.response.statusCode
        self.deliveredContentType = initialStream.response.value(forHTTPHeaderField: "Content-Type")
        self.supportsByteRanges = supportsByteRanges
        self.outputRoute = outputRoute
        let hint = request.fileTypeHint
            ?? AudioFileTypeHints.fileTypeHint(container: request.sourceContainer, contentType: self.deliveredContentType)
            ?? 0
        // A 64 KiB lookahead can cover an entire short M4A. Keep the moov
        // lookup independent of the sequential stream even on short tracks.
        let isMP4 = hint == kAudioFileM4AType || hint == kAudioFileMPEG4Type
        self.reader = BoundedHTTPRangeReader(
            request: request,
            initialStream: initialStream,
            contentLength: contentLength,
            transport: transport,
            recoveryPolicy: recoveryPolicy,
            initialRecoveryAttempts: initialRecoveryAttempts,
            onRecoveryEvent: onRecoveryEvent,
            blockSize: isMP4 && contentLength <= 512 * 1024 ? 8 * 1024 : 64 * 1024
        )

        openCancellation?.register { [reader] in reader.cancel() }
        let clientData = Unmanaged.passUnretained(reader).toOpaque()
        var openedAudioFile: AudioFileID?
        let openStatus = AudioFileOpenWithCallbacks(
            clientData,
            { clientData, inPosition, requestCount, buffer, actualCount in
                let reader = Unmanaged<BoundedHTTPRangeReader>.fromOpaque(clientData).takeUnretainedValue()
                let result = reader.read(at: inPosition, length: Int(requestCount), into: buffer)
                actualCount.pointee = UInt32(result.bytesRead)
                return result.status
            },
            nil,
            { clientData in
                let reader = Unmanaged<BoundedHTTPRangeReader>.fromOpaque(clientData).takeUnretainedValue()
                return reader.contentLength
            },
            nil,
            hint,
            &openedAudioFile
        )
        guard openStatus == noErr, let openedAudioFile else {
            let readerError = reader.fatalError
            reader.cancel()
            if let readerError {
                throw readerError
            }
            throw AudioPlaybackError.streamOpenFailed(openStatus, "AudioFileOpenWithCallbacks")
        }

        var wrappedExt: ExtAudioFileRef?
        let wrapStatus = ExtAudioFileWrapAudioFileID(openedAudioFile, false, &wrappedExt)
        guard wrapStatus == noErr, let wrappedExt else {
            let readerError = reader.fatalError
            AudioFileClose(openedAudioFile)
            reader.cancel()
            if let readerError {
                throw readerError
            }
            throw AudioPlaybackError.streamOpenFailed(wrapStatus, "ExtAudioFileWrapAudioFileID")
        }

        var fileASBD = AudioStreamBasicDescription()
        var asbdSize = UInt32(MemoryLayout<AudioStreamBasicDescription>.size)
        let formatStatus = ExtAudioFileGetProperty(
            wrappedExt,
            kExtAudioFileProperty_FileDataFormat,
            &asbdSize,
            &fileASBD
        )
        guard formatStatus == noErr, fileASBD.mSampleRate > 0, fileASBD.mChannelsPerFrame > 0 else {
            let readerError = reader.fatalError
            ExtAudioFileDispose(wrappedExt)
            AudioFileClose(openedAudioFile)
            reader.cancel()
            if let readerError {
                throw readerError
            }
            throw AudioPlaybackError.streamOpenFailed(formatStatus, "FileDataFormat")
        }

        var lengthFrames: Int64 = 0
        var lengthSize = UInt32(MemoryLayout<Int64>.size)
        _ = ExtAudioFileGetProperty(
            wrappedExt,
            kExtAudioFileProperty_FileLengthFrames,
            &lengthSize,
            &lengthFrames
        )

        guard let clientFormat = PCMFormatFactory.makeFloat32Format(
            sampleRate: fileASBD.mSampleRate,
            channels: fileASBD.mChannelsPerFrame
        ) else {
            ExtAudioFileDispose(wrappedExt)
            AudioFileClose(openedAudioFile)
            reader.cancel()
            throw AudioPlaybackError.streamOpenFailed(-1, "ClientFormat")
        }

        var clientASBD = clientFormat.streamDescription.pointee
        let setStatus = ExtAudioFileSetProperty(
            wrappedExt,
            kExtAudioFileProperty_ClientDataFormat,
            UInt32(MemoryLayout<AudioStreamBasicDescription>.size),
            &clientASBD
        )
        guard setStatus == noErr else {
            ExtAudioFileDispose(wrappedExt)
            AudioFileClose(openedAudioFile)
            reader.cancel()
            throw AudioPlaybackError.streamOpenFailed(setStatus, "ClientDataFormat")
        }

        if clientFormat.channelCount > 2, let layout = clientFormat.channelLayout {
            let layoutSize = UInt32(MemoryLayout<AudioChannelLayout>.size)
            _ = ExtAudioFileSetProperty(
                wrappedExt,
                kExtAudioFileProperty_ClientChannelLayout,
                layoutSize,
                layout.layout
            )
        }

        self.audioFileID = openedAudioFile
        self.extAudioFile = wrappedExt
        self._sourceFormat = clientFormat
        self._sourceFormatSummary = AudioFormatSummary(asbd: fileASBD)
        var timing: ADTSGaplessInfo?
        if fileASBD.mFormatID == kAudioFormatMPEG4AAC, hint == kAudioFileAAC_ADTSType {
            timing = ADTSGaplessInfo.read(decodedFrames: lengthFrames > 0 ? lengthFrames : nil) { [reader] count in
                var data = Data(count: count)
                let result = data.withUnsafeMutableBytes {
                    reader.read(at: 0, length: count, into: $0.baseAddress!)
                }
                return result.status == noErr && result.bytesRead == count ? data : nil
            }
        }
        self.adtsTiming = timing
        self._totalFrames = timing?.validFrames ?? max(0, lengthFrames)
        let computedDuration = Double(_totalFrames) / fileASBD.mSampleRate
        self._duration = computedDuration > 0 ? computedDuration : (request.expectedDuration ?? 0)
        if let timing {
            let status = ExtAudioFileSeek(wrappedExt, timing.priming)
            guard status == noErr else {
                throw reader.fatalError ?? AudioPlaybackError.decodeFailed(status, "AAC priming seek")
            }
        }
    }

    deinit {
        cancel()
        if let extAudioFile {
            ExtAudioFileDispose(extAudioFile)
        }
        if let audioFileID {
            AudioFileClose(audioFileID)
        }
    }

    public func readNextBuffer(frameCapacity: AVAudioFrameCount) throws -> AVAudioPCMBuffer? {
        lock.lock()
        defer { lock.unlock() }
        guard !cancelled, let extAudioFile else { return nil }

        guard let buffer = AVAudioPCMBuffer(pcmFormat: _sourceFormat, frameCapacity: frameCapacity) else {
            throw AudioPlaybackError.decodeFailed(-1, "PCM buffer allocation failed")
        }
        buffer.frameLength = frameCapacity

        var framesToRead = frameCapacity
        if let adtsTiming {
            guard _currentFrame < adtsTiming.validFrames else { return nil }
            framesToRead = UInt32(min(Int64(frameCapacity), adtsTiming.validFrames - _currentFrame))
        }
        let status = ExtAudioFileRead(extAudioFile, &framesToRead, buffer.mutableAudioBufferList)
        guard status == noErr else {
            if cancelled { return nil }
            if let readerError = reader.fatalError {
                throw readerError
            }
            throw AudioPlaybackError.decodeFailed(status, "ExtAudioFileRead")
        }
        guard framesToRead > 0 else {
            if cancelled { return nil }
            if let readerError = reader.fatalError {
                throw readerError
            }
            // A broken FLAC frame can produce zero samples with noErr. The
            // file's own frame count distinguishes that from a genuine ending.
            if _sourceFormatSummary.formatID == AudioFormatSummary.fourCCString(kAudioFormatFLAC),
               _currentFrame < _totalFrames {
                throw StreamingPlaybackError.streamInterrupted(
                    attempts: reader.recoveryAttempts,
                    reason: "FLAC ended after \(_currentFrame) of \(_totalFrames) frames."
                )
            }
            return nil
        }

        buffer.frameLength = framesToRead
        _currentFrame += AVAudioFramePosition(framesToRead)
        if _bytesReceivedBeforeFirstRender == 0 {
            _bytesReceivedBeforeFirstRender = reader.totalBytesReceived
        }
        return buffer
    }

    public func seek(toFrame frame: AVAudioFramePosition) throws {
        lock.lock()
        defer { lock.unlock() }
        guard !cancelled, let extAudioFile else { return }
        let clamped = _totalFrames > 0 ? min(max(frame, 0), _totalFrames) : max(frame, 0)
        if _totalFrames > 0 {
            let estimatedByteOffset = Int64(Double(clamped) / Double(_totalFrames) * Double(reader.contentLength))
            reader.restartPrefetchIfNeeded(nearByteOffset: estimatedByteOffset)
        }
        let status = ExtAudioFileSeek(extAudioFile, clamped + (adtsTiming?.priming ?? 0))
        guard status == noErr else {
            if let readerError = reader.fatalError {
                throw readerError
            }
            throw AudioPlaybackError.decodeFailed(status, "ExtAudioFileSeek")
        }
        _currentFrame = clamped
    }

    public func cancel() {
        reader.cancel()
    }
}

// MARK: - Progressive AudioFileStream + AudioConverter Decoder (Transcoded & Chunked Streams)

public final class ProgressiveStreamAudioDecoder: AudioTrackDecoder, @unchecked Sendable {
    private struct QueuedPacket {
        let data: Data
        let description: AudioStreamPacketDescription?
    }

    // AudioConverter may borrow packet bytes and their description across fills,
    // until the next input callback. Dispose it before freeing either allocation.
    private final class ConverterSession {
        let handle: AudioConverterRef
        let bytesPerPacket: Int
        var rawBuffer: UnsafeMutableRawPointer?
        var rawCapacity: Int = 0
        let descStorage: UnsafeMutablePointer<AudioStreamPacketDescription>
        unowned let owner: ProgressiveStreamAudioDecoder

        init(handle: AudioConverterRef, input: AudioStreamBasicDescription, owner: ProgressiveStreamAudioDecoder) {
            self.handle = handle
            self.bytesPerPacket = max(1, Int(input.mBytesPerPacket))
            self.owner = owner
            self.descStorage = .allocate(capacity: 1)
            self.descStorage.initialize(to: AudioStreamPacketDescription())
        }

        deinit {
            AudioConverterDispose(handle)
            rawBuffer?.deallocate()
            descStorage.deinitialize(count: 1)
            descStorage.deallocate()
        }

        func copyPacketBytes(_ data: Data) -> UnsafeMutableRawPointer? {
            guard !data.isEmpty else { return nil }
            if data.count > rawCapacity {
                rawBuffer?.deallocate()
                let newCapacity = max(data.count, 4096)
                rawBuffer = UnsafeMutableRawPointer.allocate(byteCount: newCapacity, alignment: 16)
                rawCapacity = newCapacity
            }
            guard let dst = rawBuffer else { return nil }
            data.withUnsafeBytes { src in
                if let base = src.baseAddress {
                    memcpy(dst, base, data.count)
                }
            }
            return dst
        }
    }

    private let condition = NSCondition()
    private let request: AudioStreamRequest
    private let transport: (any HTTPTransport)?
    private let recoveryPolicy: StreamRecoveryPolicy
    private let startPositionSeconds: Double
    private let onRecoveryEvent: (@Sendable (StreamRecoveryState) -> Void)?
    private let fileTypeHint: AudioFileTypeID
    private let httpStatusCode: Int
    private let deliveredContentType: String?
    private let contentLength: Int64?
    private let supportsByteRanges: Bool
    private let outputRoute: String
    private let maxQueuedPacketBytes: Int

    private var streamID: AudioFileStreamID?
    private var converter: ConverterSession?
    private var inputASBD = AudioStreamBasicDescription()
    private var magicCookie: Data?
    private var adtsPrefix = Data()
    private var adtsTiming: ADTSGaplessInfo?
    private var adtsPacketCount: Int64 = 0
    private var adtsStartFrame: Int64 = 0
    private var primingLeft: Int64 = 0
    private var readyToProducePackets = false
    private var streamEpoch: UInt64 = 0
    private var isRecoveringFormat = false
    private var pendingRecoveredAttempt: Int?

    private var packets: [QueuedPacket] = []
    private var packetHeadIndex = 0
    private var queuedPacketBytes = 0
    private var peakPacketBytes: Int64 = 0
    private var totalBytesReceived: Int64 = 0
    private var currentStreamBytesReceived: Int64 = 0
    private var currentStreamContentLength: Int64?
    private var bytesReceivedBeforeFirstRender: Int64 = 0
    private var streamEOF = false
    private var streamError: Error?
    private var recoveryBudget: StreamRecoveryBudget
    private var _recoveryNotes: [String] = []
    private var cancelled = false

    private var _sourceFormat: AVAudioFormat!
    private var _sourceFormatSummary: AudioFormatSummary!
    private var _totalFrames: AVAudioFramePosition?
    private var _duration: Double = 0
    private var _currentFrame: AVAudioFramePosition = 0
    private var ingestionTask: Task<Void, Never>?
    private var capacitySignal: AsyncStream<Void>.Continuation?
    private var recoveryOpenTask: Task<Void, Never>?

    public var sourceFormat: AVAudioFormat { _sourceFormat }
    public var sourceFormatSummary: AudioFormatSummary { _sourceFormatSummary }
    public var duration: Double { _duration }
    public var totalFrames: AVAudioFramePosition? { _totalFrames }
    public var canSeekNatively: Bool { false }

    public var currentFrame: AVAudioFramePosition {
        condition.lock()
        defer { condition.unlock() }
        return _currentFrame
    }

    public var deliveryReport: PlaybackDeliveryReport {
        condition.lock()
        let firstBytes = bytesReceivedBeforeFirstRender
        let peak = peakPacketBytes
        let attempts = recoveryBudget.totalAttempts
        let notes = _recoveryNotes + (adtsTiming.map { [$0.note] } ?? [])
        condition.unlock()
        return DeliveryVerifier.buildReport(
            request: request,
            httpStatusCode: httpStatusCode,
            contentType: deliveredContentType,
            contentLength: contentLength,
            supportsByteRanges: supportsByteRanges,
            decodedFormat: _sourceFormatSummary,
            bytesReceivedBeforeFirstRender: firstBytes,
            peakBufferedBytes: peak,
            outputRoute: outputRoute,
            recoveryAttempts: attempts,
            recoveryNotes: notes
        )
    }

    static func isPrematureCleanEOF(decodedEndPosition: Double, expectedDuration: Double) -> Bool {
        guard expectedDuration > 0.1 else { return false }
        let tolerance: Double
        if expectedDuration <= 0.6 {
            tolerance = expectedDuration * 0.35
        } else {
            tolerance = min(1.5, max(0.25, expectedDuration * 0.05))
        }
        return (decodedEndPosition + tolerance) < expectedDuration
    }

    init(
        request: AudioStreamRequest,
        initialStream: HTTPResponseChunkStream,
        contentLength: Int64?,
        supportsByteRanges: Bool,
        transport: (any HTTPTransport)? = nil,
        outputRoute: String,
        startPositionSeconds: Double = 0,
        recoveryPolicy: StreamRecoveryPolicy = .default,
        initialRecoveryAttempts: Int = 0,
        onRecoveryEvent: (@Sendable (StreamRecoveryState) -> Void)? = nil,
        maxQueuedPacketBytes: Int = 2 * 1024 * 1024,
        openCancellation: StreamOpenCancellation? = nil
    ) throws {
        self.request = request
        self.transport = transport
        self.recoveryPolicy = recoveryPolicy
        self.startPositionSeconds = max(0, startPositionSeconds)
        self.onRecoveryEvent = onRecoveryEvent
        self.recoveryBudget = StreamRecoveryBudget(initialAttempts: initialRecoveryAttempts)
        self.httpStatusCode = initialStream.response.statusCode
        self.deliveredContentType = initialStream.response.value(forHTTPHeaderField: "Content-Type")
        self.contentLength = contentLength
        self.currentStreamContentLength = contentLength
        self.supportsByteRanges = supportsByteRanges
        self.outputRoute = outputRoute
        self.maxQueuedPacketBytes = maxQueuedPacketBytes

        let hint = request.fileTypeHint
            ?? AudioFileTypeHints.fileTypeHint(
                container: request.negotiatedTranscodeContainer ?? request.sourceContainer,
                contentType: self.deliveredContentType
            )
            ?? 0
        self.fileTypeHint = hint

        try openAudioFileStream(hint: hint)

        startIngestion(from: initialStream.chunks, epoch: 0)
        openCancellation?.register { [weak self] in self?.cancel() }

        // Wait incrementally until headers + first packets are ready (do NOT wait for full download).
        let deadline = Date().addingTimeInterval(recoveryPolicy.streamOpenTimeoutSeconds)
        condition.lock()
        while !readyToProducePackets && !streamEOF && !cancelled && streamError == nil {
            if !condition.wait(until: deadline) {
                cancelled = true
                let task = ingestionTask
                ingestionTask = nil
                condition.unlock()
                task?.cancel()
                throw AudioPlaybackError.streamOpenFailed(-1, "Timed out waiting for stream headers")
            }
        }
        let isReady = readyToProducePackets
        let err = streamError
        let wasCancelled = cancelled
        condition.unlock()

        if wasCancelled {
            throw AudioPlaybackError.cancelled
        }
        if !isReady {
            if let err {
                throw err
            }
            throw AudioPlaybackError.streamOpenFailed(-1, "Stream ended before audio headers arrived")
        }
    }

    deinit {
        cancel()
        converter = nil
        if let streamID {
            AudioFileStreamClose(streamID)
        }
    }

    private func openAudioFileStream(hint: AudioFileTypeID) throws {
        var openedStreamID: AudioFileStreamID?
        let selfPointer = Unmanaged.passUnretained(self).toOpaque()
        let openStatus = AudioFileStreamOpen(
            selfPointer,
            { clientData, audioFileStream, propertyID, _ in
                let decoder = Unmanaged<ProgressiveStreamAudioDecoder>.fromOpaque(clientData).takeUnretainedValue()
                decoder.handleProperty(streamID: audioFileStream, propertyID: propertyID)
            },
            { clientData, numberBytes, numberPackets, inputData, packetDescriptions in
                let decoder = Unmanaged<ProgressiveStreamAudioDecoder>.fromOpaque(clientData).takeUnretainedValue()
                decoder.handlePackets(
                    numberBytes: numberBytes,
                    numberPackets: numberPackets,
                    inputData: inputData,
                    packetDescriptions: packetDescriptions
                )
            },
            hint,
            &openedStreamID
        )
        guard openStatus == noErr, let openedStreamID else {
            throw AudioPlaybackError.streamOpenFailed(openStatus, "AudioFileStreamOpen")
        }
        condition.lock()
        self.streamID = openedStreamID
        condition.unlock()
    }

    private func currentDecodedPositionLocked() -> Double {
        let rate = _sourceFormat?.sampleRate ?? 0
        guard rate > 0 else { return startPositionSeconds }
        return startPositionSeconds + Double(_currentFrame) / rate
    }

    private func effectiveExpectedDurationLocked() -> Double {
        if let expected = request.expectedDuration, expected > 0 {
            return expected
        }
        return _duration
    }

    private func consumeRecoveryAttemptLocked() -> Int? {
        guard !cancelled else { return nil }
        return recoveryBudget.consume(limit: recoveryPolicy.maxAttempts)
    }

    private func startIngestion(from chunks: AsyncThrowingStream<Data, Error>, epoch: UInt64) {
        let canByteRangeResume = supportsByteRanges && request.seekURLBuilder == nil && contentLength != nil && transport != nil
        let expectedTotalBytes = contentLength

        condition.lock()
        guard !cancelled, epoch == streamEpoch else {
            condition.unlock()
            return
        }
        let oldTask = ingestionTask
        let (capacity, signal) = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingNewest(1))
        capacitySignal = signal
        ingestionTask = Task.detached(priority: .userInitiated) { [weak self] in
            var wakeups = capacity.makeAsyncIterator()
            var activeChunks = chunks
            var byteCursor: Int64 = 0
            var awaitingByteRecoveryProgress = false
            var latestAttempt = 0

            while !Task.isCancelled && self?.isCancelled == false {
                var caughtError: Error?
                do {
                    for try await chunk in activeChunks {
                        guard !chunk.isEmpty else { continue }

                        while self?.shouldThrottle() == true {
                            guard await wakeups.next() != nil else { return }
                        }
                        guard let self, !Task.isCancelled, self.isCurrentEpoch(epoch) else { return }

                        let slice: Data
                        if let expectedTotalBytes, canByteRangeResume {
                            let remaining = max(0, expectedTotalBytes - byteCursor)
                            guard remaining > 0 else { break }
                            slice = Int64(chunk.count) > remaining ? chunk.prefix(Int(remaining)) : chunk
                        } else {
                            slice = chunk
                        }

                        if !self.parseChunk(slice, epoch: epoch) {
                            return
                        }
                        byteCursor += Int64(slice.count)
                        if awaitingByteRecoveryProgress && !slice.isEmpty {
                            awaitingByteRecoveryProgress = false
                            self.onRecoveryEvent?(.recovered(attempts: latestAttempt))
                        }
                    }
                } catch {
                    caughtError = error
                }

                guard let self, !Task.isCancelled, self.isCurrentEpoch(epoch) else { return }

                // If byte-range resume is supported on this progressive stream, recover seamlessly
                // into the exact same AudioFileStream at `byteCursor` before ever signaling EOF.
                if canByteRangeResume, let expectedTotalBytes, let transport = self.transport {
                    if byteCursor >= expectedTotalBytes {
                        self.markEOF(error: nil, epoch: epoch)
                        return
                    }
                    if let caughtError, !StreamRecoveryPolicy.isRetryable(error: caughtError) {
                        self.markEOF(error: caughtError, epoch: epoch)
                        return
                    }

                    let reason = caughtError.map { PlaybackErrorMapper.sanitize($0.localizedDescription) }
                        ?? "Progressive stream ended prematurely at byte \(byteCursor) of \(expectedTotalBytes)."

                    var resumed = false
                    while !Task.isCancelled && !self.isCancelled && self.isCurrentEpoch(epoch) {
                        let (nextAttempt, exhaustedCount, resumePos) = self.condition.withLock {
                            (self.consumeRecoveryAttemptLocked(), self.recoveryBudget.attempts, self.currentDecodedPositionLocked())
                        }

                        guard let attempt = nextAttempt else {
                            self.markEOF(
                                error: StreamingPlaybackError.streamInterrupted(attempts: exhaustedCount, reason: reason),
                                epoch: epoch
                            )
                            return
                        }

                        self.onRecoveryEvent?(
                            .recovering(
                                attempt: attempt,
                                maxAttempts: self.recoveryPolicy.maxAttempts,
                                resumePosition: resumePos
                            )
                        )

                        let delay = self.recoveryPolicy.delaySeconds(forAttempt: attempt)
                        if delay > 0 {
                            do {
                                try await Task.sleep(for: .nanoseconds(UInt64(delay * 1_000_000_000)))
                            } catch {
                                return
                            }
                        }
                        if Task.isCancelled || self.isCancelled || !self.isCurrentEpoch(epoch) { return }

                        let resumeReq: URLRequest = byteCursor > 0
                            ? self.request.makeURLRequest(byteRange: byteCursor...(expectedTotalBytes - 1))
                            : self.request.makeURLRequest()
                        do {
                            let nextStream = try await transport.stream(for: resumeReq)
                            if byteCursor > 0 {
                                _ = try HTTPRangeResponseValidator.validateStreamResumeResponse(
                                    response: nextStream.response,
                                    expectedStartOffset: byteCursor,
                                    expectedTotalLength: expectedTotalBytes
                                )
                            } else if !(200...299).contains(nextStream.response.statusCode) {
                                throw AudioPlaybackError.httpStatus(nextStream.response.statusCode)
                            }

                            self.condition.withLock {
                                self._recoveryNotes.append("Resumed progressive range stream at byte \(byteCursor) (attempt \(attempt)).")
                            }

                            activeChunks = nextStream.chunks
                            awaitingByteRecoveryProgress = true
                            latestAttempt = attempt
                            resumed = true
                            break
                        } catch is CancellationError {
                            return
                        } catch {
                            if Task.isCancelled || self.isCancelled || !self.isCurrentEpoch(epoch) { return }
                            if !StreamRecoveryPolicy.isRetryable(error: error) {
                                self.markEOF(error: error, epoch: epoch)
                                return
                            }
                        }
                    }
                    if resumed {
                        continue
                    }
                    return
                }

                self.markEOF(error: caughtError, epoch: epoch)
                return
            }
        }
        condition.unlock()
        oldTask?.cancel()
    }

    private func isCurrentEpoch(_ epoch: UInt64) -> Bool {
        condition.lock()
        defer { condition.unlock() }
        return !cancelled && epoch == streamEpoch
    }

    private var isCancelled: Bool {
        condition.lock()
        defer { condition.unlock() }
        return cancelled
    }

    private var packetQueueFullLocked: Bool {
        queuedPacketBytes >= maxQueuedPacketBytes / 2
    }

    private func shouldThrottle() -> Bool {
        condition.withLock { packetQueueFullLocked }
    }

    @discardableResult
    private func parseChunk(_ chunk: Data, epoch: UInt64) -> Bool {
        condition.lock()
        guard !cancelled, epoch == streamEpoch, let activeStreamID = streamID else {
            condition.unlock()
            return false
        }
        totalBytesReceived += Int64(chunk.count)
        currentStreamBytesReceived += Int64(chunk.count)
        if fileTypeHint == kAudioFileAAC_ADTSType, !readyToProducePackets {
            adtsPrefix.append(chunk.prefix(ADTSGaplessInfo.maxPrefixSize - adtsPrefix.count))
        }
        condition.unlock()

        let status: OSStatus = chunk.withUnsafeBytes { raw in
            guard let base = raw.baseAddress else { return noErr }
            return AudioFileStreamParseBytes(activeStreamID, UInt32(chunk.count), base, [])
        }
        if status != noErr {
            markEOF(error: AudioPlaybackError.decodeFailed(status, "AudioFileStreamParseBytes"), epoch: epoch)
            return false
        }
        return true
    }

    private func markEOF(error: Error?, epoch: UInt64) {
        condition.lock()
        guard epoch == streamEpoch else {
            condition.unlock()
            return
        }
        streamEOF = true
        if let error, !cancelled, streamError == nil {
            streamError = error
        }
        condition.broadcast()
        condition.unlock()
    }

    private func handleProperty(streamID: AudioFileStreamID, propertyID: AudioFileStreamPropertyID) {
        condition.lock()
        let matchesActive = (self.streamID == streamID) && !cancelled
        condition.unlock()
        guard matchesActive else { return }

        switch propertyID {
        case kAudioFileStreamProperty_DataFormat:
            var asbd = AudioStreamBasicDescription()
            var size = UInt32(MemoryLayout<AudioStreamBasicDescription>.size)
            if AudioFileStreamGetProperty(streamID, propertyID, &size, &asbd) == noErr {
                condition.lock()
                inputASBD = asbd
                condition.unlock()
            }

        case kAudioFileStreamProperty_MagicCookieData:
            var cookieSize: UInt32 = 0
            var writable: DarwinBoolean = false
            if AudioFileStreamGetPropertyInfo(streamID, propertyID, &cookieSize, &writable) == noErr,
               cookieSize > 0 {
                var data = Data(count: Int(cookieSize))
                let status = data.withUnsafeMutableBytes { raw -> OSStatus in
                    guard let base = raw.baseAddress else { return -1 }
                    return AudioFileStreamGetProperty(streamID, propertyID, &cookieSize, base)
                }
                if status == noErr {
                    condition.lock()
                    magicCookie = data
                    condition.unlock()
                }
            }

        case kAudioFileStreamProperty_ReadyToProducePackets:
            setupConverter(streamID: streamID)

        default:
            break
        }
    }

    private func setupConverter(streamID: AudioFileStreamID) {
        condition.lock()
        guard self.streamID == streamID, !cancelled else {
            condition.unlock()
            return
        }
        var inDesc = inputASBD
        let cookie = magicCookie
        let recovering = isRecoveringFormat
        let existingFormat = _sourceFormat
        let epoch = streamEpoch
        condition.unlock()

        guard inDesc.mSampleRate > 0, inDesc.mChannelsPerFrame > 0 else { return }

        let targetOutFormat: AVAudioFormat
        if recovering, let existingFormat {
            targetOutFormat = existingFormat
        } else {
            guard let outFormat = PCMFormatFactory.makeFloat32Format(
                sampleRate: inDesc.mSampleRate,
                channels: inDesc.mChannelsPerFrame
            ) else {
                markEOF(error: AudioPlaybackError.converterFailed(-1, "Unable to build output PCM format"), epoch: epoch)
                return
            }
            targetOutFormat = outFormat
        }

        var outDesc = targetOutFormat.streamDescription.pointee
        var newConverter: AudioConverterRef?
        let status = AudioConverterNew(&inDesc, &outDesc, &newConverter)
        guard status == noErr, let newConverter else {
            markEOF(error: AudioPlaybackError.converterFailed(status, "AudioConverterNew"), epoch: epoch)
            return
        }

        if let cookie, !cookie.isEmpty {
            _ = cookie.withUnsafeBytes { raw -> OSStatus in
                guard let base = raw.baseAddress else { return noErr }
                return AudioConverterSetProperty(
                    newConverter,
                    kAudioConverterDecompressionMagicCookie,
                    UInt32(cookie.count),
                    base
                )
            }
        }

        var packetCount: UInt64 = 0
        var countSize = UInt32(MemoryLayout<UInt64>.size)
        var estimatedFrames: AVAudioFramePosition?
        if AudioFileStreamGetProperty(streamID, kAudioFileStreamProperty_AudioDataPacketCount, &countSize, &packetCount) == noErr,
           packetCount > 0,
           inDesc.mFramesPerPacket > 0 {
            estimatedFrames = AVAudioFramePosition(packetCount * UInt64(inDesc.mFramesPerPacket))
        }

        let (prefix, start) = condition.withLock {
            defer { adtsPrefix = Data() }
            return (adtsPrefix, startPositionSeconds + Double(_currentFrame) / targetOutFormat.sampleRate)
        }
        var timing: ADTSGaplessInfo?
        if inDesc.mFormatID == kAudioFormatMPEG4AAC, !prefix.isEmpty {
            if start == 0 {
                timing = ADTSGaplessInfo.read(decodedFrames: estimatedFrames) { prefix.prefix($0) }
            }
            if timing == nil {
                timing = ADTSGaplessInfo.transcode(
                    prefix: prefix, request: request, sampleRate: targetOutFormat.sampleRate, startSeconds: start
                )
            }
            if let timing, start == 0 { estimatedFrames = timing.validFrames }
        }

        let computedDuration: Double
        if let estimatedFrames, inDesc.mSampleRate > 0 {
            computedDuration = Double(estimatedFrames) / inDesc.mSampleRate
        } else {
            computedDuration = request.expectedDuration ?? 0
        }

        condition.lock()
        guard self.streamID == streamID, !cancelled else {
            condition.unlock()
            AudioConverterDispose(newConverter)
            return
        }
        let oldConverter = converter
        converter = ConverterSession(handle: newConverter, input: inDesc, owner: self)
        if !recovering {
            _sourceFormat = targetOutFormat
            _sourceFormatSummary = AudioFormatSummary(asbd: inDesc)
            _totalFrames = estimatedFrames
            _duration = computedDuration
        }
        // A byte-range resume keeps the converter. A new StartTimeTicks
        // response has a new encoder and can carry its own priming packet.
        adtsTiming = timing
        adtsStartFrame = _currentFrame
        adtsPacketCount = 0
        primingLeft = timing?.priming ?? 0
        isRecoveringFormat = false
        readyToProducePackets = true
        condition.broadcast()
        condition.unlock()

        // Release outside the condition lock, after any in-flight fill lets go.
        withExtendedLifetime(oldConverter) {}
    }

    private func handlePackets(
        numberBytes: UInt32,
        numberPackets: UInt32,
        inputData: UnsafeRawPointer,
        packetDescriptions: UnsafeMutablePointer<AudioStreamPacketDescription>?
    ) {
        guard numberBytes > 0, numberPackets > 0 else { return }
        condition.lock()
        defer {
            condition.broadcast()
            condition.unlock()
        }
        guard !cancelled else { return }

        let previousBytes = queuedPacketBytes
        if adtsTiming != nil { adtsPacketCount += Int64(numberPackets) }
        if let packetDescriptions {
            for idx in 0..<Int(numberPackets) {
                let desc = packetDescriptions[idx]
                let byteOffset = Int(desc.mStartOffset)
                let byteSize = Int(desc.mDataByteSize)
                guard byteSize > 0, byteOffset + byteSize <= Int(numberBytes) else { continue }
                let packetData = Data(bytes: inputData.advanced(by: byteOffset), count: byteSize)
                let normalizedDesc = AudioStreamPacketDescription(
                    mStartOffset: 0,
                    mVariableFramesInPacket: desc.mVariableFramesInPacket,
                    mDataByteSize: desc.mDataByteSize
                )
                packets.append(QueuedPacket(data: packetData, description: normalizedDesc))
                queuedPacketBytes += byteSize
            }
        } else {
            // CBR / PCM stream without explicit packet descriptions: split into bounded chunks.
            let bytesPerPacket = max(1, Int(inputASBD.mBytesPerPacket))
            let chunkBytes = max(bytesPerPacket, min(Int(numberBytes), bytesPerPacket * 1024))
            var offset = 0
            while offset < Int(numberBytes) {
                let remaining = Int(numberBytes) - offset
                let size = min(chunkBytes, remaining)
                let aligned = max(bytesPerPacket, (size / bytesPerPacket) * bytesPerPacket)
                let sliceSize = min(aligned, remaining)
                let packetData = Data(bytes: inputData.advanced(by: offset), count: sliceSize)
                packets.append(QueuedPacket(data: packetData, description: nil))
                queuedPacketBytes += sliceSize
                offset += sliceSize
            }
        }

        recoveryBudget.recordProgress(bytes: queuedPacketBytes - previousBytes)
        if Int64(queuedPacketBytes) > peakPacketBytes {
            peakPacketBytes = Int64(queuedPacketBytes)
        }
    }

    private func dequeuePacketBlocking() -> QueuedPacket? {
        condition.lock()
        defer { condition.unlock() }

        while packetHeadIndex >= packets.count && !streamEOF && !cancelled {
            condition.wait(until: Date().addingTimeInterval(0.25))
        }
        if cancelled { return nil }
        guard packetHeadIndex < packets.count else { return nil }

        let packet = packets[packetHeadIndex]
        packetHeadIndex += 1
        let wasThrottled = packetQueueFullLocked
        queuedPacketBytes = max(0, queuedPacketBytes - packet.data.count)
        if wasThrottled && !packetQueueFullLocked {
            capacitySignal?.yield()
        }
        if packetHeadIndex >= 64 && packetHeadIndex * 2 >= packets.count {
            packets.removeFirst(packetHeadIndex)
            packetHeadIndex = 0
        }
        return packet
    }

    public func readNextBuffer(frameCapacity: AVAudioFrameCount) throws -> AVAudioPCMBuffer? {
        while true {
            condition.lock()
            // Only drop the final partial packet when its count checks out.
            // A stale server runtime must never truncate the rest of a song.
            if let timing = adtsTiming, _currentFrame - adtsStartFrame >= timing.validFrames {
                while !streamEOF && streamError == nil && !cancelled && adtsPacketCount <= timing.packetCount {
                    condition.wait()
                }
                if streamEOF, streamError == nil, adtsPacketCount == timing.packetCount {
                    condition.unlock()
                    return nil
                }
                adtsTiming = nil
            }
            let activeConverter = converter
            let format = _sourceFormat
            let wasCancelled = cancelled
            let skip = primingLeft
            let available = adtsTiming.map { $0.validFrames - (_currentFrame - adtsStartFrame) }
            condition.unlock()

            guard !wasCancelled, let activeConverter, let format else { return nil }

            guard let pcmBuffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: frameCapacity) else {
                throw AudioPlaybackError.decodeFailed(-1, "PCM buffer allocation failed")
            }
            pcmBuffer.frameLength = frameCapacity

            // Discard encoder delay through the converter itself, even when it
            // spans multiple reads. Only emitted frames advance playback time.
            let limit = skip > 0 ? skip : (available ?? Int64(frameCapacity))
            var ioOutputDataPacketSize = UInt32(min(limit, Int64(frameCapacity)))
            let userData = Unmanaged.passUnretained(activeConverter).toOpaque()

            let status = AudioConverterFillComplexBuffer(
                activeConverter.handle,
                { _, ioNumberDataPackets, ioData, outDataPacketDescription, inUserData in
                    guard let inUserData else {
                        ioNumberDataPackets.pointee = 0
                        return noErr
                    }
                    let state = Unmanaged<ConverterSession>.fromOpaque(inUserData).takeUnretainedValue()
                    guard let packet = state.owner.dequeuePacketBlocking() else {
                        // The converter reuses its input list. Do not return stale
                        // bytes with a zero packet count at EOF or a reconnect.
                        ioNumberDataPackets.pointee = 0
                        let input = UnsafeMutableAudioBufferListPointer(ioData)
                        for index in input.indices {
                            input[index].mDataByteSize = 0
                            input[index].mData = nil
                        }
                        outDataPacketDescription?.pointee = nil
                        return noErr
                    }

                    let ptr = state.copyPacketBytes(packet.data)
                    let bufferList = UnsafeMutableAudioBufferListPointer(ioData)
                    bufferList[0].mDataByteSize = UInt32(packet.data.count)
                    bufferList[0].mData = ptr

                    if let desc = packet.description {
                        state.descStorage.pointee = desc
                        ioNumberDataPackets.pointee = 1
                        if let outDataPacketDescription {
                            outDataPacketDescription.pointee = state.descStorage
                        }
                    } else {
                        outDataPacketDescription?.pointee = nil
                        ioNumberDataPackets.pointee = UInt32(max(1, packet.data.count / state.bytesPerPacket))
                    }
                    return noErr
                },
                userData,
                &ioOutputDataPacketSize,
                pcmBuffer.mutableAudioBufferList,
                nil
            )

            // The callback context is unretained, even if a reconnect replaces the session.
            withExtendedLifetime(activeConverter) {}

            if ioOutputDataPacketSize > 0 {
                if skip > 0 {
                    condition.withLock { primingLeft -= Int64(ioOutputDataPacketSize) }
                    continue
                }
                pcmBuffer.frameLength = ioOutputDataPacketSize
                let recoveredAttemptToNotify: Int?
                condition.lock()
                _currentFrame += AVAudioFramePosition(ioOutputDataPacketSize)
                if bytesReceivedBeforeFirstRender == 0 {
                    bytesReceivedBeforeFirstRender = totalBytesReceived
                }
                recoveredAttemptToNotify = pendingRecoveredAttempt
                pendingRecoveredAttempt = nil
                condition.unlock()
                if let attempt = recoveredAttemptToNotify {
                    onRecoveryEvent?(.recovered(attempts: attempt))
                }
                return pcmBuffer
            }

            if isCancelled { return nil }

            condition.lock()
            let err = streamError
            let eof = streamEOF
            let decodedEndPos = currentDecodedPositionLocked()
            let expectedDur = effectiveExpectedDurationLocked()
            let bytesThisStream = currentStreamBytesReceived
            let expectedBytes = currentStreamContentLength
            let attemptsUsed = recoveryBudget.attempts
            condition.unlock()

            if status != noErr && err == nil && !eof {
                throw AudioPlaybackError.decodeFailed(status, "AudioConverterFillComplexBuffer")
            }

            if let err {
                if !StreamRecoveryPolicy.isRetryable(error: err) {
                    throw err
                }
                if let seekURLBuilder = request.seekURLBuilder, let transport {
                    let recovered = try recoverTranscodeStream(
                        transport: transport,
                        seekURLBuilder: seekURLBuilder,
                        resumePosition: decodedEndPos,
                        canConfirmEnd: false,
                        reason: PlaybackErrorMapper.sanitize(err.localizedDescription)
                    )
                    if recovered {
                        continue
                    }
                    return nil
                }
                throw StreamingPlaybackError.streamInterrupted(
                    attempts: attemptsUsed,
                    reason: PlaybackErrorMapper.sanitize(err.localizedDescription)
                )
            }

            // Clean EOF with no transport error: check for clean premature EOF!
            let truncatedByContentLength = expectedBytes.map { bytesThisStream < $0 } ?? false
            let truncatedByDuration = Self.isPrematureCleanEOF(
                decodedEndPosition: decodedEndPos,
                expectedDuration: expectedDur
            )

            guard truncatedByContentLength || truncatedByDuration else {
                // Genuine normal end of stream -> zero recovery attempts, no unnecessary restart.
                return nil
            }

            let prematureReason: String
            if truncatedByContentLength, let contentLength = expectedBytes {
                prematureReason = "Progressive stream ended prematurely after \(bytesThisStream) of \(contentLength) bytes."
            } else {
                prematureReason = String(
                    format: "Transcoded stream ended prematurely at %.2fs of %.2fs.",
                    decodedEndPos,
                    expectedDur
                )
            }

            if let seekURLBuilder = request.seekURLBuilder, let transport {
                let recovered = try recoverTranscodeStream(
                    transport: transport,
                    seekURLBuilder: seekURLBuilder,
                    resumePosition: decodedEndPos,
                    canConfirmEnd: eof && !truncatedByContentLength && decodedEndPos > startPositionSeconds,
                    reason: prematureReason
                )
                if recovered {
                    continue
                }
                return nil
            }

            throw StreamingPlaybackError.streamInterrupted(
                attempts: attemptsUsed,
                reason: prematureReason
            )
        }
    }

    /// Reopens a truncated or interrupted transcoded stream at `resumePosition` using `seekURLBuilder`
    /// (`StartTimeTicks`), bounded by `recoveryPolicy.maxAttempts`. Never restarts from 0 once frames
    /// have been decoded.
    private func recoverTranscodeStream(
        transport: any HTTPTransport,
        seekURLBuilder: @Sendable (Double) -> URL,
        resumePosition: Double,
        canConfirmEnd: Bool,
        reason: String
    ) throws -> Bool {
        while true {
            let nextAttempt: Int?
            let exhaustedCount: Int
            condition.lock()
            if cancelled {
                condition.unlock()
                return false
            }
            nextAttempt = consumeRecoveryAttemptLocked()
            exhaustedCount = recoveryBudget.attempts
            condition.unlock()

            guard let attempt = nextAttempt else {
                throw StreamingPlaybackError.streamInterrupted(attempts: exhaustedCount, reason: reason)
            }

            let clampedResume = max(0, resumePosition)
            onRecoveryEvent?(
                .recovering(
                    attempt: attempt,
                    maxAttempts: recoveryPolicy.maxAttempts,
                    resumePosition: clampedResume
                )
            )

            let delay = recoveryPolicy.delaySeconds(forAttempt: attempt)
            if delay > 0 {
                let deadline = Date().addingTimeInterval(delay)
                condition.lock()
                while !cancelled && Date() < deadline {
                    condition.wait(until: deadline)
                }
                let wasCancelled = cancelled
                condition.unlock()
                if wasCancelled { return false }
            }

            let resumeURL = seekURLBuilder(clampedResume)
            let urlRequest = request.makeURLRequest(url: resumeURL)
            let openOutcome = openStreamSynchronously(transport: transport, request: urlRequest)

            switch openOutcome {
            case let .failure(error):
                if isCancelled || error is CancellationError {
                    return false
                }
                if !StreamRecoveryPolicy.isRetryable(error: error) {
                    throw error
                }
                continue

            case let .success(nextStream):
                let status = nextStream.response.statusCode
                if !(200...299).contains(status) {
                    if StreamRecoveryPolicy.isRetryableHTTPStatus(status) {
                        continue
                    }
                    throw AudioDecoderFactory.httpStreamError(status: status, request: request)
                }

                let reopened = try replaceStreamForRecovery(
                    nextStream: nextStream,
                    attempt: attempt,
                    resumePosition: clampedResume
                )
                switch reopened {
                case .ready:
                    return true
                case .cleanEmptyEOF:
                    // A clean reopen at the decoded end outweighs an estimated catalog duration.
                    if canConfirmEnd {
                        onRecoveryEvent?(.recovered(attempts: attempt))
                        return false
                    }
                    continue
                case .retryableFailure:
                    continue
                case let .fatalFailure(error):
                    throw error
                }
            }
        }
    }

    private enum ReopenResult {
        case ready
        case cleanEmptyEOF
        case retryableFailure
        case fatalFailure(Error)
    }

    private func replaceStreamForRecovery(
        nextStream: HTTPResponseChunkStream,
        attempt: Int,
        resumePosition: Double
    ) throws -> ReopenResult {
        condition.lock()
        guard !cancelled else {
            condition.unlock()
            return .fatalFailure(AudioPlaybackError.cancelled)
        }
        streamEpoch &+= 1
        let newEpoch = streamEpoch
        let oldTask = ingestionTask
        ingestionTask = nil
        let oldStreamID = streamID
        streamID = nil
        let oldConverter = converter
        converter = nil
        packets.removeAll()
        packetHeadIndex = 0
        queuedPacketBytes = 0
        magicCookie = nil
        adtsPrefix = Data()
        inputASBD = AudioStreamBasicDescription()
        currentStreamBytesReceived = 0
        currentStreamContentLength = AudioDecoderFactory.parseContentLength(from: nextStream.response)
        streamEOF = false
        streamError = nil
        readyToProducePackets = false
        isRecoveringFormat = true
        pendingRecoveredAttempt = attempt
        condition.unlock()

        oldTask?.cancel()
        // Release outside the condition lock, after any in-flight fill lets go.
        withExtendedLifetime(oldConverter) {}
        if let oldStreamID {
            AudioFileStreamClose(oldStreamID)
        }

        try openAudioFileStream(hint: fileTypeHint)
        startIngestion(from: nextStream.chunks, epoch: newEpoch)

        let deadline = Date().addingTimeInterval(recoveryPolicy.streamOpenTimeoutSeconds)
        condition.lock()
        while !readyToProducePackets && !streamEOF && !cancelled && streamError == nil {
            if !condition.wait(until: deadline) {
                condition.unlock()
                return .retryableFailure
            }
        }
        let isReady = readyToProducePackets
        let empty = streamEOF && currentStreamBytesReceived == 0 && currentStreamContentLength == nil
        let err = streamError
        let wasCancelled = cancelled
        if isReady {
            _recoveryNotes.append(String(format: "Resumed transcoded stream at %.2fs (attempt %d).", resumePosition, attempt))
        }
        condition.unlock()

        if wasCancelled {
            return .fatalFailure(AudioPlaybackError.cancelled)
        }
        if isReady {
            return .ready
        }
        if let err {
            if StreamRecoveryPolicy.isRetryable(error: err) {
                return .retryableFailure
            }
            return .fatalFailure(err)
        }
        return empty ? .cleanEmptyEOF : .retryableFailure
    }

    private func openStreamSynchronously(
        transport: any HTTPTransport,
        request: URLRequest
    ) -> Result<HTTPResponseChunkStream, Error> {
        final class Box: @unchecked Sendable {
            var result: Result<HTTPResponseChunkStream, Error>?
        }
        let box = Box()

        let task = Task.detached(priority: .userInitiated) { [weak self] in
            let outcome: Result<HTTPResponseChunkStream, Error>
            do {
                let stream = try await transport.stream(for: request)
                outcome = .success(stream)
            } catch {
                outcome = .failure(error)
            }
            guard let self else { return }
            self.condition.withLock {
                box.result = outcome
                self.recoveryOpenTask = nil
                self.condition.broadcast()
            }
        }

        condition.lock()
        recoveryOpenTask = task
        let deadline = Date().addingTimeInterval(recoveryPolicy.streamOpenTimeoutSeconds)
        while !cancelled && box.result == nil {
            if !condition.wait(until: deadline) {
                break
            }
        }
        let wasCancelled = cancelled
        let outcome = box.result
        if outcome == nil {
            recoveryOpenTask = nil
        }
        condition.unlock()

        if wasCancelled {
            task.cancel()
            return .failure(AudioPlaybackError.cancelled)
        }
        if let outcome {
            return outcome
        }
        task.cancel()
        return .failure(URLError(.timedOut))
    }

    public func seek(toFrame frame: AVAudioFramePosition) throws {
        throw AudioPlaybackError.seekUnsupported
    }

    public func cancel() {
        condition.lock()
        cancelled = true
        streamEpoch &+= 1
        let task = ingestionTask
        ingestionTask = nil
        let openTask = recoveryOpenTask
        recoveryOpenTask = nil
        packets.removeAll()
        packetHeadIndex = 0
        queuedPacketBytes = 0
        condition.broadcast()
        condition.unlock()
        task?.cancel()
        openTask?.cancel()
    }
}
