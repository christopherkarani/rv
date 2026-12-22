import Testing
@testable import RVCLI

/// Command counts carry rv's own command names only, never a word typed.
struct CommandCountingTests {
    @Test(arguments: [
        ([], 0, "rv"),
        (["status"], 0, "status"),
        (["log"], 1, "log_failed"),
        (["keys", "list"], 0, "keys_list"),
        (["nosuchcommand", "/Users/ann/secret"], 64, "unknown_usage"),
        (["--help"], 0, "help"),
        (["claude"], 130, "claude_cancelled"),
    ] as [([String], Int32, String)])
    func keys(_ arguments: [String], _ code: Int32, _ key: String) {
        #expect(CommandCounting.key(arguments: arguments, exitCode: code, environment: [:]) == key)
    }

    @Test func hookCallsAreNotCounted() {
        #expect(CommandCounting.key(arguments: ["hook", "claude"], exitCode: 0, environment: [:]) == nil)
    }

    @Test func agentsAndCIAreCountedApart() {
        #expect(CommandCounting.key(arguments: ["status"], exitCode: 0, environment: ["CLAUDECODE": "1"]) == "agent_status")
        #expect(CommandCounting.key(arguments: ["status"], exitCode: 0, environment: ["CI": "true"]) == "ci_status")
    }

    @Test func boxFailureCodesAreRvsOwnWords() {
        #expect(BoxStartFailure.code("the workspace host did not answer within 5 s") == "the_workspace_host_did_not_answer")
        #expect(BoxStartFailure.code("something about /Users/ann/project") == "other")
    }
}
