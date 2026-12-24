import Foundation
import RVDomain

/// Option grammar of a transparent exec wrapper: `wrapper [options]
/// [operands] command...`. Every one stops option parsing at its first
/// non-option word (getopt `+`), so the command never precedes an option.
struct ExecWrapperGrammar {
    /// Short options without a value.
    var flags: Set<Character> = []
    /// Short options whose value is attached or the next word.
    var valued: Set<Character> = []
    /// Short options whose optional value can only be attached (`-n1024`).
    var optional: Set<Character> = []
    var longFlags: [String] = []
    var longValued: [String] = []
    /// Long options whose optional value can only follow `=`.
    var longOptional: [String] = []
    /// Every invocation is judged unmodelled (options can swap the
    /// environment, cwd, root or run the command through a shell).
    var opaque = false
    /// Operands before the command (`taskset MASK`, `flock FILE`).
    var operands = 0
    /// `chrt [priority] command`: a leading integer is the priority.
    var numericOperand = false
    /// `flock FILE -c CMD` / `--command CMD` runs CMD via `sh -c`.
    var shellCommandAfterOperands = false
    /// Options that are one word after a single dash (`arch -arm64`), and
    /// those that take the next word (`arch -arch x86_64`).
    var words: Set<String> = []
    var valuedWords: Set<String> = []
    /// `script -c CMD`: the option whose value `sh -c` runs, the last one
    /// when it is given twice.
    var payloadOption: (short: Character, long: String)?
    /// Options may follow the operands too (`script /dev/null -c CMD`).
    var permutes = false
    /// Short options that take the next word when it is a number: BSD
    /// `script -t 0 FILE`, where util-linux takes `-t` alone.
    var numeric: Set<Character> = []
    /// A long option rv does not name keeps its value after `=`
    /// (`valgrind --leak-check=full`), never in the next word.
    var anyLong = false
    /// Whether `sh -c` runs the words after the options, joined.
    var shell = ShellUse.never
    /// It only starts the command, where it stands: no file of its own, no
    /// other folder, no terminal, so its line is judged as the command
    /// alone (`ShellPipeline.startedCommand`).
    var onlyStarts = false
    var startsIn = StartFolder.here
}

/// The folder a launcher starts its command in when no option names one.
enum StartFolder {
    case here
    /// `chroot DIR CMD`: the root of DIR.
    case root
    /// `systemd-run CMD`: the person's home folder, but not with one of
    /// these options.
    case home(unless: Set<String>, short: Character)
}

/// When a launcher joins its command's words for `sh -c`.
enum ShellUse {
    case never
    /// `watch CMD…`, but not `watch -x CMD…`.
    case unless(short: Character, long: String)
    /// `entr -s CMD`, but not `entr CMD…`.
    case when(short: Character)
}

