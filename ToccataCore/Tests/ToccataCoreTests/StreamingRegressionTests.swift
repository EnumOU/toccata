import Foundation
import Testing
@testable import ToccataCore

struct StreamingRegressionTests {
    @Test("A slow decoder receives every byte in order")
    func slowConsumer() async throws {
        let server = ThrottledHTTPMediaServer()
        try await server.start()
        defer { server.stop() }
        var original = Data()
        for value in 0..<160 {
            original.append(Data(repeating: UInt8(value), count: 16_384))
        }
        let url = try server.register(
            id: "backpressure", data: original,
            config: .init(initialBurstBytes: 16_384, chunkSizeBytes: 16_384, chunkIntervalMilliseconds: 2)
        )
        let client = URLSessionHTTPTransport()
        let stream = try await client.stream(for: URLRequest(url: url))
        // Let more than 64 network callbacks queue up before a decoder starts consuming them.
        try await Task.sleep(for: .milliseconds(650))
        var received = Data()
        for try await chunk in stream.chunks {
            received.append(chunk)
        }
        #expect(received.count == original.count)
        #expect(received.elementsEqual(original))
    }

    @Test("Jellyfin's comma-separated demuxer aliases describe direct M4A", arguments: ["aac", "alac"])
    func m4aAliases(codec: String) throws {
        let request = AudioStreamRequest(
            url: try #require(URL(string: "https://example.invalid/audio")),
            requestedMode: .directStream, negotiatedMethod: .directStream,
            sourceContainer: "mov,mp4,m4a,3gp,3g2,mj2", sourceCodec: codec
        )
        let report = DeliveryVerifier.buildReport(
            request: request, httpStatusCode: 200, contentType: "audio/mp4",
            contentLength: 1_000_000, supportsByteRanges: true,
            decodedFormat: AudioFormatSummary(
                formatID: codec, sampleRate: 44_100, channelCount: 2,
                bitsPerChannel: 0, isInterleaved: false
            ),
            bytesReceivedBeforeFirstRender: 16_384, peakBufferedBytes: 32_768, outputRoute: "Default"
        )
        #expect(report.verified)
        #expect(report.actualMethod == .directStream)
    }
}
