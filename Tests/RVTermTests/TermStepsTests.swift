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
