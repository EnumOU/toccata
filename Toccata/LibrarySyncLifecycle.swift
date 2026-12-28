import Foundation
import ToccataCore
#if os(iOS)
import BackgroundTasks
import UIKit
#endif

// MARK: - Foreground Screen-Awake Control

/// Each reader or foreground import owns one display-sleep request.
@MainActor
protocol ScreenAwakeControlling: AnyObject {
    var isKeepingAwake: Bool { get }
    func beginKeepingAwake(reason: String)
    func endKeepingAwake()
}

@MainActor
final class PlatformScreenAwakeController: ScreenAwakeControlling {
    private(set) var isKeepingAwake = false

    #if os(macOS)
    private var activityToken: NSObjectProtocol?
    #else
    // UIKit has one process-wide switch. The last reader or sync to finish
    // restores the value that preceded the first request.
    private static var requestCount = 0
    private static var previousValue = false
    #endif

    isolated deinit { endKeepingAwake() }

    func beginKeepingAwake(reason: String) {
        guard !isKeepingAwake else { return }
        isKeepingAwake = true
        #if os(iOS)
        if Self.requestCount == 0 {
            Self.previousValue = UIApplication.shared.isIdleTimerDisabled
            UIApplication.shared.isIdleTimerDisabled = true
        }
        Self.requestCount += 1
        #elseif os(macOS)
        activityToken = ProcessInfo.processInfo.beginActivity(
            options: [.idleDisplaySleepDisabled, .userInitiated],
            reason: reason
        )
        #endif
    }

    func endKeepingAwake() {
        guard isKeepingAwake else { return }
        isKeepingAwake = false
        #if os(iOS)
        Self.requestCount -= 1
        if Self.requestCount == 0 {
            UIApplication.shared.isIdleTimerDisabled = Self.previousValue
        }
        #elseif os(macOS)
        if let token = activityToken {
            ProcessInfo.processInfo.endActivity(token)
            activityToken = nil
        }
        #endif
    }
}

// MARK: - System Background Refresh Scheduling

/// Abstracts platform background refresh registration, scheduling, and expiration cancellation.
@MainActor
protocol LibraryBackgroundRefreshScheduling: AnyObject {
    func register(handler: @escaping @MainActor () async -> Bool)
    func scheduleNextRefresh(earliestAfter interval: TimeInterval)
    func cancelScheduledRefresh()
}

/// System background refresh scheduler using `BGAppRefreshTask` on iOS/iPadOS and
/// `NSBackgroundActivityScheduler` on macOS.
///
/// Registration should be invoked once during app startup (e.g. `ToccataApp.init()`).
@MainActor
final class SystemLibraryBackgroundRefreshScheduler: LibraryBackgroundRefreshScheduling {
    static let shared = SystemLibraryBackgroundRefreshScheduler()

    /// Matches `BGTaskSchedulerPermittedIdentifiers` in `Config/iOS-Info.plist`.
    static let taskIdentifier = (Bundle.main.bundleIdentifier ?? "org.example.toccata") + ".library-refresh"

    static let minimumRefreshInterval: TimeInterval = 15 * 60
    static let defaultRefreshInterval: TimeInterval = 6 * 60 * 60

    private var refreshHandler: (@MainActor () async -> Bool)?
    private var hasRegisteredSystemTask = false

    #if os(macOS)
    private var macScheduler: NSBackgroundActivityScheduler?
    private var activeMacTask: (id: UUID, task: Task<Bool, Never>)?
    #endif

    private init() {}

    func register(handler: @escaping @MainActor () async -> Bool) {
        self.refreshHandler = handler
        #if os(iOS)
        guard !hasRegisteredSystemTask else { return }
        // The system invokes this callback off the main actor when the queue is nil.
        hasRegisteredSystemTask = BGTaskScheduler.shared.register(
            forTaskWithIdentifier: Self.taskIdentifier,
            using: nil
        ) { @Sendable task in
            guard let refreshTask = task as? BGAppRefreshTask else {
                task.setTaskCompleted(success: false)
                return
            }
            Self.handleIOSBackgroundRefresh(refreshTask)
        }
        #else
        hasRegisteredSystemTask = true
        #endif
    }

