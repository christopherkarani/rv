import Foundation
import RVDomain

/// Every simple command `raw` launches, as decoded argv words.
///
/// Segments come from `splitSegments` (chains, pipes, grouping, and
/// `$(...)`/backtick inners). Leading `NAME=value` assignments, redirects and
/// plain launchers (`sudo`, `env`, `command`, `exec`, `nohup`, `time`, `nice`,
/// `timeout`, `doas`, `builtin`, `busybox`) and transparent exec wrappers
/// (`setsid`, `stdbuf`, `ionice`, `chrt`, `taskset`, `flock`, `unbuffer`,
/// `caffeinate`, `nocache`, `numactl`, `prlimit`, `chpst`; see
/// `execWrappers`) are dropped, argv0 is reduced to its `commandName`, and
/// `sh`/`bash`/`zsh -c`, `eval`, `env -S` and `flock -c` payloads recurse. A
/// wrapper option the grammar does not model keeps the wrapper as the head
/// and resolves every later operand suffix speculatively (fail closed). Shared by the inline-program and self-protection floors; never
/// evaluates policy.
package func launchedCommands(_ raw: String) -> [[String]] {
    launchedCommandHeads(raw).filter { $0.speculative == false && $0.truncated == false }.map(\.argv)
}

/// Whether `raw` holds input the launcher parser stopped following (depth
/// cap, sensitive brace expansion): `launchedCommands` omits it, so a
/// caller that must see every command treats it as unknown.
package func launchIsTruncated(_ raw: String) -> Bool {
    launchedCommandHeads(raw).contains { $0.truncated }
}

/// Launched commands whose head may resolve to any program (`$NPM test`,
/// `"$(which npm)" test`): the head as written, then its operands.
package func dynamicHeadLaunches(_ raw: String) -> [[String]] {
    launchedCommandHeads(raw)
        .filter { $0.headIsDynamic && $0.speculative == false && $0.truncated == false }
        .map { [$0.head] + Array($0.guardArgv.dropFirst()) }
}

/// Launched commands as written: the head before `commandName` (`./ls`
/// stays a path) and operands without structural redirects.
package func launchedCommandsAsWritten(_ raw: String) -> [[String]] {
    launchedCommandHeads(raw)
        .filter { $0.speculative == false && $0.truncated == false }
        .map { [$0.head] + Array($0.guardArgv.dropFirst()) }
}

/// A launched command with the head word as written (before `commandName`).
/// `headIsDynamic` marks a head that may resolve to any program (`$RV`,
/// `$'rv'`, `r?`, `$(which rv)`). `speculative` entries are fail-closed
/// guesses for the self-protection floor only (a dynamic head may be a
/// launcher, so its operands may be the real command). `truncated` marks
/// input the depth cap could not follow; callers must treat it as unknown.
struct LaunchedCommand {
    let head: String
    /// argv as written, redirect operators included (`python3 < x.py`).
    let argv: [String]
    /// argv without structural redirects, for judging positional arguments.
    let guardArgv: [String]
    /// The structural redirect words alone (operators and targets).
    var redirects: [String] = []
    /// Leading `NAME=value` words, before and among launchers (`X=1 env Y=2
    /// less f`), which `argv` drops.
    var assignments: [String] = []
    /// The launchers and wrappers dropped before the head, outermost
    /// first, with `env`'s option words (`["env", "-i", "unbuffer"]`), and
    /// those of a shell that ran this as its `-c` payload. Self-protection
    /// reads them to see a scrubbed environment or a pseudo-terminal.
    var launchers: [String] = []
    var headIsDynamic = false
    var speculative = false
    var truncated = false

    init(
        head: String, argv: [String], guardArgv: [String]? = nil,
        headIsDynamic: Bool = false, speculative: Bool = false, truncated: Bool = false
    ) {
        self.head = head
        self.argv = argv
        self.guardArgv = guardArgv ?? argv
        self.headIsDynamic = headIsDynamic
        self.speculative = speculative
        self.truncated = truncated
    }

    static let truncatedMarker = LaunchedCommand(head: "$", argv: ["$"], headIsDynamic: true, truncated: true)

    /// A command from a program name and operands that may carry redirect marks.
    static func make(head: String, program: String, args: [String], headIsDynamic: Bool, speculative: Bool = false) -> LaunchedCommand {
        var command = LaunchedCommand(
            head: head,
            argv: [program] + args.map(unmarkedWord),
            guardArgv: [program] + args.filter { isRedirectWord($0) == false },
            headIsDynamic: headIsDynamic,
            speculative: speculative
        )
        command.redirects = args.filter(isRedirectWord).map(unmarkedWord)
        return command
    }

    /// This command run in an environment that also carries `outer`.
    func inheriting(_ outer: [String], launchers outerLaunchers: [String] = []) -> LaunchedCommand {
        guard outer.isEmpty == false || outerLaunchers.isEmpty == false else { return self }
        var copy = self
        copy.assignments = outer + assignments
        copy.launchers = outerLaunchers + launchers
        return copy
    }

