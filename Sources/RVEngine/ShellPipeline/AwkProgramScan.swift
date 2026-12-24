import Foundation

/// What an awk program's text does besides print to its own output.
struct AwkProgramEffects {
    /// A `system(...)` call, or an unquoted `|` that is not `||` (a pipe to
    /// or from a command).
    var runsCommand = false
    /// Each unparenthesized `>`/`>>` inside a `print`/`printf` statement
    /// (output redirection).
    var redirects: [Redirect] = []

    struct Redirect {
        /// The file, where the program writes its name out (`> "out"`).
        var file: String?
        /// `>>`: what the file holds stays.
        var appends = false
    }

    /// A `>` inside parentheses is a comparison, and `|` or `>` inside
    /// strings and `/regex/` literals is data.
    init(_ code: String) {
        runsCommand = matches(code, pattern: #"\bsystem\s*\("#)
        let chars = Array(code)
        var index = 0
        var depth = 0
        var inPrint = false
        var previous: Character?
        while index < chars.count {
            let char = chars[index]
            if char == "\"" {
                index = indexAfterAwkString(chars, openAt: index)
                previous = "\""
                continue
            }
            if char == "/", regexMayStart(after: previous) {
                index = indexAfterAwkRegex(chars, openAt: index)
                previous = "/"
                continue
            }
            if char.isLetter || char == "_" {
                var end = index
                while end < chars.count, chars[end].isLetter || chars[end].isNumber || chars[end] == "_" {
                    end += 1
                }
                let word = String(chars[index..<end])
                if word == "print" || word == "printf" { inPrint = true }
                previous = chars[end - 1]
                index = end
                continue
            }
            switch char {
            case "|":
                if index + 1 < chars.count, chars[index + 1] == "|" {
                    index += 2
                    previous = "|"
                    continue
                }
                runsCommand = true
            case "(", "[":
                depth += 1
            case ")", "]":
                depth = max(0, depth - 1)
            case ">":
                if inPrint, depth == 0, let redirect = awkRedirect(chars, at: index) {
                    redirects.append(redirect)
                    if redirect.appends { index += 1 }
                }
            case ";", "}", "\n":
                if depth == 0 { inPrint = false }
            default:
                break
            }
            if char.isWhitespace == false { previous = char }
            index += 1
        }
    }
}

/// True when an awk program can run a command or write a file.
func awkCodeCanSpawn(_ code: String) -> Bool {
    let effects = AwkProgramEffects(code)
    return effects.runsCommand || effects.redirects.isEmpty == false
}

/// The redirect that opens at `index`. Nil for `> "/dev/stdout"`,
/// `"/dev/stderr"` and `"/dev/null"` (also `>>`): they write to a standard
/// stream, not a file.
private func awkRedirect(_ chars: [Character], at index: Int) -> AwkProgramEffects.Redirect? {
    var redirect = AwkProgramEffects.Redirect()
    var cursor = index + 1
    if cursor < chars.count, chars[cursor] == ">" {
        redirect.appends = true
        cursor += 1
    }
    while cursor < chars.count, chars[cursor] == " " || chars[cursor] == "\t" { cursor += 1 }
    guard cursor < chars.count, chars[cursor] == "\"" else { return redirect }
    let end = indexAfterAwkString(chars, openAt: cursor)
    guard end - 1 > cursor, chars[end - 1] == "\"" else { return redirect }
    let text = String(chars[(cursor + 1)..<(end - 1)])
    if ["/dev/stdout", "/dev/stderr", "/dev/null"].contains(text) { return nil }
    // `"out" i`: the string is only a part of the name.
    let after = chars[end...].first { $0 != " " && $0 != "\t" }
    if text.contains("\\") == false, after.map({ ";}\n".contains($0) }) ?? true { redirect.file = text }
    return redirect
}

/// A `/` starts a regex literal where an operand is expected, not after an
/// identifier, number, or closing bracket (division).
private func regexMayStart(after previous: Character?) -> Bool {
    guard let previous else { return true }
    return "{(,;!~&|=<>+-*%^?:\n".contains(previous)
}

private func indexAfterAwkString(_ chars: [Character], openAt open: Int) -> Int {
    var index = open + 1
    while index < chars.count {
        if chars[index] == "\\" {
            index += 2
            continue
        }
        if chars[index] == "\"" { return index + 1 }
        index += 1
    }
    return chars.count
}

/// Skips a `/regex/`, honoring escapes and `[...]` classes that may hold `/`.
private func indexAfterAwkRegex(_ chars: [Character], openAt open: Int) -> Int {
    var index = open + 1
    var inClass = false
    while index < chars.count {
        let char = chars[index]
        if char == "\\" {
            index += 2
            continue
        }
        if char == "[" { inClass = true }
        if char == "]" { inClass = false }
        if char == "/", inClass == false { return index + 1 }
        index += 1
    }
    return chars.count
}
