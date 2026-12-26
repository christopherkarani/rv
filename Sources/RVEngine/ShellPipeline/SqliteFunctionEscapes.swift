/// The programs a query of the sqlite3 shell runs through its own SQL
/// functions: `edit(value, 'cmd')` runs `cmd` on a file with the value in
/// it, and `load_extension(` loads native code. A command that is not one
/// string literal (`'rm'||' -rf ~'`) is unreadable.
func sqliteFunctionEscapes(in script: [Character]) -> [ClientEscape] {
    let text = String(script).lowercased()
    guard text.contains("edit") || text.contains("load_extension") else { return [] }
    let tokens = SqlToken.all(in: script)
    return tokens.indices.flatMap { index -> [ClientEscape] in
        guard index + 1 < tokens.count, tokens[index + 1] == .symbol("(") else { return [] }
        // A table of that name: `CREATE TABLE edit(…)`, `INSERT INTO edit(…)`.
        if index > 0, let before = tokens[index - 1].name, ["table", "into", "exists", "on", "references"].contains(before) {
            return []
        }
        switch tokens[index].name {
        case "load_extension": return [.unreadable]
        case "edit": return editor(tokens[(index + 2)...])
        default: return []
        }
    }
}

/// The second argument of the `edit(` whose arguments `tokens` start with.
/// With one, the value opens in the person's own editor.
private func editor(_ tokens: ArraySlice<SqlToken>) -> [ClientEscape] {
    var depth = 0
    var arguments: [[SqlToken]] = [[]]
    for token in tokens {
        if depth == 0, token == .symbol(")") { break }
        if depth == 0, token == .symbol(",") {
            arguments.append([])
            continue
        }
        if token == .symbol("(") { depth += 1 }
        if token == .symbol(")") { depth -= 1 }
        arguments[arguments.count - 1].append(token)
    }
    guard arguments.count > 1 else { return [] }
    if case .string(let command)? = arguments[1].first, arguments[1].count == 1 { return [.command(command)] }
    return [.unreadable]
}

private enum SqlToken: Equatable {
    case word(String)
    /// `"x"`, `` `x` `` and `[x]`: a name, or a string where no name fits.
    case quotedName(String)
    case string(String)
    case symbol(Character)

    /// The name it calls a function by.
    var name: String? {
        switch self {
        case .word(let name), .quotedName(let name): name.lowercased()
        case .string, .symbol: nil
        }
    }

    /// The tokens of a query, blanks and comments left out.
    static func all(in chars: [Character]) -> [SqlToken] {
        var tokens: [SqlToken] = []
        var index = 0
        func peek(_ position: Int) -> Character? { position < chars.count ? chars[position] : nil }
        func isWord(_ char: Character) -> Bool { char.isLetter || char.isNumber || char == "_" || char == "$" }
        while let char = peek(index) {
            if char == "-", peek(index + 1) == "-" {
                index = chars[index...].firstIndex(of: "\n") ?? chars.count
            } else if char == "/", peek(index + 1) == "*" {
                index += 2
                while index < chars.count, chars[index] != "*" || peek(index + 1) != "/" { index += 1 }
                index += 2
            } else if let close = ["'": "'", "\"": "\"", "`": "`", "[": "]"][char] as Character? {
                var text = ""
                index += 1
                while let inner = peek(index) {
                    index += 1
                    guard inner == close else {
                        text.append(inner)
                        continue
                    }
                    guard close != "]", peek(index) == close else { break }
                    text.append(close)
                    index += 1
                }
                tokens.append(char == "'" ? .string(text) : .quotedName(text))
            } else if isWord(char) {
                let end = chars[index...].firstIndex { isWord($0) == false } ?? chars.count
                tokens.append(.word(String(chars[index..<end])))
                index = end
            } else {
                if char.isWhitespace == false { tokens.append(.symbol(char)) }
                index += 1
            }
        }
        return tokens
    }
}
