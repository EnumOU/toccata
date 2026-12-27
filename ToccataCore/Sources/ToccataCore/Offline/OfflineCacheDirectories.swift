import Foundation

/// Scoped to a single store actor. Keep the public AccountScope and account
/// lifecycle untouched while using the downloads spelling for Jellyfin UUIDs.
struct OfflineCacheDirectories {
    private var resolved: [String: String] = [:]
    private var aliases: [String: Set<String>] = [:]

    mutating func key(for scope: AccountScope, root: URL) -> String {
        if let key = resolved[scope.storageKey] { return key }
        guard let server = JellyfinIdentity.uuidForms(scope.serverID), let user = JellyfinIdentity.uuidForms(scope.userID) else {
            // Opaque identifiers may be case-sensitive or contain meaningful dashes.
            resolved[scope.storageKey] = scope.storageKey
            return scope.storageKey
        }
        let key = AccountScope(serverID: server[0], userID: user[0]).storageKey
        let variants = Set(server.flatMap { serverID in
            user.map { AccountScope(serverID: serverID, userID: $0).storageKey }
        })
        if aliases[key] == nil {
            Self.migrateSingleDirectory(variants: variants, to: key, root: root)
        }
        aliases[key, default: []].formUnion(variants)
        for variant in variants { resolved[variant] = key }
        return key
    }

    /// Purge every recognized spelling so a subsequent restart cannot restore
    /// an older copy of an account that has already been cleared.
    func purge(_ key: String, root: URL) throws {
        var failure: Error?
        for variant in aliases[key] ?? [key] {
            let url = root.appending(path: "accounts/\(variant)", directoryHint: .notDirectory)
            do { try FileManager.default.removeItem(at: url) }
            catch CocoaError.fileNoSuchFile { continue }
            catch { failure = error }
        }
        if let failure { throw failure }
    }

    private static func migrateSingleDirectory(variants: Set<String>, to key: String, root: URL) {
        let parent = root.appending(path: "accounts", directoryHint: .isDirectory)
        let destination = parent.appending(path: key, directoryHint: .isDirectory)
        let files = FileManager.default
        guard !files.fileExists(atPath: destination.path) else { return }
        var source: URL?
        for variant in variants where variant != key {
            let url = parent.appending(path: variant, directoryHint: .notDirectory)
            guard files.fileExists(atPath: url.path) else { continue }
            // Never merge competing indexes or follow a legacy symlink.
            guard source == nil,
                  let attributes = try? files.attributesOfItem(atPath: url.path),
                  attributes[.type] as? FileAttributeType == .typeDirectory else { return }
            source = url
        }
        // Both paths share a parent. A failed rename leaves the old cache alone.
        if let source { try? files.moveItem(at: source, to: destination) }
    }
}