    func scheduleNextRefresh(earliestAfter interval: TimeInterval = SystemLibraryBackgroundRefreshScheduler.defaultRefreshInterval) {
        let clampedInterval = max(Self.minimumRefreshInterval, interval)

        #if os(iOS)
        // Submitting without a registered launch handler raises an Objective-C exception.
        guard hasRegisteredSystemTask else { return }
        let request = BGAppRefreshTaskRequest(identifier: Self.taskIdentifier)
        request.earliestBeginDate = Date(timeIntervalSinceNow: clampedInterval)
        // Submission may fail on Simulator or when Background App Refresh is disabled by the user;
        // swallow cleanly without exposing private state.
        try? BGTaskScheduler.shared.submit(request)
        #elseif os(macOS)
        // The Mac scheduler repeats. Resubmitting from within its handler would
        // invalidate the scheduler and cancel the refresh it just started.
        guard macScheduler == nil else { return }
        let scheduler = NSBackgroundActivityScheduler(identifier: Self.taskIdentifier)
        scheduler.repeats = true
        scheduler.interval = clampedInterval
        scheduler.tolerance = min(clampedInterval * 0.25, 60 * 60)
        scheduler.qualityOfService = .utility
        self.macScheduler = scheduler

        let schedulerBox = UncheckedSendableBox(scheduler)
        scheduler.schedule { @Sendable completion in
            let completionGate = OnceCompletionGate(completion)
            if schedulerBox.value.shouldDefer {
                completionGate.finish(.deferred)
                return
            }

            Task { @MainActor in
                let shared = SystemLibraryBackgroundRefreshScheduler.shared
                guard shared.macScheduler === schedulerBox.value,
                      let handler = shared.refreshHandler,
                      shared.activeMacTask == nil else {
                    completionGate.finish(.finished)
                    return
                }

                let id = UUID()
                let syncTask = Task { @MainActor in
                    await handler()
                }
                shared.activeMacTask = (id, syncTask)
                let deferWatcher = Task {
                    while !Task.isCancelled {
                        do {
                            try await Task.sleep(for: .seconds(2))
                        } catch {
                            return
                        }
                        if schedulerBox.value.shouldDefer {
                            syncTask.cancel()
                            return
                        }
                    }
                }

                let succeeded = await syncTask.value
                deferWatcher.cancel()
                if shared.activeMacTask?.id == id {
                    shared.activeMacTask = nil
                }

                if schedulerBox.value.shouldDefer || syncTask.isCancelled {
                    completionGate.finish(.deferred)
                } else {
                    completionGate.finish(succeeded ? .finished : .deferred)
                }
            }
        }
        #endif
    }

    func cancelScheduledRefresh() {
        #if os(iOS)
        BGTaskScheduler.shared.cancel(taskRequestWithIdentifier: Self.taskIdentifier)
        #elseif os(macOS)
        activeMacTask?.task.cancel()
        activeMacTask = nil
        macScheduler?.invalidate()
        macScheduler = nil
        #endif
    }

    #if os(iOS)
    private nonisolated static func handleIOSBackgroundRefresh(_ task: BGAppRefreshTask) {
        let taskBox = UncheckedSendableBox(task)
        let completionGate = OnceBoolCompletionGate { success in
            taskBox.value.setTaskCompleted(success: success)
        }
        let cancellationBox = ActiveTaskBox()

        task.expirationHandler = {
            cancellationBox.cancel()
            completionGate.finish(false)
        }

        Task { @MainActor in
            let shared = SystemLibraryBackgroundRefreshScheduler.shared
            guard let handler = shared.refreshHandler else {
                completionGate.finish(false)
                return
            }

            let workTask = Task { @MainActor in
                await handler()
            }
            cancellationBox.set(workTask)

            let succeeded = await workTask.value
            cancellationBox.clear()
            completionGate.finish(succeeded && !workTask.isCancelled)
        }
    }
    #endif
}

// MARK: - Concurrency Helpers

private struct UncheckedSendableBox<Value>: @unchecked Sendable {
    let value: Value
    init(_ value: Value) { self.value = value }
}

private final class ActiveTaskBox: @unchecked Sendable {
    private let lock = NSLock()
    private var task: Task<Bool, Never>?
    private var didExpire = false

    func set(_ newTask: Task<Bool, Never>) {
        lock.lock()
        let expired = didExpire
        task = newTask
        lock.unlock()
        if expired {
            newTask.cancel()
        }
    }

    func cancel() {
        lock.lock()
        didExpire = true
        let current = task
        lock.unlock()
        current?.cancel()
    }

    func clear() {
        lock.lock()
        task = nil
        lock.unlock()
    }
}

private final class OnceBoolCompletionGate: @unchecked Sendable {
    private let lock = NSLock()
    private var completed = false
    private let closure: @Sendable (Bool) -> Void

    init(_ closure: @escaping @Sendable (Bool) -> Void) {
        self.closure = closure
    }

    func finish(_ value: Bool) {
        lock.lock()
        guard !completed else {
            lock.unlock()
            return
        }
        completed = true
        lock.unlock()
        closure(value)
    }
}

#if os(macOS)
private final class OnceCompletionGate: @unchecked Sendable {
    private let lock = NSLock()
    private var completed = false
    private let closure: @Sendable (NSBackgroundActivityScheduler.Result) -> Void

    init(_ closure: @escaping @Sendable (NSBackgroundActivityScheduler.Result) -> Void) {
        self.closure = closure
    }

    func finish(_ result: NSBackgroundActivityScheduler.Result) {
        lock.lock()
        guard !completed else {
            lock.unlock()
            return
        }
        completed = true
        lock.unlock()
        closure(result)
    }
}
#endif
