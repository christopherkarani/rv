import Foundation
import RVDomain

// MARK: - The command table, read in a script
//
// `SelfProtectionScripts` finds rv and a word that weakens it anywhere in a
// text. Here the words right after rv are read as a command of `CommandLeaf`,
// so everyday words (`upgrade`, `usage off`, `auth github login`) count only
// where they are rv's.

/// A command of `CommandLeaf` that is the owner's, read only right after a
/// token that names rv, so its words may be everyday ones. The commands
/// whose words decide and that no script word covers are read here as well:
/// `rv auth github login` (`cd ~/src/rv && gh auth login` is gh's), `rv
/// upgrade`, and the amount or `off` after `rv usage`. A placeholder there
/// (`printf 'rv %s' upgrade`) takes its word from elsewhere on the line, and
/// the line is read as written too, since a placeholder may hide rv itself.
func namesOwnersCommand(_ view: String) -> Bool {
    let written = markingCommandEnds(droppingRedirections(view))
    let tokens = scriptTokens(written)
    let bringsVerb = tokens.contains { everydayVerbs.contains(trimmingDots($0)) }
    return namesOwnersCommand(tokens, bringsVerb: bringsVerb)
        || namesOwnersCommand(scriptTokens(markingPlaceholders(written)), bringsVerb: bringsVerb)
}

/// `bringsVerb`: one of `everydayVerbs` is on the line, for a placeholder
/// to take.
private func namesOwnersCommand(_ tokens: [String], bringsVerb: Bool) -> Bool {
    tokens.indices.contains { index in
        guard namesRVBinary(tokens[index]) else { return false }
        // Up to the next rv, so a text that names it often is still read
        // once. The dots of `"rv " . "upgrade"` are no words.
        var typed = tokens[(index + 1)...].prefix { namesRVBinary($0) == false && $0 != commandEnd }
            .map(trimmingDots).filter { $0.isEmpty == false }.drop { $0.hasPrefix("-") }
        if typed.first?.hasPrefix(placeholder) == true, namesRVProgram(tokens[index]) { return bringsVerb }
        if case .expanded(let runs) = CommandVocabulary.expand(Array(typed)) { typed = runs[...] }
        let command = CommandLeaf.named(by: typed)
        if command?.power == .loosens { return true }
        let rest = typed.dropFirst(command?.words.count ?? 0)
        return switch command {
        case .loginConnect, .loginLogout: true
        case .upgrade: upgradeSwitches(rest.prefix { $0.hasPrefix("-") })
        case .usage: rest.first { $0.hasPrefix("-") == false }.map(movesSpendLine) == true
        default: false
        }
    }
}

/// Stands where one command of a script stops: a path nobody writes.
private let commandEnd = "/~/"

/// `text` with `commandEnd` wherever a command stops, so what a script does
/// next is not read as rv's words: `rv usage; 7z x a.7z`. A new line inside a
/// list goes on, and so does `$(which rv) upgrade` past its `)`. In `rv=$?`
/// rv is only a variable's name, and in `fix(rv): upgrade …` a word.
private func markingCommandEnds(_ text: String) -> String {
    var out = ""
    var word = ""
    var previous: Character?
    var lastInk: Character = ";"
    for char in text {
        let ends = switch char {
        case ";", "|", ":": true
        case "&": previous == "&"
        case "\n": ",+([\\".contains(lastInk) == false
        case ")": namesRVBinary(word) == false
        case "=": namesRVBinary(word)
        default: false
        }
        out.append(contentsOf: ends ? " \(commandEnd) " : String(char))
        if isScriptWord(char) { word.append(char) } else { word = "" }
        if char.isWhitespace == false { lastInk = char }
        previous = char
    }
    return out
}

/// The owner's verbs that are everyday words, so `scriptWeakeningWords`
/// leaves them out.
private let everydayVerbs: Set<String> = [CommandLeaf.upgrade.rawValue, CommandLeaf.usage.rawValue]

/// Stands for a word a script takes from elsewhere: `%s`, `$V`, `${V}`, `$1`,
/// `$(…)`.
private let placeholder = "~~"

