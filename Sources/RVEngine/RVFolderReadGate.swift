import Foundation
import RVDomain

/// The one gate every relaxation of rv's own folder passes before it
/// applies: the rv-log, listing, loop, `cd` and box-folder blanking of the
/// secret-path guard (`SecretPathDecider.readsRVFolderPlainly`), pack fix
/// 4's `rv test|why '<danger>'` as data (`applyRoleAwareQuotesDetailed`),
/// and the shell parts of a program that names only rv's logs
/// (`HostStopList.programLogsShellVerdict`). When it refuses, the command
/// is scanned as if those relaxations did not exist.
///
/// An allowlist, not a blocklist: two reviews of 22 Dec 2026 kept finding
/// carriers that brought a blanked name or danger text back (`$_`,
/// `printf -v`, `cd -`, `$OLDPWD`, `while read`, zsh `functions[…]`, `|
/// nice sh`, `> >(sh)`). The gate passes only a command made of a small
/// set of readers, listers and printers, each in a form that only prints,
/// joined by `;`, `&&`, `||`, `&` or a pipe into a reader, with no
/// substitution, group, heredoc or name-moving word (`RVFolderReadLexer`).
public enum RVFolderReadGate {
    /// Whether rv's folder relaxations may apply to `command`, the raw
    /// command an agent wrote (or one top-level part of it).
    public static func allows(_ command: String) -> Bool {
        allows(command, interpreterHeredocs: false)
    }

    /// `allows`, for the shell parts of a command whose heredoc programs
    /// were taken out (`DataHeredocs.interpreterPrograms`): an interpreter
    /// reading its program from a quoted heredoc (`python3 - <<'EOF'`)
    /// counts as one more reader there.
    public static func allowsShellParts(_ shell: String) -> Bool {
        allows(shell, interpreterHeredocs: true)
    }

    static func allows(_ command: String, interpreterHeredocs: Bool) -> Bool {
        // zsh's tables of functions and aliases (`functions[tail]=…`) give
        // a reader's name another body, quoted or not.
        let lowered = command.lowercased()
        guard ["functions[", "aliases[", "builtins[", "commands["].allSatisfy({ lowered.contains($0) == false }),
              let commands = RVFolderReadLexer.commands(spellingPrintedNames(command))
        else { return false }
        var state = State()
        for simple in commands {
            guard passes(simple, state: &state, interpreterHeredocs: interpreterHeredocs) else {
                return false
            }
        }
        return true
    }

    /// Whether a word in `command` may read a listing's names back as
    /// files: `$_` (the last word of the command before, `ls x; cat $_`),
    /// `read`, `mapfile`, `xargs` or a `while`/`until` loop, `$OLDPWD`,
    /// `~-`, `cd -`, `printf -v`, `eval` or `source`. Then a name a
    /// listing shows counts as read, whatever folder it is in. Text in
    /// single quotes is data.
    public static func mayReadListingBack(_ command: String) -> Bool {
        var unquoted = ""
        var inSingle = false
        for char in command {
            if char == "'" { inSingle.toggle() }
            unquoted.append(inSingle || char == "'" ? " " : char)
        }
        let patterns = [
            #"\$_($|[^A-Za-z0-9_])|\$\{_"#,
            #"\$\{?OLDPWD|(^|[\s=:])~[-+0-9]"#,
            #"(^|[\s;&|({!]|\bdo|\bthen)\s*(read|mapfile|readarray|xargs|parallel|while|until|eval|source)(\s|$)"#,
            #"\bcd\s+-($|[\s;&|)])|\bprintf\s+-v|\b(pushd|popd)\b"#,
        ]
        return patterns.contains { matches(unquoted, pattern: $0) }
    }

