import Testing
import RVDomain
@testable import RVEngine

/// How rv reads shapes agents send every day: an interpreter's heredoc
/// program, a name bound once in it, shell arithmetic in a sed script and
/// in a substitution, and long operand lists.
@Suite("Real shape reading")
struct RealShapeReadingTests {
    @Test("a quoted heredoc is the interpreter's program, read by its extractor")
    func heredocProgramIsInterpreterCode() {
        let data = "python3 - <<'EOF'\nimport json\nprint(json.dumps({'a': 1}))\nEOF"
        guard case .complete(let read) = unwrapCommand(ShellCommand(rawValue: data)) else {
            Issue.record("a data-only program must unwrap")
            return
        }
        #expect(read.layers.isEmpty)
        let spawn = "python3 - <<'EOF'\nimport os\nos.system('git status')\nEOF"
        guard case .complete(let spawned) = unwrapCommand(ShellCommand(rawValue: spawn)) else {
            Issue.record("os.system must extract")
            return
        }
        #expect(spawned.command.rawValue == "git status")
        #expect(spawned.layers == [.python])
    }

    @Test("an unquoted heredoc with an expansion is still read as shell text")
    func unquotedExpandingHeredocStaysShell() {
        let raw = "python3 - <<EOF\nprint('$(rm -rf ~)')\nEOF"
        guard case .complete(let read) = unwrapCommand(ShellCommand(rawValue: raw)) else { return }
        #expect(read.command.rawValue.contains("rm -rf ~"))
    }

    @Test("a name bound once to a literal resolves an open() write")
    func pythonNameBoundOnce() {
        let code = "p='notes.txt'\ns=open(p).read()\nopen(p, 'w').write(s)"
        #expect(pythonFileWrites(code).paths == ["notes.txt"])
        #expect(pythonFileWrites(code).opaque == false)
    }

    @Test(
        "a name that may be rebound stays unresolvable",
        arguments: [
            "p='a'\np='/etc/x'\nopen(p,'w').write('x')",
            "for p in ['a','b']:\n    open(p,'w').write('x')",
            "p, q = 'a', 'b'\nopen(p,'w').write('x')",
            "p='a'\nexec('p=\"/etc/x\"')\nopen(p,'w').write('x')",
            "import p\nopen(p,'w').write('x')",
            "p='a'\nif (p := '/etc/x'):\n    open(p,'w').write('x')",
            "def f(p):\n    open(p,'w').write('x')",
        ]
    )
    func pythonNameRebound(code: String) {
        let writes = pythonFileWrites(code)
        #expect(writes.opaque || writes.paths.isEmpty, "\(code): \(writes.paths)")
        #expect(writes.paths.contains("a") == false)
    }

    @Test("shell arithmetic in a sed script reads as a number")
    func sedArithmetic() {
        #expect(sedScriptEffects("$((L+1)),$((L+45))p").unparseable == false)
        #expect(sedScriptEffects("$((L+1))w /tmp/out").writeTargets == ["/tmp/out"])
        #expect(sedScriptEffects("$((L+1))e").executes)
    }

    @Test("an arithmetic substitution reads its inner command, not a dynamic head")
    func arithmeticSubstitution() {
        let segments = splitSegments("echo $(( $(date +%s) - start ))")
        #expect(segments.contains { $0.trimmingCharacters(in: .whitespaces).hasPrefix("date") })
        #expect(segments.contains { $0.contains("$(") && $0.hasPrefix("(") } == false)
    }
}
