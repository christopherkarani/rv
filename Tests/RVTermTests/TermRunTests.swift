import Foundation
import RVHistory
import Testing
@testable import RVTerm

@Suite("rv term box runs")
struct TermRunTests {
    static let now = TermScreenTests.now
    static let calendar = TermScreenTests.calendar
    static let runtime = "CC8A1F00-0000-4000-8000-000000000001"
    static let workspace = "AAAA0000-0000-4000-8000-000000000002"

    static func event(
        _ offset: TimeInterval, _ kind: AuditEventKind, _ subject: String, decision: AuditDecision = .allowed,
        runtime: String? = runtime, workspace: String? = workspace, source: String = "test", detail: [String: String] = [:]
    ) -> AuditEvent {
        AuditEvent(time: now.addingTimeInterval(offset), kind: kind, decision: decision, subject: subject,
                   workspace: workspace, runtime: runtime, source: source, detail: detail)
    }

    static func started(_ offset: TimeInterval = -724, runtime: String = runtime, workspace: String = workspace) -> AuditEvent {
        event(offset, .runtimeSession, "/Users/chris/code/app", decision: .info, runtime: runtime, workspace: workspace,
              detail: ["backend": "microvm", "host": "claude"])
    }

    /// A box run twelve minutes in: three turns done, the fourth busy.
    static func busyRun() -> TermState {
        var state = TermState(now: now, mode: .guarding, calendar: calendar)
        state.absorb(audit: [
            started(),
            event(-180, .egressAllowed, "registry.npmjs.org", detail: ["port": "443"]),
            event(-150, .secretUse, "OPENAI_API_KEY", detail: ["upstream": "api.openai.com", "upstreamStatus": "200"]),
            event(-140, .secretUse, "OPENAI_API_KEY", detail: ["upstream": "api.openai.com", "upstreamStatus": "200"]),
            event(-120, .secretUse, TermWall.githubSecret, detail: ["method": "GET", "path": "/repos/a/b/pulls/731",
                                                                     "upstreamStatus": "200"]),
        ], now: now, calendar: calendar)
        state.runLedger.setTurns(runtime: runtime, turns: [
            TermTurn(number: 1, ended: now.addingTimeInterval(-650), files: 3, names: ["Sources/clock.ts", "clock.spec.ts", "a"]),
            TermTurn(number: 2, ended: now.addingTimeInterval(-600), files: 1, names: ["Package.swift"]),
            TermTurn(number: 3, ended: now.addingTimeInterval(-400), files: 2, names: ["README.md", "Makefile"]),
        ], current: TermTurnNow(state: .busy, since: now.addingTimeInterval(-390), files: 4, names: ["x"]))
        return state
    }

    static func text(_ state: TermState, width: Int = 80, height: Int = 24) -> [String] {
        TermScreenTests.text(state, width: width, height: height)
    }

    // MARK: - The ledger

    @Test func onlyTheNewestOpenRunInAFolderIsRunning() throws {
        let older = "0A3C9000-0000-4000-8000-000000000003"
        var state = Self.busyRun()
        state.absorb(audit: [Self.started(-7_200, runtime: older, workspace: "BBBB0000-0000-4000-8000-000000000004")],
                     now: Self.now, calendar: Self.calendar)
        let runs = state.runs
        #expect(runs.filter(\.isRunning).map(\.id) == ["cc8a1"])
        let stranded = try #require(runs.first { $0.id == "0a3c9" })
        #expect(stranded.facts.stranded)
        #expect(state.runLedger.candidates(now: Self.now).map(\.runtime) == [Self.runtime.lowercased()])
    }

    @Test func aBoxThatStopsAnsweringIsNotRunning() {
        var state = Self.busyRun()
        state.runLedger.setTurns(runtime: Self.runtime, turns: nil, current: nil, reachable: false)
        #expect(state.runs.first?.isRunning == false)
        #expect(state.runs.first?.facts.stranded == true)
        #expect(!state.animating)
        // It is still asked again: a box that answers later runs again.
        #expect(state.runLedger.candidates(now: Self.now).count == 1)
        state.runLedger.setTurns(runtime: Self.runtime, turns: nil, current: nil, reachable: true)
        #expect(state.runs.first?.isRunning == true)
    }

