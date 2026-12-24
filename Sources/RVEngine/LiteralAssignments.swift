import RVDomain

/// `command` with each variable that the same command set to a literal
/// value written in place of its later `$NAME` / `${NAME}` uses:
/// `OUT=/tmp/run && swift test > $OUT/t.log` reads as
/// `OUT=/tmp/run && swift test > /tmp/run/t.log`, and `W=/usr/bin/true;
/// $W --help` runs `/usr/bin/true`. Every reader then sees the path or
/// program the shell will use, instead of failing closed on a variable.
///
/// A variable resolves only when the shell is sure to hold that value at
/// the use. Its assignment is a top-level command of its own (`NAME=v` or
/// `export NAME=v`, never a prefix of another command, never inside a
/// group, subshell, loop or conditional), the value is plain text (no
/// substitution, expansion, glob or blank; a leading `~`, `$HOME` or
/// `${HOME}` only with a known home), and the assignment runs before the use: it starts its `&&`/`||`
/// list, or only `&&` joins them. The name appears nowhere else but in
/// `$NAME` / `${NAME}` uses, so nothing reassigns it (`read`, `for`, a
/// second assignment), and the command has no construct that can assign a
/// name rv cannot see (`eval`, `source`, `declare`, `printf -v`, a heredoc,
/// `IFS`). Anything else is left exactly as written. Uses before the
/// assignment and in single quotes stay as written.
///
/// One heredoc with a quoted delimiter (`python3 - <<'EOF'`, `cat > f
/// <<'E'`) is data the shell never expands: its body is set aside while the
/// rest resolves, and put back unchanged (`HeredocAside`).
public func resolvingLiteralAssignments(_ command: ShellCommand, home: String?) -> ShellCommand {
    let raw = command.rawValue
    // bash and zsh read a lone `\r` as an ordinary character, never as a
    // separator: `HOME=/tmp/x\r rm -rf $HOME` is a prefix assignment.
    guard raw.contains("$"), raw.contains("="), raw.unicodeScalars.contains("\r") == false else { return command }
    if containsUnquoted(raw, ["<<"]), let aside = HeredocAside(raw) {
        let resolved = resolvingVisibleAssignments(aside.masked, home: home)
        return resolved.flatMap(aside.restoring).map { ShellCommand(rawValue: $0) } ?? command
    }
    return resolvingVisibleAssignments(raw, home: home).map { ShellCommand(rawValue: $0) } ?? command
}

/// `command` with each variable that holds several words written in place
/// of its uses outside quotes, on the same terms: `O='-a --delete'; rsync $O
/// empty/ .` runs `rsync -a --delete empty/ .` in bash and sh. zsh keeps it
/// one word, so this is a second reading that may only tighten a verdict
/// (`expandAliases`), or add to what is copied first. Nil: nothing to write.
package func resolvingWordLists(_ command: String) -> String? {
    guard command.contains("$"), command.contains("="), command.unicodeScalars.contains("\r") == false else { return nil }
    return resolvingVisibleAssignments(command, home: nil, asWords: true)
}

/// `raw` with its literal assignments resolved, or nil when nothing
/// resolves (see `resolvingLiteralAssignments`).
private func resolvingVisibleAssignments(_ raw: String, home: String?, asWords: Bool = false) -> String? {
    guard raw.contains("$"), raw.contains("="), assignsOnlyVisibly(raw) else { return nil }
    let (prefix, parts) = splitTopLevelWithGaps(raw)
    var pieces = parts.map(\.piece)
    let operators = parts.map { separatorOperator($0.gap) }
    var changed = false
    var depth = 0
    for index in pieces.indices {
        let outside = depth == 0
        depth = max(0, depth + compoundDepthChange(pieces[index]))
        guard outside, startsCompound(pieces[index]) == false else { continue }
        for (name, value) in literalAssignments(
            pieces[index], home: home, homeReassigned: raw.contains("HOME="), tmpdirSet: raw.contains("TMPDIR"), asWords: asWords
        ) {
            guard nameAppearsOnlyAsUses(name, in: raw, assignments: 1) else { continue }
            for use in usesReached(from: index, operators: operators, pieces: pieces) {
                let resolved = substitute(name, with: value, in: pieces[use], asWords: asWords)
                if resolved != pieces[use] {
                    pieces[use] = resolved
                    changed = true
                }
            }
        }
    }
    guard changed else { return nil }
    var out = prefix
    for (index, part) in parts.enumerated() {
        out += pieces[index] + part.gap
    }
    return out
}

