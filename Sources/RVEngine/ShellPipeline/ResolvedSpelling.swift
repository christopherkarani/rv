import Foundation
import RVDomain

/// The resolved spelling: a second view of a command, scanned only to add
/// denies.
///
/// The matching view is the grant key and must keep its exact bytes, so a
/// word spelled indirectly (`pu\sh`, `pus\` newline `h`, `$'\x70ush'`,
/// `{push,}`) is matched there as written and misses the rule its plain
/// spelling hits. `spellingResolution(of:)` gives the same command with each
/// such static word replaced by its bash reading, re-quoted as the writer
/// quoted it, each `\` + newline between words replaced by a space, quotes
/// and separators other readers lose written plainly (`PlainQuotes`), comments
/// taken out (`commentEdits`), and each plain `eval` replaced by the code it
/// runs (`{ payload` newline `}`).
/// Every other byte stays as written, so the door sees the same text apart
/// from the resolved spellings. The door judges this text too, and a
/// verdict other than allow replaces the written allow (`resolvingSpellings`).
extension ShellPipeline {
    /// What the resolution found.
    public enum SpellingResolution: Equatable, Sendable {
        /// Nothing is spelled indirectly: no second view, no second scan.
        case none
        /// The command with its indirect spellings resolved.
        case text(String)
        /// A word is spelled indirectly but has no reading the splice can
        /// use (more than `maxReadings` brace readings, or a span that does
        /// not read back alone): the door can't see what runs.
        case unreadable
    }

    /// Brace readings one word may expand to before it is unreadable.
    static let maxReadings = 256
    /// Eval payloads resolved inside eval payloads.
    static let maxEvalDepth = 4
    /// Spellings of a spelling; each settles what the one before it showed.
    static let maxSpellings = 16

    /// The command with its indirectly spelled static words resolved:
    /// `.none` when there is nothing to resolve (the common case: no second
    /// view, no second scan), `.unreadable` when a word can't be resolved.
    public static func spellingResolution(of command: String) -> SpellingResolution {
        spellingResolution(of: command, depth: 0)
    }

    static func spellingResolution(of command: String, depth: Int) -> SpellingResolution {
        let utf8 = Array(command.utf8)
        // Cheap gate: every indirect spelling needs one of these bytes, and
        // an eval needs its name.
        // Quotes only hide something inside an expansion, and a separator
        // only in a view that says so.
        let hidesSeparator = viewHidesSeparator(command, utf8)
        guard utf8.contains(where: { "\\${`#".utf8.contains($0) }) || hidesSeparator || command.contains("eval")
        else { return .none }
        let (result, quotes) = ShellSyntax.parseWithQuotes(command)
        // A command that already holds the mark can't use it.
        let marksTildes = command.contains(tildeMark) == false
        guard let commentEdits = commentEdits(utf8, result.script) else { return .unreadable }
        var edits = plainQuoteEdits(utf8, quotes) + commentEdits
        if hidesSeparator { edits += separatorEdits(utf8, result.script) }
        func slice(_ range: Range<Int>) -> String? {
            guard range.lowerBound >= 0, range.upperBound <= utf8.count else { return nil }
            return String(decoding: utf8[range], as: UTF8.self)
        }
        for simple in result.script.simpleCommands {
            if let payload = evalPayload(simple), let first = simple.words.first, let last = simple.words.last {
                if depth >= maxEvalDepth { return .unreadable }
                // `eval` joins its words with spaces and runs the result:
                // judge that code, grouped so it binds as the eval did.
                edits.append((first.span.utf8.lowerBound..<last.span.utf8.upperBound, "{ " + payload + "\n}"))
            }
            let words = simple.words + simple.redirects.compactMap(\.target)
            for word in words where spellsIndirectly(word.parts) {
                guard let readings = spliceReadings(word, marking: marksTildes), readings.isEmpty == false,
                      let source = slice(word.span.utf8),
                      readsAlone(source, as: readings, marking: marksTildes)
                else {
                    // An operand that also globs (`ls ~/Application\ Support/rv*`)
                    // has no static reading: spelled with its globs kept.
                    guard let head = simple.words.first, head.span != word.span,
                          simple.words.contains(where: { $0.span == word.span }),
                          let source = slice(word.span.utf8),
                          let pattern = globKeptSpelling(word, source: source)
                    else { return .unreadable }
                    edits.append((word.span.utf8, pattern))
                    continue
                }
                edits.append((word.span.utf8, readings.map { spliceText($0, like: word) }.joined(separator: " ")))
            }
            let ordered = simple.words.map(\.span.utf8).sorted { $0.lowerBound < $1.lowerBound }
            for (left, right) in zip(ordered, ordered.dropFirst()) where left.upperBound < right.lowerBound {
                let gap = left.upperBound..<right.lowerBound
                if let text = slice(gap), text.contains("\\\n"),
                   text.contains(where: { " \t\\\n".contains($0) == false }) == false {
                    edits.append((gap, " "))
                }
            }
        }
        guard edits.isEmpty == false else { return .none }
        let text = splicing(edits, into: utf8)
        guard text != command else { return .none }
        guard depth < maxSpellings else { return .unreadable }
        // An eval payload is code of its own: resolve what it spells too
        // (`eval 'r\m -rf ~'`, `eval eval …`).
        switch spellingResolution(of: text, depth: depth + 1) {
        case .none: return .text(text)
        case .text(let deeper): return .text(deeper)
        case .unreadable: return .unreadable
        }
    }

