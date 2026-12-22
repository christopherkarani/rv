import Foundation

/// How a boxed agent starts with no prompts for shell and file tools (plan
/// piece 6.2). rv is the wall, so the agent's own approval prompts and its
/// own sandbox would only stand between the user and the work.
///
/// Flags as each CLI documents them (checked 2026-12-08):
/// - Claude Code: `permissions.defaultMode: bypassPermissions` in the box
///   home's settings (`modeFiles`), not the flag: Claude's exit hint
///   ("Resume this session with: claude ... --resume <id>") repeats its
///   launch flags, and a host copy of that line would run unboxed with no
///   prompts. A mode the user passes on the command line still wins. Only
///   the Linux micro-VM always stages that home, so elsewhere Claude keeps
///   the flag.
/// - Codex: `--dangerously-bypass-approvals-and-sandbox`, a global flag
///   ("avoid ... unless you are inside a dedicated sandbox VM": rv's box
///   is that VM).
/// - Antigravity CLI (antigravity.google/docs/cli/reference):
///   `--dangerously-skip-permissions` ("auto-approve all tool permission
///   requests"); `--mode accept-edits|auto|plan` is the user's own choice.
/// - OpenCode 2 (`@opencode/cli` 2.5.1, `packages/cli/src/commands/
///   commands.ts`): `--auto` ("auto-approve permissions that are not
///   explicitly denied"), taken by the TUI (the bare command) and by `run`
///   only; `--yolo` and `--dangerously-skip-permissions` are hidden
///   aliases. A `deny` rule the user wrote still denies.
/// - Pi has no permission prompts. Its start flag is `--offline` (Pi's
///   cli.md: "same as PI_OFFLINE=1"; Pi then sets PI_OFFLINE=1 and
///   PI_SKIP_VERSION_CHECK=1 for its process), so a session never calls
///   pi.dev through rv's egress at start.
public enum BoxAgentMode {
    /// The flag that turns the agent's prompts and own sandbox off; nil
    /// for Pi, which has none, and for Claude when rv stages its box home
    /// (`homeStaged`), whose settings do it; without a staged home the
    /// flag is the only way.
    public static func noPromptFlag(_ agent: BoxAgentLogin, homeStaged: Bool = true) -> String? {
        agent == .pi ? nil : startFlag(agent, homeStaged: homeStaged)
    }

    /// The flag rv puts first in a session's argv, if any.
    static func startFlag(_ agent: BoxAgentLogin, homeStaged: Bool) -> String? {
        switch agent {
        case .claude: homeStaged ? nil : "--dangerously-skip-permissions"
        case .agy: "--dangerously-skip-permissions"
        case .codex: "--dangerously-bypass-approvals-and-sandbox"
        case .opencode: "--auto"
        case .pi: "--offline"
        }
    }

    /// Flags the user may pass that already choose a mode. When one is
    /// there, rv adds nothing: what the user typed wins.
    static func modeFlags(_ agent: BoxAgentLogin) -> [String] {
        switch agent {
        case .claude: ["--dangerously-skip-permissions", "--permission-mode", "--allow-dangerously-skip-permissions"]
        case .codex:
            ["--dangerously-bypass-approvals-and-sandbox", "--yolo", "--full-auto", "--sandbox", "-s",
             "--ask-for-approval", "-a"]
        case .agy: ["--dangerously-skip-permissions", "--mode"]
        case .opencode: ["--auto", "--yolo", "--dangerously-skip-permissions"]
        case .pi: ["--offline"]
        }
    }

