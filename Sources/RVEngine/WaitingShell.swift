import RVDomain

/// A shell a command opens and leaves waiting for commands: `bash`,
/// `cd x && exec zsh -l`, `sudo -i`, `su - deploy`, `ssh host`. An agent
/// that can type into it runs whatever it types there, and no hook asks rv.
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
            command.stage == 0 && OpaqueExecution.redirectsInput(command.tokens) == false
                && waits(command.tokens, depth: depth, state: &state)
        }
    }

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
            return opensRemoteShell(texts)
        case let name where OpaqueExecution.shells.contains(name) || ["$shell", "${shell}"].contains(name):
            switch OpaqueExecution.shellProgram(withoutStartupFile(words)) {
            case .text(let payload):
                return payload.map { isOpened(by: $0.lexeme, depth: depth + 1, state: &state) } ?? false
            case .file(let script):
                return ["-", "/dev/stdin"].contains(script.lexeme)
            case .stdin:
                return true
            }
        default:
            return false
        }
    }

    /// `bash --rcfile FILE`: the file is no script, more commands follow it.
    private static func withoutStartupFile(_ words: [ShellPipeline.Token]) -> [ShellPipeline.Token] {
        guard let option = words.firstIndex(where: { ["--rcfile", "--init-file"].contains($0.lexeme) }) else { return words }
        return Array(words[..<option] + words[option...].dropFirst(2))
    }

    /// `ssh -p 2222 deploy@host`, with no command after the host. `-N`,
    /// `-f` and the like open no shell, and `ssh -T git@host` only asks a
    /// git host who you are.
    private static func opensRemoteShell(_ words: [String]) -> Bool {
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
        return rest.count == 1 && host.hasPrefix("git@") == false
    }

    /// The options of `ssh` that take a value.
    private static let valued: Set<Character> = [
        "B", "b", "c", "D", "E", "e", "F", "I", "i", "J", "L", "l", "m", "O", "o", "P", "p", "Q", "R", "S", "W", "w",
    ]
}
