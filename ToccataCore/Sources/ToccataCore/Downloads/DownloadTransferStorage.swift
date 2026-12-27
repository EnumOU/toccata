import CryptoKit
import Darwin
import Foundation

/// Persisted account-scoped manifest storing transfer queue entries and validated downloads.
/// Contains zero credentials, tokens, server addresses, or URLs.
struct DownloadAccountManifest: Codable, Equatable, Sendable {
    static let currentSchemaVersion = 1

    var schemaVersion: Int
    var transfers: [DownloadTransferRecord]
    var downloads: [DownloadedTrackRecord]

    static let empty = DownloadAccountManifest(
        schemaVersion: currentSchemaVersion,
        transfers: [],
        downloads: []
    )

    init(
        schemaVersion: Int = currentSchemaVersion,
        transfers: [DownloadTransferRecord] = [],
        downloads: [DownloadedTrackRecord] = []
    ) {
        self.schemaVersion = schemaVersion
        self.transfers = transfers
        self.downloads = downloads
    }
}

/// Result of loading and reconciling an account's durable download storage on launch/activation.
struct DownloadStorageReconciliationResult: Sendable {
    let transfers: [DownloadTransferRecord]
    let downloads: [DownloadedTrackRecord]
    let publishedFileURLs: [String: (url: URL, expectedSizeBytes: Int64)]
    let didMutateDiskState: Bool
}

/// Manages durable account-isolated offline media files, staging files, atomic publishing,
/// and crash-safe manifest persistence under an injectable root directory.
public final class DownloadTransferStorage: Sendable {
    public let rootDirectory: URL

    public init(rootDirectory: URL = DownloadTransferStorage.defaultRootDirectory()) {
        self.rootDirectory = rootDirectory
    }

    /// Durable storage root inside `Application Support/Toccata/Downloads` (never `Caches`).
    public static func defaultRootDirectory(fileManager: FileManager = .default) -> URL {
        let base = fileManager.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? fileManager.temporaryDirectory
        return base
            .appendingPathComponent("Toccata", isDirectory: true)
            .appendingPathComponent("Downloads", isDirectory: true)
    }

    // MARK: - Path Resolution

    public func accountDirectory(for key: DownloadAccountKey) -> URL {
        rootDirectory
            .appendingPathComponent("accounts", isDirectory: true)
            .appendingPathComponent(key.directoryKey, isDirectory: true)
    }

    public func filesDirectory(for key: DownloadAccountKey) -> URL {
        accountDirectory(for: key).appendingPathComponent("files", isDirectory: true)
    }

    public func stagingDirectory(for key: DownloadAccountKey) -> URL {
        accountDirectory(for: key).appendingPathComponent("staging", isDirectory: true)
    }

    public func manifestURL(for key: DownloadAccountKey) -> URL {
        accountDirectory(for: key).appendingPathComponent("manifest.json", isDirectory: false)
    }

    public func publishedFileURL(relativeFileName: String, for key: DownloadAccountKey) throws -> URL {
        try validateRelativeFileName(relativeFileName)
        return filesDirectory(for: key).appendingPathComponent(relativeFileName, isDirectory: false)
    }

    public func stagingFileURL(relativeFileName: String, for key: DownloadAccountKey) throws -> URL {
        try validateRelativeFileName(relativeFileName)
        return stagingDirectory(for: key).appendingPathComponent(relativeFileName, isDirectory: false)
    }

    /// Deterministic, filesystem-safe, traversal-proof published filename derived from raw item ID.
    public func publishedFileName(forItemID itemID: String, fileExtension: String) -> String {
        let safeExt = sanitizedExtension(fileExtension)
        let digest = Self.sha256Hex(itemID)
        return "\(digest).\(safeExt)"
    }

    /// Unique staging filename ending with the target audio extension so `AVAudioFile` recognizes the container.
    public func newStagingFileName(forItemID itemID: String, fileExtension: String) -> String {
        let safeExt = sanitizedExtension(fileExtension)
        let prefix = String(Self.sha256Hex(itemID).prefix(16))
        return "\(prefix)-\(UUID().uuidString.lowercased()).\(safeExt)"
    }

    func validateRelativeFileName(_ name: String) throws {
        guard !name.isEmpty,
              !name.contains("/"),
              !name.contains("\\"),
              !name.contains(".."),
              name != "." else {
            throw DownloadTransferError.invalidFileName
        }
    }

