/// The command grammar: scripts, and-or lists, pipelines, simple and
/// compound commands, redirects and heredoc bodies. Words are read in
/// ShellSyntax+Words.swift.
///
/// Recursion is bounded: every nested script, quote, brace and parameter
/// passes `enter()`, which stops the parse at `budget.maxDepth` and records
/// `.limit`. Every loop either consumes a byte or ends, so the parse is
/// linear apart from bounded brace backtracking.
extension ShellSyntax {
    struct Parser {
        let bytes: [UInt8]
        let budget: ParseBudget
        var index = 0
        var end: Int
        var depth = 0
        var nodes = 0
        /// The budget ran out: the rest of the text was not read.
        var exhausted = false
        var sites: [Unresolved] = []
        var ambiguous = false
        /// Open `(`/`$(`/`<(`: a `)` in command position closes the innermost.
        var parenDepth = 0
        /// Inside `$(…)`, `<(…)` or `>(…)`: bash ends a heredoc there at
        /// `EOF)` too.
        var inSubstitution = false
        /// Open `{` groups: a `}` in command position closes the innermost.
        var braceGroups = 0
        /// Open `case` items: `;;`, `;&`, `;;&` end an item body.
        var caseDepth = 0
        /// Reserved words that close an open compound command.
        var keywordStops: [Set<String>] = []
        var commentStack: [[Span]] = []
        var pending: [PendingHeredoc] = []
        var bodies: [Int: Heredoc] = [:]
        var nextHeredoc = 0
        /// Offset of `bytes` in the original text.
        var spanBase = 0
        /// Set when `bytes` is not a slice of the original text (a backtick
        /// body with escapes removed): every span is this one.
        var spanClamp: Span?
        /// `{` positions already known not to start a brace expansion.
        var failedBraces: Set<Int> = []
        /// Open `"…"` around `index`, those outside a substitution included.
        var quoteDepth = 0
        var quotes = QuoteMap()

        init(_ bytes: [UInt8], budget: ParseBudget) {
            self.bytes = bytes
            self.budget = budget
            end = bytes.count
        }
    }

    struct PendingHeredoc {
        var ordinal: Int
        var delimiter: [UInt8]
        var stripsTabs: Bool
        var quoted: Bool
    }
}

// MARK: - Bytes

extension ShellSyntax.Parser {
    static let space = UInt8(ascii: " ")
    static let tab = UInt8(ascii: "\t")
    static let newline = UInt8(ascii: "\n")
    static let semicolon = UInt8(ascii: ";")
    static let ampersand = UInt8(ascii: "&")
    static let bar = UInt8(ascii: "|")
    static let openParen = UInt8(ascii: "(")
    static let closeParen = UInt8(ascii: ")")
    static let less = UInt8(ascii: "<")
    static let greater = UInt8(ascii: ">")
    static let backslash = UInt8(ascii: "\\")
    static let singleQuote = UInt8(ascii: "'")
    static let doubleQuote = UInt8(ascii: "\"")
    static let dollar = UInt8(ascii: "$")
    static let backtick = UInt8(ascii: "`")
    static let openBrace = UInt8(ascii: "{")
    static let closeBrace = UInt8(ascii: "}")
    static let openBracket = UInt8(ascii: "[")
    static let closeBracket = UInt8(ascii: "]")
    static let hash = UInt8(ascii: "#")
    static let comma = UInt8(ascii: ",")
    static let equals = UInt8(ascii: "=")
    static let tilde = UInt8(ascii: "~")
    static let star = UInt8(ascii: "*")
    static let question = UInt8(ascii: "?")
    static let colon = UInt8(ascii: ":")
    static let slash = UInt8(ascii: "/")
    static let bang = UInt8(ascii: "!")
    static let caret = UInt8(ascii: "^")
    static let percent = UInt8(ascii: "%")
    static let plus = UInt8(ascii: "+")
    static let minus = UInt8(ascii: "-")
    static let dot = UInt8(ascii: ".")
    static let underscore = UInt8(ascii: "_")
    static let at = UInt8(ascii: "@")

