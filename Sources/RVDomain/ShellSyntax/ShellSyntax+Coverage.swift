/// Which commands the parse cannot name: the sites `Coverage.partial`
/// lists besides syntax and limit sites. A dynamic argument is never a
/// site; only a word that decides what runs is.
extension ShellSyntax {
    static let shells: Set<String> = ["bash", "sh", "zsh", "dash", "ksh", "mksh", "ash", "yash"]

    /// Git options that take the next word as their value.
    static let gitValueOptions: Set<String> = [
        "-C", "-c", "--git-dir", "--work-tree", "--namespace", "--exec-path", "--super-prefix", "--config-env",
        "--list-cmds",
    ]

    static func unresolvedSites(in script: Script, budget: ParseBudget) -> [Unresolved] {
        var sites: [Unresolved] = []
        visit(script) { command in
            sites += commandSites(command.words, max: budget.maxReadings)
        }
        return sites
    }

    /// The site for the first word that decides what runs, looking through
    /// wrappers (`sudo`, `env`, `exec`, …) to the command they start.
    static func commandSites(_ words: [Word], max: Int) -> [Unresolved] {
        var words = words[...]
        // Each wrapper consumes at least its own name, so this ends.
        while let head = words.first {
            let name: String
            switch commandName(head, max: max) {
            case .dynamic:
                return [Unresolved(.dynamicHead, head.span)]
            case .overflow:
                return [Unresolved(.dialectSplit, head.span)]
            case .name(let found):
                name = found
            }
            let arguments = words.dropFirst()
            guard let wrapper = wrappers[name] else {
                return payloadSites(name, arguments: Array(arguments))
            }
            switch wrapped(arguments, by: wrapper) {
            case .command(let rest):
                words = rest
            case .dynamic(let word):
                return [Unresolved(.dynamicHead, word.span)]
            case .none:
                return []
            }
        }
        return []
    }

    /// How a wrapper reads its arguments before the command it runs.
    struct Wrapper {
        /// Options that take the next word as their value.
        var valueOptions: Set<String> = []
        /// Options after which no command runs (`command -v`).
        var queries: Set<String> = []
        /// `NAME=value` words before the command (`env`).
        var assignments = false
        /// Plain operands before the command (`timeout 5 cmd`).
        var leadingOperands = 0
    }

    static let wrappers: [String: Wrapper] = [
        "exec": Wrapper(valueOptions: ["-a"]),
        "command": Wrapper(queries: ["-v", "-V"]),
        "builtin": Wrapper(),
        "nohup": Wrapper(),
        "time": Wrapper(valueOptions: ["-f", "-o", "--format", "--output"]),
        "nice": Wrapper(valueOptions: ["-n", "--adjustment"]),
        "env": Wrapper(valueOptions: ["-u", "--unset", "-C", "--chdir"], assignments: true),
        "sudo": Wrapper(
            valueOptions: ["-u", "--user", "-g", "--group", "-C", "--close-from", "-D", "--chdir", "-h", "--host",
                           "-p", "--prompt", "-r", "--role", "-t", "--type", "-U", "--other-user", "-T",
                           "--command-timeout"],
            queries: ["-l", "--list", "-v", "--validate", "-k", "-K", "--reset-timestamp", "--remove-timestamp"],
            assignments: true),
        "doas": Wrapper(valueOptions: ["-u", "-C"]),
        "timeout": Wrapper(valueOptions: ["-s", "--signal", "-k", "--kill-after"], leadingOperands: 1),
        "xargs": Wrapper(valueOptions: ["-I", "-L", "-n", "-P", "-s", "-d", "-E", "-a", "--arg-file", "--delimiter",
                                        "--max-args", "--max-procs", "--max-lines", "--replace"]),
        "stdbuf": Wrapper(valueOptions: ["-i", "-o", "-e"]),
        "setsid": Wrapper(),
        "ionice": Wrapper(valueOptions: ["-c", "-n", "-p", "-P", "-u"]),
    ]

    enum Wrapped {
        case command(ArraySlice<Word>)
        case dynamic(Word)
        case none
    }

    /// The words from the command a wrapper runs, a dynamic word that could
    /// be an option or that command, or none when no command runs.
    static func wrapped(_ arguments: ArraySlice<Word>, by wrapper: Wrapper) -> Wrapped {
        var rest = arguments
        var operands = wrapper.leadingOperands
        var optionsDone = false
        while let word = rest.first {
            guard let text = word.staticText else { return .dynamic(word) }
            if optionsDone == false, text == "--" {
                optionsDone = true
                rest = rest.dropFirst()
                continue
            }
            if optionsDone == false, text.count > 1, text.hasPrefix("-") {
                if wrapper.queries.contains(text) { return .none }
                rest = rest.dropFirst(wrapper.valueOptions.contains(text) ? 2 : 1)
                continue
            }
            if wrapper.assignments, isAssignmentWord(text) {
                rest = rest.dropFirst()
                continue
            }
            if operands > 0 {
                operands -= 1
                rest = rest.dropFirst()
                continue
            }
            return .command(rest)
        }
        return .none
    }

