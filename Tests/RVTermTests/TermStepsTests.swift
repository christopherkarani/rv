import Foundation
import RVHistory
import Testing
@testable import RVTerm

/// What the agent did in the box: the holder's kept rows read back as steps
/// and turns, and tied to their run.
@Suite("rv term box steps")
struct TermStepsTests {
    static let now = TermScreenTests.now
    static let project = "/Users/chris/code/app"

    static func row(_ offset: TimeInterval, _ kind: String, _ fields: String = "") -> String {
        let t = now.timeIntervalSince1970 + offset
        return "{\"t\":\(t),\"k\":\"\(kind)\"" + (fields.isEmpty ? "" : "," + fields) + "}"
    }

    static let rows = [
        row(-300, "prompt", #""s":"add a login form""#),
        row(-299, "read", #""id":"r1","s":"/rv/project/tree/src/a.ts""#),
        row(-298.5, "done", #""id":"r1","ok":true"#),
        row(-298, "run", #""id":"c1","s":"npm test""#),
        row(-292, "done", #""id":"c1","ok":false,"x":1,"ms":6000"#),
        row(-290, "edit", #""id":"e1","s":"/Users/chris/code/app/src/a.ts","a":3,"r":1"#),
        row(-289.8, "done", #""id":"e1","ok":true,"a":4,"r":1"#),
        row(-288, "said", #""s":"Tests pass now.""#),
        row(-287, "end"),
        row(-100, "prompt", #""s":"now wire it to the API""#),
        row(-99, "run", #""id":"c2","s":"npm run build""#),
        "not json",
        row(-98, "bogus", #""s":"x""#),
        row(-97, "done", #""id":"nobody","ok":false"#),
    ]

    @Test func rowsBecomeStepsWithTheirResults() {
        let steps = TermSteps.decode(rows: Self.rows, agent: "pi", seat: nil, project: Self.project)
        #expect(steps.map(\.kind) == [.prompt, .read, .run, .edit, .said, .end, .prompt, .run])
        #expect(steps[1].subject == "src/a.ts", "paths read relative to the project")
        #expect(steps[3].subject == "src/a.ts", "the Mac path the tree is mounted at too")
        #expect(steps[2].ok == false)
        #expect(steps[2].exitCode == 1)
        #expect(steps[2].took == 6)
        #expect(steps[3].added == 4, "the result's line counts win")
        #expect(steps[7].isOpen, "a command with no result yet is running")
        #expect(steps.allSatisfy { $0.agent == "pi" })
    }

    @Test func stepsGroupIntoTurnsByPrompt() {
        let turns = TermSteps.turns(TermSteps.decode(rows: Self.rows, agent: "pi", seat: nil, project: Self.project))
        #expect(turns.count == 2)
        #expect(turns[0].prompt == "add a login form")
        #expect(turns[0].ended == Self.now.addingTimeInterval(-287))
        #expect(turns[0].said == "Tests pass now.")
        #expect(turns[0].summary == "1 file · 1 command (1 failed)")
        #expect(turns[1].prompt == "now wire it to the API")
        #expect(turns[1].ended == nil, "still working")
        #expect(turns[1].summary == "1 command")
    }

    @Test func aTurnANewerPromptFollowedIsOver() {
        let rows = [Self.row(-50, "prompt", #""s":"one""#), Self.row(-49, "run", #""id":"a","s":"ls""#),
                    Self.row(-48, "done", #""id":"a","ok":true"#), Self.row(-10, "prompt", #""s":"two""#)]
        let turns = TermSteps.turns(TermSteps.decode(rows: rows, agent: "claude", seat: nil, project: Self.project))
        #expect(turns.map(\.prompt) == ["one", "two"])
        #expect(turns[0].ended == Self.now.addingTimeInterval(-48))
    }

    @Test func untrustedTextIsCleaned() {
        let rows = [Self.row(-5, "run", #""id":"a","s":"echo \u001b[2Jhi""#)]
        let steps = TermSteps.decode(rows: rows, agent: "claude", seat: nil, project: Self.project)
        #expect(steps.first?.subject.contains("\u{1b}") == false)
    }

    @Test func aRunGetsItsOwnAgentsStepsInItsTime() throws {
        var state = TermState(now: Self.now, mode: .guarding, calendar: TermScreenTests.calendar)
        state.absorb(audit: [
            AuditEvent(time: Self.now.addingTimeInterval(-400), kind: .runtimeSession, decision: .info, subject: Self.project,
                       workspace: TermRunTests.workspace, runtime: TermRunTests.runtime, source: "test",
                       detail: ["backend": "microvm", "host": "pi"]),
        ], now: Self.now)
        var steps = TermSteps.decode(rows: Self.rows, agent: "pi", seat: nil, project: Self.project)
        steps += TermSteps.decode(rows: [Self.row(-200, "run", #""id":"z","s":"codex thing""#)], agent: "codex", seat: nil,
                                  project: Self.project)
        steps += TermSteps.decode(rows: [Self.row(-900, "run", #""id":"y","s":"before the run""#)], agent: "pi", seat: nil,
                                  project: Self.project)
        state.setSteps(project: Self.project, steps: steps)
        let run = try #require(state.runs.first)
        #expect(run.steps.contains { $0.subject == "codex thing" } == false, "another agent's")
        #expect(run.steps.contains { $0.subject == "before the run" } == false, "before this run")
        #expect(run.stepTurns.count == 2)
        #expect(run.currentStep?.subject == "npm run build")
        #expect(run.stepTotals.commands == 2)
        #expect(run.stepTotals.failed == 1)
        #expect(run.stepTotals.files == 1)
    }
}

extension TermStepsTests {
    /// A pi run six minutes in: two turns done, the third building.
    static func liveRun() -> TermState {
        var state = TermState(now: now, mode: .guarding, calendar: TermScreenTests.calendar)
        state.absorb(audit: [
            AuditEvent(time: now.addingTimeInterval(-400), kind: .runtimeSession, decision: .info, subject: project,
                       workspace: TermRunTests.workspace, runtime: TermRunTests.runtime, source: "test",
                       detail: ["backend": "microvm", "host": "pi"]),
            AuditEvent(time: now.addingTimeInterval(-40), kind: .secretUse, decision: .denied, subject: "OPENROUTER_API_KEY",
                       workspace: TermRunTests.workspace, runtime: TermRunTests.runtime, source: "test", detail: [:]),
        ], now: now)
        let rows = [
            row(-380, "prompt", #""s":"add a login form to the settings page""#),
            row(-379, "run", #""id":"a","s":"npm test""#), row(-370, "done", #""id":"a","ok":true,"ms":9000"#),
            row(-360, "end"),
            row(-300, "prompt", #""s":"the tests fail on CI, fix them""#),
            row(-299, "edit", #""id":"b","s":"jest.config.js","a":2,"r":1"#), row(-298, "done", #""id":"b","ok":true"#),
            row(-250, "end"),
            row(-63, "prompt", #""s":"now wire it to the API""#),
            row(-60, "read", #""id":"r1","s":"/rv/project/tree/src/api/client.ts""#), row(-60, "done", #""id":"r1","ok":true"#),
            row(-59, "read", #""id":"r2","s":"/rv/project/tree/src/settings/LoginForm.tsx""#), row(-59, "done", #""id":"r2","ok":true"#),
            row(-55, "edit", #""id":"c","s":"/rv/project/tree/src/settings/LoginForm.tsx","a":24,"r":3"#),
            row(-55, "done", #""id":"c","ok":true"#),
            row(-51, "run", #""id":"d","s":"npm test -- settings""#), row(-45, "done", #""id":"d","ok":false,"x":1,"ms":6200"#),
            row(-44, "edit", #""id":"e","s":"/rv/project/tree/src/settings/LoginForm.test.tsx","a":8,"r":2"#),
            row(-44, "done", #""id":"e","ok":true"#),
            row(-41, "run", #""id":"f","s":"npm test -- settings""#), row(-35, "done", #""id":"f","ok":true,"ms":5900"#),
            row(-30, "said", #""s":"Tests pass. Building once to check types before I wire the fetch call.""#),
            row(-2, "run", #""id":"g","s":"npm run build""#),
        ]
        state.setSteps(project: project, steps: TermSteps.decode(rows: rows, agent: "pi", seat: nil, project: project))
        return state
    }

    @Test(arguments: [(132, 34), (80, 24)]) func theRunPageShowsTheTimeline(width: Int, height: Int) {
        var state = Self.liveRun()
        state.open(run: TermRunID.short(TermRunTests.runtime))
        let page = TermRunTests.text(state, width: width, height: height)
        if ProcessInfo.processInfo.environment["RV_TERM_PRINT"] != nil { print(page.joined(separator: "\n")) }
        #expect(page.allSatisfy { $0.count <= width })
        #expect(page.contains { $0.contains("\"now wire it to the API\"") })
        #expect(page.contains { $0.contains("npm test -- settings") && $0.contains("exit 1") })
        // The key the box was refused, in the turn and under Left the box.
        #expect(page.contains { $0.contains("key") && $0.contains("OPENROUTER_API_KEY") && $0.contains("✕ refused") })
        #expect(page.contains { $0.contains("Left the box") })
        #expect(page.contains { $0.contains("✕ tried to use OPENROUTER_API_KEY") && $0.hasSuffix("refused") })
        #expect(page.contains { $0.contains("pi is running npm run build") })
    }

    @Test(arguments: [(132, 34), (80, 24)]) func glanceSaysWhatTheAgentIsDoing(width: Int, height: Int) {
        let state = Self.liveRun()
        let page = TermRunTests.text(state, width: width, height: height)
        if ProcessInfo.processInfo.environment["RV_TERM_PRINT"] != nil { print(page.joined(separator: "\n")) }
        #expect(page.allSatisfy { $0.count <= width })
        #expect(page.contains { $0.contains("pi is running npm run build") })
    }
}

extension TermStepsTests {
    @Test("Stream lists box commands with a box tag; a failed one says exit, not stopped")
    func streamShowsBoxCommands() throws {
        var state = Self.liveRun()
        let rows = state.streamRows.filter(\.fromBox)
        #expect(rows.map(\.text).contains("npm run build"))
        let failed = try #require(rows.first { $0.failed })
        #expect(failed.text == "npm test -- settings")
        #expect(failed.exitCode == 1)
        #expect(failed.event == .ran)
        #expect(rows.allSatisfy { $0.run != nil && $0.id < 0 })
        state.stopsOnly = true
        #expect(state.streamRows.allSatisfy { !$0.fromBox })
        state.stopsOnly = false
        state.boxOnly = true
        #expect(state.streamRows.contains { $0.fromBox })
        state.boxOnly = false
        state.navigation.open(.stream)
        for (width, height) in [(132, 34), (80, 24)] {
            let page = TermRunTests.text(state, width: width, height: height)
            if ProcessInfo.processInfo.environment["RV_TERM_PRINT"] != nil { print(page.joined(separator: "\n")) }
            #expect(page.allSatisfy { $0.count <= width })
            #expect(page.contains { $0.contains("✕") && $0.contains("npm test -- settings") && $0.contains("exit 1") })
        }
        // ⏎ on the failed command: it failed in the box; rv did not stop it.
        state.selectedRowID = failed.id
        _ = state.press(.enter, width: 80)
        let sheet = TermRunTests.text(state, width: 80, height: 24)
        if ProcessInfo.processInfo.environment["RV_TERM_PRINT"] != nil { print(sheet.joined(separator: "\n")) }
        #expect(sheet.contains { $0.contains("Failed in the box") && $0.contains("exit 1") })
        #expect(!sheet.contains { $0.contains("Stopped") })
    }

    @Test("A key the gateway couldn't match reads as a key rv doesn't hold")
    func unknownKeyReadsPlainly() {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let event = AuditEvent(time: now, kind: .secretUse, decision: .denied, subject: "unknown",
                               workspace: TermRunTests.workspace, runtime: TermRunTests.runtime, source: "test", detail: [:])
        let line = TermWall.line(event)
        #expect(line?.subject == "a key rv doesn't hold")
        #expect(line?.detail == "refused")
    }
}

extension TermStepsTests {
    @Test("Glance's pick stays on its run when another box starts")
    func glancePickStaysOnItsRun() {
        var state = Self.liveRun()
        let mine = state.glanceRuns.first?.id
        state.absorb(audit: [
            AuditEvent(time: Self.now.addingTimeInterval(-1), kind: .runtimeSession, decision: .info, subject: "/Users/chris/code/other",
                       workspace: "ws-other", runtime: "microvm-other", source: "test",
                       detail: ["backend": "microvm", "host": "claude"]),
        ], now: Self.now)
        #expect(state.glanceRuns.count == 2)
        #expect(state.glanceRuns[safe: state.glanceRunIndex]?.id == mine)
        // It ends: the pick stays on it rather than jumping to another run.
        state.absorb(audit: [
            AuditEvent(time: Self.now, kind: .runtimeEnded, decision: .info, subject: Self.project,
                       workspace: TermRunTests.workspace, runtime: TermRunTests.runtime, source: "test", detail: [:]),
        ], now: Self.now)
        #expect(state.glanceRuns[safe: state.glanceRunIndex]?.id == mine)
    }

    @Test("A run that ended on a model error says so")
    func aModelErrorEndsTheRunVisibly() {
        let rows = [
            Self.row(-30, "prompt", #""s":"run npm test""#),
            Self.row(-28, "said", #""s":"402: This request requires more credits","ok":false"#),
            Self.row(-28, "end"),
        ]
        let steps = TermSteps.decode(rows: rows, agent: "pi", seat: nil, project: Self.project)
        let turn = TermSteps.turns(steps).last
        #expect(turn?.saidError == true)
        #expect(turn?.said == "402: This request requires more credits")
        let run = TermRun(facts: TermRunFacts(
            runtime: "r", agent: "pi", project: Self.project, wall: "micro-VM", started: Self.now.addingTimeInterval(-40),
            ended: Self.now.addingTimeInterval(-20)), steps: steps)
        #expect(run.endedOnError == "402: This request requires more credits")
    }

    @Test("A finished run counts what came home, also edits made through the shell")
    func landingCountsShellEdits() {
        var state = Self.liveRun()
        let ended = Self.now.addingTimeInterval(-1)
        state.absorb(audit: [
            AuditEvent(time: ended, kind: .runtimeEnded, decision: .info, subject: Self.project,
                       workspace: TermRunTests.workspace, runtime: TermRunTests.runtime, source: "test", detail: [:]),
        ], now: Self.now)
        state.setLandings([Self.project: [TermLanding(landed: ended.addingTimeInterval(5), files: 4, added: 9, removed: 1)]])
        let run = state.runs.first { $0.facts.project == Self.project }
        #expect(run?.isRunning == false)
        #expect(run?.stepTotals.files == 4)
    }
}