/// The operator a top-level gap holds: `;` (also a newline), `&&`, `||`,
/// `|`, `&`, or nil for anything else (a stop).
private func separatorOperator(_ gap: String) -> String? {
    let trimmed = gap.filter { $0.isWhitespace == false }
    if trimmed.isEmpty { return gap.contains(where: \.isNewline) ? ";" : nil }
    if trimmed == ";" || trimmed.allSatisfy({ $0 == ";" }) { return ";" }
    return ["&&", "||", "|", "&"].contains(trimmed) ? trimmed : nil
}

/// The pieces after `index` that run only once the assignment at `index`
/// has run. An assignment first in its list always runs; one behind `&&`
/// runs before a use only `&&` (or a pipe inside the list) reaches. A
/// loop or `if` joined by `&&` is one command of that list: the `;` inside
/// it separates nothing outside. A piped or backgrounded assignment sets
/// nothing in this shell.
private func usesReached(from index: Int, operators: [String?], pieces: [String]) -> [Int] {
    var listStart = index
    while listStart > 0, let op = operators[listStart - 1], ["&&", "||", "|"].contains(op) {
        listStart -= 1
    }
    let leads = listStart == index
    // `a | b && X=v`: the pipe binds first, so only `&&` reaches X; a pipe
    // right before X runs it in a subshell.
    if leads == false,
       operators[index - 1] != "&&" || operators[listStart..<index].contains(where: { $0 != "&&" && $0 != "|" })
    {
        return []
    }
    guard let next = operators[index], next != "|", next != "&" else { return [] }
    var reached: [Int] = []
    var depth = 0
    var use = index + 1
    while use < pieces.count, let op = operators[use - 1] {
        if leads == false, depth == 0, op != "&&", op != "|" { break }
        reached.append(use)
        depth = max(0, depth + compoundDepthChange(pieces[use]))
        use += 1
    }
    return reached
}

/// +1 for a piece that opens a loop, `if` or `case`; -1 for one that closes it.
private func compoundDepthChange(_ piece: String) -> Int {
    let head = String(piece.prefix(while: { $0.isWhitespace == false }))
    if ["for", "while", "until", "if", "case", "select"].contains(head) { return 1 }
    if ["done", "fi", "esac"].contains(head) { return -1 }
    return 0
}

/// `NAME=value` words (after an optional `export`) making up the whole
/// piece, each with its literal value. `~` and `~/...` take `home`.
private func literalAssignments(
    _ piece: String, home: String?, homeReassigned: Bool, tmpdirSet: Bool, asWords: Bool
) -> [(String, String)] {
    var words = ShellPipeline.tokenize(piece)
    if words.first?.lexeme == "export", words.first?.wasQuoted == false { words.removeFirst() }
    guard words.isEmpty == false else { return [] }
    var found: [(String, String)] = []
    for word in words {
        guard word.wasAnsiC == false, let equals = word.lexeme.firstIndex(of: "=") else { return [] }
        let name = String(word.lexeme[..<equals])
        guard isShellName(name) else { return [] }
        var value = String(word.lexeme[word.lexeme.index(after: equals)...])
        if asWords {
            guard value.contains(" "), value.allSatisfy({ $0 == " " || isLiteralValueCharacter($0) }),
                  shellManagedNames.contains(name) == false
            else { continue }
            found.append((name, value))
            continue
        }
        if let temporary = freshTemporaryFolder(value, name: name, tmpdirSet: tmpdirSet) {
            found.append((name, temporary))
            continue
        }
        if value.hasPrefix("~") {
            guard word.wasQuoted == false, homeReassigned == false, value == "~" || value.hasPrefix("~/"),
                  let home, home.hasPrefix("/"), home.allSatisfy(isLiteralValueCharacter)
            else { continue }
            value = home + value.dropFirst()
        } else if let rest = homeReference(value) {
            // `H=$HOME`, `H="${HOME}/x"`: home, as `H=~` reads, when the
            // shell expands it (unquoted or in double quotes; a piece with a
            // single quote may hold it as text) and nothing reassigns HOME.
            guard word.wasQuoted == false || piece.contains("'") == false, homeReassigned == false,
                  let home, home.hasPrefix("/"), home.allSatisfy(isLiteralValueCharacter)
            else { continue }
            value = home + rest
        }
        guard value.isEmpty == false, value.allSatisfy(isLiteralValueCharacter),
              shellManagedNames.contains(name) == false
        else { continue }
        found.append((name, value))
    }
    return found
}

/// What follows `$HOME` or `${HOME}` at the start of `value` (empty, or
/// `/…`), or nil when `value` does not start with home.
private func homeReference(_ value: String) -> Substring? {
    for spelling in ["${HOME}", "$HOME"] where value.hasPrefix(spelling) {
        let rest = value.dropFirst(spelling.count)
        if rest.isEmpty || rest.hasPrefix("/") { return rest }
    }
    return nil
}

