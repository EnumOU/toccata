import CryptoKit
import Foundation
import os

// MARK: - Download Quality Settings & Persistence (Independent of Streaming Quality)

/// User-selected quality settings exclusively for offline downloads.
/// Stored separately from `StreamingQualitySettings` so download and streaming quality never interfere.
public struct DownloadQualitySettings: Codable, Hashable, Sendable {
    public var quality: StreamingQuality
    public var preferredTranscodeCodec: TranscodeAudioCodec
    public var allowMultichannelDirectPlay: Bool

    public static let `default` = DownloadQualitySettings()

    public init(
        quality: StreamingQuality = .maximum,
        preferredTranscodeCodec: TranscodeAudioCodec = .aac,
        allowMultichannelDirectPlay: Bool = true
    ) {
        self.quality = quality
        self.preferredTranscodeCodec = preferredTranscodeCodec
        self.allowMultichannelDirectPlay = allowMultichannelDirectPlay
    }
}

/// Thread-safe persistent store for `DownloadQualitySettings`.
/// Uses its own storage key completely independent of `StreamingQualityStore`.
public final class DownloadQualityStore: Sendable {
    public static let defaultStorageKey = "toccata.downloads.qualitySettings.v1"

    private let keyValueStore: any AccountKeyValueStore
    private let storageKey: String
    private let cached: OSAllocatedUnfairLock<DownloadQualitySettings>

    public init(
        keyValueStore: any AccountKeyValueStore = UserDefaultsAccountKeyValueStore(),
        storageKey: String = DownloadQualityStore.defaultStorageKey
    ) {
        self.keyValueStore = keyValueStore
        self.storageKey = storageKey

        let initial: DownloadQualitySettings
        if let data = keyValueStore.data(forKey: storageKey),
           var decoded = try? JSONDecoder().decode(DownloadQualitySettings.self, from: data) {
            decoded.quality = decoded.quality.currentPreference
            initial = decoded
        } else {
            initial = .default
        }
        self.cached = OSAllocatedUnfairLock(initialState: initial)
    }

    public convenience init(
        defaults: UserDefaults,
        storageKey: String = DownloadQualityStore.defaultStorageKey
    ) {
        self.init(
            keyValueStore: UserDefaultsAccountKeyValueStore(defaults: defaults),
            storageKey: storageKey
        )
    }

    public var settings: DownloadQualitySettings {
        cached.withLock { $0 }
    }

    public func save(_ newSettings: DownloadQualitySettings) {
        cached.withLock { $0 = newSettings }
        if let data = try? JSONEncoder().encode(newSettings) {
            keyValueStore.set(data, forKey: storageKey)
        }
    }

    @discardableResult
    public func update(_ mutate: @Sendable (inout DownloadQualitySettings) -> Void) -> DownloadQualitySettings {
        let updated = cached.withLock { current -> DownloadQualitySettings in
            var copy = current
            mutate(&copy)
            current = copy
            return copy
        }
        if let data = try? JSONEncoder().encode(updated) {
            keyValueStore.set(data, forKey: storageKey)
        }
        return updated
    }

    public func reset() {
        cached.withLock { $0 = .default }
        keyValueStore.set(nil, forKey: storageKey)
    }
}

// MARK: - Canonical Account Scope Keying

/// Canonical account identity for download isolation and storage, keyed solely by
/// normalized `(serverID, userID)` independent of server address or URL.
public struct DownloadAccountKey: Hashable, Sendable, CustomStringConvertible, CustomDebugStringConvertible {
    public let accountScope: AccountScope
    public let canonicalServerID: String
    public let canonicalUserID: String
    public let directoryKey: String

    public init?(serverID: String, userID: String) {
        guard let normalizedServer = JellyfinServerIdentity.canonicalID(serverID) else {
            return nil
        }
        let normalizedUser = JellyfinIdentity.normalize(userID)
        guard !normalizedUser.isEmpty else {
            return nil
        }
        self.accountScope = AccountScope(
            serverID: serverID.trimmingCharacters(in: .whitespacesAndNewlines),
            userID: userID.trimmingCharacters(in: .whitespacesAndNewlines)
        )
        self.canonicalServerID = normalizedServer
        self.canonicalUserID = normalizedUser
        let material = "\(normalizedServer)\u{0000}\(normalizedUser)"
        let digest = SHA256.hash(data: Data(material.utf8))
        self.directoryKey = digest.map { String(format: "%02x", $0) }.joined()
    }