    /// First words that are the agent's own housekeeping, not a session:
    /// `claude mcp list`, `codex login`. The flag would be refused or mean
    /// nothing there.
    static func housekeeping(_ agent: BoxAgentLogin) -> Set<String> {
        switch agent {
        case .claude: ["mcp", "config", "doctor", "update", "install", "setup-token", "migrate-installer", "plugin", "auth"]
        case .codex:
            ["login", "logout", "mcp", "completion", "apply", "cloud", "features", "app-server", "app", "sandbox",
             "debug", "doctor", "update", "plugin", "execpolicy", "archive", "unarchive", "delete", "remote-control",
             "help"]
        case .agy:
            ["help", "install", "update", "mcp", "plugin", "models", "usage", "changelog", "conversations", "agents",
             "acp", "remote-control", "mic-serve"]
        case .opencode:
            // Every subcommand but `run` (`commands.ts`): none takes `--auto`.
            ["upgrade", "update", "uninstall", "acp", "api", "debug", "auth", "login", "mcp", "plugin", "models",
             "stats", "mini", "session", "service", "reload", "machine", "pair", "serve", "help"]
        case .pi:
            // Pi recognizes these only as the first word (`pi --help`).
            ["install", "remove", "uninstall", "update", "list", "config", "auth", "mcp"]
        }
    }

    static let informational: Set<String> = ["--help", "-h", "--version", "-v", "-V"]

    /// The agent's argv in the box: the no-prompt flag first, then the
    /// user's words unchanged. Nothing is added when the user chose a mode,
    /// asked for help or a version, or ran a housekeeping subcommand.
    public static func arguments(_ agent: BoxAgentLogin, user: [String], homeStaged: Bool = true) -> [String] {
        let words = user.prefix { $0 != "--" }
        let chosen = modeFlags(agent)
        if words.contains(where: { word in
            chosen.contains { word == $0 || word.hasPrefix($0 + "=") } || informational.contains(word)
        }) {
            return user
        }
        if let first = user.first, housekeeping(agent).contains(first) { return user }
        guard let flag = startFlag(agent, homeStaged: homeStaged) else { return user }
        // OpenCode's `run` takes the flag as its own, after the word.
        if agent == .opencode, user.first == "run" { return ["run", flag] + user.dropFirst() }
        return [flag] + user
    }
}

/// The login rv holds for an agent, as `secrets.json` (and, for Codex's
/// ChatGPT sign-in, rv's account file) say. Claude has none: it signs in
/// inside the box (``BoxClaudeLogin``).
public enum BoxAgentHeldLogin: Sendable, Equatable {
    /// Codex's ChatGPT sign-in, `RV_CODEX_ACCESS_TOKEN`.
    case codexChatGPT(CodexChatGPTLogin.Account)
    /// An OpenAI API key for Codex, `OPENAI_API_KEY`.
    case codexAPIKey
    /// A Gemini API key for Antigravity, `GEMINI_API_KEY`.
    case geminiAPIKey
    /// The model API keys OpenCode can use, at most one per OpenCode
    /// provider, in ``OpenCodeProviderKey/all`` order, and rv's Codex
    /// ChatGPT sign-in lent to OpenCode's own ChatGPT mode (Chris chose to
    /// lend it, 19 Dec 2026). Never both empty; with the sign-in, OpenAI's
    /// API key stays out (both would be OpenCode's `openai` provider).
    case openCodeKeys([OpenCodeProviderKey], chatGPT: CodexChatGPTLogin.Account? = nil)

    /// OpenCode's login from the keys `held` says rv holds and rv's ChatGPT
    /// sign-in, or nil when there is neither.
    static func openCode(chatGPT: CodexChatGPTLogin.Account?, held: (String) -> Bool) -> BoxAgentHeldLogin? {
        let keys = OpenCodeProviderKey.chosen(held).filter { chatGPT == nil || $0.providerID != "openai" }
        return keys.isEmpty && chatGPT == nil ? nil : .openCodeKeys(keys, chatGPT: chatGPT)
    }

    /// The secret the login leases; for OpenCode's keys, the first.
    public var secretName: String { secretNames.first ?? "" }

    /// Every secret the login leases.
    public var secretNames: [String] {
        switch self {
        case .codexChatGPT: [CodexChatGPTLogin.secretName]
        case .codexAPIKey: [AgentLoginRecipe.codex.secretName]
        case .geminiAPIKey: [AgentLoginRecipe.agy.secretName]
        case .openCodeKeys(let keys, let chatGPT): keys.map(\.secretName) + (chatGPT == nil ? [] : [CodexChatGPTLogin.secretName])
        }
    }