/// `S=$(mktemp -d)` (or `$(mktemp)`): a name for a fresh file or folder
/// mktemp made in the temporary folder, spelled as a path there of its own
/// (`/tmp/rv.mktemp.S`), so `> $S/build.log` reads as the temporary write it
/// is. Nil for any other value, a template or `-p` folder (`mktemp -d
/// ~/x.XXXX`), or a command that names `TMPDIR` (it moves the folder).
private func freshTemporaryFolder(_ value: String, name: String, tmpdirSet: Bool) -> String? {
    guard tmpdirSet == false else { return nil }
    let forms: Set<String> = ["$(mktemp)", "$(mktemp -d)", "`mktemp`", "`mktemp -d`"]
    guard forms.contains(value) else { return nil }
    return "/tmp/rv.mktemp." + name
}

/// Characters a value may hold to mean the same text quoted or not: no
/// blank, glob, quote, expansion or operator character.
private func isLiteralValueCharacter(_ character: Character) -> Bool {
    character.isASCII && (character.isLetter || character.isNumber || "_./-@%+,:=".contains(character))
}

private func isShellName(_ name: String) -> Bool {
    guard let first = name.first, first == "_" || (first.isASCII && first.isLetter) else { return false }
    return name.allSatisfy { $0 == "_" || ($0.isASCII && ($0.isLetter || $0.isNumber)) }
}

/// Names the shell itself sets or reads specially.
private let shellManagedNames: Set<String> = [
    "PWD", "OLDPWD", "IFS", "RANDOM", "SRANDOM", "SECONDS", "LINENO", "BASHPID", "PPID", "UID", "EUID",
    "EPOCHSECONDS", "EPOCHREALTIME", "HISTCMD", "OPTIND", "OPTARG", "REPLY", "CDPATH", "_",
]

/// Whether every top-level word that sets a variable is one rv can see.
/// `eval`, `source`, `.`, `read`, `declare`/`typeset`/`local`/`readonly`,
/// `let`, `getopts`, `mapfile`/`readarray`, `unset`, `printf -v`, `((`,
/// heredocs (a body the reader masks) and `IFS` (word splitting) end it.
private func assignsOnlyVisibly(_ raw: String) -> Bool {
    if raw.contains("IFS") || containsUnquoted(raw, ["<<", "((", "$'"]) { return false }
    let words = ShellPipeline.tokenize(raw).flatMap { token -> [String] in
        if token.wasQuoted == false, token.lexeme.hasPrefix("#") { return ["#"] }
        return token.lexeme.split(whereSeparator: { ";|&(){}`".contains($0) }).map(String.init)
    }
    for (index, word) in words.enumerated() {
        if hiddenAssigners.contains(word) { return false }
        if word == "-v", index > 0, words[index - 1] == "printf" { return false }
    }
    // `.` is `source` only as a command word (`grep x .` reads a folder).
    return splitSegments(raw).allSatisfy { segment in
        ShellPipeline.tokenize(segment).first.map { $0.lexeme != "." } ?? true
    }
}

private let hiddenAssigners: Set<String> = [
    "#", "eval", "source", "read", "readarray", "mapfile", "declare", "typeset", "local", "readonly",
    "let", "getopts", "unset",
]

/// Whether `name` occurs in `raw` only as exactly `$name` or `${name}`
/// uses, apart from exactly `assignments` bare occurrences (its
/// assignment). Every other occurrence is bare: one glued to an option
/// (`printf -vX`, `wait -pX`, `compgen -VX`), a zsh assignment or modifier
/// form (`${X::=v}`, `${X:-v}`, `$X:h`, `$X:A`), a subscript or glob
/// qualifier (`$X[1]`, `$X(/)`), so nothing resolves.
private func nameAppearsOnlyAsUses(_ name: String, in raw: String, assignments: Int) -> Bool {
    let chars = Array(raw)
    let target = Array(name)
    var bare = 0
    var index = 0
    while index + target.count <= chars.count {
        let matches = Array(chars[index..<index + target.count]) == target
        let before: Character? = index > 0 ? chars[index - 1] : nil
        let after: Character? = index + target.count < chars.count ? chars[index + target.count] : nil
        if matches, after.map(isNameCharacter) != true, endsAnotherName(chars, before: index) == false {
            let plain = before == "$" && after.map { ":[(".contains($0) } != true
            let braced = before == "{" && index > 1 && chars[index - 2] == "$" && after == "}"
            if plain == false, braced == false { bare += 1 }
        }
        index += 1
    }
    return bare == assignments
}

