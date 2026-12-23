import Foundation
import RVDomain

/// The raw command split into simple commands the way a shell splits it,
/// for `RVFolderReadGate`. Nil (the gate refuses) on any syntax the gate
/// does not follow: a substitution (`$(`, backquote, `<(`, `>(`), a group
/// or subshell (`(`, `)`), `$_`, `$OLDPWD`, `~-`, `~+`, a `${…}` that edits
/// text or names another variable (`${_%/*}`, `${!x}`), a zsh modifier or
/// subscript (`$1:h`, `$x[2]`), `;;`, `<>`, or a heredoc the gate cannot
/// skip. Single-quoted text is data and is never looked into.
struct RVFolderReadLexer {
    struct Word: Equatable {
        /// The word with its quotes taken off (`'a b'` reads `a b`).
        var text = ""
        /// Some of it was quoted or escaped.
        var quoted = false
        /// It holds a parameter expansion (`$d`, `${d}`, `$1`).
        var expands = false
    }

    enum RedirectKind: Equatable { case write, input, duplicate, hereString, heredoc }

    struct Redirect: Equatable {
        let kind: RedirectKind
        let target: Word
    }

    struct SimpleCommand: Equatable {
        /// It reads what a `|` before it sends.
        var piped: Bool
        var words: [Word] = []
        var redirects: [Redirect] = []
    }

    /// The simple commands of `raw`, or nil when `raw` holds syntax the
    /// gate refuses (see the type's comment).
    static func commands(_ raw: String) -> [SimpleCommand]? {
        var lexer = RVFolderReadLexer(Array(raw), tolerant: false)
        return lexer.run() ? lexer.commands : nil
    }

    /// What a tolerant pass found that a simple command's words do not
    /// show (`RVFolderReadGate.carrier(in:)`).
    struct Findings: Equatable {
        /// The text inside each `$(…)`, `$((…))`, `$[…]` and backquote.
        var substitutions: [String] = []
        /// Names a `${…}` edits or a zsh modifier or subscript follows
        /// (`${d%/*}`, `$d:h`, `$d[1]`).
        var editedNames: Set<String> = []
        /// Bodies of heredocs whose delimiter is unquoted: they expand.
        var expandingBodies: [String] = []
    }

    /// `commands`, for `RVFolderReadGate.carrier(in:)`: substitutions,
    /// groups, subshells, `case` arms, `<>`, unquoted heredocs and edited
    /// expansions are followed and noted in `Findings` instead of refused.
    /// Still nil on `$_`, `$OLDPWD`, `~-`, `~+`, `~N`, a process
    /// substitution, `${!…}`, a function definition (`f()`), or text a
    /// shell would not parse: each of those is a carrier.
    static func tolerantCommands(_ raw: String) -> (commands: [SimpleCommand], findings: Findings)? {
        var lexer = RVFolderReadLexer(Array(raw), tolerant: true)
        return lexer.run() ? (lexer.commands, lexer.findings) : nil
    }

    private let chars: [Character]
    private let tolerant: Bool
    private var findings = Findings()
    private var index = 0
    private var commands: [SimpleCommand] = []
    private var current = SimpleCommand(piped: false)
    private var word = Word()
    private var inWord = false
    private var pendingRedirect: RedirectKind?
    /// Heredoc delimiters whose bodies start at the next newline.
    private var pendingHeredocs: [(delimiter: String, stripsTabs: Bool, expands: Bool)] = []
    private var heredocStripsTabs = false

    private init(_ chars: [Character], tolerant: Bool) {
        self.chars = chars
        self.tolerant = tolerant
    }

    private func peek(_ offset: Int = 1) -> Character? {
        index + offset < chars.count ? chars[index + offset] : nil
    }

    private mutating func endWord() -> Bool {
        guard inWord else { return true }
        defer { word = Word(); inWord = false }
        guard let kind = pendingRedirect else {
            current.words.append(word)
            return true
        }
        pendingRedirect = nil
        if kind == .heredoc {
            // Only a quoted delimiter keeps the body from expanding.
            guard word.quoted || tolerant, word.text.isEmpty == false, word.expands == false else { return false }
            pendingHeredocs.append((word.text, heredocStripsTabs, word.quoted == false))
        }
        current.redirects.append(Redirect(kind: kind, target: word))
        return true
    }

