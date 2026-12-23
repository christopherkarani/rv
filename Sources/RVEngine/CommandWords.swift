import RVDomain

/// Every word of `command` the shell may run as a command: each blank-split
/// word of the text as written and of its unwrapped payload (with its
/// basename, as the view strips an absolute argv0), plus the head of each
/// command it launches (chains, pipes, substitutions, shell `-c` and `eval`
/// payloads). The matching view drops quotes, so a quoted word that holds
/// `|`, `;` or `(` splits into view segments the shell never runs
/// (`--jq '.[]|"\(.a)"'`, `'a|b.{0,4}(c|d)'`, the value of
/// `G=gui/$(id -u)`). A dynamic or glob head that is none of these words
/// is such a piece of data, not a hidden program. Nil when rv cannot list
/// the words (launches it stopped following, ANSI-C words the view
/// decodes, a substitution inside double quotes, whose own quotes the
/// blank-split words misread): every head then counts as a command.
///
/// A quoted word is data only where a known command takes it as data
/// (`quotedPiecesAreData`): a wrapper may run it as shell (`flock -c`,
/// `watch`, `script -c`, `su -c`, `tmux`, `parallel`, `entr -s`, `expect`,
/// `busybox sh -c`). A quoted word with a separator anywhere else is nil.
func possibleCommandWords(_ command: ShellCommand) -> Set<String>? {
    // An interpreter's heredoc program is not shell text: none of its
    // words is a command (`blankingInterpreterHeredocProgram`).
    let raw = blankingInterpreterHeredocProgram(command.rawValue)
    if raw.contains("$'") || substitutesInsideDoubleQuotes(raw) || launchIsTruncated(raw) { return nil }
    guard quotedPiecesAreData(raw) else { return nil }
    var words = ShellPipeline.tokenize(raw).map(\.lexeme)
    if case .complete(let unwrapped) = unwrapCommand(command) {
        words += ShellPipeline.tokenize(blankingInterpreterHeredocProgram(unwrapped.command.rawValue)).map(\.lexeme)
    }
    words += launchedCommandHeads(raw).map(\.head)
    return Set(words + words.map(basename))
}

/// Whether a `$(` or a backtick opens inside a double-quoted span.
private func substitutesInsideDoubleQuotes(_ raw: String) -> Bool {
    var quote: Character?
    var escaped = false
    var previous: Character?
    for character in raw {
        defer { previous = character }
        if escaped { escaped = false; continue }
        if character == "\\", quote != "'" { escaped = true; continue }
        if let open = quote {
            if character == open { quote = nil; continue }
            if open == "\"", character == "`" || (character == "(" && previous == "$") { return true }
            continue
        }
        if character == "'" || character == "\"" { quote = character }
    }
    return false
}

/// One blank-split word of the raw text: `quotedMeta` when a quoted part
/// holds a character the view splits at; `unquotedCode` when an unquoted
/// part expands (`$`, a backtick, a parenthesis).
private struct RawWord {
    var text = ""
    var quotedMeta = false
    var unquotedCode = false
}