    var asSpeculative: LaunchedCommand {
        var copy = self
        copy.speculative = true
        return copy
    }
}

/// Structural redirect words (operator and target) are marked in the word
/// list so launcher parsing skips them, while `argv` still shows them to the
/// inline-program floor. A quoted `'>'` is never marked.
private let redirectMark: Character = "\u{1}"
func isRedirectWord(_ word: String) -> Bool { word.first == redirectMark }
func unmarkedWord(_ word: String) -> String { isRedirectWord(word) ? String(word.dropFirst()) : word }

func launchedCommandHeads(_ raw: String) -> [LaunchedCommand] {
    launchedCommandHeads(raw, depth: 0)
}

/// What one simple command already split into words (`guardArgv` operands)
/// launches: the same launcher, shell `-c`, `eval` and dynamic-head
/// resolution `raw` segments get. Lets a caller re-feed a program another
/// program runs (xargs) through the shared resolver.
func launchedCommandHeads(argv: [String], depth: Int) -> [LaunchedCommand] {
    resolve(argv, depth: depth, expand: true)
}

private let maxLaunchDepth = 8
private let maxDynamicOperands = 512
private let maxBraceExpansions = 64
private let maxShellOperands = 64

private func launchedCommandHeads(_ raw: String, depth: Int) -> [LaunchedCommand] {
    guard depth < maxLaunchDepth else { return [.truncatedMarker] }
    var commands: [LaunchedCommand] = []
    // `splitSegments` peels `{a,b}` groups, so an expansion naming rv, a
    // launcher or a shell anywhere is judged unmodelled instead (fail closed).
    if hasSensitiveBraceExpansion(raw) { commands.append(.truncatedMarker) }
    // The splitter is not escape-aware: judge the raw text and the text with
    // real line continuations joined, so both a separator (`echo \\<LF>rv x`)
    // and a continuation (`rv \<LF>uninstall`) are seen.
    // A third, naive view (every `\<LF>` removed) over-claims where quoting or
    // escaping makes the parity view disagree: extra flags, never fewer.
    var views = [raw]
    for view in [joiningLineContinuations(raw), raw.replacingOccurrences(of: "\\\n", with: "")]
    where views.contains(view) == false {
        views.append(view)
    }
    for view in views {
        commands.append(contentsOf: segmentCommands(view, depth: depth))
    }
    return commands
}

private func segmentCommands(_ text: String, depth: Int) -> [LaunchedCommand] {
    var commands: [LaunchedCommand] = []
    for segment in splitSegments(text) {
        commands.append(contentsOf: resolve(commandWords(segment), depth: depth, expand: true))
        // Read as well with `X=$(a b) rv …` kept one word, or `b)` is the
        // command.
        if let whole = ShellPipeline.unnamingAssignedSubstitutions(segment) {
            commands.append(contentsOf: resolve(commandWords(whole), depth: depth, expand: true))
        }
    }
    return commands
}

/// Lexemes of `text` without newline tokens; structural redirects (`2>&1`,
/// `< file`) are marked. A quoted `'>'` is an ordinary word, not a redirect.
private func commandWords(_ text: String) -> [String] {
    let tokens = ShellPipeline.tokenize(text).filter { $0.isNewline == false }
    var words: [String] = []
    var index = 0
    while index < tokens.count {
        let token = tokens[index]
        let skip = token.wasQuoted ? 0 : redirectWordCount(token.lexeme)
        if skip > 0 {
            for offset in 0..<min(skip, tokens.count - index) {
                words.append(String(redirectMark) + tokens[index + offset].lexeme)
            }
            index += skip
        } else {
            words.append(token.lexeme)
            index += 1
        }
    }
    return words
}

/// `text` with each `\<LF>` that is a real continuation removed: the
/// backslash must be unescaped (an even run before it) and outside single
/// quotes. Scanned left to right, so `\\<LF>\<LF>` joins only the second.
func joiningLineContinuations(_ text: String) -> String {
    var out = ""
    var inSingle = false
    var inDouble = false
    var ansi = false
    var iterator = text.makeIterator()
    var previous: Character?
    while let char = iterator.next() {
        if inSingle {
            out.append(char)
            if ansi, char == "\\", let next = iterator.next() {
                out.append(next)
            } else if char == "'" {
                inSingle = false
                ansi = false
            }
            previous = char
            continue
        }
        if char == "\\" {
            guard let next = iterator.next() else {
                out.append(char)
                break
            }
            if next != "\n" { out.append(char); out.append(next) }
            previous = next
            continue
        }
        if char == "'", inDouble == false {
            inSingle = true
            ansi = previous == "$"
        } else if char == "\"" {
            inDouble.toggle()
        }
        out.append(char)
        previous = char
    }
    return out
}

