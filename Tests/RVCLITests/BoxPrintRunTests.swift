import Testing
@testable import RVCLI

/// A run that prints and ends is Ready when its agent starts in the box.
@Suite("rv box print runs are Ready at the agent's start")
struct BoxPrintRunTests {
    @Test func printRunsAreKnownByTheAgentsOwnWords() {
        #expect(BoxPrintRun.isPrint(executable: "/usr/local/bin/pi", arguments: ["-p", "say ok"]))
        #expect(BoxPrintRun.isPrint(executable: "/usr/local/bin/claude", arguments: ["--model", "opus", "--print", "hi"]))
        #expect(BoxPrintRun.isPrint(executable: "/usr/local/bin/codex", arguments: ["exec", "hi"]))
        #expect(BoxPrintRun.isPrint(executable: "/usr/local/bin/opencode", arguments: ["run", "hi"]))
        #expect(BoxPrintRun.isPrint(executable: "/usr/local/bin/pi", arguments: []) == false)
        #expect(BoxPrintRun.isPrint(executable: "/usr/local/bin/claude", arguments: ["--resume"]) == false)
        #expect(BoxPrintRun.isPrint(executable: "/usr/local/bin/codex", arguments: ["resume", "exec"]) == false)
        #expect(BoxPrintRun.isPrint(executable: "/usr/local/bin/opencode", arguments: ["--continue"]) == false)
        #expect(BoxPrintRun.isPrint(executable: "/usr/bin/env", arguments: ["npm", "-p"]) == false)
    }
}
