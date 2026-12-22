import Foundation
import RVDomain

/// `command` with each simple top-level `for` loop over literal words
/// written out once per word: `for w in keys log; do rv $w --help; done`
/// reads as `{ rv keys --help ; rv log --help ; }`. Every reader then sees
/// each command the loop runs instead of failing closed on `$w`. Judging
/// every pass at once never misses one the loop runs (a `break` only
/// runs fewer).
///
/// A loop unrolls only when the shell's reading is plain. Its header is
/// `for NAME in WORDS; do` (or a newline), each word plain text with no
/// expansion, glob, brace, tilde or backslash, at most `maxWords` of them.
/// Its body is one line of simple commands: no nested loop, conditional,
/// group, subshell, substitution, heredoc, `eval`, `source`, `read`,
/// `declare`, `local`, `export`, `printf -v`, `break` or `continue`, and
/// no assignment to NAME. NAME appears nowhere outside the loop. The
/// command never names `IFS`. Anything else is left exactly as written.
public func resolvingLiteralForLoops(_ command: ShellCommand) -> ShellCommand {
    let raw = command.rawValue
    guard raw.contains("for"), raw.contains("$"), raw.contains("IFS") == false else { return command }
    let matches: [NSTextCheckingResult]
    do {
        matches = try EngineRegex.literalForLoop.matches(in: raw)
    } catch {
        return command  // Every loop stays as written.
    }
    guard matches.isEmpty == false, matches.count <= 4 else { return command }
    // Every loop keyword in the command belongs to a matched loop: a
    // `done` the pattern stopped at early, or a loop it did not read,
    // leaves the command as written.
    let keywords = ShellPipeline.tokenize(raw).filter { $0.wasQuoted == false }.map(\.lexeme)
    for keyword in ["for", "do", "done"] where keywords.filter({ $0 == keyword }).count != matches.count {
        return command
    }
    if keywords.contains(where: { ["while", "until", "select"].contains($0) }) { return command }
    var out = raw
    // Last first, so earlier ranges stay valid.
    for match in matches.reversed() {
        guard let loop = Range(match.range(at: 2), in: raw),
              let name = Range(match.range(at: 3), in: raw).map({ String(raw[$0]) }),
              let words = Range(match.range(at: 4), in: raw).map({ String(raw[$0]) }),
              let body = Range(match.range(at: 5), in: raw).map({ String(raw[$0]) }),
              let values = literalWords(words),
              bodyIsPlain(body, name: name),
              nameStaysInLoop(name, raw: raw, loop: loop)
        else { return command }
        let passes = values.map { substituting(name, with: $0, in: body) }
        guard passes.contains(where: { $0 != body }) else { return command }
        let unrolled = "{ " + passes.joined(separator: " ; ") + " ; }"
        guard let target = Range(match.range(at: 2), in: out) else { return command }
        out.replaceSubrange(target, with: unrolled)
    }
    return ShellCommand(rawValue: out)
}

/// Most words one loop unrolls to; past it the loop stays as written.
let maxLiteralLoopWords = 16

extension EngineRegex {
    static let literalForLoop = EngineRegex(
        #"(^|[;&|\n]\s*)(for[ \t]+([A-Za-z_][A-Za-z0-9_]*)[ \t]+in[ \t]+([^;\n]*?)[ \t]*[;\n][ \t\n]*do[ \t]+([^\n]*?)[ \t]*;?[ \t]*\n?[ \t]*done)(?=[ \t]*($|[;&|\n<>]|[0-9]>))"#
    )
}

/// The loop's words as the shell reads them, or nil when one is not plain
/// text (an expansion, glob, brace, tilde, backslash or a quote inside a
/// value) or there are too many.
private func literalWords(_ text: String) -> [String]? {
    let tokens = ShellPipeline.tokenize(text)
    guard tokens.isEmpty == false, tokens.count <= maxLiteralLoopWords else { return nil }
    var values: [String] = []
    for token in tokens {
        let word = token.lexeme
        guard token.isNewline == false, word.isEmpty == false,
              word.contains(where: { "$`*?[]{}~\\\"'!;&|<>()#\t\n".contains($0) }) == false
        else { return nil }
        values.append(word)
    }
    // The raw text holds only the words and their plain quoting.
    guard text.contains(where: { "$`*?[]{}~\\!;&|<>()#".contains($0) }) == false else { return nil }
    return values
}

/// One line of simple commands that cannot change the loop's name or the
/// flow of control, and that uses the name.
private func bodyIsPlain(_ body: String, name: String) -> Bool {
    guard body.contains("$" + name) || body.contains("${" + name + "}") else { return false }
    if body.contains(where: { "`(){}\n\\".contains($0) }) || body.contains("<<") { return false }
    let words = Set(ShellPipeline.tokenize(body).map(\.lexeme))
    let refused: Set<String> = [
        "for", "while", "until", "if", "then", "else", "elif", "fi", "case", "esac", "do", "done", "select",
        "eval", "source", ".", "read", "readarray", "mapfile", "declare", "typeset", "local", "export",
        "unset", "let", "printf", "break", "continue", "exec", "alias", "function", "getopts", "set", "shift",
    ]
    if words.contains(where: refused.contains) { return false }
    // `NAME=…`, `NAME+=…`, `${NAME:=…}`, `${NAME::=…}`.
    if EngineRegex(#"(^|[^A-Za-z0-9_$])"# + name + #"\+?="#).isMatched(in: body, whenBroken: true) { return false }
    if body.contains("${" + name + ":") || body.contains("${" + name + "=") { return false }
    return true
}

/// NAME appears nowhere in `raw` outside the loop (after the loop it would
/// hold the last word; before it, a value rv does not model). A one-letter
/// option word (`mkdir -p` beside `for p in …`) names no variable and does
/// not count.
private func nameStaysInLoop(_ name: String, raw: String, loop: Range<String.Index>) -> Bool {
    let outside = String(raw[..<loop.lowerBound]) + " " + String(raw[loop.upperBound...])
    let escaped = NSRegularExpression.escapedPattern(for: name)
    let mention = EngineRegex(#"(?<![A-Za-z0-9_])(?<![ \t\n;]-)(?<!^-)"# + escaped + #"(?![A-Za-z0-9_])"#)
    return mention.isMatched(in: outside, whenBroken: true) == false
}

/// `body` with each `$NAME` / `${NAME}` outside single quotes replaced by
/// `value`. Unquoted, the value splits at its blanks as the shell splits
/// it; inside double quotes it stays one word.
private func substituting(_ name: String, with value: String, in body: String) -> String {
    let chars = Array(body)
    let nameChars = Array(name)
    var out = ""
    var quote: Character?
    var index = 0
    func isNameChar(_ c: Character) -> Bool { c.isLetter || c.isNumber || c == "_" }
    while index < chars.count {
        let c = chars[index]
        if let open = quote {
            if c == open { quote = nil }
        } else if c == "'" || c == "\"" {
            quote = c
        }
        if c == "$", quote != "'" {
            let rest = chars[(index + 1)...]
            if rest.starts(with: ["{"] + nameChars + ["}"]) {
                out += value
                index += nameChars.count + 3
                continue
            }
            if rest.starts(with: nameChars) {
                let after = index + 1 + nameChars.count
                if after >= chars.count || isNameChar(chars[after]) == false {
                    out += value
                    index = after
                    continue
                }
            }
        }
        out.append(c)
        index += 1
    }
    return out
}