/// Whether the text right before `index` is the start of a longer word the
/// name only ends (`cd` for `d`, `$OUTD` for `D`): that word is not the
/// name. Letters glued to an option (`printf -vX`, `wait -npX`) still
/// count, as the option may assign it.
private func endsAnotherName(_ chars: [Character], before index: Int) -> Bool {
    var start = index
    while start > 0, isNameCharacter(chars[start - 1]) { start -= 1 }
    guard start < index else { return false }
    return start == 0 || chars[start - 1] != "-"
}

private func isNameCharacter(_ character: Character) -> Bool {
    character == "_" || (character.isASCII && (character.isLetter || character.isNumber))
}

/// Whether `piece` is a compound command's keyword line or a `( )` / `{ }`
/// group: an assignment in it may run zero times or in another shell.
private func startsCompound(_ piece: String) -> Bool {
    if piece.hasPrefix("(") || piece.hasPrefix("{") { return true }
    let head = piece.prefix(while: { $0.isWhitespace == false })
    return compoundWords.contains(String(head))
}

private let compoundWords: Set<String> = [
    "if", "then", "else", "elif", "fi", "for", "while", "until", "do", "done", "case", "esac", "select",
    "function", "{", "}", "[[", "coproc", "time",
]

/// `text` with `$name` and `${name}` replaced by `value` wherever the shell
/// expands them: not in single quotes (also inside `$(...)` and backticks),
/// not after a backslash. `asWords`: only where it stands alone outside
/// quotes, and so becomes the words of `value`.
private func substitute(_ name: String, with value: String, in text: String, asWords: Bool) -> String {
    let chars = Array(text)
    let target = Array(name)
    var out = ""
    var stack: [Character] = []  // `"` double quotes, `)` a `$(`, `p` a nested `(`, `` ` `` backticks
    var index = 0
    func matchesName(at start: Int) -> Bool {
        guard start + target.count <= chars.count, Array(chars[start..<start + target.count]) == target
        else { return false }
        let after = start + target.count
        return after == chars.count || isNameCharacter(chars[after]) == false
    }
    /// Whether what ends at `end` may be written over.
    func isWritten(to end: Int) -> Bool {
        guard asWords else { return true }
        let edges: (Character) -> Bool = { $0.isWhitespace || ";|&()".contains($0) }
        return stack.last != "\"" && (out.last.map(edges) ?? true) && (end == chars.count || edges(chars[end]))
    }
    while index < chars.count {
        let current = chars[index]
        let inDouble = stack.last == "\""
        if current == "\\" {
            out.append(current)
            if index + 1 < chars.count { out.append(chars[index + 1]) }
            index += 2
            continue
        }
        if current == "'", inDouble == false {
            var end = index + 1
            while end < chars.count, chars[end] != "'" { end += 1 }
            out += String(chars[index..<min(end + 1, chars.count)])
            index = end + 1
            continue
        }
        if current == "$", index + 1 < chars.count {
            let next = chars[index + 1]
            if next == "(" {
                stack.append(")")
                out += "$("
                index += 2
                continue
            }
            if next == "{", index + 2 + target.count < chars.count, matchesName(at: index + 2),
               chars[index + 2 + target.count] == "}", isWritten(to: index + 3 + target.count)
            {
                out += value
                index += 3 + target.count
                continue
            }
            if matchesName(at: index + 1), isWritten(to: index + 1 + target.count) {
                out += value
                index += 1 + target.count
                continue
            }
        }
        switch current {
        case "\"":
            if inDouble { stack.removeLast() } else { stack.append("\"") }
        case "`":
            if stack.last == "`" { stack.removeLast() } else { stack.append("`") }
        case "(" where inDouble == false && (stack.last == ")" || stack.last == "p"):
            stack.append("p")
        case ")" where inDouble == false && (stack.last == ")" || stack.last == "p"):
            stack.removeLast()
        default:
            break
        }
        out.append(current)
        index += 1
    }
    return out
}

/// Whether any of `needles` starts outside single and double quotes.
func containsUnquoted(_ raw: String, _ needles: [String]) -> Bool {
    let chars = Array(raw)
    var quote: Character?
    var index = 0
    while index < chars.count {
        let current = chars[index]
        if current == "\\", quote != "'" { index += 2; continue }
        if let open = quote {
            if current == open { quote = nil }
            index += 1
            continue
        }
        if current == "'" || current == "\"" {
            quote = current
            index += 1
            continue
        }
        for needle in needles where chars[index...].starts(with: Array(needle)) { return true }
        index += 1
    }
    return false
}