    private func sanitizedExtension(_ raw: String) -> String {
        let cleaned = raw.lowercased().trimmingCharacters(in: .whitespacesAndNewlines)
        if DownloadMediaValidator.supportedExtensions.contains(cleaned) {
            return cleaned
        }
        return "m4a"
    }

    private static func sha256Hex(_ raw: String) -> String {
        let digest = SHA256.hash(data: Data(raw.utf8))
        return digest.map { String(format: "%02x", $0) }.joined()
    }

    // MARK: - Directory Setup & File Attributes

    func ensureDirectoriesExist(for key: DownloadAccountKey) throws {
        let fm = FileManager.default
        let accountDir = accountDirectory(for: key)
        let filesDir = filesDirectory(for: key)
        let stagingDir = stagingDirectory(for: key)
        do {
            try fm.createDirectory(at: filesDir, withIntermediateDirectories: true)
            try fm.createDirectory(at: stagingDir, withIntermediateDirectories: true)
        } catch {
            throw DownloadTransferError.storageFailure("Could not create offline downloads directory.")
        }
        applyBackupExclusion(to: rootDirectory)
        applyBackupExclusion(to: accountDir)
        applyBackupExclusion(to: filesDir)
        applyBackupExclusion(to: stagingDir)
    }

    private func applyBackupExclusion(to url: URL) {
        var mutableURL = url
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        try? mutableURL.setResourceValues(values)
    }

    private func applyDurableFileAttributes(to url: URL) {
        applyBackupExclusion(to: url)
        #if os(iOS)
        try? FileManager.default.setAttributes(
            [.protectionKey: FileProtectionType.completeUntilFirstUserAuthentication],
            ofItemAtPath: url.path
        )
        #endif
    }

    // MARK: - Manifest Persistence

    func loadManifest(for key: DownloadAccountKey) throws -> DownloadAccountManifest {
        let data: Data
        do {
            data = try Data(contentsOf: manifestURL(for: key))
        } catch CocoaError.fileReadNoSuchFile {
            // Only a new or empty account can safely start without an index.
            try ensureDirectoriesExist(for: key)
            for directory in [filesDirectory(for: key), stagingDirectory(for: key)] {
                guard try FileManager.default.contentsOfDirectory(atPath: directory.path).isEmpty else {
                    throw DownloadTransferError.storageFailure("Missing offline download manifest.")
                }
            }
            return .empty
        }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        let manifest = try decoder.decode(DownloadAccountManifest.self, from: data)
        guard manifest.schemaVersion == DownloadAccountManifest.currentSchemaVersion else {
            throw DownloadTransferError.storageFailure("Unsupported offline download manifest version.")
        }
        return manifest
    }

    func saveManifest(_ manifest: DownloadAccountManifest, for key: DownloadAccountKey) throws {
        try ensureDirectoriesExist(for: key)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        encoder.dateEncodingStrategy = .iso8601
        let data: Data
        do {
            data = try encoder.encode(manifest)
        } catch {
            throw DownloadTransferError.storageFailure("Could not encode offline download manifest.")
        }
        let url = manifestURL(for: key)
        do {
            #if os(iOS)
            let options: Data.WritingOptions = [.atomic, .completeFileProtectionUntilFirstUserAuthentication]
            #else
            let options: Data.WritingOptions = [.atomic]
            #endif
            try data.write(to: url, options: options)
            applyBackupExclusion(to: url)
        } catch {
            throw DownloadTransferError.storageFailure("Could not persist offline download manifest.")
        }
    }

    // MARK: - Atomic Publication & File Management

    /// Atomically publishes a validated staging file into the account's durable `files/` directory.
    /// Uses same-volume POSIX `rename` so readers never observe a half-written file.
    func atomicallyPublish(
        stagingFileName: String,
        toPublishedFileName publishedFileName: String,
        for key: DownloadAccountKey
    ) throws -> URL {
        try ensureDirectoriesExist(for: key)
        let sourceURL = try stagingFileURL(relativeFileName: stagingFileName, for: key)
        let destinationURL = try publishedFileURL(relativeFileName: publishedFileName, for: key)

        applyDurableFileAttributes(to: sourceURL)

        if Darwin.rename(sourceURL.path, destinationURL.path) != 0 {
            let err = errno
            throw DownloadTransferError.storageFailure("Atomic publish failed (errno \(err)).")
        }
        applyDurableFileAttributes(to: destinationURL)
        return destinationURL
    }

