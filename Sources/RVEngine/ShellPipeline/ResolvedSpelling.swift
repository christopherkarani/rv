import Foundation
import RVDomain

/// The resolved spelling: a second view of a command, scanned only to add
/// denies.
///
/// The matching view is the grant key and must keep its exact bytes, so a
/// word spelled indirectly (`pu\sh`, `pus\` newline `h`, `$'\x70ush'`,
/// `{push,}`) is matched there as written and misses the rule its plain
/// spelling hits. `resolvedSpelling(of:)` gives the same command with each
/// such static word replaced by its bash reading, re-quoted as the writer
/// quoted it, each `\` + newline between words replaced by a space, and
/// each plain `eval` replaced by the code it runs (`{ payload` newline `}`).
/// Every other byte stays as written, so the door sees the same text apart
/// from the resolved spellings. The door judges this text too and keeps its
/// verdict only when it is a deny (`resolvingSpellings`).
extension ShellPipeline {
    /// The command with its indirectly spelled static words resolved, or
    /// nil when there is nothing to resolve (the common case: no second
    /// view, no second scan).
    public static func resolvedSpelling(of command: String) -> String? {
        let utf8 = Array(command.utf8)
        // Cheap gate: every indirect spelling needs one of these bytes, and
        // an eval needs its name.
        guard utf8.contains(where: { $0 == UInt8(ascii: "\\") || $0 == UInt8(ascii: "$") || $0 == UInt8(ascii: "{") })
            || command.contains("eval")
        else { return nil }
        let result = ShellSyntax.parse(command)
        var edits: [(range: Range<Int>, text: String)] = []
        func slice(_ range: Range<Int>) -> String? {
            guard range.lowerBound >= 0, range.upperBound <= utf8.count else { return nil }
            return String(decoding: utf8[range], as: UTF8.self)
        }
        for simple in result.script.simpleCommands {
            if let payload = evalPayload(simple), let first = simple.words.first, let last = simple.words.last {
                // `eval` joins its words with spaces and runs the result:
                // judge that code, grouped so it binds as the eval did.
                edits.append((first.span.utf8.lowerBound..<last.span.utf8.upperBound, "{ " + payload + "\n}"))
            }
            let words = simple.words + simple.redirects.compactMap(\.target)
            for word in words where spellsIndirectly(word.parts) {
                guard let readings = word.readings(.bash, max: 4), readings.isEmpty == false,
                      let source = slice(word.span.utf8),
                      readsAlone(source, as: readings)
                else { continue }
                edits.append((word.span.utf8, readings.map { requote($0, like: word) }.joined(separator: " ")))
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
        guard edits.isEmpty == false else { return nil }
        var out: [UInt8] = []
        var cursor = 0
        // Ties go to the wider edit, so an eval's payload replaces its words.
        let ordered = edits.sorted {
            ($0.range.lowerBound, -$0.range.count) < ($1.range.lowerBound, -$1.range.count)
        }
        for edit in ordered where edit.range.lowerBound >= cursor {
            out += utf8[cursor..<edit.range.lowerBound]
            out += Array(edit.text.utf8)
            cursor = edit.range.upperBound
        }
        out += utf8[cursor...]
        let text = String(decoding: out, as: UTF8.self)
        return text == command ? nil : text
    }

    /// The code a plain `eval` runs: its static words after `eval`, joined
    /// with spaces as eval joins them; nil when a word is dynamic, a brace
    /// expands, or the command has redirects or assignments.
    static func evalPayload(_ simple: ShellSyntax.SimpleCommand) -> String? {
        guard simple.words.count > 1, simple.words[0].staticText == "eval",
              simple.redirects.isEmpty, simple.assignments.isEmpty
        else { return nil }
        var texts: [String] = []
        for word in simple.words.dropFirst() {
            guard let text = word.staticText else { return nil }
            texts.append(text)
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

    /// The word's source text, parsed on its own, is one word with the same
    /// readings. Spans inside backtick bodies are clamped, not exact; this
    /// keeps the splice to spans that really are the word.
    static func readsAlone(_ source: String, as readings: [String]) -> Bool {
        let alone = ShellSyntax.parse(source)
        guard alone.coverage == .complete, alone.script.simpleCommands.count == 1,
              let only = alone.script.simpleCommands.first, only.words.count == 1, only.redirects.isEmpty,
              only.assignments.isEmpty
        else { return false }
        return only.words[0].readings(.bash, max: 4) == readings
    }

    /// A reading quoted as the word was quoted, so the door sees `"…"`
    /// where the writer used double quotes.
    static func requote(_ reading: String, like word: ShellSyntax.Word) -> String {
        let quoted = ShellSyntax.quoted(reading)
        guard quoted != reading else { return reading }
        let doubleQuoted = word.parts.contains { if case .doubleQuoted = $0 { true } else { false } }
        if doubleQuoted, reading.contains(where: { "\"$`\\!".contains($0) }) == false {
            return "\"" + reading + "\""
        }
        return quoted
    }
}

/// The door's verdict with the resolved spelling folded in: when the door
/// allows `command`, it has a resolved spelling, and the door denies that,
/// the deny stands, and it
/// is reported against the written command's matching view, which stays
/// the grant key. Any other verdict of the resolved text is dropped, so
/// the second view can only add denies; it never allows and never makes a
/// command indeterminate. The deny's `RuleMatch.searchText` is the resolved
/// text, so explain shows what matched.
func resolvingSpellings(
    _ written: EvaluationResult,
    command: ShellCommand,
    judge: (ShellCommand) -> EvaluationResult
) -> EvaluationResult {
    // Only an allow is reconsidered: a deny stands, and an indeterminate
    // (self-protection, an unresolved invocation) already refused to allow
    // and keeps its own route.
    guard written.outcome.decision == .allow else { return written }
    guard let resolved = ShellPipeline.resolvedSpelling(of: command.rawValue) else { return written }
    var second = judge(ShellCommand(rawValue: resolved))
    guard case .deny = second.outcome.decision else { return written }
    second.matchingView = written.matchingView
    return second
}
