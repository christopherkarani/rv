import Foundation
import RVDomain

/// `command` with each simple shell function written out at its calls:
/// `c(){ sed -E 's/x//' $L/$1.raw > $L/$1.txt; }; c test` reads as
/// `:; { sed -E 's/x//' $L/test.raw > $L/test.txt; }`. Readers then see
/// each command a call runs, with its arguments in place of `$1`…`$9`,
/// instead of failing closed on `$1` in the definition.
///
/// A function is written out only when the shell's reading is plain:
///
/// - defined as `NAME() { BODY; }` (or `NAME(){ … }`) at the start of the
///   text or after `;` or a line break (never after `&&`, `||` or `|`,
///   which may skip it or run it in a child), BODY on any number of lines with no `{`, `}`, heredoc,
///   backquote, `$(`, `${`, `$@`, `$*`, `$#`, `$0`, `$` followed by two
///   digits, `shift`, `local`, `return`, `exit`, `eval`, `source`, `.` or
///   NAME itself, and every quote closed;
/// - every other place NAME stands as a whole word comes after the
///   definition (before it, NAME runs the program of that name) and is a
///   call at the start of a command (after `;`, `|`, `&`, a line break, `(`, `{`, `do`,
///   `then`, `else`), whose arguments are plain words (letters, digits,
///   `_ . / : @ % + = , -` and `$NAME`) up to the end of that command. A
///   `$NAME` argument stays a variable in the body, so a value rv cannot
///   resolve is still read as dynamic there;
/// - at least one call is written out, and nothing else can call NAME: no
///   word that spells it with a quote or a backslash (`"c" ~`), no command
///   whose own name the shell expands first (`$X ~`, `{c,~}`), and NAME is
///   not one the shell calls by itself (`command_not_found_handle`).
///
/// Anything else leaves that function exactly as written. A definition
/// whose calls are all written out becomes `:`.
public func resolvingShellFunctions(_ command: ShellCommand) -> ShellCommand {
    var text = command.rawValue
    guard text.contains("()"), text.contains("{") else { return command }
    var changed = false
    do {
        // At most a handful: each pass rewrites one function.
        for _ in 0..<6 {
            guard let next = try inliningOneFunction(text) else { break }
            text = next
            changed = true
        }
    } catch {
        return command
    }
    return changed ? ShellCommand(rawValue: text) : command
}

/// `text` with one function written out at its calls, or nil when none
/// can be. A pattern that does not compile throws: every function stays
/// as written.
private func inliningOneFunction(_ text: String) throws(PatternCompileError) -> String? {
    let ns = text as NSString
    for match in try EngineRegex.shellFunctionHead.matches(in: text) {
        let name = ns.substring(with: match.range(at: 1))
        let bodyStart = match.range.location + match.range.length
        guard let (bodyEnd, defEnd) = closingBrace(ns, from: bodyStart) else { continue }
        let body = ns.substring(with: NSRange(location: bodyStart, length: bodyEnd - bodyStart))
        guard shellCalled.contains(name) == false, name.hasPrefix("TRAP") == false, plainBody(body, name: name)
        else { continue }
        let defRange = NSRange(location: match.range(at: 1).location, length: defEnd - match.range(at: 1).location)
        var rest = ns.replacingCharacters(in: defRange, with: ":" + String(repeating: " ", count: defRange.length - 1))
        guard let inlined = try inliningCalls(of: name, body: body, in: rest, definedAt: defRange.location) else {
            continue
        }
        rest = inlined
        return rest
    }
    return nil
}

/// The index of the body's closing `}` (preceded by `;` or a line break,
/// outside quotes) and the index just past it; nil if none.
private func closingBrace(_ text: NSString, from start: Int) -> (Int, Int)? {
    var quote: unichar?
    var index = start
    var lastCode: unichar = 0
    while index < text.length {
        let char = text.character(at: index)
        if let open = quote {
            if char == open { quote = nil }
        } else if char == 0x27 || char == 0x22 {
            quote = char
        } else if char == 0x5C {
            index += 2
            continue
        } else if char == 0x7D, lastCode == 0x3B || lastCode == 0x0A {
            return (index, index + 1)
        }
        if char != 0x20, char != 0x09 { lastCode = char }
        index += 1
    }
    return nil
}

