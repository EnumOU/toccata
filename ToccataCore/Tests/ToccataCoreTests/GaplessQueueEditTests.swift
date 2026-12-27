import AVFAudio
import Foundation
import Testing
@testable import ToccataCore

/// The decoder can be on the next song before its first sample reaches the listener.
struct GaplessQueueEditTests {
    private let first = AudioFixtures.tracks[0]
    private let second = AudioFixtures.tracks[1]

    #if os(macOS)
    private static var hasLiveOutput: Bool {
        withExtendedLifetime(AVAudioEngine()) { engine in
            engine.outputNode.outputFormat(forBus: 0).channelCount > 0
        }
    }

    private func waitFor(_ engine: AudioPlaybackEngine, _ predicate: (PlaybackEngineSnapshot) -> Bool,
                         sourceLocation: SourceLocation = #_sourceLocation) async throws {
        for _ in 0..<500 {
            if predicate(engine.currentSnapshot()) { return }
            try await Task.sleep(for: .milliseconds(20))
        }
        let snapshot = engine.currentSnapshot()
        try #require(predicate(snapshot), "Last snapshot: \(snapshot)", sourceLocation: sourceLocation)
    }

    @Test(.enabled(if: Self.hasLiveOutput, "Requires an audio output for the live render clock"))
    func outputChangePreservesPlaybackPosition() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let url = try AudioFixtures.materialize(first, in: directory)
        let engine = AudioPlaybackEngine()
        defer { engine.stop() }
        engine.setVolume(0)
        let output = try #require(Mirror(reflecting: engine).descendant("engine") as? AVAudioEngine)
        engine.loadAndPlay(trackID: first.id,
                           source: .localFile(url: url, title: first.title, expectedDuration: first.duration),
                           startPosition: 0.75)
        try await waitFor(engine) { $0.state == .playing && $0.position > 1.5 }
        let before = engine.currentSnapshot().position

        // AVAudioEngine stops before notifying observers of the hardware change.
        output.stop()
        NotificationCenter.default.post(name: .AVAudioEngineConfigurationChange, object: output)
        let anchor = engine.currentSnapshot().position
        #expect(abs(anchor - before) < 0.25)
        try await waitFor(engine) { $0.state == .playing && $0.position > anchor + 0.1 }