/// Wrappers that exec their command operand with altered scheduling,
/// buffering, session, locking or limits. Distinct from `plainLaunchers`:
/// their options are parsed by grammar, and an unmodelled one fails closed.
let execWrappers: [String: ExecWrapperGrammar] = [
    "setsid": ExecWrapperGrammar(
        flags: ["c", "f", "w", "h", "V"], longFlags: ["ctty", "fork", "wait", "help", "version"], onlyStarts: true),
    "stdbuf": ExecWrapperGrammar(
        flags: [], valued: ["i", "o", "e"], longFlags: ["help", "version"], longValued: ["input", "output", "error"], onlyStarts: true),
    "ionice": ExecWrapperGrammar(
        flags: ["t", "h", "V"], valued: ["c", "n", "p", "P", "u"],
        longFlags: ["ignore", "help", "version"], longValued: ["class", "classdata", "pid", "pgid", "uid"], onlyStarts: true),
    "chrt": ExecWrapperGrammar(
        flags: ["a", "b", "d", "e", "f", "i", "o", "r", "R", "m", "p", "v", "h", "V"], valued: ["T", "P", "D"],
        longFlags: [
            "all-tasks", "batch", "deadline", "ext", "fifo", "idle", "other", "rr", "reset-on-fork", "max", "pid",
            "verbose", "help", "version",
        ],
        longValued: ["sched-runtime", "sched-period", "sched-deadline"], numericOperand: true, onlyStarts: true),
    "taskset": ExecWrapperGrammar(
        flags: ["a", "c", "p", "h", "V"], longFlags: ["all-tasks", "cpu-list", "pid", "help", "version"], operands: 1, onlyStarts: true),
    "flock": ExecWrapperGrammar(
        flags: ["s", "x", "e", "u", "n", "o", "F", "h", "V"], valued: ["w", "E"],
        longFlags: ["shared", "exclusive", "unlock", "nonblock", "nb", "close", "no-fork", "verbose", "help", "version"],
        longValued: ["wait", "timeout", "conflict-exit-code"], operands: 1, shellCommandAfterOperands: true),
    // It gives the command a terminal, which `rv` alone must not get.
    "unbuffer": ExecWrapperGrammar(flags: ["p"]),
    "caffeinate": ExecWrapperGrammar(flags: ["d", "i", "m", "s", "u"], valued: ["t", "w"], onlyStarts: true),
    "nocache": ExecWrapperGrammar(valued: ["n"], onlyStarts: true),
    "numactl": ExecWrapperGrammar(
        flags: ["a", "b", "l", "s", "H"], valued: ["i", "m", "N", "C", "p", "P", "w", "S"],
        longFlags: ["all", "balancing", "localalloc", "show", "hardware", "huge", "strict", "touch"],
        longValued: [
            "interleave", "weighted-interleave", "membind", "cpunodebind", "physcpubind", "preferred", "preferred-many",
        ], onlyStarts: true),
    "prlimit": ExecWrapperGrammar(
        flags: ["h", "V"], valued: ["p", "o"],
        optional: ["c", "d", "e", "f", "i", "l", "m", "n", "q", "r", "s", "t", "u", "v", "x", "y"],
        longFlags: ["noheadings", "raw", "verbose", "help", "version"], longValued: ["pid", "output"],
        longOptional: [
            "core", "data", "nice", "fsize", "sigpending", "memlock", "rss", "nofile", "msgqueue", "rtprio", "stack",
            "cpu", "nproc", "as", "locks", "rttime",
        ], onlyStarts: true),
    // `-e DIR` (envdir), `-/ ROOT` and `-C DIR` change what the command
    // sees and are left unmodelled: they fail closed.
    "chpst": ExecWrapperGrammar(
        flags: ["v", "P", "0", "1", "2"],
        valued: ["u", "U", "b", "n", "l", "L", "m", "d", "o", "p", "f", "c", "r", "t"]),
    "firejail": ExecWrapperGrammar(opaque: true),
    // Homebrew's names for GNU `timeout` and `nice`.
    "gtimeout": timeoutGrammar,
    "gnice": niceGrammar,
    "busybox": ExecWrapperGrammar(longFlags: ["help", "list", "list-full"]),
    "chronic": ExecWrapperGrammar(flags: ["v", "e"], onlyStarts: true),
    "arch": ExecWrapperGrammar(
        flags: ["c", "h"], words: ["-arm64", "-arm64e", "-x86_64", "-x86_64h", "-i386"],
        valuedWords: ["-arch"], onlyStarts: true),
    "xcrun": ExecWrapperGrammar(
        flags: ["h", "v", "l", "f", "r", "n", "k"],
        longFlags: [
            "help", "version", "verbose", "log", "find", "run", "no-cache", "kill-cache", "show-sdk-path",
            "show-sdk-version", "show-sdk-build-version", "show-sdk-platform-path", "show-sdk-platform-version",
            "show-toolchain-path",
        ],
        longValued: ["sdk", "toolchain"], valuedWords: ["-sdk", "-toolchain"]),
    "torsocks": ExecWrapperGrammar(
        flags: ["d", "i", "q"], valued: ["u", "p", "a", "P"],
        longFlags: ["debug", "isolate", "quiet", "help", "version"],
        longValued: ["user", "pass", "address", "port"], onlyStarts: true),
    "proxychains": ExecWrapperGrammar(flags: ["q"], valued: ["f"], onlyStarts: true),
    "proxychains4": ExecWrapperGrammar(flags: ["q"], valued: ["f"], onlyStarts: true),
    "dbus-run-session": ExecWrapperGrammar(
        longFlags: ["help", "version"], longValued: ["config-file", "dbus-daemon"], onlyStarts: true),
    "xvfb-run": ExecWrapperGrammar(
        flags: ["a", "h", "l"], valued: ["e", "f", "n", "p", "s", "w"],
        longFlags: ["auto-servernum", "auto-display", "help", "listen-tcp"],
        longValued: ["error-file", "auth-file", "server-num", "xauth-protocol", "server-args", "wait"]),
    "faketime": ExecWrapperGrammar(
        flags: ["m", "f"], longFlags: ["help", "version"], longValued: ["date-prog", "exclude-monotonic"], operands: 1),
    "strace": ExecWrapperGrammar(
        flags: [
            "A", "c", "C", "d", "D", "f", "F", "h", "i", "k", "n", "N", "q", "r", "t", "T", "v", "V", "w", "x", "y",
            "Y", "z", "Z",
        ],
        valued: ["a", "b", "e", "I", "o", "O", "p", "P", "s", "S", "u", "U", "X"],
        longFlags: [
            "follow-forks", "output-separately", "output-append-mode", "summary", "summary-only", "summary-wall-clock",
            "decode-fds", "decode-pids", "no-abbrev", "successful-only", "failed-only", "syscall-times",
            "relative-timestamps", "absolute-timestamps", "timestamps", "instruction-pointer", "syscall-number",
            "stack-traces", "debug", "help", "version",
        ],
        longValued: [
            "output", "trace", "attach", "user", "string-limit", "columns", "signal", "status", "abbrev",
            "verbose", "raw", "read", "write", "inject", "fault", "interruptible", "summary-sort-by",
            "summary-columns", "summary-syscall-overhead", "trace-path", "const-print-style", "detach-on",
        ],
        longOptional: ["quiet", "daemonize", "strings-in-hex"]),
    "entr": ExecWrapperGrammar(flags: ["a", "c", "d", "n", "p", "r", "s", "x", "z"], shell: .when(short: "s")),
    "valgrind": ExecWrapperGrammar(flags: ["q", "v", "d", "h"], anyLong: true),
    "ltrace": ExecWrapperGrammar(
        flags: ["b", "c", "C", "f", "h", "i", "L", "r", "S", "t", "T", "V"],
        valued: ["a", "A", "D", "e", "F", "l", "n", "o", "p", "s", "u", "w", "x"],
        longFlags: ["demangle", "no-signals", "help", "version"],
        longValued: ["align", "config", "debug", "indent", "library", "output", "where"]),
    "rlwrap": ExecWrapperGrammar(
        flags: ["c", "E", "i", "I", "m", "N", "o", "r", "R", "U", "v", "W", "X", "h", "n"],
        valued: ["b", "C", "D", "e", "f", "F", "g", "H", "l", "O", "P", "q", "s", "S", "t", "w", "z"],
        optional: ["a", "A", "p"]),
    "sandbox-exec": ExecWrapperGrammar(valued: ["f", "n", "p", "D"]),
    "tsp": ExecWrapperGrammar(
        flags: ["n", "f", "m", "d", "B", "K", "C", "l", "h", "V"], valued: ["L", "D", "W", "N", "S", "O"],
        optional: ["g", "E", "t", "c", "p", "o", "i", "s", "r", "w", "k", "T", "u", "U"]),
]