/// Functions a shell calls by itself: bash and zsh for an unknown command,
/// zsh after a `cd`, around a prompt and at exit (`TRAP…` on a signal).
private let shellCalled: Set<String> = [
    "command_not_found_handle", "command_not_found_handler", "chpwd", "periodic", "precmd", "preexec", "zshaddhistory",
    "zshexit",
]

private func plainBody(_ body: String, name: String) -> Bool {
    let banned = ["{", "}", "<<", "`", "$(", "${", "$@", "$*", "$#", "$0"]
    if banned.contains(where: body.contains) { return false }
    if EngineRegex.wideParameter.isMatched(in: body, whenBroken: true) { return false }
    let words = Set(body.split(whereSeparator: { ($0.isLetter || $0.isNumber || $0 == "_") == false }).map(String.init))
    // Quoted text never calls a function (`$(`, backquotes and `eval` are
    // refused above), so NAME may stand in a quoted argument (`s(){ sed
    // 's/x//' "$1"; }`).
    let unquoted = blankingQuoted(body)
    let commandWords = Set(unquoted.split(whereSeparator: { ($0.isLetter || $0.isNumber || $0 == "_") == false }).map(String.init))
    if commandWords.contains(name) { return false }
    if ["shift", "local", "return", "exit", "eval", "source", "set", "unset", "trap", "alias"].contains(where: words.contains) {
        return false
    }
    if EngineRegex.dotCommand.isMatched(in: body, whenBroken: true) { return false }
    return quotesClose(body)
}

private func quotesClose(_ text: String) -> Bool {
    var quote: Character?
    var escaped = false
    for char in text {
        if escaped { escaped = false; continue }
        if let open = quote {
            if char == open { quote = nil } else if open == "\"", char == "\\" { escaped = true }
            continue
        }
        if char == "\\" { escaped = true } else if char == "'" || char == "\"" { quote = char }
    }
    return quote == nil && escaped == false
}

private let callStarts: Set<String> = ["do", "then", "else", "{"]