    /// `utf8` with each edit made. Ties go to the wider edit, so an eval's
    /// payload replaces its words.
    private static func splicing(_ edits: [(range: Range<Int>, text: String)], into utf8: [UInt8]) -> String {
        var out: [UInt8] = []
        var cursor = 0
        let ordered = edits.sorted {
            ($0.range.lowerBound, -$0.range.count) < ($1.range.lowerBound, -$1.range.count)
        }
        for edit in ordered where edit.range.lowerBound >= cursor {
            out += utf8[cursor..<edit.range.lowerBound]
            out += Array(edit.text.utf8)
            cursor = edit.range.upperBound
        }
        out += utf8[cursor...]
        return String(decoding: out, as: UTF8.self)
    }

    /// `command` without its comments, when one of them may hide a line
    /// (`commentEdits`).
    package static func withoutMisleadingComments(_ command: String) -> SpellingResolution {
        guard command.contains("#") else { return .none }
        let utf8 = Array(command.utf8)
        guard let edits = commentEdits(utf8, ShellSyntax.parse(command).script) else { return .unreadable }
        return edits.isEmpty ? .none : .text(splicing(edits, into: utf8))
    }

    /// Every `#` comment taken out, when one with a line after it holds a byte
    /// readers that know no comments act on: they pair the quote of `echo hi #
    /// don't` with a later one, and what stands between reads as text for
    /// `echo`. A heredoc's body is read as a script too, for it may be written,
    /// then run. Nil when bodies nest deeper than `maxEvalDepth`.
    static func commentEdits(_ utf8: [UInt8], _ script: ShellSyntax.Script) -> [(range: Range<Int>, text: String)]? {
        guard let comments = commentPlaces(utf8, script, depth: 0) else { return nil }
        return comments.contains { $0.upperBound < utf8.count && misleads(utf8[$0]) } ? comments.map { ($0, "") } : []
    }

    private static func misleads(_ comment: ArraySlice<UInt8>) -> Bool {
        comment.contains { "'\"\\`$(){}<".utf8.contains($0) }
    }

    private static func commentPlaces(_ utf8: [UInt8], _ script: ShellSyntax.Script, depth: Int) -> [Range<Int>]? {
        let scripts = script.everyScript
        // The parser gives a comment inside `` `… \$x …` `` the whole
        // substitution as its place, commands and all. A `#!` on the first
        // line names the program that reads the rest.
        var places = scripts.flatMap(\.comments).map(\.utf8).filter { place in
            let comment = utf8[place]
            let isFirst = utf8[..<place.lowerBound].allSatisfy { $0 == UInt8(ascii: "\t") }
            if isFirst, comment.starts(with: "#!".utf8), misleads(comment) == false { return false }
            return comment.first == UInt8(ascii: "#") && comment.contains(UInt8(ascii: "\n")) == false
        }
        let redirects = scripts.flatMap(\.topLevelCommands).flatMap(\.redirects)
        for body in redirects.compactMap({ $0.heredoc?.bodySpan?.utf8 }) where utf8[body].contains(UInt8(ascii: "#")) {
            guard depth < maxEvalDepth else { return nil }
            let text = Array(utf8[body])
            let script = ShellSyntax.parse(String(decoding: text, as: UTF8.self)).script
            guard let inner = commentPlaces(text, script, depth: depth + 1) else { return nil }
            places += inner.map { $0.lowerBound + body.lowerBound..<$0.upperBound + body.lowerBound }
        }
        return places
    }

