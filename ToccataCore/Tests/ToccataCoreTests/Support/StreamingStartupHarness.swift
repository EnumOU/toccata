import AVFoundation
import AudioToolbox
import Foundation
@testable import ToccataCore
import Network

public struct ThrottledStreamConfig: Codable, Sendable {
    public let initialBurstBytes: Int
    public let chunkSizeBytes: Int
    public let chunkIntervalMilliseconds: Double

    public init(
        initialBurstBytes: Int = 32_768,
        chunkSizeBytes: Int = 16_384,
        chunkIntervalMilliseconds: Double = 35.0
    ) {
        self.initialBurstBytes = initialBurstBytes
        self.chunkSizeBytes = chunkSizeBytes
        self.chunkIntervalMilliseconds = chunkIntervalMilliseconds
    }
}

public enum StreamingHarnessError: Error, LocalizedError {
    case serverStartFailed(String)
    case serverNotRunning
    case invalidURL
    case audioFileStreamOpenFailed(OSStatus)
    case audioFileStreamParseFailed(OSStatus)
    case audioConverterCreateFailed(OSStatus)
    case noPCMDecoded(String)

    public var errorDescription: String? {
        switch self {
        case .serverStartFailed(let msg): "Throttled HTTP server failed to start: \(msg)"
        case .serverNotRunning: "Throttled HTTP server is not running"
        case .invalidURL: "Invalid media URL"
        case .audioFileStreamOpenFailed(let status): "AudioFileStreamOpen failed: \(formatOSStatus(status))"
        case .audioFileStreamParseFailed(let status): "AudioFileStreamParseBytes failed: \(formatOSStatus(status))"
        case .audioConverterCreateFailed(let status): "AudioConverterNew failed: \(formatOSStatus(status))"
        case .noPCMDecoded(let msg): "No PCM frames decoded: \(msg)"
        }
    }
}

/// Localhost-only throttled HTTP/1.1 media server using Network.NWListener on 127.0.0.1:0.
/// Delivers audio payloads at a controlled chunk rate and tracks exact bytes sent over time.
public final class ThrottledHTTPMediaServer: @unchecked Sendable {
    private struct RegisteredPayload {
        let data: Data
        let contentType: String
        let config: ThrottledStreamConfig
    }

    private final class TransferTracker: @unchecked Sendable {
        let lock = NSLock()
        var bytesSent: Int64 = 0
        var completedTailRangeStart: Int64?
    }

    private let lock = NSLock()
    private let queue = DispatchQueue(label: "toccata.measurement.throttled-http", qos: .userInitiated)
    private var listener: NWListener?
    private var port: UInt16 = 0
    private var payloads: [String: RegisteredPayload] = [:]
    private var trackers: [String: TransferTracker] = [:]
    private var activeConnections: [ObjectIdentifier: NWConnection] = [:]

    public init() {}

    deinit {
        stop()
    }

    public func start() async throws {
        let params = NWParameters.tcp
        params.allowLocalEndpointReuse = true
        params.requiredLocalEndpoint = NWEndpoint.hostPort(host: .ipv4(.loopback), port: .any)

        let newListener = try NWListener(using: params)
        let readyPort: UInt16 = try await withCheckedThrowingContinuation { continuation in
            let resumed = LockedFlag()
            newListener.stateUpdateHandler = { state in
                switch state {
                case .ready:
                    if resumed.trySet(), let boundPort = newListener.port?.rawValue {
                        continuation.resume(returning: boundPort)
                    }
                case .failed(let error):
                    if resumed.trySet() {
                        continuation.resume(throwing: StreamingHarnessError.serverStartFailed("\(error)"))
                    }
                case .cancelled:
                    if resumed.trySet() {
                        continuation.resume(throwing: StreamingHarnessError.serverStartFailed("Listener cancelled"))
                    }
                default:
                    break
                }
            }
            newListener.newConnectionHandler = { [weak self] connection in
                self?.handleConnection(connection)
            }
            newListener.start(queue: self.queue)
        }

        lock.withLock {
            listener = newListener
            port = readyPort
        }
    }

    public func stop() {
        lock.lock()
        let currentListener = listener
        listener = nil
        port = 0
        let conns = Array(activeConnections.values)
        activeConnections.removeAll()
        lock.unlock()

        for conn in conns {
            conn.cancel()
        }
        currentListener?.cancel()
    }

