import Foundation

/// A visible cover and its other consumers share one load. Cancellation removes
/// just the departing consumer, and the last departure stops the work.
@MainActor
public final class ArtworkLoadQueue<Key: Hashable & Sendable, Image: Sendable> {
    private final class Job {
        let operation: @MainActor (@MainActor () -> Void) async -> Image?
        var readers: [UUID: CheckedContinuation<Image?, Never>] = [:]
        var task: Task<Void, Never>?

        init(_ operation: @escaping @MainActor (@MainActor () -> Void) async -> Image?) {
            self.operation = operation
        }
    }

    private var jobs: [Key: Job] = [:]
    private var waiting: [Key] = []
    private var running = 0
    private let limit: Int

    public init(limit: Int = 6) {
        self.limit = max(1, limit)
    }

    public func load(_ key: Key, operation: @escaping @MainActor () async -> Image?) async -> Image? {
        await load(key) { _ in await operation() }
    }

    /// The shared job keeps its readers after handing off to a separate network queue.
    public func load(_ key: Key, operation: @escaping @MainActor (@MainActor () -> Void) async -> Image?) async -> Image? {
        guard !Task.isCancelled else { return nil }
        let id = UUID()
        let result = await withTaskCancellationHandler {
            await withCheckedContinuation { (reader: CheckedContinuation<Image?, Never>) in
                let job = jobs[key] ?? Job(operation)
                job.readers[id] = reader
                if jobs[key] == nil {
                    jobs[key] = job
                    waiting.append(key)
                    pump()
                }
            }
        } onCancel: {
            Task { @MainActor in self.cancelReader(id, for: key) }
        }
        return Task.isCancelled ? nil : result
    }

    private func cancelReader(_ id: UUID, for key: Key) {
        guard let job = jobs[key], let reader = job.readers.removeValue(forKey: id) else { return }
        reader.resume(returning: nil)
        if job.readers.isEmpty {
            job.task?.cancel()
            jobs[key] = nil
            waiting.removeAll { $0 == key }
        }
    }

    /// A warm pass installs newer disk bytes. Restart affected loads for existing
    /// readers, but never restart requests when the account is being removed.
    public func invalidate(reload: Bool = false, where matches: (Key) -> Bool = { _ in true }) {
        for (key, job) in jobs where matches(key) {
            job.task?.cancel()
            if !reload {
                jobs[key] = nil
                for reader in job.readers.values { reader.resume(returning: nil) }
                job.readers.removeAll()
            }
        }
        if !reload { waiting.removeAll(where: matches) }
    }

    private func pump() {
        while running < limit, !waiting.isEmpty {
            let key = waiting.removeFirst()
            guard let job = jobs[key] else { continue }
            running += 1
            job.task = Task {
                var released = false
                @MainActor func release() {
                    guard !released else { return }
                    released = true
                    running -= 1
                    pump()
                }
                let image = Task.isCancelled ? nil : await job.operation(release)
                release()
                job.task = nil
                defer { pump() }
                guard jobs[key] === job else { return }
                if Task.isCancelled {
                    waiting.append(key)
                } else {
                    jobs[key] = nil
                    for reader in job.readers.values { reader.resume(returning: image) }
                }
            }
        }
    }
}
