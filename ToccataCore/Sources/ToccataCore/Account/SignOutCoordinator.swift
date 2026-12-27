import Foundation

/// Outcome of a single step executed during sign-out.
public struct SignOutStepResult: Hashable, Sendable, Codable {
    public let step: SignOutCleanupStep
    public let outcome: CleanupStepOutcome

    public init(step: SignOutCleanupStep, outcome: CleanupStepOutcome) {
        self.step = step
        self.outcome = outcome
    }
}

/// Structured summary returned after a sign-out cleanup pass completes.
/// Contains only non-identifying counters and step outcomes.
public struct SignOutReport: Hashable, Sendable, Codable {
    public let previousEpoch: UInt64
    public let newEpoch: UInt64
    public let hadActiveAccount: Bool
    public let cancelledTaskCount: Int
    public let stepResults: [SignOutStepResult]

    public init(
        previousEpoch: UInt64,
        newEpoch: UInt64,
        hadActiveAccount: Bool,
        cancelledTaskCount: Int,
        stepResults: [SignOutStepResult]
    ) {
        self.previousEpoch = previousEpoch
        self.newEpoch = newEpoch
        self.hadActiveAccount = hadActiveAccount
        self.cancelledTaskCount = cancelledTaskCount
        self.stepResults = stepResults
    }

    /// Local cleanup steps that failed (excluding best-effort remote `notifyServerLogout`).
    public var failedLocalSteps: [SignOutCleanupStep] {
        stepResults
            .filter { $0.step != .notifyServerLogout && $0.outcome == .failed }
            .map(\.step)
    }

    /// `true` when every local cleanup step succeeded or was cleanly skipped.
    /// Remote server logout failures do not block local sign-out completion.
    public var isLocalCleanupComplete: Bool {
        failedLocalSteps.isEmpty
    }
}

/// Injectable lifecycle hooks allowing parent integrations (`MusicModel`, Keychain/auth,
/// sync, downloads and widgets) to participate in sign-out without duplicating ownership.
public struct SignOutHooks: Sendable {
    public var cancelSync: (@Sendable (AccountScope?) async throws -> Void)?
    public var cancelActiveTransfers: (@Sendable (AccountScope?) async throws -> Void)?
    public var stopPlayback: (@Sendable () async throws -> Void)?
    public var clearCredentials: (@Sendable (AccountScope?) async throws -> Void)?
    public var clearSearchState: (@Sendable (AccountScope?) async throws -> Void)?
    public var clearWidgetState: (@Sendable (AccountScope?) async throws -> Void)?
    public var clearAccountPersistedState: (@Sendable (AccountScope?) async throws -> Void)?
    public var clearDiagnosticsActivity: (@Sendable () async -> Void)?
    public var notifyServerLogout: (@Sendable (AccountScope) async throws -> Void)?

    public init(
        cancelSync: (@Sendable (AccountScope?) async throws -> Void)? = nil,
        cancelActiveTransfers: (@Sendable (AccountScope?) async throws -> Void)? = nil,
        stopPlayback: (@Sendable () async throws -> Void)? = nil,
        clearCredentials: (@Sendable (AccountScope?) async throws -> Void)? = nil,
        clearSearchState: (@Sendable (AccountScope?) async throws -> Void)? = nil,
        clearWidgetState: (@Sendable (AccountScope?) async throws -> Void)? = nil,
        clearAccountPersistedState: (@Sendable (AccountScope?) async throws -> Void)? = nil,
        clearDiagnosticsActivity: (@Sendable () async -> Void)? = nil,
        notifyServerLogout: (@Sendable (AccountScope) async throws -> Void)? = nil
    ) {
        self.cancelSync = cancelSync
        self.cancelActiveTransfers = cancelActiveTransfers
        self.stopPlayback = stopPlayback
        self.clearCredentials = clearCredentials
        self.clearSearchState = clearSearchState
        self.clearWidgetState = clearWidgetState
        self.clearAccountPersistedState = clearAccountPersistedState
        self.clearDiagnosticsActivity = clearDiagnosticsActivity
        self.notifyServerLogout = notifyServerLogout
    }
}