/// Wrappers only the unwrap reads by grammar. rv's own guard drops `time`
/// as a plain launcher and reads every word behind the others as text a
/// shell runs (`shellRunnerNames`).
let peelOnlyWrappers: [String: ExecWrapperGrammar] = [
    "time": ExecWrapperGrammar(
        flags: ["a", "h", "l", "p", "q", "v", "V"], valued: ["f", "o"],
        longFlags: ["append", "help", "portability", "quiet", "verbose", "version"], longValued: ["format", "output"]),
    "watch": ExecWrapperGrammar(
        flags: ["b", "c", "C", "e", "f", "g", "p", "r", "t", "w", "x", "h", "v"], valued: ["n", "q", "s"], optional: ["d"],
        longFlags: [
            "beep", "color", "no-color", "errexit", "follow", "chgexit", "precise", "no-rerun", "no-title", "no-wrap",
            "exec", "help", "version",
        ],
        longValued: ["interval", "equexit", "shotsdir"], longOptional: ["differences"], shell: .unless(short: "x", long: "exec")),
    "script": ExecWrapperGrammar(
        flags: ["a", "d", "e", "f", "F", "k", "p", "q", "r", "h", "V"],
        valued: ["B", "c", "E", "I", "m", "O", "o", "T"],
        optional: ["t"], longFlags: ["append", "return", "flush", "force", "quiet", "help", "version"],
        longValued: ["command", "echo", "log-in", "log-out", "log-io", "log-timing", "logging-format", "output-limit"],
        longOptional: ["timing"], operands: 1, payloadOption: ("c", "command"), permutes: true, numeric: ["t"]),
    "chroot": ExecWrapperGrammar(operands: 1, anyLong: true, startsIn: .root),
    // `unshare` and `nsenter` options that start the command in another
    // folder or root are left unmodelled: they fail closed.
    "unshare": ExecWrapperGrammar(
        flags: ["i", "m", "n", "p", "u", "U", "C", "T", "f", "r", "c", "h", "V"], valued: ["l", "S", "G"],
        longFlags: [
            "ipc", "mount", "net", "pid", "uts", "user", "cgroup", "time", "fork", "map-root-user", "map-current-user",
            "map-auto", "keep-caps", "help", "version",
        ],
        longValued: ["map-user", "map-group", "map-users", "map-groups", "propagation", "setgroups",
                     "setuid", "setgid", "monotonic", "boottime", "load-interp"],
        longOptional: ["kill-child", "mount-proc", "mount-binfmt"]),
    "nsenter": ExecWrapperGrammar(
        flags: ["a", "e", "F", "Z", "h", "V"], valued: ["t", "S", "G"],
        optional: ["m", "u", "i", "n", "p", "U", "C", "T"],
        longFlags: ["all", "env", "no-fork", "preserve-credentials", "follow-context", "keep-caps", "help", "version"],
        longValued: ["target", "setuid", "setgid"],
        longOptional: ["mount", "uts", "ipc", "net", "pid", "user", "cgroup", "time"],
        // Entering the target's mounts (`-a`, `-m`) moves to their root.
        // Without them it stays here: read as the root too, it only adds stops.
        startsIn: .root),
    "systemd-run": ExecWrapperGrammar(
        flags: ["r", "d", "t", "P", "S", "G", "q", "h"], valued: ["u", "p", "E", "H", "M"],
        longFlags: [
            "scope", "remain-after-exit", "send-sighup", "no-block", "same-dir", "pty", "pipe", "shell", "quiet",
            "collect", "wait", "user", "system", "no-ask-password", "help", "version",
        ],
        longValued: [
            "unit", "property", "description", "slice", "service-type", "uid", "gid", "nice", "setenv",
            "on-active", "on-boot", "on-startup", "on-unit-active", "on-unit-inactive", "on-calendar",
            "timer-property", "path-property", "socket-property", "host", "machine",
        ],
        startsIn: .home(unless: ["--scope", "--same-dir"], short: "d")),
]

