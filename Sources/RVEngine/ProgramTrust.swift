import Foundation
import RVDomain

// Which program a head that names a path runs, as far as rv can tell from
// the text alone. A path counts as the program it names only in a folder
// the system or a package manager fills, or as rv's own build, and only
// when nothing in the same command may write, link, copy or move a file
// there first. Review of 22 Dec 2026: `/tmp/x/cat`, `./rv` and a
// `.build/debug/rv` linked to `/bin/sh` earlier in the line are any program.

/// Folders the system or a package manager fills with programs.
private let systemProgramFolders: Set<String> = [
    "/bin", "/sbin", "/usr/bin", "/usr/sbin", "/usr/local/bin", "/usr/local/sbin",
    "/opt/homebrew/bin", "/opt/homebrew/sbin", "/usr/libexec",
]

/// Whether `folder` is a system program folder, or one package's own
/// `bin` or `sbin` (`/opt/<pkg>/sbin`, `/opt/homebrew/opt/<pkg>/bin`,
/// `/usr/local/opt/<pkg>/bin`). Never `/tmp`, a home or a repo.
func isSystemProgramFolder(_ folder: String) -> Bool {
    if systemProgramFolders.contains(folder) { return true }
    let parts = folder.split(separator: "/", omittingEmptySubsequences: false).map(String.init)
    guard parts.first == "", let last = parts.last, ["bin", "sbin"].contains(last) else { return false }
    let middle = Array(parts.dropFirst().dropLast())
    let package: String
    switch middle.count {
    case 2 where middle[0] == "opt": package = middle[1]
    case 4 where middle[0] == "opt" && middle[1] == "homebrew" && middle[2] == "opt": package = middle[3]
    case 4 where middle[0] == "usr" && middle[1] == "local" && middle[2] == "opt": package = middle[3]
    default: return false
    }
    return package != "." && package != ".." && package.isEmpty == false
        && package.allSatisfy({ $0.isLetter || $0.isNumber || "._+-@".contains($0) })
}

/// Whether `path` is a plain absolute path to a program in a system
/// program folder (`/usr/bin/tail`): no expansion, glob, quote, `.` or
/// `..` name, or doubled slash.
func isSystemProgramPath(_ path: String) -> Bool {
    guard path.hasPrefix("/"), path.contains("//") == false,
          path.contains(where: { "$`*?[]{}\\'\"=~ \t".contains($0) }) == false
    else { return false }
    let names = path.split(separator: "/")
    guard names.allSatisfy({ $0 != "." && $0 != ".." }) else { return false }
    return isSystemProgramFolder(PathText.deletingLastComponent(path))
}

/// Programs that write, link, copy, move or change the mode of a file
/// named among their operands.
private let programReplacers: Set<String> = [
    "ln", "cp", "mv", "install", "tee", "chmod", "chown", "chflags", "rsync", "dd", "touch", "mkdir",
    "curl", "wget", "tar", "unzip", "ditto", "patch", "truncate", "xattr", "rm", "unlink", "link", "cpio",
]

/// Whether `text` may put another program at a path before running it: a
/// writer (`ln`, `cp`, `mv`, `install`, `tee`, `chmod`, …) at any command
/// position, or an output redirect other than to `/dev/null` or a
/// descriptor. Single-quoted text is no command. Errs toward true.
func commandMayReplaceProgram(_ text: String) -> Bool {
    var unquoted = ""
    var inSingle = false
    for char in text {
        if char == "'" { inSingle.toggle(); unquoted.append(" "); continue }
        unquoted.append(inSingle ? " " : char)
    }
    let redirects = unquoted
        .replacingOccurrences(of: "&>/dev/null", with: " ").replacingOccurrences(of: "2>/dev/null", with: " ")
        .replacingOccurrences(of: ">/dev/null", with: " ").replacingOccurrences(of: "> /dev/null", with: " ")
        .replacingOccurrences(of: "2>&1", with: " ").replacingOccurrences(of: ">&2", with: " ")
        .replacingOccurrences(of: "1>&2", with: " ")
    if redirects.contains(">") { return true }
    let words = unquoted.split(whereSeparator: { " \t\n;&|()`\"".contains($0) })
    return words.contains { word in programReplacers.contains(PathText.lastComponent(String(word))) }
}

