#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif
import Foundation
import enum RVDomain.PathText
import RVSecrets

/// One file of the box's home, home-relative.
public struct BoxHomeFile: Sendable, Equatable {
    public let path: String
    public let contents: Data
    /// rv writes it every launch (routing, git). A copied user file is
    /// written only when the box home does not already hold one, so what the
    /// agent changed inside the box wins.
    public let rvOwned: Bool

    public init(path: String, contents: Data, rvOwned: Bool = true) {
        self.path = path
        self.contents = contents
        self.rvOwned = rvOwned
    }
}

/// A file rv chose not to bring into the box, and why. Never the value.
public struct BoxHomeLeftOut: Sendable, Equatable {
    public let path: String
    public let reason: String
}

public struct BoxHomeStagingPlan: Sendable, Equatable {
    public var files: [BoxHomeFile] = []
    public var leftOut: [BoxHomeLeftOut] = []
    /// Credential entries dropped from files that were otherwise staged.
    public var maskedEntries = 0

    public func file(_ path: String) -> BoxHomeFile? { files.first { $0.path == path } }
}

/// Reads the Mac home for staging. Both closures refuse symlinks and
/// anything but regular files, so a link can never pull in a file outside
/// the listed places.
public struct BoxHomeSource: Sendable {
    /// A regular file's bytes, or nil (missing, a link, too large).
    public var readFile: @Sendable (String) -> Data?
    /// Home-relative regular files under a folder, recursively, links skipped.
    public var listTree: @Sendable (String) -> [String]
    /// The skills in a skills folder (``BoxSkillStaging``): a skill that is
    /// a link to a folder inside the home is read where it points.
    public var listSkills: @Sendable (String) -> [BoxSkillFolder]
    /// A skill's file: skills folder, skill name, path inside the skill.
    public var readSkillFile: @Sendable (String, String, String) -> Data?

    public init(
        readFile: @escaping @Sendable (String) -> Data?, listTree: @escaping @Sendable (String) -> [String],
        listSkills: (@Sendable (String) -> [BoxSkillFolder])? = nil,
        readSkillFile: (@Sendable (String, String, String) -> Data?)? = nil
    ) {
        self.readFile = readFile
        self.listTree = listTree
        // Without its own, a source's skills are the folders its tree lists.
        self.listSkills = listSkills ?? { root in
            let files = listTree(root).filter { $0.hasPrefix(root + "/") }
            let grouped = Dictionary(grouping: files) { String($0.dropFirst(root.count + 1).prefix { $0 != "/" }) }
            return grouped.keys.sorted().compactMap { name in
                let inside = grouped[name, default: []].compactMap { path -> String? in
                    let sub = path.dropFirst(root.count + 1 + name.count)
                    return sub.hasPrefix("/") ? String(sub.dropFirst()) : nil
                }
                return inside.isEmpty ? nil : BoxSkillFolder(name: name, files: inside.sorted(), bytes: 0)
            }
        }
        self.readSkillFile = readSkillFile ?? { root, name, file in readFile("\(root)/\(name)/\(file)") }
    }
}

/// You arrive as yourself (piece 3.6): git identity, agent settings,
/// memory files, skills and MCP config come into the box home. Credentials,
/// session history and rv's own files stay out: the list is an allowlist,
/// credential keys are dropped from the files it copies, and any file that
/// still holds a secret-shaped value is left out whole and named.
public enum BoxHomeStaging {
    static let maximumFileBytes = 1 << 20
    static let maximumTreeFiles = 512
    /// Skills included (``BoxSkillStaging``): a few hundred skills of
    /// text fit, a skill of models or binaries does not.
    static let maximumTotalBytes = 64 << 20

    enum Filter: Equatable {
        case asIs
        case claudeSettings
        /// `~/.claude.json` holds the account and session state; only `mcpServers` comes along.
        case claudeMCP
        case codexConfig
        case jsonSettings
        /// OpenCode's `opencode.json(c)`: JSONC, credentials and Mac-only MCP servers out (``BoxOpenCodeHome``).
        case openCodeConfig
        /// Pi's `models.json`: per-provider `apiKey`, `authHeader`, `oauth`
        /// and secret-named headers go (a `$VAR` reference stays).
        case piModels
    }