/// Launchers with a peel of their own (`peelTimeout`, `peelNice`) or with
/// options that do more (`time -o FILE`): for
/// `ShellPipeline.startedCommand`.
let peeledLaunchers: [String: ExecWrapperGrammar] = [
    "nohup": ExecWrapperGrammar(onlyStarts: true),
    "time": ExecWrapperGrammar(flags: ["p", "l", "h", "v"], onlyStarts: true),
    "nice": niceGrammar,
    "timeout": timeoutGrammar,
]

private let niceGrammar = ExecWrapperGrammar(valued: ["n"], longValued: ["adjustment"], onlyStarts: true)
private let timeoutGrammar = ExecWrapperGrammar(
    flags: ["f", "p", "v"], valued: ["k", "s"], longFlags: ["foreground", "preserve-status", "verbose"],
    longValued: ["kill-after", "signal"], operands: 1, onlyStarts: true)

/// Programs that start a command behind a word of their own: `uv run CMD`,
/// `bundle exec CMD`. `before` is what may stand before that word.
struct VerbLauncher {
    var verb: String?
    var before = ExecWrapperGrammar()
    var after = ExecWrapperGrammar()
    /// Options that name the folder the command starts in.
    var folder: Set<String> = []
}

private let uvGlobals = (
    flags: [
        "quiet", "verbose", "no-progress", "offline", "native-tls", "no-cache", "no-config", "managed-python",
        "no-managed-python", "no-python-downloads", "help",
    ],
    valued: ["project", "directory", "color", "config-file", "cache-dir", "allow-insecure-host"])

