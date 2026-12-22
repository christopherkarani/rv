import Foundation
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
            "p='a'\nx = p = '/etc/x'\nopen(p,'w').write('x')",
            "p='a'\nmatch '/etc/x':\n    case p:\n        open(p,'w').write('x')",
            "p='a'\nf(p='/etc/x')\nopen(p,'w').write('x')",
            "p='a'\n__builtins__.p='/etc/x'\nopen(p,'w').write('x')",
            "p='a'\nimport sys\nsys.modules[__name__].p='/etc/x'\nopen(p,'w').write('x')",
            "p='a'\nimport sys\nsys.modules['__main__'].__dict__['p']='/etc/x'\nopen(p,'w').write('x')",
            "p='a'\nimport builtins\nbuiltins.open=lambda *a: None\nopen(p,'w').write('x')",
            "p='a'\nfrom m import *\nopen(p,'w').write('x')",
            "p='a'\nimport os\nos.chdir('/etc')\nopen(p,'w').write('x')",
            "p='a'\nprint(p)\np\nopen(p,'w').write('x')",
        ]
    )
    func pythonNameRebound(code: String) {
        let writes = pythonFileWrites(code)
        #expect(writes.opaque || writes.paths.isEmpty, "\(code): \(writes.paths)")
        #expect(writes.paths.contains("a") == false)
    }

    /// A name stored to several literals inside the working folder (an
    /// edit script that sets `p` once per file) reads as a write to every
    /// one of them at each `open(p, 'w')`: never fewer paths than the
    /// program writes.
    @Test("a name stored to several folder paths writes each")
    func pythonNameStoredTwice() {
        let edit = pythonFileWrites(
            "p='s/a.mjs'\ns=open(p).read()\nopen(p,'w').write(s)\np='s/b.mjs'\ns=open(p).read()\nopen(p,'w').write(s)")
        #expect(edit.opaque == false && Set(edit.paths) == ["s/a.mjs", "s/b.mjs"], "\(edit.paths)")
        for code in [
            "p='a'\np=input()\nopen(p,'w').write('x')",
            "p='a'\np='../x'\nopen(p,'w').write('x')",
            "p='a'\np='~/.zshrc'\nopen(p,'w').write('x')",
        ] {
            let writes = pythonFileWrites(code)
            #expect(writes.opaque || writes.paths.isEmpty, "\(code): \(writes.paths)")
        }
    }

    @Test("a literal adjacent to another is no single binding")
    func pythonAdjacentLiterals() {
        let writes = pythonFileWrites("p = '/Users/me/.zsh' 'rc'\nopen(p,'w').write('x')")
        #expect(writes.paths.contains("/Users/me/.zsh") == false, "\(writes.paths)")
        #expect(writes.opaque || writes.paths.isEmpty)
    }

    @Test("shell arithmetic of plain numbers in a sed script reads as a number")
    func sedArithmetic() {
        #expect(sedScriptEffects("$((5+1)),$((5+45))p").unparseable == false)
        #expect(sedScriptEffects("$((5+1))w /tmp/out").writeTargets == ["/tmp/out"])
        #expect(sedScriptEffects("$((5+1))e").executes)
    }

    @Test("shell arithmetic over a name re-reads its value: a sed script holding one is not read as a number")
    func sedArithmeticOverName() {
        #expect(sedScriptEffects("$((L+1)),$((L+45))p").unparseable)
    }

    @Test("an arithmetic substitution over names set to numbers reads its inner command, not a dynamic head")
    func arithmeticSubstitution() {
        let segments = splitSegments("start=$(date +%s); echo $(( $(date +%s) - start ))")
        #expect(segments.contains { $0.trimmingCharacters(in: .whitespaces).hasPrefix("date") })
        #expect(segments.contains { $0.contains("$(") && $0.hasPrefix("(") } == false)
        #expect(segments.contains(unscannableSegment) == false)
        let counted = splitSegments("for i in 1 2 3; do echo $((i * 2)); done; N=4; echo $((N+1))")
        #expect(counted.contains(unscannableSegment) == false)
    }

    @Test(
        "an arithmetic substitution over a name the command did not set to a number fails closed",
        arguments: [
            "echo $(( $(date +%s) - start ))",
            "read L < notes.txt; echo $((L+1))",
            "L='a[$(rm -rf ~)]'; echo $((L+1))",
            "echo $((L+1)); L=5",
            "L=5; read L; echo $((L+1))",
            "false && L=5; echo $((L+1))",
            "L=5; eval \"$X\"; echo $((L+1))",
            "echo $(( $1 + 1 ))",
            "echo $((a[1] + 1))",
        ]
    )
    func dynamicArithmeticFailsClosed(command: String) {
        // Its own dynamic `sh -c` marker, limited like `unscannableSegment`.
        #expect(splitSegments(command).contains(unknownArithmeticSegment), "\(splitSegments(command))")
        #expect(analyzeSemantics(ShellCommand(rawValue: unknownArithmeticSegment)).innermost == .unwrapLimited)
    }

    @Test("an interpreter with two heredocs on one line is not read as the first body's program")
    func twoHeredocsAreLimited() {
        let raw = "python3 - <<'A' <<'B'\nprint(1)\nA\nimport os; os.system('git re'+'set --hard')\nB"
        if case .complete(let read) = unwrapCommand(ShellCommand(rawValue: raw)) {
            #expect(read.layers.isEmpty == false && read.command.rawValue.isEmpty == false,
                    "two heredocs must not read as a data-only program: \(read)")
        }
    }

    @Test(
        "a script the command writes and later runs keeps its heredoc body as shell",
        arguments: [
            "cat > /tmp/x.sh <<'EOF'\ngit reset --hard\nEOF\nbash /tmp/x.sh",
            "cat > x.sh <<'EOF'\ngit reset --hard\nEOF\nchmod +x x.sh && ./x.sh",
            "cat > ~/w/x.sh <<'EOF'\ngit reset --hard\nEOF\n. ~/w/x.sh",
            "cat > x.py <<'EOF'\nimport os\nEOF\npython3 -u x.py",
        ]
    )
    func writtenThenRunHeredocStaysShell(command: String) {
        #expect(maskNonExecutingHeredocBodies(command) == command)
    }

    @Test("a heredoc written to a file nothing runs is still data")
    func writtenDataHeredocIsMasked() {
        let raw = "cat > ~/w/a.plist <<'EOF'\n<?xml version=\"1.0\"?>\nEOF\nlaunchctl load ~/w/a.plist"
        #expect(maskNonExecutingHeredocBodies(raw) != raw)
    }
}
