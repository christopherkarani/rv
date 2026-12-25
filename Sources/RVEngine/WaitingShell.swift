import RVDomain

/// A shell a command opens and leaves waiting for commands: `bash`,
/// `cd x && exec zsh -l`, `sudo -i`, `su - deploy`, `ssh host`, `script`,
/// `chroot /`. An agent that can type into it runs whatever it types there,
/// and no hook asks rv.
///
/// A shell the line itself gives its commands waits for nobody: one with a
/// script or `-c`, one a pipe, a file or a heredoc feeds, `ssh host ls`.
/// Other programs that take commands (`python3`, `vim`, `tmux`) are not
/// looked for.
package enum WaitingShell {
    package static func isOpened(by command: ShellCommand) -> Bool {
        var state = ScanState()
        let isFound = isOpened(by: command.rawValue, depth: 0, state: &state)
        return isFound || state.exhausted
    }

    private static func isOpened(by text: String, depth: Int, state: inout ScanState) -> Bool {
        guard depth <= OpaqueExecution.maxDepth else { return true }
        var line = Line()
        OpaqueExecution.flatten(text, into: &line, nesting: 0, state: &state)
        return line.commands.contains { command in
            command.stage == 0 && isFed(command.tokens) == false
                && waits(command.tokens, depth: depth, state: &state)
        }
    }

    /// Whether a redirect gives the command its input. The terminal itself
    /// (`bash < /dev/tty`) is what it reads without one.
    private static func isFed(_ tokens: [ShellPipeline.Token]) -> Bool {
        guard OpaqueExecution.redirectsInput(tokens) else { return false }
        guard let from = tokens.firstIndex(where: { ShellLexer.isRedirectOperator($0) && $0.lexeme == "<" }),
              let file = tokens.dropFirst(from + 1).first
        else { return true }
        return terminals.contains(file.lexeme) == false
    }

    private static let terminals: Set<String> = ["/dev/tty", "/dev/stdin", "/dev/fd/0", "/proc/self/fd/0"]

    private static func waits(_ tokens: [ShellPipeline.Token], depth: Int, state: inout ScanState) -> Bool {
        guard case .at(let start) = OpaqueExecution.commandStart(tokens) else {
            // `sudo -i`, `doas -s`: an option opens the shell.
            return startsShellOnStdin(tokens.map(\.lexeme).joined(separator: " "))
        }
        let words = OpaqueExecution.droppingRedirects(Array(tokens[(start + 1)...]))
        let texts = words.map(\.lexeme)
        if texts.contains("--help") || texts.contains("--version") { return false }
        switch commandName(tokens[start].lexeme) {
        case "eval":
            return isOpened(by: texts.joined(separator: " "), depth: depth + 1, state: &state)
        case "su":
            return texts.contains { $0.hasPrefix("-c") || $0.hasPrefix("--c") || $0.hasPrefix("--session-c") } == false
        case "ssh":
            return opensRemoteShell(texts, depth: depth, state: &state)
        case "source", ".":
            return texts.first.map(isTyped) == true
        case "script":
            return opensRecordedShell(words, depth: depth, state: &state)
        case "newgrp":
            return true
        case let name where runners.contains(name):
            return opensThrough(name, words, depth: depth, state: &state)
        case let name where OpaqueExecution.shells.contains(name) || ["$shell", "${shell}"].contains(name):
            switch OpaqueExecution.shellProgram(withoutStartupFile(words), shell: name) {
            case .text(let payload):
                return payload.map { isOpened(by: $0.lexeme, depth: depth + 1, state: &state) } ?? false
            case .file(let script):
                return isTyped(script.lexeme)
            case .stdin:
                return true
            }
        default:
            return false
        }
    }

    /// A script that is what someone types: the terminal, or a `cat` that
    /// reads it (`bash <(cat)`).
    private static func isTyped(_ script: String) -> Bool {
        if script == "-" || terminals.contains(script) { return true }
        guard script.hasPrefix("<("), script.hasSuffix(")") else { return false }
        let words = script.dropFirst(2).dropLast().split(separator: " ").map(String.init)
        return words.first == "cat" && words.dropFirst().allSatisfy { $0 == "-" || terminals.contains($0) }
    }

    /// Programs that run the one named after them where it can be typed
    /// into. rv does not read their options: any word may be that program.
    private static let runners: Set<String> = [
        "rlwrap", "unbuffer", "busybox", "toybox", "chroot", "unshare", "nsenter", "setpriv", "runuser", "fakeroot",
        "firejail", "proxychains", "proxychains4", "torsocks", "setarch", "linux32", "linux64", "systemd-run",
        "dbus-run-session", "caffeinate", "faketime", "pkexec",
    ]

    /// Those that open your shell when no program is named.
    private static let shellOpeners: Set<String> = [
        "chroot", "unshare", "nsenter", "fakeroot", "firejail", "setarch", "linux32", "linux64", "dbus-run-session",
    ]

    private static func opensThrough(
        _ name: String, _ words: [ShellPipeline.Token], depth: Int, state: inout ScanState
    ) -> Bool {
        guard depth < OpaqueExecution.maxDepth else { return true }
        let programs = words.indices.dropFirst(name == "chroot" ? 1 : 0).filter { words[$0].lexeme.hasPrefix("-") == false }
        if programs.isEmpty { return shellOpeners.contains(name) && words.isEmpty == false }
        // The first word that is a shell: what stands before it is an
        // option's value (`runuser -u deploy bash`).
        guard let shell = programs.first(where: { isShell(words[$0].lexeme) }) else { return false }
        return waits(Array(words[shell...]), depth: depth + 1, state: &state)
    }

    private static func isShell(_ word: String) -> Bool {
        let name = commandName(word)
        return OpaqueExecution.shells.contains(name) || ["$shell", "${shell}"].contains(name)
    }

    /// `script`, `script -q out.txt`: your shell, recorded. With `-c 'ls'`
    /// (Linux), or a program after the file (macOS), that one.
    private static func opensRecordedShell(
        _ words: [ShellPipeline.Token], depth: Int, state: inout ScanState
    ) -> Bool {
        let texts = words.map(\.lexeme)
        if let option = texts.firstIndex(where: { $0 == "--command" || ($0.hasPrefix("-") && $0.hasPrefix("--") == false && $0.hasSuffix("c")) }) {
            return texts.dropFirst(option + 1).first.map { isOpened(by: $0, depth: depth + 1, state: &state) } ?? true
        }
        if texts.contains(where: { $0.hasPrefix("--command=") }) || texts.first == "-p" { return false }
        guard let file = texts.firstIndex(where: { $0.hasPrefix("-") == false }), file + 1 < words.count else { return true }
        return waits(Array(words[(file + 1)...]), depth: depth + 1, state: &state)
    }

    /// `bash --rcfile FILE`: the file is no script, more commands follow it.
    private static func withoutStartupFile(_ words: [ShellPipeline.Token]) -> [ShellPipeline.Token] {
        guard let option = words.firstIndex(where: { ["--rcfile", "--init-file"].contains($0.lexeme) }) else { return words }
        return Array(words[..<option] + words[option...].dropFirst(2))
    }

    /// `ssh -p 2222 deploy@host`, with no command after the host, or with
    /// one that opens a shell there (`ssh -t host bash -l`). `-N`, `-f` and
    /// the like open no shell, and `ssh -T git@host` only asks a git host
    /// who you are.
    private static func opensRemoteShell(_ words: [String], depth: Int, state: inout ScanState) -> Bool {
        var rest = words[...]
        while let option = rest.first, option.hasPrefix("-"), option.count > 1 {
            rest = rest.dropFirst()
            let letters = option.dropFirst()
            let flags = letters.prefix { valued.contains($0) == false }
            if flags.contains(where: "NTGVfn".contains) || letters.dropFirst(flags.count).first.map("WOQ".contains) == true {
                return false
            }
            // `-p 2222`; `-p2222` holds its value.
            if flags.count == letters.count - 1 { rest = rest.dropFirst() }
        }
        guard let host = rest.first else { return false }
        let command = rest.dropFirst()
        guard command.isEmpty else {
            return isOpened(by: command.joined(separator: " "), depth: depth + 1, state: &state)
        }
        return host.hasPrefix("git@") == false
    }

    /// The options of `ssh` that take a value.
    private static let valued: Set<Character> = [
        "B", "b", "c", "D", "E", "e", "F", "I", "i", "J", "L", "l", "m", "O", "o", "P", "p", "Q", "R", "S", "W", "w",
    ]
}
