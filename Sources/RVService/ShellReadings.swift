/// How the shell reads one character of a command, for the scans that cut a
/// chain or look for a redirect. One reader for all of them: a quote that one
/// of them loses track of hides the commands after it.
enum ShellReading: Equatable {
    /// Unquoted: an operator here is an operator.
    case syntax
    /// Inside `"…"`: only `$` and a backtick still mean something, and a
    /// `$( … )` in it runs.
    case doubleQuoted
    /// Data: in `'…'` or `$'…'`, or after a backslash.
    case literal
    /// In a `#` comment. A quote here opens nothing. An interactive zsh
    /// reads the words, so a scan that must not miss one still looks here.
    case comment
    /// After something shells read differently, or that this reader does not
    /// follow (`"${x#'"'}"`, `"$(case a in a) … esac)"`, a heredoc or a
    /// backtick with no end): it may be anything, so it hides nothing.
    case unsure

    /// The reading of each of `scalars`. Scalars, not Characters: a
    /// combining mark or `\r\n` joins an operator to its neighbour in a
    /// Character, and the shell reads it alone.
    static func each(of scalars: [Unicode.Scalar]) -> [ShellReading] {
        read(scalars, nesting: 0)
    }

    private static func read(_ scalars: [Unicode.Scalar], nesting: Int) -> [ShellReading] {
        var reader = ShellReader(scalars: scalars, nesting: nesting)
        reader.run()
        return reader.readings
    }

    private struct ShellReader {
        let scalars: [Unicode.Scalar]
        /// How many heredoc bodies and backticks this text is inside.
        let nesting: Int
        var readings: [ShellReading] = []
        /// What is open around the scan: `"`, a `(`, the `$` of a `$(`, or
        /// the `{` of a `${`.
        var open: [Unicode.Scalar] = []
        /// Just past the last `$( … )`: a `#` there is part of the word.
        var substitutionEnd = 0
        /// Double quotes in `open`.
        var quotes = 0
        /// Heredocs whose body starts after this line.
        var heredocs: [Heredoc] = []
        /// `<<` that turned out to start no body (`$((1<<2))`).
        var shifts = 0

        var index: Int { readings.count }
        var here: ShellReading { quotes == 0 ? .syntax : .doubleQuoted }

        init(scalars: [Unicode.Scalar], nesting: Int) {
            self.scalars = scalars
            self.nesting = nesting
            readings.reserveCapacity(scalars.count)
        }

        mutating func add(_ count: Int, _ reading: ShellReading) {
            for _ in 0..<min(count, scalars.count - index) { readings.append(reading) }
        }

        func at(_ position: Int, is scalar: Unicode.Scalar) -> Bool {
            position >= 0 && position < scalars.count && scalars[position] == scalar
        }

        mutating func run() {
            while index < scalars.count { step() }
        }

        mutating func step() {
            let scalar = scalars[index]
            let inQuotes = open.last == "\""
            switch scalar {
            case "\\":
                add(2, .literal)
            case "\"":
                let reading = here
                if inQuotes { open.removeLast(); quotes -= 1 } else { open.append(scalar); quotes += 1 }
                add(1, reading)
            case "`":
                addBackticks()
            case "$" where at(index + 1, is: "(") || at(index + 1, is: "{"):
                open.append(scalars[index + 1] == "(" ? "$" : "{")
                add(2, here)
            case _ where inQuotes:
                add(1, here)
            case "'" where open.last == "{" && quotes > 0:
                // bash reads a quote here, dash and zsh often do not.
                add(scalars.count, .unsure)
            case "'":
                addSingleQuoted()
            case "#" where open.last != "{" && startsWord:
                let end = scalars[index...].firstIndex(of: "\n") ?? scalars.count
                add(end - index, .comment)
            case "<" where at(index + 1, is: "<"):
                addHeredocStart()
            case "\n" where heredocs.isEmpty == false:
                add(1, here)
                let started = heredocs
                heredocs = []
                for heredoc in started where index < scalars.count { addBody(heredoc) }
            case "c" where quotes > 0 && isInParentheses && startsWord && scalars[index...].starts(with: "case".unicodeScalars):
                // Its `a)` closes no parenthesis.
                add(scalars.count, .unsure)
            default:
                if scalar == "(", open.last != "{" { open.append(scalar) }
                if (scalar == ")" && isInParentheses) || (scalar == "}" && open.last == "{") {
                    if open.removeLast() == "$" { substitutionEnd = index + 1 }
                }
                add(1, here)
            }
        }

