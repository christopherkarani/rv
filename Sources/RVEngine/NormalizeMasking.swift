func isAllArgsData(_ command: String?) -> Bool {
    guard let command else { return false }
    switch command {
    case "echo", "printf", "man", "tldr", "whatis", "apropos", "awk", "jq":
        return true
    default:
        return false
    }
}

/// Commands whose masked arguments can name a file they read: search tools,
/// the data readers jq and awk, `find`, whose masked `-name` value an
/// `-exec` command reads, and `man`, which opens a file given as `-l FILE`
/// or as an operand containing `/` and runs a `-P` pager command. `echo` and
/// `printf` read no file their arguments name.
func revealsFileOperands(_ command: String?) -> Bool {
    guard let command else { return false }
    switch command {
    case "jq", "awk", "find", "man": return true
    default: return isSearchCommand(command)
    }
}

func isSearchCommand(_ command: String?) -> Bool {
    guard let command else { return false }
    switch command {
    case "rg", "grep", "fgrep", "egrep", "ag", "ack", "ripgrep":
        return true
    default:
        return false
    }
}

func isGitGlobalValueFlag(_ flag: String) -> Bool {
    flag == "-C" || flag == "-c"
        || flag == "--git-dir" || flag == "--work-tree"
        || flag == "--namespace" || flag == "--config-env"
}

func isGitGlobalAttachedFlag(_ flag: String) -> Bool {
    flag.hasPrefix("--git-dir=") || flag.hasPrefix("--work-tree=")
        || flag.hasPrefix("--namespace=") || flag.hasPrefix("--config-env=")
}

private func isGitSearchSubcommand(_ subcommand: String?) -> Bool {
    switch subcommand {
    case "log", "show", "diff", "whatchanged", "rev-list", "reflog", "diff-tree", "diff-index", "diff-files":
        return true
    default:
        return false
    }
}

func isDataConsumingFlag(command: String?, gitSubcommand: String?, flag: String) -> Bool {
    switch command {
    case "git":
        // `--x=value` holds its value: the next word is a file or a revision.
        if ["--message", "--grep", "--grep-reflog", "--trailer"].contains(flag) { return true }
        if gitSubcommand == "grep" { return flag == "-m" || flag == "-e" || flag == "--regexp" }
        // `--pretty` takes its value only behind `=`, and so does `--format`
        // outside the ref and listing commands. `-m` is a message only where
        // one is written.
        if isGitSearchSubcommand(gitSubcommand) { return flag == "-S" || flag == "-G" }
        if flag == "--format" { return gitSubcommand.map(gitFormatValueSubcommands.contains) ?? false }
        return flag.hasPrefix("-") && !flag.hasPrefix("--") && flag.contains("m") && flag != "--"
    case "rg", "grep", "fgrep", "egrep", "ag", "ack", "ripgrep":
        return flag == "-e" || flag == "--regexp" || flag.hasPrefix("--regexp=")
    case "gh":
        return flag == "--title" || flag.hasPrefix("--title=")
            || flag == "--body" || flag.hasPrefix("--body=")
    case "sed":
        return flag == "-e" || flag == "-f"
            || flag == "--expression" || flag.hasPrefix("--expression=")
            || flag == "--file" || flag.hasPrefix("--file=")
    case "find":
        return flag == "-name" || flag == "-iname"
            || flag == "-path" || flag == "-ipath"
            || flag == "-wholename" || flag == "-iwholename"
            || flag == "-regex" || flag == "-iregex"
            || flag == "-lname"
    default:
        return false
    }
}

