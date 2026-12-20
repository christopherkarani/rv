import ArgumentParser
import Foundation
import Testing
import RVDomain
import RVPresentation
import RVTheme
@testable import RVCLI

/// Q3: bare `rv` opens rv term only on a terminal a person is at. Pipes,
/// scripts, agents and CI get the status lines (the one look, 2026-12-20).
@Suite("bare rv")
struct BareRVTests {
    static let person = ["TERM": "xterm-256color", "HOME": "/Users/chris"]

    @Test func aPersonAtATerminalGetsRvTerm() {
        #expect(BareRV.route(stdinIsTTY: true, stdoutIsTTY: true, environment: Self.person) == .term)
    }

    /// Off a terminal bare `rv` prints the status lines, the same words a
    /// person sees (was the help page before the one look).
    @Test(arguments: [(false, false), (true, false), (false, true)])
    func aPipeOrAScriptGetsTheStatusLines(stdin: Bool, stdout: Bool) {
        #expect(BareRV.route(stdinIsTTY: stdin, stdoutIsTTY: stdout, environment: Self.person) == .status)
        var agent = Self.person
        agent["CLAUDECODE"] = "1"
        #expect(BareRV.route(stdinIsTTY: stdin, stdoutIsTTY: stdout, environment: agent) == .status)
        var ci = Self.person
        ci["CI"] = "0"
        #expect(BareRV.route(stdinIsTTY: stdin, stdoutIsTTY: stdout, environment: ci) == .status)
    }

    @Test(arguments: ["CLAUDECODE", "CLAUDE_CODE_ENTRYPOINT", "CODEX_THREAD_ID", "CURSOR_AGENT", "OPENCODE", "GROK_X", "GEMINI_CLI", "CLINE_TASK_ID", "COPILOT_CLI", "WINDSURF_SESSION", "CODEX_CLI"])
    func anAgentOnATerminalKeepsTheFourLines(marker: String) {
        var environment = Self.person
        environment[marker] = "1"
        #expect(BareRV.route(stdinIsTTY: true, stdoutIsTTY: true, environment: environment) == .status)
    }

    @Test func ciAndADumbTerminalKeepTheFourLines() {
        var ci = Self.person
        ci["CI"] = "true"
        #expect(BareRV.route(stdinIsTTY: true, stdoutIsTTY: true, environment: ci) == .status)
        ci["CI"] = "0"
        #expect(BareRV.route(stdinIsTTY: true, stdoutIsTTY: true, environment: ci) == .term)
        var dumb = Self.person
        dumb["TERM"] = "dumb"
        #expect(BareRV.route(stdinIsTTY: true, stdoutIsTTY: true, environment: dumb) == .status)
    }

    /// The piped command list is the same bytes `rv --help` prints.
    @Test func thePipedPageIsRootHelp() {
        #expect(HelpDispatch.topic(arguments: []) == .root)
    }

    @Test func rvStatusIsACommandWithItsOwnPage() throws {
        let parsed = try RV.parseAsRoot(["status"])
        #expect(parsed is StatusSummary)
        #expect(HelpDispatch.topic(arguments: ["status", "--help"]) == .status)
        #expect(CommandVocabulary.Command(rawValue: "status") == .status)
    }

    @Test func rootHelpStillFitsOneScreen() {
        let text = HelpDispatch.text(.root, palette: colorOffPalette)
        let lines = text.split(separator: "\n", omittingEmptySubsequences: false).dropLast()
        #expect(lines.count < 30)
        #expect(lines.allSatisfy { $0.count <= 80 })
        // The five-word cut: bare rv is one of the five words; term and
        // status are on rv help all as its other spellings.
        #expect(text.contains("\n  rv  "))
        #expect(HelpDispatch.text(.all, palette: colorOffPalette).contains("rv, term, status"))
    }
}