    public func register(
        id: String,
        data: Data,
        contentType: String = "application/octet-stream",
        config: ThrottledStreamConfig = ThrottledStreamConfig()
    ) throws -> URL {
        lock.lock()
        let currentPort = port
        payloads[id] = RegisteredPayload(data: data, contentType: contentType, config: config)
        trackers[id] = TransferTracker()
        lock.unlock()

        guard currentPort > 0, let url = URL(string: "http://127.0.0.1:\(currentPort)/media/\(id)") else {
            throw StreamingHarnessError.serverNotRunning
        }
        return url
    }

    public func bytesSent(for id: String) -> Int64 {
        transferSnapshot(for: id).bytes
    }

    func transferSnapshot(for id: String) -> (bytes: Int64, tailRangeStart: Int64?) {
        guard let tracker = lock.withLock({ trackers[id] }) else { return (0, nil) }
        return tracker.lock.withLock { (tracker.bytesSent, tracker.completedTailRangeStart) }
    }

    private func handleConnection(_ connection: NWConnection) {
        let key = ObjectIdentifier(connection)
        lock.lock()
        activeConnections[key] = connection
        lock.unlock()

        connection.stateUpdateHandler = { [weak self] state in
            if case .cancelled = state {
                self?.removeConnection(key)
            } else if case .failed = state {
                self?.removeConnection(key)
            }
        }
        connection.start(queue: queue)
        receiveHTTPRequest(on: connection, buffer: Data())
    }

    private func removeConnection(_ key: ObjectIdentifier) {
        lock.lock()
        activeConnections.removeValue(forKey: key)
        lock.unlock()
    }