    /// `NAME=value` with a valid name: an environment setting, not a command.
    static func isAssignmentWord(_ text: String) -> Bool {
        guard let equals = text.firstIndex(of: "="), equals != text.startIndex else { return false }
        return text[..<equals].allSatisfy { $0 == "_" || ($0.isASCII && ($0.isLetter || $0.isNumber)) }
            && text.first?.isNumber == false
    }

    enum CommandName: Equatable {
        case name(String)
        case dynamic
        case overflow
    }

    /// The basename of the program a command's first word runs.
    static func commandName(_ head: Word, max: Int) -> CommandName {
        if head.isDynamic == false {
            guard let readings = head.readings(.bash, max: max) else { return .overflow }
            guard let first = readings.first else { return .dynamic }
            return .name(basename(first))
        }
        return staticBasename(head.parts).map(CommandName.name) ?? .dynamic
    }

    static func basename(_ path: String) -> String {
        guard let slash = path.lastIndex(of: "/") else { return path }
        return String(path[path.index(after: slash)...])
    }

    /// `$HOME/bin/tool`, `~/x/git`, `"$DIR"/rm`: the text after the last
    /// slash, when everything after it is static.
    static func staticBasename(_ parts: [WordPart]) -> String? {
        var tail = ""
        for part in flattened(parts).reversed() {
            guard let value = part.staticValue else { return nil }
            if let slash = value.lastIndex(of: "/") {
                let name = String(value[value.index(after: slash)...]) + tail
                return name.isEmpty ? nil : name
            }
            tail = value + tail
        }
        return nil
    }

    static func flattened(_ parts: [WordPart]) -> [WordPart] {
        parts.flatMap { part -> [WordPart] in
            if case .doubleQuoted(let inner) = part { return flattened(inner) }
            return [part]
        }
    }

    /// `bash -c "$X"`, `eval "$X"`, `. "$X"`, `git $X`: the word that
    /// names what runs is dynamic.
    static func payloadSites(_ name: String, arguments: [Word]) -> [Unresolved] {
        if shells.contains(name) {
            return shellPayloadSites(arguments)
        }
        if name == "eval" || name == "." || name == "source" {
            return arguments.first(where: \.isDynamic).map { [Unresolved(.dynamicShellPayload, $0.span)] } ?? []
        }
        if name == "git" {
            var index = 0
            while index < arguments.count {
                guard let text = arguments[index].staticText else {
                    return [Unresolved(.dynamicSubcommand("git"), arguments[index].span)]
                }
                if gitValueOptions.contains(text) {
                    // A config value can name a program (`core.pager`,
                    // `core.sshCommand`), and so can an exec path.
                    if gitProgramOptions.contains(text), index + 1 < arguments.count, arguments[index + 1].isDynamic {
                        return [Unresolved(.dynamicSubcommand("git"), arguments[index + 1].span)]
                    }
                    index += 2
                } else if text.hasPrefix("-") {
                    index += 1
                } else {
                    return []
                }
            }
        }
        return []
    }

    /// Git value options whose value can choose a program to run.
    static let gitProgramOptions: Set<String> = ["-c", "--config-env", "--exec-path"]

    /// Shell options that take the next word as their value.
    static let shellValueOptions: Set<String> = ["--rcfile", "--init-file"]

    /// Up to the first operand, every word is an option or its value; with
    /// `-c` anywhere among them, the first operand is the script text.
    static func shellPayloadSites(_ arguments: [Word]) -> [Unresolved] {
        var skipValues = 0
        var optionsDone = false
        for word in arguments {
            if skipValues > 0 {
                skipValues -= 1
                continue
            }
            guard let text = word.staticText else {
                // A dynamic option could be `-c`, a dynamic operand is code
                // or the script to run.
                return [Unresolved(.dynamicShellPayload, word.span)]
            }
            if optionsDone == false, text == "--" || text == "-" {
                optionsDone = true
                continue
            }
            if optionsDone == false, text.count > 1, text.hasPrefix("-") || text.hasPrefix("+") {
                if shellValueOptions.contains(text) {
                    skipValues = 1
                } else if text.hasPrefix("--") == false {
                    // `-eo pipefail`: each `o`/`O` in a cluster takes a value.
                    skipValues = text.dropFirst().filter { $0 == "o" || $0 == "O" }.count
                }
                continue
            }
            // The first operand: the `-c` text or a script name, both static.
            return []
        }
        return []
    }
}