    static let reservedWords: Set<String> = [
        "if", "then", "elif", "else", "fi", "do", "done", "case", "esac", "while", "until", "for",
        "select", "function", "{", "}", "!", "[[", "]]", "in",
    ]

    /// Bytes that end an unquoted word: blanks, newline and `|&;()<>`.
    static func isMeta(_ byte: UInt8) -> Bool {
        switch byte {
        case space, tab, newline, bar, ampersand, semicolon, openParen, closeParen, less, greater: true
        default: false
        }
    }

    static func isDigit(_ byte: UInt8) -> Bool { byte >= 0x30 && byte <= 0x39 }

    static func isNameStart(_ byte: UInt8) -> Bool {
        (byte >= 0x41 && byte <= 0x5A) || (byte >= 0x61 && byte <= 0x7A) || byte == underscore
    }

    static func isNameByte(_ byte: UInt8) -> Bool { isNameStart(byte) || isDigit(byte) }

    /// `$@ $* $# $? $$ $! $-`
    static func isSpecialParameter(_ byte: UInt8) -> Bool {
        byte == at || byte == star || byte == hash || byte == question || byte == dollar || byte == bang
            || byte == minus
    }

    func peek(_ position: Int) -> UInt8? {
        position < end && position >= 0 ? bytes[position] : nil
    }

    func text(_ from: Int, _ to: Int) -> String {
        let lower = min(max(0, from), end)
        let upper = min(max(lower, to), end)
        return String(decoding: bytes[lower..<upper], as: UTF8.self)
    }

    func span(_ from: Int, _ to: Int) -> ShellSyntax.Span {
        if let spanClamp { return spanClamp }
        return ShellSyntax.Span((spanBase + from)..<(spanBase + max(from, to)))
    }

    /// Width of the UTF-8 scalar at `position`, counting only the
    /// continuation bytes actually present.
    func scalarWidth(at position: Int) -> Int {
        guard let lead = peek(position) else { return 1 }
        let expected: Int
        switch lead {
        case 0xC0...0xDF: expected = 2
        case 0xE0...0xEF: expected = 3
        case 0xF0...0xFF: expected = 4
        default: return 1
        }
        var width = 1
        while width < expected, let next = peek(position + width), next & 0xC0 == 0x80 {
            width += 1
        }
        return width
    }

    /// First position at or after `position` that does not start a `\` + newline.
    func skippingContinuations(_ position: Int) -> Int {
        var at = position
        while at + 1 < end, bytes[at] == Self.backslash, bytes[at + 1] == Self.newline {
            at += 2
        }
        return at
    }

    /// End of `op` when it starts at `index`, allowing line continuations
    /// between its bytes (bash removes them before it reads operators).
    func match(_ op: [UInt8]) -> Int? {
        var at = index
        for (offset, byte) in op.enumerated() {
            if offset > 0 { at = skippingContinuations(at) }
            guard at < end, bytes[at] == byte else { return nil }
            at += 1
        }
        return at
    }

    static let andAnd: [UInt8] = Array("&&".utf8)
    static let orOr: [UInt8] = Array("||".utf8)
    static let caseFallThroughTest: [UInt8] = Array(";;&".utf8)
    static let caseBreak: [UInt8] = Array(";;".utf8)
    static let caseFallThrough: [UInt8] = Array(";&".utf8)
}

// MARK: - Bookkeeping

extension ShellSyntax.Parser {
    mutating func recordSyntax(at position: Int) {
        sites.append(ShellSyntax.Unresolved(.syntax, span(position, min(position + 1, end))))
    }

    /// Stops the parse: the rest of the text is unread and the result partial.
    mutating func hitLimit() {
        guard exhausted == false else { return }
        exhausted = true
        sites.append(ShellSyntax.Unresolved(.limit, span(index, end)))
        index = end
    }

    mutating func enter() -> Bool {
        depth += 1
        if depth > budget.maxDepth { hitLimit() }
        return exhausted == false
    }

    mutating func leave() {
        depth -= 1
    }

    mutating func countNode() {
        nodes += 1
        if nodes > budget.maxNodes { hitLimit() }
    }