    private func receiveHTTPRequest(on connection: NWConnection, buffer: Data) {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 16_384) { [weak self] data, _, isComplete, error in
            guard let self else { return }
            if error != nil {
                connection.cancel()
                return
            }
            var accumulated = buffer
            if let data {
                accumulated.append(data)
            }
            let headerTerminator = Data("\r\n\r\n".utf8)
            if accumulated.range(of: headerTerminator) != nil || isComplete {
                self.dispatchHTTPRequest(accumulated, on: connection)
            } else if accumulated.count < 65_536 {
                self.receiveHTTPRequest(on: connection, buffer: accumulated)
            } else {
                connection.cancel()
            }
        }
    }

    private func dispatchHTTPRequest(_ rawRequest: Data, on connection: NWConnection) {
        guard let text = String(data: rawRequest, encoding: .utf8) else {
            sendSimpleStatus(400, on: connection)
            return
        }
        let lines = text.components(separatedBy: "\r\n")
        guard let firstLine = lines.first else {
            sendSimpleStatus(400, on: connection)
            return
        }
        let parts = firstLine.split(separator: " ")
        guard parts.count >= 2 else {
            sendSimpleStatus(400, on: connection)
            return
        }
        let path = String(parts[1])
        guard path.hasPrefix("/media/") else {
            sendSimpleStatus(404, on: connection)
            return
        }
        let id = String(path.dropFirst("/media/".count))

        lock.lock()
        let entry = payloads[id]
        let tracker = trackers[id]
        lock.unlock()

        guard let entry, let tracker else {
            sendSimpleStatus(404, on: connection)
            return
        }

        // Parse optional Range header.
        let total = entry.data.count
        var startOffset = 0
        var endOffset = max(0, total - 1)
        var isRangeRequest = false

        for line in lines.dropFirst() {
            if line.lowercased().hasPrefix("range: bytes=") {
                let spec = line.dropFirst("range: bytes=".count).trimmingCharacters(in: .whitespaces)
                let bounds = spec.split(separator: "-", omittingEmptySubsequences: false)
                if bounds.count == 2, let start = Int(bounds[0]), start >= 0, start < total {
                    startOffset = start
                    if let end = Int(bounds[1]), end >= start {
                        endOffset = min(end, total - 1)
                    } else {
                        endOffset = total - 1
                    }
                    isRangeRequest = true
                }
            }
        }

        let sliceLength = total > 0 ? (endOffset - startOffset + 1) : 0
        let headers: String
        if isRangeRequest {
            headers = [
                "HTTP/1.1 206 Partial Content",
                "Content-Type: \(entry.contentType)",
                "Accept-Ranges: bytes",
                "Content-Range: bytes \(startOffset)-\(endOffset)/\(total)",
                "Content-Length: \(sliceLength)",
                "Connection: close",
                "",
                "",
            ].joined(separator: "\r\n")
        } else {
            headers = [
                "HTTP/1.1 200 OK",
                "Content-Type: \(entry.contentType)",
                "Accept-Ranges: bytes",
                "Content-Length: \(sliceLength)",
                "Connection: close",
                "",
                "",
            ].joined(separator: "\r\n")
        }

        // Count all requests for this payload, including any supplementary byte ranges.
        let bodyStart = startOffset
        let bodyEnd = endOffset
        connection.send(content: Data(headers.utf8), completion: .contentProcessed { [weak self] error in
            guard let self, error == nil else {
                connection.cancel()
                return
            }
            self.streamThrottledBody(
                data: entry.data,
                offset: bodyStart,
                start: bodyStart,
                endInclusive: bodyEnd,
                config: entry.config,
                tracker: tracker,
                isFirstChunk: true,
                on: connection
            )
        })
    }

    private func streamThrottledBody(
        data: Data,
        offset: Int,
        start: Int,
        endInclusive: Int,
        config: ThrottledStreamConfig,
        tracker: TransferTracker,
        isFirstChunk: Bool,
        on connection: NWConnection
    ) {
        if offset > endInclusive || data.isEmpty {
            connection.send(content: nil, contentContext: .finalMessage, isComplete: true, completion: .contentProcessed { _ in
                connection.cancel()
            })
            return
        }

        let remaining = endInclusive - offset + 1
        let chunkLen = min(remaining, isFirstChunk ? max(1, config.initialBurstBytes) : max(1, config.chunkSizeBytes))
        let nextOffset = offset + chunkLen
        let chunk = data.subdata(in: offset..<nextOffset)
        let isFinal = nextOffset > endInclusive

        connection.send(
            content: chunk,
            contentContext: isFinal ? .finalMessage : .defaultMessage,
            isComplete: true,
            completion: .contentProcessed { [weak self] error in
                guard let self else { return }
                if error != nil {
                    connection.cancel()
                    return
                }

                tracker.lock.lock()
                tracker.bytesSent += Int64(chunkLen)
                if isFinal, start > 0, endInclusive == data.count - 1 {
                    tracker.completedTailRangeStart = Int64(start)
                }
                tracker.lock.unlock()

                if isFinal {
                    self.queue.asyncAfter(deadline: .now() + .milliseconds(150)) {
                        connection.cancel()
                    }
                } else {
                    let delayNS = Int(max(1.0, config.chunkIntervalMilliseconds) * 1_000_000.0)
                    self.queue.asyncAfter(deadline: .now() + .nanoseconds(delayNS)) { [weak self] in
                        self?.streamThrottledBody(
                            data: data,
                            offset: nextOffset,
                            start: start,
                            endInclusive: endInclusive,
                            config: config,
                            tracker: tracker,
                            isFirstChunk: false,
                            on: connection
                        )
                    }
                }
            }
        )
    }

    private func sendSimpleStatus(_ code: Int, on connection: NWConnection) {
        let resp = "HTTP/1.1 \(code) Error\r\nContent-Length: 0\r\nConnection: close\r\n\r\n"
        connection.send(content: Data(resp.utf8), contentContext: .finalMessage, isComplete: true, completion: .contentProcessed { _ in
            connection.cancel()
        })
    }
}

private final class LockedFlag: @unchecked Sendable {
    private let lock = NSLock()
    private var set = false

    func trySet() -> Bool {
        lock.lock()
        defer { lock.unlock() }
        if set { return false }
        set = true
        return true
    }
}

/// Real incremental CoreAudio stream parser + PCM decoder using `AudioFileStream` + `AudioConverter`.
/// Used both by `ProgressiveAudioStreamProbe` (live throttled HTTP) and `FormatCompatibilityProbe`.
public final class AudioFileStreamDecoderSession: @unchecked Sendable {
    private var streamID: AudioFileStreamID?
    private var converter: AudioConverterRef?
    private var sourceASBD = AudioStreamBasicDescription()
    private var outputASBD = AudioStreamBasicDescription()

