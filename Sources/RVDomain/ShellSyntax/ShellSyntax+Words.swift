import Foundation
/// Words: quotes, escapes, expansions, braces, globs, assignments,
/// redirects and heredoc bodies.
extension ShellSyntax.Parser {
    enum WordContext: Equatable {
        /// A command word: braces, globs and a leading tilde apply.
        case command
        /// An assignment value: no braces or globs; tilde after `=` and `:`.
        case assignment
        /// One alternative inside `{…}`: ends at a top-level `,` or `}`.
        case braceAlternative
        /// The text after a `${name` operator: ends at `}`; blanks are text.
        case operand
        /// The text after `-` `=` `?` `+` (with or without `:`) in a
        /// `${name…}` inside double quotes or a heredoc body. Bash keeps a
        /// single quote there as a literal byte and still expands what
        /// follows it: `"${u:-'$(cmd)'}"` runs `cmd`.
        case quotedOperand
        /// A heredoc delimiter: quotes count, expansions are text.
        case delimiter

        var expandsBraces: Bool { self == .command || self == .braceAlternative }
        var expandsGlobs: Bool { self == .command || self == .braceAlternative }
        var expands: Bool { self != .delimiter }
    }

    mutating func parseWord(_ context: WordContext) -> ShellSyntax.Word? {
        let start = index
        countNode()
        guard let parts = scanParts(context), index > start else { return nil }
        return ShellSyntax.Word(parts: ShellSyntax.coalesced(parts), span: span(start, index))
    }

    /// Reads parts until the word ends. Nil only for a brace alternative
    /// that never reaches its `,` or `}`.
    mutating func scanParts(_ context: WordContext) -> [ShellSyntax.WordPart]? {
        var parts: [ShellSyntax.WordPart] = []
        let wordStart = index
        while index < end, exhausted == false {
            let byte = bytes[index]
            switch context {
            case .operand, .quotedOperand:
                if byte == Self.closeBrace { return parts }
            case .braceAlternative:
                if byte == Self.comma || byte == Self.closeBrace { return parts }
                if Self.isMeta(byte) { return nil }
            case .command, .assignment, .delimiter:
                if Self.isMeta(byte) {
                    let opensProcess = context == .command && (byte == Self.less || byte == Self.greater)
                        && peek(index + 1) == Self.openParen
                    guard opensProcess else { return parts }
                }
            }
            if byte == Self.backslash {
                parts.append(scanBackslash())
            } else if byte == Self.singleQuote, context != .quotedOperand {
                parts.append(scanSingleQuoted())
            } else if byte == Self.doubleQuote {
                parts.append(scanDoubleQuoted(inOperand: context == .operand || context == .quotedOperand))
            } else if byte == Self.dollar, context.expands {
                parts.append(scanDollar(quoted: false))
            } else if byte == Self.backtick, context.expands {
                parts.append(scanBacktick(quoted: false))
            } else if (byte == Self.less || byte == Self.greater), context == .command, peek(index + 1) == Self.openParen {
                parts.append(scanProcessSubstitution(out: byte == Self.greater))
            } else if byte == Self.equals, context == .command, index == wordStart, peek(index + 1) == Self.openParen {
                // zsh `=(cmd)`: a temp file holding the command's output.
                parts.append(scanProcessSubstitution(out: false))
            } else if byte == Self.openBrace, context.expandsBraces {
                if let brace = tryBrace() {
                    parts.append(brace)
                } else if exhausted == false {
                    parts.append(.literal("{"))
                    index += 1
                }
            } else if (byte == Self.star || byte == Self.question), context.expandsGlobs {
                parts.append(.glob(text(index, index + 1)))
                index += 1
            } else if byte == Self.openBracket, context.expandsGlobs, let glob = tryBracketGlob() {
                parts.append(glob)
            } else if byte == Self.tilde, startsTilde(context, wordStart: wordStart) {
                parts.append(scanTilde(context))
            } else {
                parts.append(scanLiteralRun(context))
            }
        }
        return context == .braceAlternative ? nil : parts
    }

    func stopsLiteral(_ byte: UInt8, _ context: WordContext, at position: Int) -> Bool {
        if byte == Self.backslash || byte == Self.doubleQuote { return true }
        if byte == Self.singleQuote, context != .quotedOperand { return true }
        if context.expands, byte == Self.dollar || byte == Self.backtick { return true }
        switch context {
        case .operand, .quotedOperand:
            return byte == Self.closeBrace
        case .braceAlternative:
            if byte == Self.comma || byte == Self.closeBrace { return true }
        case .assignment:
            if byte == Self.tilde, position > 0, bytes[position - 1] == Self.colon { return true }
        case .command, .delimiter:
            break
        }
        if Self.isMeta(byte) { return true }
        if context.expandsBraces, byte == Self.openBrace { return true }
        if context.expandsGlobs, byte == Self.star || byte == Self.question || byte == Self.openBracket {
            // A `[` that opens no bracket expression is text; read past it.
            return byte != Self.openBracket || tryBracketGlobEnd(at: position) != nil
        }
        return false
    }