    /// Renames a staging file within `staging/` (e.g., to align its file extension with detected Content-Type).
    func renameStagingFile(
        from oldName: String,
        to newName: String,
        for key: DownloadAccountKey
    ) throws -> URL {
        try ensureDirectoriesExist(for: key)
        let sourceURL = try stagingFileURL(relativeFileName: oldName, for: key)
        let destinationURL = try stagingFileURL(relativeFileName: newName, for: key)
        if sourceURL.path == destinationURL.path {
            return destinationURL
        }
        if Darwin.rename(sourceURL.path, destinationURL.path) != 0 {
            let err = errno
            throw DownloadTransferError.storageFailure("Could not update staging file extension (errno \(err)).")
        }
        return destinationURL
    }

    func removeStagingFile(_ relativeFileName: String?, for key: DownloadAccountKey) {
        guard let relativeFileName,
              let url = try? stagingFileURL(relativeFileName: relativeFileName, for: key) else {
            return
        }
        if FileManager.default.fileExists(atPath: url.path) {
            try? FileManager.default.removeItem(at: url)
        }
    }

    func removePublishedFile(_ relativeFileName: String, for key: DownloadAccountKey) {
        guard let url = try? publishedFileURL(relativeFileName: relativeFileName, for: key) else {
            return
        }
        if FileManager.default.fileExists(atPath: url.path) {
            try? FileManager.default.removeItem(at: url)
        }
    }

    func fileSize(at url: URL) -> Int64? {
        guard let attrs = try? FileManager.default.attributesOfItem(atPath: url.path),
              let size = attrs[.size] as? NSNumber else {
            return nil
        }
        return size.int64Value
    }

    /// Removes all durable files, staging files, and manifests belonging to `key`.
    public func purge(for key: DownloadAccountKey) throws {
        let dir = accountDirectory(for: key)
        if FileManager.default.fileExists(atPath: dir.path) {
            do {
                try FileManager.default.removeItem(at: dir)
            } catch {
                throw DownloadTransferError.storageFailure("Could not purge offline downloads for account.")
            }
        }
    }

    // MARK: - Startup & Relaunch Reconciliation

