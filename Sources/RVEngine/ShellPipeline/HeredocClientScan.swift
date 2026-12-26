/// The programs a psql or mysql script's backslash commands run.
///
/// The whole script is read once with the client's own rules for strings
/// and comments. Each line is also read on its own, with `\'` ending a
/// string and not: those readings cost a stop at worst (an escape named
/// inside a long string), and cover text the first one misplaces.
func backslashEscapes(
    in script: [Character], lines: [[Character]], client: HeredocClient, variables: [String: ClientVariable]
) -> [ClientEscape] {
    var whole = ClientScan(script, reading: client == .mysql ? .mysql : .psql, client: client, variables: variables)
    whole.run()
    var escapes = whole.escapes
    if client == .psql, runsCopyProgram(String(script).lowercased()) || runsCopyProgram(String(whole.code).lowercased()) {
        escapes.append(.unreadable)
    }
    for line in lines where line.contains("\\") {
        for escapesInQuotes in [false, true] {
            var scan = ClientScan(
                line, reading: .line(escapesInQuotes: escapesInQuotes), client: client, variables: whole.variables)
            scan.run()
            escapes += scan.escapes
        }
    }
    return escapes
}

/// What a psql variable holds, as far as the text says.
struct ClientVariable: Equatable {
    /// Up to the first part that is not known.
    var text = ""
    var isKnown = true
    /// False when quotes or C escapes stand for characters `text` may not
    /// have right.
    var isExact = true

    static let unknown = ClientVariable(isKnown: false)

    /// A longer value is not followed: `\set a :a:a` doubles it each time.
    static let maxLength = 2048

    mutating func append(_ other: ClientVariable) {
        if text.utf8.count + other.text.utf8.count > Self.maxLength { isKnown = false }
        if isKnown { text += other.text }
        isKnown = isKnown && other.isKnown
        isExact = isExact && other.isExact
    }

    /// The program it names where a file may stand: `|cmd`.
    var pipe: ClientEscape? {
        if text.isEmpty, isKnown == false { return .unreadable }
        guard text.hasPrefix("|") else { return nil }
        return isKnown && isExact ? .command(String(text.dropFirst())) : .unreadable
    }

    /// The program it is.
    var command: ClientEscape { isKnown && isExact ? .command(text) : .unreadable }
}

/// The environment variables psql starts a program from.
private let psqlProgramVariables: Set<String> = [
    "PAGER", "PSQL_PAGER", "PSQL_WATCH_PAGER", "EDITOR", "PSQL_EDITOR", "VISUAL", "SHELL",
]

