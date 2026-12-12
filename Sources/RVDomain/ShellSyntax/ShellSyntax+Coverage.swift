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
            guard let head = command.words.first else { return }
            switch commandName(head, max: budget.maxReadings) {
            case .dynamic:
                sites.append(Unresolved(.dynamicHead, head.span))
            case .overflow:
                sites.append(Unresolved(.dialectSplit, head.span))
            case .name(let name):
                sites += payloadSites(name, arguments: Array(command.words.dropFirst()))
            }
        }
        return sites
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

    /// `bash -c "$X"`, `eval "$X"`, `git $X`: the word that names what
    /// runs is dynamic.
    static func payloadSites(_ name: String, arguments: [Word]) -> [Unresolved] {
        if shells.contains(name) {
            var expectsPayload = false
            var skipValue = false
            for word in arguments {
                if skipValue {
                    skipValue = false
                    continue
                }
                guard let text = word.staticText else {
                    // A dynamic option could be `-c`, a dynamic payload is code.
                    return [Unresolved(.dynamicShellPayload, word.span)]
                }
                if expectsPayload || text == "--" || (text.hasPrefix("-") == false && text.hasPrefix("+") == false) {
                    return []
                }
                if text == "-o" || text == "+o" || text == "-O" || text == "+O" {
                    skipValue = true
                } else if text.hasPrefix("--") == false, text.dropFirst().contains("c") {
                    expectsPayload = true
                }
            }
            return []
        }
        if name == "eval" {
            return arguments.first(where: \.isDynamic).map { [Unresolved(.dynamicShellPayload, $0.span)] } ?? []
        }
        if name == "git" {
            var index = 0
            while index < arguments.count {
                guard let text = arguments[index].staticText else {
                    return [Unresolved(.dynamicSubcommand("git"), arguments[index].span)]
                }
                if gitValueOptions.contains(text) {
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
}
