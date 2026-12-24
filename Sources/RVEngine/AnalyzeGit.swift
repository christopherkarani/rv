import RVDomain

/// Pure Git classifier. Unknown or unsupported syntax is `.unknown`.
public func analyzeGit(
    _ command: ExecutingCommand,
    context: GitAnalysisContext = .empty
) -> SemanticAnalysis {
    let view = ShellPipeline.analysisView(of: command.rawValue)
    if view.isEmpty { return .unknown }
    guard let single = singleEffectiveSegment(view) else { return .unknown }
    let plumbing = shellPlumbingIsUnquoted(command.rawValue)
    let tokens = gitWords(single, dropRedirects: plumbing)
    guard let parsed = parseGitInvocation(tokens, context: context, dropPlumbing: plumbing) else {
        return .unknown
    }
    return .git(parsed)
}

public func analyzeGit(
    _ command: ShellCommand,
    context: GitAnalysisContext = .empty
) -> SemanticAnalysis {
    analyzeGit(ExecutingCommand(rawValue: command.rawValue), context: context)
}

/// Parses every chain segment as a git invocation, in order. Unparseable
/// (non-git, dynamic, unknown-syntax) segments are skipped: pack patterns
/// still cover the full text, and the policy stage evaluates each parsed
/// action. Used by the apply stage so a benign prefix cannot hide a risky
/// later segment (Step 8B §24).
///
/// `raw` is the command as written: the view has dropped its quotes, so
/// only when no quoted word in it holds a `<` or `>` (`shellPlumbingIsUnquoted`)
/// are the view's redirects the shell's own.
func parseGitSegments(
    _ view: String,
    raw: String,
    context: GitAnalysisContext
) -> [GitAction] {
    let quotedAngles = quotedAnglePieces(raw)
    return splitSegments(view).flatMap { splitSegments(ShellPipeline.stripLeadingAssignmentPrefixes($0)) }
        .flatMap(peeledSegments)
        .compactMap { segment in
            let plumbing = segmentPlumbingIsUnquoted(segment, quotedAngles: quotedAngles)
            return parseGitInvocation(gitWords(segment, dropRedirects: plumbing), context: context, dropPlumbing: plumbing)
        }
}

/// The `<`/`>`-holding pieces of the quoted words of `raw`, as the
/// quote-dropping view writes them: each quoted word split on spaces,
/// keeping the pieces that hold a `<` or `>`. Nil when a quoted word holds
/// a quote, a backslash, a `$` or a backquote, because the view may then
/// write it differently and no piece can be looked for.
func quotedAnglePieces(_ raw: String) -> [String]? {
    var pieces: [String] = []
    for token in ShellPipeline.tokenize(raw)
    where token.wasQuoted && token.lexeme.contains(where: { $0 == "<" || $0 == ">" }) {
        if token.lexeme.contains(where: { "\\\"'$`".contains($0) }) { return nil }
        pieces += token.lexeme.split(whereSeparator: \.isWhitespace).map(String.init)
            .filter { $0.contains(where: { $0 == "<" || $0 == ">" }) }
    }
    return pieces
}

/// Whether `segment`'s redirects are the shell's own: no quoted
/// `<`/`>` piece of the command shows in it. A quoted `<b>` in a commit
/// message one segment back leaves `git checkout --detach X 2>&1` with its
/// redirect; a quoted `'>'` shows in every segment holding a `>` and keeps
/// every one of them a git word.
func segmentPlumbingIsUnquoted(_ segment: String, quotedAngles: [String]?) -> Bool {
    guard let quotedAngles else { return false }
    return quotedAngles.allSatisfy { segment.contains($0) == false }
}

/// Whether no quoted word of `raw` holds a `<` or `>`. The matching view
/// drops quotes, so a quoted `'>'` (`git clean '>' -fdx .`) reads there as
/// the shell's redirect; git receives it as a word. When one is quoted, no
/// redirect is left out of the git words: every one stays a word, as
/// written, and the parse fails closed.
func shellPlumbingIsUnquoted(_ raw: String) -> Bool {
    ShellPipeline.tokenize(raw).allSatisfy { token in
        token.wasQuoted == false || token.lexeme.contains(where: { $0 == "<" || $0 == ">" }) == false
    }
}

/// The words git itself receives: the shell's redirects and their targets
/// left out (`2>&1`, `> out.log`, `2>/dev/null`, `main>&2` is `main`), so
/// `git checkout --detach X 2>&1` never reads `2>&1` as a path to discard
/// and `git push origin x 2>&1` is the push it is. Only unquoted operators
/// go: a quoted `'>x'` stays a word. The writes a redirect makes are read
/// on their own (`proposedGitClaimRedirect`).
func gitWords(_ text: String, dropRedirects: Bool = true) -> [String] {
    let tokens = splitMidWordRedirects(ShellPipeline.tokenize(text))
    guard dropRedirects else { return tokens.map(\.lexeme) }
    var words: [String] = []
    var index = 0
    while index < tokens.count {
        let token = tokens[index]
        if token.wasQuoted == false, token.wasAnsiC == false {
            if RedirectOperatorLexer.classify(token.lexeme) != nil {
                index += 2
                continue
            }
            if RedirectOperatorLexer.isAttachedRedirectWord(token.lexeme) {
                index += 1
                continue
            }
        }
        words.append(token.lexeme)
        index += 1
    }
    return words
}

