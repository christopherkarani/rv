import RVDomain
import Foundation

/// Observe floor: true when part of `command` that rv cannot read can
/// occupy a command position, so the line may run any program at all.
///
/// Floored: a dynamic command word (`$x`, `$(…)`, backticks, `<(…)`);
/// `eval` of dynamic text; `source`/`.` of stdin, a descriptor (or a
/// pattern that may expand to one) or a process substitution; a shell on
/// a line that names `BASH_ENV` or `ENV`, or sets a variable whose name is
/// dynamic; a shell or interpreter running a dynamic or descriptor script
/// operand, a process substitution, a dynamic here-string or heredoc, or
/// dynamic or encoded inline code; a shell or interpreter reading its
/// program from stdin unless every producer is a literal `echo`/`printf`,
/// a `cat` of literal paths or a literal heredoc, and then the program
/// text it is fed is scanned like the line (and recorded for the observe
/// floor's detectors, `ObserveTexts`); a scheduler (`at`, `batch`,
/// `crontab`) reading its job from stdin, under the same rule (a
/// crontab's commands are read without their schedule fields);
/// inline code that runs a command over input rv cannot read; `awk`
/// running a command; `sed` with `e`; `ssh` with a dynamic remote
/// command; a dynamic `trap` action; `xargs`, `find -exec` and `parallel`
/// whose verb is a shell, an interpreter, `eval`, `source`, `env -S`,
/// dynamic, or a process or service control verb (`kill`, `launchctl`,
/// `rv`, …), and `parallel` with no verb, which runs its input; a function
/// or alias that redefines a name the floor reads (`echo(){ …; }`),
/// `coproc`, `>&p` and `hash -p`; text the shells may split differently
/// (an unbalanced group, a `}` argument); and a command too large to walk
/// within budget. Command names are matched unescaped, case-folded and by
/// basename (`\sh`, `/BIN/SH`). Not floored: a literal verb with dynamic
/// arguments (`xargs rm`), and a literal script file (`bash x.sh`, `cat
/// x.sh | sh`), whose contents rv does not read.
package func runsOpaqueProgram(_ command: ShellCommand) -> Bool {
    scanOpaqueProgram(command).opaque
}

enum OpaqueExecution {
    // MARK: Segments

    /// The command's words, its heredoc, its stdin (`piped`: a pipe feeds
    /// it), the scan depth.
    struct Context {
        let segment: [ShellPipeline.Token]
        let heredoc: ShellLexer.Heredoc?
        let piped: Bool
        let feed: () -> Feed
        let depth: Int

        /// The same stdin for a nested command text (`eval`, `-c`).
        var stdin: () -> Feed {
            let segment = segment
            let heredoc = heredoc
            let piped = piped
            let feed = feed
            return { OpaqueExecution.stdin(segment, heredoc: heredoc, piped: piped, feed: feed) }
        }
    }

    static func segmentRunsOpaque(_ context: Context, state: inout ScanState) -> Bool {
        switch commandStart(context.segment) {
        case .none:
            return false
        case .opaque:
            return true
        case .at(let index):
            return commandRunsOpaque(Array(context.segment[index...]), context, state: &state)
        }
    }

    private static func commandRunsOpaque(_ tokens: [ShellPipeline.Token], _ context: Context, state: inout ScanState) -> Bool {
        guard let headToken = tokens.first else { return false }
        if isDynamic(headToken) { return true }
        let head = commandName(headToken.lexeme)
        let arguments = Array(tokens.dropFirst())
        let depth = context.depth
        if state.definedNames.contains(head) {
            // A function or alias runs what its body does with this stdin.
            return context.stdin().literal == false
        }
        if head == "eval" {
            if arguments.contains(where: isDynamic) { return true }
            return scan(arguments.map(\.lexeme).joined(separator: " "), depth: depth + 1, inherited: context.stdin, state: &state)
        }
        if head == "source" || head == "." {
            return sourcesOpaque(arguments, context, state: &state)
        }
        if shells.contains(head) {
            return shellRunsOpaque(head, arguments, context, state: &state)
        }
        if isInterpreter(head) {
            return interpreterRunsOpaque(head, arguments, context, state: &state)
        }
        switch head {
        case "awk", "gawk", "mawk", "nawk":
            return awkRunsOpaque(arguments)
        case "sed", "gsed":
            return sedRunsOpaque(arguments)
        case "ssh":
            return sshRunsOpaque(arguments, depth: depth, inherited: context.stdin, state: &state)
        case "trap":
            return trapRunsOpaque(arguments, depth: depth, state: &state)
        case "at", "batch", "crontab":
            if feedsOpaqueInput(arguments) { return true }
            return schedulerRunsOpaque(head, arguments, context, state: &state)
        case "xargs":
            return optionReadings(arguments, valueOptions: xargsValueOptions, flags: xargsFlags, separators: []).contains(where: verbRunsOpaque)
        case "parallel":
            let readings = optionReadings(
                arguments, valueOptions: parallelValueOptions, flags: parallelFlags, separators: parallelSeparators
            )
            return readings.isEmpty || readings.contains(where: verbRunsOpaque)
        case "find":
            return findExecVerbs(arguments).contains(where: verbRunsOpaque)
        default:
            return false
        }
    }

