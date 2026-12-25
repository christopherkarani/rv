import RVDomain

func parseChmod(_ argv: Argv) -> ParsedFilesystemCommand? {
    let (flags, rest) = ShellPipeline.splitFlagTerminator(argv, values: chmodFlagValues)
    var recursive = false
    var mode: String?
    var modeExcused = false
    var unreadable = false
    var notMode: [String] = []
    var paths: [String] = []
    for event in flags {
        switch event {
        case .positional(let word):
            if mode == nil, modeExcused == false {
                if isChmodMode(word) { mode = word } else { notMode.append(word) }
            } else {
                paths.append(word)
            }
        case .loneDash:
            paths.append("-")
        case .dangling:
            return nil
        case .long(let name, _) where onlyPrintsHelp(name, after: paths):
            return nil
        case .long(let name, _) where name == "preserve-root":
            continue
        case .long(let name, nil) where name == "recursive":
            recursive = true
        case .long(let name, _) where name == "reference":
            // `--reference` replaces the mode operand (the tool errors when
            // both are given, which only false-positives here).
            modeExcused = true
        case .long(let name, _) where name == "from":
            continue
        case .long(let name, nil) where chmodSkipLong.contains("--" + name):
            continue
        // `chmod -w x`, `chmod -x,g+w x`: a mode that takes a right away.
        case .shorts(let letters, nil) where mode == nil && isRightsMode(String(letters)):
            mode = "-" + String(letters)
        case .shortEquals(let name, let value) where mode == nil && isRightsMode(name):
            mode = "-" + name + "=" + value
        case .shorts(let letters, _) where letters.allSatisfy(chmodShorts.contains):
            if letters.contains("R") {
                recursive = true
            }
            if letters.contains(where: chmodACLShorts.contains) {
                // These change the ACL, not the mode; `-a` takes the ACE.
                modeExcused = true
            }
        default:
            unreadable = true
        }
    }
    for word in rest {
        if mode == nil, modeExcused == false {
            if isChmodMode(word) { mode = word } else { notMode.append(word) }
        } else {
            paths.append(word)
        }
    }
    if unreadable {
        // An option rv does not know may have taken the mode for its value.
        let named = paths + notMode
        return named.isEmpty ? nil : unreadableChange(of: named)
    }
    guard notMode.isEmpty, paths.isEmpty == false, mode != nil || modeExcused else { return nil }
    return ParsedFilesystemCommand(
        operation: .chmod,
        paths: paths,
        recursive: recursive,
        force: false,
        mode: mode
    )
}

func parseChmod(_ args: [String]) -> ParsedFilesystemCommand? {
    parseChmod(Argv(program: "chmod", args: args))
}

private let chmodSkipLong: Set<String> = [
    "--silent", "--quiet", "--verbose", "--changes", "--no-dereference",
    "--dereference", "--no-preserve-root",
]

// `-H`/`-L`/`-P` are macOS-valid (symlink traversal with `-R`); `-a`
// takes an ACE value on macOS. `-c` is GNU-only (accepted: the tool
// errors elsewhere, so accepting it only false-positives).
private let chmodShorts: Set<Character> = ["R", "f", "v", "c", "h", "H", "L", "P", "a", "E", "C", "N", "i", "I"]

/// macOS: the options that edit the ACL and take no mode.
private let chmodACLShorts: Set<Character> = ["a", "E", "C", "N", "i", "I"]

/// `w`, `x,g+w`: what follows the dash of a mode that begins with one.
private func isRightsMode(_ text: String) -> Bool {
    guard let first = text.first, "rwxXst".contains(first) else { return false }
    return text.allSatisfy { "rwxXstugoa,+-".contains($0) }
}

private let chmodFlagValues = FlagValueSpec(
    valueShorts: ["a"],
    valueLongs: ["reference", "from"],
    knownLongs: [
        "recursive", "silent", "quiet", "verbose", "changes",
        "no-dereference", "dereference", "preserve-root", "no-preserve-root",
        "help", "version",
    ]
)

func isChmodMode(_ token: String) -> Bool {
    // Octal up to `7777`, in however many digits: `0` is `000`.
    if token.allSatisfy(\.isNumber), let bits = Int(token, radix: 8) { return bits <= 0o7777 }
    return token.contains(where: { $0 == "+" || $0 == "-" || $0 == "=" })
}

