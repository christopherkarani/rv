import Foundation
import RVDomain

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
/// Every line returned is a complete command. An escape whose quotes,
/// parens, heredoc or trailing backslash stay open would take the shell
/// lines after it into itself, so it comes back as `unscannableSegment`.
///
/// Nil when no command on the heredoc's header line is a database client.
func heredocClientEscapeLines(header: String, body: String, delimiterQuoted: Bool) -> [String]? {
    guard let client = heredocClient(header: header) else { return nil }
    let script = ClientScript(body, delimiterQuoted: delimiterQuoted)
    var lines: [String] = []
    var seen: Set<String> = []
    for escape in clientEscapes(in: script.chars, client: client) {
        var line = unscannableSegment
        if case .command(let text) = escape {
            let command = script.restored(text).trimmingCharacters(in: .whitespaces)
            if command.isEmpty { continue }
            if endsWithItsLine(command) { line = command }
        }
        guard seen.insert(line).inserted else { continue }
        guard lines.count < maxHeredocSubstitutions else { return lines + [unscannableSegment] }
        lines.append(line)
    }
    return lines
}

/// The database client on the heredoc's header line: a word of a command
/// that reaches that line, so a glued `mysql<<EOF` or `|mysql` and a
/// command continued onto the line with a backslash count.
private func heredocClient(header: String) -> HeredocClient? {
    let lineStart = header.lastIndex(of: "\n").map { header.index(after: $0) } ?? header.startIndex
    let lineOffset = header.utf8.distance(from: header.startIndex, to: lineStart)
    var words = ShellPipeline.tokenize(String(header[lineStart...])).map(\.lexeme)
    let bytes = Array(header.utf8)
    for command in ShellSyntax.parse(header).script.simpleCommands where command.span.utf8.upperBound > lineOffset {
        words += command.words.map {
            $0.staticText ?? String(decoding: bytes[$0.span.utf8.clamped(to: 0..<bytes.count)], as: UTF8.self)
        }
    }
    return words.lazy.compactMap { heredocDatabaseClients[basename($0).lowercased()] }.first
}

/// Whether a shell, and rv's own segment splitter, both read the line
/// after `command` as a command of its own.
private func endsWithItsLine(_ command: String) -> Bool {
    let next = "rv_next_line"
    let text = command + "\n" + next
    guard splitTopLevel(text).last == next else { return false }
    let parsed = ShellSyntax.parse(text)
    guard parsed.unresolved.contains(where: { $0.site == .syntax || $0.site == .limit }) == false,
          let last = parsed.script.lists.last, last.rest.isEmpty, last.first.commands.count == 1,
          case .simple(let simple) = last.first.commands[0]
    else { return false }
    return simple.words.map(\.staticText) == [next]
}

/// A heredoc body as the client reads it. With an unquoted delimiter the
/// shell first joins continued lines, drops the backslash of `\\`, `\$` and
/// `` \` ``, and runs each substitution. What one prints is unknown, so it
/// is one placeholder character here: its text opens no SQL quote.
private struct ClientScript {
    private(set) var chars: [Character] = []
    private var substitutions: [Character: String] = [:]

    init(_ body: String, delimiterQuoted: Bool) {
        // Swift reads CR LF as one character, which is not "\n".
        let text = Array(body.replacingOccurrences(of: "\r\n", with: "\n"))
        guard delimiterQuoted == false else {
            chars = text
            return
        }
        let raw = joiningLineContinuations(text)
        var index = 0
        while index < raw.count {
            let following = index + 1 < raw.count ? raw[index + 1] : nil
            if raw[index] == "\\", let following, "\\$`".contains(following) {
                chars.append(following)
                index += 2
                continue
            }
            let span: (inner: String, next: Int)? = switch (raw[index], following) {
            case ("$", "("?): matchDollarParen(raw, open: index + 1)
            case ("`", _): matchBacktick(raw, open: index)
            default: nil
            }
            if let span, let scalar = Unicode.Scalar(0xF0000 + substitutions.count) {
                substitutions[Character(scalar)] = String(raw[index..<span.next])
                chars.append(Character(scalar))
                index = span.next
                continue
            }
            chars.append(raw[index])
            index += 1
        }
    }

    /// `text` with its substitutions written out again.
    func restored(_ text: String) -> String {
        substitutions.isEmpty ? text : text.map { substitutions[$0] ?? String($0) }.joined()
    }
}

