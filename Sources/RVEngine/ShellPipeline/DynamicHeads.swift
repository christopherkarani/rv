import Foundation
import RVDomain

/// A command whose name is not written out (`$EDITOR notes.md`,
/// `$(which python3) -m pytest`, `"$(npm bin)/eslint" src`), read as the
/// programs it could be.
///
/// The filesystem reader fails closed on a dynamic head (an outside
/// write it cannot name), which stopped every such line, `$EDITOR
/// notes.md` included. That stop is lifted only for a head whose program
/// is known (`HeadKind`): one the line names (`$(which python3)`, a
/// quoted path ending in a name) is read as that name; one the person's
/// own environment names (`$EDITOR`, `${PAGER:-less}`, `$SHELL`) is read
/// once with a neutral name, once as its default, and once as each
/// program whose rules reach most stops (`rm`, `git`, `find`, `dd`,
/// `xargs`, a shell, `eval`, `cd`); `$SHELL` is a shell, so it is read as
/// one in full. Every dynamic head is also read as empty, as bash runs it
/// when the variable is unset or the lookup prints nothing: the rest of
/// the line is then the command. With more than one head, every mix of
/// named and empty is read. The line stops when any reading stops, so
/// `$EDITOR -rf ~` (read as `rm -rf ~`) and `$(which nosuch) cp a /etc/x`
/// still stop. Where no reading is sure to be what the shell runs the stop
/// stays: a head nothing names (`$X`, `$(echo eval)`, an unquoted
/// `$D/eslint`, which may split into another command), one that names a
/// shell builtin (`shellBuiltins`), more heads than `maxLiftedHeads`, a
/// lookup beside a personal head, and any head on a line that defines a
/// function, which may stand in for `which` or the program.
///
/// On a line that already allows, every reading only tightens: any head
/// is read as each program, with `${IFS}` as the blank it splits on, and
/// with each `$name` a plain assignment earlier on the line set read as
/// its value, so `$X -rf .` and `mt0=rm; $mt0 -rf ~` stop.
extension ShellPipeline {
    /// The programs a dynamic head is read as when the line may not fit
    /// them (`git notes.md`): only their rules count. `rm --` deletes every
    /// operand, flags and all (`$X -s 0 /etc/passwd`); `cd` moves the
    /// commands after it. rv itself is not here: its own guards already
    /// read any dynamic head as rv.
    static let dynamicHeadReadings = ["rm", "rm --", "git", "find", "dd", "xargs", "bash", "cd"]

    /// The programs a dynamic head is read as and judged in full: the
    /// empty name drops the head, so the rest runs as the command (as bash
    /// does for an unset variable, and as under `sudo`, `env` or `nohup`),
    /// an unknown git alias included; `eval` runs a quoted operand as a
    /// script.
    static let exactHeadReadings = ["", "eval"]

    /// A name no rule or reader knows: the line with its heads named but
    /// nothing about them.
    static let neutralHead = "unnamed-program"

    /// Variables that hold the person's own choice of program, set in their
    /// environment, not by the agent's line.
    static let personalPrograms: Set<String> = [
        "EDITOR", "VISUAL", "PAGER", "MANPAGER", "GIT_EDITOR", "GIT_PAGER", "SHELL",
    ]

    /// Builtins that act on the shell itself. `$(which cd)` is a program
    /// file on macOS (`/usr/bin/cd`, which moves nothing) and the builtin's
    /// name from `command -v`, so no one reading of such a head is sure.
    static let shellBuiltins: Set<String> = [
        "cd", "pushd", "popd", "dirs", "chdir", "eval", "source", ".", "exec", "command", "builtin", "alias",
        "unalias", "export", "declare", "typeset", "readonly", "local", "unset", "read", "set", "enable", "hash",
        "trap",
    ]

    /// Most dynamic heads on one line whose stop may be lifted: each may
    /// be named or empty, and every mix is judged.
    static let maxLiftedHeads = 3

    /// What is known about the program a head runs.
    enum HeadKind: Equatable {
        /// The line names it: `$(which python3)`, `"$(npm bin)/eslint"`.
        case named(String)
        /// The person's environment names it (`personalPrograms`), with the
        /// default the line gives when it is unset (`${PAGER:-less}`).
        case personal(default: String?)
        /// `$SHELL`: the person's shell, with the line's default.
        case shell(default: String?)
        /// Nothing names it.
        case unknown
    }