    mutating func skipStray() {
        index = min(end, index + scalarWidth(at: index))
    }

    /// Blanks and line continuations.
    mutating func skipBlanks() {
        while index < end {
            let byte = bytes[index]
            if byte == Self.space || byte == Self.tab {
                index += 1
            } else if byte == Self.backslash, peek(index + 1) == Self.newline {
                index += 2
            } else {
                break
            }
        }
    }

    /// Blanks, then a `#` comment up to (not including) its newline.
    mutating func skipBlanksAndComment() {
        skipBlanks()
        guard index < end, bytes[index] == Self.hash else { return }
        let start = index
        while index < end, bytes[index] != Self.newline {
            index += 1
        }
        if commentStack.isEmpty == false {
            commentStack[commentStack.count - 1].append(span(start, index))
        }
    }

    mutating func consumeNewline() {
        index += 1
        if pending.isEmpty == false { readPendingHeredocs() }
    }

    /// Blanks, comments and newlines (reading any heredoc bodies due).
    mutating func skipLinebreaks() {
        while exhausted == false {
            skipBlanksAndComment()
            guard index < end, bytes[index] == Self.newline else { return }
            consumeNewline()
        }
    }

    /// The reserved word at `index`, when the whole unquoted word is one.
    func reservedWord() -> String? {
        var at = index
        while at < end, Self.isMeta(bytes[at]) == false {
            at += 1
            if at - index > 8 { return nil }
        }
        guard at > index else { return nil }
        let word = text(index, at)
        return Self.reservedWords.contains(word) ? word : nil
    }

    /// At a closer of an enclosing construct, in command position.
    func atCloser() -> Bool {
        guard index < end else { return true }
        let byte = bytes[index]
        if byte == Self.closeParen { return parenDepth > 0 }
        if caseDepth > 0, byte == Self.semicolon,
           let next = peek(index + 1), next == Self.semicolon || next == Self.ampersand
        {
            return true
        }
        guard let word = reservedWord() else { return false }
        if word == "}" { return braceGroups > 0 }
        return keywordStops.contains { $0.contains(word) }
    }

    mutating func expect(_ keyword: String) -> Bool {
        if reservedWord() == keyword {
            index += keyword.utf8.count
            return true
        }
        recordSyntax(at: index)
        return false
    }
}

// MARK: - Scripts, lists, pipelines

extension ShellSyntax.Parser {
    /// The whole text: a script, then any heredoc bodies still due.
    mutating func parseAll() -> ShellSyntax.Script {
        var script = parseScript()
        while index < end, exhausted == false {
            // A closer with nothing open: read on, leniently.
            recordSyntax(at: index)
            skipStray()
            let more = parseScript()
            script.lists += more.lists
            script.comments += more.comments
        }
        if pending.isEmpty == false { readPendingHeredocs() }
        if bodies.isEmpty == false {
            let table = self.bodies
            ShellSyntax.rewriteRedirects(in: &script) { redirect in
                if let ordinal = redirect.heredoc?.ordinal, let body = table[ordinal] {
                    redirect.heredoc = body
                }
            }
        }
        return script
    }

    mutating func parseScript() -> ShellSyntax.Script {
        commentStack.append([])
        var lists: [ShellSyntax.AndOrList] = []
        if enter() {
            while exhausted == false {
                skipLinebreaks()
                guard index < end, atCloser() == false else { break }
                let start = index
                if var list = parseAndOr() {
                    skipBlanksAndComment()
                    if index < end, bytes[index] == Self.ampersand,
                       peek(index + 1) != Self.ampersand, peek(index + 1) != Self.greater
                    {
                        list.background = true
                        index += 1
                    } else if index < end, bytes[index] == Self.semicolon, atCloser() == false {
                        index += 1
                    } else if index < end, bytes[index] != Self.newline, bytes[index] != Self.closeParen,
                              atCloser() == false
                    {
                        // `cmd((…))`: a command starts with no separator.
                        recordSyntax(at: index)
                    }
                    lists.append(list)
                }
                if index == start {
                    // A stray operator where a command should start.
                    recordSyntax(at: index)
                    skipStray()
                }
            }
        }
        leave()
        let comments = commentStack.removeLast()
        return ShellSyntax.Script(lists: lists, comments: comments)
    }