    mutating func scanLiteralRun(_ context: WordContext) -> ShellSyntax.WordPart {
        let start = index
        index += 1
        while index < end, stopsLiteral(bytes[index], context, at: index) == false {
            index += 1
        }
        return .literal(text(start, index))
    }

    mutating func scanBackslash() -> ShellSyntax.WordPart {
        guard index + 1 < end else {
            index += 1
            return .literal("\\")
        }
        if bytes[index + 1] == Self.newline {
            index += 2
            return .lineContinuation
        }
        if quoteDepth == 0, bytes[index + 1] == Self.doubleQuote || bytes[index + 1] == Self.singleQuote {
            markRespelled(index, index + 2, as: bytes[index + 1] == Self.doubleQuote ? "'\"'" : "\"'\"")
        }
        let width = scalarWidth(at: index + 1)
        let character = text(index + 1, index + 1 + width).first ?? "\u{FFFD}"
        index += 1 + width
        return .escaped(character)
    }

    mutating func scanSingleQuoted() -> ShellSyntax.WordPart {
        let open = index
        var close = index + 1
        while close < end, bytes[close] != Self.singleQuote {
            close += 1
        }
        guard close < end else {
            recordSyntax(at: open)
            index = end
            return .singleQuoted(text(open + 1, end))
        }
        index = close + 1
        return .singleQuoted(text(open + 1, close))
    }

    /// `inOperand`: in the operand of a `${…}`, not a word of its own.
    mutating func scanDoubleQuoted(inOperand: Bool = false) -> ShellSyntax.WordPart {
        let open = index
        index += 1
        guard enter() else {
            leave()
            return .doubleQuoted([])
        }
        quoteDepth += 1
        defer {
            leave()
            quoteDepth -= 1
            markDoubleQuoted(open, index, inOperand: inOperand)
        }
        var parts: [ShellSyntax.WordPart] = []
        while index < end, exhausted == false {
            let byte = bytes[index]
            if byte == Self.doubleQuote {
                index += 1
                return .doubleQuoted(ShellSyntax.coalesced(parts))
            }
            if byte == Self.backslash {
                if quoteDepth == 1, peek(index + 1) == Self.doubleQuote { markRespelled(index, index + 2, as: "\"'\"'\"") }
                parts.append(quotedBackslash(escapable: [Self.dollar, Self.backtick, Self.doubleQuote, Self.backslash]))
            } else if byte == Self.dollar {
                parts.append(scanDollar(quoted: true))
            } else if byte == Self.backtick {
                parts.append(scanBacktick(quoted: true))
            } else {
                let start = index
                while index < end {
                    let next = bytes[index]
                    if next == Self.doubleQuote || next == Self.backslash || next == Self.dollar || next == Self.backtick { break }
                    index += 1
                }
                parts.append(.literal(text(start, index)))
            }
        }
        if exhausted == false { recordSyntax(at: open) }
        return .doubleQuoted(ShellSyntax.coalesced(parts))
    }

    /// A backslash where only `escapable` bytes and newline are escapes.
    mutating func quotedBackslash(escapable: [UInt8]) -> ShellSyntax.WordPart {
        if let next = peek(index + 1) {
            if next == Self.newline {
                index += 2
                return .lineContinuation
            }
            if escapable.contains(next) {
                index += 2
                return .escaped(Character(Unicode.Scalar(next)))
            }
        }
        index += 1
        return .literal("\\")
    }

    /// The parameters and substitutions in raw text bash expands before it
    /// evaluates it (an arithmetic expression, an array subscript), read in
    /// place between `start` and `stop`. The scan leaves `index` as it was.
    mutating func expansions(from start: Int, to stop: Int) -> [ShellSyntax.WordPart] {
        let saved = index
        defer { index = saved }
        index = start
        var found: [ShellSyntax.WordPart] = []
        while index < stop, exhausted == false {
            switch bytes[index] {
            case Self.dollar:
                let part = scanDollar(quoted: true)
                if case .literal = part { continue }
                found.append(part)
            case Self.backtick:
                found.append(scanBacktick(quoted: true))
            case Self.backslash:
                index += 2
            default:
                index += 1
            }
        }
        // An expansion that reads past the end of its text was cut by the
        // outer scan: the parse does not know where bash ends it.
        if index > stop { recordSyntax(at: start) }
        return found
    }

