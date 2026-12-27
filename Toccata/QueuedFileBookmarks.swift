import Foundation
import ToccataCore

/// Keep access to user-selected files separate from the queue's opaque media IDs.
/// Only currently queued imports need a bookmark after the app exits.
struct QueuedFileBookmarks {
    let storage: any AccountKeyValueStore

    private struct Record: Codable {
        let bookmark: Data
        let duration: Double
    }

    private func prefix(_ scope: QueuePersistenceScope) -> String {
        "toccata.playbackFiles." + scope.storageKey + "."
    }

    func save(_ item: ImportedLocalAudio, for scope: QueuePersistenceScope) throws {
        #if os(macOS)
        let options: URL.BookmarkCreationOptions = [.withSecurityScope, .securityScopeAllowOnlyReadAccess]
        #else
        let options: URL.BookmarkCreationOptions = .minimalBookmark
        #endif
        let data = try item.url.bookmarkData(options: options, includingResourceValuesForKeys: nil, relativeTo: nil)
        let record = Record(bookmark: data, duration: item.duration)
        storage.set(try PropertyListEncoder().encode(record), forKey: prefix(scope) + item.id)
    }

    func resolve(_ id: String, for scope: QueuePersistenceScope) -> ImportedLocalAudio? {
        guard id.hasPrefix("local-import:"), let data = storage.data(forKey: prefix(scope) + id),
              let record = try? PropertyListDecoder().decode(Record.self, from: data),
              record.duration.isFinite, record.duration > 0 else { return nil }
        #if os(macOS)
        let options: URL.BookmarkResolutionOptions = [.withSecurityScope, .withoutUI, .withoutMounting]
        #else
        let options: URL.BookmarkResolutionOptions = [.withoutUI]
        #endif
        var stale = false
        guard let url = try? URL(resolvingBookmarkData: record.bookmark, options: options,
                                 relativeTo: nil, bookmarkDataIsStale: &stale), url.isFileURL else { return nil }
        return ImportedLocalAudio(id: id, title: url.deletingPathExtension().lastPathComponent,
                                  url: url, duration: record.duration)
    }

    func prune(for scope: QueuePersistenceScope, keeping ids: Set<String>) {
        let keyPrefix = prefix(scope)
        for key in storage.allKeys(withPrefix: keyPrefix) where !ids.contains(String(key.dropFirst(keyPrefix.count))) {
            storage.set(nil, forKey: key)
        }
    }

    func clear(for scope: QueuePersistenceScope) {
        storage.removeAllKeys(withPrefix: prefix(scope))
    }
}
