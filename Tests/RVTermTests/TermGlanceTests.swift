import Foundation
import RVHistory
import Testing
@testable import RVTerm

@Suite("rv term Glance")
struct TermGlanceTests {
    static let now = TermRunTests.now
    static let calendar = TermRunTests.calendar
    static let older = "0A3C9000-0000-4000-8000-000000000003"

    /// The live run, plus an older run of the same folder that never finished.
    static func withStranded() -> TermState {
        var state = TermRunTests.busyRun()
        state.absorb(audit: [TermRunTests.started(-7_200, runtime: older, workspace: "BBBB0000-0000-4000-8000-000000000004"),
                             TermRunTests.event(-7_100, .runtimeSession, "/Users/chris/code/site", decision: .info,
                                                runtime: "0B3C9000-0000-4000-8000-000000000005",
                                                workspace: "CCCC0000-0000-4000-8000-000000000006",
                                                detail: ["backend": "microvm", "host": "claude"])],
                     now: now, calendar: calendar)
        // Its box stopped answering: it never finished.
        state.runLedger.setTurns(runtime: "0B3C9000-0000-4000-8000-000000000005", turns: nil, current: nil, reachable: false)
        return state
    }

    @Test func anEarlierRunInTheLiveBoxsFolderIsNotLost() {
        let groups = Self.withStranded().glanceGroups
        // 0a3c9 shares ~/code/app with the live run: its work comes home with it.
        #expect(groups.stranded.map(\.id) == ["0b3c9"])
        #expect(groups.earlier.map(\.id).contains("0a3c9"))
    }

    @Test func wideGlanceSplitsWithTheLiveWallOnTheRight() {
        let lines = TermRunTests.text(Self.withStranded(), width: 132, height: 30)
        #expect(lines.allSatisfy { $0.count <= 132 })
        #expect(lines.contains { $0.hasPrefix("   Live") && $0.contains("│ run cc8a1  claude · ~/code/app · micro-VM") })
        #expect(lines.contains { $0.contains("› ⠋ claude  ~/code/app") && $0.contains("12m 04s │") })
        #expect(lines.contains { $0.contains("Never finished  1") })
        #expect(lines.contains { $0.contains("○ claude  ~/code/site") })
        #expect(lines.contains { $0.contains("│ ▾ ⠋ turn 4  working · 4 files so far") })
        #expect(lines.contains { $0.contains("│   07:58:00  gh    GET /repos/a/b/pulls/731") })
        #expect(lines.contains { $0.contains("│ Home      rv box done  when it finishes") })
    }

    @Test func pickingARunThatNeverCameHomeOffersToBringItHome() {
        var state = Self.withStranded()
        _ = state.press(.down, width: 132)
        let lines = TermRunTests.text(state, width: 132, height: 30)
        #expect(lines.contains { $0.contains("│ run 0b3c9  claude · ~/code/site · never finished") && $0.hasSuffix("h bring home") })
        #expect(lines.contains { $0.contains("│ Home      cd ~/code/site && rv box done") })
        #expect(lines[29].contains("h bring home"))
        // Off the owner's terminal, h shows the command to type.
        _ = state.press(.bringHome, width: 132)
        #expect(state.takeHome() == nil)
        #expect(state.message?.command == "cd /Users/chris/code/site && rv box done")
        // At the owner's terminal, it asks the command to run it.
        state.canAnswer = true
        _ = state.press(.bringHome, width: 132)
        #expect(state.takeHome() == TermHomeRequest(run: "0b3c9", project: "/Users/chris/code/site"))
        #expect(state.takeHome() == nil)
    }

    @Test func aRunningRunIsNotBroughtHome() {
        var state = TermRunTests.busyRun()
        state.canAnswer = true
        _ = state.press(.bringHome, width: 80)
        #expect(state.takeHome() == nil)
        #expect(state.message?.text.contains("still running") == true)
    }

    @Test func narrowGlanceFoldsOldRunsToOneLine() {
        let lines = TermRunTests.text(Self.withStranded())
        #expect(lines.allSatisfy { $0.count <= 80 })
        #expect(lines.contains { $0.contains("Never finished 1  ~/code/site 1h ago") && $0.hasSuffix("h bring home") })
        #expect(lines.filter { $0.contains("╭") }.count == 1)
    }

    @Test func withRunsButNoneLiveTheSentenceSaysSo() {
        var state = Self.withStranded()
        state.runLedger.setTurns(runtime: TermRunTests.runtime, turns: nil, current: nil, reachable: false)
        let lines = TermRunTests.text(state)
        #expect(lines.contains { $0.trimmingCharacters(in: .whitespaces) == "Nothing is running." })
    }
}

