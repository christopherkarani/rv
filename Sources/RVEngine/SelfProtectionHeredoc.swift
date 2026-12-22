import Foundation
import RVDomain

// MARK: - Heredoc bodies are data unless a shell reads them

/// The text self-protection hands the launcher parser: `raw`, with its
/// heredoc body blanked when no shell can read that body as commands.
///
/// The launcher parser splits on newlines, so without this every body
/// line sits in command position: `cat > notes.md <<'EOF'` holding the
/// line `rv uninstall`, or Swift source with `detail["a"] ?? b` (a glob
/// head and a glob verb, judged "may be rv"), stopped as rv protecting
/// itself although `cat` only writes the text to a file.
///
/// The body is kept (fail closed) when any command of the blanked line may
/// hand stdin to a shell: a shell, `source`/`.`, `eval`, a shell runner
/// (`ssh`, `su`, `at`, …, `readsProgramFromStdin`'s list), `xargs`, a
/// dynamic head, or input the parser stopped following; also when
/// `sudo -s`-style flags start a shell on stdin, or the body's position is
/// ambiguous (`locateHeredoc`). A database client's escape that cannot be
/// read keeps it too, after the blanked line. An interpreter reading the body (`python3 -
/// <<EOF`) is not a shell: its body is still scanned as opaque text for rv
/// (`carriesWeakeningRV` reads the whole raw line), but not parsed as shell
/// commands. An unquoted delimiter runs the body's `$(…)` and backticks:
/// those stay, one `: $(…)` line each (`heredocSubstitutionLines`).
public func selfProtectionLaunchView(_ raw: String) -> String {
    guard raw.contains("<<"), let heredoc = locateHeredoc(raw), heredoc.body.isEmpty == false,
          let range = heredoc.bodyRange
    else { return raw }
    let body = raw[range]
    var blanked = heredoc.delimiterQuoted
        ? String(repeating: " ", count: body.count) : heredocSubstitutionLines(String(body))
    // A database client's shell escapes (`system rv disable`) launch commands.
    let escapes = heredocClientEscapeLines(
        header: heredoc.header, body: String(body), delimiterQuoted: heredoc.delimiterQuoted) ?? []
    let readable = escapes.filter { $0 != unscannableSegment }
    if readable.isEmpty == false {
        blanked += "\n" + readable.joined(separator: "\n")
    }
    let view = raw.replacingCharacters(in: range, with: blanked)
    if startsShellOnStdin(raw) { return raw }
    let launched = followingFindExec(launchedCommandHeads(view))
    guard readable.count < escapes.count || launched.contains(where: mayHandStdinToShell) else { return view }
    // The body holds client escapes: an open quote in one would hide the
    // commands after the heredoc in `raw`, so the blanked view goes first.
    return escapes.isEmpty ? raw : view + "\n" + raw
}

private func mayHandStdinToShell(_ launched: LaunchedCommand) -> Bool {
    guard launched.truncated == false, launched.headIsDynamic == false,
          let program = launched.guardArgv.first
    else { return true }
    if shellNames.contains(program) || stdinCommandReaders.contains(program) { return true }
    // A shell runner reads stdin as commands; an interpreter's program is
    // scanned as text by the caller instead.
    return readsProgramFromStdin(launched) && isInterpreterHead(program) == false
}

/// Programs other than shells that run what stdin says.
private let stdinCommandReaders: Set<String> = [
    "source", ".", "eval", "xargs", "gxargs", "parallel", "exec", "command", "builtin",
]

private func isInterpreterHead(_ program: String) -> Bool {
    isInterpreterExecutable(program) || program.hasPrefix("python") || program.hasPrefix("pypy")
        || OpaqueExecution.isInterpreter(program)
}

// MARK: - Python that cannot run what it names

/// `python…`/`pypy…`, as the launcher parser reduces the head.
func isPythonHead(_ program: String) -> Bool {
    let name = program.lowercased()
    return name.hasPrefix("python") || name.hasPrefix("pypy")
}

/// A Python program read from stdin, nothing else: a literal head, no
/// assignments or launchers in front, no inline program.
func isPlainPythonStdinReader(_ launched: LaunchedCommand) -> Bool {
    guard launched.headIsDynamic == false, launched.truncated == false, launched.assignments.isEmpty,
          launched.launchers.isEmpty, let program = launched.guardArgv.first, isPythonHead(program)
    else { return false }
    return readsProgramFromStdin(launched) && scriptReachesPastItself(launched) == false
}

/// The body of the line's one heredoc when it is the only program text
/// stdin can carry: a quoted delimiter (no `$(…)` runs in it), its place
/// unambiguous, and no here-string or pipe on the line that could feed
/// another. Nil otherwise.
func quotedHeredocProgram(_ raw: String) -> String? {
    guard raw.contains("<<<") == false, let heredoc = locateHeredoc(raw), heredoc.delimiterQuoted,
          let range = heredoc.bodyRange
    else { return nil }
    var outside = raw
    outside.replaceSubrange(range, with: "")
    guard outside.contains("|") == false else { return nil }
    return String(raw[range])
}

