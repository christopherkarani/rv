import Foundation
import RVDomain

/// The part of the resolved spelling that is about quotes.
///
/// The door has many readers that pair quotes on their own: the frozen
/// grant-key tokenizer, the piece splitter, the unwrap scans. Each ends
/// `"${x#'"'}"` or `"$(echo "it's")"` at the first inner `"`, and may then
/// read the commands after it as quoted text. Rather than teach each one the
/// shell's rules, the words they would lose their place in are written so
/// that every one of them reads the right end.
extension ShellPipeline {
    /// Edits after which every reader finds the end of each quoted word:
    ///
    /// - inside `"…"`, a `"` of a nested `$(…)` is written `'`, one in the
    ///   operand of a `${…}` is dropped, and any other is `_`. What a
    ///   nested command runs is judged on its own;
    /// - an escaped quote is written in quotes of the other kind (`'"'`);
    /// - an unquoted `$(…)` that holds a parenthesis in quotes is `$(:)`.
    static func plainQuoteEdits(
        _ utf8: [UInt8], _ quotes: ShellSyntax.QuoteMap
    ) -> [(range: Range<Int>, text: String)] {
        var edits: [(range: Range<Int>, text: String)] = []
        for span in quotes.substitutions where losesPlace(utf8[span]) {
            edits.append((span, "$(:)"))
        }
        var lost: [ShellSyntax.QuoteMap.Quoted] = []
        for outer in quotes.outer where losesPlace(utf8[outer.bytes]) { lost.append(outer) }
        // In order of place, so one pass over `inner` serves them all.
        lost.sort { $0.bytes.lowerBound < $1.bytes.lowerBound }
        let inner = quotes.inner.sorted { $0.bytes.lowerBound < $1.bytes.lowerBound }
        let respelled = quotes.respelled.sorted { $0.bytes.lowerBound < $1.bytes.lowerBound }
        var nextInner = 0
        var nextRespelled = 0
        var end = 0
        for outer in lost where outer.bytes.lowerBound >= end {
            end = outer.bytes.upperBound
            while nextInner < inner.count, inner[nextInner].bytes.lowerBound < outer.bytes.lowerBound { nextInner += 1 }
            while nextRespelled < respelled.count, respelled[nextRespelled].bytes.lowerBound < outer.bytes.lowerBound {
                nextRespelled += 1
            }
            var out: [UInt8] = []
            out.reserveCapacity(outer.bytes.count + 8)
            var nested: ShellSyntax.QuoteMap.Quoted?
            var index = outer.bytes.lowerBound
            while index < end {
                if nextRespelled < respelled.count, respelled[nextRespelled].bytes.lowerBound == index {
                    out += Array(respelled[nextRespelled].text.utf8)
                    index = respelled[nextRespelled].bytes.upperBound
                    nextRespelled += 1
                    continue
                }
                if nextInner < inner.count, inner[nextInner].bytes.lowerBound == index {
                    nested = inner[nextInner]
                    nextInner += 1
                }
                let byte = utf8[index]
                if index == outer.bytes.lowerBound || (index == end - 1 && byte == doubleQuoteByte) {
                    out.append(byte)
                } else if let word = nested, index == word.bytes.lowerBound || index == word.bytes.upperBound - 1 {
                    if word.inOperand == false { out.append(singleQuoteByte) }
                    if index == word.bytes.upperBound - 1 { nested = nil }
                } else if byte == doubleQuoteByte || (byte == singleQuoteByte && nested != nil) {
                    // The backslash that escaped it would escape what follows.
                    if out.last == backslashByte { out.removeLast() }
                    out.append(UInt8(ascii: "_"))
                } else {
                    out.append(byte)
                }
                index += 1
            }
            edits.append((outer.bytes, String(decoding: out, as: UTF8.self)))
        }
        // One inside `"…"` is spelled with its word.
        edits += quotes.respelled.filter { $0.isInQuotes == false }.map { ($0.bytes, $0.text) }
        return edits
    }

    /// `text` quoted for readers that know no escapes: a `'` in it is
    /// written `'"'"'`, never `'\''`.
    static func plainlyQuoted(_ text: String) -> String {
        ShellSyntax.quoted(text).replacingOccurrences(of: "'\\''", with: "'\"'\"'")
    }

    private static let doubleQuoteByte = UInt8(ascii: "\"")
    private static let singleQuoteByte = UInt8(ascii: "'")
    private static let backslashByte = UInt8(ascii: "\\")