    // MARK: Command position

    enum Start {
        case none
        case opaque
        case at(Int)
    }

    /// Index of the command word after assignments, redirects, reserved
    /// words, case patterns and transparent wrappers. `.opaque` when a
    /// wrapper splits a string into a command (`env -S`) or a word in
    /// wrapper position is dynamic.
    static func commandStart(_ tokens: [ShellPipeline.Token]) -> Start {
        var index = 0
        while index < tokens.count {
            let token = tokens[index]
            let word = token.lexeme
            if ShellLexer.isRedirectOperator(token) {
                index += 2
                continue
            }
            if token.wasQuoted == false {
                if isAssignment(word) || skippedWords.contains(word) || isCasePattern(word) {
                    index += 1
                    continue
                }
                if word == "case" {
                    guard let found = tokens.dropFirst(index + 1).firstIndex(where: { $0.lexeme == "in" }) else { return .none }
                    index = found + 1
                    continue
                }
                if notCommands.contains(word) { return .none }
            }
            let name = commandName(word)
            guard let options = wrapperValueOptions[name] else { return .at(index) }
            if name == "command",
               tokens.dropFirst(index + 1).first.map({ $0.lexeme == "-v" || $0.lexeme == "-V" }) == true
            {
                // `command -v`: prints, runs nothing.
                return .at(index)
            }
            index += 1
            // The wrapper's options, then its operand slots.
            while index < tokens.count {
                let option = tokens[index]
                if isDynamic(option) { return .opaque }
                let text = option.lexeme
                if name == "env", text == "-S" || text.hasPrefix("-S") || text.hasPrefix("--split-string") {
                    return .opaque
                }
                if text == "--" { index += 1; break }
                guard text.hasPrefix("-"), text.count > 1 else { break }
                if hasLauncherOptions(name) {
                    guard let values = launcherOptionValues(name, text) else { return .opaque }
                    index += 1 + values
                } else {
                    index += options.contains(text) ? 2 : 1
                }
            }
            if name == "timeout" || name == "repeat", index < tokens.count { index += 1 }
            if name == "env" {
                while index < tokens.count, isEnvironmentWord(tokens[index].lexeme) {
                    index += 1
                }
            }
        }
        return .none
    }

    /// `a)`, `(a|b)`: a case arm's pattern.
    private static func isCasePattern(_ word: String) -> Bool {
        word.hasSuffix(")") && (word.contains("(") == false || word.hasPrefix("("))
    }

    /// Wrappers that run their operand, and the options that take a value
    /// for those `launcherOptionValues` does not have.
    static let wrapperValueOptions: [String: Set<String>] = [
        "sudo": [], "doas": [], "env": [], "command": [], "builtin": [], "exec": [], "nohup": [], "time": [],
        "nice": [], "timeout": [], "stdbuf": [], "setsid": [], "caffeinate": [],
        "arch": ["-arch", "-d", "-e"],
        "xcrun": ["--sdk", "-sdk", "--toolchain", "-toolchain"],
        "noglob": [], "nocorrect": [], "repeat": [],
    ]

    private static let skippedWords: Set<String> = [
        "!", "{", "(", "if", "then", "else", "elif", "do", "while", "until",
    ]