private let braceSensitiveNames: Set<String> = {
    var names: Set<String> = ["rv", "rv-cli", "sudo", "env", "timeout", "busybox", "eval"]
    names.formUnion(plainLaunchers)
    names.formUnion(execWrappers.keys)
    names.formUnion(shellNames)
    return names
}()

/// True when an unquoted brace-comma group in `text` can expand to rv, a
/// launcher or a shell (`{rv,uninstall}`, `{r,}v`, `{sh,-c,...}`), or cannot be
/// expanded within bounds. Single quotes and `\{` are literal; double quotes
/// are not tracked (`$(...)` runs inside them).
func hasSensitiveBraceExpansion(_ text: String) -> Bool {
    guard text.contains("{"), text.contains(",") else { return false }
    var words: [String] = []
    var current = ""
    var iterator = text.makeIterator()
    var previous: Character?
    func flush() {
        if current.contains("{"), current.contains(",") { words.append(current) }
        current = ""
    }
    while let char = iterator.next() {
        defer { previous = char }
        if char == "\\" {
            _ = iterator.next()
            current.append("x")
        } else if char == "'" {
            while let inner = iterator.next() {
                if inner == "'" { break }
                if previous == "$", inner == "\\" { _ = iterator.next() }
            }
            current.append("x")
        } else if char.isWhitespace || ";&|()<>`".contains(char) {
            flush()
        } else if char != "\"" {
            current.append(char)
        }
    }
    flush()
    for word in words {
        guard let expansions = braceExpanded(word) else { return true }
        if expansions.contains(where: { braceSensitiveNames.contains(commandName($0)) }) { return true }
    }
    return false
}

private func resolve(_ input: [String], depth: Int, expand: Bool) -> [LaunchedCommand] {
    guard depth < maxLaunchDepth else { return [.truncatedMarker] }
    var words = input
    var out: [LaunchedCommand] = []
    var index = 0
    var launcher: String?
    var optionsEnded = false
    var splits = 0
    var assignments: [String] = []
    var launchers: [String] = []
    while index < words.count {
        let word = words[index]
        if isRedirectWord(word) {
            index += 1
            continue
        }
        if isAssignmentWord(word) {
            assignments.append(word)
            index += 1
            continue
        }
        // Option letters are case-sensitive (`-S` vs `-s`): unescape only.
        let folded = unescapeBackslashPairs(word)
        if let current = launcher, optionsEnded == false, folded.hasPrefix("-") {
            if folded == "--" {
                optionsEnded = true
                index += 1
                continue
            }
            let next = index + 1 < words.count ? words[index + 1] : nil
            if current == "env" { launchers.append(folded) }
            switch launcherOption(current, folded, next: next) {
            case .consume(let count):
                index += count
            case .split(let payload, let count):
                splits += 1
                guard splits < maxLaunchDepth else { return out + [.truncatedMarker] }
                out.append(contentsOf: launchedCommandHeads(payload, depth: depth + 1))
                let payloadWords = commandWords(payload)
                words = payloadWords + Array(words[min(index + count, words.count)...])
                index = 0
                launcher = nil
                optionsEnded = false
            }
            continue
        }
        if launcher == "timeout" {
            // The duration operand precedes the command.
            launcher = nil
            index += 1
            continue
        }
        if isDynamicHead(word) {
            out.append(contentsOf: dynamicCandidates(Array(words[index...]), depth: depth, expand: expand))
        }
        let name = decodedCommandName(word)
        if let grammar = execWrappers[name] {
            switch skipWrapper(grammar, words, from: index + 1) {
            case .command(let at) where at < words.count:
                launchers.append(name)
                index = at
                launcher = nil
                continue
            case .command:
                // No command operand (`taskset -p 3 1`, `flock 9`): the
                // wrapper itself is the command.
                break
            case .shell(let payload):
                // `flock FILE -c CMD` runs CMD through `sh -c`.
                words = ["sh", "-c", payload]
                index = 0
                launcher = nil
                continue
            case .unknown(let at):
                // An option the grammar does not model may take any number
                // of operands, and a `$X`/glob word may expand to several:
                // every suffix from the unmodelled word on may be the real
                // command (fail closed). The wrapper itself stays the head.
                if expand { out.append(contentsOf: speculativeSuffixes(Array(words[max(at, index + 1)...]), depth: depth)) }
            }
            break
        }
        if let started = rvRunCommand(words, head: index) {
            // rv itself stays the head; CMD is launched too.
            switch started {
            case .command(let at) where at < words.count:
                out.append(contentsOf: resolve(Array(words[at...]), depth: depth + 1, expand: expand))
            case .unknown(let at) where expand:
                out.append(contentsOf: speculativeSuffixes(Array(words[at...]), depth: depth))
            case .command, .unknown, .shell:
                break
            }
            break
        }
        if name == "sudo" || name == "env" || name == "timeout" || name == "busybox" || plainLaunchers.contains(name) {
            launcher = name
            launchers.append(name)
            optionsEnded = false
            index += 1
            continue
        }
        break
    }
    guard index < words.count else { return out }
    let head = words[index]
    let args = Array(words[(index + 1)...])
    let operands = args.filter { isRedirectWord($0) == false }
    let program = commandName(head)
    let name = decodedCommandName(head)
    if shellNames.contains(name),
       let flag = operands.firstIndex(where: { isShellCommandFlag(foldedWord($0), shell: name) }),
       case let payloads = operands[(flag + 1)...].filter({ foldedWord($0).hasPrefix("-") == false }),
       payloads.isEmpty == false
    {
        // Valued shell options (`-O extglob`, `-o pipefail`) precede the real
        // command string, so every non-option operand is parsed as one.
        if payloads.count > maxShellOperands { out.append(.truncatedMarker) }
        for payload in payloads.prefix(maxShellOperands) {
            for variant in payloadVariants(payload) {
                out.append(contentsOf: launchedCommandHeads(variant, depth: depth + 1).map {
                    $0.inheriting(assignments, launchers: launchers)
                })
            }
        }
        return out
    }
    if name == "eval" {
        let operands = operands.drop(while: { foldedWord($0) == "--" })
        let raw = operands.joined(separator: " ")
        let decoded = operands.map { $0.ansiCDecodedIfMarked }.joined(separator: " ")
        for variant in distinctInOrder([raw, decoded]) {
            out.append(contentsOf: launchedCommandHeads(variant, depth: depth + 1).map { $0.inheriting(assignments) })
        }
    }
    var command = LaunchedCommand.make(head: head, program: program, args: args, headIsDynamic: isDynamicHead(head))
    command.assignments = assignments
    command.launchers = launchers
    out.append(command)
    return out
}

