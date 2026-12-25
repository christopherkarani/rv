import Foundation

/// Options of the launchers whose command is their first other word. One
/// table for every reader of a launcher's words, so an option that takes a
/// value (`nice --adjustment 5 CMD`) hides CMD from none of them. An option
/// that is not here has an unknown shape: callers fail closed on it.
private let launcherGrammars: [String: ExecWrapperGrammar] = [
    "sudo": ExecWrapperGrammar(
        flags: ["A", "b", "B", "E", "e", "H", "i", "K", "k", "l", "n", "N", "P", "S", "s", "V", "v"],
        valued: ["u", "g", "h", "p", "C", "U", "T", "r", "t", "D", "R", "c", "a"],
        longFlags: [
            "askpass", "background", "bell", "edit", "set-home", "help", "login", "remove-timestamp", "reset-timestamp",
            "list", "non-interactive", "no-update", "preserve-groups", "stdin", "shell", "version", "validate",
        ],
        longValued: [
            "user", "group", "host", "prompt", "chdir", "chroot", "close-from", "role", "type", "other-user",
            "command-timeout", "login-class", "auth-type",
        ],
        longOptional: ["preserve-env"]),
    "doas": ExecWrapperGrammar(flags: ["L", "n", "s"], valued: ["u", "C", "a"]),
    "env": ExecWrapperGrammar(
        flags: ["i", "0", "v"], valued: ["u", "C", "P", "a", "L", "U"],
        longFlags: ["ignore-environment", "null", "debug", "list-signal-handling", "help", "version"],
        longValued: ["unset", "chdir", "argv0"], longOptional: ["block-signal", "default-signal", "ignore-signal"]),
    "nice": ExecWrapperGrammar(valued: ["n"], longFlags: ["help", "version"], longValued: ["adjustment"]),
    // GNU's and BSD's; the shell's own `time` takes `-p`.
    "time": ExecWrapperGrammar(
        flags: ["a", "h", "l", "p", "q", "v", "V"], valued: ["f", "o"],
        longFlags: ["append", "help", "portability", "quiet", "verbose", "version"], longValued: ["format", "output"]),
    "timeout": ExecWrapperGrammar(
        flags: ["f", "p", "v"], valued: ["s", "k"],
        longFlags: ["foreground", "preserve-status", "verbose", "help", "version"], longValued: ["signal", "kill-after"]),
    "exec": ExecWrapperGrammar(flags: ["c", "l"], valued: ["a"]),
    "command": ExecWrapperGrammar(flags: ["p", "v", "V"]),
    "nohup": ExecWrapperGrammar(longFlags: ["help", "version"]),
    "builtin": ExecWrapperGrammar(),
    "busybox": ExecWrapperGrammar(longFlags: ["help", "list", "list-full", "install"]),
]

/// Whether `name` has an option table here or among `execWrappers`.
func hasLauncherOptions(_ name: String) -> Bool {
    launcherGrammars[name] != nil || execWrappers[name] != nil
}

/// How many separate words the option `word` of the launcher `name` takes
/// as its value, or nil when its table does not have the option.
func launcherOptionValues(_ name: String, _ word: String) -> Int? {
    // `nice -5`, `nice --5`: the adjustment itself.
    if name == "nice", Int(word.dropFirst()) != nil { return 0 }
    return (launcherGrammars[name] ?? execWrappers[name]).flatMap { wrapperOptionValues($0, word) }
}

/// The short options of the launcher `name` that take a value.
func launcherValueLetters(_ name: String) -> Set<Character> {
    launcherGrammars[name]?.valued ?? []
}

enum LauncherOption {
    case consume(Int)
    case split(payload: String, consumed: Int)
    /// Not in the launcher's table: it may take the next word or not.
    case unknown
}

/// Parses one launcher option word (already unescaped): short clusters like
/// `-iS` and `-nu`, long options with unambiguous-prefix abbreviations.
func launcherOption(_ launcher: String, _ word: String, next: String?) -> LauncherOption {
    let nextCount = next == nil ? 1 : 2
    if launcher == "env", let split = envSplitString(word) {
        return split.isEmpty ? .split(payload: next ?? "", consumed: nextCount) : .split(payload: split, consumed: 1)
    }
    guard word != "-" else { return .consume(1) }
    guard let values = launcherOptionValues(launcher, word) else { return .unknown }
    return .consume(values == 0 ? 1 : nextCount)
}

/// The command string of `env -S STR` or `--split-string=STR`: empty when
/// it is the next word, nil when `word` is another option.
private func envSplitString(_ word: String) -> String? {
    if word.hasPrefix("--") {
        let body = word.dropFirst(2)
        guard "split-string".hasPrefix(body.prefix { $0 != "=" }) else { return nil }
        return String(body.drop { $0 != "=" }.dropFirst())
    }
    let letters = word.dropFirst()
    guard let split = letters.firstIndex(of: "S"),
          letters[..<split].contains(where: launcherValueLetters("env").contains) == false
    else { return nil }
    return String(letters[letters.index(after: split)...])
}

/// `NAME=value` after `env` or `sudo`: both take any word with a `=` in it
/// (`env a.b=1 CMD`), not only a name the shell could assign. A name the
/// shell fills in first may be the command.
func isEnvironmentWord(_ word: String) -> Bool {
    guard let equals = word.firstIndex(of: "=") else { return false }
    return word[..<equals].contains(where: { "$`*?[{".contains($0) }) == false
}

/// `NAME+=value` as `NAME=value`, for readers that look a variable up by
/// its name.
func withoutAppend(_ assignment: String) -> String {
    guard let equals = assignment.firstIndex(of: "="), assignment[..<equals].last == "+" else { return assignment }
    return String(assignment[..<equals].dropLast()) + assignment[equals...]
}

/// One word of a shell's options before its script or `-c` text.
struct ShellOptionWord {
    /// `-c` is among its letters: the first word after the options is
    /// commands.
    var takesCommands = false
    /// Separate words its options take (`-euo pipefail`, `-O extglob`).
    var values = 0
}

/// Reads `-euo`, `+e` or `-lc`. A shell starts to read commands at `+c` as
/// at `-c`, and each `o` or `O` takes a word of its own; in zsh the rest of
/// the word after `o` is that value. Nil when `word` is no option.
func shellOptionWord(_ word: String, zsh: Bool) -> ShellOptionWord? {
    guard word.hasPrefix("-") || word.hasPrefix("+"), word.count > 1 else { return nil }
    var read = ShellOptionWord()
    if word.hasPrefix("--") {
        read.values = word == "--rcfile" || word == "--init-file" ? 1 : 0
        return read
    }
    let letters = word.dropFirst()
    for (offset, letter) in letters.enumerated() {
        if letter == "c" { read.takesCommands = true }
        if zsh, letter == "o" {
            if offset + 1 == letters.count { read.values = 1 }
            return read
        }
        if letter == "o" || (letter == "O" && zsh == false) { read.values += 1 }
    }
    return read
}
