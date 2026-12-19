import Foundation
import Testing
import RVDomain
@testable import RVEngine

/// How rv reads the round-three shapes: a heredoc program at the end of a
/// chain, an operand that globs past an escaped blank, a loop over literal
/// words, and `rv` judging words it is given.
@Suite("Round three reading")
struct Round3ReadingTests {
    @Test("a chain's last heredoc program keeps its body")
    func chainHeredocProgram() throws {
        let raw = "cd /tmp/x && python3 - <<'EOF'\nopen('a.txt','w').write('x')\nEOF"
        let program = try #require(interpreterHeredocProgram(raw))
        #expect(program.head == "cd /tmp/x")
        #expect(program.program.hasPrefix("python3 - <<'EOF'"))
        guard case .complete(let read) = unwrapCommand(ShellCommand(rawValue: raw)) else {
            Issue.record("the program must unwrap with its body")
            return
        }
        #expect(read.command.rawValue == "cd /tmp/x ; tee -- a.txt")
        #expect(read.layers == [.python])
    }

    /// Commands after the terminator line are segments of their own: the
    /// program keeps its body, and `rm -rf ~` after it is still read.
    @Test("a heredoc program with commands after its terminator keeps its body")
    func heredocProgramThenCommands() throws {
        let raw = "cd /tmp/x && python3 - <<'EOF'\nopen('a.txt','w').write('x')\nEOF\ngrep -n x a.txt; rm -rf ~"
        let chain = try #require(interpreterHeredocChain(raw))
        #expect(chain.head == "cd /tmp/x")
        #expect(chain.program == "python3 - <<'EOF'\nopen('a.txt','w').write('x')\nEOF")
        #expect(chain.rest == "grep -n x a.txt; rm -rf ~")
        guard case .complete(let read) = unwrapCommand(ShellCommand(rawValue: raw)) else {
            Issue.record("the program must unwrap with its body")
            return
        }
        #expect(read.command.rawValue == "cd /tmp/x ; tee -- a.txt ; grep -n x a.txt ; rm -rf ~")
        // Alone at the start of the text, too.
        let alone = try #require(interpreterHeredocChain("python3 - <<'EOF'\nprint(1)\nEOF\nls"))
        #expect(alone.head.isEmpty && alone.rest == "ls")
        // A shell, an unquoted delimiter or an unjudged program is still none.
        #expect(interpreterHeredocChain("bash <<'EOF'\nrm -rf ~\nEOF\nls") == nil)
        #expect(interpreterHeredocChain("python3 - <<EOF\nprint(1)\nEOF\nls") == nil)
        #expect(interpreterHeredocChain("python3 - <<'EOF'\nimport os\nexec(input())\nEOF\nls") == nil)
    }

    @Test("a shell fed a heredoc, an unquoted delimiter or text after the terminator is no program")
    func notInterpreterPrograms() {
        #expect(interpreterHeredocProgram("cd /tmp; bash <<'EOF'\nrm -rf ~\nEOF") == nil)
        #expect(interpreterHeredocProgram("cd /tmp; python3 - <<EOF\nprint(1)\nEOF") == nil)
        #expect(interpreterHeredocProgram("cd /tmp; python3 - <<'EOF'\nprint(1)\nEOF\nrm -rf ~") == nil)
        #expect(interpreterHeredocProgram("python3 - <<'EOF' | sh\nprint(1)\nEOF") == nil)
        #expect(interpreterHeredocProgram("cd /tmp; python3 - <<'EOF'\nimport os\nexec(input())\nEOF") == nil)
    }

    @Test("a heredoc program's lines are no command words")
    func programLinesAreNoCommands() throws {
        let words = try #require(possibleCommandWords(ShellCommand(rawValue: "python3 - <<'EOF'\nprint(d['a'])\nEOF")))
        #expect(words.contains("python3"))
        #expect(words.contains(where: { $0.contains("print") }) == false)
    }

    @Test("an operand that globs past an escaped blank keeps its glob")
    func escapedBlankGlob() {
        #expect(ShellPipeline.spellingResolution(of: "ls ~/a\\ b/rv*") == .text("ls ~/a' 'b/rv*"))
        #expect(ShellPipeline.spellingResolution(of: "ls a\\ b*") == .text("ls a' 'b*"))
        // A head, a variable or a brace beside the glob still has no reading.
        #expect(ShellPipeline.spellingResolution(of: "r\\m* -rf ~") == .unreadable)
        #expect(ShellPipeline.spellingResolution(of: "ls $D/a\\ b*") == .unreadable)
        #expect(ShellPipeline.spellingResolution(of: "ls {a,b}\\ c*") == .unreadable)
    }

