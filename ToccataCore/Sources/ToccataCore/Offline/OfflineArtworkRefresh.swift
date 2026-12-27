import Foundation

/// A burst of completed downloads needs one pass over the newest selection.
/// During a pass keep only the latest request, so later targets are never starved.
@MainActor
public final class OfflineArtworkRefresh {
    private var worker: Task<Void, Never>?
    private var pending: (@MainActor () async -> Void)?
    private let delay: Duration

    public init(delay: Duration = .milliseconds(150)) {
        self.delay = delay
    }

    public func schedule(_ refresh: @escaping @MainActor () async -> Void) {
        pending = refresh
        guard worker == nil else { return }
        worker = Task { [weak self, delay] in
            while !Task.isCancelled {
                do { try await Task.sleep(for: delay) } catch { return }
                guard !Task.isCancelled, let refresh = self?.pending else { return }
                self?.pending = nil
                await refresh()
                guard !Task.isCancelled else { return }
                if self?.pending == nil {
                    self?.worker = nil
                    return
                }
            }
        }
    }

    public func cancel() {
        worker?.cancel()
        worker = nil
        pending = nil
    }
}