    struct HeadReadings {
        /// The line with every named head read as its name and every
        /// other dynamic head named `neutralHead`.
        var neutral: String
        /// The line with every named head read as its name and any other
        /// dynamic head as written.
        var named: String
        /// The line once for each of `dynamicHeadReadings`, named heads
        /// kept as their names.
        var programs: [(program: String, text: String)]
        /// The line with each mix of its dynamic heads dropped (past
        /// `maxLiftedHeads`, all of them and each alone), and with each
        /// head the line does not name read as `eval` (`exactHeadReadings`).
        var emptied: [String]
        /// The line with each personal head's default in its place.
        var defaults: String?
        /// The line with `$SHELL` read as a shell.
        var shell: String?
        /// The line with each unquoted `${IFS}` / `$IFS` read as a blank.
        var splitOnIFS: String?
        /// The line (split on IFS first) with each word that is one
        /// `$name` set by a plain assignment earlier on the line read as
        /// that value.
        var assigned: String?
        /// True when one of these readings is what the shell runs: only
        /// then may the filesystem reader's unnamed-head stop be lifted.
        var liftable: Bool
        /// The shells may split the line differently than the parse
        /// (`ShellSyntax.ParseResult.ambiguous`): no reading is sure to be
        /// what runs.
        var ambiguous = false

        /// Readings judged in full: what bash runs given a name the line
        /// or the person chose, the default IFS and the line's own
        /// assignments.
        var exact: [String] { emptied + [defaults, shell, splitOnIFS, assigned].compactMap { $0 } }
    }

    /// Nil when nothing in `command` names its program dynamically and no
    /// unquoted `IFS` expansion splits a word.
    static func headReadings(of command: String) -> HeadReadings? {
        let mayHold = command.contains("$") || command.contains("`") || command.contains("*")
            || command.contains("?") || command.contains("[")
        guard mayHold else { return nil }
        let parse = ShellSyntax.parse(command)
        let utf8 = Array(command.utf8)
        let written = parse.script.simpleCommands
        let simples = written.map(behindLaunchers)
        // `uv run $X`: `$X` is the head, as in `$X` alone.
        let launched = zip(written, simples).filter { $0.words.count > $1.words.count }.compactMap(\.1.head)
            .filter { $0.isDynamic && $0.dynamicPathBasename == nil }
        let sites = parse.unresolved.filter { $0.site == .dynamicHead }.map(\.span.utf8) + launched.map(\.span.utf8)
        // Only the first command at the top of the line runs before
        // anything else on it: not one in a function or loop body.
        var first: Range<Int>?
        if case .simple(let simple)? = parse.script.topLevelCommands.first { first = behindLaunchers(simple).head?.span.utf8 }
        var named: [(Range<Int>, String)] = []
        var liftable = definesFunction(utf8) == false && rebindsNames(utf8) == false
        var splits = false
        for simple in simples {
            if let head = simple.head, sites.contains(head.span.utf8) == false,
               let name = head.dynamicPathBasename, startsAtHome(head) == false
            {
                named.append((head.span.utf8, ShellSyntax.quoted(name)))
                // Unquoted, `$D/eslint` may split into another command.
                liftable = liftable && quotesEveryExpansion(head) && shellBuiltins.contains(name) == false
                    && isWrittenAt(head, in: utf8)
            }
            splits = splits || (simple.words + simple.assignments.map(\.value)).contains { splitsOnIFS($0.parts) }
        }
        var dynamic: [(span: Range<Int>, kind: HeadKind)] = []
        for site in sites {
            let simple = simples.first { $0.head?.span.utf8 == site }
            let kind = simple.map { headKind($0, firstOnLine: site == first, in: utf8) } ?? .unknown
            liftable = liftable && kind != .unknown && simple?.head.map { isWrittenAt($0, in: utf8) } == true
            dynamic.append((site, kind))
        }
        let lookups = dynamic.count { if case .named = $0.kind { true } else { false } }
        // A personal head beside a lookup: too many mixes to judge.
        liftable = liftable && dynamic.count <= maxLiftedHeads && (lookups == 0 || lookups == dynamic.count)
        let ifs = splits ? readingIFSAsBlank(command) : nil
        // On the split line, so `"${v}"${IFS}f` reads as two words first.
        let assigned = assignedReading(of: ifs ?? command)
        guard dynamic.isEmpty == false || named.isEmpty == false || ifs != nil || assigned != nil else { return nil }
        /// The line with each head named or `other`, those in `empty` dropped.
        func spliced(empty: Set<Int> = [], _ other: (HeadKind) -> String?) -> String {
            splicing(utf8, named + dynamic.enumerated().compactMap { index, site in
                if empty.contains(index) { return (site.span, "") }
                if case .named(let name) = site.kind { return (site.span, ShellSyntax.quoted(name)) }
                return other(site.kind).map { (site.span, $0) }
            })
        }
        let holdsHead = dynamic.isEmpty == false || named.isEmpty == false
        let unnamed = lookups < dynamic.count
        var emptied = emptyMixes(dynamic.count).map { spliced(empty: $0) { _ in neutralHead } }
        if unnamed { emptied.append(spliced { _ in "eval" }) }
        func defaulted(_ shell: String?) -> String? {
            var found = false
            let text = spliced { kind in
                switch kind {
                case .shell where shell != nil:
                    found = true
                    return shell
                case .personal(let value), .shell(let value):
                    guard shell == nil, let value, value.isEmpty == false else { return neutralHead }
                    found = true
                    return ShellSyntax.quoted(value)
                case .named, .unknown:
                    return neutralHead
                }
            }
            return found ? text : nil
        }
        return HeadReadings(
            neutral: holdsHead ? spliced { _ in neutralHead } : command,
            named: holdsHead ? spliced { _ in nil } : command,
            programs: unnamed ? dynamicHeadReadings.map { program in (program, spliced { _ in program }) } : [],
            emptied: emptied, defaults: defaulted(nil), shell: defaulted("bash"), splitOnIFS: ifs,
            assigned: assigned, liftable: liftable && holdsHead, ambiguous: parse.ambiguous)
    }