    /// The variable the agent reads the gateway base URL from.
    var baseURLVariable: String {
        switch self {
        case .codexChatGPT: CodexChatGPTLogin.baseURLEnv
        case .codexAPIKey: "OPENAI_BASE_URL"
        case .geminiAPIKey: "GOOGLE_GEMINI_BASE_URL"
        case .openCodeKeys(let keys, let chatGPT):
            keys.first?.baseURLVariable ?? (chatGPT == nil ? "" : CodexChatGPTLogin.baseURLEnv)
        }
    }

    /// The login for `agent`, or nil when rv holds none (always for
    /// Claude). Codex prefers the ChatGPT sign-in, and needs its account
    /// file to stand it in.
    public static func held(
        _ agent: BoxAgentLogin, configuration: SecretsConfiguration, codexAccount: CodexChatGPTLogin.Account?
    ) -> BoxAgentHeldLogin? {
        func defined(_ name: String) -> Bool { configuration.secret(named: name) != nil }
        switch agent {
        case .claude:
            return nil
        case .codex:
            if let codexAccount, defined(CodexChatGPTLogin.secretName) { return .codexChatGPT(codexAccount) }
            return defined(AgentLoginRecipe.codex.secretName) ? .codexAPIKey : nil
        case .agy:
            return defined(AgentLoginRecipe.agy.secretName) ? .geminiAPIKey : nil
        case .opencode:
            // Only keys the gateway delivers: anything else would put a real
            // value, not a placeholder, in the box.
            let chatGPT = defined(CodexChatGPTLogin.secretName) ? codexAccount : nil
            return .openCode(chatGPT: chatGPT) { name in
                if case .gateway = configuration.secret(named: name)?.delivery { return true }
                return false
            }
        case .pi:
            // Many keys, not one login: `PiProviders.heldSecrets`.
            return nil
        }
    }
}

/// Everything a box launch of Claude, Codex or Antigravity needs besides
/// the agent itself (plan 3.4 to 3.6, wired for 6.1): which secrets to
/// lease, how the git secret is narrowed to this project, and the box
/// home, built from the lease's placeholders only. Pure: the supervisor
/// (cage) or the VM runner leases, calls `plan`, and writes the result
/// with `BoxHomeStaging.write`.
///
/// The canary property (3.5): every value in the plan is a placeholder,
/// a base URL, or a filtered copy of the user's own settings; the lease's
/// real values are never an input.
public struct BoxAgentLaunchPlan: Sendable, Equatable {
    public var home: BoxHomeStagingPlan
    /// Plain lines for the start: what the box lacks and how to add it.
    public var notes: [String]

    public struct Input: Sendable {
        public var agent: BoxAgentLogin
        public var login: BoxAgentHeldLogin?
        /// The lease's environment: placeholder and base-URL variables.
        public var lease: [String: String]
        public var remote: GitHubRemote?
        public var identity: (name: String?, email: String?)
        /// The project's path as the agent sees it, for its trust prompt.
        public var projectPathInBox: String?
        /// Where gh reaches rv's gateway in the box (the VM's
        /// ``BoxGitHubRelay/guestSocket``); nil where nothing relays it (the
        /// cage), and gh then gets no config from rv.
        public var githubAPISocket: String?
        /// The project's Mac-only MCP bridge, for Codex's and Antigravity's
        /// stand-ins (``BoxMCPStandIns``); Claude's go on its command line.
        var mcpBridge: BoxMCPBridge.Endpoint?
        /// `linux` (the micro-VM) or `cage`, for Pi's `rv-context.json`.
        var wall = "linux"
        /// Pi's providers the lease holds placeholders for (``BoxPiHome``).
        var piStaged: [BoxPiHome.Staged] = []
        /// rv's Pi package source (``BoxPiHome/packageSource()``).
        var piPackage: String?
        /// OpenCode gets Claude Agent: the Mac's shared box Claude login
        /// exists (``BoxOpenCodeClaudeAgent``).
        var claudeAgent = false
        /// rv's review is on (``BoxCodeReview``): box Claude gets its hooks.
        var review = false
        public var now: Date
        /// The worthless refresh token Codex's stand-in `auth.json` holds.
        public var refreshPlaceholder: @Sendable () -> String

