import Foundation
import Testing
import RVDomain
import RVHooks
import RVPresentation
import RVTheme
@testable import RVCLI

private func snapshotDirectory() -> URL {
    URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent()
        .deletingLastPathComponent()
        .appendingPathComponent("RVTUITests/Fixtures/snapshots/phase-1b")
}

private func loadSnapshot(_ name: String) throws -> String {
    let url = snapshotDirectory().appendingPathComponent(name)
    let text = try String(contentsOf: url, encoding: .utf8)
    return text.hasSuffix("\n") ? String(text.dropLast()) : text
}

private func trimOneNewline(_ text: String) -> String {
    text.hasSuffix("\n") ? String(text.dropLast()) : text
}

/// `rv test`'s card without the `[2ms]` timing on its first line.
private func untimedCard(_ text: String) -> String {
    var lines = trimOneNewline(text).split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
    // The header's time (`rv test · stopped · [0.3s]`) depends on the machine.
    if let first = lines.first, first.hasSuffix("]"), let open = first.range(of: " · [", options: .backwards) {
        lines[0] = String(first[..<open.lowerBound])
    }
    return lines.joined(separator: "\n")
}

private func prettyProbe(
    plain: Bool = false, noColor: Bool = false, ci: Bool = false, noColorEnv: Bool = false, columns: Int = 80
) -> ThemeProbe {
    ThemeProbe(
        stdinIsTTY: true,
        stdoutIsTTY: true,
        jsonFlag: false,
        robotFlag: false,
        plainFlag: plain,
        noColorFlag: noColor,
        ci: ci,
        noColorEnv: noColorEnv,
        termDumb: false,
        columns: columns
    )
}

private func robotProbe() -> ThemeProbe {
    ThemeProbe(
        stdinIsTTY: false,
        stdoutIsTTY: false,
        jsonFlag: true,
        robotFlag: true,
        plainFlag: false,
        noColorFlag: false,
        ci: false,
        noColorEnv: false,
        termDumb: false
    )
}

