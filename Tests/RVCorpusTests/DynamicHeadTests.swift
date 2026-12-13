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
        "$SHELL -lc 'echo ready'",
        "\"$(command -v node)\" scripts/build.js",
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
        "$EDITOR && rm Documents/thesis.docx",
        "$EDITOR 'rm ~/Documents/thesis.docx'",
        "$SHELL -c 'rm -rf ~'",
        "${PAGER:-rm} -rf ~",
        "$(which git) pf",
        "$EDITOR git pf",
        "$(command -v nosuchprog) cp a /etc/x",
        "$(which nosuchprog) cp a /etc/x",
        "$SHELL -c 'echo \"$(cp a /etc/x)\"'",
        "$(which node) -e \"require('fs').rmSync('/Users/me/x')\"",
    ]

    /// A head nothing names keeps the filesystem reader's stop: it could
    /// be any program, `eval` and `cd` included, or split into another
    /// command.
    static let unnamed: [String] = [
        "$X src/old.txt",
        "$(echo eval) 'rm ~/Documents/thesis.docx'",
        "$SH 'rm ~/x'",
        "$(echo cd) && rm Documents/thesis.docx",
        "$(printf diskutil) eraseDisk APFS X disk2",
        "$CLAUDE --dangerously-skip-permissions -p x",
        "$D/eslint src",
        "`npm bin`/eslint .",
        "X=git; $X pf",
        "export EDITOR=diskutil; $EDITOR eraseDisk APFS X disk2",
        "source ./env.sh; $EDITOR eraseDisk APFS X disk2",
        "cd sub && $EDITOR notes.md",
        "${EDITOR:=rm} notes.md",
        "$(which ls >/dev/null) cp a /etc/x",
        "which() { echo cp; }; $(which ls) a /etc/x",
        "f() { $EDITOR eraseDisk APFS X disk2; }; export ED\\ITOR=diskutil; f",
        "for i in 1 2; do $EDITOR eraseDisk APFS X disk2; export ED\\ITOR=diskutil; done",
        "$EDITOR eraseDisk APFS X disk2; export E''DITOR=diskutil",
    ]

    @Test(arguments: unnamed)
    func anUnnamedHeadStillStops(command: String) throws {
        let harness = try StressHarness.dayOne()
        let result = try Self.door(harness, command)
        #expect(result.decision != .allow, "\(describeDecision(result)): \(command.debugDescription)")
    }

    @Test(arguments: hidden)
    func aHiddenStopStillStops(command: String) throws {
        let harness = try StressHarness.dayOne()
        let result = try Self.door(harness, command)
        #expect(result.decision != .allow, "\(describeDecision(result)): \(command.debugDescription)")
    }

    /// The grant key stays the written line, and the verdict is reported
    /// on it, so the lean cut rules see the head they cannot name.
    @Test func aReadingKeepsTheWrittenLine() throws {
        let harness = try StressHarness.dayOne()
        let result = try Self.door(harness, "$X reset --hard")
        #expect(result.decision != .allow)
        #expect(result.matchingView == Normalize.matchingView(of: "$X reset --hard"))
        #expect(result.judgedText == nil)
    }
}