        public init(
            agent: BoxAgentLogin, login: BoxAgentHeldLogin?, lease: [String: String], remote: GitHubRemote?,
            identity: (name: String?, email: String?), projectPathInBox: String?, now: Date,
            githubAPISocket: String? = nil,
            refreshPlaceholder: @escaping @Sendable () -> String = { SecretPlaceholder.mint(prefix: "").text }
        ) {
            self.agent = agent
            self.login = login
            self.lease = lease
            self.remote = remote
            self.identity = identity
            self.projectPathInBox = projectPathInBox
            self.githubAPISocket = githubAPISocket
            self.now = now
            self.refreshPlaceholder = refreshPlaceholder
        }
    }

    /// The secrets a box launch of `agent` leases: its login, git when
    /// the project has a GitHub remote and rv holds the git secret, and gh's
    /// key when rv holds it (with no remote, every write gh makes asks).
    public static func leaseNames(
        login: BoxAgentHeldLogin?, remote: GitHubRemote?, configuration: SecretsConfiguration
    ) -> [String] {
        var names: [String] = []
        if let login { names += login.secretNames }
        if remote != nil, configuration.secret(named: BoxGitAccess.secretName) != nil {
            names.append(BoxGitAccess.secretName)
        }
        if configuration.secret(named: BoxGitHubAPI.secretName) != nil { names.append(BoxGitHubAPI.secretName) }
        return names
    }

    /// The git secret pinned to this project's one repository: the lease
    /// swaps its upstream for `https://github.com/<owner>/<repo>.git`, so
    /// the box's git token works for that remote and nothing else.
    public static func narrowing(remote: GitHubRemote?) -> [String: URL] {
        guard let remote, let binding = BoxGitAccess.binding(remote) else { return [:] }
        return [BoxGitAccess.secretName: binding.upstream]
    }