/// Simple commands of `raw` as raw words, split at unquoted blanks and
/// separators (`;`, `|`, `&`, newline; `>&`, `&>`, `>|` stay redirects).
private func rawCommands(_ raw: String) -> [[RawWord]] {
    var commands: [[RawWord]] = [[]]
    var word = RawWord()
    var started = false
    var quote: Character?
    var heredocs: [Heredoc] = []
    let chars = Array(raw)
    func endWord() {
        if started { commands[commands.count - 1].append(word) }
        word = RawWord()
        started = false
    }
    var index = 0
    while index < chars.count {
        let current = chars[index]
        let previous: Character? = index > 0 ? chars[index - 1] : nil
        let next: Character? = index + 1 < chars.count ? chars[index + 1] : nil
        if let open = quote {
            if current == open {
                quote = nil
            } else {
                if current == "\\", open == "\"", let next {
                    word.text.append(next)
                    index += 2
                    continue
                }
                if "|;&()`\n\r".contains(current) { word.quotedMeta = true }
                word.text.append(current)
            }
            index += 1
            continue
        }
        if current == "\\" {
            started = true
            if let next { word.text.append(next) }
            index += 2
            continue
        }
        if current == "'" || current == "\"" {
            started = true
            quote = current
            index += 1
            continue
        }
        if current == " " || current == "\t" {
            endWord()
            index += 1
            continue
        }
        if current == "<", next == "<", index + 2 < chars.count, chars[index + 2] != "<" {
            index = readHeredocOperator(chars, from: index, into: &word, pending: &heredocs)
            started = true
            continue
        }
        if current == "\n", heredocs.isEmpty == false {
            // The bodies start on the next line: data to the reader, unless
            // an unquoted delimiter lets a substitution in them run.
            endWord()
            index = skipHeredocBodies(chars, from: index + 1, heredocs: heredocs) { runs in
                if runs { commands[commands.count - 1].append(RawWord(text: "", quotedMeta: true, unquotedCode: true)) }
            }
            heredocs = []
            commands.append([])
            continue
        }
        let redirectAmp = current == "&" && (previous == ">" || previous == "<" || next == ">")
        let redirectBar = current == "|" && previous == ">"
        if (";|&\n\r".contains(current)) && redirectAmp == false && redirectBar == false {
            endWord()
            commands.append([])
            index += 1
            continue
        }
        if "$`()".contains(current) { word.unquotedCode = true }
        started = true
        word.text.append(current)
        index += 1
    }
    endWord()
    return commands.filter { $0.isEmpty == false }
}

/// A heredoc whose body starts after the current line.
private struct Heredoc {
    var delimiter: String
    var quoted: Bool
    var stripsTabs: Bool
}

/// Reads `<<[-]WORD` at `start` into `word`; returns the index after it.
private func readHeredocOperator(
    _ chars: [Character], from start: Int, into word: inout RawWord, pending: inout [Heredoc]
) -> Int {
    var index = start + 2
    word.text += "<<"
    let stripsTabs = index < chars.count && chars[index] == "-"
    if stripsTabs { index += 1 }
    while index < chars.count, chars[index] == " " || chars[index] == "\t" { index += 1 }
    var delimiter = ""
    var quoted = false
    var quote: Character?
    while index < chars.count {
        let current = chars[index]
        if let open = quote {
            if current == open { quote = nil } else { delimiter.append(current) }
            index += 1
            continue
        }
        if current == "'" || current == "\"" { quote = current; quoted = true; index += 1; continue }
        if current == "\\" {
            quoted = true
            if index + 1 < chars.count { delimiter.append(chars[index + 1]) }
            index += 2
            continue
        }
        if " \t\n;|&<>()".contains(current) { break }
        delimiter.append(current)
        index += 1
    }
    word.text += delimiter
    pending.append(Heredoc(delimiter: delimiter, quoted: quoted, stripsTabs: stripsTabs))
    return index
}

/// Skips the bodies of `heredocs`, in order, from `start` (the first body
/// line); `report(true)` for a body the shell expands that holds a `$(` or
/// a backtick. Returns the index after the last delimiter line.
private func skipHeredocBodies(
    _ chars: [Character], from start: Int, heredocs: [Heredoc], report: (Bool) -> Void
) -> Int {
    var index = start
    for heredoc in heredocs {
        var body = ""
        while index < chars.count {
            var end = index
            while end < chars.count, chars[end] != "\n" { end += 1 }
            var line = String(chars[index..<end])
            index = min(end + 1, chars.count)
            if heredoc.stripsTabs { line = String(line.drop(while: { $0 == "\t" })) }
            if line == heredoc.delimiter { break }
            body += line + "\n"
        }
        report(heredoc.quoted == false && (body.contains("$(") || body.contains("`")))
    }
    return index
}

