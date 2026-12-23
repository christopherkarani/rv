import RVDomain

// MARK: - The keys and sign-ins rv holds
//
// Every command that picks, replaces or deletes one is the owner's, under
// whatever name: an agent that defines, signs in or imports a key chooses
// which real value reaches a cage, or which host the gateway sends it to (a
// Varlock `@proxy(domain=...)`). `rv keep` and `rv keys forget` are judged
// by their verb alone, in `isWeakeningVerb`.

/// Every secrets.json or Keychain write under `rv secrets`.
func changesSecrets(sub: String, third: String?, tail: ArraySlice<String>) -> Bool {
    switch sub {
    // `add` is `set`'s new name; matched here too for `rv secrets --x add`.
    case "set", CommandVocabulary.Alias.secretsAdd.words[1], "remove", "oauth-reset": true
    // `edit` widens or narrows a key's allow rules.
    case "edit": true
    case "import": wordsRVReads(tail).contains("--dry-run") == false
    case "hook": third.map { $0 == "uninstall" || isUnmodelledWord($0) } == true
    default: false
    }
}

/// `login connect <app>` stores a key and `login logout <app>` deletes one,
/// as `secrets set` and `secrets remove` do: the owner's. The bare listing,
/// `list` and `check` only read, and with no app rv refuses the command. An
/// option before the word may take a value, so any later word could be the
/// one. A variable may carry it too (`rv auth github $VERB`), but only
/// after a literal rv: `$DOCKER login $HOST` is another tool's.
func changesSignIn(_ rest: ArraySlice<String>, literalRV: Bool) -> Bool {
    if let first = rest.first, signInReads.contains(first) { return false }
    if literalRV, rest.contains(where: isUnmodelledWord) { return true }
    return rest.contains(where: signInWrites.contains) && rest.filter { $0.hasPrefix("-") == false }.count > 1
}

private let signInReads: Set<String> = ["list", "check"]
private let signInWrites: Set<String> = ["connect", "logout"]

/// The words of `args` that rv takes a flag from: those before a comment
/// (`# --dry-run`, which the shell drops) and before `--`. Only for a flag
/// that makes the command a read or a proposal. A word that weakens rv is
/// looked for in all of `args`, since a quoted `'#'` starts no comment.
func wordsRVReads(_ args: ArraySlice<String>) -> ArraySlice<String> {
    args.prefix { $0 != "--" && $0.hasPrefix("#") == false }
}

/// `init --varlock <file>` is `secrets import` by another name: the file
/// says which real value a box gets and which host it is sent to. Without
/// it `init` only wires keys the owner already gave rv. After a literal rv
/// a variable may carry the flag; `$GIT init $DIR` is another tool's.
func importsKeys(_ rest: ArraySlice<String>, literalRV: Bool) -> Bool {
    rest.contains { $0.hasPrefix("--varlock") || (literalRV && isUnmodelledWord($0)) }
        && wordsRVReads(rest).contains("--dry-run") == false
}

/// `mcp connect <server> --forget` deletes the sign-in rv holds for a
/// server, as `secrets oauth-reset` does. Without it the command signs in,
/// which takes a person at the browser.
func forgetsServerSignIn(_ tail: ArraySlice<String>, literalRV: Bool) -> Bool {
    tail.contains { $0 == "--forget" || (literalRV && isUnmodelledWord($0)) }
}

// MARK: - Quoted values

/// `raw` with each quoted variable that can only be an option's value, or
/// the one name `rv mcp connect` needs, written without what the shell
/// expands: `rv init --project "$PWD"` reads as `rv init --project "PWD"`.
///
/// Quoted, a variable is exactly one word, and rv refuses a value that
/// starts with a dash, so it cannot bring `--varlock` or `--forget`. The
/// launcher parser drops quotes, and unquoted the shell may split `$PWD`
/// into several words, so this reads the typed parse, and only a line it
/// read completely.
func namingQuotedValues(_ raw: String) -> String {
    guard raw.contains("rv"), raw.contains("\"$") else { return raw }
    let parse = ShellSyntax.parse(raw)
    guard parse.coverage == .complete, parse.ambiguous == false else { return raw }
    let spans = parse.script.topLevelCommands.flatMap { command in
        if case .simple(let simple) = command { quotedValues(simple.words) } else { [ShellSyntax.Span]() }
    }
    guard spans.isEmpty == false else { return raw }
    var bytes = Array(raw.utf8)
    for span in spans.sorted(by: { $0.utf8.lowerBound > $1.utf8.lowerBound }) {
        bytes.replaceSubrange(span.utf8, with: bytes[span.utf8].filter { "${}()".utf8.contains($0) == false })
    }
    return String(decoding: bytes, as: UTF8.self)
}