@Suite("rv term run page accuracy")
struct TermRunAccuracyTests {
    static let now = TermRunTests.now

    @Test func turnsWithoutFileChangesStillCount() {
        let at = { (offset: TimeInterval) in Self.now.addingTimeInterval(offset) }
        let checkpoints = [
            TermTurn(number: 1, ended: at(-500), files: 2, names: ["a", "b"]),
            TermTurn(number: 2, ended: at(-100), files: 1, names: ["c"]),
        ]
        let marks: [(busy: Bool, at: Date)] = [
            (true, at(-600)), (false, at(-499)),  // turn with files
            (true, at(-400)), (false, at(-300)),  // a turn that changed nothing
            (true, at(-200)), (false, at(-101)),  // turn with files
        ]
        let turns = TermTurns.merge(checkpoints: checkpoints, marks: marks)
        #expect(turns.map(\.number) == [1, 2, 3])
        #expect(turns.map(\.files) == [2, 0, 1])
        #expect(turns[1].summary == "no files changed")
        #expect(turns.map(\.began) == [at(-600), at(-400), at(-200)])
    }

    @Test func withoutMarksTheCheckpointsAreTheTurns() {
        let checkpoints = [TermTurn(number: 1, ended: Self.now, files: 2, names: [])]
        #expect(TermTurns.merge(checkpoints: checkpoints, marks: nil) == checkpoints)
    }

    @Test func turnsFromAnEarlierRunFoldAndDoNotStretchThisRunsTimes() {
        var state = TermRunTests.busyRun()  // started 724 s ago
        state.runLedger.setTurns(runtime: TermRunTests.runtime, turns: [
            TermTurn(number: 1, ended: Self.now.addingTimeInterval(-7_000), files: 4, names: ["app.js"]),
            TermTurn(number: 2, ended: Self.now.addingTimeInterval(-600), files: 1, names: ["index.html"]),
        ], current: TermTurnNow(state: .busy, since: Self.now.addingTimeInterval(-60), files: 0, names: []))
        _ = state.press(.enter, width: 80)
        let page = TermRunTests.text(state)
        #expect(page.contains { $0.contains("↺ turn 1  from earlier runs in this box · 4 files") })
        // Turn 2 began when this run did, not when turn 1 ended two hours ago.
        #expect(page.contains { $0.contains("✓ turn 2  1 file · index.html") && $0.contains("[2m 04s]") })
        #expect(page.contains { $0.contains("turn 3  working") && $0.hasSuffix("1m 00s") })
        #expect(state.runs.first?.files == 1)
    }

    @Test func aFoldedTurnSaysWhatCrossedTheWall() {
        var state = TermRunTests.busyRun()
        _ = state.press(.enter, width: 80)
        let page = TermRunTests.text(state)
        #expect(page.contains { $0.contains("✓ turn 1") })
        state.runLedger.setTurns(runtime: TermRunTests.runtime, turns: [
            TermTurn(number: 1, ended: Self.now.addingTimeInterval(-10), files: 1, names: ["a"]),
        ], current: nil)
        let after = TermRunTests.text(state)
        #expect(after.contains { $0.contains("✓ turn 1  1 file · a · 1 site · 1 key · gh ×1") })
    }
}

@Suite("rv term closing runs")
struct TermCloseTests {
    @Test func xClosesAStoppedRunAndAsksFirstWhenItsBoxMayHoldWork() {
        var state = TermGlanceTests.withStranded()
        state.navigation.open(.glance)
        // Live run first: it can't be closed.
        state.press(.close, width: 132)
        #expect(state.closedRuns.isEmpty)
        #expect(state.message?.text.contains("still running") == true)
        // The run that never finished asks first.
        state.press(.down, width: 132)
        #expect(state.glanceRuns[state.glanceRunIndex].id == "0b3c9")
        state.press(.close, width: 132)
        #expect(state.confirmingClose == "0b3c9")
        #expect(TermRunTests.text(state, width: 132, height: 30)[29].contains("Close the box run in ~/code/site?"))
        state.press(.navigation(.escape), width: 132)
        #expect(state.closedRuns.isEmpty)
        state.press(.close, width: 132)
        state.press(.enter, width: 132)
        #expect(state.closedRuns == ["0b3c9000-0000-4000-8000-000000000005"])
        #expect(!state.glanceRuns.contains { $0.id == "0b3c9" })
        // An earlier run in the live box's folder just goes.
        let earlier = state.glanceRuns.firstIndex { $0.id == "0a3c9" } ?? -1
        while state.glanceRunIndex < earlier { state.press(.down, width: 132) }
        state.press(.close, width: 132)
        #expect(state.confirmingClose == nil)
        #expect(!state.glanceRuns.contains { $0.id == "0a3c9" })
    }
}