/// Every operand suffix of `slice`, and every spaced operand as a command
/// line (`flock --x F -c 'rv ...'`), resolved as a fail-closed guess.
private func speculativeSuffixes(_ slice: [String], depth: Int) -> [LaunchedCommand] {
    guard slice.count <= maxDynamicOperands else { return [.truncatedMarker] }
    var out: [LaunchedCommand] = []
    for start in slice.indices where isRedirectWord(slice[start]) == false {
        out.append(contentsOf: resolve(Array(slice[start...]), depth: depth + 1, expand: false).map(\.asSpeculative))
        if slice[start].contains(where: \.isWhitespace) {
            out.append(contentsOf: launchedCommandHeads(slice[start], depth: depth + 1).map(\.asSpeculative))
        }
    }
    return out
}

/// A dynamic head (`$X`, `$'sudo'`, `r?`) may be any program, so besides
/// judging it as the guarded binary, every operand suffix may be the real
/// command (it may be a launcher) and any spaced operand a command line.
private func dynamicCandidates(_ slice: [String], depth: Int, expand: Bool) -> [LaunchedCommand] {
    guard let head = slice.first else { return [] }
    // Operand suffixes are materialised per start: bound the work and fail
    // closed on absurd operand counts rather than going quadratic.
    guard slice.count <= maxDynamicOperands else { return [.truncatedMarker] }
    let rest = Array(slice.dropFirst())
    var out = [LaunchedCommand.make(head: head, program: commandName(head), args: rest, headIsDynamic: true, speculative: true)]
    for word in rest where isRedirectWord(word) == false && word.contains(where: \.isWhitespace) {
        out.append(contentsOf: launchedCommandHeads(word, depth: depth + 1).map(\.asSpeculative))
    }
    if expand {
        for start in rest.indices {
            out.append(contentsOf: resolve(Array(rest[start...]), depth: depth + 1, expand: false).map(\.asSpeculative))
        }
    }
    return out
}

/// True when the head may resolve to a program other than its literal text:
/// a substitution or variable that survives into the basename (`$RV`,
/// `$(which rv)`, `$'rv'`), or a glob/brace there (`r?`, `r[v]`). A literal
/// basename under a dynamic directory (`$HOME/bin/tool`) is that program.
func isDynamicHead(_ word: String) -> Bool {
    let base = basename(collapsingSubstitutions(word))
    if base == "[" || base == "[[" { return false }
    return base.contains(where: { "$`*?[{".contains($0) })
}

/// Replaces each `$(...)`, `${...}` and backtick span with a lone `$`, so a
/// `/` inside a substitution cannot masquerade as a path separator.
func collapsingSubstitutions(_ word: String) -> String {
    let chars = Array(word)
    var out = ""
    var i = 0
    while i < chars.count {
        let c = chars[i]
        if c == "`" {
            i += 1
            while i < chars.count, chars[i] != "`" { i += 1 }
            i += 1
            out.append("$")
        } else if c == "$", i + 1 < chars.count, chars[i + 1] == "(" || chars[i + 1] == "{" {
            let close: Character = chars[i + 1] == "(" ? ")" : "}"
            let open = chars[i + 1]
            var depth = 1
            i += 2
            while i < chars.count, depth > 0 {
                if chars[i] == open { depth += 1 } else if chars[i] == close { depth -= 1 }
                i += 1
            }
            out.append("$")
        } else {
            out.append(c)
            i += 1
        }
    }
    return out
}

