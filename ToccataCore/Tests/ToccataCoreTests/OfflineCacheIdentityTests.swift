import Foundation
import Testing
@testable import ToccataCore

@Suite("Offline cache account identity")
struct OfflineCacheIdentityTests {
    private let server = "58B1A34C-CDED-40B9-B659-4AAEF09087D6"
    private let user = "520E594A-C2E5-4A90-9A91-CCFD68526C18"
    private var legacy: AccountScope { AccountScope(serverID: server, userID: user) }
    private var compact: AccountScope {
        AccountScope(serverID: JellyfinIdentity.normalize(server), userID: JellyfinIdentity.normalize(user))
    }
    private var alternate: AccountScope { AccountScope(serverID: server.lowercased(), userID: user) }

    private struct Validator: StreamCacheFileValidator {
        func validate(_ context: StreamCacheValidationContext) -> Bool { context.bytesWritten == 4 }
    }

    private func root() throws -> URL {
        let url = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: false)
        return url
    }

    @Test func legacyStreamMigratesAndPurgeInvalidatesOtherSpellings() async throws {
        let directory = try root()
        defer { try? FileManager.default.removeItem(at: directory) }
        let source = directory.appending(path: "track.mp3")
        try Data([1, 2, 3, 4]).write(to: source)
        let descriptor = StreamCacheRequestDescriptor(scope: compact, trackID: "one", variant: .direct(container: "mp3", codec: "mp3"))
        let old = StreamCacheStore(rootDirectory: directory, validator: Validator())
        _ = try #require(try await old.storeValidatedFile(from: source, descriptor: descriptor))
        // Recreate a pre-migration account directory, including its index and audio.
        let original = directory.appending(path: "accounts/\(compact.storageKey)")
        let previous = directory.appending(path: "accounts/\(legacy.storageKey)")
        try FileManager.default.moveItem(at: original, to: previous)
        let cache = StreamCacheStore(rootDirectory: directory, validator: Validator())
        #expect(await cache.cachedTrackIDs(for: alternate) == ["one"])
        #expect(await cache.cachedTrackIDs(for: compact) == ["one"])
        #expect(!FileManager.default.fileExists(atPath: previous.path))
        let generation = await cache.currentGeneration(for: compact)
        try await cache.purge(scope: legacy)
        #expect(await cache.currentGeneration(for: compact) != generation)
        #expect(await cache.cachedTrackIDs(for: alternate).isEmpty)
        #expect(!FileManager.default.fileExists(atPath: original.path))
    }

    @Test func artworkPurgeRejectsLateWritesAndKeepsOtherAccounts() async throws {
        let directory = try root()
        defer { try? FileManager.default.removeItem(at: directory) }
        let art = OfflineArtworkStore(rootDirectory: directory)
        let bytes = Data(base64Encoded: "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAIAAACQd1PeAAAADElEQVR4nGP4z8AAAAMBAQDJ/pLvAAAAAElFTkSuQmCC")!
        let other = AccountScope(serverID: server, userID: UUID().uuidString)
        for scope in [legacy, other] {
            _ = try #require(try await art.store(imageData: bytes, itemID: "cover", kind: .album, imageTag: nil, pixelSize: 600, scope: scope))
        }
        let reopened = OfflineArtworkStore(rootDirectory: directory)
        #expect(await reopened.stats(for: compact).entryCount == 1)
        let generation = await reopened.currentGeneration(for: legacy)
        try await reopened.purge(scope: alternate)
        let late = try await reopened.store(imageData: bytes, itemID: "late", kind: .album, imageTag: nil, pixelSize: 600,
                                            scope: legacy, expectedGeneration: generation)
        #expect(late == nil)
        #expect(await reopened.stats(for: legacy).entryCount == 0)
        #expect(await reopened.stats(for: other).entryCount == 1)
    }
}

extension OfflineCacheIdentityTests {
    @Test func competingLegacyCopiesAreNeverMergedOrResurrected() async throws {
        let directory = try root()
        let fm = FileManager.default
        defer { try? fm.removeItem(at: directory) }
        let accounts = directory.appending(path: "accounts")
        let variants = [legacy, alternate].map { accounts.appending(path: $0.storageKey) }
        for variant in variants {
            try fm.createDirectory(at: variant, withIntermediateDirectories: true)
            try Data([42]).write(to: variant.appending(path: "old"))
        }
        let cache = OfflineArtworkStore(rootDirectory: directory)
        #expect(await cache.stats(for: compact).entryCount == 0)
        #expect(!fm.fileExists(atPath: accounts.appending(path: compact.storageKey).path))
        for variant in variants { #expect(fm.fileExists(atPath: variant.appending(path: "old").path)) }
        try await cache.purge(scope: compact)
        for variant in variants { #expect(!fm.fileExists(atPath: variant.path)) }
    }

    @Test func legacySymlinkIsNotAdopted() throws {
        let directory = try root()
        let fm = FileManager.default
        defer { try? fm.removeItem(at: directory) }
        let accounts = directory.appending(path: "accounts")
        let unrelated = directory.appending(path: "other")
        try fm.createDirectory(at: accounts, withIntermediateDirectories: false)
        try fm.createDirectory(at: unrelated, withIntermediateDirectories: false)
        try fm.createSymbolicLink(at: accounts.appending(path: legacy.storageKey), withDestinationURL: unrelated)
        var directories = OfflineCacheDirectories()
        let key = directories.key(for: compact, root: directory)
        #expect(!fm.fileExists(atPath: accounts.appending(path: key).path))
        try directories.purge(key, root: directory)
        #expect(fm.fileExists(atPath: unrelated.path))
    }

    @Test func opaqueAndMalformedIDsStayDistinct() throws {
        let directory = try root()
        defer { try? FileManager.default.removeItem(at: directory) }
        var directories = OfflineCacheDirectories()
        for id in ["A-B", "ab", "Unknown", user + "-", String(user.dropLast()) + "Z"] {
            let scope = AccountScope(serverID: server, userID: id)
            #expect(directories.key(for: scope, root: directory) == scope.storageKey)
        }
        #expect(directories.key(for: legacy, root: directory) == DownloadAccountKey(scope: legacy)?.directoryKey)
    }
}