/// Orchestrates deterministic, non-short-circuiting sign-out cleanup across playback, sync,
/// transfers, credentials, search results, widget state, isolated storage, and diagnostics.
///
/// Guarantees:
/// - Local cleanup passes are serialized. Best-effort remote logout can finish independently.
/// - Step 1 atomically invalidates `SessionEpochTracker` and cancels all registered in-flight tasks
///   before clearing state, preventing stale callbacks from resurrecting signed-out data.
/// - A failure in one cleanup hook never prevents subsequent local cleanup hooks from running.
/// - Best-effort server logout runs after local cleanup so offline/failed network calls cannot
///   leave credentials or account state behind on device.
public actor SignOutCoordinator {
    public let epochTracker: SessionEpochTracker
    public let searchStore: AccountScopedSearchStore?
    public let widgetStore: WidgetStateStore?
    public let storageIsolator: AccountStorageIsolator?
    public let diagnostics: DiagnosticLogStore?
    private var hooks: SignOutHooks
    private var isCleaningUp = false
    private var cleanupWaiters: [CheckedContinuation<Void, Never>] = []

    public init(
        epochTracker: SessionEpochTracker,
        searchStore: AccountScopedSearchStore? = nil,
        widgetStore: WidgetStateStore? = nil,
        storageIsolator: AccountStorageIsolator? = nil,
        diagnostics: DiagnosticLogStore? = nil,
        hooks: SignOutHooks = SignOutHooks()
    ) {
        self.epochTracker = epochTracker
        self.searchStore = searchStore
        self.widgetStore = widgetStore
        self.storageIsolator = storageIsolator
        self.diagnostics = diagnostics
        self.hooks = hooks
    }

    public func updateHooks(_ hooks: SignOutHooks) {
        self.hooks = hooks
    }

    /// Executes the full sign-out cleanup sequence.
    ///
    /// - Parameter serverLogoutOverride: Optional closure capturing an ephemeral session (for example,
    ///   `JellyfinSession`) before local credentials are cleared so best-effort server sign-out can
    ///   still run after local cleanup finishes.
    public func signOut(
        previousInvalidation: SessionInvalidationResult? = nil,
        serverLogoutOverride: (@Sendable (AccountScope) async throws -> Void)? = nil
    ) async -> SignOutReport {
        // Actor methods can reenter at each awaited hook. Reserve the local cleanup pass until it finishes.
        if isCleaningUp {
            await withCheckedContinuation { cleanupWaiters.append($0) }
        } else {
            isCleaningUp = true
        }
        let hooks = self.hooks
        var results: [SignOutStepResult] = []

        // Step 1: Invalidate active session epoch and cancel all registered tasks immediately.
        // App callers can close the write gate synchronously before awaiting subsystem teardown.
        let invalidation = previousInvalidation ?? epochTracker.invalidateCurrentSession()
        let signedOutScope = invalidation.previousScope
        results.append(SignOutStepResult(step: .invalidateEpoch, outcome: .succeeded))

        // Step 2: Cancel and reset active sync.
        results.append(await runHook(.cancelSync, hook: hooks.cancelSync, argument: signedOutScope))

        // Step 3: Cancel active transfers / downloads.
        results.append(await runHook(.cancelTransfers, hook: hooks.cancelActiveTransfers, argument: signedOutScope))

        // Step 4: Stop active playback and clear session-backed playback sources.
        results.append(await runVoidHook(.stopPlayback, hook: hooks.stopPlayback))

        // Step 5: Remove stored/in-memory credentials (owned by the Keychain/auth layer).
        results.append(await runHook(.clearCredentials, hook: hooks.clearCredentials, argument: signedOutScope))

        // Step 6: Clear account-specific search results and recent searches.
        let searchResult = await runCombinedStep(.clearSearchState) { [searchStore, hook = hooks.clearSearchState] in
            var didRun = false
            if let searchStore {
                searchStore.clear(for: signedOutScope)
                didRun = true
            }
            if let hook {
                try await hook(signedOutScope)
                didRun = true
            }
            return didRun
        }
        results.append(searchResult)

        // Step 7: Clear widget shared state and request timeline refresh.
        let widgetResult = await runCombinedStep(.clearWidgetState) { [widgetStore, hook = hooks.clearWidgetState] in
            var didRun = false
            if let widgetStore {
                widgetStore.clearAll()
                didRun = true
            }
            if let hook {
                try await hook(signedOutScope)
                didRun = true
            }
            return didRun
        }
        results.append(widgetResult)

        // Step 8: Purge account-isolated persisted storage.
        let storageResult = await runCombinedStep(.clearAccountStorage) { [storageIsolator, hook = hooks.clearAccountPersistedState] in
            let purgeResult = Result {
                if let storageIsolator, let signedOutScope {
                    try storageIsolator.purge(scope: signedOutScope)
                    return true
                }
                return false
            }
            try await hook?(signedOutScope)
            let didPurge = try purgeResult.get()
            return didPurge || hook != nil
        }
        results.append(storageResult)

        // Step 9: Clear previous account's active sync errors and buffered diagnostics activity.
        let diagResult = await runCombinedStep(.clearDiagnosticsActivity) { [diagnostics, hook = hooks.clearDiagnosticsActivity] in
            var didRun = false
            if let diagnostics {
                diagnostics.clearAccountActivity()
                didRun = true
            }
            if let hook {
                await hook()
                didRun = true
            }
            return didRun
        }
        results.append(diagResult)

        if cleanupWaiters.isEmpty {
            isCleaningUp = false
        } else {
            cleanupWaiters.removeFirst().resume()
        }

        // Step 10: Best-effort server logout notification (never blocks local sign-out).
        let logoutClosure = serverLogoutOverride ?? hooks.notifyServerLogout
        if let signedOutScope, let logoutClosure {
            do {
                try await logoutClosure(signedOutScope)
                results.append(SignOutStepResult(step: .notifyServerLogout, outcome: .succeeded))
            } catch {
                results.append(SignOutStepResult(step: .notifyServerLogout, outcome: .failed))
            }
        } else {
            results.append(SignOutStepResult(step: .notifyServerLogout, outcome: .skipped))
        }

        return SignOutReport(
            previousEpoch: invalidation.previousEpoch,
            newEpoch: invalidation.newEpoch,
            hadActiveAccount: signedOutScope != nil,
            cancelledTaskCount: invalidation.cancelledTaskCount,
            stepResults: results
        )
    }

    // MARK: - Private Helpers

    private func runHook(
        _ step: SignOutCleanupStep,
        hook: (@Sendable (AccountScope?) async throws -> Void)?,
        argument: AccountScope?
    ) async -> SignOutStepResult {
        guard let hook else {
            return SignOutStepResult(step: step, outcome: .skipped)
        }
        do {
            try await hook(argument)
            return SignOutStepResult(step: step, outcome: .succeeded)
        } catch {
            return SignOutStepResult(step: step, outcome: .failed)
        }
    }

    private func runVoidHook(
        _ step: SignOutCleanupStep,
        hook: (@Sendable () async throws -> Void)?
    ) async -> SignOutStepResult {
        guard let hook else {
            return SignOutStepResult(step: step, outcome: .skipped)
        }
        do {
            try await hook()
            return SignOutStepResult(step: step, outcome: .succeeded)
        } catch {
            return SignOutStepResult(step: step, outcome: .failed)
        }
    }

    private func runCombinedStep(
        _ step: SignOutCleanupStep,
        work: () async throws -> Bool
    ) async -> SignOutStepResult {
        do {
            let didRun = try await work()
            return SignOutStepResult(step: step, outcome: didRun ? .succeeded : .skipped)
        } catch {
            return SignOutStepResult(step: step, outcome: .failed)
        }
    }
}