    enum Item: Equatable {
        case file(String, Filter)
        case tree(String)
        /// A skills folder, one skill at a time (``BoxSkillStaging``).
        case skills(String)
    }

    static func items(_ agent: BoxAgentLogin) -> [Item] {
        switch agent {
        case .claude:
            [
                .file(".claude/settings.json", .claudeSettings), .file(".claude/CLAUDE.md", .asIs),
                .skills(".claude/skills"), .tree(".claude/agents"), .tree(".claude/commands"),
                .tree(".claude/output-styles"), .file(".claude.json", .claudeMCP),
            ]
        case .codex:
            [.file(".codex/config.toml", .codexConfig), .file(".codex/AGENTS.md", .asIs), .tree(".codex/prompts"),
             .skills(".codex/skills")]
        case .agy:
            // The MCP file has `.mcp.json`'s shape: the same filter drops
            // Mac-only servers and masks keys.
            [.file(".gemini/GEMINI.md", .asIs), .file(".gemini/antigravity-cli/settings.json", .jsonSettings),
             .file(BoxMCPStandIns.agyConfigPath, .claudeMCP)]
        case .opencode:
            // Not `plugins/`: the Mac's hold rv's host plugin, which would
            // refuse every call in a box with no rv binary.
            [.file(BoxOpenCodeHome.configPath, .openCodeConfig), .file(BoxOpenCodeHome.configJSONCPath, .openCodeConfig),
             .file(".config/opencode/AGENTS.md", .asIs), .tree(".config/opencode/agents"),
             .tree(".config/opencode/commands"), .skills(".config/opencode/skills")]
        case .pi:
            // Never `auth.json` (keys and sign-ins), sessions or the Mac's
            // extensions (rv's host-mode package among them).
            [.file(".pi/agent/settings.json", .jsonSettings), .file(BoxPiHome.modelsPath, .piModels),
             .file(BoxPiHome.mcpPath, .claudeMCP), .file(".pi/agent/AGENTS.md", .asIs), .skills(".pi/agent/skills"),
             .tree(".pi/agent/prompts")]
        }
    }

    /// Never staged, whatever a tree holds: credentials, other tools'
    /// keys, session history, and rv's own config.
    static let neverPrefixes = [
        ".config/rv", ".ssh", ".aws", ".gnupg", ".netrc", ".config/gh", ".docker", ".kube", ".azure",
        ".config/gcloud", ".claude/.credentials.json", ".claude/projects", ".claude/todos", ".claude/statsig",
        ".codex/auth.json", ".codex/sessions", ".codex/history.jsonl", ".codex/log",
        ".config/opencode/plugins", ".local/share/opencode",
        ".pi/agent/auth.json", ".pi/agent/sessions", ".pi/agent/extensions",
    ]

    static func isNever(_ path: String) -> Bool {
        neverPrefixes.contains { path == $0 || path.hasPrefix($0 + "/") }
            || BoxAgentLogin.allCases.contains { $0.recipe.userSessionFiles.contains(path) }
    }

