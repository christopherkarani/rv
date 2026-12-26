import RVDomain

/// Whether `raw` holds the name of `program` only where nothing can run it: in
/// a longer file name (`cat lvremove.md`), or as a word that a search, a file
/// reader or git reads (`rg lvremove`, `git checkout -b fix/lvremove`).
///
/// For the rules that match a program's name anywhere in the text
/// (`\blvremove\b`). A closed table, not a guess: every command that has the
/// name among its words must be one of `readsItsWords`. A name only the
/// decoded words hold (`lv\remove`), one outside every command's words
/// (`X=lvremove`), an assignment, a head the shell expands first, input fed
/// from elsewhere, a comment with lines after it (its quote reads as an open
/// string: `bash -c "ls # don't` …), or output that a command outside the table
/// could run is no proof, and the caller stops.
package func onlyNamesProgram(_ program: String, in raw: String) -> Bool {
    guard raw.contains(program), mayCommentAboveLines(raw) == false else { return false }
    let written = programWords(program, in: raw)
    let launched = launchedCommandHeads(raw)
    let naming = launched.filter { command in command.guardArgv.contains { programWords(program, in: $0) > 0 } }
    let named = naming.reduce(0) { $0 + $1.guardArgv.reduce(0) { $0 + programWords(program, in: $1) } }
    if written == 0 { return named == 0 }
    guard written <= named, launched.allSatisfy(isPlain), raw.contains(where: { "$`<".contains($0) }) == false
    else { return false }
    // What one command prints, another may run (`grep lvremove teardown.sh |
    // sh`, `… > x.sh; sh x.sh`): then every command must be in the table.
    let kept = launched.flatMap(\.redirects).filter { discardsOutput($0) == false }
    guard kept.allSatisfy(isPlainOutput) else { return false }
    let hands = raw.contains("|") || kept.isEmpty == false
    return (hands ? launched : naming).allSatisfy { readsItsWords([$0.head] + $0.guardArgv.dropFirst()) }
}

/// Whether a `#` that may open a comment stands above the last line of `raw`.
/// Read byte by byte: as a `Character`, the end of a `\r\n` line is no `\n`.
private func mayCommentAboveLines(_ raw: String) -> Bool {
    var before: UInt8?
    var opened = false
    for byte in raw.utf8 {
        if byte == UInt8(ascii: "\n"), opened { return true }
        if byte == UInt8(ascii: "#"), isASCIIWordByte(before) == false { opened = true }
        before = byte
    }
    return false
}