/// Leading redirect words to skip: `2>&1`, `</dev/null`, `>f` are one word;
/// a bare operator (`<`, `>>`, `2>`) is followed by its target.
func redirectWordCount(_ word: String) -> Int {
    let chars = Array(word)
    var i = 0
    while i < chars.count, chars[i].isASCII, chars[i].isNumber { i += 1 }
    if i < chars.count, chars[i] == "&" { i += 1 }
    guard i < chars.count, chars[i] == "<" || chars[i] == ">" else { return 0 }
    while i < chars.count, chars[i] == "<" || chars[i] == ">" { i += 1 }
    if i < chars.count, chars[i] == "&" || chars[i] == "|" { i += 1 }
    return i >= chars.count ? 2 : 1
}

private enum LauncherOption {
    case consume(Int)
    case split(payload: String, consumed: Int)
}

private let shortValuedOptions: [String: Set<Character>] = [
    "sudo": ["u", "g", "C", "D", "h", "p", "r", "t", "U", "T"],
    "env": ["u", "C", "P", "a"],
    "nice": ["n"],
    "doas": ["u", "C"],
    "timeout": ["s", "k"],
    "exec": ["a"],
]

private let longValuedOptions: [String: [String]] = [
    "sudo": ["user", "group", "host", "prompt", "chdir", "close-from", "role", "type", "other-user"],
    "env": ["unset", "chdir", "argv0"],
    "timeout": ["signal", "kill-after"],
]

/// Parses one launcher option word (already unescaped): short clusters like
/// `-iS` and `-nu`, long options with unambiguous-prefix abbreviations.
private func launcherOption(_ launcher: String, _ word: String, next: String?) -> LauncherOption {
    let nextCount = next == nil ? 1 : 2
    if word.hasPrefix("--") {
        let body = word.dropFirst(2)
        let name = String(body.prefix { $0 != "=" })
        let value = body.firstIndex(of: "=").map { String(body[body.index(after: $0)...]) }
        if launcher == "env", "split-string".hasPrefix(name) {
            if let value { return .split(payload: value, consumed: 1) }
            return .split(payload: next ?? "", consumed: nextCount)
        }
        if value == nil, longValuedOptions[launcher, default: []].contains(where: { $0.hasPrefix(name) }) {
            return .consume(nextCount)
        }
        return .consume(1)
    }
    let chars = Array(word.dropFirst())
    let valued = shortValuedOptions[launcher] ?? []
    for (offset, char) in chars.enumerated() {
        // The remainder is only built where it is used: clusters can be huge.
        if launcher == "env", char == "S" {
            if offset + 1 < chars.count { return .split(payload: String(chars[(offset + 1)...]), consumed: 1) }
            return .split(payload: next ?? "", consumed: nextCount)
        }
        if valued.contains(char) {
            return .consume(offset + 1 < chars.count ? 1 : nextCount)
        }
    }
    return .consume(1)
}

/// Option grammar of a transparent exec wrapper: `wrapper [options]
/// [operands] command...`. Every one stops option parsing at its first
/// non-option word (getopt `+`), so the command never precedes an option.
struct ExecWrapperGrammar {
    /// Short options without a value.
    var flags: Set<Character> = []
    /// Short options whose value is attached or the next word.
    var valued: Set<Character> = []
    /// Short options whose optional value can only be attached (`-n1024`).
    var optional: Set<Character> = []
    var longFlags: [String] = []
    var longValued: [String] = []
    /// Long options whose optional value can only follow `=`.
    var longOptional: [String] = []
    /// Every invocation is judged unmodelled (options can swap the
    /// environment, cwd, root or run the command through a shell).
    var opaque = false
    /// Operands before the command (`taskset MASK`, `flock FILE`).
    var operands = 0
    /// `chrt [priority] command`: a leading integer is the priority.
    var numericOperand = false
    /// `flock FILE -c CMD` / `--command CMD` runs CMD via `sh -c`.
    var shellCommandAfterOperands = false
}

