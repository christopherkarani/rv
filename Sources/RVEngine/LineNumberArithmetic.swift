import Foundation
import RVDomain

/// `command` with the arithmetic in a `sed` line-range script written as a
/// number when its only names hold a line number from `grep -n`:
/// `n=$(grep -n 'func x' f.swift | cut -d: -f1); sed -n "$((n-8)),$((n+90))p"
/// f.swift` reads as `… sed -n "1,1p" f.swift`. Readers then see a print
/// script instead of failing closed on arithmetic over an unknown name
/// (whose value could hold `a[$(cmd)]`, which arithmetic runs).
///
/// The name's value is a line number, nothing else, only when:
///
/// - it is set once, as a whole command (`NAME=$(…)` after the start, `;`,
///   a line break, `{`, `do` or `then`, and followed by `;` or a line
///   break), to `[CMD |] grep -OPTS 'PATTERN' [FILE] [| head|tail -N] |
///   cut -d: -f1`, where grep's options include `-n` and are only `-n`,
///   `-E`, `-F`, `-G`, `-i`, `-w`, `-x`, `-v`, `-o`, `-s` or `-m N`, the
///   pattern is quoted with no `$` or backquote (in double quotes, a
///   backslash only before a character it does not escape), and FILE is one
///   plain literal word (no expansion, glob or space: two files, or a
///   recursive search, prefix each line with a file name, which can be
///   anything) or absent (stdin, which grep never names);
/// - nothing else in the command may set it (`read`, `for`, `let`,
///   `declare`, `local`, `export`, `printf -v`, `mapfile`, `getopts`,
///   `eval`, `source`, another `NAME=`, `NAME+=`, `NAME[`, `((`);
/// - the use comes after the assignment in the same block: no `)`, `}`,
///   `done`, `fi`, `esac`, `else`, `elif` or `;;` closes it between them,
///   so the use never runs without the assignment before it.
///
/// Only a use inside the script word of a `sed` that does nothing but
/// print or delete line ranges is rewritten: a double-quoted word of
/// digits, `,`, `;`, `p`, `d`, `q`, `$` and `$((…))` whose arithmetic
/// holds only such names, digits, `+ - * /` and spaces, given right after
/// `sed` and its `-n`/`-E` options. The number does not change what that
/// script does; anywhere else (a `kill`, a path) it might, so those uses
/// stay as written.
public func resolvingLineNumberArithmetic(_ command: ShellCommand) -> ShellCommand {
    let raw = command.rawValue
    guard raw.contains("$(("), raw.contains("grep"), raw.contains("cut"), let assignment = lineNumberAssignment
    else { return command }
    if bannedSetters.contains(where: { raw.range(of: $0, options: .regularExpression) != nil }) { return command }
    let ns = raw as NSString
    var names: [String: Int] = [:]
    for match in assignment.matches(in: raw, range: NSRange(location: 0, length: ns.length)) {
        let name = ns.substring(with: match.range(at: 1))
        // Without `-n`, `cut` keeps the matched line's own text.
        guard ns.substring(with: match.range(at: 2)).contains("n"), setsOnce(name, in: raw) else { continue }
        names[name] = match.range.location + match.range.length
    }
    guard names.isEmpty == false, let script = sedRangeScript else { return command }
    var out = raw
    for match in script.matches(in: raw, range: NSRange(location: 0, length: ns.length)).reversed() {
        let word = match.range(at: 1)
        let text = ns.substring(with: word)
        guard let rewritten = numbering(text, names: names, at: word.location, in: raw) else { continue }
        out = (out as NSString).replacingCharacters(in: word, with: rewritten)
    }
    return out == raw ? command : ShellCommand(rawValue: out)
}

