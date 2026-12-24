import Foundation

/// Words that introduce a command without being one: control-flow keywords
/// (`then rm -r ~`, `! rm -r ~`) and prefix builtins that run their operand
/// (`time -p rm -r ~`, `exec -- rm -r ~`, `coproc rm -r ~`). The real command
/// is the remainder.
private let leadingReservedWords: Set<String> = [
    "if", "then", "else", "elif", "while", "until", "do", "!",
    "time", "coproc", "exec", "builtin",
]

/// Prefix builtins whose own option words precede the command.
private let optionTakingHeads: Set<String> = ["time", "exec", "builtin"]

/// `exec` options that consume the following word.
private let execValueOptions: Set<String> = ["-a"]

private func isBlank(_ character: Character) -> Bool {
    character == " " || character == "\t"
}

/// Strips what precedes the executed command of one top-level piece:
/// reserved words (also when glued to a paren: `if(rm -r ~)`), function
/// definition heads, and `case` headers and arm patterns. Carries the
/// `case ... esac` nesting across the pieces of one split.
/// A segment rv could not scan (head stripping that never settled, a group
/// opener that does not peel). It is a dynamic `sh -c` payload, which the
/// unwrap always limits, so the command fails closed instead of passing on
/// text nobody inspected.
package let unscannableSegment = #"sh -c "$rv_unscannable""#

/// In place of shell arithmetic over a name rv cannot prove holds a number
/// (`$((n-2))` with `n` from a `grep -n`): a dynamic `sh -c` payload like
/// `unscannableSegment`, so enforce limits it the same way. Kept apart so
/// the lean list can run it after a copy, as text rv cannot read (Chris,
/// 21 Dec 2026), while a segment rv could not scan at all still stops.
package let unknownArithmeticSegment = #"sh -c "$rv_arithmetic""#

struct SegmentHeadState {
    private var caseDepth = 0
    /// The structure words `strip` took off the piece it was last given.
    private(set) var structure: [ShellStructureWord] = []

    /// The command text of `piece`, or nil when the piece is pure syntax
    /// (`case x in`, `esac`, a bare pattern list).
    mutating func strip(_ piece: String) -> String? {
        structure = []
        var current = stripLeadingReservedWords(piece, noting: &structure)
        var settled = false
        // A pattern that does not compile cannot show where the command
        // starts: the piece is unscannable, never a head-less allow.
        do {
        for _ in 0..<8 {
            let before = current
            if let rest = Self.caseBody(of: current) {
                caseDepth += 1
                structure.append(.case)
                guard rest.isEmpty == false else { return nil }
                current = stripLeadingReservedWords(rest, noting: &structure)
            } else if current == "esac" {
                caseDepth = max(0, caseDepth - 1)
                structure.append(.esac)
                return nil
            } else if caseDepth > 0, let rest = try Self.afterArmPattern(current) {
                structure.append(.arm)
                guard rest.isEmpty == false else { return nil }
                current = stripLeadingReservedWords(rest, noting: &structure)
            } else if let rest = try Self.afterFunctionHead(current) {
                structure.append(.function(Self.functionName(String(current.dropLast(rest.count)))))
                current = stripLeadingReservedWords(rest, noting: &structure)
            }
            if current == before {
                settled = true
                break
            }
        }
        } catch {
            return unscannableSegment
        }
        return settled ? current : unscannableSegment
    }

    /// `f` for the head `f() ` or `function f `.
    private static func functionName(_ head: String) -> String {
        let words = head.split(whereSeparator: { $0.isWhitespace || $0 == "(" || $0 == ")" }).map(String.init)
        return (words.first == "function" ? words.dropFirst().first : words.first) ?? ""
    }

    /// `case WORD in rest` becomes `rest`; nil when `text` is no case header.
    /// WORD may hold spaces inside quotes, `$(...)`, `${...}` or backticks.
    /// A header with no arm (`case x in`, or `case x in a` before a `|`)
    /// has no command, so a remainder without `)` is dropped. A `case ` text
    /// whose header cannot be scanned still enters case mode (fail closed:
    /// the whole piece is dropped and its substitutions are scanned by the
    /// caller).
    private static func caseBody(of text: String) -> String? {
        guard text.hasPrefix("case ") || text.hasPrefix("case\t") else { return nil }
        let chars = Array(text)
        var index = 4
        while index < chars.count, isBlank(chars[index]) { index += 1 }
        guard let wordEnd = endOfCaseWord(chars, from: index), wordEnd > index else { return "" }
        var cursor = wordEnd
        while cursor < chars.count, chars[cursor].isWhitespace { cursor += 1 }
        guard cursor + 1 < chars.count, chars[cursor] == "i", chars[cursor + 1] == "n" else { return "" }
        cursor += 2
        if cursor < chars.count, chars[cursor].isLetter || chars[cursor].isNumber || chars[cursor] == "_" {
            return ""
        }
        while cursor < chars.count, chars[cursor].isWhitespace { cursor += 1 }
        let rest = String(chars[cursor...])
        return rest.contains(")") ? rest : ""
    }

