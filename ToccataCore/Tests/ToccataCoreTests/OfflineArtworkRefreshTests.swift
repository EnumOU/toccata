import Testing
@testable import ToccataCore

@MainActor
struct OfflineArtworkRefreshTests {
    @Test func keepsActivePassAndCoalescesChanges() async {
        let refresh = OfflineArtworkRefresh(delay: .zero)
        let (events, signal) = AsyncStream<Int>.makeStream()
        var iterator = events.makeAsyncIterator()
        refresh.schedule { signal.yield(0) }
        refresh.schedule {
            refresh.schedule { signal.yield(2) }
            refresh.schedule { signal.yield(3) }
            signal.yield(Task.isCancelled ? -1 : 1)
        }
        #expect(await iterator.next() == 1)
        #expect(await iterator.next() == 3)
    }

    @Test func cancelledPassCannotClearReplacement() async {
        let refresh = OfflineArtworkRefresh(delay: .zero)
        let (events, signal) = AsyncStream<Int>.makeStream()
        var iterator = events.makeAsyncIterator()
        refresh.schedule {
            refresh.schedule { signal.yield(2) }
            refresh.cancel()
            refresh.schedule { signal.yield(3) }
            signal.yield(Task.isCancelled ? 1 : -1)
        }
        #expect(await iterator.next() == 1)
        #expect(await iterator.next() == 3)
    }
}