/// A repo's own build of rv (`.build/debug/rv`,
/// `.build/arm64-apple-macosx/release/rv-cli`), spelled plainly, outside
/// the shared temporary folders.
func isRVBuildProduct(_ head: String) -> Bool {
    guard head.contains(where: { "$`*?[]{}\\'\"=~ \t".contains($0) }) == false,
          head.split(separator: "/").allSatisfy({ $0 != ".." }),
          ["/tmp/", "/private/", "/var/", "/dev/"].allSatisfy({ head.hasPrefix($0) == false })
    else { return false }
    return matches(head, pattern: #"^(?:[^/]+/|/)*\.build/(?:debug|release|[A-Za-z0-9_.-]+/(?:debug|release))/rv(?:-cli)?$"#)
}

/// rv-cli where rv's installer puts it (`~/.local/bin/rv-cli`).
func isRVInstalledCLIHead(_ head: String) -> Bool {
    head == "~/.local/bin/rv-cli" || matches(head, pattern: #"^/(Users|home)/[A-Za-z0-9._-]+/\.local/bin/rv-cli$"#)
}

/// Whether `text` hands what an rv run prints to a shell: a pipe into a
/// shell, `eval`, `source`, `xargs` or `env`, or rv run inside a
/// substitution (`sh -c "$(rv why …)"`, `bash <(rv test …)`). The verdict
/// text holds the judged command, so it is then a command too.
func rvOutputMayRun(_ text: String) -> Bool {
    let shells = "sh|bash|zsh|dash|ksh|mksh|fish|eval|source|xargs|env|sudo|exec|command|nohup|time|\\."
    return matches(text, pattern: #"\|&?\s*(?:\S*/)?(?:"# + shells + #")(?:\s|$)"#)
        || matches(text, pattern: #"(?:\$\(|`|<\(|>\()\s*(?:\S*/)?rv(?:-cli)?(?:\s|\)|`|$)"#)
}

/// Names rv's folder reads trust as the program they say (readers,
/// listers, printers, and the shell's own words).
private let trustedProgramNames: Set<String> = [
    "cat", "head", "tail", "wc", "grep", "egrep", "fgrep", "jq", "cut", "sort", "uniq", "tr", "column",
    "shasum", "sha256sum", "md5", "md5sum", "stat", "ls", "du", "od", "hexdump", "xxd", "sed", "file",
    "dumpe2fs", "debugfs", "echo", "printf", "date", "pwd", "sleep", "true", "find", "tmux", "basename",
    "dirname", "cd", "pushd", "popd", "for", "do", "done", "eval", "exec", "source", "command", "builtin",
]

/// Whether each word of `text` that names one of those programs by a path
/// (`/usr/bin/tail`, `/tmp/x/cat`, `~/bin/cd`) names one in a system
/// program folder (`isSystemProgramPath`), and nothing in `text` may put
/// another program there first. The views rv's folder reads judge show a
/// leading path's last name only (`/tmp/x/cat f` reads `cat f`), so this
/// reads the command as given.
func namedProgramsAreSystemOnes(_ text: String) -> Bool {
    let replaces = commandMayReplaceProgram(text)
    for token in ShellPipeline.tokenize(text) {
        let word = token.lexeme
        guard word.contains("/"), trustedProgramNames.contains(PathText.lastComponent(word)) else { continue }
        if replaces || isSystemProgramPath(word) == false || ["cd", "pushd", "popd", "for", "do", "done", "eval", "exec",
            "source", "command", "builtin"].contains(PathText.lastComponent(word)) { return false }
    }
    return true
}

extension SecretPathGuard {
    /// Whether the readers in `view` run the programs their names say, so a
    /// read of rv's folder may count as a read: no change of `PATH`, `HOME`
    /// (which moves `~`), `CDPATH` or `IFS` (`for HOME in …`, `export
    /// HOME=…`, `read HOME`), and no alias, function or `hash`. A sourced
    /// file is code rv never sees, whatever it names: it adds no reach.
    static func readersAreTrusted(_ view: String) -> Bool {
        let patterns = [
            #"(^|[^$\w{])(HOME|PATH|CDPATH|IFS)\b"#,
            #"\b(alias|enable|function|typeset|declare)\b"#,
            #"\bhash\s+-"#,
            // A function (`cat() { …; }`); an empty `()` alone, so a long
            // word costs one pass.
            #"\(\s*\)"#,
        ]
        return patterns.allSatisfy { matches(view, pattern: $0) == false }
    }
}