    /// `simple` with the launchers before its command off (`uv run $X -f`
    /// reads as `$X -f`), as far as rv can tell where that command starts.
    private static func behindLaunchers(_ simple: ShellSyntax.SimpleCommand) -> ShellSyntax.SimpleCommand {
        var inner = simple
        // A word rv cannot read stands for any: `$` is never an option's
        // value or an operand to `skipWrapper`.
        var words = simple.words.map { $0.staticText ?? "$" }
        for _ in 0..<UnwrapBudget.default.maxDepth {
            guard let head = words.first else { break }
            let grammar = execWrappers[decodedCommandName(head)] ?? peelOnlyWrappers[decodedCommandName(head)]
            guard case .command(let at)? = grammar.map({ skipWrapper($0, words, from: 1) }) ?? verbLauncherCommand(words),
                  at < words.count
            else { break }
            words.removeFirst(at)
            inner.words.removeFirst(at)
        }
        return inner
    }

    /// Which of `count` heads to drop, per reading: every mix, or past
    /// `maxLiftedHeads` all of them and each alone.
    private static func emptyMixes(_ count: Int) -> [Set<Int>] {
        guard count > 0 else { return [] }
        guard count <= maxLiftedHeads else { return [Set(0..<count)] + (0..<count).map { [$0] } }
        return (1..<(1 << count)).map { mask in Set((0..<count).filter { mask & (1 << $0) != 0 }) }
    }

    /// Whether `word`'s span holds the word itself. Inside a backtick body
    /// with escapes a span covers the whole body, so a splice there would
    /// drop text the shell runs.
    private static func isWrittenAt(_ word: ShellSyntax.Word, in utf8: [UInt8]) -> Bool {
        let span = word.span.utf8
        guard span.lowerBound < span.upperBound, span.upperBound <= utf8.count else { return false }
        let alone = ShellSyntax.parse(String(decoding: utf8[span], as: UTF8.self)).script.simpleCommands.first
        guard let alone, alone.words.count == 1 else { return false }
        return rendered(alone.words[0]) == rendered(word)
    }

    private static func rendered(_ word: ShellSyntax.Word) -> String {
        let command = ShellSyntax.Command.simple(ShellSyntax.SimpleCommand(words: [word], span: word.span))
        return ShellSyntax.render(ShellSyntax.Script(lists: [
            ShellSyntax.AndOrList(first: ShellSyntax.Pipeline(commands: [command])),
        ]))
    }