    public init?(scope: AccountScope) {
        self.init(serverID: scope.serverID, userID: scope.userID)
    }

    public init?(scope: LibraryScope) {
        self.init(serverID: scope.serverID, userID: scope.userID)
    }

    public init?(scope: JellyfinAccountScope) {
        self.init(serverID: scope.serverID, userID: scope.userID)
    }

    public init?(session: JellyfinSession) {
        self.init(serverID: session.serverID, userID: session.userID)
    }

    public static func == (lhs: DownloadAccountKey, rhs: DownloadAccountKey) -> Bool {
        lhs.canonicalServerID == rhs.canonicalServerID && lhs.canonicalUserID == rhs.canonicalUserID
    }

    public func hash(into hasher: inout Hasher) {
        hasher.combine(canonicalServerID)
        hasher.combine(canonicalUserID)
    }

    public var description: String { "DownloadAccountKey(<redacted>)" }
    public var debugDescription: String { description }
}

// MARK: - Track Persistence Snapshot (Credential- and URL-Free)

/// Persisted metadata snapshot of a `JellyfinTrack` required to display transfers and
/// renegotiate playback on resume. Intentionally stores no server URLs, hostnames, or credentials.
public struct DownloadTrackSnapshot: Codable, Hashable, Sendable, Identifiable {
    public let id: String
    public let title: String
    public let artist: String
    public let albumID: String
    public let albumTitle: String
    public let productionYear: Int?
    public let discNumber: Int
    public let trackNumber: Int
    public let durationSeconds: Double
    public let mediaSourceID: String?
    public let container: String?
    public let codec: String?
    public let bitrate: Int?
    public let sampleRate: Int?
    public let channels: Int?
    public let sizeBytes: Int64?
    public let normalizationGainDB: Double?

    public init(track: JellyfinTrack) {
        self.id = track.id.trimmingCharacters(in: .whitespacesAndNewlines)
        self.title = track.title
        self.artist = track.artist
        self.albumID = track.albumID
        self.albumTitle = track.albumTitle
        self.productionYear = track.productionYear
        self.discNumber = track.discNumber
        self.trackNumber = track.trackNumber
        self.durationSeconds = track.durationSeconds
        self.mediaSourceID = track.mediaSourceID
        self.container = track.container
        self.codec = track.codec
        self.bitrate = track.bitrate
        self.sampleRate = track.sampleRate
        self.channels = track.channels
        self.sizeBytes = track.sizeBytes
        self.normalizationGainDB = track.normalizationGainDB
    }

    public var jellyfinTrack: JellyfinTrack {
        JellyfinTrack(
            id: id,
            title: title,
            artist: artist,
            albumID: albumID,
            albumTitle: albumTitle,
            productionYear: productionYear,
            discNumber: discNumber,
            trackNumber: trackNumber,
            durationSeconds: durationSeconds,
            mediaSourceID: mediaSourceID,
            container: container,
            codec: codec,
            bitrate: bitrate,
            sampleRate: sampleRate,
            channels: channels,
            sizeBytes: sizeBytes,
            normalizationGainDB: normalizationGainDB
        )
    }
}

// MARK: - Transfer & Download Records

/// Lifecycle state of an in-flight, queued, interrupted, or failed download transfer.
public enum DownloadTransferState: String, Codable, Equatable, Hashable, Sendable {
    case queued
    case waitingForConnection
    case downloading
    case validating
    case failed

    public var isPending: Bool {
        switch self {
        case .queued, .waitingForConnection, .downloading, .validating:
            return true
        case .failed:
            return false
        }
    }

    public var isActive: Bool {
        switch self {
        case .downloading, .validating:
            return true
        case .queued, .waitingForConnection, .failed:
            return false
        }
    }

