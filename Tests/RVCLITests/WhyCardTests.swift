import Foundation
import Testing
import RVDomain
import RVTheme
@testable import RVCLI

/// `rv why` and `rv test` print the same card the agent's stop shows
/// (agreed mockup, rv-why artboard): verdict and harm, the safer command,
/// the person's step, then the rule (dim) and where to read more. The full
/// frame stays behind `rv why … --all` and `rv test --explain`.
@Suite("rv why card")
struct WhyCardTests {
    static let resetHard = EvaluationResult(outcome: .deny(
        Deny(
            ruleID: RuleID(pack: .coreGit, pattern: "reset-hard"),
            reason: "git reset --hard destroys uncommitted changes. Use 'git stash' first."),
        matched: nil))

    static func render(_ kind: CLIKind, _ result: EvaluationResult, _ command: String) throws -> CLIResult {
        try CommandRun.render(
            kind: kind, result: result, command: ShellCommand(rawValue: command),
            probe: probe, requested: .pretty)
    }

    static let probe = ThemeProbe(
        stdinIsTTY: true, stdoutIsTTY: true, jsonFlag: false, robotFlag: false, plainFlag: true,
        noColorFlag: false, ci: false, noColorEnv: false, termDumb: false)

    @Test func whyAndTestPrintTheSameCard() throws {
        let why = try Self.render(.explain, Self.resetHard, "git reset --hard")
        let test = try Self.render(.test, Self.resetHard, "git reset --hard")
        // Only the header's word differs: `rv why` and `rv test`.
        #expect(why.stdout.hasPrefix("◆ rv why · stopped\n"))
        #expect(test.stdout.hasPrefix("◆ rv test · stopped\n"))
        #expect(why.stdout.drop { $0 != "\n" } == test.stdout.drop { $0 != "\n" })
        // rv why reports; rv test fails on a stop.
        #expect(why.exitCode == 0)
        #expect(test.exitCode == 1)
    }

    @Test func stopCardHasTheMockupLines() throws {
        let lines = try Self.render(.explain, Self.resetHard, "git reset --hard").stdout
            .split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
        #expect(lines.first == "◆ rv why · stopped")
        #expect(lines[2] == "    git reset --hard")
        #expect(lines[3] == "    Throws away changes you haven't committed.")
        #expect(lines.contains { $0.hasPrefix("  You    meant it? run it yourself, in your terminal") })
        #expect(lines.contains { $0.hasPrefix("  Rule   core.git/reset-hard") })
        #expect(lines.last { $0.isEmpty == false } == "> Everything rv checked: rv why 'git reset --hard' --all")
        let text = lines.joined(separator: "\n")
        #expect(text.contains("Result:") == false)
        #expect(text.contains("RV EXPLAIN") == false)
        #expect(text.contains("unlock") == false)
    }

    @Test func allowSaysItRuns() throws {
        let out = try Self.render(.explain, EvaluationResult(outcome: .plain), "ls").stdout
        #expect(out == "◆ rv why\n\n✓ Runs · nothing rv stops matches\n")
        #expect(try Self.render(.test, EvaluationResult(outcome: .plain), "ls").exitCode == 0)
    }

    @Test func allAndExplainKeepTheFullFrame() throws {
        let all = try Self.render(.explainAll, Self.resetHard, "git reset --hard").stdout
        #expect(all.contains("✕ Stops ·") == false)
        let frame = try Self.render(.testExplain, Self.resetHard, "git reset --hard").stdout
        #expect(frame.contains("Decision: "))
    }

    /// In colour: the red ◆, the STOPPED pill and the red bar.
    @Test func colourDrawsThePillAndTheBar() {
        let colour = Palette(for: ColorCapability(colorsEnabled: true))
        let lines = WhyCard.render(
            result: Self.resetHard, observed: nil, command: ShellCommand(rawValue: "git reset --hard"), cwd: nil,
            elapsed: nil, palette: colour, protectTool: { _ in nil })
        let ink = Ink(colour)
        #expect(lines[0].hasPrefix(ink.title("why", state: .stopped) + "  " + ink.pill(.stopped)))
        #expect(lines[2] == "  " + ink.bar(.bad, ink.name("git reset --hard")))
    }
}
