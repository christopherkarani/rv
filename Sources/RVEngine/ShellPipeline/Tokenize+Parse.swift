import RVDomain

/// `ShellPipeline.tokenize`: the token stream every check except the grant
/// key reads, cut where the shell parse (`ShellSyntax`) says words end.
///
/// The token shapes stay the ones the checks were written for: a token is a
/// run of text between blanks, so an operator glued to a word stays in it
/// (`a;b`, `2>/dev/null`). Quotes and backslashes are removed as bash
/// removes them (`'\''` is `'`, `pu\sh` is `push`), while `$(…)`, backticks
/// and parameters are kept as written and `$'…'` keeps its `$` (decoded
/// downstream). An escape counts as quoting. What the parse corrects is
/// where the blanks are:
///
/// - a blank inside a word is not a split: `a\ b`, `"$(echo "x y")"`, and
///   a `\"` that does not open a quote;
/// - `\` + newline is removed, inside a word (`g\` newline `it` is `git`)
///   and between words (a blank, not a command separator);
/// - an escaped quote inside `"…"` or `$'…'` does not end it.
///
/// Heredoc bodies and comments are not words; their text splits at blanks.
extension ShellPipeline {
    public static func tokenize(_ input: String) -> [Token] {
        recentTokens.remembered(input, tokenizeUnremembered)
    }

    private static func tokenizeUnremembered(_ input: String) -> [Token] {
        let bytes = Array(input.utf8)
        guard bytes.isEmpty == false else { return [] }
        var inWord = [Bool](repeating: false, count: bytes.count)
        var inComment = [Bool](repeating: false, count: bytes.count)
        let count = bytes.count
        let script = ShellSyntax.parse(input).script
        // A comment ends at its newline: a `\` there continues nothing.
        markComments(script) { span in
            for index in span.utf8.clamped(to: 0..<count) { inComment[index] = true }
        }
        func blank(_ index: Int) -> Int {
            blankWidth(bytes, at: index, continues: inComment[index] == false)
        }
        markWords(script) { span in
            let range = span.utf8.clamped(to: 0..<count)
            for index in range { inWord[index] = true }
            // A carriage return that ends a word before a newline (CRLF
            // text) is a line break here, as for the grant-key tokens; bash
            // would keep it in the word. Inside quotes the closing quote
            // follows it, so it never ends the span.
            var end = range.upperBound
            while end > range.lowerBound, bytes[end - 1] == carriageReturn,
                  end == count || bytes[end] == newline || bytes[end] == carriageReturn {
                inWord[end - 1] = false
                end -= 1
            }
        }

        var tokens: [Token] = []
        var pendingRedirectTarget = false
        var index = 0
        while index < count {
            // Blanks between tokens; one "\n" token per run holding a newline.
            var sawNewline = false
            while index < count, inWord[index] == false {
                let width = blank(index)
                guard width > 0 else { break }
                if bytes[index] == newline || bytes[index] == carriageReturn { sawNewline = true }
                index += width
            }
            if sawNewline {
                tokens.append(Token(lexeme: "\n", wasQuoted: false))
                pendingRedirectTarget = false
            }
            guard index < count else { break }
            let start = index
            while index < count, inWord[index] || blank(index) == 0 {
                index += 1
            }
            let raw = Substring(String(decoding: bytes[start..<index], as: UTF8.self))
            let decoded = decode(bytes, start, index)
            let structural = pendingRedirectTarget || rawWordCarriesUnquotedRedirectOut(raw)
            pendingRedirectTarget = isBareRedirectOutWord(raw)
            tokens.append(Token(
                lexeme: decoded.lexeme, wasQuoted: decoded.quoted, wasAnsiC: decoded.ansiC,
                isRedirectStructural: structural))
        }
        return tokens
    }

    private static let newline = UInt8(ascii: "\n")
    private static let carriageReturn = UInt8(ascii: "\r")
    private static let backslash = UInt8(ascii: "\\")
    private static let singleQuote = UInt8(ascii: "'")
    private static let doubleQuote = UInt8(ascii: "\"")
    private static let dollar = UInt8(ascii: "$")
    private static let backtick = UInt8(ascii: "`")
    private static let openParen = UInt8(ascii: "(")
    private static let closeParen = UInt8(ascii: ")")

    /// Bytes of the blank at `index` outside any word, or 0. `\` + newline
    /// counts as a blank (the shell removes it) unless `continues` is false
    /// (inside a comment); Unicode whitespace counts too, as it did for the
    /// grant-key tokenizer, so a no-break space between words still splits
    /// them for the checks.
    private static func blankWidth(_ bytes: [UInt8], at index: Int, continues: Bool) -> Int {
        let byte = bytes[index]
        if continues, byte == backslash, index + 1 < bytes.count, bytes[index + 1] == newline { return 2 }
        if byte < 0x80 {
            switch byte {
            case 9, 10, 11, 12, 13, 32: return 1
            default: return 0
            }
        }
        var iterator = bytes[index...].makeIterator()
        var decoder = UTF8()
        guard case .scalarValue(let scalar) = decoder.decode(&iterator), scalar.properties.isWhitespace else { return 0 }
        return String(scalar).utf8.count
    }