    /// The box home for `agent` (nil: a plain box shell gets identity and
    /// git only). `login` lays the agent's gateway routing over the copied
    /// settings; `git` adds the project's remote through the gateway.
    public static func plan(
        agent: BoxAgentLogin?, source: BoxHomeSource, identity: (name: String?, email: String?),
        git: (remote: GitHubRemote, gatewayURL: String, placeholder: String)? = nil, login: BoxLoginStage? = nil
    ) -> BoxHomeStagingPlan {
        var plan = BoxHomeStagingPlan()
        var total = 0
        let rules = SecretPatternRules.compiled()
        func stage(_ path: String, _ data: Data, filter: Filter) {
            guard isNever(path) == false else {
                plan.leftOut.append(BoxHomeLeftOut(path: path, reason: "credentials or history; never copied"))
                return
            }
            guard data.count <= maximumFileBytes, total + data.count <= maximumTotalBytes else {
                plan.leftOut.append(BoxHomeLeftOut(path: path, reason: "too large to copy"))
                return
            }
            guard let result = apply(filter, to: data) else {
                plan.leftOut.append(BoxHomeLeftOut(path: path, reason: "could not be read as its format"))
                return
            }
            let (filtered, masked) = result
            if let hit = SecretPatternRules.matches(in: Array(filtered), rules: rules).first {
                plan.leftOut.append(BoxHomeLeftOut(path: path, reason: "holds a secret-shaped value (\(hit.rule)); left out"))
                return
            }
            total += filtered.count
            plan.maskedEntries += masked
            plan.files.append(BoxHomeFile(path: path, contents: filtered, rvOwned: false))
        }
        for item in agent.map({ Self.items($0) }) ?? [] {
            switch item {
            case .file(let path, let filter):
                if let data = source.readFile(path) { stage(path, data, filter: filter) }
            case .tree(let root):
                let listed = source.listTree(root).filter { $0.hasPrefix(root + "/") }.sorted()
                if listed.count > maximumTreeFiles {
                    plan.leftOut.append(BoxHomeLeftOut(path: root, reason: "more than \(maximumTreeFiles) files"))
                    continue
                }
                for path in listed {
                    if let data = source.readFile(path) { stage(path, data, filter: .asIs) }
                }
            case .skills(let root):
                let skipped = BoxSkillStaging.stage(root: root, source: source) { stage($0, $1, filter: .asIs) }
                plan.leftOut += skipped
            }
        }
        if let login, login.agent == agent {
            let existing = Dictionary(plan.files.map { ($0.path, $0.contents) }, uniquingKeysWith: { first, _ in first })
            for file in login.files(over: existing) {
                plan.files.removeAll { $0.path == file.path }
                plan.files.append(file)
            }
        }
        let gitconfig = BoxGitAccess.gitconfig(
            identity: identity, remote: git?.remote, gatewayURL: git?.gatewayURL, placeholder: git?.placeholder)
        plan.files.append(BoxHomeFile(path: ".gitconfig", contents: Data(gitconfig.utf8)))
        return plan
    }

    // MARK: Filters

    /// Environment names that carry or redirect a model credential. rv
    /// sets the ones the box needs itself, as placeholders (and Claude's
    /// login folder, `BoxClaudeLogin`).
    static let credentialVariables: Set<String> = [
        "ANTHROPIC_API_KEY", "ANTHROPIC_AUTH_TOKEN", "CLAUDE_CODE_OAUTH_TOKEN", "ANTHROPIC_BASE_URL",
        "CLAUDE_SECURESTORAGE_CONFIG_DIR", "CLAUDE_CODE_USE_BEDROCK", "CLAUDE_CODE_USE_VERTEX", "CLAUDE_CODE_USE_FOUNDRY", "OPENAI_API_KEY",
        "OPENAI_BASE_URL", "GEMINI_API_KEY", "GOOGLE_API_KEY", "GOOGLE_GEMINI_BASE_URL",
    ]

    /// Settings keys that run a credential helper or pin a login.
    static let credentialSettings: Set<String> = [
        "apiKeyHelper", "awsAuthRefresh", "awsCredentialExport", "otelHeadersHelper", "forceLoginMethod",
        "forceLoginOrgUUID", "primaryApiKey", "oauthAccount",
    ]

    static func secretName(_ name: String) -> Bool {
        let upper = name.uppercased()
        return credentialVariables.contains(upper)
            || ["KEY", "TOKEN", "SECRET", "PASSWORD", "PASSWD", "CREDENTIAL", "AUTHORIZATION", "COOKIE"]
                .contains { upper.contains($0) }
    }