    /// End index of the shell word starting at `start`: blanks end it unless
    /// inside quotes, `$(...)`, `${...}` or backticks. Nil when unterminated.
    private static func endOfCaseWord(_ chars: [Character], from start: Int) -> Int? {
        var index = start
        var parens = 0
        var braces = 0
        var quote: Character?
        while index < chars.count {
            let char = chars[index]
            if let open = quote {
                if char == "\\", open != "'" { index += 1 } else if char == open { quote = nil }
            } else if char == "\\" {
                index += 1
            } else if char == "'" || char == "\"" || char == "`" {
                quote = char
            } else if char == "$", index + 1 < chars.count, chars[index + 1] == "(" {
                parens += 1
                index += 1
            } else if char == "$", index + 1 < chars.count, chars[index + 1] == "{" {
                braces += 1
                index += 1
            } else if char == ")", parens > 0 {
                parens -= 1
            } else if char == "}", braces > 0 {
                braces -= 1
            } else if char.isWhitespace, parens == 0, braces == 0 {
                return index
            }
            index += 1
        }
        return quote == nil && parens == 0 && braces == 0 ? index : nil
    }

    /// `pattern) cmd` or `(pattern) cmd` becomes `cmd`. Only called inside a
    /// `case`, where a pattern head cannot be a command.
    private static func afterArmPattern(_ text: String) throws(PatternCompileError) -> String? {
        guard let range = try EngineRegex.caseArmPattern.firstRange(in: text) else { return nil }
        return String(text[range.upperBound...])
    }

    /// `name() body`, `name () body`, `function name body` become `body`.
    private static func afterFunctionHead(_ text: String) throws(PatternCompileError) -> String? {
        for pattern in [EngineRegex.functionKeywordHead, EngineRegex.functionParenHead] {
            guard let range = try pattern.firstRange(in: text) else { continue }
            let rest = String(text[range.upperBound...])
            if rest.isEmpty == false { return rest }
        }
        return nil
    }
}

func stripLeadingReservedWords(_ piece: String, noting structure: inout [ShellStructureWord]) -> String {
    var rest = Substring(piece).drop(while: isBlank)
    while true {
        let word = rest.prefix { isBlank($0) == false && $0 != "(" }
        guard leadingReservedWords.contains(String(word)) else { return String(rest) }
        var remainder = rest.dropFirst(word.count).drop(while: isBlank)
        if optionTakingHeads.contains(String(word)) {
            remainder = dropOptionWords(remainder, head: String(word))
        } else if word == "coproc" {
            remainder = dropCoprocName(remainder)
        }
        guard remainder.isEmpty == false else { return String(rest) }
        if let met = ShellStructureWord(leading: String(word)) { structure.append(met) }
        rest = remainder
    }
}

/// Drops `-p`-style option words (and `exec -a NAME`, `--`) after `time`,
/// `exec`, or `builtin`.
private func dropOptionWords(_ text: Substring, head: String) -> Substring {
    var rest = text
    while rest.first == "-" {
        let word = rest.prefix { isBlank($0) == false }
        // A word that opens a substitution must stay whole, or the rest of
        // the `$(...)` would be split off and lost.
        if carriesSubstitutionSyntax(word) { break }
        var remainder = rest.dropFirst(word.count).drop(while: isBlank)
        if head == "exec", execValueOptions.contains(String(word)) {
            let value = shellWordPrefix(remainder)
            if carriesSubstitutionSyntax(value) { break }
            remainder = remainder.dropFirst(value.count).drop(while: isBlank)
        }
        rest = remainder
        if word == "--" { break }
    }
    return rest
}

/// The first shell word of `text`: blanks end it unless quoted.
private func shellWordPrefix(_ text: Substring) -> Substring {
    var quote: Character?
    var end = text.startIndex
    while end < text.endIndex {
        let char = text[end]
        if let open = quote {
            if char == "\\", open == "\"" {
                end = text.index(after: end)
                if end == text.endIndex { break }
            } else if char == open {
                quote = nil
            }
        } else if char == "'" || char == "\"" {
            quote = char
        } else if isBlank(char) {
            break
        }
        end = text.index(after: end)
    }
    return text[text.startIndex..<end]
}

private func carriesSubstitutionSyntax(_ word: Substring) -> Bool {
    word.contains("`") || word.contains("$(") || word.contains("${")
}

/// `coproc NAME { ...; }` names the coprocess; the braces hold the command.
private func dropCoprocName(_ text: Substring) -> Substring {
    let name = text.prefix { isBlank($0) == false && $0 != "{" && $0 != "(" }
    let after = text.dropFirst(name.count).drop(while: isBlank)
    guard name.isEmpty == false, after.first == "{" || after.first == "(" else { return text }
    return after
}

/// True when an opening `(`/`{` that follows `prefix` (the segment text so
/// far) starts a command body rather than a literal mid-word character:
/// after only reserved words (`if(`, `then {`), a function head (`x() {`,
/// `function x {`), `coproc NAME`, or a `case` arm pattern (`x) (`).
func prefixIntroducesBody(_ prefix: String) -> Bool {
    var words = prefix.split(whereSeparator: isBlank).map(String.init)
    while let first = words.first, first != "coproc", leadingReservedWords.contains(first) {
        words.removeFirst()
    }
    guard let first = words.first, let last = words.last else { return true }
    if last.hasSuffix(")") { return true }
    if first == "function" { return words.count <= 2 }
    if first == "coproc" { return words.count <= 2 }
    return false
}

extension EngineRegex {
    /// `pattern) ` or `(pattern) ` opening a case arm.
    static let caseArmPattern = EngineRegex(#"^\(?(?:"[^"]*"|'[^']*'|[^\s()|;&<>"'])+\)\s*"#)
    /// `function name ` or `function name() `.
    static let functionKeywordHead = EngineRegex(#"^function\s+[^\s(){}]+(?:\s*\(\s*\))?\s*"#)
    /// `name() ` or `name () `.
    static let functionParenHead = EngineRegex(#"^[^\s(){}=$"'`|&;<>]+\s*\(\s*\)\s*"#)
}