func parseTouch(_ argv: Argv) -> ParsedFilesystemCommand? {
    let (flags, rest) = ShellPipeline.splitFlagTerminator(argv, values: touchFlagValues)
    var paths: [String] = []
    for event in flags {
        switch event {
        case .positional(let word):
            paths.append(word)
        case .long(let name, _) where name == "date" || name == "time" || name == "reference":
            continue
        case .long(let name, nil) where touchSkipLong.contains("--" + name):
            continue
        case .shorts(let letters, _) where letters.allSatisfy(touchShorts.contains):
            continue
        default:
            return nil
        }
    }
    paths += rest
    guard paths.isEmpty == false else { return nil }
    return ParsedFilesystemCommand(
        operation: .create,
        paths: paths,
        recursive: false,
        force: false,
        mode: nil
    )
}

func parseTouch(_ args: [String]) -> ParsedFilesystemCommand? {
    parseTouch(Argv(program: "touch", args: args))
}

// `-r` (reference file) and `-A` (adjustment) take values on macOS;
// `-d` is GNU-only (accepted: the tool errors elsewhere, so accepting
// it only false-positives).
private let touchFlagValues = FlagValueSpec(
    valueShorts: ["t", "d", "r", "A"],
    valueLongs: ["date", "time", "reference"],
    knownLongs: ["no-create", "no-dereference"]
)

private let touchSkipLong: Set<String> = [
    "--no-create", "--no-dereference", "--help", "--version",
]

private let touchShorts: Set<Character> = ["a", "c", "f", "h", "m", "t", "d", "r", "A"]

func parseMkdir(_ argv: Argv) -> ParsedFilesystemCommand? {
    let (flags, rest) = ShellPipeline.splitFlagTerminator(argv, values: mkdirFlagValues)
    var paths: [String] = []
    for event in flags {
        switch event {
        case .positional(let word):
            paths.append(word)
        case .long(let name, _) where name == "mode" || name == "context":
            continue
        case .long(let name, nil) where mkdirSkipLong.contains("--" + name):
            continue
        case .shorts(let letters, _) where letters.allSatisfy(mkdirShorts.contains):
            continue
        default:
            return nil
        }
    }
    paths += rest
    guard paths.isEmpty == false else { return nil }
    return ParsedFilesystemCommand(
        operation: .create,
        paths: paths,
        recursive: false,
        force: false,
        mode: nil
    )
}

func parseMkdir(_ args: [String]) -> ParsedFilesystemCommand? {
    parseMkdir(Argv(program: "mkdir", args: args))
}

private let mkdirFlagValues = FlagValueSpec(
    valueShorts: ["m"],
    valueLongs: ["mode"],
    knownLongs: ["parents", "verbose", "context"]
)

private let mkdirSkipLong: Set<String> = [
    "--parents", "--verbose", "--help", "--version", "--context",
]

// `-Z`/`--context` are GNU-only (accepted: the tool errors on macOS,
// so accepting them only false-positives).
private let mkdirShorts: Set<Character> = ["p", "v", "m", "Z"]

func parseCat(_ argv: Argv) -> ParsedFilesystemCommand? {
    let (flags, rest) = ShellPipeline.splitFlagTerminator(argv)
    var paths: [String] = []
    for event in flags {
        switch event {
        case .positional(let word):
            paths.append(word)
        case .long(let name, nil) where catSkipLong.contains("--" + name):
            continue
        case .shorts(let letters, _) where letters.allSatisfy(catShorts.contains):
            continue
        default:
            return nil
        }
    }
    paths += rest
    guard paths.isEmpty == false else { return nil }
    return ParsedFilesystemCommand(
        operation: .read,
        paths: paths,
        recursive: false,
        force: false,
        mode: nil
    )
}

func parseCat(_ args: [String]) -> ParsedFilesystemCommand? {
    parseCat(Argv(program: "cat", args: args))
}

private let catSkipLong: Set<String> = [
    "--show-all", "--number-nonblank", "--show-ends", "--number",
    "--squeeze-blank", "--show-tabs", "--show-nonprinting", "--help", "--version",
]