    mutating func parseAndOr() -> ShellSyntax.AndOrList? {
        guard let first = parsePipeline() else { return nil }
        var list = ShellSyntax.AndOrList(first: first)
        while exhausted == false {
            skipBlanks()
            let connector: ShellSyntax.Connector
            if let after = match(Self.andAnd) {
                connector = .and
                index = after
            } else if let after = match(Self.orOr) {
                connector = .or
                index = after
            } else {
                break
            }
            skipLinebreaks()
            guard let next = parsePipeline() else {
                recordSyntax(at: index)
                break
            }
            list.rest.append(ShellSyntax.Link(connector, next))
        }
        return list
    }

    mutating func parsePipeline() -> ShellSyntax.Pipeline? {
        skipBlanks()
        let start = index
        var negated = false
        while reservedWord() == "!" {
            negated.toggle()
            index += 1
            skipBlanks()
        }
        guard let first = parseCommand() else {
            if index != start { recordSyntax(at: index) }
            return nil
        }
        var pipeline = ShellSyntax.Pipeline(negated: negated, commands: [first])
        while exhausted == false {
            skipBlanks()
            guard index < end, bytes[index] == Self.bar,
                  peek(skippingContinuations(index + 1)) != Self.bar
            else { break }
            index += 1
            if peek(index) == Self.ampersand { index += 1 }
            skipLinebreaks()
            guard let next = parseCommand() else {
                recordSyntax(at: index)
                break
            }
            pipeline.commands.append(next)
        }
        return pipeline
    }
}

// MARK: - Commands

extension ShellSyntax.Parser {
    mutating func parseCommand() -> ShellSyntax.Command? {
        skipBlanks()
        guard exhausted == false, index < end, atCloser() == false else { return nil }
        countNode()
        if bytes[index] == Self.openParen {
            if peek(index + 1) == Self.openParen, let close = arithmeticClose(from: index + 2) {
                return arithmeticCommand(closingAt: close)
            }
            return parseSubshell()
        }
        if let word = reservedWord() {
            switch word {
            case "{": return parseGroup()
            case "if": return parseIf()
            case "while", "until": return parseLoop(word)
            case "for", "select": return parseFor(word)
            case "case": return parseCase()
            case "function": return parseFunctionKeyword()
            case "[[": return parseDoubleBracket()
            case "}", "then", "elif", "else", "fi", "do", "done", "esac": recordSyntax(at: index)
            default: break
            }
        }
        return parseSimple()
    }

    mutating func parseSimple() -> ShellSyntax.Command? {
        let start = index
        var simple = ShellSyntax.SimpleCommand(words: [], span: span(start, start))
        var last = index
        while exhausted == false {
            skipBlanksAndComment()
            guard index < end else { break }
            let byte = bytes[index]
            let processSubstitution = (byte == Self.less || byte == Self.greater) && peek(index + 1) == Self.openParen
            if processSubstitution == false {
                if let redirect = parseRedirect() {
                    simple.redirects.append(redirect)
                    last = index
                    continue
                }
                if Self.isMeta(byte) {
                    if byte == Self.openParen, simple.words.count == 1, simple.assignments.isEmpty,
                       simple.redirects.isEmpty, let name = simple.words[0].staticText,
                       let definition = parseFunctionDefinition(name: name, start: start)
                    {
                        // Bash reads `'f'() …` as a definition, then refuses
                        // the quoted name when it runs.
                        if simple.words[0].parts.count != 1 || simple.words[0].parts.first != .literal(name) {
                            recordSyntax(at: start)
                        }
                        return definition
                    }
                    break
                }
                if simple.words.isEmpty, let assignment = parseAssignment() {
                    simple.assignments.append(assignment)
                    last = index
                    continue
                }
            }
            guard let word = parseWord(.command) else { break }
            if braceGroups > 0, simple.words.isEmpty == false, word.parts == [.literal("}")] {
                // zsh closes the group here; bash reads an argument.
                ambiguous = true
            }
            simple.words.append(word)
            last = index
        }
        guard simple.words.isEmpty == false || simple.assignments.isEmpty == false
            || simple.redirects.isEmpty == false
        else { return nil }
        simple.span = span(start, last)
        return .simple(simple)
    }

