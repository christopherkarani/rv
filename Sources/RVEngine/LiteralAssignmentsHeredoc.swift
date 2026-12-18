import Foundation
import RVDomain

/// One quoted-delimiter heredoc set aside so the literal assignments
/// around it can resolve: `B=~/.local/bin; $B/rv log > /tmp/x; python3 -
/// <<'EOF' … EOF` reads `$B/rv` as `~/.local/bin/rv`.
///
/// A quoted delimiter (`<<'EOF'`, `<<"EOF"`) means bash expands nothing in
/// the body, so the body cannot assign a name in this shell (an unquoted
/// one runs `${X:=v}`). The program that reads it runs as its own process
/// (a builtin that assigns from stdin, `read` / `mapfile` / `source` /
/// `.` / `eval`, still bars resolution through `assignsOnlyVisibly`, which
/// reads the rest of the command). The body and its terminator line are
/// cut out, the operator becomes a stdin redirect from a placeholder, and
/// `restoring` puts both back exactly as written. Uses inside the body are
/// never resolved.
struct HeredocAside {
    let masked: String
    private let placeholder: String
    private let operatorText: String
    private let bodyAndTerminator: String
    private let headerLine: Int

    init?(_ raw: String) {
        guard let heredoc = locateHeredoc(raw), heredoc.delimiterQuoted, let range = heredoc.bodyRange,
              raw.hasPrefix(heredoc.header + "\n")
        else { return nil }
        let header = heredoc.header
        let headerEnd = raw.index(raw.startIndex, offsetBy: header.count)
        let placeholder = "RV_HEREDOC_STDIN_0"
        guard raw.contains(placeholder) == false,
              let operatorRange = Self.lastOperator(in: header),
              let terminatorEnd = Self.terminatorEnd(raw, after: range.upperBound, operator: String(header[operatorRange]))
        else { return nil }
        let tail = String(raw[terminatorEnd...])
        let maskedHeader = header.replacingCharacters(in: operatorRange, with: "< " + placeholder)
        self.masked = tail.isEmpty ? maskedHeader : maskedHeader + "\n" + tail
        self.placeholder = placeholder
        self.operatorText = String(header[operatorRange])
        self.bodyAndTerminator = String(raw[raw.index(after: headerEnd)..<terminatorEnd])
        self.headerLine = header.filter { $0 == "\n" }.count
    }

    /// The resolved masked text with the heredoc put back, or nil when the
    /// resolution moved a line or the placeholder (fails closed to the
    /// command as written).
    func restoring(_ resolved: String) -> String? {
        var lines = resolved.split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
        let original = masked.split(separator: "\n", omittingEmptySubsequences: false)
        guard lines.count == original.count, headerLine < lines.count,
              lines[headerLine].components(separatedBy: placeholder).count == 2,
              resolved.components(separatedBy: placeholder).count == 2
        else { return nil }
        lines[headerLine] = lines[headerLine].replacingOccurrences(of: "< " + placeholder, with: operatorText)
        let head = lines[...headerLine].joined(separator: "\n")
        let rest = lines[(headerLine + 1)...].joined(separator: "\n")
        guard bodyAndTerminator.hasSuffix("\n") || rest.isEmpty else { return nil }
        return head + "\n" + bodyAndTerminator + rest
    }

    /// The last `<<` operator of the header with its delimiter word
    /// (`<<'EOF'`, `<<-"E"`), never a `<<<` here-string.
    private static func lastOperator(in header: String) -> Range<String.Index>? {
        let chars = Array(header)
        var found: Range<Int>?
        var index = 0
        while index + 1 < chars.count {
            guard chars[index] == "<", chars[index + 1] == "<" else { index += 1; continue }
            if index + 2 < chars.count, chars[index + 2] == "<" { index += 3; continue }
            var cursor = index + 2
            if cursor < chars.count, chars[cursor] == "-" { cursor += 1 }
            while cursor < chars.count, chars[cursor] == " " || chars[cursor] == "\t" { cursor += 1 }
            guard cursor < chars.count, chars[cursor] == "'" || chars[cursor] == "\"" else { return nil }
            let quote = chars[cursor]
            cursor += 1
            while cursor < chars.count, chars[cursor] != quote { cursor += 1 }
            guard cursor < chars.count else { return nil }
            found = index..<(cursor + 1)
            index = cursor + 1
        }
        guard let found else { return nil }
        let lower = header.index(header.startIndex, offsetBy: found.lowerBound)
        let upper = header.index(header.startIndex, offsetBy: found.upperBound)
        return lower..<upper
    }

    /// Where the text after the terminator line starts (just past its
    /// newline, or the end): the first line after the trimmed body that
    /// is the delimiter (leading tabs dropped for `<<-`).
    private static func terminatorEnd(
        _ raw: String, after bodyEnd: String.Index, operator text: String
    ) -> String.Index? {
        let stripTabs = text.dropFirst(2).first == "-"
        let delimiter = String(text.drop(while: { "<- \t".contains($0) }).dropFirst().dropLast())
        guard delimiter.isEmpty == false, var newline = raw[bodyEnd...].firstIndex(of: "\n") else { return nil }
        while true {
            let lineStart = raw.index(after: newline)
            let lineEnd = raw[lineStart...].firstIndex(of: "\n")
            let line = raw[lineStart..<(lineEnd ?? raw.endIndex)]
            if (stripTabs ? line.drop(while: { $0 == "\t" }) : line) == delimiter[...] {
                return lineEnd.map { raw.index(after: $0) } ?? raw.endIndex
            }
            guard let lineEnd else { return nil }
            newline = lineEnd
        }
    }
}