    public var displayName: String {
        switch self {
        case .queued: String(localized: "Queued")
        case .waitingForConnection: String(localized: "Waiting for Connection")
        case .downloading: String(localized: "Downloading")
        case .validating: String(localized: "Validating")
        case .failed: String(localized: "Failed")
        }
    }
}

/// Sanitized, credential- and URL-free failure information for a transfer.
public struct DownloadTransferFailure: Codable, Equatable, Hashable, Sendable, Error, LocalizedError {
    public enum Kind: String, Codable, Equatable, Hashable, Sendable {
        case offline
        case sessionRequired
        case transcodingDenied
        case httpError
        case networkInterrupted
        case incompleteTransfer
        case corruptMedia
        case storageError
        case crossOriginRedirect
        case unknown
    }

    public let kind: Kind
    public let message: String
    public let recoverySuggestion: String?
    public let httpStatusCode: Int?
    public let isRetryable: Bool
    public let canSwitchToMaximumForDirectPlay: Bool
    public let occurredAt: Date

    public init(
        kind: Kind,
        message: String,
        recoverySuggestion: String? = nil,
        httpStatusCode: Int? = nil,
        isRetryable: Bool = true,
        canSwitchToMaximumForDirectPlay: Bool = false,
        occurredAt: Date = Date()
    ) {
        self.kind = kind
        self.message = PlaybackErrorMapper.sanitize(message)
        self.recoverySuggestion = recoverySuggestion.map { PlaybackErrorMapper.sanitize($0) }
        self.httpStatusCode = httpStatusCode
        self.isRetryable = isRetryable
        self.canSwitchToMaximumForDirectPlay = canSwitchToMaximumForDirectPlay
        self.occurredAt = occurredAt
    }

    public var errorDescription: String? { message }
}

/// Persisted transfer queue entry uniquely keyed by raw Jellyfin item ID.
public struct DownloadTransferRecord: Identifiable, Codable, Equatable, Hashable, Sendable {
    public let id: String
    public var track: DownloadTrackSnapshot
    public var requestedQuality: StreamingQuality
    public var preferredTranscodeCodec: TranscodeAudioCodec
    public var allowMultichannelDirectPlay: Bool
    public var state: DownloadTransferState
    public var bytesReceived: Int64
    public var expectedBytes: Int64?
    public var attemptCount: Int
    public var stagingFileName: String?
    public var resumeContainer: String?
    public var supportsByteRangeResume: Bool
    public var negotiatedDeliveryMethod: String?
    public let createdAt: Date
    public var updatedAt: Date
    public var failure: DownloadTransferFailure?

    public init(
        track: DownloadTrackSnapshot,
        requestedQuality: StreamingQuality,
        preferredTranscodeCodec: TranscodeAudioCodec = .aac,
        allowMultichannelDirectPlay: Bool = true,
        state: DownloadTransferState = .queued,
        bytesReceived: Int64 = 0,
        expectedBytes: Int64? = nil,
        attemptCount: Int = 0,
        stagingFileName: String? = nil,
        resumeContainer: String? = nil,
        supportsByteRangeResume: Bool = false,
        negotiatedDeliveryMethod: String? = nil,
        createdAt: Date = Date(),
        updatedAt: Date = Date(),
        failure: DownloadTransferFailure? = nil
    ) {
        self.id = track.id
        self.track = track
        self.requestedQuality = requestedQuality
        self.preferredTranscodeCodec = preferredTranscodeCodec
        self.allowMultichannelDirectPlay = allowMultichannelDirectPlay
        self.state = state
        self.bytesReceived = max(0, bytesReceived)
        self.expectedBytes = expectedBytes.flatMap { $0 > 0 ? $0 : nil }
        self.attemptCount = max(0, attemptCount)
        self.stagingFileName = stagingFileName
        self.resumeContainer = resumeContainer
        self.supportsByteRangeResume = supportsByteRangeResume
        self.negotiatedDeliveryMethod = negotiatedDeliveryMethod
        self.createdAt = createdAt
        self.updatedAt = updatedAt
        self.failure = failure
    }