    public private(set) var readyToProducePackets = false
    public private(set) var totalPacketsParsed: Int = 0
    public private(set) var totalPCMFramesDecoded: Int = 0
    public private(set) var firstPacketByteOffset: Int64?
    public private(set) var lastParseStatus: OSStatus = noErr
    public private(set) var lastConvertStatus: OSStatus = noErr
    public private(set) var bytesFed: Int64 = 0

    public var onFirstPCMDecoded: ((_ frames: Int, _ bytesFed: Int64) -> Void)?

    public init(fileTypeHint: AudioFileTypeID? = nil) throws {
        let unmanaged = Unmanaged.passUnretained(self).toOpaque()
        var openedStream: AudioFileStreamID?
        let status = AudioFileStreamOpen(
            unmanaged,
            audioFileStreamPropertyListener,
            audioFileStreamPacketsCallback,
            fileTypeHint ?? 0,
            &openedStream
        )
        guard status == noErr, let openedStream else {
            throw StreamingHarnessError.audioFileStreamOpenFailed(status)
        }
        self.streamID = openedStream
    }

    deinit {
        close()
    }

    public func close() {
        if let converter {
            AudioConverterDispose(converter)
            self.converter = nil
        }
        if let streamID {
            AudioFileStreamClose(streamID)
            self.streamID = nil
        }
    }

    @discardableResult
    public func parse(chunk: Data) -> OSStatus {
        guard let streamID, !chunk.isEmpty else { return noErr }
        bytesFed += Int64(chunk.count)
        let status = chunk.withUnsafeBytes { rawBuf -> OSStatus in
            guard let base = rawBuf.baseAddress else { return noErr }
            return AudioFileStreamParseBytes(streamID, UInt32(chunk.count), base, [])
        }
        if status != noErr {
            lastParseStatus = status
        }
        return status
    }

    fileprivate func handleProperty(_ propertyID: AudioFileStreamPropertyID, stream: AudioFileStreamID) {
        if propertyID == kAudioFileStreamProperty_ReadyToProducePackets {
            var asbd = AudioStreamBasicDescription()
            var size = UInt32(MemoryLayout<AudioStreamBasicDescription>.size)
            let asbdStatus = AudioFileStreamGetProperty(stream, kAudioFileStreamProperty_DataFormat, &size, &asbd)
            guard asbdStatus == noErr else {
                lastConvertStatus = asbdStatus
                return
            }
            sourceASBD = asbd
            readyToProducePackets = true

            // Build standard 32-bit float interleaved PCM output format matching source rate & channels.
            let channels = max(1, asbd.mChannelsPerFrame)
            let sampleRate = asbd.mSampleRate > 0 ? asbd.mSampleRate : 44_100
            var dst = AudioStreamBasicDescription(
                mSampleRate: sampleRate,
                mFormatID: kAudioFormatLinearPCM,
                mFormatFlags: kAudioFormatFlagIsFloat | kAudioFormatFlagIsPacked,
                mBytesPerPacket: 4 * channels,
                mFramesPerPacket: 1,
                mBytesPerFrame: 4 * channels,
                mChannelsPerFrame: channels,
                mBitsPerChannel: 32,
                mReserved: 0
            )
            outputASBD = dst

            var newConverter: AudioConverterRef?
            let convStatus = AudioConverterNew(&asbd, &dst, &newConverter)
            guard convStatus == noErr, let newConverter else {
                lastConvertStatus = convStatus
                return
            }

            // Copy magic cookie if present (required for AAC/ALAC/FLAC decoders).
            var cookieSize: UInt32 = 0
            var writable: DarwinBoolean = false
            if AudioFileStreamGetPropertyInfo(stream, kAudioFileStreamProperty_MagicCookieData, &cookieSize, &writable) == noErr,
               cookieSize > 0 {
                var cookie = [UInt8](repeating: 0, count: Int(cookieSize))
                if AudioFileStreamGetProperty(stream, kAudioFileStreamProperty_MagicCookieData, &cookieSize, &cookie) == noErr {
                    _ = AudioConverterSetProperty(
                        newConverter,
                        kAudioConverterDecompressionMagicCookie,
                        cookieSize,
                        cookie
                    )
                }
            }
            self.converter = newConverter
        }
    }