    mutating func scanDollar(quoted: Bool) -> ShellSyntax.WordPart {
        let open = index
        let after = skippingContinuations(index + 1)
        guard after < end else {
            index += 1
            return .literal("$")
        }
        let byte = bytes[after]
        if quoted == false, byte == Self.singleQuote {
            return scanANSIC(open: open, quote: after)
        }
        if quoted == false, byte == Self.doubleQuote {
            // `$"…"`: a translated string, read as a double-quoted one.
            index = after
            return scanDoubleQuoted()
        }
        if byte == Self.openParen {
            let second = skippingContinuations(after + 1)
            if peek(second) == Self.openParen, let close = arithmeticClose(from: second + 1) {
                index = close + 2
                return .arithmetic(text(second + 1, close), expansions: expansions(from: second + 1, to: close))
            }
            index = after + 1
            let script = parseNestedScript(open: open)
            if quoted == false { markSubstitution(open, index) }
            return .commandSubstitution(script, backtick: false)
        }
        if byte == Self.openBrace {
            index = after + 1
            return scanBracedParameter(quoted: quoted, open: open)
        }
        guard Self.isNameStart(byte) || Self.isDigit(byte) || Self.isSpecialParameter(byte) else {
            index += 1
            return .literal("$")
        }
        // `$x` renders as `${x}`, so it costs the level that one does: at
        // the depth limit both end in a `.limit` site.
        guard enter() else {
            leave()
            return .parameter(ShellSyntax.Parameter(name: "", quoted: quoted))
        }
        defer { leave() }
        if Self.isNameStart(byte) {
            var nameEnd = after + 1
            while nameEnd < end, Self.isNameByte(bytes[nameEnd]) {
                nameEnd += 1
            }
            index = nameEnd
            return .parameter(ShellSyntax.Parameter(name: text(after, nameEnd), quoted: quoted))
        }
        index = after + 1
        return .parameter(ShellSyntax.Parameter(name: text(after, after + 1), quoted: quoted))
    }

    mutating func scanANSIC(open: Int, quote: Int) -> ShellSyntax.WordPart {
        var close = quote + 1
        while close < end, bytes[close] != Self.singleQuote {
            close += bytes[close] == Self.backslash ? 2 : 1
        }
        let rawEnd = min(close, end)
        if close >= end {
            recordSyntax(at: open)
            index = end
        } else {
            index = close + 1
        }
        let raw = Array(bytes[min(quote + 1, rawEnd)..<rawEnd])
        if quoteDepth == 0, raw.contains(Self.singleQuote), let decoded = ShellSyntax.decodeANSIC(raw) {
            markRespelled(open, index, as: ShellSyntax.quoted(decoded).replacingOccurrences(of: "'\\''", with: "'\"'\"'"))
        }
        return .ansiC(raw: String(decoding: raw, as: UTF8.self), decoded: ShellSyntax.decodeANSIC(raw))
    }

    /// The script after `$(`, `<(` or `>(`, up to its `)`. Read as a fresh
    /// parse: closers of the enclosing text do not apply inside.
    mutating func parseNestedScript(open: Int) -> ShellSyntax.Script {
        let saved = (keywordStops, caseDepth, braceGroups, parenDepth, inSubstitution)
        keywordStops = []
        caseDepth = 0
        braceGroups = 0
        parenDepth = 1
        inSubstitution = true
        let script = parseScript()
        (keywordStops, caseDepth, braceGroups, parenDepth, inSubstitution) = saved
        if peek(index) == Self.closeParen {
            index += 1
        } else {
            recordSyntax(at: open)
        }
        return script
    }

    mutating func scanProcessSubstitution(out: Bool) -> ShellSyntax.WordPart {
        let open = index
        index += 2
        return .processSubstitution(parseNestedScript(open: open), out: out)
    }

    static let parameterOperators: [String] = [
        ":-", ":=", ":?", ":+", "##", "%%", "//", "/#", "/%", "^^", ",,",
        "-", "=", "?", "+", "#", "%", "/", "^", ",", ":", "@",
    ]

    /// Operators whose operand bash reads like the surrounding double
    /// quotes, so a `'` there is text, not quoting.
    static let defaultingOperators: Set<String> = [":-", ":=", ":?", ":+", "-", "=", "?", "+"]

