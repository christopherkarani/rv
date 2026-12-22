import RVDomain
import RVTheme
import Foundation

/// rv ink for `rv mcp add` and `rv mcp remove`, the approved "rv mcp add,
/// reimagined" page: the `◆` heading bold with its time grey in brackets;
/// each summary row's count in the ink of what it means (bold comes in,
/// amber needs you, red stays out) with its detail grey; the clash
/// question's labels grey; commands blue. `MCPAdoptText` stays plain words,
/// so a pipe or `NO_COLOR` gets the same text with no escapes. Pure.
enum MCPAddInk {
    private typealias Glyph = CommandVocabulary.Glyph

    /// The summary rows rv prints, and the ink each count takes.
    private enum Row { case plain, needsYou, out }

    private static let rows: [(String, Row)] = [
        ("come in now", .plain), ("app gets rv", .plain), ("apps get rv", .plain),
        ("need one answer", .needsYou), ("plugin server", .needsYou), ("plugin servers", .needsYou),
        ("set by your org", .needsYou), ("stay out", .out), ("already in", .plain),
    ]

    static func paint(_ text: String, palette: Palette) -> String {
        guard palette.colorsEnabled else { return text }
        let ink = Ink(palette)
        return text.split(separator: "\n", omittingEmptySubsequences: false)
            .map { line(String($0), ink: ink) }
            .joined(separator: "\n")
    }

    static func line(_ line: String, ink: Ink) -> String {
        if let row = row(line, ink: ink) { return row }
        let indent = String(line.prefix { $0 == " " })
        let body = String(line.dropFirst(indent.count))
        // `◆ rv found 28 MCP servers in 9 apps  [0.4s]` and the Touch ID line.
        if body.hasPrefix(Glyph.rv.rawValue + " ") {
            let words = String(body.dropFirst(2))
            if let split = words.range(of: "   details: ") {
                let command = String(words[split.upperBound...])
                return indent + ink.name(Glyph.rv.rawValue) + " " + String(words[..<split.lowerBound])
                    + "   " + ink.detail("details:") + " " + ink.command(command)
            }
            let (head, time) = timed(words)
            return indent + ink.name(Glyph.rv.rawValue + " " + head) + time.map { "  " + ink.detail($0) }.orEmpty
        }
        // `✓ 21 more servers go through rv.  [6.2s]`
        if body.hasPrefix(Glyph.done.rawValue + " ") {
            let (head, time) = timed(String(body.dropFirst(2)))
            return indent + ink.done + " " + doneBody(head, ink: ink) + time.map { "  " + ink.detail($0) }.orEmpty
        }
        // `◐ wax in … isn't the wax rv runs  › use rv's wax`
        if body.hasPrefix(Glyph.watched.rawValue + " "), let answer = body.range(of: "  \u{203A} ") {
            return indent + ink.watched + String(body[body.index(after: body.startIndex)..<answer.lowerBound])
                + "  " + ink.detail("\u{203A} " + String(body[answer.upperBound...]))
        }
        // The clash question's context: `    rv's wax   <cmd>` / `    theirs     <cmd>`.
        if indent.count == 4, body.hasPrefix("rv's ") || body.hasPrefix("theirs ") {
            let words = body.split(separator: " ", maxSplits: 2)
            let label = body.hasPrefix("theirs ") ? "theirs" : words.prefix(2).joined(separator: " ")
            let rest = body.dropFirst(label.count)
            return indent + ink.detail(label) + rest
        }
        // `  Windsurf and Claude Desktop are open · ⏎ restart them · esc later`
        if indent.count == 2, body.hasSuffix("esc later") || body.hasPrefix("nothing changed")
            || body.hasPrefix("rv's mcp.json") || body.hasPrefix("every server rv brings in") || body.hasPrefix("note: ") {
            return indent + ink.detail(body)
        }
        // `→ rv mcp add`: the next command, blue.
        if body.hasPrefix(Glyph.next.rawValue + " ") {
            return indent + ink.detail(Glyph.next.rawValue) + " " + ink.command(String(body.dropFirst(2)))
        }
        return BoxInk.paint(line, palette: ink.palette)
    }

    /// `  17  come in now      Codex 10 · Windsurf 4`: count inked, detail grey.
    private static func row(_ line: String, ink: Ink) -> String? {
        guard line.hasPrefix("  ") else { return nil }
        let body = line.drop { $0 == " " }
        let digits = body.prefix { $0.isNumber }
        guard digits.isEmpty == false, body.dropFirst(digits.count).hasPrefix("  ") else { return nil }
        let afterCount = body.dropFirst(digits.count + 2)
        guard let (label, kind) = rows.first(where: { afterCount.hasPrefix($0.0 + " ") || afterCount == $0.0 }) else { return nil }
        let lead = String(line.prefix(line.count - body.count))
        let rest = afterCount.dropFirst(label.count)
        let gap = rest.prefix { $0 == " " }
        let detail = String(rest.dropFirst(gap.count))
        let count: String
        switch kind {
        case .plain: count = ink.name(String(digits))
        case .needsYou: count = ink.warn(String(digits))
        case .out: count = ink.bad(String(digits))
        }
        return lead + count + "  " + label + gap + (detail.isEmpty ? "" : ink.detail(detail))
    }

    /// `✓ Codex       10  backed up · …`: the name and count plain, the
    /// notes grey. Any other ✓ line stays plain.
    private static func doneBody(_ body: String, ink: Ink) -> String {
        guard let split = body.range(of: #"^\S.*?\s+\d+  "#, options: .regularExpression) else { return body }
        return String(body[split]) + ink.detail(String(body[split.upperBound...]))
    }

    /// Splits a trailing `  [0.4s]` off `text`.
    private static func timed(_ text: String) -> (String, String?) {
        guard text.hasSuffix("]"), let open = text.range(of: "  [", options: .backwards) else { return (text, nil) }
        let time = String(text[text.index(open.lowerBound, offsetBy: 2)...])
        guard time.dropFirst().first?.isNumber == true else { return (text, nil) }
        return (String(text[..<open.lowerBound]), time)
    }
}

private extension Optional where Wrapped == String {
    var orEmpty: String { self ?? "" }
}
