import AudioToolbox
import AVFAudio
import Foundation

/// Verified media properties returned by `DownloadMediaValidator` prior to atomic publication.
public struct DownloadMediaValidationResult: Equatable, Hashable, Sendable {
    public let fileSizeBytes: Int64
    public let formatID: String
    public let sampleRate: Double
    public let channelCount: Int
    public let frameCount: Int64
    public let decodedDurationSeconds: Double

    public init(
        fileSizeBytes: Int64,
        formatID: String,
        sampleRate: Double,
        channelCount: Int,
        frameCount: Int64,
        decodedDurationSeconds: Double
    ) {
        self.fileSizeBytes = fileSizeBytes
        self.formatID = formatID
        self.sampleRate = sampleRate
        self.channelCount = channelCount
        self.frameCount = frameCount
        self.decodedDurationSeconds = decodedDurationSeconds
    }
}

/// Specific reason a staged download failed validation prior to publication.
public enum DownloadMediaValidationError: Error, LocalizedError, Equatable, Sendable {
    case fileMissing
    case emptyFile
    case byteCountMismatch(expected: Int64, actual: Int64)
    case unreadableAudioFile
    case invalidAudioFormat
    case noDecodableFrames
    case truncatedAudioData

    public var errorDescription: String? {
        switch self {
        case .fileMissing:
            return String(localized: "The downloaded audio file could not be found for verification.")
        case .emptyFile:
            return String(localized: "The downloaded audio file was empty.")
        case let .byteCountMismatch(expected, actual):
            return String(localized: "The download finished with \(actual) of \(expected) expected bytes.")
        case .unreadableAudioFile:
            return String(localized: "The downloaded file is not a supported playable audio file.")
        case .invalidAudioFormat:
            return String(localized: "The downloaded audio file had an invalid sample rate, channel count, or length.")
        case .noDecodableFrames:
            return String(localized: "The downloaded audio file could not be decoded into playable audio frames.")
        case .truncatedAudioData:
            return String(localized: "The downloaded audio file appears truncated or incomplete.")
        }
    }
}

/// Validates staged audio files before atomic publish and verifies durable files for sync lookup.
public enum DownloadMediaValidator: Sendable {
    /// Allowed container extensions for durable audio files.
    public static let supportedExtensions: Set<String> = [
        "flac", "mp3", "m4a", "mp4", "m4b", "aac", "wav", "aiff", "aif", "aifc", "caf"
    ]

    /// Normalizes a Jellyfin container, codec, or MIME type into a safe audio file extension.
    public static func normalizedFileExtension(
        container: String?,
        contentType: String?,
        codec: String?
    ) -> String {
        if let mimeContainer = AudioFileTypeHints.containerName(forContentType: contentType),
           let ext = canonicalExtension(from: mimeContainer) {
            return ext
        }
        if let container {
            for candidate in container.split(separator: ",") {
                if let ext = canonicalExtension(from: String(candidate)) {
                    return ext
                }
            }
        }
        if let codec, let ext = canonicalExtension(from: codec) {
            return ext
        }
        return "m4a"
    }

    private static func canonicalExtension(from raw: String) -> String? {
        let token = raw.lowercased().trimmingCharacters(in: .whitespacesAndNewlines)
        switch token {
        case "flac": return "flac"
        case "mp3", ".mp3", "mpeg": return "mp3"
        case "m4a", "alac", "mp4a": return "m4a"
        case "mp4", "m4b": return "m4a"
        case "aac", "adts", "aac_lc", "aac-lc", "aacp", "he-aac", "heaac": return "aac"
        case "wav", "wave", "lpcm", "pcm": return "wav"
        case "aiff", "aif": return "aiff"
        case "aifc": return "aifc"
        case "caf": return "caf"
        default:
            if token.hasPrefix("pcm_") { return "wav" }
            return nil
        }
    }