    /// What names the program `simple`'s dynamic head runs. A personal
    /// variable counts only on the line's first command and only when the
    /// line never mentions its name elsewhere, where an `export`, a
    /// `read`, a loop or a sourced file could set it.
    private static func headKind(_ simple: ShellSyntax.SimpleCommand, firstOnLine: Bool, in utf8: [UInt8]) -> HeadKind {
        guard let head = simple.head else { return .unknown }
        var parts = head.parts
        if parts.count == 1, case .doubleQuoted(let inner) = parts[0] { parts = inner }
        guard parts.count == 1 else { return .unknown }
        switch parts[0] {
        case .commandSubstitution(let script, _):
            guard let name = lookedUpProgram(script), shellBuiltins.contains(name) == false else { return .unknown }
            return .named(name)
        case .parameter(let parameter):
            guard firstOnLine, personalPrograms.contains(parameter.name), parameter.expansions.isEmpty else {
                return .unknown
            }
            var rest = utf8
            rest.replaceSubrange(head.span.utf8, with: [])
            // As bash reads it once quotes are removed: `ED\ITOR=…`.
            rest.removeAll { $0 == UInt8(ascii: "\\") || $0 == UInt8(ascii: "\"") || $0 == UInt8(ascii: "'") }
            guard mentions(parameter.name, in: rest) == false else { return .unknown }
            func kind(_ value: String?) -> HeadKind {
                parameter.name == "SHELL" ? .shell(default: value) : .personal(default: value)
            }
            switch parameter.op {
            case nil:
                return kind(nil)
            case ":-"?, "-"?:
                let value = ShellSyntax.Word(parts: parameter.operand, span: head.span).staticText
                guard let value, isProgramName(value), shellBuiltins.contains(value) == false else { return .unknown }
                return kind(value)
            default:
                return .unknown
            }
        default:
            return .unknown
        }
    }

    /// `which NAME` or `command -v NAME` alone, its output not redirected:
    /// the program is NAME (or nothing, read as `exactHeadReadings`' empty
    /// name).
    private static func lookedUpProgram(_ script: ShellSyntax.Script) -> String? {
        let simples = script.simpleCommands
        guard simples.count == 1, simples[0].assignments.isEmpty, simples[0].redirects.isEmpty else { return nil }
        let words = simples[0].words.map(\.staticText)
        switch words.count {
        case 2 where words[0] == "which":
            return words[1].flatMap { isProgramName($0) ? $0 : nil }
        case 3 where words[0] == "command" && words[1] == "-v":
            return words[2].flatMap { isProgramName($0) ? $0 : nil }
        default:
            return nil
        }
    }

    /// A bare program name: no slash, blank, quote or glob.
    private static func isProgramName(_ text: String) -> Bool {
        text.isEmpty == false && text.first != "-"
            && text.allSatisfy { $0.isLetter || $0.isNumber || "._+-".contains($0) }
    }

    /// Whether `name` appears in `utf8` as a whole identifier.
    private static func mentions(_ name: String, in utf8: [UInt8], notBeside: Set<UInt8> = []) -> Bool {
        let needle = Array(name.utf8)
        guard utf8.count >= needle.count else { return false }
        func isIdentifier(_ byte: UInt8) -> Bool {
            byte == UInt8(ascii: "_") || (byte >= 48 && byte <= 57) || (byte | 0x20 >= 97 && byte | 0x20 <= 122)
        }
        for start in 0...(utf8.count - needle.count) where Array(utf8[start..<start + needle.count]) == needle {
            let before = start == 0 ? nil : utf8[start - 1]
            let after = start + needle.count < utf8.count ? utf8[start + needle.count] : nil
            if [before, after].allSatisfy({ $0.map { isIdentifier($0) || notBeside.contains($0) } != true }) { return true }
        }
        return false
    }

    /// Whether the line may define a function (`f() {`, `f ( )`,
    /// `function f`), read on the raw text so quoting cannot hide one.
    private static func definesFunction(_ utf8: [UInt8]) -> Bool {
        if mentions("function", in: utf8) { return true }
        for (index, byte) in utf8.enumerated() where byte == UInt8(ascii: "(") {
            var next = index + 1
            while next < utf8.count, utf8[next] == UInt8(ascii: " ") || utf8[next] == UInt8(ascii: "\t") { next += 1 }
            if next < utf8.count, utf8[next] == UInt8(ascii: ")") { return true }
        }
        return false
    }

    /// Whether the line may make a name (`which` too) run something else:
    /// an alias, a zsh function or alias table, `autoload`, `enable -f`,
    /// `hash -p`. A file so called (`src/functions/a.ts`) is no such word.
    private static func rebindsNames(_ utf8: [UInt8]) -> Bool {
        let inPath = Set(".-/".utf8)
        return ["alias", "aliases", "galiases", "saliases", "BASH_ALIASES", "BASH_CMDS", "functions", "commands",
                "autoload", "enable", "hash"].contains { mentions($0, in: utf8, notBeside: inPath) }
    }

