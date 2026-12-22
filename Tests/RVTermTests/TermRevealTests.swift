import Foundation
import RVHistory
import Testing
@testable import RVTerm

@Suite("rv term reveal pacing")
struct TermRevealTests {
    static let now = TermRunTests.now
    static let calendar = TermRunTests.calendar

    static func at(_ state: inout TermState, _ offset: TimeInterval) -> [String] {
        state.tick(Self.now.addingTimeInterval(offset), calendar: Self.calendar)
        return TermRunTests.text(state, width: 130, height: 30)
    }

    @Test func whatWasThereWhenRvTermOpenedShowsSettled() {
        let state = TermRunTests.busyRun()
        #expect(!state.reveal.moving(now: Self.now))
        #expect(state.runs.first?.lines.count == 3)
    }

    @Test func aBurstAppearsOneLineAtATimeThenSettles() {
        var state = TermRunTests.busyRun()
        state.open(run: "cc8a1")
        state.absorb(audit: [
            TermRunTests.event(-3, .egressAllowed, "a.example"),
            TermRunTests.event(-2, .egressAllowed, "b.example"),
            TermRunTests.event(-1, .egressAllowed, "c.example"),
        ], now: Self.now, calendar: Self.calendar)
        #expect(state.animating)
        var page = Self.at(&state, 0)
        #expect(page.contains { $0.contains("reached a.example") })
        #expect(!page.contains { $0.contains("b.example") })
        page = Self.at(&state, TermReveal.gap)
        #expect(page.contains { $0.contains("b.example") })
        #expect(!page.contains { $0.contains("c.example") })
        page = Self.at(&state, TermReveal.gap * 2)
        #expect(page.contains { $0.contains("c.example") })
        // Lit for its moment, then settled: the frames stop.
        page = Self.at(&state, TermReveal.gap * 2 + TermReveal.lit + 0.1)
        #expect(page.contains { $0.contains("reached c.example") })
        #expect(!state.reveal.moving(now: state.now))
    }

    @Test func aFinishedTurnHoldsItsSpinnerUntilItsMomentThenShimmers() {
        var state = TermRunTests.busyRun()
        let turns = [
            TermTurn(number: 1, ended: Self.now.addingTimeInterval(-650), files: 3, names: ["a"]),
            TermTurn(number: 2, ended: Self.now.addingTimeInterval(-600), files: 1, names: ["b"]),
            TermTurn(number: 3, ended: Self.now.addingTimeInterval(-400), files: 2, names: ["c"]),
        ]
        state.setTurns(runtime: TermRunTests.runtime, turns: turns,
                       current: TermTurnNow(state: .busy, since: Self.now.addingTimeInterval(-390)), reachable: true)
        #expect(!state.reveal.moving(now: Self.now))  // the first answer is history
        state.open(run: "cc8a1")
        state.absorb(audit: [TermRunTests.event(-2, .egressAllowed, "d.example")], now: Self.now, calendar: Self.calendar)
        state.setTurns(runtime: TermRunTests.runtime,
                       turns: turns + [TermTurn(number: 4, ended: Self.now.addingTimeInterval(-1), files: 2, names: ["e"])],
                       current: TermTurnNow(state: .idle), reachable: true)
        var page = Self.at(&state, 0)
        #expect(page.contains { $0.contains("⠋ claude is working") })
        #expect(page.contains { $0.contains("turn 4  working · 2 files so far") })
        #expect(!page.contains { $0.contains("✓ turn 4") })
        page = Self.at(&state, TermReveal.gap)
        #expect(page.contains { $0.contains("✓ turn 4  2 files · e") })
        #expect(page.contains { $0.contains("claude is waiting for your prompt") })
        #expect(page.contains { $0.contains("turn 5  waiting for your prompt") })
        // The shimmer crosses "turn 4" while it is lit.
        let spans = TermScreen.render(state, width: 130, height: 30, calendar: Self.calendar)
        let row = spans.first { $0.map(\.text).joined().contains("✓ turn 4") } ?? []
        #expect(row.contains { $0.bold && !$0.text.isEmpty && "turn 4".contains($0.text) })
        _ = Self.at(&state, TermReveal.gap + TermReveal.lit + 0.1)
        #expect(!state.reveal.moving(now: state.now))
    }

    @Test func aFoldThatGrowsLightsUpAgainWithoutHiding() {
        var state = TermRunTests.busyRun()
        state.open(run: "cc8a1")
        state.absorb(audit: [TermRunTests.event(-1, .secretUse, "OPENAI_API_KEY",
                                                detail: ["upstream": "api.openai.com", "upstreamStatus": "200"])],
                     now: Self.now, calendar: Self.calendar)
        let page = Self.at(&state, 0)
        #expect(page.contains { $0.contains("OPENAI_API_KEY") && $0.contains("×3") })
        #expect(state.reveal.moving(now: state.now))
    }
}

@Suite("rv term quiet turns")
struct TermQuietTurnTests {
    static let now = TermRunTests.now

    @Test func aBusyTurnQuietForFifteenMinutesReadsAsWaiting() {
        var state = TermRunTests.busyRun()  // last wall line 120 s ago
        state.setTurns(runtime: TermRunTests.runtime, turns: nil,
                       current: TermTurnNow(state: .busy, since: Self.now.addingTimeInterval(-3_600)), reachable: true)
        #expect(state.runs.first?.status == .working)
        state.tick(Self.now.addingTimeInterval(TermRun.quietAfter), calendar: TermRunTests.calendar)
        #expect(state.runs.first?.status == .idle)
        // Files changing in the turn keep it working.
        state.setTurns(runtime: TermRunTests.runtime, turns: nil,
                       current: TermTurnNow(state: .busy, since: Self.now.addingTimeInterval(-3_600), files: 1), reachable: true)
        #expect(state.runs.first?.status == .working)
    }

    @Test func wideGlanceShowsWhatLeftTheBoxOnTheCard() {
        let state = TermRunTests.busyRun()
        let lines = TermRunTests.text(state, width: 130, height: 34)
        // No side pane: the card's newest steps are what left the box.
        #expect(!lines.contains { $0.contains("│") || $0.contains("Wall") })
        #expect(lines.contains { $0.contains("registry.npmjs.org") })
        #expect(lines.contains { $0.contains("OPENAI_API_KEY") })
    }
}

@Suite("rv term activity strip")
struct TermActivityTests {
    @Test func theExampleLineKeepsItsKeyAt80Columns() {
        var state = TermScreenTests.watchingDay()
        state.absorb(decisions: [TermScreenTests.decision(-3, "cd ~/CodingProjects/.rv-wave1/rv-term-box-combined && swift build -c release --product rv")],
                     now: TermScreenTests.now, calendar: TermScreenTests.calendar)
        state.absorb(audit: [TermScreenTests.observed(-3, "core.fs:redirect-truncate-dynamic-path")],
                     now: TermScreenTests.now, calendar: TermScreenTests.calendar)
        let lines = TermScreenTests.text(state)
        // The headline names the newest would-stop, with its key, at 80.
        #expect(lines.contains { $0.contains("◐ rv would have stopped claude.") })
        #expect(lines.contains { $0.contains("cd ~/CodingProjects") && $0.hasSuffix("⏎ why") })
        #expect(lines.allSatisfy { $0.count <= 80 })
    }
}
