#if DEBUG
import Foundation
import Testing
@testable import ToccataCore

@Suite("On-device playback continuity checks")
struct PlaybackContinuityCheckTests {
    private func sample(
        _ check: inout PlaybackContinuityCheck, _ second: Int,
        output: AudioRouteKind = .builtInSpeaker, locked: Bool = false,
        playingAndMatched: Bool = true, offset: Double = 0, drift: Double = 0
    ) {
        let time = Double(second)
        let position = time + offset
        check.observe(seconds: time, queue: position, engine: position + 0.1,
                      nowPlaying: position + drift, output: output, locked: locked,
                      playingAndMatched: playingAndMatched)
    }

    @Test("Playback must advance while protected data is unavailable and on the new output")
    func independentWindows() throws {
        var check = PlaybackContinuityCheck()
        for i in 0...3 { sample(&check, i) }
        #expect(check.results.lockedPlayback == nil)
        #expect(check.results.outputChange == nil)
        for i in 4...8 { sample(&check, i, locked: true) }
        let locked = try #require(check.results.lockedPlayback)
        #expect(locked.start.locked && locked.end.locked)
        #expect(locked.start.queue == 4 && locked.end.queue >= 7)
        sample(&check, 9)
        for i in 10...12 { sample(&check, i, output: .bluetooth) }
        #expect(!check.results.complete)
        sample(&check, 13, output: .bluetooth)
        let change = try #require(check.results.outputChange)
        #expect(change.start.output == "builtInSpeaker")
        #expect(change.end.output == "bluetooth")
        #expect(change.start.queue == 9 && change.end.queue == 13)
        #expect(check.results.complete)
        let data = try JSONEncoder().encode(check.results)
        #expect(try JSONDecoder().decode(PlaybackContinuityCheck.Results.self, from: data) == check.results)
    }

    @Test("Pauses, mismatched metadata, gaps, seeks and clock drift break a pending observation")
    func rejectDiscontinuities() {
        for interruption in 0...5 {
            var check = PlaybackContinuityCheck()
            sample(&check, 0, locked: true)
            sample(&check, 1, locked: true)
            switch interruption {
            case 0: sample(&check, 2, locked: true, playingAndMatched: false)
            case 1: sample(&check, 2, locked: true, drift: -2)
            case 2: sample(&check, 2, locked: true, offset: 45)
            case 3: sample(&check, 2, locked: true, offset: -1)
            case 4: sample(&check, 2, output: .other, locked: true)
            default: break
            }
            sample(&check, 5, output: .airPlay, locked: true)
            sample(&check, 6, output: .airPlay, locked: true)
            #expect(check.results.lockedPlayback == nil)
            for i in 7...10 { sample(&check, i, output: .airPlay) }
            #expect(check.results.outputChange == nil)
        }
    }

    @Test("Brief locks and repeated route changes cannot combine short observations")
    func requireStableSamples() {
        var check = PlaybackContinuityCheck()
        for i in 0...20 {
            sample(&check, i, output: i.isMultiple(of: 3) ? .usb : .builtInSpeaker,
                   locked: !i.isMultiple(of: 3))
        }
        #expect(check.results.lockedPlayback == nil)
        #expect(check.results.outputChange == nil)
    }
}
#endif