/// Wrappers that exec their command operand with altered scheduling,
/// buffering, session, locking or limits. Distinct from `plainLaunchers`:
/// their options are parsed by grammar, and an unmodelled one fails closed.
let execWrappers: [String: ExecWrapperGrammar] = [
    "setsid": ExecWrapperGrammar(flags: ["c", "f", "w", "h", "V"], longFlags: ["ctty", "fork", "wait", "help", "version"]),
    "stdbuf": ExecWrapperGrammar(
        flags: [], valued: ["i", "o", "e"], longFlags: ["help", "version"], longValued: ["input", "output", "error"]),
    "ionice": ExecWrapperGrammar(
        flags: ["t", "h", "V"], valued: ["c", "n", "p", "P", "u"],
        longFlags: ["ignore", "help", "version"], longValued: ["class", "classdata", "pid", "pgid", "uid"]),
    "chrt": ExecWrapperGrammar(
        flags: ["a", "b", "d", "e", "f", "i", "o", "r", "R", "m", "p", "v", "h", "V"], valued: ["T", "P", "D"],
        longFlags: [
            "all-tasks", "batch", "deadline", "ext", "fifo", "idle", "other", "rr", "reset-on-fork", "max", "pid",
            "verbose", "help", "version",
        ],
        longValued: ["sched-runtime", "sched-period", "sched-deadline"], numericOperand: true),
    "taskset": ExecWrapperGrammar(
        flags: ["a", "c", "p", "h", "V"], longFlags: ["all-tasks", "cpu-list", "pid", "help", "version"], operands: 1),
    "flock": ExecWrapperGrammar(
        flags: ["s", "x", "e", "u", "n", "o", "F", "h", "V"], valued: ["w", "E"],
        longFlags: ["shared", "exclusive", "unlock", "nonblock", "nb", "close", "no-fork", "verbose", "help", "version"],
        longValued: ["wait", "timeout", "conflict-exit-code"], operands: 1, shellCommandAfterOperands: true),
    "unbuffer": ExecWrapperGrammar(flags: ["p"]),
    "caffeinate": ExecWrapperGrammar(flags: ["d", "i", "m", "s", "u"], valued: ["t", "w"]),
    "nocache": ExecWrapperGrammar(valued: ["n"]),
    "numactl": ExecWrapperGrammar(
        flags: ["a", "b", "l", "s", "H"], valued: ["i", "m", "N", "C", "p", "P", "w", "S"],
        longFlags: ["all", "balancing", "localalloc", "show", "hardware", "huge", "strict", "touch"],
        longValued: [
            "interleave", "weighted-interleave", "membind", "cpunodebind", "physcpubind", "preferred", "preferred-many",
        ]),
    "prlimit": ExecWrapperGrammar(
        flags: ["h", "V"], valued: ["p", "o"],
        optional: ["c", "d", "e", "f", "i", "l", "m", "n", "q", "r", "s", "t", "u", "v", "x", "y"],
        longFlags: ["noheadings", "raw", "verbose", "help", "version"], longValued: ["pid", "output"],
        longOptional: [
            "core", "data", "nice", "fsize", "sigpending", "memlock", "rss", "nofile", "msgqueue", "rtprio", "stack",
            "cpu", "nproc", "as", "locks", "rttime",
        ]),
    // `-e DIR` (envdir), `-/ ROOT` and `-C DIR` change what the command
    // sees and are left unmodelled: they fail closed.
    "chpst": ExecWrapperGrammar(
        flags: ["v", "P", "0", "1", "2"],
        valued: ["u", "U", "b", "n", "l", "L", "m", "d", "o", "p", "f", "c", "r", "t"]),
    "firejail": ExecWrapperGrammar(opaque: true),
]

/// `rv run [--secret NAME]… [--all] [--] CMD`.
private let rvRun = ExecWrapperGrammar(
    flags: ["h"], longFlags: ["all", "help", "plain", "no-color"], longValued: ["secret"])

/// Where the command `rv run [option]… [--] CMD` starts, when `words[head]`
/// is rv and its verb is `run`; nil for any other command. `rv run` starts
/// CMD on this machine, in no box, so CMD is judged as if typed alone.
func rvRunCommand(_ words: [String], head: Int = 0) -> WrapperSkip? {
    guard head < words.count, rvProgramNames.contains(decodedCommandName(words[head])),
          let verb = words[(head + 1)...].firstIndex(where: { isRedirectWord($0) == false && $0.hasPrefix("-") == false }),
          foldedWord(words[verb]) == "run"
    else { return nil }
    return skipWrapper(rvRun, words, from: verb + 1)
}

enum WrapperSkip: Equatable {
    /// The real command starts at this index (may be past the end).
    case command(at: Int)
    /// A command string run through `sh -c`.
    case shell(payload: String)
    /// The option at this index is not modelled.
    case unknown(at: Int)
}