    public var fractionCompleted: Double? {
        if state == .validating { return 1.0 }
        guard let expectedBytes, expectedBytes > 0 else { return nil }
        return min(1.0, max(0.0, Double(bytesReceived) / Double(expectedBytes)))
    }
}

/// Persisted record for a validated, atomically published offline audio file.
public struct DownloadedTrackRecord: Identifiable, Codable, Equatable, Hashable, Sendable {
    public let id: String
    public let track: DownloadTrackSnapshot
    public let relativeFileName: String
    public let fileSizeBytes: Int64
    public let deliveredContainer: String
    public let deliveredCodec: String?
    public let sampleRate: Double
    public let channelCount: Int
    public let decodedDurationSeconds: Double
    public let requestedQuality: StreamingQuality
    public let deliveryMethod: String
    public let downloadedAt: Date

    public init(
        track: DownloadTrackSnapshot,
        relativeFileName: String,
        fileSizeBytes: Int64,
        deliveredContainer: String,
        deliveredCodec: String?,
        sampleRate: Double,
        channelCount: Int,
        decodedDurationSeconds: Double,
        requestedQuality: StreamingQuality,
        deliveryMethod: String,
        downloadedAt: Date = Date()
    ) {
        self.id = track.id
        self.track = track
        self.relativeFileName = relativeFileName
        self.fileSizeBytes = max(0, fileSizeBytes)
        self.deliveredContainer = deliveredContainer
        self.deliveredCodec = deliveredCodec
        self.sampleRate = sampleRate
        self.channelCount = channelCount
        self.decodedDurationSeconds = decodedDurationSeconds
        self.requestedQuality = requestedQuality
        self.deliveryMethod = deliveryMethod
        self.downloadedAt = downloadedAt
    }

    public var formatSummary: String {
        var parts: [String] = []
        if !deliveredContainer.isEmpty {
            parts.append(deliveredContainer.uppercased())
        } else if let deliveredCodec, !deliveredCodec.isEmpty {
            parts.append(deliveredCodec.uppercased())
        }
        if sampleRate > 0 {
            parts.append(AudioMetadataFormatter.sampleRate(sampleRate))
        }
        if channelCount > 0 {
            parts.append(AudioMetadataFormatter.channels(channelCount))
        }
        return parts.joined(separator: " · ")
    }
}

// MARK: - Configuration, Aggregate Status & Results

public struct DownloadTransferConfiguration: Equatable, Hashable, Sendable {
    public let maxConcurrentDownloads: Int
    public let recoveryPolicy: StreamRecoveryPolicy
    public let progressReportIntervalSeconds: TimeInterval

    public static let `default` = DownloadTransferConfiguration()

    public init(
        maxConcurrentDownloads: Int = 3,
        recoveryPolicy: StreamRecoveryPolicy = .default,
        progressReportIntervalSeconds: TimeInterval = 0.15
    ) {
        self.maxConcurrentDownloads = min(max(1, maxConcurrentDownloads), 6)
        self.recoveryPolicy = recoveryPolicy
        self.progressReportIntervalSeconds = max(0.01, progressReportIntervalSeconds)
    }
}

/// Aggregate download status for any track, album, or playlist represented by raw Jellyfin item IDs.
public enum DownloadCollectionStatus: Equatable, Hashable, Sendable {
    case notDownloaded
    case downloading(completedCount: Int, totalCount: Int, activeCount: Int, pendingCount: Int, progress: Double?)
    case partiallyDownloaded(completedCount: Int, totalCount: Int)
    case failed(failedCount: Int, completedCount: Int, totalCount: Int)
    case downloaded(totalCount: Int, totalBytes: Int64)

    public var isFullyDownloaded: Bool {
        if case .downloaded = self { return true }
        return false
    }

    public var isTransferring: Bool {
        if case .downloading = self { return true }
        return false
    }
}

/// Result of enqueueing one or more tracks into the transfer queue.
public struct DownloadEnqueueResult: Equatable, Hashable, Sendable {
    public let enqueuedItemIDs: [String]
    public let alreadyQueuedItemIDs: [String]
    public let alreadyDownloadedItemIDs: [String]

