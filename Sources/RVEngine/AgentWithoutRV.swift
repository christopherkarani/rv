/// An agent started so that rv never sees what it runs: Claude Code told to
/// skip its hooks, Codex with its hooks off, or either one pointed at other
/// settings than those rv's hook is in. Every way listed for those two was
/// tried on the real program (Claude Code 2.1.357, Codex 0.180.0,
/// 23 Dec 2026); Pi's and OpenCode's are from their own `--help`.
///
/// Read from the commands the line launches (launchers, `sh -c`, `xargs`,
/// `find -exec`, `npx`), so a prompt that only talks about a flag names
/// nothing. A settings file rv cannot read counts as leaving rv out.
package enum AgentWithoutRV {
    /// What in `command` leaves rv out of an agent it starts, as the agent
    /// spells it (`--bare`, `CODEX_HOME`). Nil: every agent it starts still
    /// asks rv. `payloads` are the shell bodies in it (`sh -c '…'`), and
    /// `read` gives the text of a settings file it names.
    package static func cause(
        in command: String, payloads: [String], home: String?, read: @escaping (String) -> String?
    ) -> String? {
        let plain = SecretsScanGuard.plainText(command)
        guard agents.contains(where: { plain.contains($0.program) }) else { return nil }
        let line = LaunchLine(command: command, home: home, read: read)
        let exported = ([command] + payloads).flatMap(exportedAssignments)
        // `alias c=claude; c --bare`
        let texts = [command] + [expandAliases(command).expansion].compactMap(\.self)
        let launched = texts.flatMap { followingXargs(followingFindExec(launchedCommandHeads($0))) }
        for launch in launched + launched.flatMap(handedOn) {
            guard let (agent, arguments) = agentLaunch(launch.guardArgv),
                  arguments.first.map(unescapeBackslashPairs).map(agent.quiet.contains) != true
            else { continue }
            if let cause = agent.optionWithoutRV(arguments, on: line)
                ?? agent.variableWithoutRV(exported + launch.assignments, home: home) { return cause }
        }
        return nil
    }

    /// The agent a launched command starts and the words it gets, also
    /// through a package runner (`npx -y @openai/codex exec …`).
    private static func agentLaunch(_ argv: [String]) -> (GuardedAgent, [String])? {
        let words = argv.map(unescapeBackslashPairs)
        guard let program = words.first else { return nil }
        if let agent = agents.first(where: { $0.program == program }) { return (agent, Array(argv.dropFirst())) }
        guard packageRunners.contains(program) || packageRunners.contains(words.prefix(2).joined(separator: " "))
        else { return nil }
        for (index, word) in words.enumerated() {
            guard let agent = agents.first(where: { [$0.package, $0.program].contains(word) || word.hasPrefix($0.package + "@") })
            else { continue }
            return (agent, Array(argv[(index + 1)...]))
        }
        return nil
    }

    /// What a terminal or a runner is handed to start, as one word or as
    /// the rest of its own: `tmux new -d 'claude --bare'`,
    /// `parallel claude --bare -p ::: a b`.
    private static func handedOn(_ launch: LaunchedCommand) -> [LaunchedCommand] {
        let words = launch.guardArgv
        guard let runner = words.first.map(commandName), runners.contains(runner) else { return [] }
        return words.indices.dropFirst().flatMap { index -> [LaunchedCommand] in
            if words[index].contains(where: \.isWhitespace) { return launchedCommandHeads(words[index]) }
            let program = commandName(words[index])
            guard agents.contains(where: { $0.program == program }) || packageRunners.contains(program) else { return [] }
            return launchedCommandHeads(argv: Array(words[index...]), depth: 1)
        }
    }

    private static let runners: Set<String> = [
        "tmux", "screen", "zellij", "dtach", "abduco", "parallel", "script", "watch", "entr", "watchexec", "su", "runuser",
        "expect", "at", "systemd-run",
    ]

    private static let packageRunners: Set<String> = [
        "npx", "bunx", "pnpx", "npm exec", "npm x", "pnpm dlx", "pnpm exec", "yarn dlx", "bun x",
    ]

    /// `NAME=value` words the shell hands to the commands after them: those
    /// `export` names, and a statement of nothing else.
    private static func exportedAssignments(_ text: String) -> [String] {
        splitSegments(text).flatMap { segment -> [String] in
            let words = ShellPipeline.tokenize(segment).filter { $0.isNewline == false }.map(\.lexeme)
            let exports = words.first.map(["export", "declare", "typeset", "readonly", "local"].contains) ?? false
            return exports || words.allSatisfy(isAssignmentWord)
                ? words.filter(isAssignmentWord).map(withoutAppend) : []
        }
    }
}