    /// Loads persisted downloads and transfers for `key`, validates durable files on disk,
    /// cleans orphaned files, and reconciles interrupted transfers so relaunch (even offline)
    /// exposes all valid completed files and preserves unfinished transfers without duplicates.
    func reconcileOnLoad(
        for key: DownloadAccountKey,
        hasSession: Bool
    ) throws -> DownloadStorageReconciliationResult {
        let fm = FileManager.default
        let manifestExisted = fm.fileExists(atPath: manifestURL(for: key).path)
        let manifest = try loadManifest(for: key)

        var mutated = false
        var validDownloads: [DownloadedTrackRecord] = []
        var seenDownloadIDs = Set<String>()
        var referencedPublishedFiles = Set<String>()
        var publishedURLs: [String: (url: URL, expectedSizeBytes: Int64)] = [:]

        for record in manifest.downloads {
            guard !record.id.isEmpty,
                  !seenDownloadIDs.contains(record.id),
                  let fileURL = try? publishedFileURL(relativeFileName: record.relativeFileName, for: key),
                  DownloadMediaValidator.isPublishedFileValid(at: fileURL, expectedSizeBytes: record.fileSizeBytes) else {
                mutated = true
                continue
            }
            seenDownloadIDs.insert(record.id)
            validDownloads.append(record)
            referencedPublishedFiles.insert(record.relativeFileName)
            publishedURLs[record.id] = (url: fileURL, expectedSizeBytes: record.fileSizeBytes)
        }

        // Clean orphan files in `files/` not referenced by a valid manifest entry.
        let filesDir = filesDirectory(for: key)
        if let existingFiles = try? fm.contentsOfDirectory(atPath: filesDir.path) {
            for name in existingFiles where !referencedPublishedFiles.contains(name) {
                try? fm.removeItem(at: filesDir.appendingPathComponent(name))
                mutated = true
            }
        }

        // Reconcile persisted transfers.
        var reconciledTransfers: [DownloadTransferRecord] = []
        var seenTransferIDs = Set<String>()
        var referencedStagingFiles = Set<String>()

        for original in manifest.transfers {
            guard !original.id.isEmpty,
                  seenTransferIDs.insert(original.id).inserted else {
                mutated = true
                continue
            }
            // If this item already has a valid published file, drop the redundant transfer.
            if seenDownloadIDs.contains(original.id) {
                removeStagingFile(original.stagingFileName, for: key)
                mutated = true
                continue
            }

            var record = original

            switch record.state {
            case .downloading, .validating:
                // Interrupted mid-transfer: preserve valid partial direct-stream staging file for Range resume,
                // otherwise discard incomplete staging data and restart cleanly.
                if record.supportsByteRangeResume,
                   let stagingName = record.stagingFileName,
                   let expected = record.expectedBytes,
                   expected > 0,
                   let stagingURL = try? stagingFileURL(relativeFileName: stagingName, for: key),
                   let diskSize = fileSize(at: stagingURL),
                   diskSize > 0, diskSize <= expected {
                    record.bytesReceived = diskSize
                    referencedStagingFiles.insert(stagingName)
                } else {
                    removeStagingFile(record.stagingFileName, for: key)
                    record.stagingFileName = nil
                    record.bytesReceived = 0
                    record.supportsByteRangeResume = false
                    record.resumeContainer = nil
                }
                record.state = hasSession ? .queued : .waitingForConnection
                record.updatedAt = Date()
                mutated = true

            case .queued:
                if let stagingName = record.stagingFileName,
                   let stagingURL = try? stagingFileURL(relativeFileName: stagingName, for: key),
                   let diskSize = fileSize(at: stagingURL),
                   record.supportsByteRangeResume,
                   let expected = record.expectedBytes,
                   diskSize > 0, diskSize <= expected {
                    record.bytesReceived = diskSize
                    referencedStagingFiles.insert(stagingName)
                } else if record.stagingFileName != nil {
                    removeStagingFile(record.stagingFileName, for: key)
                    record.stagingFileName = nil
                    record.bytesReceived = 0
                    record.supportsByteRangeResume = false
                    mutated = true
                }
                if !hasSession {
                    record.state = .waitingForConnection
                    mutated = true
                }

            case .waitingForConnection:
                if let stagingName = record.stagingFileName,
                   let stagingURL = try? stagingFileURL(relativeFileName: stagingName, for: key),
                   let diskSize = fileSize(at: stagingURL),
                   record.supportsByteRangeResume,
                   let expected = record.expectedBytes,
                   diskSize > 0, diskSize <= expected {
                    record.bytesReceived = diskSize
                    referencedStagingFiles.insert(stagingName)
                } else if record.stagingFileName != nil {
                    removeStagingFile(record.stagingFileName, for: key)
                    record.stagingFileName = nil
                    record.bytesReceived = 0
                    record.supportsByteRangeResume = false
                    mutated = true
                }
                if hasSession {
                    record.state = .queued
                    mutated = true
                }

            case .failed:
                // Keep failed entry visible for manual retry, but clean any unusable staging file.
                if let stagingName = record.stagingFileName {
                    if record.supportsByteRangeResume,
                       let stagingURL = try? stagingFileURL(relativeFileName: stagingName, for: key),
                       let expected = record.expectedBytes,
                       let diskSize = fileSize(at: stagingURL),
                       diskSize > 0, diskSize <= expected {
                        record.bytesReceived = diskSize
                        referencedStagingFiles.insert(stagingName)
                    } else {
                        removeStagingFile(stagingName, for: key)
                        record.stagingFileName = nil
                        record.bytesReceived = 0
                        record.supportsByteRangeResume = false
                        mutated = true
                    }
                }
            }

            reconciledTransfers.append(record)
        }

        // Remove orphan files in `staging/`.
        let stagingDir = stagingDirectory(for: key)
        if let existingStaging = try? fm.contentsOfDirectory(atPath: stagingDir.path) {
            for name in existingStaging where !referencedStagingFiles.contains(name) {
                try? fm.removeItem(at: stagingDir.appendingPathComponent(name))
                mutated = true
            }
        }

        if mutated && (manifestExisted || !validDownloads.isEmpty || !reconciledTransfers.isEmpty) {
            let updatedManifest = DownloadAccountManifest(
                schemaVersion: DownloadAccountManifest.currentSchemaVersion,
                transfers: reconciledTransfers,
                downloads: validDownloads
            )
            try? saveManifest(updatedManifest, for: key)
        }

        return DownloadStorageReconciliationResult(
            transfers: reconciledTransfers,
            downloads: validDownloads,
            publishedFileURLs: publishedURLs,
            didMutateDiskState: mutated
        )
    }
}
