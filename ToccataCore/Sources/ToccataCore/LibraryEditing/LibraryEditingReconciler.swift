import Foundation
import os

// MARK: - Reconciliation Outcomes

public enum PlaylistAddReconciliation: Equatable, Sendable {
    case alreadyApplied(addedEntryIDs: [String])
    case partiallyApplied(addedEntryIDs: [String], remainingTrackIDs: [String])
    case notApplied(remainingTrackIDs: [String])
}

public enum PlaylistRemoveReconciliation: Equatable, Sendable {
    case alreadyApplied
    case notApplied
}

public enum PlaylistMoveReconciliation: Equatable, Sendable {
    case alreadyApplied(finalIndex: Int)
    case notApplied(currentIndex: Int, targetIndex: Int)
    case entryMissing
}

public struct CollectionMembershipDelta: Equatable, Sendable {
    public let alreadySatisfiedAlbumIDs: [String]
    public let remainingAlbumIDs: [String]

    public var isFullySatisfied: Bool { remainingAlbumIDs.isEmpty }

    public init(alreadySatisfiedAlbumIDs: [String], remainingAlbumIDs: [String]) {
        self.alreadySatisfiedAlbumIDs = alreadySatisfiedAlbumIDs
        self.remainingAlbumIDs = remainingAlbumIDs
    }
}

// MARK: - Pure Authoritative State Reconciler

/// Deterministic reconciliation rules that compare fresh authoritative Jellyfin state
/// against a pre-write baseline before any uncertain write is retried.
public enum LibraryEditingReconciler: Sendable {

    /// Reconciles an uncertain `POST /Playlists/{id}/Items` add against fresh server entries.
    ///
    /// Uses newly created `PlaylistItemId` values (absent from `baseline`) so intentional
    /// duplicate additions of a song already in the playlist are detected accurately without
    /// risking an accidental extra copy on retry.
    public static func reconcilePlaylistAdd(
        baseline: [ServerPlaylistEntry],
        after: [ServerPlaylistEntry],
        requestedTrackIDs: [String]
    ) -> PlaylistAddReconciliation {
        let (added, remainingTrackIDs) = matchPlaylistAdd(
            baseline: baseline, after: after, requestedTrackIDs: requestedTrackIDs
        )
        let matchedEntryIDs = added.map(\.playlistItemID)
        if remainingTrackIDs.isEmpty {
            return .alreadyApplied(addedEntryIDs: matchedEntryIDs)
        }
        if matchedEntryIDs.isEmpty {
            return .notApplied(remainingTrackIDs: remainingTrackIDs)
        }
        return .partiallyApplied(addedEntryIDs: matchedEntryIDs, remainingTrackIDs: remainingTrackIDs)
    }

    static func matchPlaylistAdd(
        baseline: [ServerPlaylistEntry],
        after: [ServerPlaylistEntry],
        requestedTrackIDs: [String]
    ) -> (added: [ServerPlaylistEntry], remaining: [String]) {
        let baselineEntryIDs = Set(baseline.map { JellyfinIdentity.normalize($0.playlistItemID) })
        var newEntries = after.filter { !baselineEntryIDs.contains(JellyfinIdentity.normalize($0.playlistItemID)) }

        // Fallback if a non-standard server returned non-unique entry IDs matching track IDs:
        // inspect appended suffix entries beyond baseline count.
        if baseline.contains(where: { PlaylistOccurrenceOrder.isLocal($0.id) }) ||
            after.contains(where: { PlaylistOccurrenceOrder.isLocal($0.id) }) {
            // A new duplicate can change the local IDs of all earlier occurrences.
            // Count only additions beyond the original track multiplicities.
            var remaining = baseline.reduce(into: [String: Int]()) { counts, entry in
                counts[JellyfinIdentity.normalize(entry.trackID), default: 0] += 1
            }
            newEntries = after.filter { entry in
                let id = JellyfinIdentity.normalize(entry.trackID)
                guard remaining[id, default: 0] > 0 else { return true }
                remaining[id, default: 0] -= 1
                return false
            }
        } else if newEntries.isEmpty, after.count > baseline.count {
            newEntries = Array(after.dropFirst(baseline.count))
        }

        var available = newEntries
        var added: [ServerPlaylistEntry] = []
        var remainingTrackIDs: [String] = []

        for requested in requestedTrackIDs {
            if let matchIndex = available.firstIndex(where: {
                LibraryEditingIDResolver.idsMatch($0.trackID, requested)
            }) {
                let matched = available.remove(at: matchIndex)
                added.append(matched)
            } else {
                remainingTrackIDs.append(requested)
            }
        }

        return (added, remainingTrackIDs)
    }