/// `raw` with the words that are only text for git or GitHub to keep written as
/// `message`: a commit or pull request message in a heredoc
/// (`git commit -m "$(cat <<'EOF' … EOF)"`), whose lines read as commands
/// otherwise. And `command -v X`, which looks a name up, as `which X`: the
/// launcher reading drops `command`, and `X` would look run.
///
/// The message is only text while nothing on the line reads it back
/// (`git log -1 --format=%B | sh`), so every command must be one of
/// `readsItsWords`, spelled out; otherwise `raw` keeps its message.
package func withoutMessageText(_ raw: String) -> String {
    withoutHeredocMessages(raw).replacing(#/(^|[;&|] ?)command -[vV] /#) { "\($0.output.1)which " }
}

/// `raw` without its `#` comments, whose quotes (`# don't`) the splitters read
/// as open strings. As written when the shells may split it differently, and a
/// comment inside `` `… \$x …` `` stays: the parser gives the whole substitution
/// as its place, commands and all.
package func withoutComments(_ raw: String) -> String {
    guard raw.contains("#") else { return raw } // mutate:skip: a shortcut, text without a `#` has no comment
    let parsed = ShellSyntax.parse(raw)
    guard parsed.ambiguous == false else { return raw }
    func comments(_ script: ShellSyntax.Script) -> [Range<Int>] {
        script.comments.map(\.utf8) + script.topLevelCommands.flatMap(\.innerScripts).flatMap(comments)
    }
    var utf8 = Array(raw.utf8)
    let placed = Set(comments(parsed.script)).filter { range in
        utf8[range].first == UInt8(ascii: "#") && utf8[range].contains(UInt8(ascii: "\n")) == false
    }
    for comment in placed.sorted(by: { $0.lowerBound > $1.lowerBound }) { utf8.removeSubrange(comment) }
    return String(decoding: utf8, as: UTF8.self)
}

private func withoutHeredocMessages(_ raw: String) -> String {
    guard raw.contains("<<"), raw.contains("$(") else { return raw }
    let parsed = ShellSyntax.parse(raw)
    guard parsed.ambiguous == false, parsed.unresolved.isEmpty else { return raw }
    var messages: [Range<Int>] = []
    var bodies: [ShellSyntax.SimpleCommand] = []
    for command in parsed.script.simpleCommands where command.head?.staticText == "git" || command.head?.staticText == "gh" {
        for word in command.words {
            guard let body = heredocMessage(word) else { continue }
            messages.append(word.span.utf8)
            bodies.append(body)
        }
    }
    guard messages.isEmpty == false, parsed.script.simpleCommands.allSatisfy({ command in
        bodies.contains(command) || keepsItsWords(command)
    }) else { return raw }
    var utf8 = Array(raw.utf8)
    for message in messages.sorted(by: { $0.lowerBound > $1.lowerBound }) {
        guard utf8[message].starts(with: "$(".utf8) || utf8[message].starts(with: "\"$(".utf8) else { return raw }
        utf8.replaceSubrange(message, with: Array("message".utf8))
    }
    return String(decoding: utf8, as: UTF8.self)
}

/// The `cat <<'EOF'` whose text is the whole of `word`, when the shell expands
/// nothing in it.
private func heredocMessage(_ word: ShellSyntax.Word) -> ShellSyntax.SimpleCommand? {
    var parts = word.parts
    if case .doubleQuoted(let quoted)? = parts.first, parts.count == 1 { parts = quoted }
    guard parts.count == 1, case .commandSubstitution(let script, backtick: false) = parts[0],
          case .simple(let cat)? = script.topLevelCommands.first, script.topLevelCommands.count == 1,
          cat.assignments.isEmpty, cat.words.count == 1, cat.head?.staticText == "cat",
          cat.redirects.count == 1, let heredoc = cat.redirects[0].heredoc, heredoc.literal, heredoc.terminated
    else { return nil }
    return cat
}

/// `readsItsWords` for a parsed command: no word but a message is one the shell
/// expands, and its output goes to a plain file at most.
private func keepsItsWords(_ command: ShellSyntax.SimpleCommand) -> Bool {
    let words = command.words.map { heredocMessage($0) == nil ? $0.staticText : "message" }
    return command.assignments.isEmpty && words.contains(nil) == false && readsItsWords(words.compactMap(\.self))
        && command.redirects.allSatisfy { redirect in
            switch redirect.op {
            case .duplicateOutput, .duplicateInput, .heredoc, .heredocStrippingTabs: true
            default: redirect.target?.staticText.map { $0 == "/dev/null" || isPlainOutput($0) } ?? false
            }
        }
}

/// A command rv read whole, run as the shell finds it: no `PATH=…` before it.
private func isPlain(_ command: LaunchedCommand) -> Bool {
    command.truncated == false && command.speculative == false && command.headIsDynamic == false
        && command.assignments.isEmpty
}

/// How often `name` stands in `text` as a word that could be the program:
/// not where a longer file name goes on after it (`lvremove.md`,
/// `lvremove-tool`, `lvremove/README`).
private func programWords(_ name: String, in text: String) -> Int {
    text.ranges(of: name).count { range in
        let rest = text[range.upperBound...]
        guard let next = rest.first, ".-/_".contains(next), let after = rest.dropFirst().first else { return true }
        return (after.isLetter || after.isNumber) == false
    }
}

/// A redirect word that keeps no output: the operator, a descriptor or
/// `/dev/null` (`2>/dev/null`, `2>&1`).
private func discardsOutput(_ word: String) -> Bool {
    let target = word.drop { "0123456789&>".contains($0) }
    return target.isEmpty || target == "/dev/null"
}

/// A redirect word that writes a file nothing runs by its place: one in this
/// folder, in `/tmp` or at home, not `~/bin/ls` or `.git/hooks/pre-commit`.
private func isPlainOutput(_ word: String) -> Bool {
    let target = word.drop { "0123456789&>|".contains($0) }
    let place = ["/tmp/", "~/"].first(where: target.hasPrefix) ?? ""
    let folders = target.dropFirst(place.count).split(separator: "/", omittingEmptySubsequences: false)
    return folders.allSatisfy { folder in
        folder.isEmpty == false && folder.hasPrefix(".") == false && folder.contains("~") == false
            && ["bin", "sbin", "hooks", "Library"].contains(folder) == false
    }
}

/// A command that runs none of its words, as written (`./rg` is not `rg`), and
/// gives no program a new name: `cp /sbin/lvremove x; ./x` runs one.
package func readsItsWords(_ argv: [String]) -> Bool {
    let arguments = argv.dropFirst()
    switch argv.first {
    case "apropos", "cat", "cd", "diff", "dmesg", "echo", "egrep", "fgrep", "file", "grep", "head", "history", "journalctl",
         "ls", "mkdir", "printf", "rm", "rmdir", "stat", "tail", "touch", "type", "uniq", "wc", "whatis", "whereis", "which":
        return true
    // `-P` and `-H` name a program it runs.
    case "man":
        return arguments.contains { $0.hasPrefix("-") } == false
    // `--compress-program` names a program it runs, `-o` a file it writes.
    case "sort":
        return arguments.contains { $0.hasPrefix("--") || ($0.hasPrefix("-") && $0.contains("o")) } == false
    // So do `--pre` and `--hostname-bin`.
    case "rg":
        return arguments.contains { $0.hasPrefix("--pre") || $0.hasPrefix("--hostname-bin") } == false
    case "gh":
        return ["issue", "pr", "release"].contains(arguments.first)
    case "git":
        return gitReadsItsWords(arguments)
    default:
        return false
    }
}

private func gitReadsItsWords(_ arguments: ArraySlice<String>) -> Bool {
    guard let subcommand = arguments.first else { return false }
    switch subcommand {
    case "add", "branch", "checkout", "clean", "commit", "diff", "log", "reset", "restore", "rm", "show",
         "stash", "status", "switch", "tag":
        return true
    // `--open-files-in-pager`, `--upload-pack`, `--exec`, a merge strategy
    // and an `ext::` remote name a program git runs: only these flags.
    case "cherry-pick", "fetch", "grep", "merge", "pull", "push", "rebase", "worktree":
        return arguments.dropFirst().allSatisfy { word in
            word.hasPrefix("-") ? plainGitFlags.contains(word) : word.contains("::") == false
        }
    default:
        return false
    }
}

private let plainGitFlags: Set<String> = [
    "--", "--all", "--delete", "--ff-only", "--force", "--force-with-lease", "--no-edit", "--no-ff", "--prune", "--rebase",
    "--set-upstream", "--squash", "--tags", "-b", "-d", "-f", "-i", "-l", "-n", "-u", "-w",
]