    private mutating func endCommand(nextPiped: Bool) -> Bool {
        guard endWord(), pendingRedirect == nil else { return false }
        if current.words.isEmpty && current.redirects.isEmpty {
            // `| cmd` with nothing before it, or `a | ; b`.
            if nextPiped || current.piped { return false }
        } else {
            commands.append(current)
        }
        current = SimpleCommand(piped: nextPiped)
        return true
    }

    private mutating func run() -> Bool {
        while index < chars.count {
            guard step() else { return false }
        }
        return endCommand(nextPiped: false) && pendingHeredocs.isEmpty && current.piped == false
    }

    private static func isNameStart(_ char: Character) -> Bool { char.isLetter || char == "_" }
    private static func isNameChar(_ char: Character) -> Bool { char.isLetter || char.isNumber || char == "_" }

    private mutating func step() -> Bool {
        let char = chars[index]
        switch char {
        case " ", "\t":
            index += 1
            return endWord()
        case "\n":
            index += 1
            // A newline right after `|` continues the pipeline, as the
            // shell reads it (`du x |⏎ sort`): the next line is piped too.
            if current.piped, current.words.isEmpty, current.redirects.isEmpty, inWord == false, pendingRedirect == nil {
                return skipHeredocBodies()
            }
            guard endCommand(nextPiped: false) else { return false }
            return skipHeredocBodies()
        case "#" where inWord == false:
            while index < chars.count, chars[index] != "\n" { index += 1 }
            return true
        case "\\":
            if peek() == "\n" {
                index += 2
                return true
            }
            guard let next = peek() else { return false }
            inWord = true
            word.text.append(next)
            word.quoted = true
            index += 2
            return true
        case "'":
            return singleQuoted(from: index + 1, ansiC: false)
        case "\"":
            return doubleQuoted()
        case "$":
            inWord = true
            return dollar(inDouble: false)
        case "`":
            guard tolerant else { return false }
            return backquoted()
        case "(":
            // `f()` or `f ()` defines a function: a reader's name may get
            // another body.
            // `(…)` is a subshell or a group of conditions, `a=(…)` a list.
            guard tolerant, inWord ? word.text.last == "=" : (current.words.last.map {
                $0.quoted == false && ["do", "then", "else", "{", "!", "if", "while", "until"].contains($0.text)
            } ?? true)
            else { return false }
            index += 1
            return endCommand(nextPiped: false)
        case ")":
            guard tolerant else { return false }
            index += 1
            return endCommand(nextPiped: false)
        case "~":
            if word.text.isEmpty || word.text.last == "=" || word.text.last == ":",
               let next = peek(), next == "-" || next == "+" || next.isNumber
            {
                return false
            }
            inWord = true
            word.text.append(char)
            index += 1
            return true
        case ";":
            if peek() == ";" || peek() == "&" {
                guard tolerant else { return false }
                index += peek(2) == "&" ? 3 : 2
                return endCommand(nextPiped: false)
            }
            index += 1
            return endCommand(nextPiped: false)
        case "&":
            if peek() == "&" {
                index += 2
                return endCommand(nextPiped: false)
            }
            if peek() == ">" {
                guard endWord() else { return false }
                index += peek(2) == ">" ? 3 : 2
                return startRedirect(.write)
            }
            index += 1
            return endCommand(nextPiped: false)
        case "|":
            if peek() == "|" {
                index += 2
                return endCommand(nextPiped: false)
            }
            index += peek() == "&" ? 2 : 1
            return endCommand(nextPiped: true)
        case "<", ">":
            return redirect(char)
        default:
            inWord = true
            word.text.append(char)
            index += 1
            return true
        }
    }

    private mutating func startRedirect(_ kind: RedirectKind) -> Bool {
        guard pendingRedirect == nil else { return false }
        pendingRedirect = kind
        return true
    }