// swallow: a pattern that fails to compile leaves the command as written
private let lineNumberAssignment = try? NSRegularExpression(
    pattern: #"(?:^|(?<=[;\n{])|(?<=\bdo)|(?<=\bthen))[ \t]*([A-Za-z_][A-Za-z0-9_]*)=\$\((?:[^()`;&|\n<>]+\|[ \t]*)?grep((?:[ \t]+-(?:[nEFGiwxvos]+|m[ \t]*[0-9]+))+)[ \t]+(?:'[^'$`\n]*'|"(?:[^"$`\\\n]|\\[^"$`\\\n])*")(?:[ \t]+[A-Za-z0-9_./@%+,:][A-Za-z0-9_./@%+=,:-]*)?[ \t]*(?:\|[ \t]*(?:head|tail)[ \t]+-(?:n[ \t]*)?[0-9]+[ \t]*)?\|[ \t]*cut[ \t]+-d[ \t]*(?::|':'|":")[ \t]+-f[ \t]*1[ \t]*\)(?=[ \t]*[;\n])"#)

// swallow: a pattern that fails to compile leaves the command as written
private let sedRangeScript = try? NSRegularExpression(
    pattern: #"(?:^|(?<=[;\n{|&(]))[ \t]*(?:do[ \t]+|then[ \t]+)?g?sed(?:[ \t]+-[nE]+)*[ \t]+("(?:[0-9,;pdq$ ]|\$\(\([A-Za-z0-9_$ +*/-]*\)\))*")"#)

private let bannedSetters = [
    #"\b(read|readarray|mapfile|getopts|let|declare|typeset|local|export|eval|source|printf|select)\b"#,
    #"(^|[^$])\(\("#,
    #"(^|[;\n&|({]\s*)\.\s"#,
]

/// Whether `name` is assigned exactly once and never a loop variable or array.
private func setsOnce(_ name: String, in raw: String) -> Bool {
    let assigned = raw.components(separatedBy: name + "=").count - 1
    guard assigned == 1 else { return false }
    let patterns = [
        "(?<![A-Za-z0-9_])" + name + #"(\+=|\[)"#, #"\bfor[ \t]+"# + name + "(?![A-Za-z0-9_])",
    ]
    let others = patterns.contains { raw.range(of: $0, options: .regularExpression) != nil }
    // `NAME=`, `NAME+=`, `NAME++` in arithmetic: only the assignment itself.
    let arithmeticSets = raw.matches(of: "(?<![A-Za-z0-9_$])" + name + #"[ \t]*(\+\+|--|[-+*/%]?=(?!=))"#)
    return others == false && arithmeticSets == 1
}

/// `word` (a double-quoted sed script at `offset` in `raw`) with each
/// `$((…))` over known line-number names written as `1`, or nil when one
/// names anything else or comes before its name's assignment or outside
/// its block.
private func numbering(_ word: String, names: [String: Int], at offset: Int, in raw: String) -> String? {
    // swallow: a pattern that fails to compile leaves the word as written
    guard let arithmetic = try? NSRegularExpression(pattern: #"\$\(\(([^()]*)\)\)"#) else { return nil }
    let ns = word as NSString
    var out = word
    var changed = false
    for match in arithmetic.matches(in: word, range: NSRange(location: 0, length: ns.length)).reversed() {
        let expression = ns.substring(with: match.range(at: 1))
        let used = Set(expression.split(whereSeparator: { ($0.isLetter || $0.isNumber || $0 == "_") == false })
            .map(String.init).filter { $0.first?.isNumber == false })
        guard used.isEmpty == false else { continue }
        for name in used {
            guard let end = names[name], end <= offset, staysInBlock(raw, from: end, to: offset) else { return nil }
        }
        out = (out as NSString).replacingCharacters(in: match.range, with: "1")
        changed = true
    }
    return changed ? out : nil
}

/// Whether no block closes between `start` and `end` of `raw` (outside
/// quotes and substitutions): the text between runs straight through.
private func staysInBlock(_ raw: String, from start: Int, to end: Int) -> Bool {
    let ns = raw as NSString
    guard start <= end, end <= ns.length else { return false }
    let between = Array(ns.substring(with: NSRange(location: start, length: end - start)))
    var quote: Character?
    var depth = 0
    var plain = ""
    var index = 0
    while index < between.count {
        let char = between[index]
        if let open = quote {
            if char == open { quote = nil } else if open == "\"", char == "\\" { index += 1 }
            if open == "\"", char == "$", index + 1 < between.count, between[index + 1] == "(" {
                return false
            }
            index += 1
            continue
        }
        switch char {
        case "'", "\"":
            quote = char
        case "\\":
            index += 1
        case "$" where index + 1 < between.count && between[index + 1] == "(":
            depth += 1
            index += 1
        case "(":
            if depth > 0 { depth += 1 } else { return false }
        case ")":
            if depth == 0 { return false }
            depth -= 1
        default:
            if depth == 0 { plain.append(char) }
        }
        index += 1
    }
    guard quote == nil, depth == 0 else { return false }
    if plain.contains("}") || plain.contains(";;") { return false }
    let words = Set(plain.split(whereSeparator: { ($0.isLetter || $0.isNumber || $0 == "_") == false }).map(String.init))
    return ["done", "fi", "esac", "else", "elif"].contains(where: words.contains) == false
}

private extension String {
    func matches(of pattern: String) -> Int {
        // swallow: a pattern that fails to compile counts as many sets (fail closed)
        guard let regex = try? NSRegularExpression(pattern: pattern) else { return Int.max }
        return regex.numberOfMatches(in: self, range: NSRange(location: 0, length: (self as NSString).length))
    }
}