    fileprivate func handlePackets(
        numberBytes: UInt32,
        numberPackets: UInt32,
        inputData: UnsafeRawPointer,
        packetDescriptions: UnsafeMutablePointer<AudioStreamPacketDescription>?
    ) {
        guard numberPackets > 0 else { return }
        if firstPacketByteOffset == nil {
            firstPacketByteOffset = bytesFed
        }
        totalPacketsParsed += Int(numberPackets)

        guard let converter else { return }

        let framesPerPacket = max(Int(sourceASBD.mFramesPerPacket), 1)
        let channels = max(Int(outputASBD.mChannelsPerFrame), 1)

        final class PacketFeedState {
            let inputData: UnsafeRawPointer
            let numberBytes: UInt32
            let numberPackets: UInt32
            let packetDescriptions: UnsafeMutablePointer<AudioStreamPacketDescription>?
            var nextPacketIndex: UInt32 = 0
            var cbrConsumed = false
            var currentPacketDesc = AudioStreamPacketDescription()

            init(
                inputData: UnsafeRawPointer,
                numberBytes: UInt32,
                numberPackets: UInt32,
                packetDescriptions: UnsafeMutablePointer<AudioStreamPacketDescription>?
            ) {
                self.inputData = inputData
                self.numberBytes = numberBytes
                self.numberPackets = numberPackets
                self.packetDescriptions = packetDescriptions
            }
        }

        let feedState = PacketFeedState(
            inputData: inputData,
            numberBytes: numberBytes,
            numberPackets: numberPackets,
            packetDescriptions: packetDescriptions
        )
        let feedPtr = Unmanaged.passUnretained(feedState).toOpaque()

        // Decode in bounded output buffers until all supplied packets are consumed.
        let outFramesCapacity = max(4096, framesPerPacket * 2)
        let outByteSize = outFramesCapacity * channels * MemoryLayout<Float>.size
        var outStorage = [UInt8](repeating: 0, count: outByteSize)

        var decodedThisCallback = 0
        while true {
            var ioOutputFrames = UInt32(outFramesCapacity)
            let status: OSStatus = outStorage.withUnsafeMutableBytes { outRaw in
                var bufferList = AudioBufferList(
                    mNumberBuffers: 1,
                    mBuffers: AudioBuffer(
                        mNumberChannels: UInt32(channels),
                        mDataByteSize: UInt32(outByteSize),
                        mData: outRaw.baseAddress
                    )
                )
                return AudioConverterFillComplexBuffer(
                    converter,
                    { _, ioNumberDataPackets, ioData, outDataPacketDescription, inUserData in
                        guard let inUserData else {
                            ioNumberDataPackets.pointee = 0
                            return noErr
                        }
                        let state = Unmanaged<PacketFeedState>.fromOpaque(inUserData).takeUnretainedValue()
                        if let descs = state.packetDescriptions {
                            guard state.nextPacketIndex < state.numberPackets else {
                                ioNumberDataPackets.pointee = 0
                                return 1 // custom EOF sentinel for this chunk
                            }
                            let idx = Int(state.nextPacketIndex)
                            let desc = descs[idx]
                            state.nextPacketIndex += 1
                            let ptr = state.inputData.advanced(by: Int(desc.mStartOffset))
                            ioData.pointee.mNumberBuffers = 1
                            ioData.pointee.mBuffers.mData = UnsafeMutableRawPointer(mutating: ptr)
                            ioData.pointee.mBuffers.mDataByteSize = desc.mDataByteSize
                            ioNumberDataPackets.pointee = 1
                            if let outDescPtr = outDataPacketDescription {
                                state.currentPacketDesc = AudioStreamPacketDescription(
                                    mStartOffset: 0,
                                    mVariableFramesInPacket: desc.mVariableFramesInPacket,
                                    mDataByteSize: desc.mDataByteSize
                                )
                                withUnsafeMutablePointer(to: &state.currentPacketDesc) { p in
                                    outDescPtr.pointee = p
                                }
                            }
                            return noErr
                        } else {
                            guard !state.cbrConsumed else {
                                ioNumberDataPackets.pointee = 0
                                return 1
                            }
                            state.cbrConsumed = true
                            ioData.pointee.mNumberBuffers = 1
                            ioData.pointee.mBuffers.mData = UnsafeMutableRawPointer(mutating: state.inputData)
                            ioData.pointee.mBuffers.mDataByteSize = state.numberBytes
                            ioNumberDataPackets.pointee = state.numberPackets
                            return noErr
                        }
                    },
                    feedPtr,
                    &ioOutputFrames,
                    &bufferList,
                    nil
                )
            }

            if ioOutputFrames > 0 {
                decodedThisCallback += Int(ioOutputFrames)
            }
            if status == 1 {
                // Chunk packets exhausted cleanly.
                break
            } else if status != noErr {
                lastConvertStatus = status
                break
            } else if ioOutputFrames == 0 {
                break
            }
        }

        if decodedThisCallback > 0 {
            let wasZero = totalPCMFramesDecoded == 0
            totalPCMFramesDecoded += decodedThisCallback
            if wasZero {
                onFirstPCMDecoded?(decodedThisCallback, bytesFed)
            }
        }
    }
}

