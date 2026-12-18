import Foundation
import RVHistory
import Testing
@testable import RVTerm
import RVDomain

@Suite("rv term screen")
struct TermScreenTests {
    static let now = Date(timeIntervalSince1970: 1_800_000_000)
    static let calendar: Calendar = {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "UTC")!
        return calendar
    }()

    static func decision(_ offset: TimeInterval, _ command: String, _ verdict: DecisionVerdict = .allowed, rule: String? = nil) -> DecisionRecord {
        DecisionRecord(time: now.addingTimeInterval(offset), verdict: verdict, host: .hook(.claude), tool: .bash,
                       command: command, cwd: "~/src/rv", rule: rule)
    }

    static func observed(_ offset: TimeInterval, _ rule: String) -> AuditEvent {
        AuditEvent(time: now.addingTimeInterval(offset), kind: .commandObserved, decision: .allowed,
                   subject: rule, agent: "claude", source: "hook")
    }

    static func text(_ state: TermState, width: Int = 80, height: Int = 24) -> [String] {
        TermScreen.render(state, width: width, height: height, calendar: calendar).map { $0.map(\.text).joined() }
    }

    /// A watching day: three commands, one of them a would-stop.
    static func watchingDay() -> TermState {
        var state = TermState(now: now, mode: .watching, calendar: calendar)
        state.absorb(decisions: [
            decision(-600, "git status"),
            decision(-300, "git reset --hard HEAD~3"),
            decision(-60, "swift build"),
        ], now: now, calendar: calendar)
        state.absorb(audit: [observed(-300, "core.git:reset-hard")], now: now, calendar: calendar)
        return state
    }

    @Test func theTopRowHasTheTabsTheModeAndTheTime() {
        let lines = Self.text(Self.watchingDay())
        print(lines.joined(separator: "\n"))
        #expect(lines[0].hasPrefix(" ◆ rv / this Mac"))
        #expect(lines[0].contains("Glance    Stream"))
        #expect(!lines[0].contains("Needs you"))
        #expect(lines[0].hasSuffix("● rv on  08:00"))
        #expect(lines[1].contains("━━━━━━"))
        #expect(lines.count == 24)
        #expect(lines.allSatisfy { $0.count <= 80 })
    }

    @Test func calmGlanceLeadsWithOneSentence() {
        let state = Self.watchingDay()
        let lines = Self.text(state)
        let headline = lines.first { $0.contains("Nothing needs you.") }
        #expect(headline?.trimmingCharacters(in: .whitespaces) == "Nothing needs you.")
        #expect(headline.map { $0.prefix(while: { $0 == " " }).count } == 3)
        #expect(lines.contains { $0.contains("3 commands checked today  ·  1 ran with a way back") })
        #expect(lines.contains { $0.hasPrefix("   Last 30 min   ··") && $0.hasSuffix("◐···•·  2 ran · 1 ◐ · 0 ✕") })
        #expect(lines.contains { $0.contains("07:30") && $0.contains("07:45") && $0.hasSuffix("now") })
        #expect(lines.contains { $0 == "   Way back      ◐ rewriting git history" })
        #expect(lines.contains { $0.contains("latest 07:55  git reset --hard HEAD~3   w why") })
        // One posture (0.4.0): no start-guarding card, no G key.
        #expect(!lines.contains { $0.contains("Ready to guard") })
        #expect(lines[23].contains("space stream   ctrl-k everything   ? keys"))
    }

    @Test func thePulseIsOneDotPerMinuteAndReasonsAreWords() {
        var state = Self.watchingDay()
        let wide = Self.text(state, width: 132, height: 30)
        #expect(wide.contains { $0.contains("· ◐ · · · • ·   2 ran · ◐ 1 way back · ✕ 0 stopped") })
        #expect(!wide.contains { $0.unicodeScalars.contains { (0x2800...0x28FF).contains($0.value) } })
        // A new would-stop lights up, then settles; w explains it.
        state.absorb(decisions: [Self.decision(-1, "cp a ~/elsewhere", rule: "builtin.action:out-of-repo-write")],
                     now: Self.now, calendar: Self.calendar)
        state.absorb(audit: [Self.observed(-1, "builtin.action:out-of-repo-write")], now: Self.now, calendar: Self.calendar)
        #expect(TermActivity.moving(state))
        #expect(state.animating)
        let reasons = TermActivity.reasons(state).map(\.words)
        #expect(reasons == ["writing outside ~/src/rv", "rewriting git history"])  // newest first
        state.press(.why, width: 80)
        #expect(state.sheet == .why(rowID: TermActivity.whyRow(state)?.id ?? -1))
        state.tick(Self.now.addingTimeInterval(TermActivity.lit + 0.1), calendar: Self.calendar)
        #expect(!TermActivity.moving(state))
    }

    @Test func aQuietHalfHourSaysSo() {
        let state = TermState(now: Self.now, calendar: Self.calendar)
        let lines = Self.text(state)
        #expect(!lines.contains { $0.contains("Last 30 min") } || lines.contains { $0.contains("Nothing risky in 30 minutes.") })
    }

    /// No asks in the free product (plain stop, 18 Dec): no ask card, no
    /// Needs you, no allow or deny key, on any view.
    @Test func aStopNeverBecomesAnAsk() {
        var state = Self.watchingDay()
        state.absorb(decisions: [Self.decision(-2, "git reset --hard", .denied, rule: "core.git:reset-hard")],
                     now: Self.now, calendar: Self.calendar)
        for view in TermView.allCases {
            state.navigation.open(view)
            let lines = Self.text(state)
            #expect(!lines.contains { $0.contains("asking you") || $0.contains("Needs you") || $0.contains("allow") })
            #expect(!lines.contains { $0.contains(" a ") && $0.contains(" d ") })
        }
        #expect(TermInput.command(for: "a") == nil)
        #expect(TermInput.command(for: "d") == nil)
    }

    @Test func aFreshWouldStopTakesTheHeadline() {
        var state = TermState(now: Self.now, mode: .watching, calendar: Self.calendar)
        state.absorb(decisions: [Self.decision(-3, "rm -rf build")], now: Self.now, calendar: Self.calendar)
        state.absorb(audit: [Self.observed(-3, "core.filesystem:rm-rf")], now: Self.now, calendar: Self.calendar)
        let lines = Self.text(state)
        #expect(lines.contains { $0.contains("◐ rv kept a way back, then let claude run it.") })
        #expect(lines.contains { $0.contains("rm -rf build   ⏎ why") })
        #expect(state.rows.map(\.event) == [.wouldStop])
        #expect(state.rows.first?.rule == "core.filesystem:rm-rf")
        var why = state
        let pressed96 = why.press(.enter, width: 80)
        #expect(pressed96)
        #expect(why.sheet == .why(rowID: state.rows[0].id))
        let sheet = Self.text(why)
        #expect(sheet.contains { $0.contains("◐ Ran, with a way back") })
        #expect(sheet.contains { $0.contains("rv undo  brings it back") })
        // The rule id stays in rv why and rv log.
        #expect(!sheet.contains { $0.contains("core.filesystem:rm-rf") })
    }

    @Test func anAuditStopBeforeItsDecisionRowIsReplacedNotDoubled() {
        var state = TermState(now: Self.now, calendar: Self.calendar)
        state.absorb(audit: [AuditEvent(time: Self.now.addingTimeInterval(-5), kind: .commandDenied, decision: .denied,
                                        subject: "core.git:reset-hard", agent: "claude", source: "hook")],
                     now: Self.now, calendar: Self.calendar)
        #expect(state.rows.map(\.text) == [TermRow.notLogged])
        #expect(state.rows.map(\.display) == [TermRow.notLogged])
        state.absorb(decisions: [Self.decision(-5, "git reset --hard", .denied, rule: "core.git:reset-hard")],
                     now: Self.now, calendar: Self.calendar)
        #expect(state.rows.map(\.text) == ["git reset --hard"])
        #expect(state.rows.map(\.event) == [.stopped])
    }

    /// Stream, as the agreed stop mockup draws it: today's counts, one line
    /// per command with a stop in red, and the selected stop's card under
    /// the feed. `f` keeps only stops.
    @Test func streamIsTheStopFeedWithTheCardUnderIt() {
        var state = Self.watchingDay()
        state.absorb(decisions: [Self.decision(-30, "git reset --hard origin/main", .denied, rule: "core.git:reset-hard")],
                     now: Self.now, calendar: Self.calendar)
        state.absorb(audit: [AuditEvent(time: Self.now.addingTimeInterval(-30), kind: .commandDenied, decision: .denied,
                                        subject: "core.git:reset-hard", agent: "claude", source: "hook")],
                     now: Self.now, calendar: Self.calendar)
        state.describeStops { row in
            row.event == .stopped
                ? TermStopCard(headline: "throws away changes you haven't committed", safer: "git stash",
                               saferNote: "sets them aside; git stash pop brings them back",
                               you: "meant it? run it yourself, in your terminal")
                : nil
        }
        state.navigation.open(.stream)
        var lines = Self.text(state, width: 110, height: 24)
        print(lines.joined(separator: "\n"))
        #expect(lines[2] == " Today  ✓ 2 ran  ◐ 1 ran with a way back  ✕ 1 stopped")
        #expect(lines[4] == "›  07:59  claude  ~/src/rv       ✕  git reset --hard origin/main")
        #expect(lines[5] == "   07:59  claude  ~/src/rv       ✓  swift build")
        #expect(lines[6] == "   07:55  claude  ~/src/rv       ◐  git reset --hard HEAD~3  · way back kept")
        let card = lines.firstIndex { $0.contains("✕ Stopped · throws away changes you haven't committed") }
        #expect(card != nil)
        if let card {
            #expect(lines[card - 1].allSatisfy { $0 == "─" })
            #expect(lines[card + 1] == "     git reset --hard origin/main · claude · ~/src/rv · 07:59")
            #expect(lines[card + 3] == "     Safer  git stash")
            #expect(lines[card + 4] == "            sets them aside; git stash pop brings them back")
            #expect(lines[card + 5] == "     You    meant it? run it yourself, in your terminal")
            #expect(lines[card + 6].allSatisfy { $0 == "─" })
        }
        #expect(lines[23].hasPrefix(" ↑↓ move   ⏎ why   f stops only   esc back"))
        #expect(!lines.contains { $0.contains("core.git") })
        state.press(.filter, width: 110)
        #expect(state.streamRows.map(\.text) == ["git reset --hard origin/main"])
        lines = Self.text(state, width: 110, height: 24)
        #expect(!lines.contains { $0.contains("swift build") })
        #expect(lines[23].contains("f everything"))
    }

    @Test func keysAreASheetOverTheView() {
        var state = Self.watchingDay()
        let pressed163 = state.press(.keys, width: 80)
        #expect(pressed163)
        let lines = Self.text(state)
        #expect(lines.contains { $0.contains("│  Keys") })
        #expect(lines.contains { $0.contains("│  1  2") && $0.contains("Glance, Stream") })
        #expect(!lines.contains { $0.contains("allow") || $0.contains("Needs you") })
        let pressed167 = state.press(.quit, width: 80)
        #expect(pressed167)
        #expect(state.sheet == nil)
        let pressed169 = state.press(.quit, width: 80)
        #expect(!pressed169)
    }

    @Test func tooSmallATerminalGetsANote() {
        let state = TermState(now: Self.now, calendar: Self.calendar)
        let lines = Self.text(state, width: 40, height: 10)
        #expect(lines.count == 10)
        #expect(lines[0].hasPrefix("rv term needs at least"))
    }

    @Test func numbersGetCommas() {
        #expect(TermScreen.format(1_284) == "1,284")
        #expect(TermScreen.format(999) == "999")
        #expect(TermScreen.format(1_000_000) == "1,000,000")
    }
}