    @Test func rvsOwnSelfTestBoxesAreNotRuns() {
        var state = TermState(now: Self.now, mode: .guarding, calendar: Self.calendar)
        state.absorb(audit: [
            Self.event(-30, .runtimeSession, "/private/tmp/rv-containment-8B0396CF", decision: .info,
                       detail: ["backend": "microvm"]),
        ], now: Self.now, calendar: Self.calendar)
        #expect(state.runs.isEmpty)
        #expect(state.runLedger.candidates(now: Self.now).isEmpty)
    }

    @Test func aWorkingRunAnimatesAndAnIdleOneDoesNot() {
        var state = Self.busyRun()
        #expect(state.animating)
        state.runLedger.setTurns(runtime: Self.runtime, turns: nil,
                                 current: TermTurnNow(state: .idle, since: Self.now, files: 0, names: []))
        #expect(!state.animating)
    }

    @Test func aRunComesFromTheAuditLogAndItsWallLinesFold() {
        let state = Self.busyRun()
        let run = state.runs.first
        #expect(run?.id == "cc8a1")
        #expect(run?.facts.agent == "claude")
        #expect(run?.facts.wall == "micro-VM")
        #expect(run?.status == .working)
        #expect(run?.lines.map(\.kind) == [.net, .key, .gh])
        #expect(run?.lines.first { $0.kind == .key }?.count == 2)
        #expect(run?.lines.last?.subject == "GET /repos/a/b/pulls/731")
        #expect(run?.totals == "10 files · 1 site · 1 key")
    }

    @Test func aRunEndsWithItsRuntime() {
        var state = Self.busyRun()
        state.absorb(audit: [Self.event(-5, .runtimeEnded, "/Users/chris/code/app", decision: .info)], now: Self.now,
                     calendar: Self.calendar)
        #expect(state.runs.first?.status == .finished)
        #expect(state.runs.first?.duration(now: Self.now) == 719)
    }

    /// rv's proxy denial log has no box id. It is never guessed onto a
    /// box, even the only one open (20 Dec: a stray guess blamed a run):
    /// it counts and shows in Stream under "a box".
    @Test func anUntaggedDenialGoesToNoBox() {
        var one = TermState(now: Self.now, calendar: Self.calendar)
        let denial = Self.event(-10, .egressDenied, "paste.rs:443", decision: .denied, runtime: nil, workspace: nil,
                                source: "egress-denials.jsonl")
        one.absorb(audit: [Self.started(), denial], now: Self.now, calendar: Self.calendar)
        #expect(one.runs.first?.lines.isEmpty == true)
        #expect(one.today.stopped == 1)
        #expect(one.streamRows.contains { $0.agent == "a box" && $0.event == .stopped })

        var two = TermState(now: Self.now, calendar: Self.calendar)
        two.absorb(audit: [Self.started(), Self.started(runtime: "BBBB0000-0000-4000-8000-000000000003",
                                                         workspace: "CCCC0000-0000-4000-8000-000000000004"), denial],
                   now: Self.now, calendar: Self.calendar)
        #expect(two.runs.allSatisfy { $0.lines.isEmpty })

        var sandbox = TermState(now: Self.now, calendar: Self.calendar)
        let mcp = Self.event(-10, .egressDenied, "paste.rs:443", decision: .denied, runtime: nil, workspace: nil,
                             source: "rv mcp serve")
        sandbox.absorb(audit: [Self.started(), mcp], now: Self.now, calendar: Self.calendar)
        #expect(sandbox.runs.first?.lines.isEmpty == true)
    }

    @Test func aHostAgentsRowsStayOutOfRuns() {
        var state = TermState(now: Self.now, calendar: Self.calendar)
        state.absorb(audit: [Self.event(-10, .secretUse, "OPENAI_API_KEY", runtime: nil, workspace: nil)], now: Self.now,
                     calendar: Self.calendar)
        #expect(state.runs.isEmpty)
        #expect(state.rows.isEmpty)
    }