    /// The code a plain `eval` runs: its static words after `eval` (also
    /// as `command eval` or `builtin eval`), joined with spaces as eval
    /// joins them; nil when a word is dynamic, a brace expands, or the
    /// command has redirects or assignments.
    static func evalPayload(_ simple: ShellSyntax.SimpleCommand) -> String? {
        guard simple.redirects.isEmpty, simple.assignments.isEmpty else { return nil }
        var head = 0
        while head < simple.words.count, ["command", "builtin"].contains(simple.words[head].staticText) {
            head += 1
        }
        guard simple.words.count > head + 1, simple.words[head].staticText == "eval" else { return nil }
        var texts: [String] = []
        for word in simple.words.dropFirst(head + 1) {
            if let text = word.staticText {
                texts.append(text)
                continue
            }
            // An unquoted `~` expands before eval runs; eval reads the home
            // path, which `~` names again when the payload is read.
            guard let readings = spliceReadings(word, marking: true), readings.count == 1,
                  readings[0].hasPrefix(tildeMark), readings[0].dropFirst().contains(tildeMark) == false,
                  readings[0].dropFirst().first.map({ $0 == "/" }) ?? true
            else { return nil }
            texts.append("~" + readings[0].dropFirst())
        }
        let payload = texts.joined(separator: " ")
        return payload.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? nil : payload
    }

    /// A word part whose reading differs from how it is written.
    static func spellsIndirectly(_ parts: [ShellSyntax.WordPart]) -> Bool {
        parts.contains { part in
            switch part {
            case .escaped, .lineContinuation, .ansiC, .brace: true
            case .doubleQuoted(let inner): inner.contains { if case .lineContinuation = $0 { true } else { false } }
            default: false
            }
        }
    }

    /// An operand word made of static parts and globs, spelled with each
    /// static part quoted and each glob left bare (`~/Application\ Support/rv*`
    /// → `~/Application' 'Support/rv*`), so the shell matches the same
    /// files. Nil when a part depends on the environment or expands into
    /// several words (a brace), or when the source alone is not this word.
    static func globKeptSpelling(_ word: ShellSyntax.Word, source: String) -> String? {
        guard word.parts.contains(where: { if case .glob = $0 { true } else { false } }) else { return nil }
        let alone = ShellSyntax.parse(source)
        guard alone.ambiguous == false, alone.script.simpleCommands.count == 1,
              let only = alone.script.simpleCommands.first, only.words.count == 1, only.redirects.isEmpty,
              only.assignments.isEmpty, only.words[0].parts == word.parts
        else { return nil }
        var text = ""
        for (index, part) in word.parts.enumerated() {
            switch part {
            case .glob(let glob):
                text += glob
            case .tilde(let user) where index == 0:
                text += "~" + (user ?? "")
            case .brace, .tilde, .parameter, .commandSubstitution, .arithmetic, .processSubstitution:
                return nil
            default:
                guard let value = ShellSyntax.Word(parts: [part], span: word.span).readings(.bash, max: 1)?.first
                else { return nil }
                text += plainlyQuoted(value)
            }
        }
        return text
    }

    /// The word's source text, parsed on its own, is one word with the same
    /// readings. Spans inside backtick bodies are clamped, not exact; this
    /// keeps the splice to spans that really are the word.
    static func readsAlone(_ source: String, as readings: [String], marking: Bool) -> Bool {
        let alone = ShellSyntax.parse(source)
        // Alone, the word is a command head: a brace or tilde head
        // (`{rm,-rf,~}`) is a dialect split or a dynamic head. That is the
        // reading being spelled out, not a sign the span is wrong.
        let complete: Bool = switch alone.coverage {
        case .complete: true
        case .partial(let sites): sites.allSatisfy { $0.site == .dialectSplit || $0.site == .dynamicHead }
        }
        guard complete, alone.ambiguous == false, alone.script.simpleCommands.count == 1,
              let only = alone.script.simpleCommands.first, only.words.count == 1, only.redirects.isEmpty,
              only.assignments.isEmpty
        else { return false }
        return spliceReadings(only.words[0], marking: marking) == readings
    }