    /// Deeply validates a staged file on disk using CoreAudio (`AVAudioFile`) before atomic publish:
    /// - Confirms non-zero size and exact match against `expectedByteCount` when known.
    /// - Opens the file via `AVAudioFile` (matching `LocalFileAudioDecoder`).
    /// - Verifies positive sample rate, channel count, and frame length.
    /// - Decodes an initial PCM buffer to confirm actual audio frames exist (rejecting HTML/JSON/corrupt payloads).
    /// - Verifies trailing frames for containers with exact frame counts.
    public static func validateDownloadedFile(
        at url: URL,
        expectedByteCount: Int64?,
        expectedContainer: String?,
        expectedDuration: Double? = nil
    ) throws -> DownloadMediaValidationResult {
        let fm = FileManager.default
        guard fm.fileExists(atPath: url.path) else {
            throw DownloadMediaValidationError.fileMissing
        }
        let attributes: [FileAttributeKey: Any]
        do {
            attributes = try fm.attributesOfItem(atPath: url.path)
        } catch {
            throw DownloadMediaValidationError.fileMissing
        }
        let fileSize = (attributes[.size] as? NSNumber)?.int64Value ?? 0
        guard fileSize > 0 else {
            throw DownloadMediaValidationError.emptyFile
        }
        if let expectedByteCount, expectedByteCount > 0, fileSize != expectedByteCount {
            throw DownloadMediaValidationError.byteCountMismatch(expected: expectedByteCount, actual: fileSize)
        }

        let ext = (expectedContainer ?? url.pathExtension).lowercased()
        try validateContainerStructure(at: url, actualFileSize: fileSize, fileExtension: ext)

        let audioFile: AVAudioFile
        do {
            audioFile = try AVAudioFile(forReading: url)
        } catch {
            throw DownloadMediaValidationError.unreadableAudioFile
        }

        let processingFormat = audioFile.processingFormat
        let fileFormat = audioFile.fileFormat
        let sampleRate = fileFormat.sampleRate > 0 ? fileFormat.sampleRate : processingFormat.sampleRate
        let channels = Int(processingFormat.channelCount)
        let totalFrames = audioFile.length

        guard sampleRate > 0, channels > 0, totalFrames > 0 else {
            throw DownloadMediaValidationError.invalidAudioFormat
        }

        // Decode an initial chunk to prove the payload contains real decodable audio frames.
        let initialCapacity = AVAudioFrameCount(min(Int64(4096), totalFrames))
        guard let buffer = AVAudioPCMBuffer(pcmFormat: processingFormat, frameCapacity: initialCapacity) else {
            throw DownloadMediaValidationError.invalidAudioFormat
        }
        do {
            try audioFile.read(into: buffer, frameCount: initialCapacity)
        } catch {
            throw DownloadMediaValidationError.noDecodableFrames
        }
        guard buffer.frameLength > 0 else {
            throw DownloadMediaValidationError.noDecodableFrames
        }

        // For formats with exact frame counts, verify trailing frames
        // are readable so mid-file truncation without Content-Length is rejected before publish.
        let hasExactFrameCount = ["wav", "wave", "aiff", "aif", "aifc", "flac", "m4a", "m4b", "mp4"].contains(ext)
        if hasExactFrameCount, buffer.frameLength != initialCapacity {
            throw DownloadMediaValidationError.truncatedAudioData
        }
        if hasExactFrameCount, totalFrames > Int64(initialCapacity) {
            let tailCount = AVAudioFrameCount(min(Int64(512), totalFrames))
            let tailStart = max(0, totalFrames - Int64(tailCount))
            audioFile.framePosition = tailStart
            guard let tailBuffer = AVAudioPCMBuffer(pcmFormat: processingFormat, frameCapacity: tailCount) else {
                throw DownloadMediaValidationError.truncatedAudioData
            }
            do {
                try audioFile.read(into: tailBuffer, frameCount: tailCount)
            } catch {
                throw DownloadMediaValidationError.truncatedAudioData
            }
            guard tailBuffer.frameLength == tailCount else {
                throw DownloadMediaValidationError.truncatedAudioData
            }
        }

        let summary = AudioFormatSummary(asbd: fileFormat.streamDescription.pointee)
        let duration = Double(totalFrames) / sampleRate
        // A transcode can end cleanly on a frame boundary before the song finishes.
        guard hasSufficientAudioDuration(decoded: duration, expected: expectedDuration) else {
            throw DownloadMediaValidationError.truncatedAudioData
        }

        return DownloadMediaValidationResult(
            fileSizeBytes: fileSize,
            formatID: summary.formatID,
            sampleRate: sampleRate,
            channelCount: channels,
            frameCount: totalFrames,
            decodedDurationSeconds: duration
        )
    }