    /// The run's text after bash quote removal; `$(…)`, backticks and
    /// `$'…'` bodies stay as written, and `$'…'` keeps its `$`.
    private static func decode(_ bytes: [UInt8], _ start: Int, _ end: Int) -> (lexeme: String, quoted: Bool, ansiC: Bool) {
        var out: [UInt8] = []
        var quoted = false
        var ansiC = false
        var index = start
        func next(_ at: Int) -> UInt8? { at + 1 < end ? bytes[at + 1] : nil }
        while index < end {
            let byte = bytes[index]
            if byte == backslash {
                // Outside quotes a backslash quotes the next character and
                // is removed; before a newline both go. With nothing after
                // it (the end of the input, or of a comment line) it is a
                // literal backslash.
                if let escaped = next(index) {
                    if escaped != newline {
                        quoted = true
                        out.append(escaped)
                    }
                } else {
                    out.append(byte)
                }
                index += 2
            } else if byte == singleQuote {
                quoted = true
                index += 1
                while index < end, bytes[index] != singleQuote {
                    out.append(bytes[index])
                    index += 1
                }
                index += 1
            } else if byte == doubleQuote {
                quoted = true
                index += 1
                while index < end, bytes[index] != doubleQuote {
                    let inner = bytes[index]
                    if inner == backslash {
                        // Inside double quotes a backslash is removed only
                        // before `$`, a backtick, `"`, `\` or a newline.
                        switch next(index) {
                        case newline?:
                            break
                        case dollar?, backtick?, doubleQuote?, backslash?:
                            out.append(bytes[index + 1])
                        default:
                            out += bytes[index..<min(index + 2, end)]
                        }
                        index += 2
                    } else if inner == dollar, next(index) == openParen {
                        let close = skipParens(bytes, from: index + 1, end: end)
                        out += bytes[index..<close]
                        index = close
                    } else if inner == backtick {
                        let close = skipBacktick(bytes, from: index, end: end)
                        out += bytes[index..<close]
                        index = close
                    } else {
                        out.append(inner)
                        index += 1
                    }
                }
                index += 1
            } else if byte == dollar, next(index) == openParen {
                let close = skipParens(bytes, from: index + 1, end: end)
                out += bytes[index..<close]
                index = close
            } else if byte == dollar, next(index) == singleQuote {
                quoted = true
                ansiC = true
                out.append(dollar)
                index += 2
                while index < end, bytes[index] != singleQuote {
                    out += bytes[index..<min(index + (bytes[index] == backslash ? 2 : 1), end)]
                    index += bytes[index] == backslash ? 2 : 1
                }
                index += 1
            } else if byte == backtick {
                let close = skipBacktick(bytes, from: index, end: end)
                out += bytes[index..<close]
                index = close
            } else {
                out.append(byte)
                index += 1
            }
        }
        return (String(decoding: out, as: UTF8.self), quoted, ansiC)
    }

    /// The index after the `)` that closes the `(` at `open`, reading quotes,
    /// escapes and backticks inside; `end` when it is not closed.
    private static func skipParens(_ bytes: [UInt8], from open: Int, end: Int) -> Int {
        var depth = 0
        var index = open
        while index < end {
            let byte = bytes[index]
            if byte == backslash {
                index += 2
                continue
            }
            if byte == singleQuote {
                index += 1
                while index < end, bytes[index] != singleQuote { index += 1 }
            } else if byte == doubleQuote {
                index += 1
                while index < end, bytes[index] != doubleQuote {
                    index += bytes[index] == backslash ? 2 : 1
                }
            } else if byte == backtick {
                index = skipBacktick(bytes, from: index, end: end) - 1
            } else if byte == openParen {
                depth += 1
            } else if byte == closeParen {
                depth -= 1
                if depth == 0 { return index + 1 }
            }
            index += 1
        }
        return end
    }

    /// The index after the backtick that closes the one at `open`.
    private static func skipBacktick(_ bytes: [UInt8], from open: Int, end: Int) -> Int {
        var index = open + 1
        while index < end, bytes[index] != backtick {
            index += bytes[index] == backslash ? 2 : 1
        }
        return min(index + 1, end)
    }

    /// Calls `mark` with the span of every comment, compound bodies included.
    private static func markComments(_ script: ShellSyntax.Script, _ mark: (ShellSyntax.Span) -> Void) {
        script.comments.forEach(mark)
        for list in script.lists {
            for pipeline in list.pipelines {
                for command in pipeline.commands {
                    switch command {
                    case .simple: break
                    case .subshell(let body, _), .group(let body, _), .function(_, let body, _):
                        markComments(body, mark)
                    case .compound(_, _, let parts, _):
                        parts.forEach { markComments($0, mark) }
                    }
                }
            }
        }
    }

    /// Calls `mark` with the span of every word, assignment and redirect
    /// target the parse found, compound bodies included. Words inside a
    /// substitution lie inside the outer word's span.
    private static func markWords(_ script: ShellSyntax.Script, _ mark: (ShellSyntax.Span) -> Void) {
        for list in script.lists {
            for pipeline in list.pipelines {
                for command in pipeline.commands {
                    markWords(command, mark)
                }
            }
        }
    }

    private static func markWords(_ command: ShellSyntax.Command, _ mark: (ShellSyntax.Span) -> Void) {
        func redirects(_ redirects: [ShellSyntax.Redirect]) {
            for redirect in redirects {
                if let target = redirect.target { mark(target.span) }
            }
        }
        switch command {
        case .simple(let simple):
            for assignment in simple.assignments {
                if let array = assignment.array {
                    array.forEach { mark($0.span) }
                } else {
                    mark(assignment.span)
                }
            }
            simple.words.forEach { mark($0.span) }
            redirects(simple.redirects)
        case .subshell(let body, let bounds), .group(let body, let bounds), .function(_, let body, let bounds):
            markWords(body, mark)
            redirects(bounds.redirects)
        case .compound(_, let words, let parts, let bounds):
            words.forEach { mark($0.span) }
            parts.forEach { markWords($0, mark) }
            redirects(bounds.redirects)
        }
    }
}

/// Tokens of the last few long texts (`RecentAnswers`).
private let recentTokens = Locked(RecentAnswers<[ShellPipeline.Token]>())