    public static let empty = DownloadEnqueueResult(
        enqueuedItemIDs: [],
        alreadyQueuedItemIDs: [],
        alreadyDownloadedItemIDs: []
    )

    public init(
        enqueuedItemIDs: [String],
        alreadyQueuedItemIDs: [String],
        alreadyDownloadedItemIDs: [String]
    ) {
        self.enqueuedItemIDs = enqueuedItemIDs
        self.alreadyQueuedItemIDs = alreadyQueuedItemIDs
        self.alreadyDownloadedItemIDs = alreadyDownloadedItemIDs
    }
}

/// Immutable snapshot of all transfers, completed downloads, counts, progress, and storage usage
/// for the currently active account scope.
public struct DownloadTransferSummary: Equatable, Hashable, Sendable {
    public let scope: AccountScope?
    public let hasAttachedSession: Bool
    /// Identifies one failed activation, so a stale confirmation cannot reset a different account.
    public let manifestRecoveryID: UUID?
    public var manifestUnavailable: Bool { manifestRecoveryID != nil }
    private let transferIndices: [String: Int]
    private let downloadIndices: [String: Int]
    public private(set) var transfers: [DownloadTransferRecord]
    public let downloads: [DownloadedTrackRecord]
    public let availableItemIDs: Set<String>
    public let availableSongIDs: Set<Song.ID>
    public let activeCount: Int
    public let queuedCount: Int
    public let waitingForConnectionCount: Int
    public let pendingCount: Int
    public let failedCount: Int
    public let completedCount: Int
    public let totalDownloadedBytes: Int64
    public private(set) var totalPendingBytesReceived: Int64
    public let totalPendingExpectedBytes: Int64?
    public private(set) var overallPendingProgress: Double?

    public static let empty = DownloadTransferSummary(
        scope: nil,
        hasAttachedSession: false,
        transfers: [],
        downloads: [],
        availableItemIDs: []
    )

    public init(
        scope: AccountScope?,
        hasAttachedSession: Bool,
        transfers: [DownloadTransferRecord],
        downloads: [DownloadedTrackRecord],
        availableItemIDs: Set<String>,
        manifestRecoveryID: UUID? = nil
    ) {
        self.manifestRecoveryID = manifestRecoveryID
        self.scope = scope
        self.hasAttachedSession = hasAttachedSession
        transferIndices = Dictionary(transfers.indices.map { (transfers[$0].id, $0) }, uniquingKeysWith: { first, _ in first })
        downloadIndices = Dictionary(downloads.indices.map { (downloads[$0].id, $0) }, uniquingKeysWith: { first, _ in first })
        self.transfers = transfers
        self.downloads = downloads
        self.availableItemIDs = availableItemIDs
        // Build once on the transfer actor and share storage across progress updates.
        self.availableSongIDs = Set(availableItemIDs.lazy.map { "jf:" + $0 })

        var active = 0
        var queued = 0
        var waiting = 0
        var failed = 0
        var receivedSum: Int64 = 0
        var expectedSum: Int64 = 0
        var allPendingHaveKnownExpected = true

        for transfer in transfers {
            switch transfer.state {
            case .downloading, .validating:
                active += 1
            case .queued:
                queued += 1
            case .waitingForConnection:
                waiting += 1
            case .failed:
                failed += 1
            }

            if transfer.state.isPending {
                receivedSum += transfer.bytesReceived
                if let expected = transfer.expectedBytes, expected > 0 {
                    expectedSum += expected
                } else if let metaSize = transfer.track.sizeBytes, metaSize > 0,
                          transfer.requestedQuality == .maximum, transfer.negotiatedDeliveryMethod == nil {
                    expectedSum += metaSize
                } else {
                    allPendingHaveKnownExpected = false
                }
            }
        }

        self.activeCount = active
        self.queuedCount = queued
        self.waitingForConnectionCount = waiting
        self.pendingCount = active + queued + waiting
        self.failedCount = failed
        self.completedCount = downloads.count
        self.totalDownloadedBytes = downloads.reduce(0) { $0 + $1.fileSizeBytes }
        self.totalPendingBytesReceived = receivedSum
        self.totalPendingExpectedBytes = (allPendingHaveKnownExpected && expectedSum > 0) ? expectedSum : nil

        if self.pendingCount > 0, allPendingHaveKnownExpected, expectedSum > 0 {
            self.overallPendingProgress = min(1.0, max(0.0, Double(receivedSum) / Double(expectedSum)))
        } else {
            self.overallPendingProgress = nil
        }
    }