/// `COPY … TO|FROM PROGRAM '…'` (also `\copy`), over any number of lines:
/// the server or psql runs a program whose quoting this does not read.
private func runsCopyProgram(_ lowered: String) -> Bool {
    lowered.contains("copy") && lowered.firstMatch(of: /\b(?:from|to)\s+program\s*(?:e|u&)?[:'$]/) != nil
}

private struct ClientScan {
    enum Reading {
        case mysql
        case psql
        /// One line alone: quotes, no comments.
        case line(escapesInQuotes: Bool)
    }

    let chars: [Character]
    let reading: Reading
    let client: HeredocClient
    var index = 0
    var escapes: [ClientEscape] = []
    /// The name just read is `e`: a `'` right after it opens an `E'…'` string.
    private var nameIsE = false
    /// The script with each comment as one blank.
    var code: [Character] = []
    /// The psql variables set so far.
    private(set) var variables: [String: ClientVariable]
    /// Where `\cd` left the client, once it moved.
    private var folder: ClientVariable?
    /// `\gset` names variables after columns: any name may be set.
    private var namesUnknown = false

    init(_ chars: [Character], reading: Reading, client: HeredocClient, variables: [String: ClientVariable]) {
        self.chars = chars
        self.reading = reading
        self.client = client
        self.variables = variables
    }

    private func peek(_ position: Int) -> Character? {
        position < chars.count ? chars[position] : nil
    }

    private func lineEnd(from position: Int) -> Int {
        chars[min(position, chars.count)...].firstIndex(of: "\n") ?? chars.count
    }

    mutating func run() {
        while index < chars.count {
            let start = index
            if let end = commentEnd() {
                index = end
                code.append(" ")
                continue
            }
            let afterE = nameIsE
            nameIsE = false
            switch chars[index] {
            case "'", "\"", "`": skipString(afterE: afterE)
            case "$": skipDollarQuoted()
            case "\\":
                let known = escapes.count
                let folder = folder
                readBackslashCommand()
                if let folder { escapes[known...] = ArraySlice(escapes[known...].map { $0.run(in: folder) }) }
            case _ where isNamePart(chars[index]) && chars[index].isNumber == false: skipName()
            default: index += 1
            }
            index = min(index, chars.count)
            code += chars[start..<index]
        }
    }

    /// Where the comment that starts here ends, or nil.
    private func commentEnd() -> Int? {
        let next = peek(index + 1)
        let nests: Bool
        switch reading {
        case .line: return nil
        case .psql:
            if chars[index] == "-", next == "-" { return lineEnd(from: index) }
            nests = true
        case .mysql:
            // `--` needs a blank after it; `/*!` and `/*+` hold live SQL.
            if chars[index] == "#" { return lineEnd(from: index) }
            if chars[index] == "-", next == "-", peek(index + 2)?.isWhitespace != false { return lineEnd(from: index) }
            if peek(index + 2) == "!" || peek(index + 2) == "+" { return nil }
            nests = false
        }
        guard chars[index] == "/", next == "*" else { return nil }
        var depth = 1
        var at = index + 2
        while at < chars.count, depth > 0 {
            if chars[at] == "*", peek(at + 1) == "/" {
                depth -= 1
                at += 2
            } else if nests, chars[at] == "/", peek(at + 1) == "*" {
                depth += 1
                at += 2
            } else {
                at += 1
            }
        }
        return min(at, chars.count)
    }

    /// A name whole, so a `$` in it opens no `$tag$`.
    private mutating func skipName() {
        let start = index
        while let char = peek(index), isNamePart(char) { index += 1 }
        nameIsE = index == start + 1 && "eE".contains(chars[start])
    }

    private mutating func skipString(afterE: Bool) {
        let quote = chars[index]
        let backslashEscapes: Bool
        switch reading {
        case .line(let escapes): backslashEscapes = escapes
        case .mysql: backslashEscapes = quote != "`"
        // Only an `E'…'` string.
        case .psql: backslashEscapes = quote == "'" && afterE
        }
        // A backtick quotes a name in mysql, and nothing in psql's SQL.
        guard quote != "`" || client == .mysql else {
            index += 1
            return
        }
        index += 1
        while index < chars.count, chars[index] != quote {
            index += backslashEscapes && chars[index] == "\\" ? 2 : 1
        }
        index += 1
    }

    private func isNamePart(_ char: Character) -> Bool {
        char.isLetter || char.isNumber || char == "_" || char == "$"
    }

    /// `$$…$$` and `$tag$…$tag$` in psql.
    private mutating func skipDollarQuoted() {
        let open = index
        index += 1
        guard case .psql = reading else { return }
        var end = index
        while let char = peek(end), char.isLetter || char == "_" || (end > index && char.isNumber) { end += 1 }
        guard peek(end) == "$" else { return }
        let tag = chars[open...end]
        index = end + 1
        while index < chars.count, chars[index] != "$" || chars[index...].starts(with: tag) == false { index += 1 }
        index += tag.count
    }

    /// `\! ls`, `\g |cat`: a client reads one anywhere outside strings and
    /// comments. A program takes the rest of the line.
    private mutating func readBackslashCommand() {
        let nameStart = index + 1
        guard let first = peek(nameStart) else {
            index = nameStart
            return
        }
        index = nameStart + 1
        if first == "!" || (first == "P" && client == .mysql) {
            takeLineAsCommand()
        } else if client == .psql, first.isLetter {
            while let char = peek(index), char.isLetter { index += 1 }
            let name = String(chars[nameStart..<index])
            let arguments = readArguments(takesPipe: ["o", "out", "g", "gx", "w", "write"].contains(name))
            setVariables(name, arguments)
        }
    }

    private mutating func takeLineAsCommand() {
        let end = lineEnd(from: index)
        escapes.append(.command(String(chars[index..<end])))
        index = end
    }

    /// psql's reading of a backslash command's arguments, up to the next
    /// backslash or the end of the line. `` `cmd` `` runs in any of them. An
    /// argument that starts with `|` is a program where a file may stand,
    /// also after `\g`'s `(options)`: bare it takes the rest of the line,
    /// and `'|cmd'` is the same program quoted.
    private mutating func readArguments(takesPipe: Bool) -> [ClientVariable] {
        var arguments: [ClientVariable] = []
        var value = ClientVariable()
        var started = false
        func finish(_ escapes: inout [ClientEscape]) {
            guard started else { return }
            arguments.append(value)
            if takesPipe, let pipe = value.pipe { escapes.append(pipe) }
            (value, started) = (ClientVariable(), false)
        }
        while let char = peek(index), char != "\n", char != "\\" {
            if char == "|", takesPipe, started == false {
                index += 1
                takeLineAsCommand()
                return arguments
            }
            index += 1
            if char.isWhitespace {
                finish(&escapes)
                continue
            }
            let adjoins = started
            started = true
            if char == ":", let held = variableNamed() {
                value.append(held)
                continue
            }
            guard char == "'" || char == "\"" || char == "`" else {
                value.append(ClientVariable(text: String(char)))
                continue
            }
            let open = index
            while let inner = peek(index), inner != char, inner != "\n" {
                index += char == "'" && inner == "\\" && peek(index + 1) != "\n" ? 2 : 1
            }
            index = min(index, chars.count)
            let text = String(chars[open..<index])
            guard peek(index) == char else {
                // psql reports an unterminated string and drops the line.
                if char == "`" { escapes.append(.unreadable) }
                index = lineEnd(from: open)
                return arguments
            }
            index += 1
            switch char {
            case "`":
                // `:name` in it is a psql variable.
                let variable = text.firstMatch(of: /:['"{]?[A-Za-z_]/) != nil
                escapes.append(variable ? .unreadable : .command(text))
                // What it prints is not known.
                value.append(.unknown)
            case "'":
                // `''` and C escapes stand for characters not read here.
                let isExact = text.contains("\\") == false && (adjoins && chars[open - 2] == "'") == false
                value.append(ClientVariable(text: text, isExact: isExact))
            default:
                value.append(ClientVariable(text: "\"" + text + "\""))
            }
        }
        finish(&escapes)
        return arguments
    }

    /// The variable whose name starts here, after its `:`. Nil when it is
    /// plain text: `::`, a name nothing sets, and `:'name'` and `:"name"`,
    /// whose quotes stay on the value.
    private mutating func variableNamed() -> ClientVariable? {
        var end = index
        while let char = peek(end), char.isLetter || char.isNumber || char == "_" { end += 1 }
        guard client == .psql, end > index else { return nil }
        guard let held = variables[String(chars[index..<end])] ?? (namesUnknown ? .unknown : nil) else { return nil }
        index = end
        return held
    }

    /// What a backslash command leaves in psql's variables, and the
    /// programs it names in its environment.
    private mutating func setVariables(_ name: String, _ arguments: [ClientVariable]) {
        switch name {
        case "set":
            guard let variable = arguments.first?.text else { return }
            let value = arguments.dropFirst().reduce(into: ClientVariable()) { $0.append($1) }
            variables[variable] = value
            // `:c` in a query puts the value in its place, and a backslash
            // command in it runs.
            if value.text.contains("\\!") { escapes += backslashCommands(in: value) }
        case "unset":
            if let variable = arguments.first?.text { variables[variable] = nil }
        case "prompt":
            if let variable = arguments.last?.text { variables[variable] = .unknown }
        case "getenv":
            if let variable = arguments.first?.text { variables[variable] = .unknown }
        case "gset":
            namesUnknown = true
        case "cd":
            folder = arguments.first ?? ClientVariable(text: "~")
        case "setenv":
            guard let variable = arguments.first?.text, psqlProgramVariables.contains(variable) else { return }
            if arguments.count > 1 { escapes.append(arguments[1].command) }
        default:
            break
        }
    }

    /// `\\! cmd` in a quoted value is `\! cmd` once psql has read it.
    private func backslashCommands(in value: ClientVariable) -> [ClientEscape] {
        guard value.isKnown, let bang = value.text.firstRange(of: "\\!") else { return [.unreadable] }
        let command = value.text[bang.upperBound...].prefix { $0 != "\n" }
        return command.contains("\\") || command.contains("''") ? [.unreadable] : [.command(String(command))]
    }
}