func parseGitInvocation(
    _ words: [String],
    context: GitAnalysisContext,
    dropPlumbing: Bool
) -> GitAction? {
    let tokens = dropPlumbing ? droppingStreamPlumbing(words) : words
    guard let first = tokens.first,
        unescapeBackslashPairs(basename(first)).lowercased() == "git"
    else {
        return nil
    }

    var index = 1
    while index < tokens.count {
        let token = tokens[index]
        if token == "--" {
            index += 1
            break
        }
        if token.hasPrefix("-") == false {
            break
        }
        guard let consumed = consumeGitGlobal(tokens, at: index) else {
            return nil
        }
        index = consumed
    }
    guard index < tokens.count else { return nil }
    let subcommand = tokens[index].lowercased()
    let args = resolveGitLongOptions(subcommand: subcommand, args: Array(tokens[(index + 1)...]))
    let argv = Argv(program: "git", args: args)
    if subcommand == "push" {
        // Push is authority-expanding with no allow arm: a recognized
        // push verb that fails to parse fails closed as an unproven
        // remote mutation (unknown flags, extra positionals, dynamic
        // tokens, trailing words). Dry-run stays unparsed — preview
        // sends nothing, so the pack floor governs (textual force
        // patterns still deny).
        if let push = parsePush(argv, context: context) {
            return push
        }
        if pushArgsAreDryRun(args) {
            return nil
        }
        return .pushUnparsed(args: args)
    }
    let action = parseGitAction(subcommand, argv)
    // A forced switch throws away every change, whatever branch its
    // variable names.
    if case .switchBranch(_, force: true) = action { return action }
    // Any other variable may hold any word (`git reset $R`). One before the
    // subcommand only says where git runs (`git -C "$DIR" reset --hard`).
    return tokens[index...].contains(where: isDynamicToken) ? nil : action
}

private func parseGitAction(_ subcommand: String, _ argv: Argv) -> GitAction? {
    switch subcommand {
    case "checkout": parseCheckout(argv)
    case "switch": parseSwitch(argv)
    case "restore": parseRestore(argv)
    case "reset": parseReset(argv)
    case "clean": parseClean(argv)
    case "branch": parseBranch(argv)
    case "tag": parseTag(argv)
    case "stash": parseStash(argv)
    case "rebase": parseRebase(argv)
    default: nil
    }
}

/// The index after the global option at `index` and its value, or nil when
/// rv doesn't know the option.
func consumeGitGlobal(_ tokens: [String], at index: Int) -> Int? {
    let token = tokens[index]
    if gitGlobalFlags.contains(token) {
        return index + 1
    }
    if let prefix = gitGlobalEqualsPrefixes.first(where: { token.hasPrefix($0) }) {
        if token == prefix {
            guard index + 1 < tokens.count, tokens[index + 1].hasPrefix("-") == false else {
                return token == "--exec-path" ? index + 1 : nil
            }
            return index + 2
        }
        if token.hasPrefix(prefix) { return index + 1 }
    }
    if token == "-C" || token == "-c" {
        guard index + 1 < tokens.count else { return nil }
        return index + 2
    }
    return nil
}

private let gitGlobalFlags: Set<String> = [
    "-v", "--version", "-h", "--help",
    "-p", "--paginate", "-P", "--no-pager",
    "--no-replace-objects", "--no-lazy-fetch", "--no-optional-locks",
    "--no-advice", "--bare",
    "--literal-pathspecs", "--glob-pathspecs", "--noglob-pathspecs",
    "--icase-pathspecs",
]

private let gitGlobalEqualsPrefixes = [
    "--exec-path", "--git-dir", "--work-tree", "--namespace",
    "--config-env", "--super-prefix", "--list-cmds", "--attr-source",
]

private func isDynamicToken(_ token: String) -> Bool {
    token.contains("$") || token.contains("`")
}

/// Drops the redirects that open no file: descriptor duplication and
/// closing (`2>&1`, `>&2`, `2>&-`) and output to `/dev/null` (`2>/dev/null`,
/// `> /dev/null`, `&>/dev/null`). They are shell plumbing, never a git
/// argument: `git branch -d x 2>&1` deletes exactly what `git branch -d x`
/// does. Any other redirect stays a word and keeps failing the parse.
private func droppingStreamPlumbing(_ words: [String]) -> [String] {
    var kept: [String] = []
    var index = 0
    while index < words.count {
        let word = words[index]
        if isDescriptorDuplication(word) || nullRedirect(word) == .attached {
            index += 1
            continue
        }
        if nullRedirect(word) == .operatorOnly, index + 1 < words.count, words[index + 1] == "/dev/null" {
            index += 2
            continue
        }
        kept.append(word)
        index += 1
    }
    return kept
}

/// `N>&M`, `N<&M`, `>&M`, `N>&-`: digits only, so `>&file` (a write) stays.
private func isDescriptorDuplication(_ word: String) -> Bool {
    let body = word.drop(while: \.isNumber)
    guard body.hasPrefix(">&") || body.hasPrefix("<&") else { return false }
    let target = body.dropFirst(2)
    return target == "-" || (target.isEmpty == false && target.allSatisfy(\.isNumber))
}

private enum NullRedirect { case attached, operatorOnly, none }

/// `2>/dev/null` (attached), `2>` (an operator whose target is the next word).
private func nullRedirect(_ word: String) -> NullRedirect {
    var body = Substring(word)
    if body.hasPrefix("&>") { body = body.dropFirst(2) } else {
        body = body.drop(while: \.isNumber)
        guard body.hasPrefix(">") else { return .none }
        body = body.dropFirst()
    }
    if body.hasPrefix(">") { body = body.dropFirst() }
    if body.isEmpty { return .operatorOnly }
    return body == "/dev/null" ? .attached : .none
}