    mutating func scanBracedParameter(quoted: Bool, open: Int) -> ShellSyntax.WordPart {
        guard enter() else {
            leave()
            return .parameter(ShellSyntax.Parameter(name: "", quoted: quoted))
        }
        defer { leave() }
        let nameStart = index
        var prefixed = false
        if let first = peek(index), first == Self.hash || first == Self.bang,
           let next = peek(index + 1), next != Self.closeBrace
        {
            index += 1
            prefixed = true
        }
        let afterPrefix = index
        if let first = peek(index) {
            if Self.isNameStart(first) {
                while index < end, Self.isNameByte(bytes[index]) {
                    index += 1
                }
            } else if Self.isDigit(first) {
                while index < end, Self.isDigit(bytes[index]) {
                    index += 1
                }
            } else if Self.isSpecialParameter(first) {
                index += 1
            }
        }
        var subscriptExpansions: [ShellSyntax.WordPart] = []
        if peek(index) == Self.openBracket {
            let open = index
            var depth = 0
            while index < end {
                if bytes[index] == Self.openBracket { depth += 1 }
                if bytes[index] == Self.closeBracket {
                    depth -= 1
                    if depth == 0 {
                        index += 1
                        break
                    }
                }
                index += 1
            }
            subscriptExpansions = expansions(from: open + 1, to: max(open + 1, index - 1))
        }
        // `${#`…`}`, `${!$(…)}`: a length or indirection mark with no name
        // after it is a bad substitution too, and its render would join
        // the mark to what follows (`${#` + `$(` is `${#$`). Before an
        // operator the mark is the name: `${!:-}` is `$!` with a default.
        if prefixed, index == afterPrefix, markIsParameter(at: nameStart) == false { recordSyntax(at: open) }
        let name = text(nameStart, index)
        // `${}`, `${:-x}`, `${`…`}`: bash rejects a braced parameter with no
        // name ("bad substitution"). Reading on keeps the scan total, but the
        // text is not one bash runs, and a render of it would not read back
        // the same (`${` + `$(` is `${$`).
        if name.isEmpty { recordSyntax(at: open) }
        var op: String?
        var operand: [ShellSyntax.WordPart] = []
        if index < end, bytes[index] != Self.closeBrace {
            for candidate in Self.parameterOperators {
                if let after = match(Array(candidate.utf8)) {
                    op = candidate
                    index = after
                    break
                }
            }
            let keepsQuotes = quoted && op.map(Self.defaultingOperators.contains) == true
            operand = scanParts(keepsQuotes ? .quotedOperand : .operand) ?? []
        }
        if peek(index) == Self.closeBrace {
            index += 1
        } else {
            recordSyntax(at: open)
        }
        return .parameter(ShellSyntax.Parameter(
            name: name, op: op, operand: ShellSyntax.coalesced(operand), quoted: quoted, expansions: subscriptExpansions))
    }

    /// The `#` or `!` at `mark` is `$#` or `$!` itself: an operator bash
    /// takes there follows. (`${#^}` and `${#,}` are bad substitutions.)
    func markIsParameter(at mark: Int) -> Bool {
        switch peek(mark + 1) {
        case Self.colon, Self.percent, Self.slash, Self.plus, Self.equals: true
        case Self.caret, Self.comma: peek(mark) == Self.bang
        default: false
        }
    }

    /// `` `…` ``: the body with its `\$`, `` \` ``, `\\` (and inside double
    /// quotes `\"`) escapes removed, parsed as a script of its own.
    mutating func scanBacktick(quoted: Bool) -> ShellSyntax.WordPart {
        let open = index
        var at = index + 1
        var body: [UInt8] = []
        var unescaped = false
        while at < end, bytes[at] != Self.backtick {
            if bytes[at] == Self.backslash, at + 1 < end {
                let next = bytes[at + 1]
                if next == Self.dollar || next == Self.backtick || next == Self.backslash
                    || (quoted && next == Self.doubleQuote)
                {
                    body.append(next)
                    unescaped = true
                } else {
                    body.append(bytes[at])
                    body.append(next)
                }
                at += 2
                continue
            }
            body.append(bytes[at])
            at += 1
        }
        if at < end {
            index = at + 1
        } else {
            recordSyntax(at: open)
            index = end
        }
        var sub = child(body, offset: unescaped ? nil : open + 1, clamp: span(open, index))
        let script = sub.parseAll()
        absorb(sub)
        if quoted == false { markSubstitution(open, index) }
        return .commandSubstitution(script, backtick: true)
    }

    /// A parser over other bytes that shares this one's budget. Spans are
    /// `offset` into this text, or `clamp` when the bytes are not a slice
    /// of it.
    func child(_ bytes: [UInt8], offset: Int?, clamp: ShellSyntax.Span) -> ShellSyntax.Parser {
        var sub = ShellSyntax.Parser(bytes, budget: budget)
        sub.depth = depth
        sub.nodes = nodes
        sub.nextHeredoc = nextHeredoc
        sub.quoteDepth = quoteDepth
        if spanClamp == nil, let offset {
            sub.spanBase = spanBase + offset
        } else {
            sub.spanClamp = spanClamp ?? clamp
        }
        return sub
    }

