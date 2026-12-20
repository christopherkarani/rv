import Foundation
import RVHistory
import Testing
@testable import RVTerm

/// One tally (agreed 20 Dec): Glance, its strip, Stream and the run page
/// show the same numbers, labelled by window, and a stop at a box's edge
/// counts as stopped.
@Suite("rv term counts")
struct TermCountsTests {
    static let now = TermScreenTests.now
    static let calendar = TermScreenTests.calendar

    @Test func everyScreenShowsTheSameStops() throws {
        var state = TermStepsTests.liveRun()  // one key refused at the box's edge
        #expect(state.today.stopped == 1)
        #expect(state.lastHalfHour.stopped == 1)
        let glance = TermRunTests.text(state, width: 132, height: 34)
        #expect(glance.contains { $0.hasPrefix("   Today   ") && $0.contains("✕ 1 stopped") })
        #expect(glance.contains { $0.contains("Last 30 minutes") && $0.hasSuffix("✕ 1") })
        #expect(glance.contains { $0.contains("● pi") && $0.hasSuffix("✕ 1") })
        state.navigation.open(.stream)
        let stream = TermRunTests.text(state, width: 132, height: 34)
        #expect(stream[2].hasPrefix("   Today   ") && stream[2].contains("✕ 1 stopped"))
        state.navigation.open(.glance)
        state.open(run: TermRunID.short(TermRunTests.runtime))
        let page = TermRunTests.text(state, width: 132, height: 34)
        #expect(page.contains { $0.contains("·  ✕ 1 stopped  ·") })
    }

    @Test func underGuardAWouldAskRanWithACopy() {
        var state = TermState(now: Self.now, mode: .guarding, calendar: Self.calendar)
        state.absorb(decisions: [TermScreenTests.decision(-3, "rm -rf build")], now: Self.now, calendar: Self.calendar)
        state.absorb(audit: [AuditEvent(time: Self.now.addingTimeInterval(-3), kind: .commandObserved, decision: .allowed,
                                        subject: "core.filesystem:rm-rf", agent: "claude", source: "hook",
                                        detail: ["would_be": "ask"])],
                     now: Self.now, calendar: Self.calendar)
        #expect(state.today.copied == 1)
        #expect(state.today.wouldStop == 0)
        let glance = TermScreenTests.text(state)
        #expect(glance.contains { $0.contains("↶ rv kept a copy, then let claude run it.") })
        #expect(glance.contains { $0.contains("↶ 1 ran with a copy") })
        #expect(!glance.contains { $0.contains("◐") })
        state.navigation.open(.stream)
        let stream = TermScreenTests.text(state, width: 132, height: 24)
        #expect(stream.contains { $0.contains("↶  claude") && $0.contains("rm -rf build") && $0.contains("ran with a copy") })
    }

    @Test func observeModeCountsWouldStopsNotCopies() {
        let state = TermScreenTests.watchingDay()
        #expect(state.today == TermCounts(commands: 3, stopped: 0, wouldStop: 1, copied: 0))
        #expect(state.lastHalfHour.wouldStop == 1)
    }

    @Test(arguments: [
        "core.git:reset-hard", "rv.indeterminate/selfProtection", "builtin.action:out-of-repo-write",
        "core.cloud:cloudCliDelete", "rv.indeterminate/inlineProgramNeedsJudge", "core.secrets:read-env-file",
    ])
    func reasonsAreWordsNeverIds(rule: String) {
        let row = TermRow(time: Self.now, event: .stopped, agent: "claude", text: "x", cwd: "/Users/chris/src/rv", rule: rule)
        let words = TermReasons.words(for: row)
        let id = String(rule.split(whereSeparator: { $0 == ":" || $0 == "/" }).last ?? "")
        #expect(!words.isEmpty && !words.contains(":") && !words.contains(id) && !words.contains("rv.indeterminate"))
    }
}