let verbLaunchers: [String: VerbLauncher] = [
    "uv": VerbLauncher(
        verb: "run",
        before: ExecWrapperGrammar(
            flags: ["q", "v", "n", "h"], longFlags: uvGlobals.flags + ["version"], longValued: uvGlobals.valued),
        after: ExecWrapperGrammar(
            flags: ["q", "v", "n", "h", "m", "s", "U"], valued: ["p", "w", "i", "f", "P", "C"],
            longFlags: uvGlobals.flags + [
                "module", "script", "gui-script", "all-extras", "dev", "no-dev", "only-dev", "all-groups",
                "no-default-groups", "no-editable", "inexact", "exact", "isolated", "active", "no-sync", "locked", "frozen",
                "no-project", "all-packages", "no-env-file", "upgrade", "reinstall", "refresh", "no-index", "no-build",
                "no-binary", "no-sources", "compile-bytecode", "no-build-isolation", "system-certs",
            ],
            longValued: uvGlobals.valued + [
                "extra", "no-extra", "group", "no-group", "only-group", "env-file", "with", "with-editable",
                "with-requirements", "package", "python", "python-platform", "index", "default-index", "index-url",
                "extra-index-url", "find-links", "resolution", "prerelease", "upgrade-package", "refresh-package",
                "reinstall-package", "config-setting", "link-mode", "exclude-newer", "index-strategy",
                "keyring-provider", "no-build-package", "no-binary-package", "no-build-isolation-package",
                "no-sources-package", "no-editable-package", "fork-strategy", "upgrade-group",
                "exclude-newer-package", "config-settings-package",
            ]),
        folder: ["--directory"]),
    "poetry": VerbLauncher(
        verb: "run",
        before: ExecWrapperGrammar(
            flags: ["q", "v", "n", "h", "V"], valued: ["C", "P"],
            longFlags: ["quiet", "verbose", "no-interaction", "ansi", "no-ansi", "no-plugins", "no-cache", "help", "version"],
            longValued: ["directory", "project"]),
        after: ExecWrapperGrammar(flags: ["q", "v", "n"], longFlags: ["quiet", "verbose", "no-interaction"]),
        folder: ["-C", "--directory"]),
    "pipenv": VerbLauncher(
        verb: "run",
        before: ExecWrapperGrammar(flags: ["q", "v", "h"], longFlags: ["quiet", "verbose", "help", "version", "bare"]),
        after: ExecWrapperGrammar(flags: ["q", "v", "h"], longFlags: ["quiet", "verbose", "help", "system"])),
    "pdm": VerbLauncher(
        verb: "run", before: ExecWrapperGrammar(flags: ["q", "v", "I"]),
        after: ExecWrapperGrammar(
            flags: ["q", "v", "s", "l", "j"], valued: ["k"],
            longFlags: ["quiet", "verbose", "site-packages", "list", "json", "recreate"], longValued: ["skip", "venv"])),
    "hatch": VerbLauncher(
        verb: "run", before: ExecWrapperGrammar(flags: ["q", "v"], valued: ["e", "p"], longValued: ["env", "project"])),
    "rye": VerbLauncher(verb: "run", after: ExecWrapperGrammar(flags: ["l"], longFlags: ["list"])),
    "bundle": VerbLauncher(
        verb: "exec", before: ExecWrapperGrammar(longFlags: ["no-color", "verbose"]),
        after: ExecWrapperGrammar(longFlags: ["keep-file-descriptors", "no-keep-file-descriptors"], longValued: ["gemfile"])),
    "direnv": VerbLauncher(verb: "exec", after: ExecWrapperGrammar(operands: 1)),
    "op": VerbLauncher(
        verb: "run",
        before: ExecWrapperGrammar(longFlags: ["cache", "debug", "no-color"], longValued: ["account", "session", "config"]),
        after: ExecWrapperGrammar(
            longFlags: ["no-masking"], longValued: ["env-file", "environment", "account", "session", "config"])),
    "doppler": VerbLauncher(
        verb: "run", before: ExecWrapperGrammar(longFlags: ["silent", "debug", "json"]),
        after: ExecWrapperGrammar(
            valued: ["p", "c", "t"],
            longFlags: ["preserve-env", "forward-signals", "no-exit-on-missing-secret", "silent", "debug", "no-fallback"],
            longValued: ["project", "config", "token", "command", "mount", "mount-format", "only-secrets", "fallback"],
            payloadOption: ("\0", "command"))),
    "conda": VerbLauncher(verb: "run", after: condaRun, folder: ["--cwd"]),
    "mamba": VerbLauncher(verb: "run", after: condaRun, folder: ["--cwd"]),
    "micromamba": VerbLauncher(verb: "run", after: condaRun, folder: ["--cwd"]),
    "dotenv": VerbLauncher(
        after: ExecWrapperGrammar(
            flags: ["o", "h"], valued: ["e", "f", "v", "p", "c"], longFlags: ["debug", "quiet", "help"])),
]