    public static func plan(_ input: Input, source: BoxHomeSource) -> BoxAgentLaunchPlan {
        var notes: [String] = []
        var login: BoxLoginStage?
        var openCodeKeys: [OpenCodeStandIn] = []
        var openCodeChatGPT: OpenCodeChatGPT?
        if case .openCodeKeys(let keys, let chatGPT)? = input.login {
            for key in keys {
                if let standIn = OpenCodeStandIn(key, lease: input.lease) {
                    openCodeKeys.append(standIn)
                } else {
                    notes.append("\(key.secretName) is not in this box's profile; OpenCode starts without it")
                }
            }
            if let chatGPT {
                openCodeChatGPT = OpenCodeChatGPT(account: chatGPT, lease: input.lease)
                if openCodeChatGPT == nil {
                    notes.append("\(CodexChatGPTLogin.secretName) is not in this box's profile; OpenCode starts without ChatGPT")
                }
            }
        } else if input.agent == .opencode {
            notes.append("rv holds no API key OpenCode can use; add one: rv auth anthropic login, "
                + "or rv auth codex login for an OpenAI key")
        } else if let held = input.login {
            if let placeholder = input.lease[held.secretName], let baseURL = input.lease[held.baseURLVariable] {
                let credential: BoxLoginStage.Credential
                if case .codexChatGPT(let account) = held {
                    credential = .codexChatGPT(account: account, refreshPlaceholder: input.refreshPlaceholder(), now: input.now)
                } else {
                    credential = .keyOrToken
                }
                login = BoxLoginStage(agent: input.agent, placeholder: placeholder, baseURL: baseURL, credential: credential)
            } else {
                notes.append("\(held.secretName) is not in this box's profile; add it: rv auth \(input.agent.rawValue) login")
            }
        } else if input.agent == .pi {
            if input.piStaged.isEmpty {
                notes.append("rv holds no model key Pi can use; add one: rv auth pi login (or /login inside Pi)")
            }
        } else if input.agent.recipe.holdsLogin {
            notes.append("rv holds no \(input.agent.recipe.displayName) login; sign in once: rv auth \(input.agent.rawValue) login")
        }
        var git: (remote: GitHubRemote, gatewayURL: String, placeholder: String)?
        if let remote = input.remote, let placeholder = input.lease[BoxGitAccess.secretName],
            let url = input.lease[BoxGitAccess.baseURLEnv]
        {
            git = (remote, url, placeholder)
        }
        var home = BoxHomeStaging.plan(
            agent: input.agent, source: source, identity: input.identity, git: git, login: login)
        for file in modeFiles(input.agent, over: home, project: input.projectPathInBox) {
            home.files.removeAll { $0.path == file.path }
            home.files.append(file)
        }
        for file in BoxMCPStandIns.files(input.agent, over: home, bridge: input.mcpBridge) {
            home.files.removeAll { $0.path == file.path }
            home.files.append(file)
        }
        if input.wall == "cage", input.agent == .claude, let bridge = input.mcpBridge,
            let file = BoxClaudeMCPConfig.state(over: home, bridge: bridge)
        {
            home.files.removeAll { $0.path == file.path }
            home.files.append(file)
        }
        // After the mode files and MCP stand-ins, over them: each turn is recorded for `rv undo`.
        for file in BoxTurnHooks.files(input.agent, over: home, review: input.review) {
            home.files.removeAll { $0.path == file.path }
            home.files.append(file)
        }
        if input.agent == .opencode {
            for file in BoxOpenCodeHome.files(
                over: home, keys: openCodeKeys, bridge: input.mcpBridge, wall: input.wall == "linux" ? .linux : .cage,
                claudeAgent: input.claudeAgent && input.wall == "linux", chatGPT: openCodeChatGPT)
            {
                home.files.removeAll { $0.path == file.path }
                home.files.append(file)
            }
            // Merged into rv's opencode.json above: one global config file.
            home.files.removeAll { $0.path == BoxOpenCodeHome.configJSONCPath }
            if let theme = BoxOpenCodeTheme.file(
                cli: source.readFile(BoxOpenCodeTheme.cliPath), legacyState: source.readFile(BoxOpenCodeTheme.legacyStatePath))
            {
                home.files.removeAll { $0.path == theme.path }
                home.files.append(theme)
            }
        }
        if input.agent == .pi {
            let pi = BoxPiHome.Input(
                staged: input.piStaged, wall: input.wall, bridge: input.mcpBridge, packageSource: input.piPackage)
            for file in BoxPiHome.files(pi, over: home) {
                home.files.removeAll { $0.path == file.path }
                home.files.append(file)
            }
            if input.piPackage == nil { notes.append("this rv build lacks its Pi package; Pi starts without rv's turn hooks") }
        }
        if input.agent == .claude { home.declarePluginMarketplaces(known: source.readFile(BoxPluginMarketplaces.knownPath)) }
        if let socket = input.githubAPISocket, let placeholder = input.lease[BoxGitHubAPI.secretName] {
            for file in BoxGitHubAPI.files(placeholder: placeholder, socket: socket) {
                home.files.removeAll { $0.path == file.path }
                home.files.append(file)
            }
        }
        return BoxAgentLaunchPlan(home: home, notes: notes)
    }

