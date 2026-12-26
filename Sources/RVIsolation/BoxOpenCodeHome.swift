import Foundation
import RVDomain
import RVHooks
import RVPolicy

/// One OpenCode model provider whose API key rv can hand a box as a
/// placeholder through its gateway. OpenCode 2 speaks to many providers,
/// so a box gets every key rv holds that OpenCode can use, not one login.
///
/// `providerID` is OpenCode's own (the key of `providers` in
/// `opencode.json`, `packages/schema/src/config.ts`); `pathSuffix` is
/// what OpenCode's provider package puts after the upstream rv's catalog
/// names (its default `baseURL`, `packages/ai/src/providers/*.ts`):
/// Anthropic `https://api.anthropic.com/v1`, Gemini
/// `https://generativelanguage.googleapis.com/v1beta`, Groq
/// `https://api.groq.com/openai/v1`, Together and Cerebras `<host>/v1`.
public struct OpenCodeProviderKey: Sendable, Equatable {
    public let providerID: String
    public let secretName: String
    /// The lease variable that holds the secret's gateway URL
    /// (`ProviderCatalog` credential `baseURLEnv`).
    let baseURLVariable: String
    let pathSuffix: String

    init(_ providerID: String, _ secretName: String, _ baseURLVariable: String, _ pathSuffix: String) {
        self.providerID = providerID
        self.secretName = secretName
        self.baseURLVariable = baseURLVariable
        self.pathSuffix = pathSuffix
    }

    /// In the order a box takes them: for a provider with two names
    /// (Gemini), the first one rv holds.
    public static let all: [OpenCodeProviderKey] = [
        OpenCodeProviderKey("anthropic", "ANTHROPIC_API_KEY", "ANTHROPIC_BASE_URL", "/v1"),
        OpenCodeProviderKey("openai", "OPENAI_API_KEY", "OPENAI_BASE_URL", ""),
        OpenCodeProviderKey("google", "GEMINI_API_KEY", "GOOGLE_GEMINI_BASE_URL", "/v1beta"),
        OpenCodeProviderKey("google", "GOOGLE_API_KEY", "GOOGLE_GEMINI_BASE_URL", "/v1beta"),
        OpenCodeProviderKey("openrouter", "OPENROUTER_API_KEY", "OPENROUTER_BASE_URL", ""),
        OpenCodeProviderKey("groq", "GROQ_API_KEY", "GROQ_BASE_URL", "/openai/v1"),
        OpenCodeProviderKey("togetherai", "TOGETHER_API_KEY", "TOGETHER_BASE_URL", "/v1"),
        OpenCodeProviderKey("cerebras", "CEREBRAS_API_KEY", "CEREBRAS_BASE_URL", "/v1"),
    ]

    /// Every secret name a box of OpenCode may lease.
    public static var secretNames: [String] { all.map(\.secretName) }

    /// The keys `held` says rv holds, at most one per provider: two keys
    /// of one provider share one base-URL variable, so a lease of both
    /// could pair a placeholder with the other key's route.
    static func chosen(_ held: (String) -> Bool) -> [OpenCodeProviderKey] {
        var seen = Set<String>()
        return all.filter { held($0.secretName) && seen.insert($0.providerID).inserted }
    }
}

/// One key's stand-in for a launch: the lease's placeholder and the
/// gateway route OpenCode sends it to.
struct OpenCodeStandIn: Sendable, Equatable {
    let key: OpenCodeProviderKey
    let placeholder: String
    let baseURL: String

    /// Nil unless the lease holds a whole placeholder for the key and its
    /// base-URL variable names this key's own gateway route.
    init?(_ key: OpenCodeProviderKey, lease: [String: String]) {
        guard let placeholder = lease[key.secretName], BoxAgentLaunchStaging.isPlaceholder(placeholder),
            let route = lease[key.baseURLVariable], route.hasPrefix("http://127.0.0.1:"),
            route.hasSuffix("/s/\(key.secretName)")
        else { return nil }
        self.key = key
        self.placeholder = placeholder
        self.baseURL = route + key.pathSuffix
    }
}

/// rv's Codex ChatGPT sign-in lent to OpenCode for a launch: the lease's
/// placeholder and gateway route for `RV_CODEX_ACCESS_TOKEN`, and the
/// account id (not a secret: OpenCode sends it as `chatgpt-account-id`).
///
/// OpenCode 2.5.1's own ChatGPT mode (`opencode.provider.openai`) turns on
/// for an active `openai` OAuth credential of method `chatgpt-browser`: it
/// points the provider at `https://chatgpt.com/backend-api/codex`, adds
/// Codex's headers and lists the subscription's models. rv's plugin stores
/// such a credential holding only a fixed stand-in, and its `http.request`
/// hook sends each call to the gateway route with this launch's
/// placeholder, which the gateway swaps for the real token on the Mac.
struct OpenCodeChatGPT: Sendable, Equatable {
    let accountID: String
    let placeholder: String
    /// `http://127.0.0.1:<port>/s/RV_CODEX_ACCESS_TOKEN`: stands for
    /// `https://chatgpt.com/backend-api/codex`.
    let baseURL: String