    /// `name ( )` then the body, after the name was read as a word.
    mutating func parseFunctionDefinition(name: String, start: Int) -> ShellSyntax.Command? {
        var at = index + 1
        while at < end, bytes[at] == Self.space || bytes[at] == Self.tab {
            at += 1
        }
        guard peek(at) == Self.closeParen else { return nil }
        index = at + 1
        return functionBody(name: name, start: start)
    }

    mutating func functionBody(name: String, start: Int) -> ShellSyntax.Command {
        skipLinebreaks()
        guard let body = parseCommand() else {
            recordSyntax(at: index)
            return .function(name: name, body: ShellSyntax.Script(), ShellSyntax.Bounds(span: span(start, index)))
        }
        if case .simple = body { recordSyntax(at: index) }
        let script = ShellSyntax.Script(lists: [ShellSyntax.AndOrList(first: ShellSyntax.Pipeline(commands: [body]))])
        return .function(name: name, body: script, ShellSyntax.Bounds(span: span(start, index)))
    }

    mutating func parseFunctionKeyword() -> ShellSyntax.Command {
        let start = index
        index += "function".utf8.count
        skipBlanks()
        let nameStart = index
        let nameWord = parseWord(.command)
        let name = nameWord.map { $0.staticText ?? ShellSyntax.renderParts($0.parts) } ?? ""
        // Bash refuses a quoted or expanded name when the definition runs.
        if name.isEmpty || nameWord?.parts != [.literal(name)] { recordSyntax(at: nameStart) }
        skipBlanks()
        if peek(index) == Self.openParen {
            var at = index + 1
            while at < end, bytes[at] == Self.space || bytes[at] == Self.tab {
                at += 1
            }
            if peek(at) == Self.closeParen {
                index = at + 1
            } else {
                recordSyntax(at: index)
            }
        }
        return functionBody(name: name, start: start)
    }

    mutating func trailingRedirects(start: Int) -> ShellSyntax.Bounds {
        var redirects: [ShellSyntax.Redirect] = []
        var last = index
        while exhausted == false {
            skipBlanks()
            guard let redirect = parseRedirect() else { break }
            redirects.append(redirect)
            last = index
        }
        index = last
        return ShellSyntax.Bounds(span: span(start, last), redirects: redirects)
    }

    mutating func parseSubshell() -> ShellSyntax.Command {
        let start = index
        index += 1
        parenDepth += 1
        let body = parseScript()
        parenDepth -= 1
        if peek(index) == Self.closeParen {
            index += 1
        } else {
            recordSyntax(at: start)
        }
        requireCommands(body)
        return .subshell(body, trailingRedirects(start: start))
    }

    mutating func parseGroup() -> ShellSyntax.Command {
        let start = index
        index += 1
        braceGroups += 1
        let body = parseScript()
        braceGroups -= 1
        if reservedWord() == "}" {
            index += 1
        } else {
            recordSyntax(at: start)
        }
        requireCommands(body)
        return .group(body, trailingRedirects(start: start))
    }

    mutating func script(until keywords: Set<String>) -> ShellSyntax.Script {
        keywordStops.append(keywords)
        let script = parseScript()
        keywordStops.removeLast()
        requireCommands(script)
        return script
    }

    /// Bash refuses an empty `( )`, `{ }` or compound body.
    mutating func requireCommands(_ script: ShellSyntax.Script) {
        if script.lists.isEmpty { recordSyntax(at: index) }
    }