    /// The box home settings that let the no-prompt mode start without a
    /// dialog: Claude's one-time bypass warning and onboarding, and each
    /// agent's trust prompt for the project. Laid over the staged copies.
    static func modeFiles(_ agent: BoxAgentLogin, over home: BoxHomeStagingPlan, project: String?) -> [BoxHomeFile] {
        func object(_ path: String) -> [String: Any] {
            home.file(path).flatMap { (try? JSONSerialization.jsonObject(with: $0.contents)) as? [String: Any] } ?? [:]
        }
        switch agent {
        case .claude:
            var settings = object(".claude/settings.json")
            settings["skipDangerousModePermissionPrompt"] = true
            var permissions = settings["permissions"] as? [String: Any] ?? [:]
            permissions["defaultMode"] = "bypassPermissions"
            settings["permissions"] = permissions
            var state = object(".claude.json")
            state["hasCompletedOnboarding"] = true
            if let project {
                var projects = state["projects"] as? [String: Any] ?? [:]
                var entry = projects[project] as? [String: Any] ?? [:]
                entry["hasTrustDialogAccepted"] = true
                projects[project] = entry
                state["projects"] = projects
            }
            return [(".claude/settings.json", settings), (".claude.json", state)].compactMap { path, value in
                BoxHomeStaging.json(value).map { BoxHomeFile(path: path, contents: $0) }
            }
        case .codex:
            guard let project else { return [] }
            let text = home.file(CodexConfigFile.path).map { String(decoding: $0.contents, as: UTF8.self) } ?? ""
            let trusted = CodexConfigFile.trusting(
                CodexConfigFile.withoutUpdateCheck(CodexConfigFile.acknowledgingFullAccess(text)), project: project)
            return [BoxHomeFile(path: CodexConfigFile.path, contents: Data(trusted.utf8))]
        case .pi:
            // Pi's project trust is answered by rv's package in the box (Q5).
            return []
        case .agy:
            // Antigravity CLI records the folders you trusted when it asked
            // in `trustedWorkspaces`: the box's project is one already.
            guard let project else { return [] }
            let path = ".gemini/antigravity-cli/settings.json"
            var settings = object(path)
            var trusted = settings["trustedWorkspaces"] as? [String] ?? []
            guard settings["trustedWorkspaces"] == nil || settings["trustedWorkspaces"] is [String] else { return [] }
            if trusted.contains(project) == false { trusted.append(project) }
            settings["trustedWorkspaces"] = trusted
            return BoxHomeStaging.json(settings).map { [BoxHomeFile(path: path, contents: $0)] } ?? []
        case .opencode:
            // No trust prompt; `--auto` (``BoxAgentMode``) answers the rest.
            return []
        }
    }
}

extension CodexConfigFile {
    /// `text` with `[projects."<project>"] trust_level = "trusted"` as its
    /// last table. A table of the same name is dropped first: TOML refuses
    /// a table defined twice, and Codex would not start.
    static func trusting(_ text: String, project: String) -> String {
        let header = "[projects.\(tomlString(project))]"
        var kept: [String] = []
        var skipping = false
        for line in text.split(separator: "\n", omittingEmptySubsequences: false).map(String.init) {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            if trimmed.hasPrefix("[") { skipping = trimmed == header || trimmed == "[projects.'\(project)']" }
            if skipping == false { kept.append(line) }
        }
        while kept.last?.isEmpty == true { kept.removeLast() }
        let body = kept.isEmpty ? "" : kept.joined(separator: "\n") + "\n\n"
        return body + "\(header)\ntrust_level = \"trusted\"\n"
    }
}

/// Reads the two things a box needs from git config text: the GitHub
/// remote `origin` names, and the user's name and email. Pure.
public enum BoxGitConfigText {
    /// `[remote "origin"] url = …` as a GitHub remote, or nil.
    public static func origin(_ text: String) -> GitHubRemote? {
        value(text, section: "remote \"origin\"", key: "url").flatMap(GitHubRemote.init(remoteURL:))
    }

    public static func identity(_ text: String) -> (name: String?, email: String?) {
        (value(text, section: "user", key: "name"), value(text, section: "user", key: "email"))
    }

