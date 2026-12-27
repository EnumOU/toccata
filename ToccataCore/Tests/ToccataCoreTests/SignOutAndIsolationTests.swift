import Foundation
import os
import Testing
@testable import ToccataCore

private struct TestHookError: Error {}

private final class LockedFlag: Sendable {
    private let box = OSAllocatedUnfairLock(initialState: false)
    var value: Bool {
        get { box.withLock { $0 } }
        set { box.withLock { $0 = newValue } }
    }
}

private final class LockedCounter: Sendable {
    private let box = OSAllocatedUnfairLock(initialState: 0)
    var value: Int { box.withLock { $0 } }
    func increment() { box.withLock { $0 += 1 } }
}

private final class LockedOrderRecorder: Sendable {
    private let box = OSAllocatedUnfairLock(initialState: [String]())
    var entries: [String] { box.withLock { $0 } }
    func append(_ entry: String) { box.withLock { $0.append(entry) } }
}

@Suite("Sign-Out Cleanup, Stale Callback Protection & Account Isolation")
struct SignOutAndIsolationTests {

    private func makeIsolatedTempDirectory() throws -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("toccata-issue8-tests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    @Test("Sign-out during active sync, transfers, and playback cancels tasks and clears all account state")
    func signOutDuringActiveWorkCancelsAndCleansEverything() async throws {
        let tempDir = try makeIsolatedTempDirectory()
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let epochTracker = SessionEpochTracker()
        let kvStore = InMemoryAccountKeyValueStore()
        let diagnostics = DiagnosticLogStore(isLoggingEnabled: true)
        let isolator = AccountStorageIsolator(
            rootDirectory: tempDir,
            keyValueStore: kvStore,
            epochTracker: epochTracker
        )
        let searchStore = AccountScopedSearchStore(
            epochTracker: epochTracker,
            storageIsolator: isolator,
            diagnostics: diagnostics
        )
        let widgetReloads = LockedCounter()
        let widgetFile = tempDir.appendingPathComponent("widget-snapshot.json")
        let widgetStore = WidgetStateStore(
            epochTracker: epochTracker,
            keyValueStore: kvStore,
            snapshotFileURL: widgetFile,
            diagnostics: diagnostics,
            onTimelineReloadNeeded: { widgetReloads.increment() }
        )

        // Account A signs in.
        let scopeA = AccountScope(serverID: "srv-alpha", userID: "user-alice")
        let tokenA = epochTracker.activate(scope: scopeA)
        searchStore.activate(token: tokenA)

        // Start active background tasks for sync, transfer, and playback.
        let syncCancelled = LockedFlag()
        let transferCancelled = LockedFlag()
        let playbackCancelled = LockedFlag()

        let syncTask = Task {
            do {
                try await Task.sleep(for: .seconds(30))
            } catch {
                syncCancelled.value = true
            }
        }
        let transferTask = Task {
            do {
                try await Task.sleep(for: .seconds(30))
            } catch {
                transferCancelled.value = true
            }
        }
        let playbackTask = Task {
            do {
                try await Task.sleep(for: .seconds(30))
            } catch {
                playbackCancelled.value = true
            }
        }

        epochTracker.registerSwiftTask(tokenA, kind: .sync, task: syncTask)
        epochTracker.registerSwiftTask(tokenA, kind: .transfer, task: transferTask)
        epochTracker.registerSwiftTask(tokenA, kind: .playback, task: playbackTask)
        #expect(epochTracker.activeTaskCount == 3)

        // Populate Account A state across search, widget, isolated storage, and diagnostics.
        #expect(searchStore.storeResults(
            query: "ambient",
            results: [AccountSearchResultItem(id: "s1", kind: .song, title: "Secret Track A", subtitle: "Artist A")],
            token: tokenA
        ))
        #expect(widgetStore.publish(
            trackTitle: "Secret Track A",
            artistName: "Artist A",
            albumTitle: "Private Album A",
            isPlaying: true,
            token: tokenA
        ))
        #expect(try isolator.saveValue(["album-a1"], forKey: "library.cache", token: tokenA))
        #expect(try isolator.writeFile(Data("alice-offline-metadata".utf8), filename: "metadata.bin", token: tokenA))
        diagnostics.recordSyncFailure(JellyfinClientError.httpError(500), itemType: .albums)
        #expect(diagnostics.snapshot().activeSyncErrors.count == 1)
        #expect(!diagnostics.snapshot().events.isEmpty)

        // Track cleanup hook execution order.
        let order = LockedOrderRecorder()
        let credentialsCleared = LockedFlag()
        let playbackStopped = LockedFlag()
        let syncHookCancelled = LockedFlag()
        let transferHookCancelled = LockedFlag()
        let serverLogoutNotified = LockedFlag()

        let coordinator = SignOutCoordinator(
            epochTracker: epochTracker,
            searchStore: searchStore,
            widgetStore: widgetStore,
            storageIsolator: isolator,
            diagnostics: diagnostics,
            hooks: SignOutHooks(
                cancelSync: { _ in
                    syncHookCancelled.value = true
                    order.append("cancelSync")
                },
                cancelActiveTransfers: { _ in
                    transferHookCancelled.value = true
                    order.append("cancelTransfers")
                },
                stopPlayback: {
                    playbackStopped.value = true
                    order.append("stopPlayback")
                },
                clearCredentials: { _ in
                    credentialsCleared.value = true
                    order.append("clearCredentials")
                },
                notifyServerLogout: { _ in
                    serverLogoutNotified.value = true
                    order.append("notifyServerLogout")
                }
            )
        )

        // Close the write gate before asynchronous teardown, then purge the captured scope.
        let invalidation = epochTracker.invalidateCurrentSession()
        #expect(!epochTracker.isValid(tokenA))
        let report = await coordinator.signOut(previousInvalidation: invalidation)
        #expect(epochTracker.currentEpoch == invalidation.newEpoch)

        // Allow cancelled tasks to observe cancellation.
        await syncTask.value
        await transferTask.value
        await playbackTask.value

        #expect(report.hadActiveAccount == true)
        #expect(report.newEpoch > report.previousEpoch)
        #expect(report.cancelledTaskCount == 3)
        #expect(report.isLocalCleanupComplete == true)
        #expect(report.failedLocalSteps.isEmpty)

        #expect(syncCancelled.value == true)
        #expect(transferCancelled.value == true)
        #expect(playbackCancelled.value == true)
        #expect(syncHookCancelled.value == true)
        #expect(transferHookCancelled.value == true)
        #expect(playbackStopped.value == true)
        #expect(credentialsCleared.value == true)
        #expect(serverLogoutNotified.value == true)
        #expect(order.entries == ["cancelSync", "cancelTransfers", "stopPlayback", "clearCredentials", "notifyServerLogout"])

        // Verify all account-scoped state is wiped.
        #expect(epochTracker.activeScope == nil)
        #expect(epochTracker.isValid(tokenA) == false)
        #expect(epochTracker.activeTaskCount == 0)
        #expect(searchStore.snapshot() == .empty)
        #expect(widgetStore.currentSnapshot() == nil)
        #expect(widgetStore.hasPersistedSnapshot() == false)
        #expect(widgetReloads.value >= 2)
        #expect(isolator.loadValue([String].self, forKey: "library.cache", scope: scopeA) == nil)
        let dirA = try isolator.directoryURL(for: scopeA)
        #expect(!FileManager.default.fileExists(atPath: dirA.path))
        #expect(diagnostics.snapshot().activeSyncErrors.isEmpty)
        #expect(diagnostics.snapshot().events.isEmpty)
    }

    @Test("Stale callbacks after sign-out or second-user sign-in cannot resurrect previous account data")
    func staleCallbacksCannotResurrectOldData() async throws {
        let tempDir = try makeIsolatedTempDirectory()
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let epochTracker = SessionEpochTracker()
        let kvStore = InMemoryAccountKeyValueStore()
        let diagnostics = DiagnosticLogStore(isLoggingEnabled: true)
        let isolator = AccountStorageIsolator(rootDirectory: tempDir, keyValueStore: kvStore, epochTracker: epochTracker)
        let searchStore = AccountScopedSearchStore(epochTracker: epochTracker, storageIsolator: isolator, diagnostics: diagnostics)
        let widgetStore = WidgetStateStore(epochTracker: epochTracker, keyValueStore: kvStore, diagnostics: diagnostics)

        let scopeA = AccountScope(serverID: "srv-1", userID: "user-a")
        let tokenA = epochTracker.activate(scope: scopeA)
        searchStore.activate(token: tokenA)

        let coordinator = SignOutCoordinator(
            epochTracker: epochTracker,
            searchStore: searchStore,
            widgetStore: widgetStore,
            storageIsolator: isolator,
            diagnostics: diagnostics
        )
        _ = await coordinator.signOut()

        // 1. Stale callbacks while signed out must be dropped.
        #expect(searchStore.storeResults(
            query: "stale-query",
            results: [AccountSearchResultItem(id: "old", kind: .song, title: "Old Song", subtitle: "Old Artist")],
            token: tokenA
        ) == false)
        #expect(searchStore.snapshot() == .empty)

        #expect(widgetStore.publish(
            trackTitle: "Old Song",
            artistName: "Old Artist",
            albumTitle: "Old Album",
            isPlaying: true,
            token: tokenA
        ) == false)
        #expect(widgetStore.currentSnapshot() == nil)
        #expect(widgetStore.hasPersistedSnapshot() == false)

        #expect(try isolator.saveValue(["resurrected"], forKey: "library.cache", token: tokenA) == false)
        #expect(try isolator.writeFile(Data("resurrected".utf8), filename: "stale.dat", token: tokenA) == false)
        #expect(isolator.loadValue([String].self, forKey: "library.cache", scope: scopeA) == nil)

        // Late task registration with stale token is immediately cancelled and rejected.
        let lateCancelFired = LockedFlag()
        let lateID = epochTracker.registerTask(tokenA, kind: .sync) {
            lateCancelFired.value = true
        }
        #expect(lateID == nil)
        #expect(lateCancelFired.value == true)

        // 2. Second user signs in; stale callbacks from User A still cannot touch User B's state!
        let scopeB = AccountScope(serverID: "srv-1", userID: "user-b")
        let tokenB = epochTracker.activate(scope: scopeB)
        searchStore.activate(token: tokenB)

        #expect(searchStore.storeResults(
            query: "jazz",
            results: [AccountSearchResultItem(id: "b1", kind: .album, title: "User B Album", subtitle: "Artist B")],
            token: tokenB
        ) == true)
        #expect(widgetStore.publish(
            trackTitle: "User B Track",
            artistName: "Artist B",
            albumTitle: "User B Album",
            isPlaying: true,
            token: tokenB
        ) == true)

        // Now fire stale User A callbacks against active User B session.
        #expect(searchStore.storeResults(
            query: "alice-leak",
            results: [AccountSearchResultItem(id: "a1", kind: .song, title: "Alice Leak", subtitle: "Alice")],
            token: tokenA
        ) == false)
        #expect(widgetStore.publish(
            trackTitle: "Alice Leak",
            artistName: "Alice",
            albumTitle: "Alice Album",
            isPlaying: true,
            token: tokenA
        ) == false)
        #expect(try isolator.saveValue(["alice-leak"], forKey: "library.cache", token: tokenA) == false)

        // Confirm User B state is completely intact and uncontaminated.
        let snapB = searchStore.snapshot()
        #expect(snapB.query == "jazz")
        #expect(snapB.results.map(\.id) == ["b1"])
        #expect(snapB.recentQueries == ["jazz"])
        #expect(widgetStore.currentSnapshot()?.trackTitle == "User B Track")

        // 3. Even if User A signs back in later, the old pre-sign-out tokenA has an older epoch and stays invalid!
        _ = await coordinator.signOut()
        let tokenA2 = epochTracker.activate(scope: scopeA)
        #expect(tokenA2.epoch > tokenA.epoch)
        #expect(epochTracker.isValid(tokenA) == false)
        #expect(epochTracker.isValid(tokenA2) == true)
        #expect(widgetStore.publish(
            trackTitle: "Pre-SignOut Ghost",
            artistName: "Ghost",
            albumTitle: "Ghost",
            isPlaying: true,
            token: tokenA
        ) == false)
        #expect(widgetStore.currentSnapshot() == nil)
    }

    @Test("Second user cannot access first user's persisted files, preferences, search history, widget state, or diagnostics")
    func secondUserIsolationAcrossSameAndDifferentServers() async throws {
        let tempDir = try makeIsolatedTempDirectory()
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let epochTracker = SessionEpochTracker()
        let kvStore = InMemoryAccountKeyValueStore()
        let diagnostics = DiagnosticLogStore(isLoggingEnabled: true)
        let isolator = AccountStorageIsolator(rootDirectory: tempDir, keyValueStore: kvStore, epochTracker: epochTracker)
        let searchStore = AccountScopedSearchStore(epochTracker: epochTracker, storageIsolator: isolator, diagnostics: diagnostics)
        let widgetStore = WidgetStateStore(epochTracker: epochTracker, keyValueStore: kvStore, diagnostics: diagnostics)

        let userA = AccountScope(serverID: "server-shared", userID: "user-1")
        let userB = AccountScope(serverID: "server-shared", userID: "user-2")
        let userSameIDOtherServer = AccountScope(serverID: "server-other", userID: "user-1")

        #expect(userA.storageKey != userB.storageKey)
        #expect(userA.storageKey != userSameIDOtherServer.storageKey)
        #expect(userA.description == "AccountScope(<redacted>)")
        #expect(!userA.description.contains("user-1"))
        #expect(!userA.description.contains("server-shared"))

        // User A writes persisted data without purging (testing partition isolation even before sign-out purge).
        let tokenA = epochTracker.activate(scope: userA)
        searchStore.activate(token: tokenA)
        #expect(try isolator.saveValue("alice-only", forKey: "pref.themeTag", token: tokenA))
        #expect(try isolator.writeFile(Data("alice-bytes".utf8), filename: "cache.json", token: tokenA))
        #expect(searchStore.storeResults(query: "alice favorite", results: [], token: tokenA))
        #expect(widgetStore.publish(trackTitle: "Alice Song", artistName: "A", albumTitle: "AA", isPlaying: true, token: tokenA))

        // Switch active scope directly to User B (verifying partition isolation even if files remained on disk).
        let tokenB = epochTracker.activate(scope: userB)
        searchStore.activate(token: tokenB)
        #expect(isolator.loadActiveValue(String.self, forKey: "pref.themeTag") == nil)
        #expect(try isolator.readActiveFile(filename: "cache.json") == nil)
        #expect(searchStore.snapshot().recentQueries.isEmpty)
        #expect(widgetStore.currentSnapshot() == nil)

        // Same userID on a different server must also be isolated.
        let tokenOtherServer = epochTracker.activate(scope: userSameIDOtherServer)
        searchStore.activate(token: tokenOtherServer)
        #expect(isolator.loadActiveValue(String.self, forKey: "pref.themeTag") == nil)
        #expect(try isolator.readActiveFile(filename: "cache.json") == nil)
        #expect(widgetStore.currentSnapshot() == nil)

        // Path traversal filenames are rejected.
        #expect(throws: AccountStorageError.invalidFilename) {
            _ = try isolator.fileURL(for: userB, filename: "../escape.json")
        }
        #expect(throws: AccountStorageError.invalidFilename) {
            _ = try isolator.fileURL(for: userB, filename: "nested/file.json")
        }
    }

    @Test("Sign-out is non-short-circuiting: remote logout or individual hook failures never skip remaining cleanup")
    func signOutDoesNotShortCircuitOnHookFailure() async throws {
        let tempDir = try makeIsolatedTempDirectory()
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let epochTracker = SessionEpochTracker()
        let kvStore = InMemoryAccountKeyValueStore()
        let diagnostics = DiagnosticLogStore(isLoggingEnabled: true)
        let isolator = AccountStorageIsolator(rootDirectory: tempDir, keyValueStore: kvStore, epochTracker: epochTracker)
        let searchStore = AccountScopedSearchStore(epochTracker: epochTracker, storageIsolator: isolator)
        let widgetStore = WidgetStateStore(epochTracker: epochTracker, keyValueStore: kvStore)

        let scope = AccountScope(serverID: "srv-1", userID: "user-1")
        let token = epochTracker.activate(scope: scope)
        #expect(widgetStore.publish(trackTitle: "Playing", artistName: "A", albumTitle: "B", isPlaying: true, token: token))
        #expect(searchStore.storeResults(query: "test", results: [], token: token))

        // Case 1: Remote logout fails (e.g. offline), all local steps succeed -> local cleanup still complete.
        let offlineCoordinator = SignOutCoordinator(
            epochTracker: epochTracker,
            searchStore: searchStore,
            widgetStore: widgetStore,
            storageIsolator: isolator,
            diagnostics: diagnostics,
            hooks: SignOutHooks(
                stopPlayback: {},
                clearCredentials: { _ in },
                notifyServerLogout: { _ in throw TestHookError() }
            )
        )
        let offlineReport = await offlineCoordinator.signOut()
        #expect(offlineReport.isLocalCleanupComplete == true)
        #expect(offlineReport.stepResults.contains(.init(step: .notifyServerLogout, outcome: .failed)))
        #expect(widgetStore.hasPersistedSnapshot() == false)
        #expect(searchStore.snapshot() == .empty)

        // Case 2: A local hook (`cancelSync`) throws -> remaining local hooks still run and report flags failure.
        let token2 = epochTracker.activate(scope: scope)
        #expect(widgetStore.publish(trackTitle: "Playing 2", artistName: "A", albumTitle: "B", isPlaying: true, token: token2))
        let credsClearedAfterFailure = LockedFlag()
        let playbackStoppedAfterFailure = LockedFlag()

        let partialFailureCoordinator = SignOutCoordinator(
            epochTracker: epochTracker,
            searchStore: searchStore,
            widgetStore: widgetStore,
            storageIsolator: isolator,
            diagnostics: diagnostics,
            hooks: SignOutHooks(
                cancelSync: { _ in throw TestHookError() },
                stopPlayback: { playbackStoppedAfterFailure.value = true },
                clearCredentials: { _ in credsClearedAfterFailure.value = true }
            )
        )
        let partialReport = await partialFailureCoordinator.signOut()
        #expect(partialReport.isLocalCleanupComplete == false)
        #expect(partialReport.failedLocalSteps == [.cancelSync])
        #expect(playbackStoppedAfterFailure.value == true)
        #expect(credsClearedAfterFailure.value == true)
        #expect(widgetStore.hasPersistedSnapshot() == false)
    }

    @Test("Concurrent sign-out calls serialize safely and UserDefaults-backed isolation purges cleanly")
    func concurrentSignOutAndUserDefaultsPersistence() async throws {
        let tempDir = try makeIsolatedTempDirectory()
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let suiteName = "app.toccata.tests.issue8.\(UUID().uuidString)"
        let defaultsStore = try #require(UserDefaultsAccountKeyValueStore(suiteName: suiteName))
        defer { UserDefaults(suiteName: suiteName)?.removePersistentDomain(forName: suiteName) }

        let epochTracker = SessionEpochTracker()
        let isolator = AccountStorageIsolator(rootDirectory: tempDir, keyValueStore: defaultsStore, epochTracker: epochTracker)
        let searchStore = AccountScopedSearchStore(epochTracker: epochTracker, storageIsolator: isolator)
        let widgetStore = WidgetStateStore(epochTracker: epochTracker, keyValueStore: defaultsStore)

        let scopeA = AccountScope(serverID: "srv-ud", userID: "user-ud-a")
        let tokenA = epochTracker.activate(scope: scopeA)
        searchStore.activate(token: tokenA)
        #expect(searchStore.storeResults(query: "ambient works", results: [], token: tokenA))
        #expect(widgetStore.publish(trackTitle: "Track UD", artistName: "Artist", albumTitle: "Album", isPlaying: true, token: tokenA))
        #expect(try isolator.saveValue("persisted-a", forKey: "state", token: tokenA))

        let coordinator = SignOutCoordinator(
            epochTracker: epochTracker,
            searchStore: searchStore,
            widgetStore: widgetStore,
            storageIsolator: isolator
        )

        async let first = coordinator.signOut()
        async let second = coordinator.signOut()
        let (r1, r2) = await (first, second)

        #expect(r1.isLocalCleanupComplete == true)
        #expect(r2.isLocalCleanupComplete == true)
        #expect(r1.hadActiveAccount != r2.hadActiveAccount)
        #expect(defaultsStore.allKeys(withPrefix: AccountStorageIsolator.keyNamespacePrefix).isEmpty)
        #expect(widgetStore.hasPersistedSnapshot() == false)
    }
}