    @Test func theStatusFollowsTheGuest() {
        var state = Self.busyRun()
        state.runLedger.setTurns(runtime: Self.runtime, turns: nil, current: TermTurnNow(state: .idle))
        #expect(state.runs.first?.status == .idle)
        state.runLedger.setTurns(runtime: Self.runtime, turns: nil, current: nil)
        #expect(state.runs.first?.status == .running)
    }

    // MARK: - Screens

    @Test func glanceShowsTheRunningBoxAndEnterOpensIt() {
        var state = Self.busyRun()
        let lines = Self.text(state)
        #expect(lines.contains { $0.contains("claude is working in app.  Nothing needs you.") })
        #expect(lines.contains { $0.hasPrefix("   1  ● claude   app            turn 4") && $0.trimmingCharacters(in: .whitespaces).hasSuffix("12m 04s") })
        #expect(lines.contains { $0.contains("✓ GitHub GET /repos/a/b/pulls/731") })
        #expect(lines[23].contains("⏎ open run"))
        let opened = state.press(.enter, width: 80)
        #expect(opened)
        #expect(state.openRun == "cc8a1")
        let page = Self.text(state)
        // Runs are numbered like rv log; the short id stays out of sight.
        #expect(page[0].contains("Glance    Stream    ›  run 1"))
        #expect(!page.contains { $0.contains("cc8a1") })
        #expect(page.contains { $0.hasPrefix("   run 1  ⠋ claude is working in ~/code/app") && $0.hasSuffix("turn 4 · 12m 04s") })
        #expect(page.contains { $0 == "   nothing stopped  ·  10 files so far  ·  1 key used" })
        #expect(page.contains { $0.contains("▸ ✓ turn 2  1 file · Package.swift") && $0.hasSuffix("[50s]") })
        #expect(page.contains { $0.contains("turn 4  working · 4 files so far") })
        #expect(page.contains { $0.contains("Left the box") && $0.hasSuffix("● live") })
        #expect(page.contains { $0.contains("✓ used OPENAI_API_KEY → api.openai.com") && $0.hasSuffix("×2") })
        #expect(page.contains { $0.contains("Lands in ~/code/app") && $0.contains("when it ends") })
        #expect(!page.contains { $0.contains("Wall") || $0.contains("way back") || $0.contains("rv box done") })
        let wide = Self.text(state, width: 130, height: 30)
        #expect(wide.contains { $0.contains("▸ ✓ turn 1  3 files · clock.ts, clock.spec.ts, a") && $0.contains("[1m 14s] │") })
        #expect(wide.contains { $0.contains("Turns  3 done") && $0.contains("│ Left the box") && $0.hasSuffix("● live") })
        #expect(wide.contains { $0.contains("in a micro-VM · turn 4 · 12m 04s") })
        #expect(page[23].contains("u rewind last turn") && page[23].contains("esc back"))
        #expect(page.allSatisfy { $0.count <= 80 })
        let closed = state.press(.navigation(.escape), width: 80)
        #expect(closed)
        #expect(state.openRun == nil)
    }