    mutating func absorb(_ sub: ShellSyntax.Parser) {
        nodes = sub.nodes
        nextHeredoc = sub.nextHeredoc
        sites += sub.sites
        quotes.append(sub.quotes)
        ambiguous = ambiguous || sub.ambiguous
        // Ordinals are shared, so bodies a child read slot in unambiguously;
        // the final fill reaches them through the child's parts.
        bodies.merge(sub.bodies) { first, _ in first }
        if sub.pending.isEmpty == false { recordSyntax(at: index) }
        // A heredoc left open at the end of a backtick body ends there for
        // bash (with a warning); `$(…)` has no such end, so this text has
        // no faithful rendering.
        if sub.bodies.values.contains(where: { $0.terminated == false }) { recordSyntax(at: index) }
        if sub.exhausted {
            exhausted = true
            index = end
        }
    }

    // MARK: Braces, globs, tilde

    /// `{a,b}` or `{1..3}` at `index`, else nil with nothing consumed.
    mutating func tryBrace() -> ShellSyntax.WordPart? {
        let open = index
        guard failedBraces.contains(open) == false else { return nil }
        if let sequence = braceSequence() { return sequence }
        // Snapshot without the memo, so the memo is never copied: it only
        // grows, and keeping what nested attempts learned keeps this linear.
        var memo: Set<Int> = []
        // The quotes found so far are left out the same way, and cut back.
        var found = ShellSyntax.QuoteMap()
        swap(&memo, &failedBraces)
        swap(&found, &quotes)
        let saved = self
        swap(&memo, &failedBraces)
        swap(&found, &quotes)
        let mark = quotes.counts
        guard enter() else { return nil }
        index += 1
        var alternatives: [[ShellSyntax.WordPart]] = []
        var closed = false
        while exhausted == false, let alternative = scanParts(.braceAlternative) {
            alternatives.append(ShellSyntax.coalesced(alternative))
            if bytes[index] == Self.comma {
                index += 1
                continue
            }
            index += 1
            closed = true
            break
        }
        leave()
        if exhausted { return nil }
        guard closed, alternatives.count >= 2 else {
            swap(&memo, &failedBraces)
            swap(&found, &quotes)
            self = saved
            swap(&memo, &failedBraces)
            swap(&found, &quotes)
            quotes.cut(to: mark)
            failedBraces.insert(open)
            return nil
        }
        return .brace(alternatives)
    }

    static let braceBound = -1_000_000...1_000_000

    /// `{1..5}`, `{a..e}`, `{01..10..2}`: spelled out when short.
    mutating func braceSequence() -> ShellSyntax.WordPart? {
        var close = index + 1
        while close < end, close - index < 48, bytes[close] != Self.closeBrace {
            if Self.isMeta(bytes[close]) { return nil }
            close += 1
        }
        guard peek(close) == Self.closeBrace else { return nil }
        let pieces = text(index + 1, close).components(separatedBy: "..")
        guard pieces.count == 2 || pieces.count == 3 else { return nil }
        var step = 1
        if pieces.count == 3 {
            // Range-check before `abs`: `abs(Int.min)` traps.
            guard let parsed = Int(pieces[2]), parsed != 0, Self.braceBound.contains(parsed) else { return nil }
            step = abs(parsed)
        }
        var values: [String] = []
        if let first = Int(pieces[0]), let last = Int(pieces[1]), Self.braceBound.contains(first),
           Self.braceBound.contains(last)
        {
            guard abs(last - first) / step < 64 else { return nil }
            let padded = [pieces[0], pieces[1]].contains { $0.hasPrefix("0") && $0.count > 1 || $0.hasPrefix("-0") }
            let width = padded ? max(pieces[0].count, pieces[1].count) : 0
            for value in stride(from: first, through: last, by: first <= last ? step : -step) {
                var digits = String(abs(value))
                let sign = value < 0 ? "-" : ""
                while sign.count + digits.count < width {
                    digits = "0" + digits
                }
                values.append(sign + digits)
            }
        } else if pieces[0].utf8.count == 1, pieces[1].utf8.count == 1,
                  let first = pieces[0].utf8.first, let last = pieces[1].utf8.first,
                  Self.isNameStart(first), Self.isNameStart(last), first != Self.underscore, last != Self.underscore
        {
            let low = Int(first)
            let high = Int(last)
            guard abs(high - low) / step < 64 else { return nil }
            for value in stride(from: low, through: high, by: low <= high ? step : -step) {
                guard let scalar = Unicode.Scalar(value) else { return nil }
                values.append(String(Character(scalar)))
            }
        } else {
            return nil
        }
        // Renders as `{1,2,3}`, so it costs the level that one does.
        let entered = enter()
        leave()
        guard entered else { return nil }
        index = close + 1
        return .brace(values.map { [.literal($0)] })
    }