    /// Heads that start no command: loop headers, closers.
    private static let notCommands: Set<String> = [
        "for", "done", "fi", "esac", "}", ")", "function", "in",
    ]

    // MARK: Runners

    private static func sourcesOpaque(_ arguments: [ShellPipeline.Token], _ context: Context, state: inout ScanState) -> Bool {
        let operands = droppingRedirects(arguments)
        guard let operand = operands.first(where: { $0.lexeme.hasPrefix("-") == false || $0.lexeme == "-" }) else {
            return arguments.contains(where: isDynamic)
        }
        if operand.lexeme == "-" { return true }
        switch scriptOperand(operand, context) {
        case .opaque: return true
        case .fileOnly: return false
        case .readsStdin:
            let fed = context.stdin()
            guard fed.literal else { return true }
            return fed.texts.contains { literalProgramRunsOpaque($0, context, state: &state) }
        }
    }

    private static func shellRunsOpaque(
        _ head: String, _ rawArguments: [ShellPipeline.Token], _ context: Context, state: inout ScanState
    ) -> Bool {
        // A startup file the line may name (`BASH_ENV`, `ENV`) runs first.
        if state.setsShellStartup || feedsOpaqueInput(rawArguments) { return true }
        switch shellProgram(droppingRedirects(rawArguments), shell: head) {
        case .text(let payload):
            return payload.map { payloadRunsOpaque($0, context, state: &state) } ?? false
        case .file(let operand):
            switch scriptOperand(operand, context) {
            case .opaque: return true
            case .fileOnly: return false
            case .readsStdin: break
            }
        case .stdin:
            break
        }
        // The program is stdin: readable only when fed literal text, which
        // is then read like the line itself.
        let fed = context.stdin()
        guard fed.literal else { return true }
        return fed.texts.contains { literalProgramRunsOpaque($0, context, state: &state) }
    }

    /// Where a shell gets its commands.
    enum ShellProgram {
        /// `-c 'ls'`; nil when nothing follows the option.
        case text(ShellPipeline.Token?)
        case file(ShellPipeline.Token)
        case stdin
    }

    /// Read from a shell's words, its redirects left out.
    static func shellProgram(_ arguments: [ShellPipeline.Token], shell: String) -> ShellProgram {
        var index = 0
        var (hasText, readsStdin) = (false, false)
        while index < arguments.count {
            let text = arguments[index].lexeme
            if text == "--" { index += 1; break }
            guard let option = shellOptionWord(text, zsh: shell == "zsh") else { break }
            // fish: `--command`/`-C`/`--init-command` take the script.
            if text == "--command" || text == "--init-command" || text == "-C" {
                hasText = true
                index += 1
                break
            }
            if text.hasPrefix("--command=") || text.hasPrefix("--init-command=") {
                return .text(ShellPipeline.Token(
                    lexeme: String(text.drop(while: { $0 != "=" }).dropFirst()), wasQuoted: true))
            }
            if text.hasPrefix("--") == false {
                if option.takesCommands { hasText = true }
                if text.contains("s") { readsStdin = true }
            }
            index += 1 + option.values
        }
        let operand = arguments.dropFirst(index).first
        if hasText { return .text(operand) }
        if readsStdin == false, let operand { return .file(operand) }
        return .stdin
    }

    enum ScriptOperand {
        /// Dynamic, or a descriptor path (`/dev/fd/3`, `/dev/stdin`).
        case opaque
        /// A literal file rv does not read, as for `sh x.sh`.
        case fileOnly
        /// `-`; or a literal file of a reader whose input is redirected,
        /// which the file's name may reach (`sh stdin <<< …` in `/dev`,
        /// `sh x 3<<< …`): stdin is read as the program too.
        case readsStdin
    }

    /// What a script operand (`sh x.sh`, `at -f job`, `source f`) runs.
    static func scriptOperand(_ operand: ShellPipeline.Token, _ context: Context) -> ScriptOperand {
        if operand.lexeme == "-" { return .readsStdin }
        if isDynamic(operand) || namesDescriptor(operand.lexeme) { return .opaque }
        return redirectsInput(context.segment) ? .readsStdin : .fileOnly
    }

