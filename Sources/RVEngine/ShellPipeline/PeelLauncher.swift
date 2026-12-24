import RVDomain

/// The command a launcher starts (`rv run`, `setsid`, `uv run`), as it was
/// written. Nil when `head` is no launcher or starts nothing (`rv status`,
/// `flock 9`): the program is judged as itself.
func peelLauncher(
    _ head: String, text: String, tokens: [ShellPipeline.Token], workingDirectory: WorkingDirectory?
) -> Peel? {
    let grammar = execWrappers[head] ?? peelOnlyWrappers[head]
    let isRV = rvProgramNames.contains(head)
    let isKnown = grammar != nil || isRV || verbLaunchers[head] != nil || irregularLaunchers.contains(head)
    guard isKnown else { return nil } // mutate:skip: a shortcut, no other program has a command to skip to
    let kind: WrapperKind = isRV ? .rvRun : .launcher
    let words = markingRedirects(tokens)
    switch grammar.map({ skipWrapper($0, words, from: 1) }) ?? verbLauncherCommand(words) {
    case .command(let at) where at < tokens.count:
        // A redirect before the command is the command's (`setsid >f CMD`).
        let redirects = words.indices.filter { $0 < at && isRedirectWord(words[$0]) }.map { tokens[$0] }
        var started = writtenTail(of: text, tokens, from: at)
        if redirects.isEmpty == false {
            // It would land on a heredoc's last line.
            guard started.contains("\n") == false || started.contains("<<") == false else { return .limited(kind) }
            started += " " + renderCommand(redirects)
        }
        let folder = launcherFolder(Array(words[..<at]), grammar)
        return .next(started, kind, folder.map { resolveWorkingDirectory($0, current: workingDirectory) } ?? workingDirectory)
    case .shell(let payload) where payload.isEmpty == false:
        return .next(payload, kind, workingDirectory)
    case .unknown:
        return .limited(kind)
    case .command, .shell, nil:
        return nil
    }
}

/// `text` with the launchers before its command off (`uv run bash <<'EOF'`
/// reads as `bash <<'EOF'`), and the folder that command starts in.
func withoutLaunchers(_ text: String, workingDirectory: WorkingDirectory?) -> (text: String, folder: WorkingDirectory?) {
    var started = (text: text, folder: workingDirectory)
    for _ in 0..<UnwrapBudget.default.maxDepth {
        let tokens = ShellPipeline.tokenize(started.text)
        guard let head = tokens.first.map({ unescapeBackslashPairs(basename($0.lexeme)).lowercased() }),
              case .next(let inner, _, let folder)? = peelLauncher(
                  head, text: started.text, tokens: tokens, workingDirectory: started.folder)
        else { break }
        started = (inner, folder)
    }
    return started
}

/// `text` from its token `at` on, as written, so a heredoc, a `"$X"` or a
/// `$( )` behind a launcher reads as it does alone. Rendered from the
/// tokens when the place cannot be found.
func writtenTail(of text: String, _ tokens: [ShellPipeline.Token], from at: Int) -> String {
    let wanted = Array(tokens[at...])
    var word = 0
    var isAfterBlank = true
    for index in text.indices {
        let isBlank = text[index].isWhitespace
        defer { isAfterBlank = isBlank }
        guard isBlank == false, isAfterBlank else { continue }
        // Token `at` starts at the word `at`, or later when a token before
        // it holds a blank (`--with "a b"`).
        if word >= at {
            let tail = String(text[index...])
            if ShellPipeline.tokenize(tail) == wanted { return tail }
        }
        word += 1
        if word > at + 8 { break }
    }
    return renderCommand(wanted)
}

/// The folder a launcher starts the command in: the one its own words name
/// (`uv run --directory api CMD`), or its own (`chroot DIR CMD`). Nil when
/// that is where the launcher stands.
private func launcherFolder(_ words: [String], _ grammar: ExecWrapperGrammar?) -> String? {
    switch grammar?.startsIn {
    case .root?:
        return "/"
    case .home(let staying, let short)?:
        let stays = words.contains { word in
            staying.contains(word)
                || (word.hasPrefix("-") && word.hasPrefix("--") == false && word.contains(short))
        }
        return stays ? nil : "~"
    case .here?, nil:
        break
    }
    guard let head = words.first, let options = verbLaunchers[commandName(head)]?.folder else { return nil }
    var folder: String?
    for (index, word) in words.enumerated() {
        for option in options where word.hasPrefix(option) {
            let value = word.dropFirst(option.count)
            if value.isEmpty {
                folder = words.indices.contains(index + 1) ? words[index + 1] : nil
            } else if value.hasPrefix("=") || option.hasPrefix("--") == false {
                folder = String(value.drop { $0 == "=" })
            }
        }
    }
    return folder
}