    mutating func parseIf() -> ShellSyntax.Command {
        let start = index
        index += 2
        var parts = [script(until: ["then"])]
        if expect("then") {
            parts.append(script(until: ["elif", "else", "fi"]))
            while exhausted == false {
                if reservedWord() == "elif" {
                    index += 4
                    parts.append(script(until: ["then"]))
                    guard expect("then") else { break }
                    parts.append(script(until: ["elif", "else", "fi"]))
                } else if reservedWord() == "else" {
                    index += 4
                    parts.append(script(until: ["fi"]))
                    _ = expect("fi")
                    break
                } else {
                    _ = expect("fi")
                    break
                }
            }
        }
        return .compound(keyword: "if", words: [], parts: parts, trailingRedirects(start: start))
    }

    mutating func parseLoop(_ keyword: String) -> ShellSyntax.Command {
        let start = index
        index += keyword.utf8.count
        var parts = [script(until: ["do"])]
        if expect("do") {
            parts.append(script(until: ["done"]))
            _ = expect("done")
        }
        return .compound(keyword: keyword, words: [], parts: parts, trailingRedirects(start: start))
    }

    mutating func parseFor(_ keyword: String) -> ShellSyntax.Command {
        let start = index
        index += keyword.utf8.count
        skipBlanks()
        var words: [ShellSyntax.Word] = []
        if peek(index) == Self.openParen, peek(index + 1) == Self.openParen {
            let open = index
            if let close = arithmeticClose(from: index + 2) {
                let arithmetic = ShellSyntax.WordPart.arithmetic(
                    text(open + 2, close), expansions: expansions(from: open + 2, to: close))
                words.append(ShellSyntax.Word(parts: [arithmetic], span: span(open, close + 2)))
                index = close + 2
            } else {
                recordSyntax(at: open)
            }
        } else if let name = parseWord(.command) {
            words.append(name)
            skipLinebreaks()
            if reservedWord() == "in" {
                let inStart = index
                index += 2
                words.append(ShellSyntax.Word(parts: [.literal("in")], span: span(inStart, index)))
                while exhausted == false {
                    skipBlanksAndComment()
                    guard index < end, Self.isMeta(bytes[index]) == false
                        || ((bytes[index] == Self.less || bytes[index] == Self.greater)
                            && peek(index + 1) == Self.openParen),
                        let word = parseWord(.command)
                    else { break }
                    words.append(word)
                }
            }
        } else {
            recordSyntax(at: index)
        }
        skipBlanksAndComment()
        if peek(index) == Self.semicolon { index += 1 }
        skipLinebreaks()
        var parts: [ShellSyntax.Script] = []
        var groupRedirects: [ShellSyntax.Redirect] = []
        if reservedWord() == "do" {
            index += 2
            parts.append(script(until: ["done"]))
            _ = expect("done")
        } else if reservedWord() == "{", case .group(let body, let bounds) = parseGroup() {
            // `parseGroup` already read the redirects after `}`.
            parts.append(body)
            groupRedirects = bounds.redirects
        } else {
            recordSyntax(at: index)
        }
        var bounds = trailingRedirects(start: start)
        bounds.redirects = groupRedirects + bounds.redirects
        return .compound(keyword: keyword, words: words, parts: parts, bounds)
    }