    /// Program text a shell reads from a literal pipe, here-string or
    /// heredoc: it is recorded (the observe floor's detectors read it),
    /// then scanned with the same text as its stdin (a nested `sh` reads
    /// the rest of it).
    static func literalProgramRunsOpaque(_ text: String, _ context: Context, state: inout ScanState) -> Bool {
        guard text.isEmpty == false else { return false }
        guard state.charge(work: text.utf8.count) else { return true }
        _ = state.record(text)
        return scan(text, depth: context.depth + 1, inherited: { Feed(literal: true, text: text) }, state: &state)
    }

    /// A shell's `-c` script: dynamic or escaped text is unreadable; a
    /// literal one is scanned, inheriting the shell's stdin.
    private static func payloadRunsOpaque(_ payload: ShellPipeline.Token, _ context: Context, state: inout ScanState) -> Bool {
        if payload.wasAnsiC { return true }
        if payload.wasQuoted == false, isDynamic(payload) { return true }
        if splitSegments(payload.lexeme).contains(where: { decodes(ShellLexer.words($0)) }) { return true }
        return scan(payload.lexeme, depth: context.depth + 1, inherited: context.stdin, state: &state)
    }

    private static func interpreterRunsOpaque(
        _ head: String, _ rawArguments: [ShellPipeline.Token], _ context: Context, state: inout ScanState
    ) -> Bool {
        if feedsOpaqueInput(rawArguments) { return true }
        let arguments = droppingRedirects(rawArguments)
        let inline = inlineFlags(head)
        var payloads: [ShellPipeline.Token] = []
        var operand: ShellPipeline.Token?
        var loopsOverInput = false
        var index = 0
        if head == "deno", arguments.first?.lexeme == "eval" {
            payloads = Array(arguments.dropFirst().prefix(1))
            index = arguments.count
        }
        if let reader = InlineProgramReader(head) {
            let found = reader.programs(in: arguments.map(\.lexeme))
            if found.isUnreadable { return true }
            payloads = found.programs.map { program in
                let token = arguments[program.word]
                guard program.isAttached else { return token }
                return ShellPipeline.Token(lexeme: program.text, wasQuoted: token.wasQuoted, wasAnsiC: token.wasAnsiC)
            }
            operand = found.operand.map { arguments[$0] }
            // `-n`/`-p` run the code once per input line.
            loopsOverInput = (head.hasPrefix("perl") || head.hasPrefix("ruby")) && arguments[..<(found.operand ?? arguments.count)]
                .contains { $0.lexeme.hasPrefix("-") && $0.lexeme.hasPrefix("--") == false && $0.lexeme.contains(where: "np".contains) }
            index = arguments.count
        }
        while index < arguments.count {
            let token = arguments[index]
            let text = head == "pwsh" ? token.lexeme.lowercased() : token.lexeme
            if text == "--" {
                operand = arguments.dropFirst(index + 1).first
                break
            }
            if inline.contains(text) {
                if index + 1 < arguments.count { payloads.append(arguments[index + 1]) }
                index += 2
                continue
            }
            if text == "-m", index + 1 < arguments.count {
                // `python -m <module>`: the module is the program.
                operand = arguments[index + 1]
                break
            }
            if text.hasPrefix("-"), text.count > 1 {
                index += 1
                continue
            }
            operand = token
            break
        }
        if payloads.isEmpty == false {
            return payloads.contains { payload in
                recordStrings(payload.lexeme, state: &state)
                if payload.wasAnsiC || carriesSubstitution(payload.lexeme) || payload.lexeme.hasPrefix("$")
                    || (payload.wasQuoted == false && payload.lexeme.contains("$"))
                {
                    return true
                }
                guard execsCode(payload.lexeme) else { return false }
                // Code that runs a command over text rv cannot read: its
                // own decode or input, stdin from an unreadable producer,
                // or a dynamic argument or environment word it is handed.
                return readsUnseen(payload.lexeme) || loopsOverInput
                    || context.stdin().literal == false
                    || context.segment.contains { isDynamic($0) && $0.lexeme != payload.lexeme }
            }
        }
        if let operand {
            switch scriptOperand(operand, context) {
            case .opaque: return true
            case .fileOnly: return false
            case .readsStdin: break
            }
        }
        // The program is stdin: unreadable unless fed literal text; then
        // it is judged like inline code, and recorded.
        let fed = context.stdin()
        guard fed.literal else { return true }
        return fed.texts.contains { program in
            guard program.isEmpty == false else { return false }
            // Every reader of the text is charged for it, so thousands of
            // readers of one big feed run out of budget.
            guard state.charge(work: program.utf8.count) else { return true }
            _ = state.record(program)
            // Code read before was clean then, and is the same text now.
            guard state.firstCodeRead(program) else { return false }
            recordStrings(program, state: &state)
            return execsCode(program) && readsUnseen(program)
        }
    }