    /// Every expansion in `word` sits inside double quotes, so bash does
    /// not split the word.
    private static func quotesEveryExpansion(_ word: ShellSyntax.Word) -> Bool {
        word.parts.allSatisfy { part in
            if case .doubleQuoted = part { return true }
            return part.isDynamic == false
        }
    }

    private static func splicing(_ utf8: [UInt8], _ edits: [(Range<Int>, String)]) -> String {
        var out: [UInt8] = []
        var cursor = 0
        for (range, text) in edits.sorted(by: { $0.0.lowerBound < $1.0.lowerBound })
        where range.lowerBound >= cursor && range.upperBound <= utf8.count {
            out += utf8[cursor..<range.lowerBound]
            out += Array(text.utf8)
            cursor = range.upperBound
        }
        out += utf8[cursor...]
        return String(decoding: out, as: UTF8.self)
    }

    /// `command` with each word that is one `$name` read as the value the
    /// latest plain assignment before it set, or nil when none is. A
    /// reading only adds stops, so an assignment in a subshell or a loop
    /// counts too.
    private static func assignedReading(of command: String) -> String? {
        guard command.contains("=") else { return nil }
        let parse = ShellSyntax.parse(command)
        let values = assignedValues(parse.script)
        guard values.isEmpty == false else { return nil }
        var edits: [(Range<Int>, String)] = []
        for simple in parse.script.simpleCommands {
            for word in simple.words {
                guard let name = soleParameter(word),
                      let set = values.last(where: { $0.name == name && $0.after <= word.span.utf8.lowerBound })
                else { continue }
                edits.append((word.span.utf8, set.value))
            }
        }
        return edits.isEmpty ? nil : splicing(Array(command.utf8), edits)
    }

    /// Each name a command of plain assignments alone (`mt0=rm; …`) sets
    /// to a value with no blank, quote or glob, with where the assignment
    /// ends, in order.
    private static func assignedValues(_ script: ShellSyntax.Script) -> [(name: String, value: String, after: Int)] {
        var values: [(name: String, value: String, after: Int)] = []
        for simple in script.simpleCommands where simple.words.isEmpty {
            for assignment in simple.assignments where assignment.appends == false && assignment.array == nil {
                guard let value = assignment.value.staticText, value.isEmpty == false,
                      value.allSatisfy({ $0.isLetter || $0.isNumber || "_./:=+@%,-".contains($0) })
                else { continue }
                values.append((assignment.name, value, assignment.span.utf8.upperBound))
            }
        }
        return values.sorted { $0.after < $1.after }
    }

    /// `$name`, `${name}`, `"$name"` or `"${name}"` and nothing else.
    private static func soleParameter(_ word: ShellSyntax.Word) -> String? {
        var parts = word.parts
        if parts.count == 1, case .doubleQuoted(let inner) = parts[0] { parts = inner }
        guard parts.count == 1, case .parameter(let parameter) = parts[0], parameter.op == nil,
              parameter.expansions.isEmpty
        else { return nil }
        return parameter.name
    }

    /// `~/bin/tool` and `$HOME/bin/tool` name their program: the readers
    /// expand them as written.
    private static func startsAtHome(_ word: ShellSyntax.Word) -> Bool {
        switch word.parts.first {
        case .tilde?: true
        case .parameter(let parameter)?: parameter.name == "HOME"
        default: false
        }
    }

    /// An unquoted `$IFS` splits the word there.
    private static func splitsOnIFS(_ parts: [ShellSyntax.WordPart]) -> Bool {
        parts.contains { part in
            if case .parameter(let parameter) = part {
                return parameter.name == "IFS" && parameter.op == nil && parameter.quoted == false
            }
            return false
        }
    }

    /// `${IFS}` and `$IFS` read as one blank, as the default IFS splits.
    private static func readingIFSAsBlank(_ command: String) -> String {
        var out = command.replacingOccurrences(of: "${IFS}", with: " ")
        var result = ""
        var rest = out[...]
        while let range = rest.range(of: "$IFS") {
            result += rest[..<range.lowerBound]
            let after = rest[range.upperBound...]
            if let next = after.first, next == "_" || next.isLetter || next.isNumber {
                result += "$IFS"
            } else {
                result += " "
            }
            rest = after
        }
        out = result + rest
        return out
    }
}