/// `text` with each printf directive and variable written as `placeholder`,
/// glued to what it touches: `$DIR/rv` still ends in a folder's name. What
/// `$(…)` runs stays, and so does a variable that may be rv
/// (`${BIN:-/opt/rv/rv}`) and one that never closes.
private func markingPlaceholders(_ text: String) -> String {
    let lastClose = text.lastIndex(of: "}") ?? text.startIndex
    var out = ""
    var rest = Substring(text)
    while let char = rest.popFirst() {
        switch char {
        case "%":
            let after = rest.drop { $0.isNumber || "-+.*#".contains($0) }
            guard after.first?.isLetter == true else { out.append(char); continue }
            rest = after.dropFirst()
            out.append(placeholder)
        case "$" where rest.first == "(":
            out.append(contentsOf: placeholder + " ")
        case "$" where rest.first == "{" && rest.startIndex < lastClose:
            let inside = rest.prefix { $0 != "}" }
            rest = rest[inside.endIndex...].dropFirst()
            let mayBeRV = scriptTokens(String(inside)).contains(where: namesRVBinary)
            out.append(contentsOf: mayBeRV ? "\(inside) " : placeholder)
        case "$" where rest.first.map { $0.isLetter || $0.isNumber || "_@*".contains($0) } == true:
            let name = rest.drop { $0.isLetter || $0.isNumber || $0 == "_" }
            rest = name.startIndex == rest.startIndex ? rest.dropFirst() : name
            out.append(placeholder)
        default: out.append(char)
        }
    }
    return out
}

/// Whether the text changes a sign-in rv holds with a word that comes from
/// elsewhere on the line: `printf 'rv auth github %s' login`. Where rv is
/// named as a program, two of the sign-in words anywhere are enough.
/// Another tool's own command (`gh auth login`) does not count, and neither
/// does a folder called rv (`cd ~/src/rv && grep logout`).
func holdsSignIn(_ text: String) -> Bool {
    guard scriptTokens(text).contains(where: namesRVProgram) else { return false }
    let found = text.replacingOccurrences(of: "&&", with: ";").split(whereSeparator: { ";|\n".contains($0) })
        .flatMap { droppingOtherTool(scriptTokens(String($0))) }
        .flatMap { $0.split(separator: "/").map { trimmingDots(String($0)) } }
    return signInWords.intersection(found).count >= 2
}

private let signInWords: Set<String> = ["auth", "login", "logout"]

/// Tools with an `auth` or `login` of their own. None may share a name with
/// an app rv signs in to (`rv auth vercel login`).
private let signInTools: Set<String> = [
    "gh", "glab", "docker", "podman", "npm", "pnpm", "yarn", "aws", "az", "gcloud", "firebase", "fly", "flyctl",
    "heroku", "netlify", "wrangler", "helm", "op",
]

/// One command's tokens without those of another tool that signs in, up to
/// a token that names rv: `gh auth login` goes, `rv auth github 2>gh login`
/// stays whole.
private func droppingOtherTool(_ tokens: [String]) -> [String] {
    let rv = tokens.firstIndex(where: namesRVBinary) ?? tokens.endIndex
    guard let tool = tokens[..<rv].firstIndex(where: signInTools.contains) else { return tokens }
    return Array(tokens[..<tool] + tokens[rv...])
}

/// `off`, an amount (`500`; the `$` and `+` in front are no part of a token),
/// or a placeholder that may bring either.
private func movesSpendLine(_ word: String) -> Bool {
    word == "off" || word.first?.isNumber == true || word.hasPrefix(placeholder)
}

/// `text` without its redirections (`2>&1`, `> /dev/null`): a descriptor's
/// digits would read as an amount, and a target would hide the word after
/// it. What `<<` and `<<<` feed is text a shell may run, so it stays.
private func droppingRedirections(_ text: String) -> String {
    var out = ""
    var rest = Substring(text)
    while let char = rest.popFirst() {
        guard char == ">" || (char == "<" && rest.first != "<") else {
            out.append(char)
            if char == "<" { out.append(contentsOf: rest.prefix { $0 == "<" }); rest = rest.drop { $0 == "<" } }
            continue
        }
        // Digits are a descriptor only as a word of their own: `+10>` is not one.
        let digits = out.reversed().prefix { $0.isNumber }.count
        if out.dropLast(digits).last.map(endsShellWord) != false { out.removeLast(digits) }
        rest = rest.drop { "<>&|".contains($0) }.drop { $0 == " " || $0 == "\t" }.drop { endsShellWord($0) == false }
        out.append(" ")
    }
    return out
}

private func endsShellWord(_ char: Character) -> Bool {
    char.isWhitespace || ";&|()<>`\"'".contains(char)
}