        engine.pause()
        let paused = engine.currentSnapshot().position
        output.stop()
        NotificationCenter.default.post(name: .AVAudioEngineConfigurationChange, object: output)
        #expect(engine.currentSnapshot().state == .paused)
        #expect(engine.currentSnapshot().position == paused)
        engine.play()
        try await waitFor(engine) { $0.state == .ended }
    }

    @Test(.enabled(if: Self.hasLiveOutput, "Requires an audio output for the live render clock"))
    func resumeAfterPausedSeekToEnd() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let url = try AudioFixtures.materialize(first, in: directory)
        let source = AudioTrackSource.localFile(url: url, title: first.title, expectedDuration: first.duration)
        let engine = AudioPlaybackEngine()
        defer { engine.stop() }
        engine.setVolume(0)
        engine.loadAndPlay(trackID: first.id, source: source, autoplay: false)
        try await waitFor(engine) { $0.state == .paused }
        engine.seek(to: first.duration)
        try await Task.sleep(for: .milliseconds(150))
        #expect(engine.currentSnapshot().state == .paused)
        engine.play()
        try await waitFor(engine) { $0.state == .ended }
    }

    @Test(.enabled(if: Self.hasLiveOutput, "Requires an audio output for the live render clock"))
    func pauseAndQueueEndHaltLiveOutputUntilReplay() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let url = try AudioFixtures.materialize(first, in: directory)
        let source = AudioTrackSource.localFile(url: url, title: first.title, expectedDuration: first.duration)
        let engine = AudioPlaybackEngine()
        defer { engine.stop() }
        engine.setVolume(0)

        engine.loadAndPlay(trackID: first.id, source: source, autoplay: false)
        try await waitFor(engine) { $0.state == .paused }
        #expect(!engine.isOutputRunning)
        engine.play()
        try await waitFor(engine) { $0.position > 0.1 }
        engine.pause()
        let paused = engine.currentSnapshot().position
        #expect(!engine.isOutputRunning)
        try await Task.sleep(for: .milliseconds(100))
        #expect(engine.currentSnapshot().position == paused)
        engine.play()
        try await waitFor(engine) { $0.state == .playing && $0.position > paused }
        #expect(engine.isOutputRunning)
        try await waitFor(engine) { $0.state == .ended }
        #expect(!engine.isOutputRunning)

        engine.loadAndPlay(trackID: first.id, source: source)
        try await waitFor(engine) { $0.state == .playing && $0.position > 0 }
        #expect(engine.isOutputRunning)
        engine.stop()
        #expect(!engine.isOutputRunning)
    }

    #endif

    private struct ControlledStream: HTTPTransport {
        let body = AsyncThrowingStream<Data, Error>.makeStream()
        var rangeLength: Int?

        func data(for request: URLRequest) async throws -> (Data, HTTPURLResponse) {
            throw URLError(.unsupportedURL)
        }

        func stream(for request: URLRequest) async throws -> HTTPResponseChunkStream {
            var headers = ["Content-Type": "audio/wav"]
            if let rangeLength {
                headers["Accept-Ranges"] = "bytes"
                headers["Content-Length"] = String(rangeLength)
            }
            let response = HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil,
                                           headerFields: headers)!
            return HTTPResponseChunkStream(response: response, chunks: body.stream)
        }
    }

    private var streamSource: AudioTrackSource {
        let request = AudioStreamRequest(url: URL(string: "https://example.invalid/current.wav")!,
                                         expectedDuration: first.duration, requestedMode: .directStream,
                                         negotiatedMethod: .directStream, sourceContainer: "wav", sourceCodec: "pcm")
        return .httpStream(request, title: first.title)
    }

    @Test func unsupportedSeekPreservesBufferedSuccessor() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let transport = ControlledStream()
        let wav = try Data(contentsOf: AudioFixtures.materialize(first, in: directory))
        transport.body.continuation.yield(wav)
        transport.body.continuation.finish()
        let next = try AudioFixtures.materialize(second, in: directory)
        let engine = AudioPlaybackEngine(transport: transport)
        defer { engine.stop() }
        try engine.enableOfflineRendering()
        try await engine.loadForOfflineRendering(
            trackID: first.id, source: streamSource, nextTrackID: second.id,
            nextSource: .localFile(url: next, title: second.title, expectedDuration: second.duration)
        )

        // The stream has neither byte ranges nor a seek URL. The next decoder
        // is already supplying audio, but the first track is still audible.
        _ = try render(engine, frames: first.frameCount - 512)
        let before = engine.currentSnapshot()
        try #require(before.trackID == first.id)
        engine.seek(to: 1)
        #expect(engine.currentSnapshot().position == before.position)

        // Render past the preloaded buffers so the next decoder must read again.
        let actual = try render(engine, frames: 512 + 32_768)
        let expected = try AudioFixtures.referenceSamples(for: second, channel: 0, frameRange: 0..<32_768)
        let error = zip(actual.dropFirst(512), expected).map { abs($0 - $1) }.max() ?? 1
        #expect(error < 0.002)
        #expect(engine.currentSnapshot().trackID == second.id)
    }

    #if os(macOS)
    @Test(.enabled(if: Self.hasLiveOutput, "Requires an audio output for the live render clock"))
    func routeChangeReschedulesNonSeekableAudio() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let wav = try Data(contentsOf: AudioFixtures.materialize(first, in: directory))
        let transport = ControlledStream()
        transport.body.continuation.yield(wav)
        transport.body.continuation.finish()
        let engine = AudioPlaybackEngine(transport: transport)
        defer { engine.stop() }
        engine.setVolume(0)
        let output = try #require(Mirror(reflecting: engine).descendant("engine") as? AVAudioEngine)
        engine.loadAndPlay(trackID: first.id, source: streamSource)
        try await waitFor(engine) { $0.state == .playing && $0.position > 0.3 }
        output.stop()
        NotificationCenter.default.post(name: .AVAudioEngineConfigurationChange, object: output)
        try await waitFor(engine) { $0.state == .ended }
        #expect(engine.currentSnapshot().position == first.duration)
    }

    @Test(.enabled(if: Self.hasLiveOutput, "Requires an audio output for the live render clock"))
    func skippingDuringBlockedRangeReadStartsNewTrackPromptly() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let wav = try Data(contentsOf: AudioFixtures.materialize(first, in: directory))
        let next = try AudioFixtures.materialize(second, in: directory)
        let transport = ControlledStream(rangeLength: wav.count)
        let engine = AudioPlaybackEngine(transport: transport)
        defer {
            transport.body.continuation.finish()
            engine.stop()
        }
        engine.setVolume(0)
        transport.body.continuation.yield(wav.prefix(192 * 1024))
        engine.loadAndPlay(trackID: first.id, source: streamSource)
        try await waitFor(engine) { $0.state == .playing && $0.position > 0.1 }

        // The range reader is waiting for the rest of the response. A skip
        // should interrupt the read before its two-second fallback timeout.
        let start = ContinuousClock.now
        engine.loadAndPlay(trackID: second.id, source: .localFile(url: next, title: second.title,
                                                                 expectedDuration: second.duration))
        try await waitFor(engine) { $0.trackID == second.id && $0.position > 0 }
        #expect(start.duration(to: .now) < .seconds(1))
    }

    @Test(.enabled(if: Self.hasLiveOutput, "Requires an audio output for the live render clock"))
    func interruptedStreamPlaysQueuedFramesBeforeReportingFailure() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let wav = try Data(contentsOf: AudioFixtures.materialize(first, in: directory))
        let transport = ControlledStream()
        let engine = AudioPlaybackEngine(transport: transport)
        defer { engine.stop() }
        engine.setVolume(0)
        let frames = 65_536
        transport.body.continuation.yield(wav.prefix(44 + 4 * frames))
        transport.body.continuation.finish(throwing: URLError(.networkConnectionLost))
        engine.loadAndPlay(trackID: first.id, source: streamSource)
        try await waitFor(engine) { $0.state == .playing && $0.position > 1 }
        try await waitFor(engine) { $0.state == .failed }
        let failed = engine.currentSnapshot()
        #expect(failed.trackID == first.id)
        #expect(failed.position == Double(frames) / first.sampleRate)
        #expect(failed.failure?.resumePosition == failed.position)
    }

    @Test(.enabled(if: Self.hasLiveOutput, "Requires an audio output for the live render clock"))
    func stalledStreamHoldsItsPositionAndResumesFromBufferedAudio() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let wav = try Data(contentsOf: AudioFixtures.materialize(first, in: directory))
        let transport = ControlledStream()
        let engine = AudioPlaybackEngine(transport: transport)
        defer {
            transport.body.continuation.finish()
            engine.stop()
        }
        engine.setVolume(0)
        // Deliver less than half a second, then just over one second in total.
        let firstBurst = 44 + 4 * 12_288
        let stalledAt = 44 + 4 * 49_152
        transport.body.continuation.yield(wav.prefix(firstBurst))
        engine.loadAndPlay(trackID: first.id, source: streamSource)
        try await waitFor(engine) { $0.deliveryReport != nil }
        try await Task.sleep(for: .milliseconds(100))
        #expect(engine.currentSnapshot().state == .loading)
        #expect(engine.currentSnapshot().position == 0)
        transport.body.continuation.yield(wav[firstBurst..<stalledAt])
        try await waitFor(engine) { $0.state == .playing && $0.position > 0 }
        try await waitFor(engine) { $0.state == .loading && $0.position > 0.9 }
        let stalled = engine.currentSnapshot()
        #expect(stalled.trackID == first.id)
        #expect(stalled.position <= 49_152 / first.sampleRate)
        try await Task.sleep(for: .milliseconds(300))
        #expect(engine.currentSnapshot().position == stalled.position)

        transport.body.continuation.yield(wav[stalledAt...])
        transport.body.continuation.finish()
        try await waitFor(engine) { $0.state == .playing && $0.position > stalled.position }
        #expect(engine.currentSnapshot().position < stalled.position + 0.25)
        try await waitFor(engine) { $0.state == .ended }
        #expect(engine.currentSnapshot().position == first.duration)
    }
    #endif

    private func render(_ engine: AudioPlaybackEngine, frames: Int64) throws -> [Float] {
        var samples = [Float]()
        while samples.count < frames {
            let buffer = try engine.renderOffline(frames: AVAudioFrameCount(min(frames - Int64(samples.count), 4096)))
            try #require(buffer.frameLength > 0)
            let channel = try #require(buffer.floatChannelData?[0])
            samples.append(contentsOf: UnsafeBufferPointer(start: channel, count: Int(buffer.frameLength)))
        }
        return samples
    }

    private func prepare(at directory: URL, normalize: Bool = false) async throws -> AudioPlaybackEngine {
        func source(_ fixture: AudioFixture) throws -> AudioTrackSource {
            .localFile(url: try AudioFixtures.materialize(fixture, in: directory),
                       title: fixture.title, expectedDuration: fixture.duration)
        }
        let engine = AudioPlaybackEngine()
        try engine.enableOfflineRendering()
        engine.setEqualizer(.init(), normalizeTracks: normalize)
        try await engine.loadForOfflineRendering(trackID: first.id, source: source(first),
                                                 nextTrackID: second.id, nextSource: source(second),
                                                 normalizationGainDB: -6, nextNormalizationGainDB: 3)
        // Leave 512 frames audible. Rendering ahead has already scheduled the second recording.
        _ = try render(engine, frames: first.frameCount - 512)
        try #require(engine.currentSnapshot().trackID == first.id)
        return engine
    }

    @Test func normalizationChangesOnTheFirstFrameOfTheNextSong() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let engine = try await prepare(at: directory, normalize: true)
        defer { engine.stop() }
        #expect(engine.currentSnapshot().equalizer.gainDB == -6)
        let actual = try render(engine, frames: 1024)
        let tail = try AudioFixtures.referenceSamples(for: first, channel: 0,
                                                      frameRange: (first.frameCount - 512)..<first.frameCount)
        let head = try AudioFixtures.referenceSamples(for: second, channel: 0, frameRange: 0..<512)
        let expected = tail.map { $0 * pow(10, -6.0 / 20) } + head.map { $0 * pow(10, 3.0 / 20) }
        let error = zip(actual, expected).map { abs($0 - $1) }.max() ?? 1
        #expect(error < 0.002)
        #expect(engine.currentSnapshot().equalizer.gainDB == 3)
    }

    @Test func queuedPauseUpdateIsObsoleteImmediatelyAfterSeekingInTheSameEntry() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let engine = try await prepare(at: directory)
        defer { engine.stop() }
        let updates = engine.events()
        engine.pause()
        engine.seek(to: 1.375)
        // Consume both events only after the seek, as when a user pauses and
        // immediately scrubs before the UI can drain the engine's event stream.
        let pair = try await snapshots(from: updates, count: 2)
        let pause = pair[0], seek = pair[1]
        #expect(pause.trackID == seek.trackID)
        #expect(pause.state == .paused && seek.state == .paused)
        #expect(!engine.isCurrent(pause))
        #expect(engine.isCurrent(seek))
        #expect(seek.position == 1.375)
    }

    private func snapshots(from stream: AsyncStream<AudioEngineEvent>, count: Int) async throws -> [PlaybackEngineSnapshot] {
        let read = Task {
            var snapshots: [PlaybackEngineSnapshot] = []
            for await event in stream {
                if case .snapshot(let snapshot) = event { snapshots.append(snapshot) }
                if snapshots.count == count { break }
            }
            return snapshots
        }
        let timer = Task {
            try await Task.sleep(for: .seconds(3))
            read.cancel()
        }
        defer { timer.cancel() }
        let received = await read.value
        try #require(received.count == count)
        return received
    }

    private func waitForSeek(_ stream: AsyncStream<AudioEngineEvent>) async throws {
        let update = try await snapshots(from: stream, count: 1)
        try #require(update[0].state == .playing)
    }

    private actor StalledNextTrack: HTTPTransport {
        private(set) var started = false
        private(set) var cancelled = false

        func data(for request: URLRequest) async throws -> (Data, HTTPURLResponse) {
            throw URLError(.unsupportedURL)
        }

        func stream(for request: URLRequest) async throws -> HTTPResponseChunkStream {
            started = true
            defer { cancelled = Task.isCancelled }
            try await Task.sleep(for: .seconds(10))
            throw URLError(.timedOut)
        }
    }

    #if os(macOS)
    @Test(.enabled(if: Self.hasLiveOutput, "Requires an audio output for the live render clock"))
    func earlyOpenCanBeReplacedWithoutCuttingOffTheCurrentTrack() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let current = AudioFixtures.continuousOriginal
        let file = try AudioFixtures.materialize(current, in: directory)
        let replacement = try AudioFixtures.materialize(second, in: directory)
        let transport = StalledNextTrack()
        let engine = AudioPlaybackEngine(transport: transport)
        defer { engine.stop() }
        engine.setVolume(0)
        // The eight-second track cannot reach EOF inside the four-second scheduling window.
        engine.loadAndPlay(trackID: current.id, source: .localFile(url: file, title: current.title,
                                                                  expectedDuration: current.duration), autoplay: false)
        try await waitFor(engine) { $0.state == .paused }
        engine.setNextTrack(id: "slow", source: streamSource)
        for _ in 0..<200 {
            if await transport.started { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        try #require(await transport.started)
        engine.setNextTrack(id: second.id, source: .localFile(url: replacement, title: second.title,
                                                             expectedDuration: second.duration))
        engine.play()
        try await waitFor(engine) { $0.trackID == current.id && $0.position > 7.5 }
        #expect(await transport.cancelled)
        try await waitFor(engine) { $0.trackID == second.id && $0.position > 0 }
    }
    #endif

    @Test func removingStalledSuccessorDoesNotBlockCurrentSeek() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let transport = StalledNextTrack()
        let engine = AudioPlaybackEngine(transport: transport)
        defer { engine.stop() }
        // Exercise the live scheduler without sending samples to an output device.
        try engine.enableOfflineRendering()
        let request = AudioStreamRequest(url: URL(string: "https://example.invalid/next")!,
                                         requestedMode: .directStream, negotiatedMethod: .directStream)
        let file = try AudioFixtures.materialize(first, in: directory)
        engine.setNextTrack(id: second.id, source: .httpStream(request, title: second.title))
        engine.loadAndPlay(trackID: first.id, source: .localFile(url: file, title: first.title,
                                                                expectedDuration: first.duration),
                           startPosition: first.duration - 0.3)
        for _ in 0..<300 {
            if await transport.started { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        try #require(await transport.started)
        engine.setNextTrack(id: nil, source: nil)
        let events = engine.events()
        engine.seek(to: 1.375)
        try await waitForSeek(events)
        #expect(engine.currentSnapshot().position == 1.375)
        for _ in 0..<300 {
            if await transport.cancelled { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(await transport.cancelled)
    }

    @Test func seekDuringLookaheadPlaysTheAudibleSongThenItsSuccessor() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let engine = try await prepare(at: directory)
        defer { engine.stop() }
        let events = engine.events()
        engine.seek(to: 3.5)
        try await waitForSeek(events)
        let start = Int64(3.5 * first.sampleRate)
        let actual = try render(engine, frames: first.frameCount - start + 2048)
        let expected = try AudioFixtures.referenceSamples(for: first, channel: 0, frameRange: start..<first.frameCount)
            + AudioFixtures.referenceSamples(for: second, channel: 0, frameRange: 0..<2048)
        let error = zip(actual, expected).map { abs($0 - $1) }.max() ?? 1
        #expect(error < 0.002)
        #expect(engine.currentSnapshot().trackID == second.id)
        #expect(abs(engine.currentSnapshot().position - 2048 / first.sampleRate) < 0.0001)
    }

    @Test func clearingAlreadyBufferedNextTrackFinishesTheCurrentSong() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let engine = try await prepare(at: directory)
        defer { engine.stop() }
        let events = engine.events()
        engine.setNextTrack(id: nil, source: nil)
        try await waitForSeek(events)
        let actual = try render(engine, frames: 1024)
        let expected = try AudioFixtures.referenceSamples(for: first, channel: 0,
                                                          frameRange: (first.frameCount - 512)..<first.frameCount)
        let error = zip(actual, expected).map { abs($0 - $1) }.max() ?? 1
        #expect(error < 0.002)
        #expect(actual.suffix(512).allSatisfy { abs($0) < 0.00001 })
        #expect(engine.currentSnapshot().state == .ended)
        #expect(engine.currentSnapshot().trackID == first.id)
    }
}