/// `rv test` prints the stop card (agreed mockup), the same one `rv why`
/// prints; it exits 1 on a stop.
@Test func test_prettyDeny_resetHard_exit1() async throws {
    let result = try await cliRun(
        kind: .test,
        command: "git reset --hard",
        probe: prettyProbe(plain: true),
        requested: .automatic
    )
    #expect(result.exitCode == 1)
    #expect(untimedCard(result.stdout) == """
        ◆ rv test · stopped

            git reset --hard
            Throws away changes you haven't committed.

          Safer  git stash
                 sets them aside; git stash pop brings them back
          You    meant it? run it yourself, in your terminal
          Rule   core.git/reset-hard · part of rv protect git

        > Everything rv checked: rv why 'git reset --hard' --all
        """)
}

@Test func test_prettyAllow_gitStatus_exit0() async throws {
    let result = try await cliRun(
        kind: .test,
        command: "git status",
        probe: prettyProbe(plain: true),
        requested: .automatic
    )
    #expect(result.exitCode == 0)
    #expect(untimedCard(result.stdout) == "◆ rv test\n\n✓ Runs · nothing rv stops matches")
    #expect(!result.stdout.localizedCaseInsensitiveContains("blocked"))
    #expect(!result.stdout.contains("denied"))
}

@Test func explain_prettyDeny_exit0() async throws {
    let result = try await cliRun(
        kind: .explainAll,
        command: "git reset --hard",
        probe: prettyProbe(plain: true),
        requested: .automatic
    )
    #expect(result.exitCode == 0)
    #expect(trimOneNewline(result.stdout) == (try loadSnapshot("pretty-explain-git-reset-hard.txt")))
}

@Test func test_robotAllow_andDeny() async throws {
    let allow = try await cliRun(
        kind: .testExplain,
        command: "git status",
        probe: robotProbe(),
        requested: .robot
    )
    #expect(allow.exitCode == 0)
    #expect(trimOneNewline(allow.stdout) == (try loadSnapshot("robot-allow-git-status.json")))
    #expect(!allow.stdout.contains("\u{001B}"))
    #expect(!allow.stdout.contains("reason"))

    let deny = try await cliRun(
        kind: .testExplain,
        command: "git reset --hard",
        probe: robotProbe(),
        requested: .robot
    )
    #expect(deny.exitCode == 1)
    #expect(trimOneNewline(deny.stdout) == (try loadSnapshot("robot-deny-git-reset-hard.json")))
    #expect(!deny.stdout.contains("\u{001B}"))
    let object = try JSONSerialization.jsonObject(with: Data(deny.stdout.utf8))
    let json = try #require(object as? [String: Any])
    #expect(json["schema"] as? String == "rv.test.v1")
    #expect(json["decision"] as? String == "deny")
    #expect(json["pack_id"] as? String == "core.git")
    #expect(json["rule_id"] as? String == "core.git:reset-hard")
}

@Test func test_plainAndNoColor_haveNoEscape() async throws {
    for probe in [prettyProbe(plain: true), prettyProbe(noColor: true), prettyProbe(ci: true), prettyProbe(noColorEnv: true)] {
        let result = try await cliRun(
            kind: .testExplain,
            command: "git reset --hard",
            probe: probe,
            requested: .automatic
        )
        #expect(!result.stdout.utf8.contains(0x1B))
    }
}

@Test func hostDenyText_stashDropIsNil() async throws {
    let result = try await cliEvaluate("git stash drop")
    #expect(result.decision == .allow)
    guard case .hit(let match, _) = result.outcome else {
        Issue.record("expected stash-drop hit, got \(result.outcome)")
        return
    }
    #expect(match.ruleID.rawValue == "core.git:stash-drop")
    #expect(hostDenyText(from: result, command: ShellCommand(rawValue: "git stash drop")) == nil)
    let pretty = try CommandRun.render(
        kind: .test,
        result: result,
        command: ShellCommand(rawValue: "git stash drop"),
        probe: prettyProbe(plain: true),
        requested: .pretty
    )
    #expect(pretty.exitCode == 0)
    #expect(pretty.stdout == "◆ rv test\n\n✓ Runs · nothing rv stops matches\n")
}

@Test func hostDenyText_indeterminateNamesItsReasonNotAPackRule() {
    let result = EvaluationResult(outcome: .indeterminate(.commandTooLarge))
    let text = hostDenyText(from: result, command: ShellCommand(rawValue: "x"))
    #expect(text == """
        ✕ rv stopped this · it's too large for rv to check
          x
        Don't retry it or reword it. Only your user can run it, in their own terminal.
        """)
}

@Test func prettyWriter_joinsWithNewline() {
    #expect(PrettyWriter.join(["a", "b"]) == "a\nb\n")
}

@Test func test_prettyDeny_doesNotFallBackToAllow() throws {
    let result = EvaluationResult(
        outcome: .deny(
            Deny(
                ruleID: RuleID(pack: .coreGit, pattern: "reset-hard"),
                reason: "git reset --hard destroys uncommitted changes"
            ),
            matched: nil
        )
    )
    let rendered = try CommandRun.render(
        kind: .test,
        result: result,
        command: ShellCommand(rawValue: "git reset --hard"),
        probe: prettyProbe(plain: true),
        requested: .pretty
    )
    #expect(rendered.exitCode == 1)
    #expect(rendered.stdout.hasPrefix("◆ rv test · stopped"), "\(rendered.stdout)")
    #expect(!rendered.stdout.contains("Runs"))
}

@Test func test_prettyIndeterminate_isPlanSentence() throws {
    let rendered = try CommandRun.render(
        kind: .testExplain,
        result: EvaluationResult(outcome: .indeterminate(.corePacksUnavailable)),
        command: ShellCommand(rawValue: "git status"),
        probe: prettyProbe(plain: true),
        requested: .pretty
    )
    #expect(rendered.exitCode == 1)
    #expect(rendered.stdout.contains("Decision: INCOMPLETE"), "\(rendered.stdout)")
    #expect(rendered.stdout.contains("Input        git status"))
    #expect(
        rendered.stdout.contains(
            "Reason       rv's core rules did not load, so it could not check this\n"
                + "│                command. Run rv doctor to see why, or run it in Terminal.\n"),
        "\(rendered.stdout)")
    let card = try CommandRun.render(
        kind: .test,
        result: EvaluationResult(outcome: .indeterminate(.corePacksUnavailable)),
        command: ShellCommand(rawValue: "git status"),
        probe: prettyProbe(plain: true),
        requested: .pretty
    )
    #expect(card.exitCode == 1)
    #expect(card.stdout.hasPrefix("◆ rv test · stopped"), "\(card.stdout)")
}

/// A pipeline stops on its denying segment: the card names that rule and
/// `--explain` shows the whole input beside it.
@Test func test_prettyDeny_pipelineNamesDenyingRule() async throws {
    let command = "rm -rf /tmp/foo && rm -rf ./src"
    let card = try await cliRun(kind: .test, command: command, probe: prettyProbe(plain: true), requested: .pretty)
    #expect(card.exitCode == 1)
    #expect(card.stdout.hasPrefix("◆ rv test · stopped"), "\(card.stdout)")
    #expect(card.stdout.contains("  Rule   core.filesystem/rm-rf-general"), "\(card.stdout)")
    let frame = try await cliRun(kind: .testExplain, command: command, probe: prettyProbe(plain: true), requested: .pretty)
    #expect(frame.exitCode == 1)
    #expect(frame.stdout.contains("Input        rm -rf /tmp/foo && rm -rf ./src"))
    #expect(frame.stdout.contains("Rule         core.filesystem/rm-rf-general"))
}

@Test func testExplain_sameExitAsTest() async throws {
    let deny = try await cliRun(
        kind: .testExplain,
        command: "git reset --hard",
        probe: prettyProbe(),
        requested: .automatic
    )
    #expect(deny.exitCode == 1)
    let allow = try await cliRun(
        kind: .testExplain,
        command: "git status",
        probe: prettyProbe(),
        requested: .automatic
    )
    #expect(allow.exitCode == 0)
}