private let condaRun = ExecWrapperGrammar(
    flags: ["v", "h"], valued: ["n", "p"],
    longFlags: ["verbose", "dev", "debug-wrapper-scripts", "no-capture-output", "live-stream", "help"],
    longValued: ["name", "prefix", "cwd"])

/// `rv run [--secret NAME]… [--all] [--] CMD`.
private let rvRun = ExecWrapperGrammar(
    flags: ["h"], longFlags: ["all", "help", "plain", "no-color"], longValued: ["secret"])

/// Where the command `rv run [option]… [--] CMD` or `uv run CMD` starts,
/// when `words[head]` is such a program with its verb; nil for any other
/// command. `rv run` starts CMD on this machine, in no box.
func verbLauncherCommand(_ words: [String], head: Int = 0) -> WrapperSkip? {
    guard head < words.count else { return nil }
    let name = decodedCommandName(words[head])
    if rvProgramNames.contains(name) {
        guard let verb = words[(head + 1)...].firstIndex(where: { isRedirectWord($0) == false && $0.hasPrefix("-") == false }),
              foldedWord(words[verb]) == "run"
        else { return nil }
        return skipWrapper(rvRun, words, from: verb + 1)
    }
    if irregularLaunchers.contains(name) { return irregularLauncherCommand(name, words, from: head + 1) }
    guard let launcher = verbLaunchers[name] else { return nil }
    guard let verb = launcher.verb else {
        // `dotenv -f a.env run -- CMD` (Python's) and `dotenv -- CMD` (Node's).
        let started = skipWrapper(launcher.after, words, from: head + 1)
        guard case .command(let at) = started, at + 1 < words.count, foldedWord(words[at]) == "run" else { return started }
        return skipWrapper(launcher.after, words, from: at + 1)
    }
    switch skipWrapper(launcher.before, words, from: head + 1) {
    case .command(let at) where at < words.count && foldedWord(words[at]) == verb:
        return skipWrapper(launcher.after, words, from: at + 1)
    case .unknown(let at) where words[at...].contains(where: { foldedWord($0) == verb }):
        return .unknown(at: at)
    case .command, .unknown, .shell:
        return nil
    }
}

/// Launchers whose command does not follow their options.
let irregularLaunchers: Set<String> = ["nix", "nix-shell", "hyperfine", "mise"]

private func irregularLauncherCommand(_ name: String, _ words: [String], from start: Int) -> WrapperSkip? {
    let args = words.indices.filter { $0 >= start && isRedirectWord(words[$0]) == false }
    switch name {
    case "nix":
        // `nix develop .#x -c CMD…`
        guard let option = args.first(where: { ["-c", "--command"].contains(words[$0]) }) else { return nil }
        return .command(at: option + 1)
    case "nix-shell":
        // `nix-shell -p git --run 'CMD'`
        guard let option = args.first(where: { ["--run", "--command"].contains(words[$0]) }),
              let value = args.first(where: { $0 > option })
        else { return nil }
        return .shell(payload: words[value])
    case "mise":
        guard let verb = args.first, ["exec", "x"].contains(words[verb]),
              let end = args.first(where: { words[$0] == "--" })
        else { return nil }
        return .command(at: end + 1)
    default:
        // `hyperfine -w 3 --prepare 'A' 'B' 'C'`: a shell runs each.
        guard let lines = hyperfineCommands(args.map { words[$0] }) else { return .unknown(at: start) }
        return lines.isEmpty ? nil : .shell(payload: lines.joined(separator: " ; "))
    }
}

/// hyperfine's options that take values, with how many; `runs` when the
/// value is a command.
private let hyperfineOptions: [(names: Set<String>, values: Int, runs: Bool)] = [
    (["-s", "--setup", "-p", "--prepare", "-c", "--cleanup", "-C", "--conclude", "--reference"], 1, true),
    (["-w", "--warmup", "-m", "--min-runs", "-M", "--max-runs", "-r", "--runs", "-S", "--shell", "-n", "--command-name",
      "-u", "--time-unit", "-D", "--parameter-step-size", "--style", "--sort", "--output", "--input", "--reference-name",
      "--export-asciidoc", "--export-csv", "--export-json", "--export-markdown", "--export-orgmode"], 1, false),
    (["-L", "--parameter-list"], 2, false),
    (["-P", "--parameter-scan"], 3, false),
    (["-N", "-i", "--ignore-failure", "--show-output", "-h", "--help", "-V", "--version"], 0, false),
]

