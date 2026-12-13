import Testing
import RVDomain
import RVEngine

/// A command whose name is not written out is read as the programs it
/// could be: it stops only when one of those readings stops.
@Suite("Dynamic command names")
struct DynamicHeadTests {
    static func door(_ harness: StressHarness, _ command: String) throws -> EvaluationResult {
        try SubstitutionBodyTests.door(harness, command)
    }

    /// Lines from the false-stop replay corpus that stopped only because
    /// their program was named by a variable or a substitution.
    static let everyday: [String] = [
        "$EDITOR notes.md",
        "$EDITOR src/index.ts",
        "\"$EDITOR\" Package.swift",
        "${EDITOR:-vim} README.md",
        "$VISUAL CHANGELOG.md",
        "$PAGER build.log",
        "${PAGER:-less} README.md",
        "$(which python3) -m pytest",
        "\"$(npm bin)/eslint\" src",
        "`npm bin`/eslint .",
        "$SHELL -lc 'echo ready'",
        "$X src/old.txt",
        "d=src; ls $d",
    ]

    @Test(arguments: everyday)
    func aNamedLookingLineRuns(command: String) throws {
        let harness = try StressHarness.dayOne()
        let result = try Self.door(harness, command)
        #expect(result.decision == .allow, "\(describeDecision(result)): \(command.debugDescription)")
    }

    /// Each stops on at least one program the head could be, on the
    /// default IFS, or on the line's own assignment.
    static let hidden: [String] = [
        "$X -rf ~",
        "$X -rf .",
        "$X reset --hard",
        "$X push --force",
        "$X clean -fdx",
        "$X . -delete",
        "$X git reset --hard",
        "ls | $X rm -r",
        "sudo $X -rf ~/x",
        "$X ~/.ssh/id_rsa",
        "$X /etc/hosts",
        "$EDITOR ~/.zshrc",
        "$CMD -o /outside/x http://h",
        "$(printf %s rm) -rf ~",
        "`printf %s rm` -rf ~",
        "mt0=rm; $mt0 -rf ~",
        "mt0=truncate; \"${mt0}\" -s 0 /etc/passwd",
        "rm${IFS}-rf${IFS}~",
        "git branch -D${IFS}feature",
        "mt5=--hard; git status && git reset $mt5",
        "( mt2=-D; git branch $mt2 feature\n)",
        "$EDITOR notes.md && cp a /etc/x",
        "$(npm bin)/rm -rf ~",
    ]

    @Test(arguments: hidden)
    func aHiddenStopStillStops(command: String) throws {
        let harness = try StressHarness.dayOne()
        let result = try Self.door(harness, command)
        #expect(result.decision != .allow, "\(describeDecision(result)): \(command.debugDescription)")
    }

    /// The grant key stays the written line; the reading that stopped is
    /// named for the lean cut rules.
    @Test func aReadingKeepsTheWrittenMatchingView() throws {
        let harness = try StressHarness.dayOne()
        let result = try Self.door(harness, "$X reset --hard")
        #expect(result.matchingView == Normalize.matchingView(of: "$X reset --hard"))
        #expect(result.judgedText == ShellCommand(rawValue: "git reset --hard"))
    }
}