private func audioFileStreamPropertyListener(
    _ clientData: UnsafeMutableRawPointer,
    _ streamID: AudioFileStreamID,
    _ propertyID: AudioFileStreamPropertyID,
    _ ioFlags: UnsafeMutablePointer<AudioFileStreamPropertyFlags>
) {
    let session = Unmanaged<AudioFileStreamDecoderSession>.fromOpaque(clientData).takeUnretainedValue()
    session.handleProperty(propertyID, stream: streamID)
}

private func audioFileStreamPacketsCallback(
    _ clientData: UnsafeMutableRawPointer,
    _ numberBytes: UInt32,
    _ numberPackets: UInt32,
    _ inputData: UnsafeRawPointer,
    _ packetDescriptions: UnsafeMutablePointer<AudioStreamPacketDescription>?
) {
    let session = Unmanaged<AudioFileStreamDecoderSession>.fromOpaque(clientData).takeUnretainedValue()
    session.handlePackets(
        numberBytes: numberBytes,
        numberPackets: numberPackets,
        inputData: inputData,
        packetDescriptions: packetDescriptions
    )
}

/// Progressive streaming startup probe using URLSession incremental chunks + AudioFileStream + AudioConverter.
public struct ProgressiveAudioStreamProbe: StreamingPlaybackTarget, Sendable {
    public let name: String
    public let scope: MeasurementScope

    public init(
        name: String = "ReferenceProgressiveAudioFileStream",
        scope: MeasurementScope = .offlineReferenceHarness
    ) {
        self.name = name
        self.scope = scope
    }

    public func measureStartup(
        url: URL,
        fileTypeHint: AudioFileTypeID?,
        serverBytesSent: @escaping @Sendable () -> Int64
    ) async throws -> StreamingFirstAudioEvent {
        let clock = ContinuousClock()
        let startInstant = clock.now
        let decoder = try AudioFileStreamDecoderSession(fileTypeHint: fileTypeHint)
        let delegate = ProgressiveURLSessionDelegate(
            decoder: decoder,
            clock: clock,
            startInstant: startInstant,
            serverBytesSent: serverBytesSent
        )

        let config = URLSessionConfiguration.ephemeral
        config.urlCache = nil
        config.requestCachePolicy = .reloadIgnoringLocalCacheData
        let session = URLSession(configuration: config, delegate: delegate, delegateQueue: nil)
        defer {
            session.invalidateAndCancel()
            decoder.close()
        }

        return try await delegate.run(url: url, session: session)
    }
}

private final class ProgressiveURLSessionDelegate: NSObject, URLSessionDataDelegate, @unchecked Sendable {
    private let lock = NSLock()
    private let decoder: AudioFileStreamDecoderSession
    private let clock: ContinuousClock
    private let startInstant: ContinuousClock.Instant
    private let serverBytesSent: @Sendable () -> Int64