/// Whether `text` holds a part only the shell can fill in.
private func isDynamic(_ text: some StringProtocol) -> Bool {
    text.contains("$") || text.contains("`")
}

/// The command line an agent is started on, for the files it names.
private struct LaunchLine {
    let command: String
    let home: String?
    let read: (String) -> String?

    /// The text of the file `path` names, which the line itself spells
    /// `mentions` times. Nil when rv cannot tell what the agent will read
    /// there: no such file, a path the shell fills in or a `cd` moves, or a
    /// file the line names once more (it may write it first).
    func text(at path: String, mentions: Int) -> String? {
        let path = homeSpelled(path, home: home)
        guard isDynamic(path) == false, let name = path.split(separator: "/").last,
              command.ranges(of: name).count <= mentions
        else { return nil }
        if path.hasPrefix("/") == false, splitSegments(command).contains(where: { $0.hasPrefix("cd ") }) { return nil }
        return read(path)
    }
}

/// `~/x`, `$HOME/x` and `${HOME}/x` with the home folder written out.
private func homeSpelled(_ path: String, home: String?) -> String {
    guard let home, let alias = ["~", "$HOME", "${HOME}"].first(where: { path == $0 || path.hasPrefix($0 + "/") })
    else { return path }
    return home + path.dropFirst(alias.count)
}

/// One agent rv guards, and what starts it without rv.
private struct GuardedAgent {
    /// What an option's value has to say for rv to be left out.
    enum Meaning {
        /// The option alone is enough.
        case always
        /// A list of settings levels without the user's, where rv's hook is.
        case settingsLevels
        /// Settings as JSON, or a file of them, that turn hooks off or set
        /// one of the agent's own variables.
        case settings
        /// The name of a feature to switch off.
        case featureOff
        /// A `key=value` that turns the hooks feature off.
        case override
        /// The name of a file of overrides in the agent's own folder.
        case profile
    }

    let program: String
    /// Its npm package.
    let package: String
    let options: [String: Meaning]
    /// Variables that skip its hooks when they are on.
    var switches: Set<String> = []
    /// Variables that move the folder its settings are in, and the one
    /// rv's hook is in, below home.
    let folders: [String: String]
    /// First words that start no agent.
    let quiet: Set<String>

    func optionWithoutRV(_ arguments: [String], on line: LaunchLine) -> String? {
        for (index, word) in arguments.enumerated() {
            let next = arguments.dropFirst(index + 1).first
            for (name, meaning) in options {
                guard let value = value(of: name, in: word, next: next)
                    ?? value(of: name, in: unescapeBackslashPairs(word), next: next)
                else { continue }
                if leavesRVOut(value, meaning, on: line) { return name }
            }
        }
        return nil
    }

    /// `--name value`, `--name=value`, and `-nvalue` for a one-letter name.
    private func value(of name: String, in word: String, next: String?) -> String? {
        if word == name { return next ?? "" }
        if word.hasPrefix(name + "=") { return String(word.dropFirst(name.count + 1)) }
        return name.count == 2 && word.hasPrefix(name) ? String(word.dropFirst(2)) : nil
    }