    /// Nil unless the lease holds a whole placeholder for the sign-in and
    /// its base-URL variable names the sign-in's own gateway route.
    init?(account: CodexChatGPTLogin.Account, lease: [String: String]) {
        let name = CodexChatGPTLogin.secretName
        guard let placeholder = lease[name], BoxAgentLaunchStaging.isPlaceholder(placeholder),
            let route = lease[CodexChatGPTLogin.baseURLEnv], route.hasPrefix("http://127.0.0.1:"),
            route.hasSuffix("/s/\(name)")
        else { return nil }
        self.accountID = account.accountID
        self.placeholder = placeholder
        self.baseURL = route
    }

    /// `rv-context.json`'s `chatgpt` entry, read by the plugin.
    var context: [String: String] {
        ["accountID": accountID, "token": placeholder, "baseURL": baseURL, "upstream": Self.upstream]
    }

    /// Where OpenCode's ChatGPT mode sends model calls.
    static let upstream = "https://chatgpt.com/backend-api/codex"
}

/// OpenCode 2's box home (`@opencode/cli` 2.5.1), laid over the copied
/// user config every launch:
///
/// - `~/.config/opencode/opencode.json`: the user's global config (copied
///   and filtered by ``filtered(_:)``) with rv's keys on top: each held key
///   as `providers.<id>.settings.baseURL` (the gateway route) and
///   `settings.apiKey` (the placeholder) (`providers.mdx`, "Endpoint";
///   `packages/schema/src/config/provider.ts`), rv's plugin enabled in
///   `plugins` with any `-rv` / `-*` removal dropped
///   (`packages/core/src/plugin/supervisor.ts`), Mac-only MCP servers
///   dropped (their stand-ins come through the plugin), and updates off
///   (the image ships the binary).
/// - `~/.config/opencode/plugins/rv/`: rv's plugin, which OpenCode
///   discovers as a directory (`packages/core/src/plugin/source-directory.ts`,
///   `packages/plugin/src/host.ts`: `index.js` at its root), its TUI part
///   `tui.js` (the `tui` entry: rv's panel, footer, `/rv` and stop
///   toasts; the CLI loads it from the server's plugin list, no `cli.json`
///   entry needed), and `rv-context.json` beside it saying box mode.
///
/// The plugin honours box mode only while the rv binary baked into it
/// does not exist, so the box copy bakes ``absentRVBinary``, a path under
/// `/proc` that nobody can create on Linux and that macOS does not have.
package enum BoxOpenCodeHome {
    enum Wall: String {
        case linux
        case cage
    }

    static let configPath = ".config/opencode/opencode.json"
    static let configJSONCPath = ".config/opencode/opencode.jsonc"
    static let pluginDirectory = ".config/opencode/plugins/rv"
    static let pluginPath = pluginDirectory + "/index.js"
    static let pluginPackagePath = pluginDirectory + "/package.json"
    /// rv's TUI part, OpenCode's `tui` entry of the plugin directory.
    static let pluginTuiPath = pluginDirectory + "/tui.js"
    static let contextPath = pluginDirectory + "/rv-context.json"
    /// rv's entry in `plugins`, resolved against the config's own folder.
    static let pluginEntry = "./plugins/rv"
    /// The rv binary the box copy of the plugin names: never present.
    static let absentRVBinary = "/proc/rv-box/no-rv-binary"
    /// Where the plugin writes run receipts in the Linux box: the project
    /// disk, beside the tree (never published home), owned by the guest user.
    static let guestReceipts = BoxGuestPlan.projectDiskMount + "/.rv-runs"

    // MARK: Copy filter

    /// The user's `opencode.json(c)` as JSON, with credentials left out:
    /// provider `settings`, `options` and `headers` keys that carry a secret
    /// (not an `{env:...}` reference), at any depth (`options.headers`); the
    /// same in MCP `environment`, `headers` and `oauth`; secrets inside an MCP
    /// server's arguments (`--api-key X`) and URL (`?token=`); and Mac-only
    /// local MCP servers. Nil when it does not parse as JSONC.
    static func filtered(_ data: Data) -> (Data, Int)? {
        guard var object = parseObject(data) else { return nil }
        var masked = 0
        for key in ["providers", "provider"] {
            guard var providers = object[key] as? [String: Any] else { continue }
            for (id, raw) in providers {
                guard var provider = raw as? [String: Any] else { continue }
                for field in ["settings", "options", "headers"] { masked += dropSecrets(&provider, field) }
                if var models = provider["models"] as? [String: Any] {
                    for (name, rawModel) in models {
                        guard var model = rawModel as? [String: Any] else { continue }
                        for field in ["settings", "options", "headers"] { masked += dropSecrets(&model, field) }
                        models[name] = model
                    }
                    provider["models"] = models
                }
                providers[id] = provider
            }
            object[key] = providers
        }
        masked += editServers(&object) { _, server in
            if isMacOnly(server) { return nil }
            var server = server
            var hidden = 0
            for field in ["environment", "headers", "oauth"] { hidden += dropSecrets(&server, field) }
            // Secrets in values: `--api-key X` in the command, `?token=` in a URL.
            if let command = server["command"] as? [String], let program = command.first {
                let (arguments, masked) = BoxHomeSecretMask.arguments(Array(command.dropFirst()))
                server["command"] = [program] + arguments
                hidden += masked
            }
            if let url = server["url"] as? String {
                let (masked, count) = BoxHomeSecretMask.url(url)
                server["url"] = masked
                hidden += count
            }
            return (server, hidden)
        }
        return BoxHomeStaging.json(object).map { ($0, masked) }
    }

    /// Drops the secret-named keys of `object[field]` whose value is not
    /// an `{env:NAME}` reference, at any depth: OpenCode puts a gateway's
    /// `Authorization` under `options.headers`. Returns how many went.
    private static func dropSecrets(_ object: inout [String: Any], _ field: String) -> Int {
        guard var values = object[field] as? [String: Any] else { return 0 }
        var dropped = 0
        for key in values.keys {
            if secretName(key), isReference(values[key]) == false {
                values[key] = nil
                dropped += 1
            } else {
                dropped += dropSecrets(&values, key)
            }
        }
        object[field] = values
        return dropped
    }

    /// A key that carries a credential: ``BoxHomeStaging/secretName(_:)``,
    /// or any `auth` name but an author (`Helicone-Auth`, `X-Auth`, `oauth`
    /// client settings).
    static func secretName(_ key: String) -> Bool {
        let upper = key.uppercased()
        return BoxHomeStaging.secretName(key) || (upper.contains("AUTH") && upper.contains("AUTHOR") == false)
    }

    /// `{env:NAME}`: the box's own environment fills it.
    static func isReference(_ value: Any?) -> Bool {
        guard let text = value as? String else { return false }
        return BoxHomeStaging.isOpenCodeReference(text)
    }

    /// A local server whose program lives on the Mac.
    static func isMacOnly(_ server: [String: Any]) -> Bool {
        if let url = server["url"] as? String, server["command"] == nil { return MacOnlyCommand.loopbackURL(url) }
        guard let command = server["command"] as? [String], let program = command.first else { return false }
        return BoxMCPReach.macOnly(command: program, arguments: Array(command.dropFirst()))
    }

    /// The local servers a config starts, as programs with their words.
    static func started(_ object: [String: Any]?) -> [BoxMCPBridge.Entry] {
        guard var object else { return [] }
        var entries: [BoxMCPBridge.Entry] = []
        editServers(&object) { name, server in
            if let command = server["command"] as? [String], let program = command.first {
                entries.append(BoxMCPBridge.Entry(name: name, command: program, arguments: Array(command.dropFirst())))
            }
            return (server, 0)
        }
        return entries
    }

    // MARK: MCP servers, either shape

    /// Edits every MCP server of a config: V2 `mcp.servers.<name>` (every
    /// object there) and V1 `mcp.<name>` (an object with a `type`), the
    /// shapes OpenCode 2 reads (`packages/core/src/config/normalize.ts`).
    /// `edit` returns the server to keep and a count, or nil to drop it
    /// (counted as one).
    @discardableResult
    static func editServers(
        _ object: inout [String: Any], _ edit: (String, [String: Any]) -> ([String: Any], Int)?
    ) -> Int {
        guard var mcp = object["mcp"] as? [String: Any] else { return 0 }
        var count = 0
        func apply(_ servers: inout [String: Any], typed: Bool) {
            for (name, raw) in servers {
                guard let server = raw as? [String: Any], typed == false || server["type"] is String else { continue }
                if let (kept, hidden) = edit(name, server) {
                    servers[name] = kept
                    count += hidden
                } else {
                    servers[name] = nil
                    count += 1
                }
            }
        }
        if var native = mcp["servers"] as? [String: Any] {
            apply(&native, typed: false)
            mcp["servers"] = native
        }
        var legacy = mcp.filter { $0.key != "servers" && $0.key != "timeout" }
        apply(&legacy, typed: true)
        for key in mcp.keys where key != "servers" && key != "timeout" { mcp[key] = legacy[key] }
        object["mcp"] = mcp
        return count
    }

    /// Names of every server in a config, and of the local ones whose
    /// program lives on the Mac.
    static func servers(_ object: [String: Any]?) -> (all: [String], macOnly: [String]) {
        guard var object else { return ([], []) }
        var all: [String] = []
        var macOnly: [String] = []
        editServers(&object) { name, server in
            all.append(name)
            if isMacOnly(server) { macOnly.append(name) }
            return (server, 0)
        }
        return (all.sorted(), macOnly.sorted())
    }

    // MARK: The box's files

    /// The files to lay over `home`: rv's config, plugin and context.
    static func files(
        over home: BoxHomeStagingPlan, keys: [OpenCodeStandIn], bridge: BoxMCPBridge.Endpoint?, wall: Wall,
        claudeAgent: Bool = false, chatGPT: OpenCodeChatGPT? = nil
    ) -> [BoxHomeFile] {
        var files: [BoxHomeFile] = []
        if let config = BoxHomeStaging.json(config(user: userConfig(home), keys: keys, chatGPT: chatGPT != nil)) {
            files.append(BoxHomeFile(
                path: configPath, contents: claudeAgent ? BoxOpenCodeClaudeAgent.adding(to: config) : config))
        }
        guard let plugin = try? HostAdapterResources.load(for: .opencode).rendered(rvPath: absentRVBinary) else {
            return files
        }
        files.append(BoxHomeFile(path: pluginPath, contents: Data(plugin.utf8)))
        files.append(BoxHomeFile(path: pluginPackagePath, contents: Data("{\n  \"type\": \"module\"\n}\n".utf8)))
        if let tui = try? HostAdapterResources.loadOpenCodeTui() {
            files.append(BoxHomeFile(path: pluginTuiPath, contents: Data(tui.utf8)))
        }
        var context = context(keys: keys, bridge: bridge, wall: wall)
        if let chatGPT { context["chatgpt"] = chatGPT.context }
        if let context = BoxHomeStaging.json(context) {
            files.append(BoxHomeFile(path: contextPath, contents: context))
        }
        return files
    }

    /// The copied `opencode.json`, with a copied `opencode.jsonc` laid over it
    /// deeply, as OpenCode merges them: a server or provider in one file
    /// stays when the other has its own (both are filtered JSON by now).
    static func userConfig(_ home: BoxHomeStagingPlan) -> [String: Any] {
        func object(_ path: String) -> JSONSpellingValue {
            home.file(path).flatMap { try? JSONSpellingParser.parse($0.contents, maximumDepth: 64) } ?? .object([])
        }
        return foundation(deepMerged(object(configPath), object(configJSONCPath))) as? [String: Any] ?? [:]
    }

    /// `base` with `top` laid over it: objects merge key by key, any other
    /// value (arrays too) is `top`'s.
    static func deepMerged(_ base: JSONSpellingValue, _ top: JSONSpellingValue) -> JSONSpellingValue {
        guard case .object(var entries) = base, case .object(let over) = top else { return top }
        for entry in over {
            if let index = entries.firstIndex(where: { $0.key == entry.key }) {
                entries[index].value = deepMerged(entries[index].value, entry.value)
            } else {
                entries.append(entry)
            }
        }
        return .object(entries)
    }

    /// rv's `opencode.json`: `user` with rv's keys winning. With rv's
    /// ChatGPT sign-in, OpenAI's calls go over plain HTTP: OpenCode's
    /// ChatGPT mode defaults to a WebSocket, which rv's plugin cannot route
    /// to the gateway, and the user's own OpenAI URL and key would route
    /// around it.
    static func config(user: [String: Any], keys: [OpenCodeStandIn], chatGPT: Bool = false) -> [String: Any] {
        var config = user
        var providers = config["providers"] as? [String: Any] ?? [:]
        var legacy = config["provider"] as? [String: Any]
        // rv's route and key (nil: none, the user's taken out too).
        func edit(_ id: String, baseURL: String?, apiKey: String?, transport: String? = nil) {
            var provider = providers[id] as? [String: Any] ?? [:]
            var settings = provider["settings"] as? [String: Any] ?? [:]
            settings["baseURL"] = baseURL
            settings["apiKey"] = apiKey
            if let transport { settings["transport"] = transport }
            provider["settings"] = settings
            providers[id] = provider
            // A V1 `provider.<id>.options` URL would route around the gateway.
            if var old = legacy?[id] as? [String: Any], var options = old["options"] as? [String: Any] {
                options["baseURL"] = nil
                options["apiKey"] = nil
                old["options"] = options
                legacy?[id] = old
            }
        }
        for standIn in keys {
            edit(standIn.key.providerID, baseURL: standIn.baseURL, apiKey: standIn.placeholder)
        }
        if chatGPT { edit("openai", baseURL: nil, apiKey: nil, transport: "http") }
        if providers.isEmpty == false { config["providers"] = providers }
        if let legacy { config["provider"] = legacy }
        // rv's plugin on, whatever this file removed; the V1 list keeps the
        // user's other entries.
        let v1 = (config["plugin"] as? [Any]).map(keptPlugins)
        if let v1 { config["plugin"] = v1 }
        var plugins = (config["plugins"] as? [Any]).map(keptPlugins) ?? []
        if plugins.contains(where: { ($0 as? String) == pluginEntry }) == false { plugins.append(pluginEntry) }
        config["plugins"] = plugins
        // Mac-only servers come back through the plugin as stand-ins.
        editServers(&config) { _, server in isMacOnly(server) ? nil : (server, 0) }
        config["autoupdate"] = nil
        config["update"] = "disable"
        return config
    }

    /// `entries` without rv removals (`-rv`, `-*`) and without rv's own
    /// host plugin files or Mac paths, which never load in the box.
    static func keptPlugins(_ entries: [Any]) -> [Any] {
        entries.filter { entry in
            let spec: String?
            if let text = entry as? String {
                spec = text
            } else if let tuple = entry as? [Any] {
                spec = tuple.first as? String
            } else {
                spec = (entry as? [String: Any])?["package"] as? String
            }
            guard let spec else { return true }
            return removesRV(spec) == false && spec.contains("rv-guard") == false && MacOnlyCommand.matches(spec) == false
        }
    }

    /// A `plugins` entry that turns rv's plugin off.
    static func removesRV(_ spec: String) -> Bool {
        spec == "-rv" || spec == "-*"
    }

    /// `rv-context.json`: box mode, the turn hooks, the keys the box holds
    /// (names only), MCP stand-ins in OpenCode 2's local-server shape, and
    /// where receipts go (the Linux box only).
    static func context(
        keys: [OpenCodeStandIn], bridge: BoxMCPBridge.Endpoint?, wall: Wall
    ) -> [String: Any] {
        var context: [String: Any] = [
            "mode": "box", "wall": wall.rawValue, "turnHook": BoxTurnVerb.hookCommand,
            "startHook": BoxTurnVerb.startHookCommand, "keys": keys.map(\.key.secretName),
        ]
        var mcp: [String: Any] = [:]
        for server in bridge?.entries ?? [] {
            mcp[server.name] = ["type": "local", "command": [server.command] + server.arguments]
        }
        context["mcp"] = mcp
        if wall == .linux { context["receipts"] = guestReceipts }
        return context
    }

    // MARK: The project's own config

    /// The project's config files OpenCode reads (`config.mdx`, "Locations").
    package static let projectConfigFiles = [
        "opencode.json", "opencode.jsonc", ".opencode/opencode.json", ".opencode/opencode.jsonc",
    ]

    /// Whether a config's `plugins` (or V1 `plugin`) list turns rv's
    /// plugin off. An unreadable file says nothing.
    package static func disablesRV(_ data: Data) -> Bool {
        guard let object = parseObject(data) else { return false }
        return ["plugins", "plugin"].contains { key in
            (object[key] as? [Any] ?? []).contains { ($0 as? String).map(removesRV) ?? false }
        }
    }

    // MARK: JSONC

    /// A JSON or JSONC object (comments, trailing commas), as Foundation values.
    static func parseObject(_ data: Data) -> [String: Any]? {
        guard let value = try? JSONSpellingParser.parse(data, maximumDepth: 64, lenient: true) else { return nil }
        return foundation(value) as? [String: Any]
    }

    private static func foundation(_ value: JSONSpellingValue) -> Any {
        switch value {
        case .null: return NSNull()
        case .bool(let flag): return flag
        case .string(let text): return text
        case .number(let spelling):
            if let integer = Int(spelling) { return integer }
            return Double(spelling) ?? spelling
        case .array(let items): return items.map(foundation)
        case .object(let entries):
            var object: [String: Any] = [:]
            for entry in entries { object[entry.key] = foundation(entry.value) }
            return object
        }
    }
}