    @Test func undoAsksFirstAndOnlyTheOwnerRunsIt() {
        var state = Self.busyRun()
        state.open(run: "cc8a1")
        state.canAnswer = true
        state.press(.undo, width: 80)
        #expect(state.confirmingUndo == "cc8a1")
        #expect(Self.text(state)[23].contains("Rewind the last turn?"))
        state.press(.navigation(.escape), width: 80)
        #expect(state.confirmingUndo == nil)
        #expect(state.takeUndo() == nil)
        state.press(.undo, width: 80)
        state.press(.enter, width: 80)
        #expect(state.takeUndo() == TermUndoRequest(run: "cc8a1", runtime: Self.runtime.lowercased(),
                                                    project: "/Users/chris/code/app"))
        #expect(state.takeUndo() == nil)

        var guest = Self.busyRun()
        guest.open(run: "cc8a1")
        guest.press(.undo, width: 80)
        guest.press(.enter, width: 80)
        #expect(guest.takeUndo() == nil)
        #expect(guest.message?.command == "cd /Users/chris/code/app && rv undo")
    }

    @Test func aFinishedRunIsItsReceipt() {
        var state = Self.busyRun()
        state.absorb(audit: [
            Self.event(-30, .egressUpload, "paste.rs", decision: .denied, detail: ["bytes": "18432"]),
            Self.event(-5, .runtimeEnded, "/Users/chris/code/app", decision: .info),
        ], now: Self.now, calendar: Self.calendar)
        state.open(run: "cc8a1")
        let page = Self.text(state)
        #expect(page.contains { $0 == "   run 1  ✓ claude finished in ~/code/app" })
        #expect(page.contains { $0 == "   ✕ 1 stopped  ·  10 files changed  ·  1 key used" })
        #expect(page.contains { $0.contains("✕ tried to upload to paste.rs") && $0.hasSuffix("stopped · 18 KB") })
        #expect(page.contains { $0.contains("10 files changed") && $0.contains("for ~/code/app") })
        #expect(page[23].contains("e reopen in its box") && page[23].contains("esc back") && !page[23].contains("rewind"))
        let wide = Self.text(state, width: 132, height: 30)
        #expect(wide.contains { $0.contains("✓ claude finished in ~/code/app") && $0.hasSuffix("in a micro-VM · 07:47 – 07:59 · 11m 59s") })
    }

    @Test func aNarrowWindowIsTheSidePane() {
        let state = Self.busyRun()
        let lines = Self.text(state, width: 44)
        #expect(lines[0].contains("claude · cc8a1") && lines[0].hasSuffix("12m 04s"))
        #expect(lines.contains { $0.contains("✓ 1  3 files") })
        #expect(lines.contains { $0.contains("OPENAI_API_KEY ×2") })
        #expect(lines.allSatisfy { $0.count <= 44 })
    }

    @Test func theSidePaneCountsOnlyThisRunsTurns() {
        var state = Self.busyRun()
        state.runLedger.setTurns(runtime: Self.runtime, turns: [
            TermTurn(number: 1, ended: Self.now.addingTimeInterval(-9_000), files: 3, names: []),
            TermTurn(number: 2, ended: Self.now.addingTimeInterval(-7_800), files: 1, names: []),
            TermTurn(number: 3, ended: Self.now.addingTimeInterval(-600), files: 2, names: []),
        ], current: nil)
        let lines = Self.text(state, width: 50)
        #expect(lines.contains { $0.contains("2 turns from earlier runs") })
        #expect(lines.contains { $0.contains("✓ 1  2 files") && $0.contains("[2m 04s]") })
        #expect(!lines.contains { $0.contains("✓ 2") || $0.contains("✓ 3") })
    }

    @Test func streamTagsBoxLinesAndBFiltersThem() {
        var state = Self.busyRun()
        state.absorb(decisions: [TermScreenTests.decision(-60, "swift build")], now: Self.now, calendar: Self.calendar)
        state.navigation.open(.stream)
        let lines = Self.text(state)
        // A box line carries its run's number; a command on this Mac doesn't.
        #expect(lines.contains { $0.contains("✓  claude · 1") && $0.contains("OPENAI_API_KEY") })
        #expect(lines.contains { $0.contains("✓  claude        swift build") })
        #expect(lines[2].hasPrefix("   Today   1 command  ·  ✕ 0 stopped"))
        state.press(.boxOnly, width: 80)
        #expect(!state.streamRows.contains { $0.run == nil })
        #expect(state.streamRows.count == 3)
    }

    @Test(arguments: [(80, 24), (44, 24), (240, 70), (60, 20)])
    func everyRunFrameFits(width: Int, height: Int) {
        var state = Self.busyRun()
        for view in TermView.allCases {
            state.navigation.open(view)
            let lines = Self.text(state, width: width, height: height)
            #expect(lines.count == height)
            #expect(lines.allSatisfy { $0.count <= width })
        }
        state.open(run: "cc8a1")
        let page = Self.text(state, width: width, height: height)
        #expect(page.allSatisfy { $0.count <= width })
    }
}