extension EngineRegex {
    static let shellFunctionHead = EngineRegex(
        #"(?:^|(?<=[;\n]))[ \t]*([A-Za-z_][A-Za-z0-9_]*)[ \t]*\(\)[ \t]*\{[ \t\n]"#)
    static let plainArgument = EngineRegex(#"^(?:[A-Za-z0-9_./:@%+=,-]|\$[A-Za-z_][A-Za-z0-9_]*(?![A-Za-z0-9_]))+$"#)
    /// `$12`: bash reads `$1` then `2`.
    static let wideParameter = EngineRegex(#"\$[0-9][0-9]"#)
    static let allexport = EngineRegex(#"\bset\s+-[A-Za-z]*a|\ballexport\b"#)
    static let assignmentWord = EngineRegex(#"^[A-Za-z_][A-Za-z0-9_]*\+?="#)
    static let redirectionWord = EngineRegex("^[0-9]*[<>]")
}

/// `text` with every call of `name` replaced by `{ body; }` with its
/// arguments in place, or nil when `name` stands anywhere as a word that
/// is not such a call, when none was written out, or when some other word
/// may call it.
private func inliningCalls(
    of name: String, body: String, in text: String, definedAt definition: Int
) throws(PatternCompileError) -> String? {
    let ns = text as NSString
    let finder = EngineRegex(#"(?<![A-Za-z0-9_$-])"# + name + #"(?![A-Za-z0-9_])"#)
    // A function runs only in this shell: a child (`bash -c`, `xargs`)
    // cannot call it, but these builtins can reach it from text.
    let words = Set(text.split(whereSeparator: { ($0.isLetter || $0.isNumber || $0 == "_") == false }).map(String.init))
    if ["eval", "export", "declare", "typeset", "trap", "alias", "source", "command", "builtin"].contains(where: words.contains) {
        return nil
    }
    guard hidesCall(of: name, in: ns) == false else { return nil }
    // `set -a` hands every later function to child shells.
    if EngineRegex.allexport.isMatched(in: text, whenBroken: true) { return nil }
    let quoted = quotedRanges(ns)
    var result = text
    var written = false
    for match in try finder.matches(in: text).reversed() {
        // A word inside longer quoted text is no command here (a child
        // shell's `-c` text cannot see this function); a word that is NAME
        // in quotes was refused above.
        if quoted.contains(where: { NSLocationInRange(match.range.location, $0) }) { continue }
        // Before its definition runs, NAME is whatever program the shell
        // finds (`rm -rf ~/x; rm(){ :; }` runs the real `rm`).
        guard match.range.location > definition else { return nil }
        let before = ns.substring(to: match.range.location)
        guard startsCommand(before) else { return nil }
        let afterStart = match.range.location + match.range.length
        // `NAME/x` and `NAME=x` are other words: the shell runs or assigns
        // those, never the function.
        if afterStart < ns.length,
           " \t;|&\n)".contains(Character(UnicodeScalar(ns.character(at: afterStart)) ?? "?")) == false { return nil }
        var end = afterStart
        while end < ns.length, ";|&\n)".contains(Character(UnicodeScalar(ns.character(at: end)) ?? " ")) == false {
            end += 1
        }
        let argText = ns.substring(with: NSRange(location: afterStart, length: end - afterStart))
        let args = argText.split(whereSeparator: { $0 == " " || $0 == "\t" }).map(String.init)
        guard args.allSatisfy({ EngineRegex.plainArgument.isMatched(in: $0, whenBroken: false) }) else { return nil }
        guard let filled = fillingPositionals(body, with: args) else { return nil }
        let call = NSRange(location: match.range.location, length: end - match.range.location)
        result = (result as NSString).replacingCharacters(in: call, with: "{ " + filled + " }")
        written = true
    }
    return written ? result : nil
}

/// One word of a command from `start` to the blank or list character that
/// ends it (`$(` and `<(` end it too; what is inside starts one), with its
/// quotes and backslashes taken out.
private struct WrittenWord {
    var text = ""
    /// No quote or backslash in it.
    var spelledPlainly = true
    /// Holds something the shell expands: `$`, a backquote, a glob, a brace.
    var expands = false
    /// It opens a quote that never closes.
    var isUnclosed = false
    var end: Int

    init(_ chars: [Character], at start: Int) {
        var index = start
        var quote: Character?
        var isAnsi = false
        while index < chars.count {
            let char = chars[index]
            if let open = quote {
                if char == open {
                    quote = nil
                } else if char == "\\", open == "\"" || isAnsi, index + 1 < chars.count {
                    index += 1
                    text.append(chars[index])
                } else {
                    if open == "\"", char == "$" || char == "`" { expands = true }
                    text.append(char)
                }
            } else if " \t;|&\n()".contains(char) {
                break
            } else if char == "'" || char == "\"" {
                quote = char
                // `$'…'` reads backslashes.
                isAnsi = char == "'" && index > 0 && chars[index - 1] == "$"
                spelledPlainly = false
            } else if char == "\\" {
                spelledPlainly = false
                index += 1
                // A backslash before a line break joins the lines.
                if index < chars.count, chars[index] != "\n" { text.append(chars[index]) }
            } else {
                if "$`*?[{".contains(char) { expands = true }
                text.append(char)
            }
            index += 1
        }
        isUnclosed = quote != nil
        end = index
    }
}

/// Whether some word of `text` may call `name` without spelling it plainly:
/// a word that is NAME once its quotes and backslashes are gone, or a
/// command name the shell expands first (a variable, a glob, braces). One
/// with a `/` in it never names a function.
private func hidesCall(of name: String, in text: NSString) -> Bool {
    let chars = Array(text as String)
    var index = 0
    // Where a command may start: the text's start and after a list
    // character; reserved words and assignments leave it there.
    var atHead = true
    while index < chars.count {
        if " \t".contains(chars[index]) { index += 1; continue }
        if ";|&\n()".contains(chars[index]) { atHead = true; index += 1; continue }
        if chars[index] == "#" {
            while index < chars.count, chars[index] != "\n" { index += 1 }
            continue
        }
        let next = WrittenWord(chars, at: index)
        index = next.end
        // A quote never closed: the words past it cannot be told apart.
        if next.isUnclosed { return true }
        let word = next.text
        if next.spelledPlainly == false, word == name || word == "$" + name { return true }
        // Broken, both read as staying at the head, where more words count.
        let isAssignment = EngineRegex.assignmentWord.isMatched(in: word, whenBroken: true)
        if atHead, next.expands, isAssignment == false, word.contains("/") == false, ["[", "[[", "{"].contains(word) == false {
            return true
        }
        let staysAtHead = isAssignment || word.isEmpty
            || ["!", "time", "if", "then", "elif", "else", "while", "until", "do", "{", "coproc"].contains(word)
            || EngineRegex.redirectionWord.isMatched(in: word, whenBroken: true)
        atHead = atHead && staysAtHead
    }
    return false
}

private func startsCommand(_ before: String) -> Bool {
    let trimmed = before.reversed().drop(while: { $0 == " " || $0 == "\t" })
    guard let last = trimmed.first else { return true }
    if ";|&\n(".contains(last) { return true }
    let word = String(trimmed.prefix(while: { $0.isLetter || $0 == "{" }).reversed())
    let preceding = trimmed.dropFirst(word.count).first
    return callStarts.contains(word) && (preceding.map { " \t\n;".contains($0) } ?? true)
}

/// `body` with `$1`…`$9` (bare or in double quotes, never in single
/// quotes) replaced by the call's arguments (a missing one is empty). Nil
/// for a body whose quotes a comment (`# don't`) or `$'…'` makes hard to
/// tell: a `$1` left in it would hide what the call hands over.
private func fillingPositionals(_ body: String, with args: [String]) -> String? {
    var out = ""
    var quote: Character?
    let chars = Array(body)
    var index = 0
    while index < chars.count {
        let char = chars[index]
        let previous = index > 0 ? chars[index - 1] : "\n"
        if quote == nil, char == "#", " \t\n;&|(".contains(previous) { return nil }
        if quote == nil, char == "'", previous == "$" { return nil }
        if quote == nil, char == "'" || char == "\"" {
            quote = char
        } else if char == quote {
            quote = nil
        }
        if quote != "'", char == "\\", index + 1 < chars.count {
            out.append(char)
            out.append(chars[index + 1])
            index += 2
            continue
        }
        if quote != "'", char == "$", index + 1 < chars.count, let digit = chars[index + 1].wholeNumberValue, digit > 0 {
            out += digit <= args.count ? args[digit - 1] : ""
            index += 2
            continue
        }
        out.append(char)
        index += 1
    }
    return out
}

/// `text` with every quoted span (quotes included) replaced by spaces.
private func blankingQuoted(_ text: String) -> String {
    let ns = text as NSString
    var result = text
    for range in quotedRanges(ns).reversed() {
        result = (result as NSString).replacingCharacters(in: range, with: String(repeating: " ", count: range.length))
    }
    return result
}

/// The ranges of single- and double-quoted text in `text` (backslash
/// escapes outside single quotes skipped).
private func quotedRanges(_ text: NSString) -> [NSRange] {
    var ranges: [NSRange] = []
    var open: (unichar, Int)?
    var index = 0
    while index < text.length {
        let char = text.character(at: index)
        if let (quote, start) = open {
            if quote == 0x22, char == 0x5C { index += 2; continue }
            if char == quote {
                ranges.append(NSRange(location: start, length: index - start + 1))
                open = nil
            }
        } else if char == 0x5C {
            index += 2
            continue
        } else if char == 0x27 || char == 0x22 {
            open = (char, index)
        }
        index += 1
    }
    if let (_, start) = open { ranges.append(NSRange(location: start, length: text.length - start)) }
    return ranges
}
