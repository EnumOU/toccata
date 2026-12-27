import Foundation
import ImageIO

public enum ArtworkResponse {
    /// Requests ask for at most 600 pixels. Leave room for lossless artwork,
    /// but do not buffer an original-size response from a misconfigured server.
    static let maxBytes = 8 * 1024 * 1024

    public static func read(_ request: URLRequest, using transport: any HTTPTransport) async throws -> (Data, HTTPURLResponse) {
        try Task.checkCancellation()
        var request = request
        request.timeoutInterval = min(request.timeoutInterval, 15)
        let stream = try await transport.artworkStream(for: request)
        let response = stream.response
        guard (200...299).contains(response.statusCode) else { return (Data(), response) }
        guard response.expectedContentLength <= maxBytes else { throw URLError(.dataLengthExceedsMaximum) }
        var data = Data()
        for try await chunk in stream.chunks {
            try Task.checkCancellation()
            guard chunk.count <= maxBytes - data.count else { throw URLError(.dataLengthExceedsMaximum) }
            data.append(chunk)
        }
        try Task.checkCancellation()
        return (data, response)
    }

    public static func thumbnail(_ data: Data, pixelSize: Int) -> CGImage? {
        guard !Task.isCancelled,
              let source = CGImageSourceCreateWithData(data as CFData, nil) else { return nil }
        return CGImageSourceCreateThumbnailAtIndex(source, 0, [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceShouldCacheImmediately: true,
            kCGImageSourceThumbnailMaxPixelSize: pixelSize
        ] as CFDictionary)
    }
}