/// Every command line hyperfine runs, nil when rv cannot tell them from the
/// other words.
private func hyperfineCommands(_ args: [String]) -> [String]? {
    var lines: [String] = []
    var index = 0
    var optionsEnded = false
    while index < args.count {
        var word = args[index]
        index += 1
        guard optionsEnded == false, word.hasPrefix("-"), word != "-" else {
            lines.append(word)
            continue
        }
        if word == "--" {
            optionsEnded = true
            continue
        }
        var attached: String?
        if word.hasPrefix("--"), let equals = word.firstIndex(of: "=") {
            attached = String(word[word.index(after: equals)...])
            word = String(word[..<equals])
        }
        // `-w3`, `-pCMD`, `-iN`.
        while word.hasPrefix("--") == false, word.count > 2 {
            let rest = String(word.dropFirst(2))
            word = String(word.prefix(2))
            guard let option = hyperfineOptions.first(where: { $0.names.contains(word) }) else { return nil }
            if option.values > 0 { attached = rest } else { word = "-" + rest }
        }
        guard let option = hyperfineOptions.first(where: { $0.names.contains(word) }) else { return nil }
        let taken = max(0, option.values - (attached == nil ? 0 : 1))
        if option.runs { lines += [attached ?? (index < args.count ? args[index] : "")] }
        index += taken
    }
    // One open quote would swallow the lines after it.
    return lines.allSatisfy(closesItsQuotes) ? lines : nil
}

private func closesItsQuotes(_ line: String) -> Bool {
    var open: Character?
    var escaped = false
    for character in line {
        if escaped {
            escaped = false
        } else if character == "\\", open != "'" {
            escaped = true
        } else if character == open {
            open = nil
        } else if open == nil, character == "'" || character == "\"" {
            open = character
        }
    }
    return open == nil && escaped == false
}

enum WrapperSkip: Equatable {
    /// The real command starts at this index (may be past the end).
    case command(at: Int)
    /// A command string run through `sh -c`.
    case shell(payload: String)
    /// The option at this index is not modelled.
    case unknown(at: Int)
}

/// Skips a wrapper's options and leading operands in `words` from `start`.
/// Redirect words are not argv (the shell removes them), so they never fill
/// an option value or operand slot. A word that may expand to several words
/// (`$X`, a backtick, a glob or brace) in an option, value or operand slot
/// is unknown: it may word-split into the command.
func skipWrapper(_ grammar: ExecWrapperGrammar, _ words: [String], from start: Int) -> WrapperSkip {
    if grammar.opaque { return .unknown(at: start - 1) }
    var index = start
    var joinsWords = if case .unless = grammar.shell { true } else { false }
    var payload: String?
    /// The next argv word at or after `index`, skipping redirects.
    func nextArg() -> Int? {
        while index < words.count, isRedirectWord(words[index]) { index += 1 }
        return index < words.count ? index : nil
    }
    /// Skips options up to the first other word; the word rv cannot read,
    /// if any.
    func skipOptions() -> Int? {
        while let at = nextArg() {
            let word = unescapeBackslashPairs(words[at])
            guard word.hasPrefix("-"), word != "-" else { break }
            let given = payloadValue(grammar, word)
            if given == nil, isUnmodelledWrapperWord(word) { return at }
            index += 1
            if word == "--" { break }
            if grammar.words.contains(word) { continue }
            if grammar.valuedWords.contains(word) {
                if nextArg() != nil { index += 1 }
                continue
            }
            if let given {
                payload = given.isEmpty ? nextArg().map { words[$0] } ?? "" : given
                if given.isEmpty, nextArg() != nil { index += 1 }
                continue
            }
            guard let values = wrapperOptionValues(grammar, word) else { return at }
            switch grammar.shell {
            case .never: break
            case .unless(let short, let long): if gives(word, short: short, long: long, grammar) { joinsWords = false }
            case .when(let short): if gives(word, short: short, long: nil, grammar) { joinsWords = true }
            }
            guard let value = nextArg() else { break }
            if values > 0 {
                if isUnmodelledWrapperWord(words[value]) { return value }
                index += 1
            } else if let last = word.last, grammar.numeric.contains(last), words[value].allSatisfy(\.isNumber) {
                index += 1
            }
        }
        return nil
    }
    if let at = skipOptions() { return .unknown(at: at) }
    var operands = grammar.operands
    if grammar.numericOperand, let at = nextArg(), isPriorityWord(unescapeBackslashPairs(words[at])) {
        operands += 1
    }
    while operands > 0, let at = nextArg() {
        if payload == nil, isUnmodelledWrapperWord(words[at]) { return .unknown(at: at) }
        index += 1
        operands -= 1
    }
    if grammar.permutes, let at = skipOptions() { return .unknown(at: at) }
    if let payload { return .shell(payload: payload) }
    if grammar.shellCommandAfterOperands, let at = nextArg() {
        let word = unescapeBackslashPairs(words[at])
        if word == "-c" || word == "--command" {
            index += 1
            return .shell(payload: nextArg().map { words[$0] } ?? "")
        }
    }
    if grammar.operands > 0, let at = nextArg(), words[at] == "--" { index += 1 }
    if joinsWords, nextArg() != nil {
        return .shell(payload: words[index...].filter { isRedirectWord($0) == false }.joined(separator: " "))
    }
    _ = nextArg()
    return .command(at: index)
}