/// The body of the line's only heredoc, when its delimiter is quoted, its
/// place is unambiguous, and no other `<<` (heredoc or here-string) sits
/// outside it. Pipes may run elsewhere on the line: the command holding
/// the heredoc reads the body, not the pipe. Nil otherwise.
func soleQuotedHeredocProgram(_ raw: String) -> String? {
    guard let heredoc = locateHeredoc(raw), heredoc.delimiterQuoted, let range = heredoc.bodyRange else { return nil }
    var outside = raw
    outside.replaceSubrange(range, with: "")
    guard outside.components(separatedBy: "<<").count == 2 else { return nil }
    return String(raw[range])
}

/// Whether Python `code` may start a process or run code it builds: an
/// identifier, outside string literals and comments, that names a process,
/// exec or import hook, reflection that reaches one, a debugger, a signal,
/// or a deserializer that runs code (`pythonRunNames`, and the `exec…`,
/// `spawn…`, `popen…`, `fork…`, `kill…` families). An f-string's text is
/// read as code (its `{…}` runs), and a literal that does not close
/// counts as a hit. Code with none of these reads and writes files and
/// can run no command, so the words its strings hold are data.
func pythonMayRunCode(_ code: String) -> Bool {
    guard let identifiers = pythonCodeIdentifiers(code) else { return true }
    return identifiers.contains { name in
        pythonRunNames.contains(name) || pythonRunPrefixes.contains(where: name.hasPrefix)
    }
}

private let pythonRunNames: Set<String> = [
    "system", "subprocess", "_posixsubprocess", "pty", "ctypes", "cffi", "eval", "compile", "__import__",
    "importlib", "import_module", "getattr", "setattr", "__getattribute__", "__dict__", "builtins",
    "__builtins__", "globals", "locals", "vars", "runpy", "multiprocessing", "concurrent", "asyncio", "code",
    "codeop", "pickle", "cPickle", "_pickle", "marshal", "shelve", "dill", "joblib", "__loader__", "loader",
    "breakpoint", "pdb", "modules", "webbrowser", "startfile", "posix", "nt", "signal", "sitecustomize",
    "usercustomize", "__class__", "__subclasses__", "__globals__", "__code__", "__reduce__", "platform",
    "pexpect", "sh", "plumbum", "fabric", "invoke", "commands", "popen2", "os2", "_winapi", "msvcrt",
]

private let pythonRunPrefixes = ["exec", "spawn", "posix_spawn", "popen", "fork", "kill", "create_subprocess"]

/// The identifiers of Python `code` outside string literals (f-strings
/// excepted) and comments, or nil when a literal does not close.
private func pythonCodeIdentifiers(_ code: String) -> [String]? {
    let chars = Array(code.unicodeScalars)
    var identifiers: [String] = []
    var current = String.UnicodeScalarView()
    var index = 0
    func isWord(_ char: Unicode.Scalar) -> Bool {
        char == "_" || CharacterSet.alphanumerics.contains(char)
    }
    func flush() {
        if current.isEmpty == false { identifiers.append(String(current)) }
        current = String.UnicodeScalarView()
    }
    while index < chars.count {
        let char = chars[index]
        if char == "#" {
            flush()
            while index < chars.count, chars[index] != "\n" { index += 1 }
            continue
        }
        if char == "'" || char == "\"" {
            // The prefix letters just read (`r`, `b`, `f`, `rb`, …).
            let prefix = String(current).lowercased()
            let isPrefix = prefix.isEmpty == false && prefix.count <= 2 && prefix.allSatisfy { "rbuf".contains($0) }
            let formatted = isPrefix && prefix.contains("f")
            if isPrefix { current = String.UnicodeScalarView() } else { flush() }
            let triple = index + 2 < chars.count && chars[index + 1] == char && chars[index + 2] == char
            index += triple ? 3 : 1
            var closed = false
            while index < chars.count {
                let inner = chars[index]
                if inner == "\\" { index += 2; continue }
                if triple == false, inner == "\n" { return nil }
                if inner == char, triple == false || (index + 2 < chars.count && chars[index + 1] == char && chars[index + 2] == char) {
                    index += triple ? 3 : 1
                    closed = true
                    break
                }
                // An f-string's text is code: its `{…}` runs.
                if formatted {
                    if isWord(inner) { current.append(inner) } else { flush() }
                }
                index += 1
            }
            flush()
            guard closed else { return nil }
            continue
        }
        if isWord(char) { current.append(char) } else { flush() }
        index += 1
    }
    flush()
    return identifiers
}