    /// The string literals of inline code (`os.system("launchctl …")`):
    /// each may be a command it runs, so each is recorded for the observe
    /// floor's detectors.
    private static func recordStrings(_ code: String, state: inout ScanState) {
        for string in quotedStrings(code) { _ = state.record(string) }
    }

    /// The text between quotes in `code`, any of the three marks.
    static func quotedStrings(_ code: String) -> [String] {
        var strings: [String] = []
        var quote: Unicode.Scalar?
        var current = String.UnicodeScalarView()
        var escaped = false
        for scalar in code.unicodeScalars {
            guard let open = quote else {
                if scalar == "'" || scalar == "\"" || scalar == "`" { quote = scalar }
                continue
            }
            if escaped {
                current.append(scalar)
                escaped = false
            } else if scalar == "\\" {
                escaped = true
            } else if scalar == open {
                if current.isEmpty == false { strings.append(String(current)) }
                current = String.UnicodeScalarView()
                quote = nil
            } else {
                current.append(scalar)
            }
        }
        return strings
    }

    /// A here-string with dynamic or ANSI-C content, or a process
    /// substitution as an operand: what the program reads is unseen.
    static func feedsOpaqueInput(_ arguments: [ShellPipeline.Token]) -> Bool {
        for (index, token) in arguments.enumerated() {
            if token.wasQuoted == false, isProcessSubstitution(token.lexeme) { return true }
            guard ShellLexer.isRedirectOperator(token), redirectOperator(token.lexeme) == "<<<" else { continue }
            guard let content = arguments.dropFirst(index + 1).first else { return true }
            if content.wasAnsiC || isDynamic(content) { return true }
        }
        return false
    }

    /// The arguments without redirects and their targets (`2>/dev/null`,
    /// `< in`, `<<EOF`), so a redirect is never read as an operand.
    static func droppingRedirects(_ arguments: [ShellPipeline.Token]) -> [ShellPipeline.Token] {
        var kept: [ShellPipeline.Token] = []
        var index = 0
        while index < arguments.count {
            if ShellLexer.isRedirectOperator(arguments[index]) {
                index += 2
                continue
            }
            kept.append(arguments[index])
            index += 1
        }
        return kept
    }

    /// The verb a runner (`xargs`, `parallel`) runs, after its options:
    /// one reading per way an unknown option could be read (with or
    /// without a value), so an option the table lacks cannot hide the
    /// verb. Empty when a separator (`:::`) comes first: no verb.
    private static func optionReadings(
        _ rawArguments: [ShellPipeline.Token], valueOptions: Set<String>, flags: Set<String>, separators: Set<String>
    ) -> [[ShellPipeline.Token]] {
        let arguments = droppingRedirects(rawArguments)
        var starts: [Int] = []
        var seen: Set<Int> = []
        var pending = [0]
        while let index = pending.popLast() {
            guard seen.insert(index).inserted else { continue }
            guard index < arguments.count, case let text = arguments[index].lexeme, separators.contains(text) == false,
                  text != "--", text.hasPrefix("-"), text.count > 1
            else {
                let ended = index < arguments.count && arguments[index].lexeme == "--"
                starts.append(ended ? index + 1 : index)
                continue
            }
            if takesNextWord(text, valueOptions: valueOptions, flags: flags) {
                pending.append(index + 2)
            } else {
                pending.append(index + 1)
                let glued = text.contains("=") || (text.hasPrefix("--") == false && text.count > 2)
                if glued == false, flags.contains(text) == false { pending.append(index + 2) }
            }
        }
        return starts.compactMap { start in
            let verb = arguments.dropFirst(start).prefix { separators.contains($0.lexeme) == false }
            return verb.isEmpty ? nil : Array(verb)
        }
    }