    /// `<`, `<<`, `<<-`, `<<<`, `<&n`, `>`, `>>`, `>|`, `>&n`, `>&file`,
    /// with an optional descriptor number glued in front (`2>/dev/null`).
    private mutating func redirect(_ char: Character) -> Bool {
        if inWord {
            // `2>`: the word so far is the descriptor, not an operand.
            guard word.quoted == false, word.expands == false, word.text.allSatisfy(\.isNumber) else { return false }
            word = Word()
            inWord = false
        }
        guard endWord() else { return false }
        let next = peek()
        if next == "(" { return false }
        if char == "<" {
            switch next {
            case ">":
                guard tolerant else { return false }
                index += 2
                return startRedirect(.write)
            case "<":
                if peek(2) == "<" {
                    index += 3
                    return startRedirect(.hereString)
                }
                heredocStripsTabs = peek(2) == "-"
                index += heredocStripsTabs ? 3 : 2
                return startRedirect(.heredoc)
            case "&":
                index += 2
                return startRedirect(.duplicate)
            default:
                index += 1
                return startRedirect(.input)
            }
        }
        switch next {
        case ">", "|":
            index += 2
            return startRedirect(.write)
        case "&":
            if let third = peek(2), third.isNumber || third == "-" {
                index += 2
                return startRedirect(.duplicate)
            }
            index += 2
            return startRedirect(.write)
        default:
            index += 1
            return startRedirect(.write)
        }
    }

    /// `ansiC`: a `$'…'` word, where `\'` does not end the quote.
    private mutating func singleQuoted(from start: Int, ansiC: Bool) -> Bool {
        var cursor = start
        while cursor < chars.count, chars[cursor] != "'" {
            if ansiC, chars[cursor] == "\\" { cursor += 1 }
            cursor += 1
        }
        guard cursor < chars.count else { return false }
        inWord = true
        word.quoted = true
        word.text += String(chars[start..<cursor])
        index = cursor + 1
        return true
    }

    private mutating func doubleQuoted() -> Bool {
        inWord = true
        word.quoted = true
        index += 1
        while index < chars.count {
            let char = chars[index]
            switch char {
            case "\"":
                index += 1
                return true
            case "\\":
                guard let next = peek() else { return false }
                if "$`\"\\\n".contains(next) {
                    if next != "\n" { word.text.append(next) }
                } else {
                    word.text.append(char)
                    word.text.append(next)
                }
                index += 2
            case "`":
                guard tolerant, backquoted() else { return false }
            case "$":
                guard dollar(inDouble: true) else { return false }
            default:
                word.text.append(char)
                index += 1
            }
        }
        return false
    }

    /// A `$` and what follows it. Refuses `$(`, `$[`, `$_`, `$OLDPWD`, a
    /// braced expansion with any operator or indirection, and a zsh
    /// modifier or subscript after a name (`$1:h`, `$x[1]`).
    private mutating func dollar(inDouble: Bool) -> Bool {
        guard let next = peek() else {
            word.text.append("$")
            index += 1
            return true
        }
        switch next {
        case "(", "[":
            guard tolerant, let end = closing(from: index + 1) else { return false }
            findings.substitutions.append(String(chars[(index + 2)..<(end - 1)]))
            word.text += "$"
            word.expands = true
            index = end
            return true
        case "{":
            var cursor = index + 2
            while cursor < chars.count, chars[cursor] != "}" { cursor += 1 }
            guard cursor < chars.count else { return false }
            let inner = String(chars[(index + 2)..<cursor])
            if Self.isPlainParameter(inner) == false {
                // `${#d}`, `${d%/*}`, `${d:-x}`: the name it edits, never
                // `_`, `OLDPWD` or an indirection (`${!x}`).
                let name = String(inner.drop(while: { $0 == "#" }).prefix(while: Self.isNameChar))
                guard tolerant, inner.hasPrefix("!") == false, name.isEmpty == false,
                      name != "_", name != "OLDPWD", Self.isPlainParameter(name) || name.allSatisfy(\.isNumber)
                else { return false }
                findings.editedNames.insert(name)
                // An operand inside may hold a substitution of its own.
                if inner.contains("$(") || inner.contains("`") { findings.substitutions.append(inner) }
            }
            word.text += "${" + inner + "}"
            word.expands = true
            index = cursor + 1
            return guardsAfterName(inner)
        case "'" where inDouble == false:
            index += 1
            return singleQuoted(from: index + 1, ansiC: true)
        case "\"" where inDouble == false:
            index += 1
            return doubleQuoted()
        default:
            if Self.isNameStart(next) {
                var cursor = index + 1
                while cursor < chars.count, Self.isNameChar(chars[cursor]) { cursor += 1 }
                let name = String(chars[(index + 1)..<cursor])
                guard Self.isPlainParameter(name) else { return false }
                word.text += "$" + name
                word.expands = true
                index = cursor
                return guardsAfterName(name)
            }
            word.text += "$" + String(next)
            word.expands = true
            index += 2
            return next.isNumber ? guardsAfterName(String(next)) : true
        }
    }

