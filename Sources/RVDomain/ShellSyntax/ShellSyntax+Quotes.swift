/// Where the quotes are, for readers that pair quotes on their own.
///
/// Bash reads a `"` inside `"${x#'"'}"` or `"$(echo "it's")"` as part of the
/// expansion. A reader that only pairs quotes ends the outer quote there and
/// takes the commands after it for quoted text. The parse knows better, and
/// this is what it saw; the resolved spelling writes those words plainly.
extension ShellSyntax {
    /// The quotes of one text, as offsets into its UTF-8 bytes.
    package struct QuoteMap: Sendable {
        /// A quoted part, its quotes included.
        package struct Quoted: Sendable {
            package var bytes: Range<Int>
            /// In the operand of a `${…}`, not a word of its own.
            package var inOperand: Bool
        }

        /// A quote byte that opens nothing, and the same text spelled so
        /// that no reader takes it for one that does.
        package struct Respelled: Sendable {
            package var bytes: Range<Int>
            package var text: String
            package var isInQuotes: Bool
        }

        /// Every `"…"` that is not inside another one.
        package var outer: [Quoted] = []
        /// Every `"…"` one level inside an outer one.
        package var inner: [Quoted] = []
        /// `\"` and `\'` outside quotes, `\"` right inside an outer `"…"`,
        /// and `$'…\'…'`.
        package var respelled: [Respelled] = []
        /// Every unquoted `$(…)` and backtick span that is not inside another.
        package var substitutions: [Range<Int>] = []

        var counts: [Int] { [outer.count, inner.count, respelled.count, substitutions.count] }

        /// Drops what was found after `counts` read `mark`.
        mutating func cut(to mark: [Int]) {
            outer.removeLast(outer.count - mark[0])
            inner.removeLast(inner.count - mark[1])
            respelled.removeLast(respelled.count - mark[2])
            substitutions.removeLast(substitutions.count - mark[3])
        }

        mutating func append(_ other: QuoteMap) {
            outer += other.outer
            inner += other.inner
            respelled += other.respelled
            substitutions += other.substitutions
        }
    }

    /// `parse`, with the quotes it read.
    package static func parseWithQuotes(_ text: String) -> (result: ParseResult, quotes: QuoteMap) {
        var parser = Parser(Array(text.utf8), budget: .default)
        return (result(of: &parser), parser.quotes)
    }
}

extension ShellSyntax.Parser {
    mutating func markDoubleQuoted(_ from: Int, _ to: Int, inOperand: Bool) {
        // Bytes that are not a slice of the text have no place in it.
        guard spanClamp == nil, quoteDepth < 2 else { return }
        let quoted = ShellSyntax.QuoteMap.Quoted(bytes: span(from, to).utf8, inOperand: inOperand)
        if quoteDepth == 0 { quotes.outer.append(quoted) } else { quotes.inner.append(quoted) }
    }

    mutating func markRespelled(_ from: Int, _ to: Int, as text: String) {
        guard spanClamp == nil else { return }
        quotes.respelled.append(ShellSyntax.QuoteMap.Respelled(bytes: span(from, to).utf8, text: text, isInQuotes: quoteDepth > 0))
    }

    mutating func markSubstitution(_ from: Int, _ to: Int) {
        guard spanClamp == nil, quoteDepth == 0, inSubstitution == false else { return }
        quotes.substitutions.append(span(from, to).utf8)
    }
}