/// Skips a wrapper's options and leading operands in `words` from `start`.
/// Redirect words are not argv (the shell removes them), so they never fill
/// an option value or operand slot. A word that may expand to several words
/// (`$X`, a backtick, a glob or brace) in an option, value or operand slot
/// is unknown: it may word-split into the command.
func skipWrapper(_ grammar: ExecWrapperGrammar, _ words: [String], from start: Int) -> WrapperSkip {
    if grammar.opaque { return .unknown(at: start - 1) }
    var index = start
    /// The next argv word at or after `index`, skipping redirects.
    func nextArg() -> Int? {
        while index < words.count, isRedirectWord(words[index]) { index += 1 }
        return index < words.count ? index : nil
    }
    while let at = nextArg() {
        let word = unescapeBackslashPairs(words[at])
        guard word.hasPrefix("-"), word != "-" else { break }
        if isUnmodelledWrapperWord(word) { return .unknown(at: at) }
        index += 1
        if word == "--" { break }
        guard let values = wrapperOptionValues(grammar, word) else { return .unknown(at: at) }
        if values > 0, let value = nextArg() {
            if isUnmodelledWrapperWord(words[value]) { return .unknown(at: value) }
            index += 1
        }
    }
    var operands = grammar.operands
    if grammar.numericOperand, let at = nextArg(), isPriorityWord(unescapeBackslashPairs(words[at])) {
        operands += 1
    }
    while operands > 0, let at = nextArg() {
        if isUnmodelledWrapperWord(words[at]) { return .unknown(at: at) }
        index += 1
        operands -= 1
    }
    if grammar.shellCommandAfterOperands, let at = nextArg() {
        let word = unescapeBackslashPairs(words[at])
        if word == "-c" || word == "--command" {
            index += 1
            return .shell(payload: nextArg().map { words[$0] } ?? "")
        }
    }
    _ = nextArg()
    return .command(at: index)
}

private func isUnmodelledWrapperWord(_ word: String) -> Bool {
    word.contains(where: { "$`*?[{".contains($0) })
}

/// `chrt`'s priority as strtoimax reads it: leading blanks, a sign, digits.
private func isPriorityWord(_ word: String) -> Bool {
    var rest = Substring(word).drop(while: { $0.isWhitespace })
    if rest.first == "+" || rest.first == "-" { rest = rest.dropFirst() }
    return rest.isEmpty == false && rest.allSatisfy { $0.isASCII && $0.isNumber }
}

/// Separate value words one option takes (0 or 1), or nil when the grammar
/// does not model it (unknown letter, unknown or ambiguous long name).
private func wrapperOptionValues(_ grammar: ExecWrapperGrammar, _ word: String) -> Int? {
    if word.hasPrefix("--") {
        let body = word.dropFirst(2)
        let name = String(body.prefix { $0 != "=" })
        let attached = body.contains("=")
        let names = grammar.longFlags + grammar.longValued + grammar.longOptional
        // getopt_long: an exact name wins, else a unique prefix.
        let matches = names.contains(name) ? [name] : names.filter { $0.hasPrefix(name) }
        guard name.isEmpty == false, matches.count == 1, let match = matches.first else { return nil }
        return grammar.longValued.contains(match) && attached == false ? 1 : 0
    }
    let chars = Array(word.dropFirst())
    for (offset, char) in chars.enumerated() {
        if grammar.flags.contains(char) { continue }
        if grammar.optional.contains(char) { return 0 }
        if grammar.valued.contains(char) { return offset + 1 < chars.count ? 0 : 1 }
        return nil
    }
    return 0
}

/// Unescaped word (`\-S` -> `-S`) for flag and verb matching.
func foldedWord(_ word: String) -> String {
    unescapeBackslashPairs(word).folding(options: .caseInsensitive, locale: nil)
}

/// The tokenizer emits `$'...'` as `$` plus the raw, undecoded inner text.
/// The shell decodes the escapes, so `$'\x72v'` runs `rv`.
extension String {
    var ansiCDecodedIfMarked: String {
        guard hasPrefix("$"), hasPrefix("$(") == false, hasPrefix("${") == false else { return self }
        return decodingAnsiCEscapes(String(dropFirst()))
    }
}

private func payloadVariants(_ word: String) -> [String] {
    distinctInOrder([word, word.ansiCDecodedIfMarked, unescapeBackslashPairs(word)])
}

/// `variants` without repeats, each where first given (as written, then
/// decoded): the commands they launch come out in the same order in every
/// process, not in a hash seed's.
private func distinctInOrder(_ variants: [String]) -> [String] {
    var out: [String] = []
    for variant in variants where out.contains(variant) == false { out.append(variant) }
    return out
}

private func decodedCommandName(_ word: String) -> String {
    commandName(word.ansiCDecodedIfMarked)
}