    /// Stands for an unquoted tilde while a word's readings are spelled
    /// out (a private-use scalar), so `{rm,-rf,~}` resolves with its `~`.
    static let tildeMark = "\u{E000}"

    /// The word's bash readings with each unquoted tilde kept as
    /// `tildeMark` + user; nil when dynamic or over `maxReadings`.
    static func spliceReadings(_ word: ShellSyntax.Word, marking: Bool) -> [String]? {
        guard marking else { return word.readings(.bash, max: maxReadings) }
        func mark(_ parts: [ShellSyntax.WordPart]) -> [ShellSyntax.WordPart] {
            parts.map { part in
                switch part {
                case .tilde(let user): .literal(tildeMark + (user ?? ""))
                case .brace(let alternatives): .brace(alternatives.map(mark))
                default: part
                }
            }
        }
        return ShellSyntax.Word(parts: mark(word.parts), span: word.span).readings(.bash, max: maxReadings)
    }

    /// A reading as shell text: a leading tilde mark is an unquoted `~user`
    /// followed by the quoted rest of the path; a mark anywhere else came
    /// from a brace alternative and is a literal `~`, as bash leaves it.
    static func spliceText(_ reading: String, like word: ShellSyntax.Word) -> String {
        guard reading.hasPrefix(tildeMark) else {
            return requote(reading.replacingOccurrences(of: tildeMark, with: "~"), like: word)
        }
        let rest = reading.dropFirst(tildeMark.count).replacingOccurrences(of: tildeMark, with: "~")
        guard let slash = rest.firstIndex(of: "/") else { return "~" + rest }
        let path = String(rest[rest.index(after: slash)...])
        return "~" + rest[..<slash] + "/" + (path.isEmpty ? "" : requote(path, like: word))
    }

    /// A reading quoted as the word was quoted, so the door sees `"…"`
    /// where the writer used double quotes.
    static func requote(_ reading: String, like word: ShellSyntax.Word) -> String {
        let quoted = plainlyQuoted(reading)
        guard quoted != reading else { return reading }
        let doubleQuoted = word.parts.contains { if case .doubleQuoted = $0 { true } else { false } }
        if doubleQuoted, reading.contains(where: { "\"$`\\!".contains($0) }) == false {
            return "\"" + reading + "\""
        }
        return quoted
    }
}

/// The door's verdict with the resolved spelling folded in: when the door
/// allows `command` and it has a resolved spelling the door does not allow
/// (a deny, or an indeterminate such as self-protection or a spent pattern
/// budget), that verdict stands, reported against the written command's
/// matching view, which stays the grant key. A spelling the door can't
/// resolve is indeterminate. So the second view only tightens: it never
/// turns a deny or an indeterminate into an allow. A deny's
/// `RuleMatch.searchText` is the resolved text, so explain shows what
/// matched.
func resolvingSpellings(
    _ written: EvaluationResult,
    command: ShellCommand,
    judge: (ShellCommand) -> EvaluationResult
) -> EvaluationResult {
    VerdictFloor.hold(written, proposedResolvingSpellings(written, command: command, judge: judge))
}

private func proposedResolvingSpellings(
    _ written: EvaluationResult,
    command: ShellCommand,
    judge: (ShellCommand) -> EvaluationResult
) -> EvaluationResult {
    // Only an allow is reconsidered: a deny stands, and an indeterminate
    // (self-protection, an unresolved invocation) already refused to allow
    // and keeps its own route.
    guard written.outcome.decision == .allow else { return written }
    switch ShellPipeline.spellingResolution(of: command.rawValue) {
    case .none:
        return written
    case .unreadable:
        return EvaluationResult(outcome: .indeterminate(.unresolvedInvocation), matchingView: written.matchingView)
    case .text(let resolved):
        // The second pass charges the same pattern budget; a spent budget
        // is its indeterminate, kept like any other non-allow.
        var second = judge(ShellCommand(rawValue: resolved))
        guard second.outcome.decision != .allow else { return written }
        second.matchingView = written.matchingView
        return second
    }
}
