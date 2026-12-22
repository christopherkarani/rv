import Foundation
import RVTheme
import Synchronization
import Testing
@testable import RVCLI

/// A clock that only counts: sleeps add up, nothing waits.
final class CountingInkClock: InkClock, @unchecked Sendable {
    private let lock = NSLock()
    private var now: UInt64 = 0
    private(set) var slept: [UInt64] = []
    func nowNs() -> UInt64 { lock.withLock { now } }
    func sleep(ns: UInt64) { lock.withLock { now += ns; slept.append(ns) } }
    func advance(_ ns: UInt64) { lock.withLock { now += ns } }
}

/// Collects what the steps wrote.
final class InkSink: Sendable {
    private let box = Mutex("")
    func add(_ chunk: String) { box.withLock { $0 += chunk } }
    var text: String { box.withLock { $0 } }
}

@Suite struct InkStepsTests {
    @Test func motionOffPrintsOnlyFinishedLines() {
        let out = InkSink()
        var steps = InkSteps(palette: colorOffPalette, animate: false, clock: CountingInkClock(), write: { out.add($0) })
        steps.step("Starting rvd", { 1 }, end: { _, seconds in .done("rvd is answering", detail: Ink.timing(seconds)) })
        steps.detail("Claude · Codex")
        steps.verdict("◆ rv is guarding this Mac [5.4s]")
        #expect(out.text == "✓ rvd is answering [0ms]\n  Claude · Codex\n◆ rv is guarding this Mac [5.4s]\n")
        #expect(out.text.contains("\u{1B}") == false)
    }

    /// Without motion a group's steps stay and the summary follows; with
    /// motion they fold into the one line. A dropped group leaves its steps
    /// as they are and clears the tab's bar (`rv protect` when rvd is down).
    @Test func aGroupFoldsWithMotionAndStaysWithout() {
        let out = InkSink()
        var steps = InkSteps(palette: colorOffPalette, animate: false, clock: CountingInkClock(), write: { out.add($0) })
        steps.beginGroup(steps: 2)
        steps.step("One", done: "One") {}
        steps.step("Two", done: "Two") {}
        steps.foldGroup("Both done", detail: "a and b now stop")
        #expect(out.text == "✓ One\n✓ Two\n✓ Both done  2 steps\n  a and b now stop\n")

        let moving = InkSink()
        var folding = InkSteps(palette: colorOffPalette, animate: true, clock: CountingInkClock(), write: { moving.add($0) })
        folding.beginGroup(steps: 1)
        folding.step("One", done: "One") {}
        folding.foldGroup("Done")
        #expect(moving.text.contains("\u{1B}[1A\u{1B}[J"))
        #expect(folding.transcript.hasSuffix("✓ Done  1 step [0.7s]\n"))

        let dropped = InkSink()
        var drop = InkSteps(palette: colorOffPalette, animate: false, clock: CountingInkClock(), write: { dropped.add($0) })
        drop.beginGroup(steps: 3)
        drop.step("One", done: "One") {}
        drop.dropGroup()
        drop.foldGroup("Not grouped")
        #expect(dropped.text == "✓ One\n✓ Not grouped\n")
    }

    @Test func aFastStepStaysOnScreenForTheMinimum() {
        let clock = CountingInkClock()
        let out = InkSink()
        var steps = InkSteps(palette: colorOffPalette, animate: true, clock: clock, write: { out.add($0) })
        steps.step("Checking", done: "Checked") {}
        #expect(clock.slept.first == InkMotion.minimumStepNs)
        #expect(clock.slept.contains(InkMotion.popNs))
        #expect(steps.transcript == "✓ Checked\n")
    }

    @Test func aSlowStepIsNotPadded() {
        let clock = CountingInkClock()
        var steps = InkSteps(palette: colorOffPalette, animate: true, clock: clock, write: { _ in })
        steps.step("Downloading", { clock.advance(2_000_000_000) }, end: { _, seconds in
            .done("Downloaded", detail: Ink.timing(seconds))
        })
        #expect(clock.slept.contains(where: { $0 > InkMotion.popNs && $0 != InkMotion.afterDoneNs }) == false)
        #expect(steps.transcript == "✓ Downloaded [2.0s]\n")
    }

    @Test func motionIsOffForPipesAgentsAndCI() {
        #expect(InkMotion.allowed(environment: [:], isTerminal: true))
        #expect(InkMotion.allowed(environment: [:], isTerminal: false) == false)
        #expect(InkMotion.allowed(environment: ["CI": "true"], isTerminal: true) == false)
        #expect(InkMotion.allowed(environment: ["RV_NO_MOTION": "1"], isTerminal: true) == false)
        #expect(InkMotion.allowed(environment: ["TERM": "dumb"], isTerminal: true) == false)
    }

    @Test func stripEscapesKeepsTheWords() {
        #expect(InkSteps.stripEscapes("\u{1B}[1;32m✓\u{1B}[0m done \u{1B}[38;5;244m[0.4s]\u{1B}[0m") == "✓ done [0.4s]")
    }
}