    /// Filtered bytes and how many entries were dropped, or nil when a
    /// structured file does not parse (it is then left out, not copied raw).
    static func apply(_ filter: Filter, to data: Data) -> (Data, Int)? {
        switch filter {
        case .asIs:
            return (data, 0)
        case .claudeSettings, .jsonSettings:
            guard var object = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else { return nil }
            var masked = 0
            for key in object.keys where credentialSettings.contains(key) || (filter == .jsonSettings && secretName(key)) {
                object[key] = nil
                masked += 1
            }
            if var env = object["env"] as? [String: Any] {
                for name in env.keys where secretName(name) {
                    env[name] = nil
                    masked += 1
                }
                object["env"] = env
            }
            if filter == .claudeSettings { masked += dropMacOnlyCommands(&object) }
            return json(object).map { ($0, masked) }
        case .claudeMCP:
            guard let object = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else { return nil }
            var masked = 0
            var servers: [String: Any] = [:]
            for (name, raw) in (object["mcpServers"] as? [String: Any]) ?? [:] {
                guard var server = raw as? [String: Any] else { continue }
                // A server that runs a program on the Mac would only fail to start.
                if MacOnlyCommand.server(command: server["command"], arguments: server["args"], url: server["url"]) {
                    masked += 1
                    continue
                }
                for field in ["env", "headers"] {
                    guard var values = server[field] as? [String: Any] else { continue }
                    for key in values.keys where secretName(key) && isReference(values[key]) == false {
                        values[key] = nil
                        masked += 1
                    }
                    server[field] = values
                }
                // Secrets in values: `--api-key X` in args, `?token=` in a URL.
                let (scrubbed, hidden) = BoxHomeSecretMask.server(server)
                masked += hidden
                servers[name] = scrubbed
            }
            return json(["mcpServers": servers]).map { ($0, masked) }
        case .piModels:
            guard var object = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else { return nil }
            var masked = 0
            var providers = object["providers"] as? [String: Any] ?? [:]
            for (id, raw) in providers {
                guard var provider = raw as? [String: Any] else { continue }
                for key in ["apiKey", "authHeader", "oauth"] where provider[key] != nil {
                    provider[key] = nil
                    masked += 1
                }
                if var headers = provider["headers"] as? [String: Any] {
                    for key in headers.keys where secretName(key) && isReference(headers[key]) == false {
                        headers[key] = nil
                        masked += 1
                    }
                    provider["headers"] = headers
                }
                providers[id] = provider
            }
            if object["providers"] != nil { object["providers"] = providers }
            return json(object).map { ($0, masked) }
        case .codexConfig:
            // `[mcp_servers.<name>]` tables that run a Mac program would only
            // fail to start; Mac-only servers rv's gateway serves come back
            // as stand-ins (`BoxMCPStandIns`).
            let text = CodexMCPTables.joiningValues(String(decoding: data, as: UTF8.self))
            let macOnly = CodexMCPTables.macOnly(text)
            var masked = macOnly.count
            let lines = CodexMCPTables.dropping(macOnly, from: text).split(separator: "\n", omittingEmptySubsequences: false)
            var kept: [String] = []
            for line in lines {
                let trimmed = line.trimmingCharacters(in: .whitespaces)
                // `env_key = "OPENAI_API_KEY"` names a variable; it holds no value.
                if let key = CodexConfigFile.tomlKey(trimmed), secretName(key) || CodexConfigFile.ownedKeys.contains(key),
                    key != "env_key"
                {
                    masked += 1
                    continue
                }
                // Secrets inside a value: inline tables (`env = { … }`,
                // `http_headers = { … }`), args after a secret flag, URLs.
                if let scrubbed = BoxHomeSecretMask.tomlLine(String(line)) {
                    kept.append(scrubbed.0)
                    masked += scrubbed.1
                } else {
                    kept.append(String(line))
                }
            }
            return (Data(CodexMCPTables.reachingTheBoxProxy(kept.joined(separator: "\n")).utf8), masked)
        case .openCodeConfig:
            return BoxOpenCodeHome.filtered(data)
        }
    }

    /// Hooks and the status line that run a program on the Mac (a path in
    /// the Mac home, Homebrew, `osascript`...) fail in the Linux box, every
    /// session: they stay on the Mac. Returns how many were left out.
    static func dropMacOnlyCommands(_ object: inout [String: Any]) -> Int {
        var dropped = 0
        if let status = object["statusLine"] as? [String: Any], let command = status["command"] as? String,
            MacOnlyCommand.matches(command)
        {
            object["statusLine"] = nil
            dropped += 1
        }
        guard var events = object["hooks"] as? [String: Any] else { return dropped }
        for (event, raw) in events {
            guard let groups = raw as? [[String: Any]] else { continue }
            var kept: [[String: Any]] = []
            for var group in groups {
                guard let hooks = group["hooks"] as? [[String: Any]] else {
                    kept.append(group)
                    continue
                }
                let runnable = hooks.filter { hook in
                    guard let command = hook["command"] as? String, MacOnlyCommand.matches(command) else { return true }
                    dropped += 1
                    return false
                }
                guard runnable.isEmpty == false else { continue }
                group["hooks"] = runnable
                kept.append(group)
            }
            events[event] = kept.isEmpty ? nil : kept
        }
        object["hooks"] = events.isEmpty ? nil : events
        return dropped
    }

