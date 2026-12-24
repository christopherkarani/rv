import Foundation
import Testing
import RVDomain
import RVPresentation
import RVTheme
@testable import RVTUI

private func snapshotDirectory() -> URL {
    URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent()
        .appendingPathComponent("Fixtures/snapshots/phase-1b")
}

private func loadSnapshot(_ name: String) throws -> String {
    let url = snapshotDirectory().appendingPathComponent(name)
    let text = try String(contentsOf: url, encoding: .utf8)
    return text.hasSuffix("\n") ? String(text.dropLast()) : text
}

private func joined(_ lines: [String]) -> String {
    lines.joined(separator: "\n")
}

private func assertWidth(_ lines: [String], file: String = #file, name: String) {
    for line in lines {
        #expect(line.count <= 80, "\(name) line exceeds 80: \(line)")
        #expect(!line.contains("\u{001B}"), "\(name) has escape")
    }
}

private let resetHardPackExplanation = """
git reset --hard discards ALL uncommitted changes in your working directory \\ AND staging area. This is one of the most dangerous git commands because \\ changes that were never committed cannot be recovered by any means.

\\ What gets destroyed: \\ - All modified files revert to the target commit \\ - All staged changes are lost \\ - Untracked files remain (use git clean to remove those)

\\ Safer alternatives: \\ - git reset --soft <ref>: Move HEAD but keep all changes staged \\ - git reset --mixed <ref>: Move HEAD, unstage changes, keep working dir (default) \\ - git stash: Save changes before resetting

\\ Preview what would be lost: git status && git diff
"""

@Test func snapshot_prettyExplainGitResetHard() throws {
    let vm = explainViewModel(
        from: EvaluationResult(
            outcome: .deny(
                Deny(
                    ruleID: RuleID(pack: .coreGit, pattern: "reset-hard"),
                    reason: "git reset --hard destroys uncommitted changes. Use 'git stash' first."
                ),
                matched: RuleMatch(
                    ruleID: RuleID(pack: .coreGit, pattern: "reset-hard"),
                    severity: .critical,
                    reason: "git reset --hard destroys uncommitted changes. Use 'git stash' first.",
                    explanation: resetHardPackExplanation,
                    regex: #"(?:^|[^[:alnum:]_-])git\s+(?:\S+\s+)*reset\s+--hard"#
                )
            ),
            analysis: .git(.reset(mode: .hard, target: nil))
        ),
        command: ShellCommand(rawValue: "git reset --hard")
    )
    let lines = ExplainRenderer().render(vm, palette: colorOffPalette)
    assertWidth(lines, name: "pretty-explain-git-reset-hard")
    #expect(joined(lines) == (try loadSnapshot("pretty-explain-git-reset-hard.txt")))
    #expect(!joined(lines).contains("μs"))
}

@Test func snapshot_prettyExplainGitStatus() throws {
    let vm = explainViewModel(
        from: EvaluationResult(outcome: .plain),
        command: ShellCommand(rawValue: "git status")
    )
    let lines = ExplainRenderer().render(vm, palette: colorOffPalette)
    assertWidth(lines, name: "pretty-explain-git-status")
    #expect(joined(lines) == (try loadSnapshot("pretty-explain-git-status.txt")))
    #expect(!joined(lines).contains("run it in Terminal"))
}

@Test func snapshot_prettyPacksDayOne() throws {
    let vm = PacksViewModel.make(
        enabled: dayOnePackIDs,
        catalog: [
            (id: .coreFilesystem, summary: "filesystem"),
            (id: .coreGit, summary: "git"),
        ]
    )
    let lines = PacksRenderer().render(vm, palette: colorOffPalette)
    assertWidth(lines, name: "pretty-packs-day-one")
    #expect(joined(lines) == (try loadSnapshot("pretty-packs-day-one.txt")))
    #expect(lines.count == 2)
}