    /// The last `key` in `[section]` (git's last-one-wins), unquoted.
    /// Sections are matched case-insensitively by name, subsections exactly.
    static func value(_ text: String, section wanted: String, key wantedKey: String) -> String? {
        var section: String?
        var found: String?
        for raw in text.split(whereSeparator: \.isNewline) {
            let line = raw.trimmingCharacters(in: .whitespaces)
            if line.hasPrefix("#") || line.hasPrefix(";") || line.isEmpty { continue }
            if line.hasPrefix("["), let close = line.firstIndex(of: "]") {
                let inner = line[line.index(after: line.startIndex)..<close].trimmingCharacters(in: .whitespaces)
                if let space = inner.firstIndex(of: " ") {
                    section = inner[..<space].lowercased() + inner[space...]
                } else {
                    section = inner.lowercased()
                }
                continue
            }
            guard section == wanted, let equals = line.firstIndex(of: "=") else { continue }
            let key = line[..<equals].trimmingCharacters(in: .whitespaces).lowercased()
            guard key == wantedKey.lowercased() else { continue }
            var value = line[line.index(after: equals)...].trimmingCharacters(in: .whitespaces)
            if value.hasPrefix("\""), value.hasSuffix("\""), value.count >= 2 { value = String(value.dropFirst().dropLast()) }
            guard value.isEmpty == false, value.count <= 256, value.contains("\0") == false else { continue }
            found = value
        }
        return found
    }
}

extension SecretGatewayBinding {
    /// This binding with its upstream moved to `upstream`, when that only
    /// narrows it: same scheme, host and port, and a path at or below the
    /// stored one. Rules, surfaces and approvals are kept, and the gateway
    /// matches them on the full upstream path, so the result never allows
    /// what the stored binding refuses. Nil for anything that would widen.
    public func narrowed(to upstream: URL) -> SecretGatewayBinding? {
        guard let scheme = upstream.scheme?.lowercased(), scheme == self.upstream.scheme?.lowercased(),
            let host = upstream.host?.lowercased(), host == self.upstream.host?.lowercased(),
            upstream.port == self.upstream.port, upstream.query == nil, upstream.user == nil
        else { return nil }
        let stored = self.upstream.path.hasSuffix("/") ? String(self.upstream.path.dropLast()) : self.upstream.path
        let path = upstream.path
        guard path.split(separator: "/").contains(where: { $0 == ".." || $0 == "." }) == false,
            stored.isEmpty || path == stored || path.hasPrefix(stored + "/")
        else { return nil }
        var narrowed = self
        narrowed.upstream = upstream
        return narrowed
    }
}

extension BoxGitAccess {
    /// The stored git secret for boxes, defined from the GitHub login
    /// (`GITHUB_TOKEN`): the same key-store item, delivered only through
    /// the gateway to `github.com` for fetch, clone and push
    /// (`github-push`). A push is spent only under the GitHub edge rules
    /// a box launch turns on (`guardEdge`), which decide what asks or
    /// stops. Each box lease narrows it to its project's one repository
    /// (`BoxAgentLaunchPlan.narrowing`), and is never staged without that.
    /// Nil unless the login is held in rv's key store.
    public static func definition(sharing login: SecretDefinition) -> SecretDefinition? {
        guard case .keychain = login.source, let upstream = URL(string: "https://github.com") else { return nil }
        return SecretDefinition(
            name: secretName, description: "git in boxes, from the GitHub login; each box: its own repository only",
            source: login.source,
            delivery: .gateway(SecretGatewayBinding(
                upstream: upstream, baseURLEnv: baseURLEnv, surfaces: [.header], allow: [.preset(.githubPush)])))
    }

    /// Whether `stored` is the definition an earlier rv wrote from the same
    /// login (clone only, so push never worked): the one `BoxGitSecret`
    /// replaces with ``definition(sharing:)``. A definition the user wrote
    /// or changed is never matched.
    public static func isEarlierDefinition(_ stored: SecretDefinition, sharing login: SecretDefinition) -> Bool {
        guard let current = definition(sharing: login), stored.name == secretName, stored.source == current.source,
            stored.agents == nil, case .gateway(let binding) = stored.delivery,
            case .gateway(let wanted) = current.delivery
        else { return false }
        return binding.allow == [.preset(.githubClone)] && binding.approve.isEmpty
            && binding.upstream.host?.lowercased() == "github.com" && binding.upstream.scheme?.lowercased() == "https"
            && ["", "/"].contains(binding.upstream.path) && binding.upstream.port == nil
            && binding.baseURLEnv == wanted.baseURLEnv && binding.surfaces == wanted.surfaces
            && binding.placeholderPrefix == wanted.placeholderPrefix && binding.limits == wanted.limits
    }
}