    /// End of a `[…]` bracket expression starting at `position`.
    func tryBracketGlobEnd(at position: Int) -> Int? {
        var at = position + 1
        if let first = peek(at), first == Self.bang || first == Self.caret { at += 1 }
        if peek(at) == Self.closeBracket { at += 1 }
        while at < end, bytes[at] != Self.closeBracket {
            let byte = bytes[at]
            // Stopping at the next `[` keeps a run of brackets linear.
            if Self.isMeta(byte) || byte == Self.singleQuote || byte == Self.doubleQuote || byte == Self.backslash
                || byte == Self.dollar || byte == Self.backtick || byte == Self.openBracket
            {
                return nil
            }
            at += 1
        }
        return at < end ? at : nil
    }

    mutating func tryBracketGlob() -> ShellSyntax.WordPart? {
        guard let close = tryBracketGlobEnd(at: index) else { return nil }
        let glob = text(index, close + 1)
        index = close + 1
        return .glob(glob)
    }

    func startsTilde(_ context: WordContext, wordStart: Int) -> Bool {
        switch context {
        case .command, .braceAlternative: index == wordStart
        case .assignment: index == wordStart || (index > 0 && bytes[index - 1] == Self.colon)
        case .operand, .quotedOperand, .delimiter: false
        }
    }

    mutating func scanTilde(_ context: WordContext) -> ShellSyntax.WordPart {
        var at = index + 1
        while at < end {
            let byte = bytes[at]
            guard Self.isNameByte(byte) || byte == Self.dot || byte == Self.minus || byte == Self.plus else { break }
            at += 1
        }
        let next = peek(at)
        let ends = next == nil || next == Self.slash || Self.isMeta(next ?? 0)
            || (context == .assignment && next == Self.colon)
            || (context == .braceAlternative && (next == Self.comma || next == Self.closeBrace))
        guard ends else {
            index += 1
            return .literal("~")
        }
        let user = text(index + 1, at)
        index = at
        return .tilde(user: user.isEmpty ? nil : user)
    }

    // MARK: Assignments

    /// `name=value` (or `name[i]=`, `name+=`, `name=(…)`) at `index`.
    mutating func parseAssignment() -> ShellSyntax.Assignment? {
        let start = index
        guard let first = peek(index), Self.isNameStart(first) else { return nil }
        var at = index
        while at < end, Self.isNameByte(bytes[at]) {
            at += 1
        }
        var subscriptText: Range<Int>?
        if peek(at) == Self.openBracket {
            let open = at
            var depth = 0
            while at < end {
                let byte = bytes[at]
                if Self.isMeta(byte) { return nil }
                at += 1
                if byte == Self.openBracket { depth += 1 }
                if byte == Self.closeBracket {
                    depth -= 1
                    if depth == 0 { break }
                }
            }
            subscriptText = (open + 1)..<max(open + 1, at - 1)
        }
        var appends = false
        if peek(at) == Self.plus {
            appends = true
            at += 1
        }
        guard peek(at) == Self.equals else { return nil }
        countNode()
        let name = text(start, appends ? at - 1 : at)
        let subscriptExpansions = subscriptText.map { expansions(from: $0.lowerBound, to: $0.upperBound) } ?? []
        index = at + 1
        if peek(index) == Self.openParen {
            let open = index
            index += 1
            var words: [ShellSyntax.Word] = []
            while exhausted == false {
                skipLinebreaks()
                guard index < end else {
                    recordSyntax(at: open)
                    break
                }
                if bytes[index] == Self.closeParen {
                    index += 1
                    break
                }
                guard let word = parseWord(.command) else {
                    recordSyntax(at: index)
                    skipStray()
                    continue
                }
                words.append(word)
            }
            let value = ShellSyntax.Word(parts: [], span: span(open, index))
            return ShellSyntax.Assignment(
                name: name, appends: appends, value: value, array: words, span: span(start, index),
                expansions: subscriptExpansions)
        }
        let valueStart = index
        let parts = scanParts(.assignment) ?? []
        let value = ShellSyntax.Word(parts: ShellSyntax.coalesced(parts), span: span(valueStart, index))
        return ShellSyntax.Assignment(
            name: name, appends: appends, value: value, span: span(start, index), expansions: subscriptExpansions)
    }