    private static func validateContainerStructure(at url: URL, actualFileSize: Int64, fileExtension: String) throws {
        guard let handle = try? FileHandle(forReadingFrom: url) else {
            throw DownloadMediaValidationError.fileMissing
        }
        defer { try? handle.close() }
        if ["m4a", "m4b", "mp4"].contains(fileExtension) {
            try validateMP4BoxSizes(handle, fileSize: UInt64(actualFileSize))
            return
        }
        guard let header = try? handle.read(upToCount: 12), header.count >= 12 else {
            return
        }

        let tag = String(data: header.subdata(in: 0..<4), encoding: .ascii)
        let formType = String(data: header.subdata(in: 8..<12), encoding: .ascii)

        if tag == "RIFF" && formType == "WAVE" {
            let chunkSize = UInt32(header[4])
                | (UInt32(header[5]) << 8)
                | (UInt32(header[6]) << 16)
                | (UInt32(header[7]) << 24)
            // Ignore sentinel 0xFFFFFFFF (RF64) or 0 (streaming header without finalized size).
            if chunkSize > 0 && chunkSize != UInt32.max {
                let declaredTotal = Int64(chunkSize) + 8
                if actualFileSize < declaredTotal {
                    throw DownloadMediaValidationError.truncatedAudioData
                }
            }
        } else if tag == "FORM" && (formType == "AIFF" || formType == "AIFC") {
            let chunkSize = (UInt32(header[4]) << 24)
                | (UInt32(header[5]) << 16)
                | (UInt32(header[6]) << 8)
                | UInt32(header[7])
            if chunkSize > 0 && chunkSize != UInt32.max {
                let declaredTotal = Int64(chunkSize) + 8
                if actualFileSize < declaredTotal {
                    throw DownloadMediaValidationError.truncatedAudioData
                }
            }
        }
    }

    // A playable prefix of an MP4 can open even when a later box is cut short.
    // Read box headers only and seek over audio data.
    private static func validateMP4BoxSizes(_ handle: FileHandle, fileSize: UInt64) throws {
        var offset: UInt64 = 0
        while offset < fileSize {
            try Task.checkCancellation()
            try handle.seek(toOffset: offset)
            guard let header = try handle.read(upToCount: 8), header.count == 8 else {
                throw DownloadMediaValidationError.truncatedAudioData
            }
            let size = header.prefix(4).reduce(UInt64(0)) { ($0 << 8) | UInt64($1) }
            let remaining = fileSize - offset
            if size == 0 { return }
            if size == 1 {
                guard let extended = try handle.read(upToCount: 8), extended.count == 8 else {
                    throw DownloadMediaValidationError.truncatedAudioData
                }
                let extendedSize = extended.reduce(UInt64(0)) { ($0 << 8) | UInt64($1) }
                guard extendedSize >= 16, extendedSize <= remaining else {
                    throw DownloadMediaValidationError.truncatedAudioData
                }
                offset += extendedSize
            } else {
                guard size >= 8, size <= remaining else {
                    throw DownloadMediaValidationError.truncatedAudioData
                }
                offset += size
            }
        }
    }

    /// Fast synchronous verification used during startup reconciliation and `downloadedFileURL(forItemID:)`.
    /// Checks file existence, readability, and exact non-zero byte size match against the validated record.
    public static func isPublishedFileValid(at url: URL, expectedSizeBytes: Int64) -> Bool {
        guard expectedSizeBytes > 0, url.isFileURL else { return false }
        let fm = FileManager.default
        guard fm.isReadableFile(atPath: url.path) else { return false }
        guard let attributes = try? fm.attributesOfItem(atPath: url.path),
              let fileSize = (attributes[.size] as? NSNumber)?.int64Value else {
            return false
        }
        return fileSize == expectedSizeBytes
    }
}