    /// Reconciles an uncertain `DELETE /Playlists/{id}/Items?EntryIds=...` removal for a single
    /// occurrence (`PlaylistItemId`). Other duplicate copies of the same track are unaffected.
    public static func reconcilePlaylistRemove(
        after: [ServerPlaylistEntry],
        targetEntryID: String
    ) -> PlaylistRemoveReconciliation {
        let stillExists = after.contains {
            LibraryEditingIDResolver.idsMatch($0.playlistItemID, targetEntryID)
        }
        return stillExists ? .notApplied : .alreadyApplied
    }

    /// Reconciles an uncertain `POST /Playlists/{id}/Items/{entryId}/Move/{newIndex}` reorder.
    public static func reconcilePlaylistMove(
        after: [ServerPlaylistEntry],
        targetEntryID: String,
        targetIndex: Int
    ) -> PlaylistMoveReconciliation {
        guard let currentIndex = after.firstIndex(where: {
            LibraryEditingIDResolver.idsMatch($0.playlistItemID, targetEntryID)
        }) else {
            return .entryMissing
        }
        let clampedTarget = min(max(0, targetIndex), max(0, after.count - 1))
        if currentIndex == clampedTarget {
            return .alreadyApplied(finalIndex: currentIndex)
        }
        return .notApplied(currentIndex: currentIndex, targetIndex: clampedTarget)
    }

    /// Reconciles an uncertain `POST /Playlists` creation by locating a newly created playlist ID
    /// absent from `beforeIDs` whose normalized title matches `requestedName`.
    public static func reconcilePlaylistCreate(
        beforeIDs: Set<String>,
        afterPlaylists: [ServerPlaylistMetadata],
        requestedName: String
    ) -> ServerPlaylistMetadata? {
        let normalizedBefore = Set(beforeIDs.map(JellyfinIdentity.normalize))
        let targetName = normalizedTitle(requestedName)
        return afterPlaylists.first { candidate in
            !normalizedBefore.contains(JellyfinIdentity.normalize(candidate.id))
                && normalizedTitle(candidate.name) == targetName
        }
    }