    mutating func parseCase() -> ShellSyntax.Command {
        let start = index
        index += 4
        skipBlanks()
        var words: [ShellSyntax.Word] = []
        var parts: [ShellSyntax.Script] = []
        if let subject = parseWord(.command) {
            words.append(subject)
        } else {
            recordSyntax(at: index)
        }
        skipLinebreaks()
        guard expect("in") else {
            return .compound(keyword: "case", words: words, parts: parts, trailingRedirects(start: start))
        }
        caseDepth += 1
        keywordStops.append(["esac"])
        while exhausted == false {
            skipLinebreaks()
            guard index < end else {
                recordSyntax(at: start)
                break
            }
            if reservedWord() == "esac" {
                index += 4
                break
            }
            if bytes[index] == Self.closeParen, parenDepth > 0 {
                recordSyntax(at: start)
                break
            }
            let itemStart = index
            if bytes[index] == Self.openParen { index += 1 }
            var pattern: [ShellSyntax.WordPart] = []
            skipBlanks()
            let patternStart = index
            var patternEnd = index
            while exhausted == false {
                skipBlanks()
                // A `#` that starts a pattern word starts a comment in
                // bash (`(#x)`), so the pattern is never closed.
                if peek(index) == Self.hash {
                    recordSyntax(at: index)
                    break
                }
                guard let word = parseWord(.command) else { break }
                pattern += word.parts
                patternEnd = index
                skipBlanks()
                guard peek(index) == Self.bar else { break }
                index += 1
                pattern.append(.literal("|"))
            }
            skipBlanks()
            if peek(index) == Self.closeParen {
                index += 1
            } else {
                recordSyntax(at: index)
            }
            words.append(ShellSyntax.Word(parts: ShellSyntax.coalesced(pattern), span: span(patternStart, patternEnd)))
            parts.append(parseScript())
            skipBlanksAndComment()
            if let after = match(Self.caseFallThroughTest) ?? match(Self.caseBreak) ?? match(Self.caseFallThrough) {
                index = after
            }
            if index == itemStart {
                recordSyntax(at: index)
                skipStray()
            }
        }
        keywordStops.removeLast()
        caseDepth -= 1
        return .compound(keyword: "case", words: words, parts: parts, trailingRedirects(start: start))
    }

    mutating func parseDoubleBracket() -> ShellSyntax.Command {
        let start = index
        index += 2
        var words: [ShellSyntax.Word] = []
        var wordsUntil = start
        while exhausted == false {
            skipBlanks()
            // A comment, and the test goes on below it. With `]]` behind the
            // `#` it stays words: bash skips them, another shell may not.
            if index >= wordsUntil, index < end, bytes[index] == Self.hash {
                let lineEnd = bytes[index..<end].firstIndex(of: Self.newline) ?? end
                if text(index, lineEnd).contains("]]") { wordsUntil = lineEnd } else { skipBlanksAndComment() }
            }
            guard index < end else {
                recordSyntax(at: start)
                break
            }
            let byte = bytes[index]
            if byte == Self.newline {
                consumeNewline()
                continue
            }
            if reservedWord() == "]]" {
                index += 2
                break
            }
            if Self.isMeta(byte) {
                // `&&`, `||`, `<`, `>`, `(`, `)` are test operators here.
                let operatorStart = index
                index += 1
                if (byte == Self.ampersand || byte == Self.bar), peek(index) == byte { index += 1 }
                words.append(ShellSyntax.Word(parts: [.literal(text(operatorStart, index))], span: span(operatorStart, index)))
                continue
            }
            guard let word = parseWord(.command) else {
                recordSyntax(at: index)
                skipStray()
                continue
            }
            words.append(word)
        }
        return .compound(keyword: "[[", words: words, parts: [], trailingRedirects(start: start))
    }

    /// `(( … ))` at `index`, its closing `))` at `close`.
    mutating func arithmeticCommand(closingAt close: Int) -> ShellSyntax.Command {
        let start = index
        let arithmetic = ShellSyntax.WordPart.arithmetic(
            text(start + 2, close), expansions: expansions(from: start + 2, to: close))
        let word = ShellSyntax.Word(parts: [arithmetic], span: span(start, close + 2))
        index = close + 2
        return .compound(keyword: "((", words: [word], parts: [], trailingRedirects(start: start))
    }

    /// Position of the `))` that closes an arithmetic expression whose text
    /// starts at `from`, or nil when the parentheses close as a plain `)`
    /// first (`$( (cmd) )` is a substitution holding a subshell).
    func arithmeticClose(from: Int) -> Int? {
        var at = from
        var depth = 0
        while at < end {
            let byte = bytes[at]
            if byte == Self.singleQuote || byte == Self.doubleQuote {
                at += 1
                while at < end, bytes[at] != byte {
                    at += bytes[at] == Self.backslash && byte == Self.doubleQuote ? 2 : 1
                }
            } else if byte == Self.openParen {
                depth += 1
            } else if byte == Self.closeParen {
                if depth == 0 { return peek(at + 1) == Self.closeParen ? at : nil }
                depth -= 1
            }
            at += 1
        }
        return nil
    }
}
