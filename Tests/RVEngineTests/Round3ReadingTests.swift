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

    @Test("rv judging words: only test, why and explain, by a literal name")
    func rvSelfInvocation() {
        #expect(RVSelfInvocation.onlyReadsCommand(["rv", "test", "npm test"]))
        #expect(RVSelfInvocation.onlyReadsCommand(["/Users/x/.local/bin/rv", "why", "rm -rf ~"]))
        #expect(RVSelfInvocation.onlyReadsCommand(["rv", "pause"]) == false)
        #expect(RVSelfInvocation.onlyReadsCommand(["$RV", "test", "x"]) == false)
        #expect(RVSelfInvocation.onlyReadsCommand(["rvx", "test", "x"]) == false)
    }
}
