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
    // At most a handful: each pass rewrites one function.
    for _ in 0..<6 {
        guard let next = inliningOneFunction(text) else { break }
        text = next
        changed = true
    }
    return changed ? ShellCommand(rawValue: text) : command
}

// swallow: a pattern that fails to compile leaves every function as written
private let functionHead = try? NSRegularExpression(
    pattern: #"(?:^|(?<=[;\n]))[ \t]*([A-Za-z_][A-Za-z0-9_]*)[ \t]*\(\)[ \t]*\{[ \t\n]"#)

private func inliningOneFunction(_ text: String) -> String? {
    guard let regex = functionHead else { return nil }
    let ns = text as NSString
    for match in regex.matches(in: text, range: NSRange(location: 0, length: ns.length)) {
        let name = ns.substring(with: match.range(at: 1))
        let bodyStart = match.range.location + match.range.length
        guard let (bodyEnd, defEnd) = closingBrace(ns, from: bodyStart) else { continue }
        let body = ns.substring(with: NSRange(location: bodyStart, length: bodyEnd - bodyStart))
        guard shellCalled.contains(name) == false, name.hasPrefix("TRAP") == false, plainBody(body, name: name)
        else { continue }
        let defRange = NSRange(location: match.range(at: 1).location, length: defEnd - match.range(at: 1).location)
        var rest = ns.replacingCharacters(in: defRange, with: ":" + String(repeating: " ", count: defRange.length - 1))
        guard let inlined = inliningCalls(of: name, body: body, in: rest, definedAt: defRange.location) else {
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
    if body.range(of: #"\$[0-9][0-9]"#, options: .regularExpression) != nil { return false }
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
    if body.range(of: #"(^|[;\n&|(]\s*)\.\s"#, options: .regularExpression) != nil { return false }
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
// swallow: a pattern that fails to compile writes out no call
private let plainArgument = try? NSRegularExpression(
    pattern: #"^(?:[A-Za-z0-9_./:@%+=,-]|\$[A-Za-z_][A-Za-z0-9_]*(?![A-Za-z0-9_]))+$"#)

/// `text` with every call of `name` replaced by `{ body; }` with its
/// arguments in place, or nil when `name` stands anywhere as a word that
/// is not such a call, when none was written out, or when some other word
/// may call it.
private func inliningCalls(of name: String, body: String, in text: String, definedAt definition: Int) -> String? {
    let ns = text as NSString
    // swallow: a pattern that fails to compile writes out no call
    guard let finder = try? NSRegularExpression(pattern: #"(?<![A-Za-z0-9_$-])"# + name + #"(?![A-Za-z0-9_])"#)
    else { return nil }
    // A function runs only in this shell: a child (`bash -c`, `xargs`)
    // cannot call it, but these builtins can reach it from text.
    let words = Set(text.split(whereSeparator: { ($0.isLetter || $0.isNumber || $0 == "_") == false }).map(String.init))
    if ["eval", "export", "declare", "typeset", "trap", "alias", "source", "command", "builtin"].contains(where: words.contains) {
        return nil
    }
    guard hidesCall(of: name, in: ns) == false else { return nil }
    // `set -a` hands every later function to child shells.
    if text.range(of: #"\bset\s+-[A-Za-z]*a|\ballexport\b"#, options: .regularExpression) != nil { return nil }
    let quoted = quotedRanges(ns)
    var result = text
    var written = false
    for match in finder.matches(in: text, range: NSRange(location: 0, length: ns.length)).reversed() {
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
        var end = afterStart
        while end < ns.length, ";|&\n)".contains(Character(UnicodeScalar(ns.character(at: end)) ?? " ")) == false {
            end += 1
        }
        let argText = ns.substring(with: NSRange(location: afterStart, length: end - afterStart))
        let args = argText.split(whereSeparator: { $0 == " " || $0 == "\t" }).map(String.init)
        guard let plain = plainArgument,
              args.allSatisfy({ plain.firstMatch(in: $0, range: NSRange(location: 0, length: ($0 as NSString).length)) != nil })
        else { return nil }
        guard let filled = fillingPositionals(body, with: args) else { return nil }
        let call = NSRange(location: match.range.location, length: end - match.range.location)
        result = (result as NSString).replacingCharacters(in: call, with: "{ " + filled + " }")
        written = true
    }
    return written ? result : nil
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
        var word = ""
        var spelledPlainly = true
        var expands = false
        var quote: Character?
        var isAnsi = false
        while index < chars.count {
            let char = chars[index]
            if let open = quote {
                if char == open {
                    quote = nil
                } else if char == "\\", open == "\"" || isAnsi, index + 1 < chars.count {
                    index += 1
                    word.append(chars[index])
                } else {
                    if open == "\"", char == "$" || char == "`" { expands = true }
                    word.append(char)
                }
            } else if " \t;|&\n()".contains(char) {
                // `$(` and `<(` end the word; what is inside starts one.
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
                if index < chars.count, chars[index] != "\n" { word.append(chars[index]) }
            } else {
                if "$`*?[{".contains(char) { expands = true }
                word.append(char)
            }
            index += 1
        }
        // A quote never closed: the words past it cannot be told apart.
        if quote != nil { return true }
        if spelledPlainly == false, word == name || word == "$" + name { return true }
        let isAssignment = word.range(of: #"^[A-Za-z_][A-Za-z0-9_]*\+?="#, options: .regularExpression) != nil
        if atHead, expands, isAssignment == false, word.contains("/") == false, ["[", "[[", "{"].contains(word) == false {
            return true
        }
        let staysAtHead = isAssignment || word.isEmpty
            || ["!", "time", "if", "then", "elif", "else", "while", "until", "do", "{", "coproc"].contains(word)
            || word.range(of: "^[0-9]*[<>]", options: .regularExpression) != nil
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
/// quotes) replaced by the call's arguments (a missing one is empty).
private func fillingPositionals(_ body: String, with args: [String]) -> String? {
    var out = ""
    var inSingle = false
    var chars = Array(body)
    var index = 0
    while index < chars.count {
        let char = chars[index]
        if char == "'" { inSingle.toggle() }
        if inSingle == false, char == "\\", index + 1 < chars.count {
            out.append(char)
            out.append(chars[index + 1])
            index += 2
            continue
        }
        if inSingle == false, char == "$", index + 1 < chars.count, let digit = chars[index + 1].wholeNumberValue, digit > 0 {
            out += digit <= args.count ? args[digit - 1] : ""
            index += 2
            continue
        }
        out.append(char)
        index += 1
    }
    chars.removeAll()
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