    /// `-n`, `--max-args`, or a cluster that ends in such a letter (`-0n`):
    /// the first letter that is no flag takes the rest of the word, or the
    /// next one.
    private static func takesNextWord(_ text: String, valueOptions: Set<String>, flags: Set<String>) -> Bool {
        if valueOptions.contains(text) { return true }
        guard text.hasPrefix("--") == false, text.contains("=") == false else { return false }
        let letters = text.dropFirst()
        // The value of xargs's `-i`, `-l` and `-e` is only ever the rest.
        guard let first = letters.firstIndex(where: { "ile".contains($0) || flags.contains("-\($0)") == false })
        else { return false }
        return letters.index(after: first) == letters.endIndex && valueOptions.contains("-\(letters[first])")
    }

    private static let xargsValueOptions: Set<String> = [
        "-I", "-L", "-n", "-P", "-s", "-d", "-E", "-a", "-J", "-R", "-S",
        "--delimiter", "--arg-file", "--max-args", "--max-procs", "--max-chars", "--process-slot-var",
    ]

    /// With those whose value, if any, is in the same word (`-l5`, `-i{}`).
    private static let xargsFlags: Set<String> = [
        "-i", "-l", "-e", "--replace", "--max-lines", "--eof",
        "-0", "-r", "-t", "-p", "-x", "-o", "--null", "--no-run-if-empty", "--verbose", "--interactive",
        "--exit", "--open-tty", "--show-limits",
    ]

    private static let parallelFlags: Set<String> = [
        "-0", "-k", "-q", "-v", "-u", "-r", "-m", "-X", "-g", "--null", "--keep-order", "--quote", "--verbose",
        "--dry-run", "--dryrun", "--ungroup", "--line-buffer", "--lb", "--group", "--tag", "--bar", "--progress",
        "--eta", "--xargs", "--pipe", "--spreadstdin", "--pipepart", "--no-notice", "--will-cite", "--plus",
        "--nonall", "--onall", "--shuf", "--gnu", "--no-run-if-empty", "--files", "--resume", "--resume-failed",
        "--retry-failed", "--fg", "--bg", "--semaphore", "--linebuffer", "--keeporder",
    ]

    private static let parallelSeparators: Set<String> = [":::", "::::", ":::+", "::::+"]

    /// GNU parallel's options that take a separate value.
    private static let parallelValueOptions: Set<String> = [
        "-a", "--arg-file", "--arg-file-sep", "--arg-sep", "--basefile", "--bf", "--block", "--block-size",
        "--blocktimeout", "--bt", "-C", "--colsep", "--compress-program", "--decompress-program", "-d",
        "--delimiter", "--delay", "-E", "--eof", "--env", "--halt", "--halt-on-error", "--header", "-I",
        "--replace", "-j", "--jobs", "-P", "--max-procs", "--joblog", "--jl", "-J", "--profile", "-L",
        "--max-lines", "--limit", "--load", "--memfree", "--memsuspend", "-n", "--max-args", "-N", "--nice",
        "--results", "--res", "--retries", "--return", "--rpl", "-s", "--max-chars", "--sshdelay", "-S",
        "--sshlogin", "--slf", "--sshloginfile", "--tag-string", "--tagstring", "--tmpdir", "--tempdir",
        "--tf", "--transferfile", "--wd", "--workdir", "--termseq", "--template", "--timeout", "--sql",
        "--sqlmaster", "--sqlworker", "--sqlandworker", "--seqreplace", "--ssh",
    ]

    /// The commands after each `-exec`/`-execdir`/`-ok`/`-okdir`.
    private static func findExecVerbs(_ arguments: [ShellPipeline.Token]) -> [[ShellPipeline.Token]] {
        arguments.indices.compactMap { index in
            ["-exec", "-execdir", "-ok", "-okdir"].contains(arguments[index].lexeme)
                ? Array(arguments.dropFirst(index + 1)) : nil
        }
    }