/// Whether the option word `word` (`-tx`, `--exec`) gives this option.
private func gives(_ word: String, short: Character, long: String?, _ grammar: ExecWrapperGrammar) -> Bool {
    if word.hasPrefix("--") { return long != nil && longName(grammar, word) == long }
    return word.dropFirst().prefix { grammar.flags.contains($0) }.contains(short)
}

/// The command string `word` gives a shell (`script -qcCMD`,
/// `--command=CMD`), empty when it is the next word, nil when `word` is
/// another option.
private func payloadValue(_ grammar: ExecWrapperGrammar, _ word: String) -> String? {
    guard let option = grammar.payloadOption else { return nil }
    if word.hasPrefix("--") {
        guard longName(grammar, word) == option.long else { return nil }
        return word.firstIndex(of: "=").map { String(word[word.index(after: $0)...]) } ?? ""
    }
    let letters = word.dropFirst()
    guard let at = letters.firstIndex(of: option.short),
          letters[..<at].allSatisfy({ grammar.flags.contains($0) })
    else { return nil }
    return String(letters[letters.index(after: at)...])
}

private func isUnmodelledWrapperWord(_ word: String) -> Bool {
    word.contains(where: { "$`*?[{".contains($0) })
}

/// `chrt`'s priority as strtoimax reads it: leading blanks, a sign, digits.
private func isPriorityWord(_ word: String) -> Bool {
    var rest = Substring(word).drop(while: { $0.isWhitespace })
    if rest.first == "+" || rest.first == "-" { rest = rest.dropFirst() }
    return rest.isEmpty == false && rest.allSatisfy { $0.isASCII && $0.isNumber }
}

/// The long option `word` names. getopt_long: an exact name wins, else a
/// unique prefix; nil for an unknown or ambiguous one.
private func longName(_ grammar: ExecWrapperGrammar, _ word: String) -> String? {
    let name = String(word.dropFirst(2).prefix { $0 != "=" })
    let names = grammar.longFlags + grammar.longValued + grammar.longOptional
    let matches = names.contains(name) ? [name] : names.filter { $0.hasPrefix(name) }
    return name.isEmpty == false && matches.count == 1 ? matches.first : nil
}

/// Separate value words one option takes (0 or 1), or nil when the grammar
/// does not model it (unknown letter, unknown or ambiguous long name).
private func wrapperOptionValues(_ grammar: ExecWrapperGrammar, _ word: String) -> Int? {
    if word.hasPrefix("--") {
        if grammar.anyLong { return 0 }
        guard let name = longName(grammar, word) else { return nil }
        return grammar.longValued.contains(name) && word.contains("=") == false ? 1 : 0
    }
    let chars = Array(word.dropFirst())
    for (offset, char) in chars.enumerated() {
        if grammar.flags.contains(char) { continue }
        if grammar.optional.contains(char) { return 0 }
        if grammar.valued.contains(char) { return offset + 1 < chars.count ? 0 : 1 }
        return nil
    }
    return 0
}