func decodingAnsiCEscapes(_ text: String) -> String {
    let chars = Array(text.unicodeScalars)
    var out = String.UnicodeScalarView()
    var i = 0
    func digits(_ limit: Int, radix: Int) -> UInt32? {
        var value: UInt32 = 0
        var count = 0
        while count < limit, i < chars.count, let digit = Character(chars[i]).hexDigitValue, digit < radix {
            value = value * UInt32(radix) + UInt32(digit)
            i += 1
            count += 1
        }
        return count == 0 ? nil : value
    }
    while i < chars.count {
        let c = chars[i]
        guard c == "\\", i + 1 < chars.count else {
            out.append(c)
            i += 1
            continue
        }
        let n = chars[i + 1]
        i += 2
        switch n {
        case "n": out.append("\n")
        case "t": out.append("\t")
        case "r": out.append("\r")
        case "a": out.append("\u{07}")
        case "b": out.append("\u{08}")
        case "e", "E": out.append("\u{1B}")
        case "f": out.append("\u{0C}")
        case "v": out.append("\u{0B}")
        case "x":
            if let v = digits(2, radix: 16), let scalar = Unicode.Scalar(v) { out.append(scalar) }
        case "u":
            if let v = digits(4, radix: 16), let scalar = Unicode.Scalar(v) { out.append(scalar) }
        case "U":
            if let v = digits(8, radix: 16), let scalar = Unicode.Scalar(v) { out.append(scalar) }
        case "0"..."7":
            i -= 1
            if let v = digits(3, radix: 8), let scalar = Unicode.Scalar(v) { out.append(scalar) }
        default: out.append(n)
        }
    }
    return String(out)
}

/// A command word as a case-insensitive filesystem resolves it: basename,
/// backslash-unescaped, then Unicode case-folded the way APFS folds
/// (`BASH`, `r\v`, `baſh`, `ﬁsh`). `lowercased()` alone misses `ſ`/`ﬁ`.
func commandName(_ word: String) -> String {
    unescapeBackslashPairs(basename(word)).folding(options: .caseInsensitive, locale: nil)
}

let shellNames: Set<String> = [
    "sh", "bash", "zsh", "dash", "ksh", "mksh", "ash", "fish", "csh", "tcsh",
    "ksh93", "rbash", "yash", "pwsh", "nu", "xonsh",
]

/// Any short-option cluster containing `c` (`-c`, `-lc`, `-ce`, `-cex`)
/// takes the next non-option word as the command string; pwsh/nu spell it
/// `-c`/`-Command`.
private func isShellCommandFlag(_ word: String, shell: String) -> Bool {
    guard word.hasPrefix("-"), word.hasPrefix("--") == false else { return false }
    if word.hasPrefix("-command") { return true }
    return word.dropFirst().contains("c")
}

/// Launchers whose next non-flag word is the real command.
let plainLaunchers: Set<String> = ["command", "exec", "nohup", "time", "builtin", "nice", "doas"]

func isAssignmentWord(_ word: String) -> Bool {
    guard let equals = word.firstIndex(of: "="), equals != word.startIndex else { return false }
    let name = word[..<equals]
    guard let first = name.first, assignmentNameStart.contains(first) else { return false }
    return name.allSatisfy { assignmentNameChars.contains($0) }
}

/// Bounded bash-style brace expansion (`pre{a,b}post`, nested). Nil when the
/// word has no expandable group worth modelling or the expansion exceeds the
/// bound, so the caller fails closed.
func braceExpanded(_ word: String) -> [String]? {
    var results = [word]
    var rounds = 0
    // No word before `target` holds a group, so none is read again.
    var target = 0
    while target < results.count {
        guard let group = expandableGroup(results[target]) else {
            target += 1
            continue
        }
        rounds += 1
        guard rounds <= maxBraceExpansions else { return nil }
        let text = Array(results[target])
        let prefix = String(text[..<group.open])
        let suffix = String(text[(group.close + 1)...])
        results.replaceSubrange(target...target, with: group.alternatives.map { prefix + $0 + suffix })
        if results.count > maxBraceExpansions { return nil }
    }
    return results
}

/// The first `{` (not of a `${`) that closes with a comma at its own depth.
/// One pass: `open` holds the braces still open, each with its commas.
private func expandableGroup(_ word: String) -> (open: Int, close: Int, alternatives: [String])? {
    guard word.utf8.contains(UInt8(ascii: "{")) else { return nil }
    let chars = Array(word)
    var open: [(at: Int, commas: [Int])] = []
    var found: (at: Int, commas: [Int], close: Int)?
    for (index, char) in chars.enumerated() {
        if char == "{" {
            open.append((index, []))
        } else if char == ",", open.isEmpty == false {
            open[open.count - 1].commas.append(index)
        } else if char == "}", let group = open.popLast() {
            if group.commas.isEmpty == false, group.at == 0 || chars[group.at - 1] != "$",
                found.map({ group.at < $0.at }) ?? true
            {
                found = (group.at, group.commas, index)
            }
            if open.isEmpty, found != nil { break }
        }
    }
    guard let found else { return nil }
    var alternatives: [String] = []
    var start = found.at + 1
    for comma in found.commas + [found.close] {
        alternatives.append(String(chars[start..<comma]))
        start = comma + 1
    }
    return (found.at, found.close, alternatives)
}
