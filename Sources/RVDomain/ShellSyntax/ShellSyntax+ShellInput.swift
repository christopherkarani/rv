/// The scripts a shell reads from its standard input.
extension ShellSyntax.Pipeline {
    /// Each script a shell in this pipeline reads as its program from a
    /// heredoc or here-string: its own (`bash <<'E'`, `sudo sh -s <<< 'x'`),
    /// or the one `cat` or `tee` passes to it (`cat <<'E' | sh`). An
    /// expansion the outer shell makes first stays as written. A shell given
    /// `-c` runs that text and reads its input as data, so it has none here.
    public var shellInputs: [String] {
        var scripts: [String] = []
        var piped: [String] = []
        for command in commands {
            guard case .simple(let simple) = command else {
                piped = []
                continue
            }
            let own = simple.redirects.compactMap(\.inputText)
            let input = own.isEmpty ? piped : own
            let program = ShellSyntax.program(simple.words)
            if let program, ShellSyntax.shells.contains(program.name),
               ShellSyntax.takesCommandText(program.arguments, zsh: program.name == "zsh") == false
            {
                scripts += input
            }
            piped = program.map { ["cat", "tee"].contains($0.name) } == true ? input : []
        }
        return scripts
    }
}

extension ShellSyntax.SimpleCommand {
    /// The program it runs, looking through wrappers (`sudo`, `command`),
    /// and its arguments; nil when a dynamic word decides it.
    public var program: (name: String, arguments: ArraySlice<ShellSyntax.Word>)? { ShellSyntax.program(words) }

    /// Whether it is a shell that reads its program from its input. One
    /// given a file may still read the input as data, and counts.
    public var isShellReadingInput: Bool {
        guard let program, ShellSyntax.shells.contains(program.name) else { return false }
        return ShellSyntax.takesCommandText(program.arguments, zsh: program.name == "zsh") == false
    }
}

extension ShellSyntax.Redirect {
    /// A heredoc's body or a here-string's word as the command reads it,
    /// expansions as written.
    public var inputText: String? {
        if let heredoc { return ShellSyntax.inputText(heredoc.parts) }
        return hereStringText
    }

    /// A here-string's word as the command reads it, expansions as written.
    public var hereStringText: String? { op == .hereString ? target?.writtenText : nil }
}

extension ShellSyntax.Word {
    /// The word without its quotes, expansions as written.
    public var writtenText: String { staticText ?? ShellSyntax.inputText(ShellSyntax.flattened(parts)) }
}

extension ShellSyntax {
    fileprivate static func inputText(_ parts: [WordPart]) -> String {
        parts.map { $0.staticValue ?? renderParts([$0]) }.joined()
    }

    /// The program `words` run, looking through wrappers (`sudo`, `env`),
    /// and its arguments; nil when a dynamic word decides it.
    fileprivate static func program(_ words: [Word]) -> (name: String, arguments: ArraySlice<Word>)? {
        var words = words[...]
        // Each wrapper consumes at least its own name, so this ends.
        while let head = words.first {
            guard case .name(let found) = commandName(head, max: ParseBudget.default.maxReadings) else { return nil }
            let name = found.lowercased()
            guard let wrapper = wrappers[name] else { return (name, words.dropFirst()) }
            guard case .command(let rest) = wrapped(words.dropFirst(), by: wrapper) else { return nil }
            words = rest
        }
        return nil
    }

    /// `-c` among a shell's options (`-lc`, `-o pipefail -c`): it runs that
    /// text.
    fileprivate static func takesCommandText(_ arguments: ArraySlice<Word>, zsh: Bool) -> Bool {
        var rest = arguments
        while let text = rest.first?.staticText, text != "--", let option = ShellOptionWord(text, zsh: zsh) {
            if option.takesCommands { return true }
            rest = rest.dropFirst(1 + option.values)
        }
        return false
    }
}