    // MARK: Redirects and heredocs

    /// A redirect at `index`: optional fd digits or `{name}`, the operator,
    /// then its target word.
    mutating func parseRedirect() -> ShellSyntax.Redirect? {
        let start = index
        var at = index
        var fd: Int?
        var fdName: String?
        while at < end, Self.isDigit(bytes[at]) {
            at += 1
        }
        if at > index, let next = peek(at), next == Self.less || next == Self.greater {
            fd = Int(text(index, at))
            // Digits too large for an fd: bash reads them as an ordinary
            // word, so this is no redirect; the caller reads the word.
            if fd == nil { at = index }
        } else if peek(index) == Self.openBrace {
            var close = index + 1
            while close < end, Self.isNameByte(bytes[close]) {
                close += 1
            }
            if close > index + 1, peek(close) == Self.closeBrace,
               let next = peek(close + 1), next == Self.less || next == Self.greater
            {
                fdName = text(index + 1, close)
                at = close + 1
            } else {
                at = index
            }
        } else {
            at = index
        }
        guard let found = redirectOperator(at: at, hasFD: fd != nil || fdName != nil) else { return nil }
        let (op, operatorEnd) = found
        if op == .input || op == .output, peek(operatorEnd) == Self.openParen, fd == nil, fdName == nil {
            return nil
        }
        countNode()
        index = operatorEnd
        skipBlanks()
        let targetStart = index
        let heredoc = op == .heredoc || op == .heredocStrippingTabs
        let target = parseWord(heredoc ? .delimiter : .command)
        if target == nil { recordSyntax(at: index) }
        var redirect = ShellSyntax.Redirect(fd: fd, fdName: fdName, op: op, target: target, span: span(start, index))
        if heredoc, target != nil {
            let (delimiter, quoted) = Self.heredocDelimiter(bytes[targetStart..<index])
            let ordinal = nextHeredoc
            nextHeredoc += 1
            pending.append(ShellSyntax.PendingHeredoc(
                ordinal: ordinal, delimiter: delimiter, stripsTabs: op == .heredocStrippingTabs, quoted: quoted))
            redirect.heredoc = ShellSyntax.Heredoc(
                delimiter: String(decoding: delimiter, as: UTF8.self), quoted: quoted,
                stripsTabs: op == .heredocStrippingTabs, body: "", parts: [], bodySpan: nil, terminated: false,
                ordinal: ordinal)
        }
        return redirect
    }

    func redirectOperator(at position: Int, hasFD: Bool) -> (ShellSyntax.RedirectOp, Int)? {
        guard let first = peek(position) else { return nil }
        let second = peek(position + 1)
        let third = peek(position + 2)
        if first == Self.ampersand {
            guard hasFD == false, second == Self.greater else { return nil }
            return third == Self.greater ? (.appendOutputAndError, position + 3) : (.outputAndError, position + 2)
        }
        if first == Self.less {
            if second == Self.less {
                if third == Self.less { return (.hereString, position + 3) }
                if third == Self.minus { return (.heredocStrippingTabs, position + 3) }
                return (.heredoc, position + 2)
            }
            if second == Self.greater { return (.readWrite, position + 2) }
            if second == Self.ampersand { return (.duplicateInput, position + 2) }
            return (.input, position + 1)
        }
        if first == Self.greater {
            if second == Self.greater { return (.append, position + 2) }
            if second == Self.bar { return (.clobber, position + 2) }
            if second == Self.ampersand { return (.duplicateOutput, position + 2) }
            return (.output, position + 1)
        }
        return nil
    }

    /// The delimiter after quote removal, and whether any quoting was used.
    /// Single-quoted text is kept as written; inside double quotes a
    /// backslash escapes only `$`, `` ` ``, `"`, `\` and newline.
    static func heredocDelimiter(_ raw: ArraySlice<UInt8>) -> ([UInt8], Bool) {
        var out: [UInt8] = []
        var quoted = false
        var at = raw.startIndex
        while at < raw.endIndex {
            let byte = raw[at]
            if byte == singleQuote {
                quoted = true
                at += 1
                while at < raw.endIndex, raw[at] != singleQuote {
                    out.append(raw[at])
                    at += 1
                }
                at += 1
                continue
            }
            if byte == doubleQuote {
                quoted = true
                at += 1
                while at < raw.endIndex, raw[at] != doubleQuote {
                    if raw[at] == backslash, at + 1 < raw.endIndex,
                       [dollar, backtick, doubleQuote, backslash, newline].contains(raw[at + 1])
                    {
                        if raw[at + 1] != newline { out.append(raw[at + 1]) }
                        at += 2
                        continue
                    }
                    out.append(raw[at])
                    at += 1
                }
                at += 1
                continue
            }
            if byte == backslash {
                quoted = true
                if at + 1 < raw.endIndex, raw[at + 1] != newline { out.append(raw[at + 1]) }
                at += 2
                continue
            }
            out.append(byte)
            at += 1
        }
        return (out, quoted)
    }

