import CryptoKit
import Foundation

/// Some servers return the track ID as PlaylistItemId for every copy. A move
/// by that ID could change the wrong row. Bind such rows to this exact order.
enum PlaylistOccurrenceOrder {
    private static let prefix = "occurrence:"

    static func isLocal(_ id: String) -> Bool { id.hasPrefix(prefix) }

    static func identify(_ entries: [ServerPlaylistEntry]) -> [ServerPlaylistEntry] {
        var seen = Set<String>()
        var ambiguous = Set<String>()
        for entry in entries {
            let key = JellyfinIdentity.normalize(entry.playlistItemID)
            if !seen.insert(key).inserted { ambiguous.insert(key) }
        }
        guard !ambiguous.isEmpty else { return entries }
        let order = entries.map { [$0.trackID, $0.playlistItemID] }
        let data = (try? JSONEncoder().encode(order)) ?? Data()
        let revision = SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
        return entries.enumerated().map { index, entry in
            guard ambiguous.contains(JellyfinIdentity.normalize(entry.playlistItemID)) else { return entry }
            return ServerPlaylistEntry(
                playlistItemID: "\(prefix)\(revision):\(index)", trackID: entry.trackID,
                position: entry.position, title: entry.title, artist: entry.artist,
                albumTitle: entry.albumTitle, albumID: entry.albumID, durationSeconds: entry.durationSeconds
            )
        }
    }

    /// The unfiltered inventory must agree with the visible rows before a full-order
    /// update. This protects tracks hidden by permissions and stale selections.
    static func changing(_ id: String, to index: Int?, in entries: [ServerPlaylistEntry],
                         inventory: [String]?) throws -> [String] {
        guard isLocal(id), let oldIndex = entries.firstIndex(where: { $0.id == id }) else {
            throw LibraryEditingError.entryNotFound
        }
        guard var ids = inventory, ids.elementsEqual(entries.map(\.trackID), by: LibraryEditingIDResolver.idsMatch) else {
            throw LibraryEditingError.uncertainOutcomeUnresolved
        }
        let item = ids.remove(at: oldIndex)
        if let index { ids.insert(item, at: min(ids.count, max(0, index))) }
        return ids
    }
}
