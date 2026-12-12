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
func possibleCommandWords(_ command: ShellCommand) -> Set<String>? {
    let raw = command.rawValue
    if raw.contains("$'") || substitutesInsideDoubleQuotes(raw) || launchIsTruncated(raw) { return nil }
    var words = ShellPipeline.tokenize(raw).map(\.lexeme)
    if case .complete(let unwrapped) = unwrapCommand(command) {
        words += ShellPipeline.tokenize(unwrapped.command.rawValue).map(\.lexeme)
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