    /// Reads the bodies of the heredocs opened on the line just ended.
    mutating func readPendingHeredocs() {
        let queue = pending
        pending = []
        for (position, heredoc) in queue.enumerated() {
            let bodyStart = index
            var body: [UInt8] = []
            var terminated = false
            var bodyEnd = index
            while index < end {
                var lineStart = index
                if heredoc.stripsTabs {
                    while lineStart < end, bytes[lineStart] == Self.tab {
                        lineStart += 1
                    }
                }
                // The line bash compares: for an unquoted delimiter, `\`
                // + newline joins the next line on first.
                var logical: [UInt8] = []
                var segment = lineStart
                var lineEnd = lineStart
                while true {
                    lineEnd = segment
                    while lineEnd < end, bytes[lineEnd] != Self.newline {
                        lineEnd += 1
                    }
                    var backslashes = 0
                    while lineEnd - backslashes > segment, bytes[lineEnd - backslashes - 1] == Self.backslash {
                        backslashes += 1
                    }
                    if heredoc.quoted == false, lineEnd < end, backslashes % 2 == 1 {
                        logical += bytes[segment..<(lineEnd - 1)]
                        segment = lineEnd + 1
                        continue
                    }
                    logical += bytes[segment..<lineEnd]
                    break
                }
                let next = lineEnd < end ? lineEnd + 1 : lineEnd
                if inSubstitution, logical.starts(with: heredoc.delimiter),
                   logical.dropFirst(heredoc.delimiter.count).contains(Self.closeParen)
                {
                    // `EOF)`: every bash ends the body here and reads on
                    // from the `)`. Anything between the two (`EOF x)`)
                    // ends it only in some, so the text is ambiguous.
                    let close = lineStart + heredoc.delimiter.count
                    if position == queue.count - 1, heredoc.delimiter.isEmpty == false, segment == lineStart,
                       bytes[close] == Self.closeParen
                    {
                        index = close
                        terminated = true
                        break
                    }
                    recordSyntax(at: lineStart)
                }
                if logical.elementsEqual(heredoc.delimiter) {
                    index = next
                    terminated = true
                    break
                }
                body.append(contentsOf: bytes[lineStart..<next])
                index = next
                bodyEnd = index
            }
            // Bash reads an open heredoc to the end of the text (with a
            // warning). A command after its operator on the same line runs,
            // but a rendering puts the bodies first and the open body
            // swallows it: no faithful rendering, so a syntax site.
            if terminated == false { recordSyntax(at: max(bodyStart - 1, 0)) }
            let parts: [ShellSyntax.WordPart]
            if heredoc.quoted {
                parts = body.isEmpty ? [] : [.literal(String(decoding: body, as: UTF8.self))]
            } else {
                let stripped = body.count != bodyEnd - bodyStart
                var sub = child(body, offset: stripped ? nil : bodyStart, clamp: span(bodyStart, bodyEnd))
                parts = sub.scanHeredocBody()
                absorb(sub)
            }
            bodies[heredoc.ordinal] = ShellSyntax.Heredoc(
                delimiter: String(decoding: heredoc.delimiter, as: UTF8.self), quoted: heredoc.quoted,
                stripsTabs: heredoc.stripsTabs, body: String(decoding: body, as: UTF8.self), parts: parts,
                bodySpan: span(bodyStart, bodyEnd), terminated: terminated, ordinal: heredoc.ordinal)
        }
    }

    /// An unquoted heredoc body: parameters and substitutions expand, a
    /// backslash escapes only `$`, `` ` ``, `\` and newline.
    mutating func scanHeredocBody() -> [ShellSyntax.WordPart] {
        var parts: [ShellSyntax.WordPart] = []
        while index < end, exhausted == false {
            let byte = bytes[index]
            if byte == Self.backslash {
                parts.append(quotedBackslash(escapable: [Self.dollar, Self.backtick, Self.backslash]))
            } else if byte == Self.dollar {
                parts.append(scanDollar(quoted: true))
            } else if byte == Self.backtick {
                parts.append(scanBacktick(quoted: true))
            } else {
                let start = index
                while index < end, bytes[index] != Self.backslash, bytes[index] != Self.dollar, bytes[index] != Self.backtick {
                    index += 1
                }
                parts.append(.literal(text(start, index)))
            }
        }
        return ShellSyntax.coalesced(parts)
    }
}