        var isInParentheses: Bool { open.last == "(" || open.last == "$" }

        var startsWord: Bool {
            guard index > 0 else { return true }
            guard index != substitutionEnd else { return false }
            return readings[index - 1] != .literal && " \t\n;&|()".unicodeScalars.contains(scalars[index - 1])
        }

        /// `$'…'` has escapes, `'…'` has none. In `$$'…'` the `$` before the
        /// quote belongs to `$$`.
        mutating func addSingleQuoted() {
            var dollars = 0
            while at(index - 1 - dollars, is: "$"), readings[index - 1 - dollars] != .literal { dollars += 1 }
            let escapes = dollars % 2 == 1
            var end = index + 1
            while end < scalars.count, scalars[end] != "'" { end += escapes && scalars[end] == "\\" ? 2 : 1 }
            add(end - index + 1, .literal)
        }

        /// To the next backtick, whatever quote or comment is between. What
        /// is in it is read on its own, but not when a backslash may be the
        /// outer shell's, or in `"…"`.
        mutating func addBackticks() {
            var end = index + 1
            while end < scalars.count, scalars[end] != "`" { end += scalars[end] == "\\" ? 2 : 1 }
            guard end < scalars.count else { return add(scalars.count, .unsure) }
            let inside = Array(scalars[(index + 1)..<end])
            add(1, here)
            if quotes > 0 || nesting > 1 || inside.contains("\\") {
                add(inside.count, here)
            } else {
                readings += ShellReading.read(inside, nesting: nesting + 1)
            }
            add(1, here)
        }

        // MARK: Heredocs

        struct Heredoc {
            var end: [Unicode.Scalar]
            var stripsTabs: Bool
            var isQuoted: Bool
        }

        /// `<<`, `<<-` and the word that ends the body; `<<<` has no body.
        mutating func addHeredocStart() {
            guard at(index + 2, is: "<") == false else { return add(3, here) }
            add(2, here)
            var next = index
            let stripsTabs = at(next, is: "-")
            if stripsTabs { next += 1 }
            while at(next, is: " ") || at(next, is: "\t") { next += 1 }
            var end: [Unicode.Scalar] = []
            var isQuoted = false
            while next < scalars.count, " \t\n\r;&|()<>".unicodeScalars.contains(scalars[next]) == false {
                if "'\"\\".unicodeScalars.contains(scalars[next]) { isQuoted = true } else { end.append(scalars[next]) }
                next += 1
            }
            if end.isEmpty == false { heredocs.append(Heredoc(end: end, stripsTabs: stripsTabs, isQuoted: isQuoted)) }
        }

        /// The body is read as commands of its own (a shell may be what
        /// reads it), so a quote it leaves open ends with it. In a body with
        /// an unquoted end word a quote does not stop a `$( … )`.
        mutating func addBody(_ heredoc: Heredoc) {
            var line = index
            var isContinued = false
            // `1<<2` is a shift; any other word is taken for a heredoc's.
            var isHeredoc = shifts > 64 || heredoc.end.first.map { ("0"..."9").contains($0) } == false
            while line < scalars.count {
                let lineEnd = scalars[line...].firstIndex(of: "\n") ?? scalars.count
                var text = scalars[line..<lineEnd]
                if heredoc.stripsTabs { text = text.drop { $0 == "\t" } }
                if text.elementsEqual(heredoc.end), isContinued == false {
                    let body = Array(scalars[index..<line])
                    if quotes > 0 || nesting > 1 {
                        add(body.count, .doubleQuoted)
                    } else {
                        let inside = ShellReading.read(body, nesting: nesting + 1)
                        readings += heredoc.isQuoted ? inside : inside.map { $0 == .literal ? .doubleQuoted : $0 }
                    }
                    return add(lineEnd - line, here)
                }
                // `2)` ends it in some shells.
                if text.starts(with: heredoc.end) { isHeredoc = true }
                // A backslash joins the next line to this one, so that is no end.
                isContinued = heredoc.isQuoted == false
                    && scalars[line..<lineEnd].reversed().prefix { $0 == "\\" }.count % 2 == 1
                line = lineEnd + 1
            }
            shifts += 1
            if isHeredoc { add(scalars.count, .unsure) }
        }
    }
}