    @Test("a loop over literal words is read once per word")
    func literalLoopUnrolls() {
        let unrolled = resolvingLiteralForLoops(ShellCommand(rawValue: "for w in keys log; do rv $w --help; done"))
        #expect(unrolled.rawValue == "{ rv keys --help ; rv log --help ; }")
        let quoted = resolvingLiteralForLoops(ShellCommand(rawValue: "for c in help \"keys --help\"; do rv \"$c\"; done | head"))
        #expect(quoted.rawValue == "{ rv \"help\" ; rv \"keys --help\" ; } | head")
    }

    @Test(
        "a loop rv cannot read as plain words stays as written",
        arguments: [
            "for w in ~ x; do rm -rf $w; done",
            "for w in $(ls); do rm -rf $w; done",
            "for w in a*; do rm $w; done",
            "for w in a b; do echo done; rm $w; done",
            "for w in a b; do w=/; rm -rf $w; done",
            "for w in a b; do (cd $w && rm -rf x); done",
            "for w in a b; do rm $w; done; rm -rf $w",
            "for w in a b; do eval rm $w; done",
            "for w in a b; do read w; rm $w; done",
            "IFS=/; for w in a b; do rm $w; done",
            "while true; do for w in a b; do rm $w; done; done",
        ]
    )
    func unreadLoopStays(command: String) {
        #expect(resolvingLiteralForLoops(ShellCommand(rawValue: command)).rawValue == command)
    }

    @Test("rv judging words: only test, why and explain, by rv's own name")
    func rvSelfInvocation() {
        func reads(_ argv: [String], in text: String? = nil) -> Bool {
            RVSelfInvocation.onlyReadsCommand(argv, in: text ?? argv.joined(separator: " "))
        }
        #expect(reads(["rv", "test", "npm test"]))
        #expect(reads(["/Users/x/.local/bin/rv", "why", "rm -rf ~"]))
        #expect(reads(["~/.local/bin/rv", "why", "rm -rf ~"]))
        #expect(reads(["rv", "pause"]) == false)
        #expect(reads(["$RV", "test", "x"]) == false)
        #expect(reads(["rvx", "test", "x"]) == false)
        // Any other program named rv may run its words.
        #expect(reads(["./rv", "test", "rm -rf ~"]) == false)
        #expect(reads(["/tmp/rv", "test", "rm -rf ~"]) == false)
        #expect(reads(["rv", "test", "rm -rf ~"], in: "PATH=/tmp rv test 'rm -rf ~'") == false)
        #expect(reads(["rv", "test", "rm -rf ~"], in: "export PATH=/tmp:$PATH; rv test 'rm -rf ~'") == false)
        #expect(reads(["rv", "test", "rm -rf ~"], in: "rv() { sh -c \"$2\"; }; rv test 'rm -rf ~'") == false)
        #expect(reads(["rv", "test", "rm -rf ~"], in: "alias rv=sh; rv test 'rm -rf ~'") == false)
        #expect(reads(["rv", "test", "rm -rf ~"], in: ". ./env.sh && rv test 'rm -rf ~'") == false)
    }

    @Test("a mktemp name reads as a fresh temporary path, and only as mktemp makes it")
    func mktempNames() {
        func resolved(_ raw: String) -> String {
            resolvingLiteralAssignments(ShellCommand(rawValue: raw), home: "/Users/x").rawValue
        }
        #expect(resolved("S=$(mktemp -d); make > $S/b.log") == "S=$(mktemp -d); make > /tmp/rv.mktemp.S/b.log")
        #expect(resolved("T=`mktemp`; ls > $T") == "T=`mktemp`; ls > /tmp/rv.mktemp.T")
        for raw in [
            "S=$(mktemp -d ~/x.XXXX); echo x > $S",
            "S=$(mktemp -p ~); echo x > $S",
            "TMPDIR=~/.local/bin; S=$(mktemp); echo x > $S",
            "S=$(mktemp -d); S=~; rm -rf $S",
        ] {
            #expect(resolved(raw).contains("rv.mktemp") == false, Comment(rawValue: raw))
        }
    }
}