/// The option of each command that takes the next word as its value.
private let initValueOptions: Set<String> = ["--project", "--profile-id", "--agent", "--secret"]
private let connectValueOptions: Set<String> = ["--client-id", "--scope"]

private func quotedValues(_ words: [ShellSyntax.Word]) -> [ShellSyntax.Span] {
    let texts = words.map(\.staticText)
    guard let head = texts.first ?? nil, rvProgramNames.contains(commandName(head)) else { return [] }
    let args = Array(words.dropFirst())
    let named = Array(texts.dropFirst())
    if named.first == "init" { return optionValues(args, named, options: initValueOptions) }
    guard named.starts(with: ["mcp", "connect"]) else { return [] }
    let values = optionValues(args, named, options: connectValueOptions)
    // The server is the one word that is neither an option nor its value:
    // were it `--forget`, no server would be left and rv would refuse.
    let others = args.indices.dropFirst(2).filter { index in
        named[index]?.hasPrefix("-") != true && values.contains(args[index].span) == false
    }
    guard others.count == 1, let server = others.first, isOneQuotedWord(args[server]) else { return values }
    return values + [args[server].span]
}

/// The quoted words right after one of `options`, and the value of an
/// attached one (`--project="$PWD"`).
private func optionValues(
    _ args: [ShellSyntax.Word], _ texts: [String?], options: Set<String>
) -> [ShellSyntax.Span] {
    args.indices.dropFirst().compactMap { index in
        if let option = texts[index - 1], options.contains(option), isOneQuotedWord(args[index]) {
            return args[index].span
        }
        guard case .literal(let start)? = args[index].parts.first, start.last == "=",
              options.contains(String(start.dropLast())), args[index].parts.count == 2,
              isOneQuotedWord(args[index].parts[1])
        else { return nil }
        return args[index].span
    }
}

private func isOneQuotedWord(_ word: ShellSyntax.Word) -> Bool {
    word.parts.count == 1 && isOneQuotedWord(word.parts[0])
}

/// `"$PWD"`, `"${HOME}/work/app"`, `"$(pwd)"`: double quotes around plain
/// variables and path text. `"$@"`, `"${X[@]}"` and zsh's `"$X[@]"` are
/// several words, and any other substitution runs a command, so those are
/// not one.
private func isOneQuotedWord(_ part: ShellSyntax.WordPart) -> Bool {
    guard case .doubleQuoted(let inner) = part else { return false }
    return inner.allSatisfy { piece in
        switch piece {
        case .literal(let text): text.allSatisfy { $0.isLetter || $0.isNumber || "._/- ".contains($0) }
        case .parameter(let parameter):
            parameter.op == nil && parameter.expansions.isEmpty && parameter.name.first?.isNumber == false
                && parameter.name.allSatisfy { ($0.isASCII && ($0.isLetter || $0.isNumber)) || $0 == "_" }
        case .commandSubstitution(let script, backtick: false): namesOwnFolder(script)
        default: false
        }
    }
}

/// `pwd` or `git rev-parse --show-toplevel`: the folder the command runs in.
private func namesOwnFolder(_ script: ShellSyntax.Script) -> Bool {
    guard script.lists.count == 1, let commands = script.lists.first?.pipelines.flatMap(\.commands), commands.count == 1,
          case .simple(let simple) = commands[0], simple.assignments.isEmpty, simple.redirects.isEmpty
    else { return false }
    let words = simple.words.map(\.staticText)
    return words == ["pwd"] || words == ["git", "rev-parse", "--show-toplevel"]
}