    /// `${VAR}`, `$VAR` or OpenCode's `{env:VAR}`: the box's own environment
    /// fills it, not a copied value.
    static func isReference(_ value: Any?) -> Bool {
        guard let text = value as? String else { return false }
        return text.hasPrefix("${") && text.hasSuffix("}") || (text.hasPrefix("$") && text.dropFirst().allSatisfy {
            $0.isLetter || $0.isNumber || $0 == "_"
        }) || isOpenCodeReference(text)
    }

    /// OpenCode's `{env:VAR}` substitution. Not `{file:...}`: that copies a
    /// file's contents, which may be a Mac secret file.
    static func isOpenCodeReference(_ text: String) -> Bool {
        guard text.hasPrefix("{env:"), text.hasSuffix("}") else { return false }
        let name = text.dropFirst(5).dropLast()
        return name.isEmpty == false && name.allSatisfy { $0.isLetter || $0.isNumber || $0 == "_" }
    }

    static func json(_ object: [String: Any]) -> Data? {
        try? JSONSerialization.data(withJSONObject: object, options: [.prettyPrinted, .sortedKeys])
    }

    // MARK: Live I/O

    /// Reads under `hostHome` without following links.
    public static func liveSource(hostHome: String) -> BoxHomeSource {
        BoxHomeSource(
            readFile: { relative in readRegularFile("\(hostHome)/\(relative)", relative: relative) },
            listTree: { relative in listRegularFiles(hostHome: hostHome, relative: relative) },
            listSkills: { root in BoxSkillStaging.listSkills(hostHome: hostHome, root: root) },
            readSkillFile: { root, name, file in
                BoxSkillStaging.readSkillFile(hostHome: hostHome, root: root, name: name, file: file)
            })
    }

    static func safeRelative(_ path: String) -> Bool {
        path.isEmpty == false && path.hasPrefix("/") == false && path.contains("\0") == false
            && path.split(separator: "/", omittingEmptySubsequences: false).allSatisfy { $0 != ".." && $0 != "." && $0.isEmpty == false }
    }

    package static func readRegularFile(_ absolute: String, relative: String) -> Data? {
        guard safeRelative(relative) else { return nil }
        // Every parent must be a real folder too: a linked `.claude` would
        // otherwise pull files from wherever it points.
        var parent = PathText.deletingLastComponent(absolute)
        let components = relative.split(separator: "/").dropLast()
        for _ in components {
            var info = stat()
            guard lstat(parent, &info) == 0, (info.st_mode & S_IFMT) == S_IFDIR else { return nil }
            parent = PathText.deletingLastComponent(parent)
        }
        let fd = open(absolute, O_RDONLY | O_NOFOLLOW | O_CLOEXEC | O_NONBLOCK)
        guard fd >= 0 else { return nil }
        defer { close(fd) }
        var info = stat()
        guard fstat(fd, &info) == 0, (info.st_mode & S_IFMT) == S_IFREG, Int(info.st_size) <= maximumFileBytes else {
            return nil
        }
        var bytes = [UInt8](repeating: 0, count: Int(info.st_size))
        var offset = 0
        while offset < bytes.count {
            let count = bytes.withUnsafeMutableBytes { buffer -> Int in
                guard let base = buffer.baseAddress else { return -1 }
                return read(fd, base + offset, buffer.count - offset)
            }
            guard count > 0 else { break }
            offset += count
        }
        return Data(bytes.prefix(offset))
    }

    static func listRegularFiles(hostHome: String, relative: String) -> [String] {
        guard safeRelative(relative) else { return [] }
        var found: [String] = []
        var pending = [relative]
        while let folder = pending.popLast(), found.count <= maximumTreeFiles {
            var info = stat()
            guard lstat("\(hostHome)/\(folder)", &info) == 0, (info.st_mode & S_IFMT) == S_IFDIR,
                let names = try? FileManager.default.contentsOfDirectory(atPath: "\(hostHome)/\(folder)")
            else { continue }
            for name in names.sorted() {
                let child = "\(folder)/\(name)"
                guard lstat("\(hostHome)/\(child)", &info) == 0 else { continue }
                switch info.st_mode & S_IFMT {
                case S_IFDIR: pending.append(child)
                case S_IFREG: found.append(child)
                default: continue
                }
            }
        }
        return found
    }