/// Whether every quoted word holding a separator, a parenthesis or a
/// backtick is data for the command it belongs to: a pattern or program of
/// `grep`, `rg` (no `--pre`), `ag`, `jq`, `yq`, `sed` and `awk` (none of
/// the markers `InlineProgramGuard` reads as running a command: a sed `e`,
/// awk `system`, a pipe or `getline`); the value of `gh … --jq` /
/// `--template`; the value of `swift … --filter` / `--skip`; a `for x in`
/// list item; the patch `apply_patch` is given; an argument after a
/// `python3` script file (`python3 find.py f 'a|b'`: the script reads it as
/// data). `python3 -c` code is data only
/// when that same floor finds no process spawn, eval, delete or secret
/// path in it: the shell never runs its pieces, and python runs none.
/// A word that also expands unquoted (`'a|b'$(x)`) never counts.
func quotedPiecesAreData(_ raw: String) -> Bool {
    for words in rawCommands(raw) {
        guard words.contains(where: \.quotedMeta) else { continue }
        var start = 0
        while start < words.count, words[start].quotedMeta == false,
              isLeadingAssignment(words[start].text) || compoundKeywords.contains(words[start].text) {
            start += 1
        }
        guard start < words.count else { return false }
        let data = dataPositions(Array(words[start...]))
        for (offset, word) in words.enumerated() where word.quotedMeta {
            guard offset >= start, word.unquotedCode == false, data.contains(offset - start) else { return false }
        }
    }
    return true
}

/// Words that open a compound command's part; the command after them is
/// the one that reads the words.
private let compoundKeywords: Set<String> = ["do", "then", "else", "elif", "if", "while", "until", "!", "{", "time"]

private func isLeadingAssignment(_ text: String) -> Bool {
    guard let equals = text.firstIndex(of: "="), equals != text.startIndex else { return false }
    let name = text[..<equals]
    return name.allSatisfy { $0 == "_" || ($0.isASCII && ($0.isLetter || $0.isNumber)) }
        && name.first.map { $0.isNumber == false } == true
}

/// The indices of `words` (head first) that are data to the head.
private func dataPositions(_ words: [RawWord]) -> Set<Int> {
    let texts = words.map(\.text)
    let head = basename(texts[0])
    let argv = [head] + texts.dropFirst()
    let all = Set(texts.indices.dropFirst())
    func valuesAfter(_ flags: Set<String>) -> Set<Int> {
        var found: Set<Int> = []
        for index in texts.indices.dropFirst() {
            if flags.contains(texts[index - 1]) { found.insert(index) }
            if let equals = texts[index].firstIndex(of: "="), flags.contains(String(texts[index][..<equals])) {
                found.insert(index)
            }
        }
        return found
    }
    switch head {
    case "grep", "egrep", "fgrep", "ag", "jq", "yq":
        return all
    case "rg":
        return texts.contains { $0 == "--pre" || $0.hasPrefix("--pre=") } ? [] : all
    case "sed", "gsed", "awk", "gawk", "mawk", "nawk":
        return inlineProgramRunsNothing(argv) ? all : []
    case "gh":
        return valuesAfter(["--jq", "-q", "--template", "-t"])
    case "swift":
        return valuesAfter(["--filter", "--skip"])
    case "for":
        guard texts.count > 2, texts[2] == "in" else { return [] }
        return Set(texts.indices.dropFirst(3))
    case let program where patchPrograms.contains(program):
        return all
    default:
        guard isPythonExecutable(head) else { return [] }
        if inlineProgram(argv) != nil {
            return inlineProgramRunsNothing(argv) ? all : []
        }
        var index = 1
        while index < texts.count, ["-u", "-B", "-I", "-O", "-OO", "-E", "-s", "-S", "-q"].contains(texts[index]) {
            index += 1
        }
        guard index < texts.count, texts[index].hasSuffix(".py"), words[index].quotedMeta == false else { return [] }
        return Set(texts.indices.dropFirst(index + 1))
    }
}

/// Whether the inline program `argv` runs (an awk program, a sed script,
/// `python -c` code) carries none of the markers `InlineProgramGuard`
/// reads as running a command.
private func inlineProgramRunsNothing(_ argv: [String]) -> Bool {
    switch inlineProgram(argv) {
    case .script(let kind, let text)?:
        return scriptIsRisky(text, kind: kind, secrets: .dayOne) == false
    case .sed(let scripts)?:
        return scripts.contains(where: sedExecutes) == false
    case nil:
        return false
    }
}