    /// `command` with the substitutions that only print a name's shape
    /// written out: a run-time date of digits (`$(date -u +%F)`,
    /// `writingRunTimeDates`) and a loop name's last or leading part
    /// (`$(basename $d)`, `$(dirname $d)`, read as `$d`). Any other `$(`
    /// stays, and the lexer refuses it.
    private static func spellingPrintedNames(_ command: String) -> String {
        var text = SecretPathGuard.writingRunTimeDates(command)
        guard text.contains("$(basename $") || text.contains("$(dirname $") else { return text }
        for program in ["basename", "dirname"] {
            text = text.replacingOccurrences(
                of: #"\$\("# + program + #" \$([A-Za-z_][A-Za-z0-9_]*)\)"#, with: "\\$$1", options: .regularExpression)
        }
        return text
    }

    /// Heads that may start a command.
    static let readers: Set<String> = [
        "cd", "ls", "cat", "head", "tail", "wc", "grep", "egrep", "fgrep", "rg", "jq", "sort", "uniq", "cut",
        "tr", "awk", "sed", "find", "du", "stat", "file", "od", "hexdump", "xxd", "strings", "date", "echo",
        "printf", "test", "[", "true", "false", "sleep", "tmux", "rv", "dumpe2fs", "debugfs", "for", "pwd",
        "basename", "dirname", "column", "shasum", "sha256sum", "md5", "md5sum",
        // What the system says about itself: processes, disks, names.
        "ps", "pgrep", "which", "df", "uptime", "vm_stat", "uname", "whoami", "id", "hostname", "sysctl", "mount",
    ]

    /// Heads that may read what a `|` sends them.
    static let pipeReaders: Set<String> = [
        "grep", "egrep", "fgrep", "rg", "head", "tail", "less", "wc", "sort", "uniq", "cut", "tr", "jq", "awk",
        "sed", "cat", "strings", "column", "od", "hexdump", "xxd",
    ]

    /// rv's verbs that only print (`rv test`, `rv why`, `rv log`), and the
    /// two-word ones (`rv box list`).
    private static let rvReadVerbs: Set<String> = [
        "test", "why", "explain", "log", "status", "help", "version", "week", "--help", "-h", "--version",
    ]
    private static let rvReadPairs: [String: Set<String>] = [
        "auto": ["status"], "box": ["list", "ls", "status"], "mcp": ["list"], "service": ["status"],
        "packs": ["list"],
    ]

    /// Names an assignment or a loop may set: lowercase ones, and the few
    /// upper-case ones that only change how text prints. Never one the
    /// shell reads to place or run things (`HOME`, `PATH`, `CDPATH`, `IFS`,
    /// `OLDPWD`, `PWD`, `BASH_ENV`, `LESSOPEN`, zsh's `path`, `cdpath`, …).
    ///
    /// `inEnvironment`: the name is set for the one command it prefixes
    /// (`LC_ALL=C sort`), so only those few upper-case names count. A name
    /// a plain assignment sets (`RV=.build/debug/rv`) may be upper-case,
    /// but never one the shell or a reader reads (`isShellReadName`).
    static func isSettableName(_ name: String, inEnvironment: Bool = true) -> Bool {
        guard let first = name.first, first.isLetter || first == "_",
              name.allSatisfy({ $0.isLetter || $0.isNumber || $0 == "_" }), name != "_"
        else { return false }
        let tied: Set<String> = ["path", "cdpath", "fpath", "manpath", "module_path", "mailpath", "psvar", "fignore"]
        if tied.contains(name) { return false }
        if name.contains(where: \.isUppercase) {
            if inEnvironment == false { return isShellReadName(name) == false }
            return ["LANG", "LANGUAGE", "TZ", "COLUMNS", "LINES", "TERM", "NO_COLOR"].contains(name)
                || name.hasPrefix("LC_")
        }
        return true
    }

    /// Upper-case names the shell, a login or a reader reads to place or
    /// run things.
    private static func isShellReadName(_ name: String) -> Bool {
        let names: Set<String> = [
            "HOME", "PATH", "CDPATH", "IFS", "OLDPWD", "PWD", "ENV", "BASH_ENV", "ZDOTDIR", "FPATH", "SHELL",
            "SHELLOPTS", "BASHOPTS", "PROMPT_COMMAND", "GLOBIGNORE", "MANPATH", "PAGER", "GREP_OPTIONS", "TMPDIR",
            "POSIXLY_CORRECT", "EDITOR", "VISUAL", "TMUX", "XDG_CONFIG_HOME",
        ]
        return names.contains(name)
            || ["LD_", "DYLD_", "BASH_", "LESS", "ZSH", "PS", "JQ_", "RIPGREP", "RV_"].contains(where: name.hasPrefix)
    }

    private static func assignmentName(_ word: RVFolderReadLexer.Word) -> String? {
        guard let equals = word.text.firstIndex(of: "="), equals != word.text.startIndex else { return nil }
        let name = String(word.text[..<equals])
        // `a[1]=x`, `functions[tail]=…`: a subscript is never plain.
        guard name.allSatisfy({ $0.isLetter || $0.isNumber || $0 == "_" || $0 == "[" || $0 == "]" }),
              name.first.map({ $0.isLetter || $0 == "_" }) == true
        else { return nil }
        return name
    }

    /// What the commands before one have set: a `cd` ran, and the names
    /// a plain assignment gave a literal value (`D=/opt/e2/sbin`).
    private struct State {
        var movedFolder = false
        var literals: [String: String] = [:]
    }

    private static func passes(
        _ simple: RVFolderReadLexer.SimpleCommand, state: inout State, interpreterHeredocs: Bool
    ) -> Bool {
        var words = simple.words[...]
        var assigned: [(name: String, value: String?)] = []
        let assignsOnly = simple.words.allSatisfy { assignmentName($0) != nil }
        while let first = words.first, let name = assignmentName(first) {
            guard isSettableName(name, inEnvironment: assignsOnly == false) else { return false }
            let value = String(first.text[first.text.index(after: first.text.firstIndex(of: "=") ?? first.text.startIndex)...])
            assigned.append((name, first.expands ? nil : value))
            words = words.dropFirst()
        }
        // `do` and a group's `{` (rv writes a literal loop out as groups,
        // `LiteralForLoops`) run what follows in this shell.
        while words.first.map({ $0.quoted == false && ($0.text == "do" || $0.text == "{") }) == true {
            words = words.dropFirst()
        }
        guard redirectsPass(simple.redirects, movedFolder: state.movedFolder) else { return false }
        guard var head = words.first else {
            // Only an assignment command sets names later words expand.
            for (name, value) in assigned { state.literals[name] = value }
            return simple.piped == false
        }
        if let resolved = resolvingLiteral(head, state.literals) {
            head = resolved
            words = ArraySlice([resolved] + words.dropFirst())
        }
        if head.quoted == false, head.text == "done" || head.text == "}" {
            return words.count == 1 && simple.piped == false
        }
        if head.quoted == false, head.text == "time" { words = words.dropFirst() }
        if words.first.map({ $0.quoted == false && $0.text == "timeout" }) == true {
            guard let inner = SecretPathGuard.listingWrapperInner(words.map(\.text)) else { return false }
            words = words.suffix(inner.count)
        }
        guard let program = words.first.flatMap(programName) else { return false }
        let operands = words.dropFirst().map(\.text)
        let heredoc = simple.redirects.contains { $0.kind == .heredoc }
        if interpreterHeredocs, isInterpreter(program) {
            return heredoc && simple.piped == false
        }
        guard heredoc == false, simple.piped ? pipeReaders.contains(program) : readers.contains(program) else {
            return false
        }
        if program == "cd" { state.movedFolder = true }
        if program == "for", let name = operands.first { state.literals[name] = nil }
        return operandsPass(program, operands)
    }

    /// A head that expands one name a plain assignment before it set
    /// (`$RV`, `$D/dumpe2fs`), written out; nil for any other.
    private static func resolvingLiteral(
        _ head: RVFolderReadLexer.Word, _ literals: [String: String]
    ) -> RVFolderReadLexer.Word? {
        guard head.expands, head.quoted == false, head.text.hasPrefix("$") else { return nil }
        var rest = head.text.dropFirst()
        let braced = rest.first == "{"
        if braced { rest = rest.dropFirst() }
        let name = String(rest.prefix(while: { $0.isLetter || $0.isNumber || $0 == "_" }))
        rest = rest.dropFirst(name.count)
        if braced {
            guard rest.first == "}" else { return nil }
            rest = rest.dropFirst()
        }
        guard let value = literals[name], rest.contains("$") == false, rest.isEmpty || rest.hasPrefix("/") else {
            return nil
        }
        return RVFolderReadLexer.Word(text: value + rest, quoted: false, expands: false)
    }

    private static func isInterpreter(_ program: String) -> Bool {
        ["python", "pypy", "node", "ruby", "perl"].contains(where: { program.hasPrefix($0) })
            && program.allSatisfy({ $0.isLetter || $0.isNumber || $0 == "." })
    }

    /// The program a head runs: a bare name, a reader in a system program
    /// folder (`/usr/bin/tail`), or rv's own (`~/.local/bin/rv`,
    /// `.build/debug/rv`, read as `rv`). Nil for any other path, a quoted
    /// or expanded head, or a path to a shell word (`/usr/bin/cd`).
    private static func programName(_ head: RVFolderReadLexer.Word) -> String? {
        guard head.quoted == false, head.expands == false else { return nil }
        let text = head.text
        if text == "rv-cli" { return "rv" }
        guard text.contains("/") else { return text }
        if isLiteralRVHead(text) || isRVInstalledCLIHead(text) || isRVBuildProduct(text) { return "rv" }
        guard isSystemProgramPath(text) else { return nil }
        let name = PathText.lastComponent(text)
        return ["cd", "for", "do", "done", "rv"].contains(name) ? nil : name
    }

    /// A write only to the terminal, `/dev/null`, a descriptor, or a file
    /// outside rv's folder named plainly (a relative one only before any
    /// `cd`). An input from a name spelled out.
    private static func redirectsPass(_ redirects: [RVFolderReadLexer.Redirect], movedFolder: Bool) -> Bool {
        redirects.allSatisfy { redirect in
            let target = redirect.target.text
            switch redirect.kind {
            case .duplicate: return target.allSatisfy({ $0.isNumber || $0 == "-" })
            case .hereString, .heredoc: return true
            case .input: return redirect.target.expands == false
            case .write:
                if ["/dev/null", "/dev/stdout", "/dev/stderr"].contains(target) { return true }
                guard redirect.target.expands == false, target.isEmpty == false,
                      target.contains(".config/rv") == false, target.contains("/dev/") == false
                else { return false }
                return movedFolder == false || target.hasPrefix("/") || target.hasPrefix("~/")
            }
        }
    }

    // MARK: Operands

    private static func operandsPass(_ program: String, _ operands: [String]) -> Bool {
        let options = operands.filter { $0.hasPrefix("-") }
        switch program {
        case "cd":
            return operands.contains("-") == false
        case "for":
            // `for NAME in …`, with a name that moves nothing.
            guard operands.count >= 2, operands[1] == "in" else { return false }
            return isSettableName(operands[0]) && SecretPathGuard.isPlainLoopName(operands[0])
        case "printf":
            return operands.contains(where: { $0.hasPrefix("-v") }) == false
        case "find":
            return SecretPathGuard.findOnlyLists(operands, running: findRunnable)
        case "xxd":
            return SecretPathGuard.xxdOnlyPrints(operands)
        case "sed":
            return SecretPathGuard.plainReaderFiles("sed", operands) != nil || sedOnlySubstitutes(operands)
        case "awk":
            return awkOnlyPrints(operands)
        case "file", "dumpe2fs":
            return SecretPathGuard.plainReaderFiles(program, operands) != nil
        case "debugfs":
            let split = operands.flatMap { $0.split(separator: " ").map(String.init) }
            return SecretPathGuard.plainReaderFiles(program, split) != nil
        case "rg":
            return options.contains(where: { $0.hasPrefix("--pre") }) == false
        case "jq":
            return operands.contains(where: { word in
                word.hasPrefix("-L") || word.hasPrefix("--library-path") || word.contains("import")
                    || word.contains("include")
            }) == false
        case "sort":
            return options.contains(where: { option in
                option.hasPrefix("--output") || option.hasPrefix("--compress")
                    || (option.hasPrefix("--") == false && option.contains("o"))
            }) == false
        case "uniq":
            // A second name is the file uniq writes.
            return operands.count(where: { $0.hasPrefix("-") == false }) <= 1
        case "date":
            return options.contains(where: { option in
                option.hasPrefix("--set") || (option.hasPrefix("--") == false && option.contains("s"))
            }) == false
        case "du":
            return operands.allSatisfy({ $0.hasPrefix("--files0") == false && $0.hasPrefix("--exclude-from")
                == false && ($0.hasPrefix("-") == false || $0.hasPrefix("--") || $0.contains("X") == false) })
        case "tmux":
            return operands == ["-V"] || tmuxOnlyReads(operands)
        case "sysctl":
            return operands.allSatisfy({ $0 != "-w" && $0.contains("=") == false })
        case "mount":
            // With no operand it only lists what is mounted.
            return operands.isEmpty
        case "rv":
            return rvOnlyReads(operands)
        default:
            return true
        }
    }

    /// What a gated `find -exec` may run on each name.
    private static let findRunnable: Set<String> = ["ls", "stat", "cat", "head", "tail", "wc", "grep", "file", "du"]

    /// `tmux` asked to print a pane, a list or a message: no config file
    /// (`-f`), shell command (`-c`), chained command (`\;`) or `#(…)`
    /// format, which runs a shell.
    private static func tmuxOnlyReads(_ operands: [String]) -> Bool {
        let verbs: Set<String> = [
            "capture-pane", "capturep", "list-sessions", "ls", "list-windows", "lsw", "list-panes", "lsp",
            "display-message", "display", "has-session", "has", "list-buffers", "lsb", "show-buffer", "showb",
        ]
        guard operands.allSatisfy({ $0 != ";" && $0.contains("#(") == false }) else { return false }
        var rest = operands[...]
        while let word = rest.first, word.hasPrefix("-") {
            if word == "-f" || word == "-c" { return false }
            rest = rest.dropFirst(word == "-L" || word == "-S" ? 2 : 1)
        }
        return rest.first.map(verbs.contains) ?? false
    }

    private static func rvOnlyReads(_ operands: [String]) -> Bool {
        guard let verb = operands.first else { return false }
        if rvReadVerbs.contains(verb) { return true }
        // `rv observe` alone shows the mode; `rv observe on|off` sets it.
        if verb == "observe" { return operands.dropFirst().allSatisfy({ $0.hasPrefix("-") }) }
        guard let pair = rvReadPairs[verb], operands.count >= 2 else { return false }
        return pair.contains(operands[1])
    }

    /// `awk` with an inline program that runs nothing and reads no other
    /// file: no `system`, pipe, `getline`, `@include`/`@load`, output to a
    /// named file, or program file (`-f`).
    private static func awkOnlyPrints(_ operands: [String]) -> Bool {
        var rest = operands[...]
        while let word = rest.first, word.hasPrefix("-"), word != "-" {
            if word.hasPrefix("-f") || word.hasPrefix("--") || word.hasPrefix("-E") || word.hasPrefix("-i")
                || word.hasPrefix("-l")
            {
                return false
            }
            rest = rest.dropFirst(word == "-F" || word == "-v" ? 2 : 1)
        }
        guard let program = rest.first else { return false }
        if ["system", "getline", "|", "@", "close", "fflush", "ENVIRON", "PROCINFO"].contains(where: program.contains) {
            return false
        }
        return matches(program, pattern: #">\s*["$(a-zA-Z_]|>>"#) == false
    }

    /// `sed` whose scripts are substitutions with no flag that runs or
    /// writes (`s/a/b/g`), no in-place edit and no script file.
    private static func sedOnlySubstitutes(_ operands: [String]) -> Bool {
        var scripts: [String] = []
        var rest = operands[...]
        while let word = rest.first {
            rest = rest.dropFirst()
            switch word {
            case "-n", "-E", "-r", "-u", "-nE", "-En", "--quiet", "--silent", "--regexp-extended":
                continue
            case "-e", "--expression":
                guard let script = rest.first else { return false }
                scripts.append(script)
                rest = rest.dropFirst()
            default:
                if word.hasPrefix("-"), word != "-" { return false }
                if scripts.isEmpty, operands.contains(where: { $0 == "-e" || $0 == "--expression" }) == false {
                    scripts.append(word)
                }
            }
        }
        return scripts.isEmpty == false && scripts.allSatisfy(isPlainSubstitution)
    }

    /// One `s<d>pattern<d>replacement<d>flags` with flags among `g`, `I`,
    /// `i`, `p` and digits.
    private static func isPlainSubstitution(_ script: String) -> Bool {
        let chars = Array(script)
        guard chars.count >= 4, chars[0] == "s" else { return false }
        let delimiter = chars[1]
        guard delimiter.isLetter == false, delimiter.isNumber == false, delimiter != "\\", delimiter != "\n" else {
            return false
        }
        var index = 2
        var parts = 0
        while index < chars.count, parts < 2 {
            if chars[index] == "\\" {
                index += 2
                continue
            }
            if chars[index] == "\n" { return false }
            if chars[index] == delimiter { parts += 1 }
            index += 1
        }
        guard parts == 2, index <= chars.count else { return false }
        return chars[index...].allSatisfy({ "gIip0123456789".contains($0) })
    }
}
