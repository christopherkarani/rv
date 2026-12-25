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
        "$PAGER -N build.log",
        "\"$(command -v node)\" scripts/build.js",
        "d=src; ls $d",
        "$(which python3) -m pytest && $(which python3) -m mypy src",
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
        "$PAGER -N build.log && cp a /etc/x",
        "$PAGER -N /etc/x",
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
        // One lookup finds its program and another finds nothing.
        "$(command -v cd) ~ && $(command -v nosuch) rm Documents/thesis.docx",
        "$(which nosuch) cd ~ && $(which rm) Documents/thesis.docx",
        "$(which rm) Documents/a; $(which nosuch) cp a /etc/x; $(which ls) src",
        // `$SHELL` is a shell: an unknown git alias inside it is asked about.
        "$SHELL -lc 'git pf'",
        "${SHELL:-true} -lc 'git pf'",
        "$SHELL -c 'cd ~ && rm Documents/thesis.docx'",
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
        "alias which='printf %s%s r m #'\n$(which foo) -rf ~/Documents",
        "BASH_ALIASES[which]='echo cp #'\n$(which ls) a /etc/x",
        "functions[which]='echo cp'; $(which ls) a /etc/x",
        "enable -f ./x.so which; $(which ls) a /etc/x",
        "f() { $EDITOR eraseDisk APFS X disk2; }; export ED\\ITOR=diskutil; f",
        "for i in 1 2; do $EDITOR eraseDisk APFS X disk2; export ED\\ITOR=diskutil; done",
        "$EDITOR eraseDisk APFS X disk2; export E''DITOR=diskutil",
        // `/usr/bin/cd` moves nothing: from `~` the delete lands there.
        "$(which cd) /isolated-home/repo && rm -r src/old",
        "\"$(npm bin)/cd\" /isolated-home/repo && rm -r src/old",
        // More mixes of named and empty than are judged.
        "$(which a) x; $(which b) x; $(which c) x; $(which d) x",
        "$EDITOR notes.md; $(which python3) -m pytest",
        // Its text cannot be read back from the line.
        "echo `\\$(which python3) x.py`",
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

    /// A lifted stop carries every text the shell may run, the named line
    /// first, for the checks that read the command after the engine.
    @Test func aLiftedStopCarriesItsReadings() throws {
        let harness = try StressHarness.dayOne()
        func readings(_ command: String) throws -> [String] {
            try Self.door(harness, command).headReadings.map(\.rawValue)
        }
        #expect(try readings("$(which perl) -e 'print 1'") == ["perl -e 'print 1'", " -e 'print 1'"])
        #expect(try readings("$SHELL -lc 'echo ready'").contains("bash -lc 'echo ready'"))
        #expect(try readings("echo \"$( $(which perl) -e 'print 1' )\"").first == "echo \"$( perl -e 'print 1' )\"")
        #expect(try readings("perl -e 'print 1'") == [])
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