    private var firstByteInstant: ContinuousClock.Instant?
    private var firstPCMInstant: ContinuousClock.Instant?
    private var bytesReceived: Int64 = 0
    private var bytesReceivedAtFirstPCM: Int64 = 0
    private var serverBytesSentAtFirstPCM: Int64 = 0
    private var decodedFramesAtStartup: Int = 0
    private var parseError: String?
    private var continuation: CheckedContinuation<StreamingFirstAudioEvent, Error>?

    init(
        decoder: AudioFileStreamDecoderSession,
        clock: ContinuousClock,
        startInstant: ContinuousClock.Instant,
        serverBytesSent: @escaping @Sendable () -> Int64
    ) {
        self.decoder = decoder
        self.clock = clock
        self.startInstant = startInstant
        self.serverBytesSent = serverBytesSent
        super.init()

        decoder.onFirstPCMDecoded = { [weak self] frames, bytesFed in
            guard let self else { return }
            let now = self.clock.now
            let serverSent = self.serverBytesSent()
            self.lock.lock()
            if self.firstPCMInstant == nil {
                self.firstPCMInstant = now
                self.bytesReceivedAtFirstPCM = bytesFed
                self.serverBytesSentAtFirstPCM = serverSent
                self.decodedFramesAtStartup = frames
            }
            self.lock.unlock()
        }
    }

    func run(url: URL, session: URLSession) async throws -> StreamingFirstAudioEvent {
        try await withCheckedThrowingContinuation { cont in
            lock.withLock {
                self.continuation = cont
            }
            let task = session.dataTask(with: url)
            task.resume()
        }
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        let now = clock.now
        lock.lock()
        if firstByteInstant == nil {
            firstByteInstant = now
        }
        bytesReceived += Int64(data.count)
        let alreadyFailed = parseError != nil
        lock.unlock()

        if !alreadyFailed {
            let status = decoder.parse(chunk: data)
            if status != noErr {
                lock.lock()
                if parseError == nil {
                    parseError = "AudioFileStreamParseBytes error: \(formatOSStatus(status))"
                }
                lock.unlock()
            }
        }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        let endInstant = clock.now
        lock.lock()
        let cont = continuation
        continuation = nil
        let ttfbMS = firstByteInstant.map { durationMS(from: startInstant, to: $0) } ?? durationMS(from: startInstant, to: endInstant)
        let totalMS = durationMS(from: startInstant, to: endInstant)
        let firstPCMMS = firstPCMInstant.map { durationMS(from: startInstant, to: $0) } ?? totalMS
        let bytesAtPCM = firstPCMInstant != nil ? bytesReceivedAtFirstPCM : bytesReceived
        let serverAtPCM = firstPCMInstant != nil ? serverBytesSentAtFirstPCM : serverBytesSent()
        let startupFrames = decodedFramesAtStartup
        let totalBytes = bytesReceived
        let capturedError: String? = error?.localizedDescription
            ?? parseError
            ?? (firstPCMInstant == nil ? "No PCM frames decoded (convertStatus=\(formatOSStatus(decoder.lastConvertStatus)), ready=\(decoder.readyToProducePackets))" : nil)
        lock.unlock()

        let event = StreamingFirstAudioEvent(
            timeToFirstByteMilliseconds: ttfbMS,
            timeToFirstPCMFrameMilliseconds: firstPCMMS,
            bytesReceivedAtFirstPCM: bytesAtPCM,
            serverBytesSentAtFirstPCM: serverAtPCM,
            decodedPCMFramesAtStartup: startupFrames,
            totalDownloadMilliseconds: totalMS,
            totalBytesReceived: totalBytes,
            errorDescription: capturedError
        )
        cont?.resume(returning: event)
    }
}

/// Negative control probe that buffers the entire HTTP download before decoding a single PCM frame.
public struct DownloadFirstBaselineProbe: StreamingPlaybackTarget, Sendable {
    public let name: String
    public let scope: MeasurementScope

    public init(
        name: String = "NegativeControlDownloadFirst",
        scope: MeasurementScope = .offlineReferenceHarness
    ) {
        self.name = name
        self.scope = scope
    }