    /// A runner's verb: a shell, an interpreter, `eval`, `source`, a
    /// dynamic word, or a placeholder (`{}`) takes its program from data.
    /// A process or service control verb (`xargs launchctl`, `parallel
    /// kill ::: …`) is fed its operands from input rv cannot read, so it
    /// may stop rvd whatever the input's source.
    private static func verbRunsOpaque(_ verb: [ShellPipeline.Token]) -> Bool {
        switch commandStart(verb) {
        case .none:
            return false
        case .opaque:
            return true
        case .at(let index):
            let token = verb[index]
            if isDynamic(token) || token.lexeme.contains("{}") || token.lexeme == "%" { return true }
            let head = commandName(token.lexeme)
            let arguments = Array(verb.dropFirst(index + 1))
            switch head {
            case "awk", "gawk", "mawk", "nawk":
                return awkRunsOpaque(arguments)
            case "sed", "gsed":
                return sedRunsOpaque(arguments)
            default:
                // `ssh`: the input words join its remote command.
                return shells.contains(head) || isInterpreter(head) || lifecycleVerbs.contains(head)
                    || ["eval", "source", ".", "xargs", "parallel", "find", "ssh"].contains(head)
            }
        }
    }

    static let lifecycleVerbs: Set<String> = ["kill", "pkill", "killall", "launchctl", "rv", "rvd", "systemctl"]

    // MARK: Decoders

    /// The segment turns unreadable bytes into text: a decoder, an escape
    /// expansion, or a fetch. An extra signal for `-c` scripts only; it
    /// never decides that a command is readable.
    private static func decodes(_ tokens: [ShellPipeline.Token]) -> Bool {
        if tokens.contains(where: { $0.wasAnsiC && $0.lexeme.contains("\\") }) { return true }
        guard case .at(let index) = commandStart(tokens) else { return false }
        let head = commandName(tokens[index].lexeme)
        let arguments = tokens.dropFirst(index + 1).map(\.lexeme)
        let flags = arguments.filter { $0.hasPrefix("-") }
        func hasShortFlag(_ letters: Set<Character>) -> Bool {
            flags.contains { $0.hasPrefix("--") == false && $0.dropFirst().contains(where: letters.contains) }
        }
        switch head {
        case "openssl", "rev", "tr", "uudecode", "b64decode", "gunzip", "zcat", "bzcat", "xzcat", "unxz", "bunzip2",
             "zstdcat", "unzstd", "curl", "wget":
            return true
        case "base64", "gbase64", "basenc", "base32", "gbase32":
            return hasShortFlag(["d", "D"]) || flags.contains { $0.hasPrefix("--d") }
        case "xxd":
            return hasShortFlag(["r"])
        case "gzip", "bzip2", "xz", "zstd":
            return hasShortFlag(["d"]) || flags.contains { $0.hasPrefix("--dec") }
        case "printf":
            return arguments.contains(where: hasEscapes)
        case "echo":
            return hasShortFlag(["e"]) && arguments.contains { $0.contains("\\") }
        default:
            return false
        }
    }

    private static func hasEscapes(_ text: String) -> Bool {
        if text.contains("%b") { return true }
        let scalars = Array(text.unicodeScalars)
        for index in scalars.indices.dropLast() where scalars[index] == "\\" {
            let next = scalars[index + 1]
            if next == "x" || next == "u" || next == "U" || ("0"..."7").contains(next) { return true }
        }
        return false
    }

    /// Inline code that runs a command or code it builds.
    private static func execsCode(_ code: String) -> Bool {
        execMarkers.contains { code.contains($0) }
    }

    /// Inline code that reads text rv cannot see: it decodes bytes, or
    /// reads stdin, arguments, the environment, a file or the network.
    private static func readsUnseen(_ code: String) -> Bool {
        decodeMarkers.contains { code.contains($0) } || inputMarkers.contains { code.contains($0) }
    }

    private static let execMarkers = [
        "system(", "system ", "exec(", "exec ", "eval(", "popen", "spawn", "subprocess", "execSync", "child_process",
        "do shell script", "shell_exec", "passthru", "proc_open", "os.execute", "io.popen", "`",
        "execv", "Process(", "Kernel.", "IO.popen", "compile(", "__import__",
    ]

    private static let decodeMarkers = [
        "b64decode", "base64", "decodebytes", "a85decode", "b32decode", "fromhex", "unhexlify",
        "codecs", "zlib", "Buffer.from", "atob", "pack(", "decode_base64", "chr(", "fromCharCode",
        "rot13", "[::-1]", "reverse", "gzinflate", "hex2bin", "\\x",
    ]

