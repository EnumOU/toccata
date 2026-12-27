import AudioToolbox
import Foundation

/// AAC-LC in ADTS has no edit list. Some encoders preserve the original
/// timeline in an ID3 iTunSMPB comment or text frame ahead of the first packet.
struct ADTSGaplessInfo: Sendable, Equatable {
    enum Origin: String, Sendable {
        case tag = "iTunSMPB"
        case transcode = "FFmpeg AAC and the original track duration"
    }

    let origin: Origin
    let priming: Int64
    let validFrames: Int64
    let remainder: Int64
    var packetCount: Int64 { (priming + validFrames + remainder) / 1024 }

    var note: String {
        "AAC timing from \(origin.rawValue) (\(priming) priming and \(remainder) remainder frames)."
    }

    // Keep metadata probing bounded, even with a corrupt or artwork-heavy tag.
    static let maxPrefixSize = 128 * 1024

    static func read(decodedFrames: Int64?, prefix: (Int) -> Data?) -> Self? {
        guard let header = prefix(10), header.count == 10, header.starts(with: "ID3".utf8) else { return nil }
        var tagSize: UInt32 = 0
        var size = UInt32(MemoryLayout<UInt32>.size)
        let status = header.withUnsafeBytes {
            AudioFormatGetProperty(kAudioFormatProperty_ID3TagSize, 10, $0.baseAddress, &size, &tagSize)
        }
        let end = Int(tagSize)
        guard status == noErr, end >= 10, end + 7 <= maxPrefixSize,
              let data = prefix(end + 7), data.count == end + 7 else { return nil }
        // Check the ADTS sync word, layer, AAC-LC profile and single raw data block.
        // This excludes AAC in M4A, where Core Audio already applies the edit list.
        guard isAACLC(data.suffix(7)) else { return nil }

        var dictionary: Unmanaged<CFDictionary>?
        size = UInt32(MemoryLayout.size(ofValue: dictionary))
        let result = data.withUnsafeBytes {
            AudioFormatGetProperty(kAudioFormatProperty_ID3TagToDictionary, tagSize, $0.baseAddress, &size, &dictionary)
        }
        guard result == noErr, let frames = dictionary?.takeRetainedValue() as? [String: Any] else { return nil }
        for key in ["COMM", "TXXX"] {
            guard let entries = frames[key] as? [String: Any],
                  let timing = entries["iTunSMPB"] as? [String: Any],
                  let text = timing["text"] as? String else { continue }
            let fields = text.split(whereSeparator: \.isWhitespace)
            guard fields.count >= 4, Int64(fields[0], radix: 16) == 0,
                  let leading = Int64(fields[1], radix: 16), (0...8192).contains(leading),
                  let trailing = Int64(fields[2], radix: 16), (0..<1024).contains(trailing),
                  let valid = Int64(fields[3], radix: 16), valid > 0,
                  valid <= Int64.max - leading - trailing else { return nil }
            let padded = leading + valid + trailing
            guard padded % 1024 == 0, decodedFrames == nil || decodedFrames == padded else { return nil }
            return Self(origin: .tag, priming: leading, validFrames: valid, remainder: trailing)
        }
        return nil
    }

    private static func isAACLC(_ packet: Data) -> Bool {
        let i = packet.startIndex
        return packet.count >= 7 && packet[i] == 0xff && packet[i + 1] & 0xf6 == 0xf0
            && packet[i + 2] >> 6 == 1 && packet[i + 6] & 3 == 0
    }

    /// Jellyfin's native FFmpeg AAC encoder adds one packet of delay. Require
    /// its encoder identification in the first ADTS fill element and the
    /// duration of the original media, never the duration of a bare AAC file.
    static func transcode(
        prefix: Data, request: AudioStreamRequest, sampleRate: Double, startSeconds: Double
    ) -> Self? {
        guard request.negotiatedMethod == .transcoded, let duration = request.expectedDuration,
              duration > startSeconds, sampleRate > 0, prefix.count >= 16, isAACLC(prefix),
              prefix[prefix.startIndex + 1] & 1 == 1 else { return nil }
        let header = prefix.startIndex
        let length = (Int(prefix[header + 3] & 3) << 11)
            | (Int(prefix[header + 4]) << 3) | Int(prefix[header + 5] >> 5)
        let payload = prefix.prefix(length).dropFirst(7)
        // Native aacenc starts with a FIL element, byte-aligned Lavc version
        // string and NUL terminator. An unknown encoder needs explicit timing.
        guard let first = payload.first, first >> 5 == 6,
              let marker = payload.prefix(24).firstRange(of: "Lavc".utf8),
              payload.distance(from: payload.startIndex, to: marker.lowerBound) <= 3,
              let end = payload[marker.upperBound...].prefix(16).firstIndex(of: 0) else { return nil }
        let version = payload[marker.upperBound..<end].split(separator: 46)
        guard version.count == 3, version.allSatisfy({ $0.allSatisfy { (48...57).contains($0) } }),
              let count = Int64(exactly: ((duration - startSeconds) * sampleRate).rounded()),
              count > 0, count < Int64.max - 2048 else { return nil }
        return Self(
            origin: .transcode, priming: 1024, validFrames: count, remainder: (1024 - count % 1024) % 1024
        )
    }

    static func localFile(_ url: URL, decodedFrames: Int64) -> Self? {
        guard let file = try? FileHandle(forReadingFrom: url) else { return nil }
        defer { try? file.close() }
        return read(decodedFrames: decodedFrames) { count in
            do {
                try file.seek(toOffset: 0)
                return try file.read(upToCount: count)
            } catch {
                return nil
            }
        }
    }
}
