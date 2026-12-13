import RVDomain

/// A command whose name is not written out (`$EDITOR notes.md`,
/// `$(which python3) -m pytest`, `` `npm bin`/eslint . ``), read as the
/// programs it could be.
///
/// The filesystem reader fails closed on a dynamic head (an outside
/// write it cannot name), which stopped every such line, `$EDITOR
/// notes.md` included. Here the line is read once with each head named
/// after a program whose rules reach most stops (`rm`, `git`, `find`,
/// `dd`, `xargs`, a wrapper that runs the rest, a shell), once with a
/// neutral name, with `${IFS}` read as the blank it splits on, and with
/// each `$name` a plain assignment earlier on the line set read as its
/// value. The line stops when any reading stops, so
/// `$X -rf ~` (read as `rm -rf ~`) and `$X reset --hard` (`git reset
/// --hard`) still stop. Only the reader's own unnamed-head stop is lifted,
/// and only when the neutral reading allows: every other part of the line
/// is judged as before.
extension ShellPipeline {
    /// The programs a dynamic head is read as. `rm --` deletes every
    /// operand, flags and all (`$X -s 0 /etc/passwd`); the empty name drops
    /// the head, so the rest runs as the command, as under `sudo`, `env` or
    /// `nohup`. rv itself is not here: its own guards already read any
    /// dynamic head as rv.
    static let dynamicHeadReadings = ["rm", "rm --", "git", "find", "dd", "", "xargs", "bash"]

    /// A name no rule or reader knows: the line with its heads named but
    /// nothing about them.
    static let neutralHead = "unnamed-program"

    struct HeadReadings {
        /// The line with every dynamic head named `neutralHead` and every
        /// head named by path read as that name.
        var neutral: String
        /// The line once for each of `dynamicHeadReadings`.
        var programs: [String]
        /// The line with each unquoted `${IFS}` / `$IFS` read as a blank.
        var splitOnIFS: String?
        /// The line (split on IFS first) with each word that is one
        /// `$name` set by a plain assignment earlier on the line read as
        /// that value.
        var assigned: String?

        /// What bash runs given the default IFS and the line's own
        /// assignments.
        var exact: [String] { [splitOnIFS, assigned].compactMap { $0 } }
    }

    /// Nil when nothing in `command` names its program dynamically and no
    /// unquoted `IFS` expansion splits a word.
    static func headReadings(of command: String) -> HeadReadings? {
        let mayHold = command.contains("$") || command.contains("`") || command.contains("*")
            || command.contains("?") || command.contains("[")
        guard mayHold else { return nil }
        let parse = ShellSyntax.parse(command)
        let utf8 = Array(command.utf8)
        let dynamic = parse.unresolved.filter { $0.site == .dynamicHead }.map(\.span.utf8)
        var named: [(Range<Int>, String)] = []
        var splits = false
        for simple in parse.script.simpleCommands {
            if let head = simple.head, let name = head.dynamicPathBasename,
               dynamic.contains(head.span.utf8) == false, startsAtHome(head) == false
            {
                named.append((head.span.utf8, ShellSyntax.quoted(name)))
            }
            splits = splits || (simple.words + simple.assignments.map(\.value)).contains { splitsOnIFS($0.parts) }
        }
        let ifs = splits ? readingIFSAsBlank(command) : nil
        // On the split line, so `"${v}"${IFS}f` reads as two words first.
        let assigned = assignedReading(of: ifs ?? command)
        guard dynamic.isEmpty == false || named.isEmpty == false || ifs != nil || assigned != nil else { return nil }
        func spliced(_ name: String) -> String { splicing(utf8, named + dynamic.map { ($0, name) }) }
        let neutral = dynamic.isEmpty && named.isEmpty ? command : spliced(neutralHead)
        let programs = dynamic.isEmpty ? [] : dynamicHeadReadings.map(spliced)
        return HeadReadings(
            neutral: neutral, programs: programs, splitOnIFS: ifs,
            assigned: assigned)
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

/// The door's verdict with dynamic heads read as programs
/// (`ShellPipeline.headReadings`). `door` judges each reading.
///
/// When the written line allows, a reading that stops tightens it. When
/// the written line stops on the filesystem reader's unnamed-head rule
/// (an outside write or an unresolved path) and the neutral reading
/// allows, that stop came from the head alone: the readings decide, and
/// allow when none stops. Any other stop stands.
func judgingDynamicHeads(
    _ written: EvaluationResult,
    command: ShellCommand,
    door: (ShellCommand) -> EvaluationResult
) -> EvaluationResult {
    guard let readings = ShellPipeline.headReadings(of: command.rawValue) else { return written }
    func judged(_ text: String) -> EvaluationResult {
        var result = door(ShellCommand(rawValue: text))
        result.judgedText = result.judgedText ?? ShellCommand(rawValue: text)
        result.matchingView = written.matchingView
        return result
    }
    // A program reading the line does not fit (`git notes.md`, an unknown
    // git subcommand) says nothing about the line: only its rules count.
    func read(_ text: String) -> EvaluationResult {
        let result = judged(text)
        guard result.decision == .indeterminate(.unresolvedInvocation), readings.programs.contains(text) else {
            return result
        }
        return EvaluationResult(outcome: .plain, matchingView: written.matchingView)
    }
    let texts = readings.programs + readings.exact
    switch written.decision {
    case .allow:
        let neutral = readings.neutral == command.rawValue ? nil : readings.neutral
        let all = texts + [neutral].compactMap { $0 }
        let stop = strongestStop(of: all.map { ($0, read($0)) }, judge: { judged($0.rawValue) })
        return stop ?? written
    case .deny(let deny):
        let headRule = BuiltinRule(deny.ruleID) == .outOfRepoWrite || BuiltinRule(deny.ruleID) == .unresolvedPath
        guard headRule, readings.neutral != command.rawValue else { return written }
        let neutral = judged(readings.neutral)
        guard neutral.decision == .allow else { return written }
        var lifted = strongestStop(of: texts.map { ($0, read($0)) }, judge: { judged($0.rawValue) }) ?? neutral
        if lifted.decision == .allow { lifted.judgedText = nil }
        return lifted
    case .indeterminate:
        return written
    }
}