    /// Checks whether playlist metadata on the server already matches the requested update.
    public static func isPlaylistMetadataApplied(
        after: ServerPlaylistMetadata,
        requestedName: String?,
        requestedIsPublic: Bool?,
        requestedOverview: String?
    ) -> Bool {
        if let requestedName {
            guard normalizedTitle(after.name) == normalizedTitle(requestedName) else { return false }
        }
        if let requestedIsPublic {
            guard after.isPublic == requestedIsPublic else { return false }
        }
        if let requestedOverview {
            let expected = requestedOverview.trimmingCharacters(in: .whitespacesAndNewlines)
            let actual = (after.overview ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            guard actual == expected else { return false }
        }
        return true
    }

    /// Reconciles an uncertain `POST /Collections` creation by locating a newly created collection ID
    /// absent from `beforeIDs` whose normalized title matches `requestedName`.
    public static func reconcileCollectionCreate(
        beforeIDs: Set<String>,
        afterCollections: [ServerCollectionMetadata],
        requestedName: String
    ) -> ServerCollectionMetadata? {
        let normalizedBefore = Set(beforeIDs.map(JellyfinIdentity.normalize))
        let targetName = normalizedTitle(requestedName)
        return afterCollections.first { candidate in
            !normalizedBefore.contains(JellyfinIdentity.normalize(candidate.id))
                && normalizedTitle(candidate.name) == targetName
        }
    }

    /// Checks whether collection metadata on the server already matches the requested update.
    public static func isCollectionMetadataApplied(
        after: ServerCollectionMetadata,
        requestedName: String?,
        requestedOverview: String?
    ) -> Bool {
        if let requestedName {
            guard normalizedTitle(after.name) == normalizedTitle(requestedName) else { return false }
        }
        if let requestedOverview {
            let expected = requestedOverview.trimmingCharacters(in: .whitespacesAndNewlines)
            let actual = (after.overview ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            guard actual == expected else { return false }
        }
        return true
    }

    /// Computes which requested album IDs are already present in a collection and which still need adding.
    public static func reconcileCollectionAdd(
        afterAlbums: [ServerCollectionAlbumEntry],
        requestedAlbumIDs: [String]
    ) -> CollectionMembershipDelta {
        let present = Set(afterAlbums.map { JellyfinIdentity.normalize($0.albumID) })
        var alreadyPresent: [String] = []
        var remaining: [String] = []
        var seenRequested: Set<String> = []

        for albumID in requestedAlbumIDs {
            let norm = JellyfinIdentity.normalize(albumID)
            guard seenRequested.insert(norm).inserted else { continue }
            if present.contains(norm) {
                alreadyPresent.append(albumID)
            } else {
                remaining.append(albumID)
            }
        }
        return CollectionMembershipDelta(
            alreadySatisfiedAlbumIDs: alreadyPresent,
            remainingAlbumIDs: remaining
        )
    }

    /// Computes which requested album IDs have already been removed from a collection and which are still present.
    public static func reconcileCollectionRemove(
        afterAlbums: [ServerCollectionAlbumEntry],
        requestedAlbumIDs: [String]
    ) -> CollectionMembershipDelta {
        let present = Set(afterAlbums.map { JellyfinIdentity.normalize($0.albumID) })
        var alreadyRemoved: [String] = []
        var remaining: [String] = []
        var seenRequested: Set<String> = []

        for albumID in requestedAlbumIDs {
            let norm = JellyfinIdentity.normalize(albumID)
            guard seenRequested.insert(norm).inserted else { continue }
            if present.contains(norm) {
                remaining.append(albumID)
            } else {
                alreadyRemoved.append(albumID)
            }
        }
        return CollectionMembershipDelta(
            alreadySatisfiedAlbumIDs: alreadyRemoved,
            remainingAlbumIDs: remaining
        )
    }

    /// Checks whether a custom primary cover upload is already reflected by a changed server image tag.
    public static func isCoverUploadApplied(beforeTag: String?, afterTag: String?) -> Bool {
        guard let afterTag = afterTag?.trimmingCharacters(in: .whitespacesAndNewlines), !afterTag.isEmpty else {
            return false
        }
        let normalizedBefore = beforeTag?.trimmingCharacters(in: .whitespacesAndNewlines)
        return normalizedBefore != afterTag
    }

    /// Checks whether a custom primary cover deletion is reflected by an absent image tag.
    public static func isCoverDeletionApplied(afterTag: String?) -> Bool {
        let trimmed = afterTag?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return trimmed.isEmpty
    }

    private static func normalizedTitle(_ raw: String) -> String {
        raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    }
}

// MARK: - Account-Scoped Last-Used Playlist Store

/// Persists the last-used playlist per `(serverID, userID)` scope under a SHA-256 scope key.
///
/// Privacy & security:
/// - Never stores server URLs, hostnames, usernames, tokens, or raw server/user IDs on disk.
/// - Strictly isolated across accounts and cleared on sign-out.
public final class LastUsedPlaylistStore: Sendable {
    public static let keyPrefix = "toccata.libraryEditing.lastUsedPlaylist."

    private let store: any AccountKeyValueStore
    private let lock = OSAllocatedUnfairLock()

    public init(store: any AccountKeyValueStore = UserDefaultsAccountKeyValueStore()) {
        self.store = store
    }

    public func load(for scope: LibraryScope) -> LastUsedPlaylistRecord? {
        let key = storageKey(for: scope)
        return lock.withLock {
            guard let data = store.data(forKey: key) else { return nil }
            return try? JSONDecoder().decode(LastUsedPlaylistRecord.self, from: data)
        }
    }

    public func save(_ record: LastUsedPlaylistRecord, for scope: LibraryScope) {
        let key = storageKey(for: scope)
        guard let data = try? JSONEncoder().encode(record) else { return }
        lock.withLock {
            store.set(data, forKey: key)
        }
    }

    public func clear(for scope: LibraryScope) {
        let key = storageKey(for: scope)
        lock.withLock {
            store.set(nil, forKey: key)
        }
    }

    public func clearAll() {
        lock.withLock {
            store.removeAllKeys(withPrefix: Self.keyPrefix)
        }
    }

    public func storageKey(for scope: LibraryScope) -> String {
        let accountScope = AccountScope(serverID: scope.serverID, userID: scope.userID)
        return "\(Self.keyPrefix)\(accountScope.storageKey)"
    }
}