    public func measureStartup(
        url: URL,
        fileTypeHint: AudioFileTypeID?,
        serverBytesSent: @escaping @Sendable () -> Int64
    ) async throws -> StreamingFirstAudioEvent {
        let clock = ContinuousClock()
        let startInstant = clock.now

        let config = URLSessionConfiguration.ephemeral
        config.urlCache = nil
        let session = URLSession(configuration: config)
        defer { session.invalidateAndCancel() }

        let (data, _) = try await session.data(from: url)
        let downloadDoneInstant = clock.now
        let sentAtDone = serverBytesSent()

        let decoder = try AudioFileStreamDecoderSession(fileTypeHint: fileTypeHint)
        defer { decoder.close() }
        let parseStatus = decoder.parse(chunk: data)
        let decodedInstant = clock.now

        let totalDownloadMS = durationMS(from: startInstant, to: downloadDoneInstant)
        let firstPCMMS = durationMS(from: startInstant, to: decodedInstant)
        let err: String? = parseStatus != noErr
            ? "AudioFileStreamParseBytes error: \(formatOSStatus(parseStatus))"
            : (decoder.totalPCMFramesDecoded == 0 ? "No PCM decoded after full download" : nil)

        return StreamingFirstAudioEvent(
            timeToFirstByteMilliseconds: nil,
            timeToFirstPCMFrameMilliseconds: firstPCMMS,
            bytesReceivedAtFirstPCM: Int64(data.count),
            serverBytesSentAtFirstPCM: sentAtDone,
            decodedPCMFramesAtStartup: decoder.totalPCMFramesDecoded,
            totalDownloadMilliseconds: totalDownloadMS,
            totalBytesReceived: Int64(data.count),
            errorDescription: err
        )
    }
}

public enum StreamingStartupHarness {
    public static func run(
        label: String,
        payloadData: Data,
        fileTypeHint: AudioFileTypeID?,
        config: ThrottledStreamConfig = ThrottledStreamConfig(),
        target: any StreamingPlaybackTarget = ProgressiveAudioStreamProbe()
    ) async throws -> StreamingStartupMeasurement {
        let server = ThrottledHTTPMediaServer()
        try await server.start()
        defer { server.stop() }

        let streamID = UUID().uuidString.lowercased()
        let url = try server.register(id: streamID, data: payloadData, config: config)

        let event = try await target.measureStartup(url: url, fileTypeHint: fileTypeHint) {
            server.bytesSent(for: streamID)
        }

        let totalBytes = Int64(payloadData.count)
        let percent = totalBytes > 0 ? (Double(event.bytesReceivedAtFirstPCM) / Double(totalBytes)) * 100.0 : 100.0
        let headroom = event.totalDownloadMilliseconds - event.timeToFirstPCMFrameMilliseconds

        // Require actual decoded PCM, meaningfully less than 100% of bytes received (and server not yet finished),
        // and measurable wall-clock startup before full download completion.
        let startedBeforeAll = event.errorDescription == nil
            && event.decodedPCMFramesAtStartup > 0
            && event.bytesReceivedAtFirstPCM < totalBytes
            && percent < 90.0
            && headroom > 50.0

        return StreamingStartupMeasurement(
            label: label,
            probeName: target.name,
            scope: target.scope,
            totalBytes: totalBytes,
            initialBurstBytes: config.initialBurstBytes,
            chunkSizeBytes: config.chunkSizeBytes,
            chunkIntervalMilliseconds: config.chunkIntervalMilliseconds,
            timeToFirstByteMilliseconds: event.timeToFirstByteMilliseconds,
            timeToFirstPCMFrameMilliseconds: event.timeToFirstPCMFrameMilliseconds,
            totalDownloadMilliseconds: event.totalDownloadMilliseconds,
            bytesReceivedAtFirstPCM: event.bytesReceivedAtFirstPCM,
            serverBytesSentAtFirstPCM: event.serverBytesSentAtFirstPCM,
            percentBytesAtFirstPCM: percent,
            decodedPCMFramesAtStartup: event.decodedPCMFramesAtStartup,
            startupHeadroomMilliseconds: headroom,
            startedBeforeAllBytesArrived: startedBeforeAll,
            errorDescription: event.errorDescription
        )
    }
}

private func durationMS(from start: ContinuousClock.Instant, to end: ContinuousClock.Instant) -> Double {
    let d = start.duration(to: end)
    return Double(d.components.seconds) * 1000.0 + Double(d.components.attoseconds) / 1e15
}