    /// Progress alone leaves ordering, expected sizes and download membership unchanged.
    mutating func updateProgress(for record: DownloadTransferRecord) {
        guard let index = transferIndices[record.id] else { return }
        totalPendingBytesReceived += record.bytesReceived - transfers[index].bytesReceived
        transfers[index] = record
        if let totalPendingExpectedBytes {
            overallPendingProgress = min(1, Double(totalPendingBytesReceived) / Double(totalPendingExpectedBytes))
        }
    }

    public func transfer(forItemID id: String) -> DownloadTransferRecord? {
        transferIndices[id].map { transfers[$0] }
    }

    public func downloadedRecord(forItemID id: String) -> DownloadedTrackRecord? {
        downloadIndices[id].map { downloads[$0] }
    }

    public func status(forItemIDs rawIDs: [String]) -> DownloadCollectionStatus {
        var uniqueIDs: [String] = []
        var seen = Set<String>()
        for raw in rawIDs {
            let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmed.isEmpty, seen.insert(trimmed).inserted {
                uniqueIDs.append(trimmed)
            }
        }
        guard !uniqueIDs.isEmpty else { return .notDownloaded }

        var completedCount = 0
        var totalBytes: Int64 = 0
        var activeCount = 0
        var pendingCount = 0
        var failedCount = 0
        var progressSum = 0.0
        var hasDeterminateProgress = false

        for id in uniqueIDs {
            if availableItemIDs.contains(id), let record = downloadedRecord(forItemID: id) {
                completedCount += 1
                totalBytes += record.fileSizeBytes
                progressSum += 1.0
                hasDeterminateProgress = true
            } else if let transfer = transfer(forItemID: id) {
                if transfer.state.isPending {
                    pendingCount += 1
                    if transfer.state.isActive {
                        activeCount += 1
                    }
                    if let frac = transfer.fractionCompleted {
                        progressSum += frac
                        hasDeterminateProgress = true
                    }
                } else if transfer.state == .failed {
                    failedCount += 1
                }
            }
        }

        if completedCount == uniqueIDs.count {
            return .downloaded(totalCount: uniqueIDs.count, totalBytes: totalBytes)
        }
        if pendingCount > 0 {
            let progress = hasDeterminateProgress
                ? min(1.0, max(0.0, progressSum / Double(uniqueIDs.count)))
                : nil
            return .downloading(
                completedCount: completedCount,
                totalCount: uniqueIDs.count,
                activeCount: activeCount,
                pendingCount: pendingCount,
                progress: progress
            )
        }
        if failedCount > 0 {
            return .failed(failedCount: failedCount, completedCount: completedCount, totalCount: uniqueIDs.count)
        }
        if completedCount > 0 {
            return .partiallyDownloaded(completedCount: completedCount, totalCount: uniqueIDs.count)
        }
        return .notDownloaded
    }
}

public enum DownloadTransferError: Error, LocalizedError, Equatable, Sendable {
    case noActiveScope
    case invalidScope
    case confirmationRequired
    case invalidFileName
    case storageFailure(String)

    public var errorDescription: String? {
        switch self {
        case .noActiveScope:
            return String(localized: "No account is active for offline downloads.")
        case .invalidScope:
            return String(localized: "The account identity is invalid for offline downloads.")
        case .confirmationRequired:
            return String(localized: "Explicit confirmation is required before deleting all downloads.")
        case .invalidFileName:
            return String(localized: "Rejected an invalid download file path.")
        case let .storageFailure(reason):
            return String(localized: "Offline download storage error: \(reason)")
        }
    }
}