    private static let inputMarkers = [
        "stdin", "STDIN", "argv", "ARGV", "ARGF", "ENV", "environ", "getenv", "process.env", "readline",
        "input(", "open(", "gets", "read(", "<>", "$_", "urlopen", "urllib", "requests", "fetch(", "http",
        "socket", "Net::", "LWP",
    ]

    // MARK: Words

    static let shells: Set<String> = [
        "sh", "bash", "zsh", "dash", "ksh", "ksh93", "mksh", "rbash", "fish", "ash", "yash", "csh", "tcsh",
        "nu", "xonsh",
    ]

    /// `head` is already case-folded.
    static func isInterpreter(_ head: String) -> Bool {
        head.hasPrefix("python") || head.hasPrefix("pypy")
            || ["node", "nodejs", "bun", "deno", "ruby", "perl", "php", "lua", "luajit", "osascript", "rscript", "tclsh", "pwsh"]
            .contains(head)
    }

    private static func inlineFlags(_ head: String) -> Set<String> {
        switch head {
        case "pwsh": return ["-c", "-command", "-encodedcommand", "-e", "-ec"]
        default: return ["-e"]
        }
    }

    /// Text rv cannot read: an expansion, a substitution, or a process
    /// substitution (`<(…)`, `>(…)`, zsh `=(…)`).
    static func isDynamic(_ token: ShellPipeline.Token) -> Bool {
        token.lexeme.contains("$") || token.lexeme.contains("`")
            || token.wasQuoted == false && isProcessSubstitution(token.lexeme)
    }

    static func isProcessSubstitution(_ word: String) -> Bool {
        word.hasPrefix("<(") || word.hasPrefix(">(") || word.hasPrefix("=(")
    }

    /// `-`, or a path that names a descriptor.
    static func readsStdin(_ path: String) -> Bool {
        path == "-" || namesDescriptor(path)
    }

    /// `/dev/stdin`, `/dev/fd/N`, `/proc/<pid>/fd/N` and the like, however
    /// spelled (`//dev/./fd/3`, `/tmp/../dev/fd/3`, `/DEV/stdin`): any path
    /// through `/proc`, or through `/dev` and an `fd` or std stream name,
    /// in any case. A pattern the shell may expand (`/de?/stdin`) may name
    /// one too.
    static func namesDescriptor(_ path: String) -> Bool {
        if isPattern(path) { return true }
        let parts = Set(path.lowercased().split(separator: "/").map(String.init))
        if parts.contains("proc") { return true }
        return parts.contains("dev") && parts.contains { ["fd", "stdin", "stdout", "stderr"].contains($0) }
    }

    /// A word the shell may expand to other paths: a glob (`*`, `?`,
    /// `[…]`, ksh/zsh `@(…)`, `(a|b)`, `^`, `#`, a `~` past the first
    /// character) or a brace expansion (`{a,b}`). Matched whether or not
    /// the word was quoted.
    static func isPattern(_ word: String) -> Bool {
        word.contains { "*?[{(^#".contains($0) } || word.dropFirst().contains("~")
    }

    /// `name` as a whole word in `text` (`BASH_ENV=…`, `export ENV`,
    /// `${ENV:=…}`), not part of a longer name (`NODE_ENV`).
    static func mentionsName(_ text: String, _ name: String) -> Bool {
        var rest = text[...]
        while let range = rest.range(of: name) {
            let before = range.lowerBound == text.startIndex ? nil : text[text.index(before: range.lowerBound)]
            let after = range.upperBound == text.endIndex ? nil : text[range.upperBound]
            if before.map(isNameCharacter) != true, after.map(isNameCharacter) != true { return true }
            rest = text[range.upperBound...]
        }
        return false
    }

    private static func isNameCharacter(_ character: Character) -> Bool {
        character.isASCII && (character.isLetter || character.isNumber || character == "_")
    }

    static func isAssignment(_ word: String) -> Bool {
        guard let equals = word.firstIndex(of: "="), equals != word.startIndex else { return false }
        let name = word[..<equals]
        guard let first = name.first, assignmentNameStart.contains(first) else { return false }
        return name.allSatisfy { assignmentNameChars.contains($0) || $0 == "+" && name.last == "+" }
    }
}