/// What the door's verdict becomes with dynamic heads read as programs
/// (`ShellPipeline.headReadings`), or nil when `written` stands. `judge`
/// judges each reading whole.
///
/// When the written line allows, a reading that stops tightens it. When
/// the written line stops on the filesystem reader's unnamed-head rule
/// (an outside write or an unresolved path), one of the readings is what
/// the shell runs (`HeadReadings.liftable`) and the neutral reading
/// allows, that stop came from the head alone: the readings decide, and
/// allow when none stops. This is the one place such a stop is lifted. Any
/// other stop stands. An allow carries the readings
/// (`EvaluationResult.headReadings`), so a later check of the command text
/// sees the programs too.
///
/// A stop read here is reported on the written line (no `judgedText`): the
/// lean cut rules then see its dynamic heads and never cut a write they
/// cannot name. A reading rv cannot read never hides one that denies, and
/// carries its text for the lean list's scan.
///
/// `markingReading`: told each reading of a line the shells may split
/// another way (`HeadReadings.ambiguous`, a syntax error such as python
/// read as shell, `t=open("$F")`) before it is judged. Dropping a head of
/// such a line makes the next word of its garbage a head, reading after
/// reading (the hidden-command budget spent on one line); its readings are
/// judged in full but their own heads are not read again
/// (`judgingHiddenCommands`).
func judgingDynamicHeads(
    _ written: EvaluationResult,
    command: ShellCommand,
    markingReading: (String) -> Void = { _ in },
    judge: (ShellCommand) -> EvaluationResult
) -> EvaluationResult? {
    guard let readings = ShellPipeline.headReadings(of: command.rawValue) else { return nil }
    func judged(_ text: String) -> EvaluationResult {
        if readings.ambiguous { markingReading(text) }
        var result = judge(ShellCommand(rawValue: text))
        result.judgedText = nil
        result.matchingView = written.matchingView
        return result
    }
    // The git stand-in on a line that is not git's (`git notes.md`) reads
    // as an unknown git alias, which says nothing about the line: only
    // git's rules count. An option rm does not have (`$SHELL -lc x`) says
    // the program is not rm: the `rm --` reading judges the same words as
    // files. Every other reading is judged in full.
    func guessed(_ program: String, _ text: String) -> EvaluationResult {
        let result = judged(text)
        if program == "rm", case .deny(let deny) = result.decision, BuiltinRule(deny.ruleID) == .outOfRepoWrite,
           carriesUnreadableOption(text)
        {
            return EvaluationResult(outcome: .plain, matchingView: written.matchingView)
        }
        guard program == "git", result.decision == .indeterminate(.unresolvedInvocation) else { return result }
        return EvaluationResult(outcome: .plain, matchingView: written.matchingView)
    }
    func stop(_ neutral: String?) -> EvaluationResult? {
        let verdicts = readings.programs.map { ($0.text, guessed($0.program, $0.text)) }
            + (readings.exact + [neutral].compactMap { $0 }).map { ($0, judged($0)) }
        let stops = verdicts.filter { $0.1.decision != .allow }
        let read = stops.filter { isUnread($0.1) == false }
        guard var stop = strongestStop(of: read.isEmpty ? stops : read, judge: { judged($0.rawValue) }) else { return nil }
        stop.judgedText = nil
        stop.headReadings = isUnread(stop) ? stops.map { ShellCommand(rawValue: $0.0) } : []
        return stop
    }
    switch written.decision {
    case .allow:
        if let stop = stop(readings.neutral == command.rawValue ? nil : readings.neutral) { return stop }
        guard readings.named != command.rawValue else { return nil }
        var allowed = written
        allowed.headReadings = [ShellCommand(rawValue: readings.named)]
        return allowed
    case .deny(let deny):
        let headRule = BuiltinRule(deny.ruleID) == .outOfRepoWrite || BuiltinRule(deny.ruleID) == .unresolvedPath
        guard headRule, readings.liftable, readings.neutral != command.rawValue else { return nil }
        var neutral = judged(readings.neutral)
        guard neutral.decision == .allow else { return nil }
        if let stop = stop(nil) { return stop }
        neutral.headReadings = ([readings.named] + readings.exact).map(ShellCommand.init(rawValue:))
            + neutral.headReadings
        return neutral
    case .indeterminate:
        return nil
    }
}