/// The client families whose script syntax differs.
enum HeredocClient: Sendable {
    /// mysql, mariadb: `system cmd`, `\! cmd`, `pager cmd`, `\P cmd`.
    case mysql
    /// psql: `\! cmd`, `\o |cmd`, `\g |cmd`, `\w |cmd`, `` `cmd` `` in any
    /// backslash command's argument; `PROGRAM` unreadable.
    case psql
    /// sqlite3, duckdb: `.shell`, `.system`, `.output|.once|.import|.read |cmd`,
    /// each also under the shorter names the client takes; `.load` unreadable.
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

enum ClientEscape: Equatable {
    case command(String)
    case unreadable
}

private func clientEscapes(in script: [Character], client: HeredocClient) -> [ClientEscape] {
    let lines = script.split(separator: "\n", omittingEmptySubsequences: false).map(Array.init)
    switch client {
    case .mysql:
        // Long-form commands are read at the start of a line only.
        return lines.flatMap { line -> [ClientEscape] in
            let trimmed = String(line.drop(while: \.isWhitespace))
            for word in ["system", "pager"] where startsWithWord(trimmed.lowercased(), word) {
                return [.command(String(trimmed.dropFirst(word.count)))]
            }
            return []
        } + backslashEscapes(in: script, lines: lines, client: client)
    case .psql:
        return backslashEscapes(in: script, lines: lines, client: client)
    case .sqlite:
        return lines.flatMap(sqliteEscapes)
    case .sqlcmd:
        return lines.flatMap { line -> [ClientEscape] in
            let trimmed = String(line.drop(while: \.isWhitespace))
            for prefix in ["!!", ":!!"] where trimmed.hasPrefix(prefix) {
                return [.command(String(trimmed.dropFirst(prefix.count)))]
            }
            return []
        }
    case .mongo:
        return mongoRunsProgram(String(script).lowercased()) ? [.unreadable] : []
    }
}

private func startsWithWord(_ text: String, _ word: String) -> Bool {
    guard text.hasPrefix(word) else { return false }
    let after = text.dropFirst(word.count).first
    return after == nil || after?.isWhitespace == true || after == ";"
}

// MARK: - sqlite dot commands

/// A word of a dot command. `exact` is false for a double-quoted word
/// with a backslash, whose C escapes are not read here.
private struct SqliteWord {
    var text: String
    var exact = true
}

/// One dot command. sqlite takes any prefix of a command's name that no
/// earlier command claims, splits the line into arguments itself, and for
/// a program joins them back with blanks: `.shell echo 'a;b'` runs
/// `echo a;b`.
private func sqliteEscapes(in line: [Character]) -> [ClientEscape] {
    let trimmed = line.drop(while: \.isWhitespace)
    guard trimmed.first == "." else { return [] }
    let words = sqliteArguments(trimmed.dropFirst())
    guard let name = words.first?.text.lowercased() else { return [] }
    let arguments = words.dropFirst()
    func isShort(for command: String, atLeast count: Int) -> Bool { name.count >= count && command.hasPrefix(name) }
    func escape(_ used: ArraySlice<SqliteWord>, _ command: String) -> [ClientEscape] {
        used.allSatisfy(\.exact) ? [.command(command)] : [.unreadable]
    }

    if isShort(for: "shell", atLeast: 2) || isShort(for: "system", atLeast: 2) {
        let command = arguments.map { $0.text.contains(" ") ? "\"" + $0.text + "\"" : $0.text }
        return escape(arguments, command.joined(separator: " "))
    }
    if isShort(for: "load", atLeast: 1) { return [.unreadable] }
    let output = isShort(for: "output", atLeast: 1) || isShort(for: "once", atLeast: 2)
    guard output || isShort(for: "import", atLeast: 1) || isShort(for: "read", atLeast: 3) else { return [] }
    // Options may come before the file, and `--colsep "|"` is one of them.
    let pipes = arguments.indices.filter { arguments[$0].text.hasPrefix("|") }
    if let first = pipes.first, output {
        let used = arguments[first...]
        return escape(used, String(used.map(\.text).joined(separator: " ").dropFirst()))
    }
    if pipes.isEmpty == false {
        return pipes.flatMap { escape(arguments[$0...$0], String(arguments[$0].text.dropFirst())) }
    }
    // `.once -x` / `-e` opens the result in another program.
    return isShort(for: "once", atLeast: 2) && arguments.first?.text.hasPrefix("-") == true ? [.unreadable] : []
}

/// The words of a dot command as sqlite splits them.
private func sqliteArguments(_ line: ArraySlice<Character>) -> [SqliteWord] {
    var words: [SqliteWord] = []
    var rest = line.drop(while: \.isWhitespace)
    while let first = rest.first {
        if first == "'" || first == "\"" {
            var end = rest.startIndex + 1
            while end < rest.endIndex, rest[end] != first {
                end += first == "\"" && rest[end] == "\\" ? 2 : 1
            }
            end = min(end, rest.endIndex)
            let text = String(rest[(rest.startIndex + 1)..<end])
            words.append(SqliteWord(text: text, exact: first == "'" || text.contains("\\") == false))
            rest = rest[min(end + 1, rest.endIndex)...]
        } else {
            let word = rest.prefix { $0.isWhitespace == false }
            words.append(SqliteWord(text: String(word)))
            rest = rest[word.endIndex...]
        }
        rest = rest.drop(while: \.isWhitespace)
    }
    return words
}

// MARK: - mongo program runners

/// A mongo shell call that starts a program. `run(` is also a common name
/// for a script's own function: calls after its declaration are that
/// function's.
private func mongoRunsProgram(_ script: String) -> Bool {
    let runner = /(?:^|[^a-z0-9_$.])(runprogram|_?runmongoprogram|startmongoprogram|require)\s*\(/
    if script.firstMatch(of: runner) != nil { return true }
    let calls = script.matches(of: /(?:^|[^a-z0-9_$.])run\s*\(/)
    guard let first = calls.first else { return false }
    // The declaration must hold for every call: at the start of a line, in
    // no block or comment, a function written out (`run = runProgram` is not).
    let declaration = /(?:^|\n)[ \t]*(?:(?:async\s+)?function\s+run\s*\(|(?:const|let|var)\s+run\s*=\s*(?:async\s*)?(?:function\b|\([^()]*\)\s*=>))/
    guard let own = script.firstMatch(of: declaration), own.range.lowerBound <= first.range.lowerBound,
          script.contains("runprogram") == false, script.contains("mongoprogram") == false
    else { return true }
    let before = script[..<own.range.lowerBound]
    func count(_ text: String) -> Int { before.components(separatedBy: text).count }
    return count("{") != count("}") || count("/*") != count("*/")
}
