import Foundation

/// A database client reads a heredoc body as its own script, and every
/// common client can run a program from that script: mysql `system`, `\!`
/// and `pager`, psql `\!` and `\o`/`\g`/`\w |cmd`, sqlite `.shell`,
/// `.system` and `.output |cmd`, sqlcmd `!!`. The body is masked as data
/// like any other, but each such escape comes back as a shell line of its
/// own, so `mysql <<EOF` + `system rm -rf ~` is judged as `rm -rf ~`
/// while plain SQL stays data. An escape this cannot read exactly (a
/// native extension load, a mongo shell program call, `COPY … PROGRAM`)
/// adds `unscannableSegment`, which fails closed.
///
/// Nil when no word on the heredoc's header line is a database client.
func heredocClientEscapeLines(header: String, body: String) -> [String]? {
    let headerLine = header.split(separator: "\n", omittingEmptySubsequences: false).last.map(String.init) ?? header
    let words = ShellPipeline.tokenize(headerLine).map { basename($0.lexeme).lowercased() }
    guard let client = words.lazy.compactMap({ heredocDatabaseClients[$0] }).first else { return nil }
    var lines: [String] = []
    for rawLine in body.split(separator: "\n", omittingEmptySubsequences: false) {
        for escape in clientEscapes(in: String(rawLine), client: client) {
            switch escape {
            case .command(let text):
                let command = text.trimmingCharacters(in: .whitespaces)
                if command.isEmpty == false { lines.append(command) }
            case .unreadable:
                lines.append(unscannableSegment)
            }
        }
        if lines.count > maxHeredocSubstitutions {
            return Array(lines.prefix(maxHeredocSubstitutions)) + [unscannableSegment]
        }
    }
    return lines
}

/// The client families whose script syntax differs.
enum HeredocClient: Sendable {
    /// mysql, mariadb: `system cmd`, `\! cmd`, `pager cmd`, `\P cmd`.
    case mysql
    /// psql: `\! cmd`, `\o |cmd`, `\g |cmd`, `\w |cmd`; `PROGRAM` unreadable.
    case psql
    /// sqlite3, duckdb: `.shell`, `.system`, `.output|.once|.import|.read |cmd`; `.load` unreadable.
    case sqlite
    /// sqlcmd: `!! cmd`, `:!! cmd`.
    case sqlcmd
    /// mongo, mongosh: program runners and `require(` are unreadable.
    case mongo
}

let heredocDatabaseClients: [String: HeredocClient] = [
    "mysql": .mysql, "mariadb": .mysql,
    "psql": .psql,
    "sqlite3": .sqlite, "sqlite": .sqlite, "duckdb": .sqlite,
    "sqlcmd": .sqlcmd,
    "mongo": .mongo, "mongosh": .mongo,
]

private enum ClientEscape: Equatable {
    case command(String)
    case unreadable
}

private func clientEscapes(in line: String, client: HeredocClient) -> [ClientEscape] {
    let trimmed = line.drop(while: \.isWhitespace)
    let lowered = trimmed.lowercased()
    switch client {
    case .mysql:
        // Long-form commands are read at the start of a line only.
        for word in ["system", "pager"] where startsWithWord(lowered, word) {
            return [.command(String(trimmed.dropFirst(word.count)))]
        }
        return backslashCommands(in: line).compactMap { name, rest in
            name == "!" || name == "P" ? .command(rest) : nil
        }
    case .psql:
        if runsCopyProgram(lowered) { return [.unreadable] }
        return backslashCommands(in: line).compactMap { name, rest in
            if name == "!" { return .command(rest) }
            if ["o", "out", "g", "gx", "w", "write"].contains(name) {
                let target = rest.drop(while: \.isWhitespace)
                return target.hasPrefix("|") ? .command(String(target.dropFirst())) : nil
            }
            return nil
        }
    case .sqlite:
        guard trimmed.hasPrefix(".") else { return [] }
        let name = lowered.dropFirst().prefix { $0.isLetter }
        let rest = trimmed.dropFirst(1 + name.count)
        switch name {
        case "shell", "system":
            return [.command(String(rest))]
        case "load":
            return [.unreadable]
        case "output", "once", "import", "read":
            let argument = rest.drop(while: \.isWhitespace)
            let unquoted = argument.first == "'" || argument.first == "\"" ? argument.dropFirst() : argument
            guard unquoted.hasPrefix("|") else {
                // `.once -x` / `-e` opens the result in another program.
                return name == "once" && argument.hasPrefix("-") ? [.unreadable] : []
            }
            var command = String(unquoted.dropFirst())
            if let quote = argument.first, quote == "'" || quote == "\"", let close = command.lastIndex(of: quote) {
                command = String(command[..<close])
            }
            return [.command(command)]
        default:
            return []
        }
    case .sqlcmd:
        for prefix in ["!!", ":!!"] where lowered.hasPrefix(prefix) {
            return [.command(String(trimmed.dropFirst(prefix.count)))]
        }
        return []
    case .mongo:
        let runner = /(?:^|[^a-z0-9_$.])(run|runprogram|_?runmongoprogram|startmongoprogram|require)\s*\(/
        return lowered.firstMatch(of: runner) != nil ? [.unreadable] : []
    }
}

private func startsWithWord(_ text: String, _ word: String) -> Bool {
    guard text.hasPrefix(word) else { return false }
    let after = text.dropFirst(word.count).first
    return after == nil || after?.isWhitespace == true || after == ";"
}

/// `COPY … PROGRAM '…'` (also `\copy`): the server or psql runs a
/// program whose quoting this does not read.
private func runsCopyProgram(_ lowered: String) -> Bool {
    lowered.contains("copy") && lowered.firstMatch(of: /\bprogram\s+(e?'|\$)/) != nil
}

/// Backslash commands outside SQL quotes, each with the rest of its line:
/// `\! ls` → ("!", " ls"), `\g |cat` → ("g", " |cat"). A client reads a
/// backslash command anywhere on a line, and its argument to the end.
/// Whether `\'` ends a quoted string differs by client and setting
/// (mysql: no; psql's standard strings: yes), so both readings are taken.
private func backslashCommands(in line: String) -> [(String, String)] {
    var seen: Set<String> = []
    return (backslashCommands(in: line, escapesInQuotes: false) + backslashCommands(in: line, escapesInQuotes: true))
        .filter { seen.insert($0.0 + "\u{0}" + $0.1).inserted }
}

private func backslashCommands(in line: String, escapesInQuotes: Bool) -> [(String, String)] {
    let chars = Array(line)
    var quote: Character?
    var index = 0
    while index < chars.count {
        let char = chars[index]
        if let open = quote {
            if escapesInQuotes, char == "\\" {
                index += 2
                continue
            }
            if char == open { quote = nil }
            index += 1
            continue
        }
        if char == "'" || char == "\"" {
            quote = char
            index += 1
            continue
        }
        if char == "\\", index + 1 < chars.count {
            let nameStart = index + 1
            var nameEnd = nameStart + 1
            if chars[nameStart].isLetter {
                while nameEnd < chars.count, chars[nameEnd].isLetter { nameEnd += 1 }
            }
            let name = String(chars[nameStart..<nameEnd])
            let rest = String(chars[nameEnd...])
            // The argument runs to the end of the line; a later `\` command
            // on the same line is read from that argument's own scan.
            return [(name, rest)] + backslashCommands(in: rest, escapesInQuotes: escapesInQuotes)
                .filter { _ in name != "!" && name != "P" }
        }
        index += 1
    }
    return []
}
