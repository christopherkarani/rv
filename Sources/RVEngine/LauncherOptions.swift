import Foundation

/// Options of the launchers whose command is their first other word. With
/// `execWrappers`, the one table every reader of a launcher's words uses, so
/// an option that takes a value (`nice --adjustment 5 CMD`) hides CMD from
/// none of them. An option that is not here has an unknown shape: callers
/// fail closed on it.
let plainLauncherGrammars: [String: ExecWrapperGrammar] = [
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
    // GNU's and BSD's (`-P`, `-L`, `-U`). `-S STR` is the command itself.
    "env": ExecWrapperGrammar(
        flags: ["i", "0", "v"], valued: ["u", "C", "P", "a", "L", "U", "S"],
        longFlags: ["ignore-environment", "null", "debug", "list-signal-handling", "help", "version"],
        longValued: ["unset", "chdir", "argv0", "split-string"],
        longOptional: ["block-signal", "default-signal", "ignore-signal"]),
    "nice": niceGrammar,
    "time": timeGrammar,
    "timeout": timeoutGrammar,
    "exec": ExecWrapperGrammar(flags: ["c", "l"], valued: ["a"]),
    "command": ExecWrapperGrammar(flags: ["p", "v", "V"]),
    "nohup": ExecWrapperGrammar(longFlags: ["help", "version"], onlyStarts: true),
    "builtin": ExecWrapperGrammar(),
]

let niceGrammar = ExecWrapperGrammar(
    valued: ["n"], longFlags: ["help", "version"], longValued: ["adjustment"], numberOption: true, onlyStarts: true)
let timeoutGrammar = ExecWrapperGrammar(
    flags: ["f", "p", "v"], valued: ["s", "k"],
    longFlags: ["foreground", "preserve-status", "verbose", "help", "version"], longValued: ["signal", "kill-after"],
    operands: 1, onlyStarts: true)
/// GNU's and BSD's; the shell's own `time` takes `-p`.
let timeGrammar = ExecWrapperGrammar(
    flags: ["a", "h", "l", "p", "q", "v", "V"], valued: ["f", "o"],
    longFlags: ["append", "help", "portability", "quiet", "verbose", "version"], longValued: ["format", "output"])

/// The options of the launcher `name`, nil when rv has no table for it.
func launcherOptions(_ name: String) -> ExecWrapperGrammar? {
    plainLauncherGrammars[name] ?? execWrappers[name]
}

/// How many separate words the option `word` of the launcher `name` takes
/// as its value, or nil when its table does not have the option.
func launcherOptionValues(_ name: String, _ word: String) -> Int? {
    launcherOptions(name).flatMap { wrapperOptionValues($0, word) }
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
    guard word != "-" else { return .consume(1) }
    if launcher == "env", case .splitString = envOptionShape(word) {
        let attached = launcherOptions("env").flatMap { readOption($0, word)?.attached }
        return .split(payload: attached ?? next ?? "", consumed: attached == nil ? nextCount : 1)
    }
    guard let values = launcherOptionValues(launcher, word) else { return .unknown }
    return .consume(values == 0 ? 1 : nextCount)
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