    /// No `:` (a zsh modifier, `$1:h`) and no `[` (a zsh subscript) right
    /// after an expansion; a tolerant pass notes the name as edited.
    private mutating func guardsAfterName(_ name: String) -> Bool {
        guard index < chars.count, chars[index] == ":" || chars[index] == "[" else { return true }
        guard tolerant else { return false }
        findings.editedNames.insert(name)
        return true
    }

    /// A backquoted substitution starting at `index`, noted whole.
    private mutating func backquoted() -> Bool {
        var cursor = index + 1
        var inner = ""
        while cursor < chars.count, chars[cursor] != "`" {
            if chars[cursor] == "\\", cursor + 1 < chars.count {
                cursor += 1
            }
            inner.append(chars[cursor])
            cursor += 1
        }
        guard cursor < chars.count else { return false }
        findings.substitutions.append(inner)
        inWord = true
        word.text += "$"
        word.expands = true
        index = cursor + 1
        return true
    }

    /// The index just past the bracket that closes the `(` or `[` at
    /// `open`, skipping quoted text and escapes; nil when none does.
    private func closing(from open: Int) -> Int? {
        let opener = chars[open]
        let closer: Character = opener == "(" ? ")" : "]"
        var depth = 0
        var cursor = open
        while cursor < chars.count {
            switch chars[cursor] {
            case "\\":
                cursor += 1
            case "'":
                cursor += 1
                while cursor < chars.count, chars[cursor] != "'" { cursor += 1 }
            case "\"":
                cursor += 1
                while cursor < chars.count, chars[cursor] != "\"" {
                    if chars[cursor] == "\\" { cursor += 1 }
                    cursor += 1
                }
            case opener:
                depth += 1
            case closer:
                depth -= 1
                if depth == 0 { return cursor + 1 }
            default:
                break
            }
            cursor += 1
        }
        return nil
    }

    /// A parameter name a gated command may expand: a plain name, never
    /// `_` (the last word of the previous command) or `OLDPWD`.
    private static func isPlainParameter(_ name: String) -> Bool {
        guard let first = name.first else { return false }
        if first.isNumber { return name.allSatisfy(\.isNumber) }
        return isNameStart(first) && name.allSatisfy(isNameChar) && name != "_" && name != "OLDPWD"
    }

    /// After a newline: every pending heredoc's body, up to its delimiter
    /// line. Each was quoted (`endWord`), so its body is data.
    private mutating func skipHeredocBodies() -> Bool {
        while let heredoc = pendingHeredocs.first {
            pendingHeredocs.removeFirst()
            var found = false
            var body = ""
            defer { if heredoc.expands { findings.expandingBodies.append(body) } }
            while index < chars.count {
                var end = index
                while end < chars.count, chars[end] != "\n" { end += 1 }
                var line = String(chars[index..<end])
                index = min(end + 1, chars.count)
                if heredoc.stripsTabs { line = String(line.drop(while: { $0 == "\t" })) }
                if line == heredoc.delimiter {
                    found = true
                    break
                }
                body += line + "\n"
            }
            guard found else { return false }
        }
        return true
    }
}