    /// Whether a reader that pairs quotes, starting at `span`, is inside a
    /// quote or past the end where the shell's word ends. Tried as the
    /// readers differ: with and without escapes, and with and without
    /// counting the parentheses of an unquoted `$(`.
    private static func losesPlace(_ span: ArraySlice<UInt8>) -> Bool {
        let opensQuoted = span.first == doubleQuoteByte
        // A word with nothing nested ends where every reader says.
        if opensQuoted, span.dropFirst().dropLast().contains(doubleQuoteByte) == false { return false }
        if opensQuoted == false, span.contains(where: { $0 == doubleQuoteByte || $0 == singleQuoteByte || $0 == backslashByte }) == false {
            return false
        }
        for escapes in [false, true] {
            for spans in [false, true] where endsInside(span, escapes: escapes, countsParentheses: spans) { return true }
        }
        return false
    }

    private static func endsInside(_ span: ArraySlice<UInt8>, escapes: Bool, countsParentheses: Bool) -> Bool {
        var index = span.startIndex
        let end = span.endIndex
        while index < end {
            let byte = span[index]
            if byte == doubleQuoteByte || byte == singleQuoteByte {
                index += 1
                while index < end, span[index] != byte {
                    index += escapes && byte == doubleQuoteByte && span[index] == backslashByte ? 2 : 1
                }
                guard index < end else { return true }
            } else if escapes, byte == backslashByte {
                index += 1
            } else if countsParentheses, byte == UInt8(ascii: "$"), index + 1 < end, span[index + 1] == UInt8(ascii: "(") {
                var depth = 1
                index += 2
                while index < end, depth > 0 {
                    if span[index] == UInt8(ascii: "(") { depth += 1 }
                    if span[index] == UInt8(ascii: ")") { depth -= 1 }
                    index += 1
                }
                guard depth == 0 else { return true }
                continue
            } else if countsParentheses, byte == UInt8(ascii: "`") {
                index += 1
                while index < end, span[index] != UInt8(ascii: "`") { index += 1 }
                guard index < end else { return true }
            }
            index += 1
        }
        return index > end
    }

    // MARK: Separators

    /// Whether the matching view of `command` lost a separator glued to a
    /// word it masked.
    static func viewHidesSeparator(_ command: String, _ utf8: [UInt8]) -> Bool {
        guard utf8.contains(where: { operatorBytes.contains($0) }) else { return false }
        return deriveMatching(command).hidesSeparator
    }

    /// A blank on each side of every operator glued to a command word
    /// (`'print(1)';rm` is `'print(1)' ; rm`), so a mask of the word
    /// leaves it alone, and a line break after `&`, `|&` and `;;`, which
    /// the mask does not take for the end of a command.
    static func separatorEdits(_ utf8: [UInt8], _ script: ShellSyntax.Script) -> [(range: Range<Int>, text: String)] {
        var edits: [(range: Range<Int>, text: String)] = []
        // A line break would start a heredoc's body early.
        let holdsHeredoc = utf8.indices.dropLast().contains {
            utf8[$0] == UInt8(ascii: "<") && utf8[$0 + 1] == UInt8(ascii: "<")
        }
        for simple in script.simpleCommands {
            let commandEnd = simple.span.utf8.upperBound
            var next = commandEnd
            while next < utf8.count, utf8[next] == UInt8(ascii: " ") || utf8[next] == UInt8(ascii: "\t") { next += 1 }
            var after = next
            while after < utf8.count, separatorBytes.contains(utf8[after]) { after += 1 }
            let separator = next < after ? String(decoding: utf8[next..<after], as: UTF8.self) : ""
            if ["&", "|&", ";;"].contains(separator), after < utf8.count,
               utf8[after] != UInt8(ascii: ">"), utf8[after] != UInt8(ascii: "\n"),
               holdsHeredoc == false || separator != ";;"
            {
                edits.append((commandEnd..<after, " " + (holdsHeredoc ? "; " : separator + "\n")))
                continue
            }
            for word in simple.words + simple.redirects.compactMap(\.target) {
                let start = word.span.utf8.upperBound
                guard start > 0, start < utf8.count, operatorBytes.contains(utf8[start]) else { continue }
                var end = start
                while end < utf8.count, separatorBytes.contains(utf8[end]) { end += 1 }
                let run = String(decoding: utf8[start..<end], as: UTF8.self)
                // `&>` and `>` stay whole: only the word before moves away.
                let staysGlued = end == start || end == utf8.count || " \t\n>".utf8.contains(utf8[end])
                edits.append((start..<end, " " + run + (staysGlued ? "" : " ")))
            }
        }
        return edits
    }

    private static let separatorBytes = Set(";|&".utf8)
    private static let operatorBytes = Set(";|&<>)".utf8)
}