    /// Writes the plan into a box home folder: owner-only folders and
    /// files, no link followed, rv-owned files replaced atomically, copied
    /// files only where the box home has none. Returns the paths written.
    @discardableResult
    public static func write(_ plan: BoxHomeStagingPlan, toHome home: String) -> [String] {
        var written: [String] = []
        for file in plan.files where safeRelative(file.path) {
            let destination = "\(home)/\(file.path)"
            guard makeParents(home: home, relative: file.path) else { continue }
            var info = stat()
            let exists = lstat(destination, &info) == 0
            if exists, (info.st_mode & S_IFMT) != S_IFREG { continue }
            if exists, file.rvOwned == false { continue }
            let staged = "\(destination).rv-\(UUID().uuidString).tmp"
            let fd = open(staged, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
            guard fd >= 0 else { continue }
            let bytes = Array(file.contents)
            var offset = 0
            while offset < bytes.count {
                let count = bytes.withUnsafeBytes { buffer -> Int in
                    guard let base = buffer.baseAddress else { return -1 }
                    return posixWrite(fd, base + offset, buffer.count - offset)
                }
                guard count > 0 else { break }
                offset += count
            }
            close(fd)
            guard offset == bytes.count, rename(staged, destination) == 0 else {
                _ = unlink(staged)
                continue
            }
            written.append(file.path)
        }
        return written
    }

    static func makeParents(home: String, relative: String) -> Bool {
        var current = home
        for component in relative.split(separator: "/").dropLast() {
            current += "/\(component)"
            var info = stat()
            if lstat(current, &info) == 0 {
                guard (info.st_mode & S_IFMT) == S_IFDIR else { return false }
                continue
            }
            guard mkdir(current, 0o700) == 0 else { return false }
        }
        return true
    }
}

/// `write(2)`, named apart from `BoxHomeStaging.write`, which would shadow it.
private func posixWrite(_ fd: Int32, _ buffer: UnsafeRawPointer, _ count: Int) -> Int {
    write(fd, buffer, count)
}

/// A command line that can only run on the Mac: it names a path in the Mac
/// home or a macOS-only location, or starts a macOS-only program.
package enum MacOnlyCommand {
    static let macPaths = ["/Users/", "/opt/homebrew", "/Applications/", "/Library/", "/System/", "/private/var/",
                           "~/", "$HOME", "${HOME}"]
    static let macPrograms: Set<String> = ["osascript", "afplay", "say", "open", "terminal-notifier", "pbcopy",
                                           "pbpaste", "launchctl", "defaults"]

    package static func matches(_ command: String) -> Bool {
        let text = command.trimmingCharacters(in: .whitespaces)
        if macPaths.contains(where: { text.contains($0) }) || text == "~" { return true }
        let first = text.split(whereSeparator: { $0 == " " || $0 == "\t" }).first.map(String.init) ?? ""
        return macPrograms.contains(PathText.lastComponent(first))
    }

    /// A URL server on the Mac's own loopback (`http://127.0.0.1:3000/mcp`).
    /// In the box, loopback is the VM's, so the server is out of reach there
    /// as surely as a Mac program is: rv's bridge stands in for it.
    package static func loopbackURL(_ text: String) -> Bool {
        guard let url = URL(string: text.trimmingCharacters(in: .whitespaces)),
            let scheme = url.scheme?.lowercased(), scheme == "http" || scheme == "https",
            let host = url.host?.lowercased().trimmingCharacters(in: CharacterSet(charactersIn: "[]"))
        else { return false }
        return host == "localhost" || host == "::1" || host.hasPrefix("127.")
    }

    /// An MCP server entry, by its `command` string and `args` or else its
    /// `url`, that only the Mac can reach (``BoxMCPReach``).
    package static func server(command: Any?, arguments: Any? = nil, url: Any?) -> Bool {
        if let command = command as? String {
            return BoxMCPReach.macOnly(command: command, arguments: (arguments as? [Any])?.compactMap { $0 as? String } ?? [])
        }
        return (url as? String).map(loopbackURL) ?? false
    }
}