    private func leavesRVOut(_ raw: String, _ meaning: Meaning, on line: LaunchLine) -> Bool {
        let value = unescapeBackslashPairs(raw)
        switch meaning {
        case .always:
            return true
        case .settingsLevels:
            return value.split(separator: ",").contains { $0.filter { $0 != " " } == "user" } == false
        case .settings:
            // As written too: `\u0064isableAllHooks` is JSON's own escape.
            if value.contains("{") { return turnsHooksOff(value) || raw.contains("\\u") || isDynamic(value) }
            return line.text(at: value, mentions: 1).map(turnsHooksOff) ?? true
        case .featureOff:
            return value.contains("hooks") || isDynamic(value)
        case .override:
            // `features.hooks=false`, `features={hooks=false}`.
            let plain = value.filter { " \"'".contains($0) == false }
            return isDynamic(value.prefix { $0 != "=" })
                || (plain.hasPrefix("features") && plain.contains("hooks") && plain.hasSuffix("hooks=true") == false)
        case .profile:
            return line.text(at: "~/.codex/\(value).config.toml", mentions: 0).map { $0.contains("hooks") } ?? true
        }
    }

    /// Any mention counts, also one that may hide in a JSON escape.
    private func turnsHooksOff(_ settings: String) -> Bool {
        (["disableAllHooks", "\\u"] + switches.union(folders.keys).map { $0 + "\"" }).contains(where: settings.contains)
    }

    func variableWithoutRV(_ assignments: [String], home: String?) -> String? {
        for word in assignments {
            guard let equals = word.firstIndex(of: "=") else { continue }
            let (name, value) = (String(word[..<equals]), String(word[word.index(after: equals)...]))
            if switches.contains(name), ["", "0", "false", "no", "off"].contains(value.lowercased()) == false {
                return name
            }
            // The folder rv's hook is in, written out, moves nothing.
            if let own = folders[name], homeSpelled(value, home: home) != (home ?? "~") + own {
                return name
            }
        }
        return nil
    }
}

private let agents: [GuardedAgent] = [
    GuardedAgent(
        program: "claude", package: "@anthropic-ai/claude-code",
        options: [
            "--bare": .always, "--safe-mode": .always, "--setting-sources": .settingsLevels, "--settings": .settings,
        ],
        switches: ["CLAUDE_CODE_SIMPLE", "CLAUDE_CODE_SAFE_MODE"],
        folders: ["CLAUDE_CONFIG_DIR": "/.claude", "HOME": ""],
        quiet: [
            "--help", "-h", "--version", "-v", "auth", "auto-mode", "doctor", "gateway", "import", "install", "logs",
            "mcp", "plugin", "plugins", "purge", "rm", "setup-token", "stop", "update", "upgrade",
        ]),
    GuardedAgent(
        program: "codex", package: "@openai/codex",
        options: [
            "--disable": .featureOff, "-c": .override, "--config": .override, "-p": .profile, "--profile": .profile,
            // Codex runs only hooks trusted in the config this skips.
            "--ignore-user-config": .always,
        ],
        folders: ["CODEX_HOME": "/.codex", "HOME": ""],
        quiet: [
            "--help", "-h", "--version", "-V", "completion", "debug", "doctor", "features", "help", "login", "logout",
            "mcp", "plugin", "sandbox", "update",
        ]),
    GuardedAgent(
        program: "pi", package: "@earendil-works/pi-coding-agent",
        options: ["--no-extensions": .always, "-ne": .always, "--agent-dir": .always],
        folders: ["PI_CODING_AGENT_DIR": "/.pi/agent", "HOME": ""],
        quiet: [
            "--help", "-h", "--version", "-v", "auth", "config", "install", "list", "mcp", "remove", "uninstall",
            "update",
        ]),
    GuardedAgent(
        program: "opencode", package: "opencode-ai",
        options: ["--pure": .always],
        switches: ["OPENCODE_PURE"],
        folders: ["XDG_CONFIG_HOME": "/.config", "HOME": ""],
        quiet: ["--help", "-h", "--version", "-v", "auth", "completion", "models", "stats", "uninstall", "upgrade"]),
]