private let catShorts: Set<Character> = ["A", "b", "E", "e", "n", "s", "T", "t", "u", "v"]

func parseRedirectOnly(_ argv: Argv) -> ParsedFilesystemCommand? {
    guard let targets = redirectTargets(argv.fullCommand), targets.isEmpty == false else {
        return nil
    }
    return ParsedFilesystemCommand(
        operation: .overwrite,
        paths: targets,
        recursive: false,
        force: false,
        mode: nil
    )
}

func parseRedirectOnly(_ tokens: [String]) -> ParsedFilesystemCommand? {
    guard let first = tokens.first else { return nil }
    return parseRedirectOnly(Argv(program: first, args: Array(tokens.dropFirst())))
}

/// The caller's-terminal targets (`isCallerTerminal`) of the output
/// redirects in `tokens`, which the write parse drops as sinks. The commit
/// check still counts marker lines sent there (`SecretsScanGuard`).
func callerTerminalRedirectTargets(_ tokens: [String]) -> [String] {
    (redirectTargets(tokens, keepingTerminals: true) ?? []).filter(isCallerTerminal)
}

private func redirectTargets(_ tokens: [String], keepingTerminals: Bool = false) -> [String]? {
    func drops(_ dest: String) -> Bool { keepingTerminals ? dest == "/dev/null" : isDiscardSink(dest) }
    var targets: [String] = []
    var skipNext = false
    for index in tokens.indices {
        if skipNext {
            skipNext = false
            continue
        }
        let token = tokens[index]
        if isFdDup(token) {
            continue
        }
        if isRedirectOperator(token) {
            guard index + 1 < tokens.count else { return nil }
            skipNext = true
            let dest = tokens[index + 1]
            if dest.hasPrefix("&") {
                continue
            }
            // `>& 2` / `>& -` (and `N>&` forms) duplicate/close a
            // descriptor; only `>&file` names a destination (mirrors
            // RedirectOperatorLexer.attachedTarget). `&>` and `>` always
            // name files, even numeric ones, so the skip applies to `>&` only.
            if token.hasSuffix(">&"),
                dest == "-" || (dest.isEmpty == false && dest.allSatisfy(\.isNumber))
            {
                continue
            }
            if drops(dest) { continue }
            targets.append(dest)
            continue
        }
        if let attached = RedirectOperatorLexer.attachedTarget(token), drops(attached) == false {
            targets.append(attached)
        }
    }
    return targets
}

/// `/dev/null` as an output target discards the bytes: nothing is created,
/// truncated or changed, so it is no write. Without this every
/// `cmd 2>/dev/null` and `cmd >/dev/null 2>&1` (agents use them constantly)
/// denied as a write outside the repository. Exact spelling only: any
/// other device, or a path that merely resolves there, is still a target.
/// The caller's own terminal counts too (pack fix 5, Chris 21 Dec 2026):
/// `make 2>&1 > /dev/tty` only shows the output (`isCallerTerminal`).
func isDiscardSink(_ dest: String) -> Bool {
    dest == "/dev/null" || isCallerTerminal(dest)
}

/// `/dev/tty`, a macOS terminal (`/dev/ttys014`) or a Linux
/// pseudo-terminal (`/dev/pts/3`), spelled exactly. A disk (`/dev/sda`,
/// `/dev/disk0`), a serial line (`/dev/ttyS0`) or any other device is not.
func isCallerTerminal(_ dest: String) -> Bool {
    if dest == "/dev/tty" { return true }
    for prefix in ["/dev/ttys", "/dev/pts/"] where dest.hasPrefix(prefix) {
        let number = dest.dropFirst(prefix.count)
        return number.isEmpty == false && number.allSatisfy { $0.isASCII && $0.isNumber }
    }
    return false
}

func isFdDup(_ token: String) -> Bool {
    RedirectOperatorLexer.isFdDup(token)
}

func isRedirectOperator(_ token: String) -> Bool {
    // `<&` is excluded: input-dups never name a destination (caller policy
    // over the lexer — only output operators read true here).
    RedirectOperatorLexer.classify(token) == .output
}