func maskAttachedDataValue(
    command: String?,
    gitSubcommand: String?,
    decoded: String
) -> String? {
    guard let command else { return nil }
    if command == "git", decoded.hasPrefix("--message=") {
        let valueCount = decoded.dropFirst("--message=".count).count
        return "--message=" + String(repeating: " ", count: max(valueCount, 1))
    }
    if command == "git", decoded.hasPrefix("--grep-reflog=") {
        let valueCount = decoded.dropFirst("--grep-reflog=".count).count
        return "--grep-reflog=" + String(repeating: " ", count: max(valueCount, 1))
    }
    if command == "git", decoded.hasPrefix("--grep=") {
        let valueCount = decoded.dropFirst("--grep=".count).count
        return "--grep=" + String(repeating: " ", count: max(valueCount, 1))
    }
    if command == "git", decoded.hasPrefix("--pretty=") {
        let valueCount = decoded.dropFirst("--pretty=".count).count
        return "--pretty=" + String(repeating: " ", count: max(valueCount, 1))
    }
    if command == "git", decoded.hasPrefix("--format=") {
        let valueCount = decoded.dropFirst("--format=".count).count
        return "--format=" + String(repeating: " ", count: max(valueCount, 1))
    }
    if command == "git", decoded.hasPrefix("--trailer=") {
        let valueCount = decoded.dropFirst("--trailer=".count).count
        return "--trailer=" + String(repeating: " ", count: max(valueCount, 1))
    }
    if command == "git", isGitSearchSubcommand(gitSubcommand) {
        if decoded.hasPrefix("-S"), decoded.count > 2, decoded.hasPrefix("--") == false {
            return "-S" + String(repeating: " ", count: max(decoded.count - 2, 1))
        }
        if decoded.hasPrefix("-G"), decoded.count > 2, decoded.hasPrefix("--") == false {
            return "-G" + String(repeating: " ", count: max(decoded.count - 2, 1))
        }
    }
    if command == "git", decoded.hasPrefix("-m"), decoded.count > 2, !decoded.hasPrefix("--") {
        return "-m" + String(repeating: " ", count: max(decoded.count - 2, 1))
    }
    if command == "gh" {
        if decoded.hasPrefix("--title=") {
            let valueCount = decoded.dropFirst("--title=".count).count
            return "--title=" + String(repeating: " ", count: max(valueCount, 1))
        }
        if decoded.hasPrefix("--body=") {
            let valueCount = decoded.dropFirst("--body=".count).count
            return "--body=" + String(repeating: " ", count: max(valueCount, 1))
        }
    }
    if command == "sed" {
        if decoded.hasPrefix("--expression=") {
            let valueCount = decoded.dropFirst("--expression=".count).count
            return "--expression=" + String(repeating: " ", count: max(valueCount, 1))
        }
        if decoded.hasPrefix("--file=") {
            let valueCount = decoded.dropFirst("--file=".count).count
            return "--file=" + String(repeating: " ", count: max(valueCount, 1))
        }
    }
    return nil
}

/// Whether a `git grep` flag gives the pattern itself, or names the file that
/// does: `-f x`, `--regexp=KEY`, `-neKEY`. Every operand is then a file.
func givesGitGrepPattern(_ flag: String) -> Bool {
    if flag == "--file" || flag.hasPrefix("--file=") || flag.hasPrefix("--regexp=") { return true }
    guard flag.hasPrefix("--") == false, let taker = flag.dropFirst().firstIndex(where: { "efABCmO".contains($0) })
    else { return false }
    return flag[taker] == "f" || (flag[taker] == "e" && flag.index(after: taker) < flag.endIndex)
}

func shouldMaskQuotedData(
    command: String?,
    gitSubcommand: String?,
    pendingDataFlag: Bool,
    gitGrepPatternPending: Bool,
    sedScriptPending: Bool = false
) -> Bool {
    isAllArgsData(command)
        || isSearchCommand(command)
        || pendingDataFlag
        || (gitSubcommand == "grep" && gitGrepPatternPending)
        || (command == "sed" && sedScriptPending)
}

/// The subcommands whose `--format` takes the next word.
private let gitFormatValueSubcommands: Set<String> = [
    "for-each-ref", "branch", "tag", "verify-tag", "archive", "ls-tree", "ls-files", "replace",
]

func isGitConfigValueFlag(_ flag: String) -> Bool {
    flag == "--file" || flag.hasPrefix("--file=")
        || flag == "-f"
        || flag == "--blob" || flag.hasPrefix("--blob=")
        || flag == "--default" || flag.hasPrefix("--default=")
        || flag == "--type" || flag.hasPrefix("--type=")
}

func maskGitConfigAssignment(_ decoded: String) -> String? {
    guard let equals = decoded.firstIndex(of: "=") else { return nil }
    let prefix = String(decoded[...equals])
    let valueCount = decoded.distance(from: decoded.index(after: equals), to: decoded.endIndex)
    return prefix + String(repeating: " ", count: max(valueCount, 1))
}

/// A head that names rv itself in plain text (`rv`, `~/.local/bin/rv`).
/// A dynamic head (`$B/rv`) may expand to any program, so it never counts.
func isLiteralRVHead(_ head: String) -> Bool {
    if head == "rv" || rvInstallHeads.contains(head) { return true }
    return matches(head, pattern: #"^/(Users|home)/[A-Za-z0-9._-]+/\.local/bin/rv$"#)
}

/// Where rv's installer puts the binary. Any other path named rv
/// (`./rv`, `/tmp/rv`) may be any program.
private let rvInstallHeads: Set<String> = ["~/.local/bin/rv", "/usr/local/bin/rv", "/opt/homebrew/bin/rv"]

/// A head whose quoted words pack fix 4 reads as data (`rv why '…'`):
/// rv's own (`isLiteralRVHead`), `rv-cli`, rv-cli where the installer puts
/// it, or a repo's own build (`.build/debug/rv`, `isRVBuildProduct`). A
/// path head counts only when nothing in `text`, the whole command, may
/// put another program there first (`ln -sf /bin/sh .build/debug/rv`,
/// `commandMayReplaceProgram`). Any other path named rv (`./rv`,
/// `/tmp/rv`) may be any program, and its words are a command. A dynamic
/// head (`$B/rv`) never counts; one a literal assignment in the same
/// command names is written out before this reads it
/// (`resolvingLiteralAssignments`).
func isRVNamedHead(_ head: String, in text: String) -> Bool {
    if head == "rv" || head == "rv-cli" { return true }
    guard isLiteralRVHead(head) || isRVInstalledCLIHead(head) || isRVBuildProduct(head) else { return false }
    return commandMayReplaceProgram(text) == false
}

/// False when the command can make a bare `rv` mean another program: a
/// PATH change, an alias, a function, `hash -p`, or a sourced file. False
/// too when what rv prints may run as a command (`rv why '…' | bash`,
/// `rvOutputMayRun`).
func rvHeadIsTrusted(_ text: String) -> Bool {
    matches(text, pattern: #"PATH\s*\+?=|\b(alias|function|enable|source)\b|\bhash\s+-|(^|[\s;&|(])rv(-cli)?\s*\(|(^|[\s;&|(])\.\s"#) == false
        && rvOutputMayRun(text) == false
}

/// rv subcommands whose operands are a command rv only reads and judges,
/// never runs: `rv test`, `rv why`, `rv explain`.
func isRVCommandReadingSubcommand(_ word: String) -> Bool {
    word == "test" || word == "why" || word == "explain"
}

public enum RVSelfInvocation {
    /// True when `argv` is `rv test|why|explain …` with rv's own head:
    /// the rest is a command rv judges as text and never runs.
    /// `text` is the whole command `argv` came from (see `rvHeadIsTrusted`).
    public static func onlyReadsCommand(_ argv: [String], in text: String) -> Bool {
        guard argv.count >= 2, let head = argv.first, isLiteralRVHead(head), rvHeadIsTrusted(text) else { return false }
        return isRVCommandReadingSubcommand(argv[1])
    }
}
