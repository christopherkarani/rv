import Foundation
import RVSecrets

/// An agent CLI that runs in rv's boxes, and how its model login reaches
/// the box (plan piece 3.1).
///
/// Codex and Antigravity: rv keeps the login in its key store and gives the
/// box only a placeholder and a base URL pointing at rv's gateway. Claude:
/// Claude Code signs itself in inside the box and keeps its own login
/// there; rv never reads, keeps or swaps it (Anthropic's terms bar
/// developers from collecting, storing or intermediating Claude.ai
/// credentials; see `docs/plans/box-logins-spike.md`). rv never reads any
/// agent's own login on the Mac (`userSessionFiles`). OpenCode: rv hands
/// the box every model API key it holds that OpenCode can use, each as a
/// placeholder (``OpenCodeProviderKey``); sign-ins OpenCode does itself
/// (ChatGPT, Copilot, Claude Agent) stay inside the box.
public enum BoxAgentLogin: String, Sendable, CaseIterable, Equatable {
    case claude
    case codex
    case agy
    case opencode
    /// Pi (`@earendil-works/pi-coding-agent`): many providers, so rv stages
    /// every Pi-usable key it holds (``PiProviders``), not one login.
    case pi

    /// The agent named by an `rv box <agent>` word or an executable's basename.
    public init?(agentName: String) {
        switch agentName.lowercased() {
        case "claude", "claude-code": self = .claude
        case "codex": self = .codex
        case "agy", "antigravity": self = .agy
        case "opencode", "open-code": self = .opencode
        case "pi": self = .pi
        default: return nil
        }
    }

    public var recipe: AgentLoginRecipe {
        switch self {
        case .claude: .claude
        case .codex: .codex
        case .agy: .agy
        case .opencode: .opencode
        case .pi: .pi
        }
    }
}

/// How rv gets, holds and hands over one agent's login. A value: the
/// imperative parts (running the sign-in, the key store, the gateway) read it.
public struct AgentLoginRecipe: Sendable, Equatable {
    public enum SignIn: Sendable, Equatable {
        /// The agent runs its own sign-in inside the box and keeps the login
        /// there (``BoxClaudeLogin``). rv holds nothing and leases nothing.
        case insideBox
        /// An API key: imported from one of these variables of rv's own
        /// environment, else pasted.
        case apiKey(importFrom: [String])
    }

    public let agent: BoxAgentLogin
    public let displayName: String
    /// `ProviderCatalog` profile whose credential this login fills.
    public let providerID: String
    /// The secret's name: also the variable the box reads its placeholder
    /// from. For an `insideBox` login, the name an earlier rv kept the
    /// login under, so it can be removed (``holdsLogin`` is false).
    public let secretName: String
    public let signIn: SignIn
    /// What a pasted value must start with, so a stray line is never stored.
    public let valuePrefix: String?
    /// Home-relative files holding the agent's own login on the Mac. rv
    /// never reads them; tests hold every reader in this lane to that.
    public let userSessionFiles: [String]
    /// One line said before the sign-in runs.
    public let signInIntro: String
    /// What the placeholder may be spent on at the provider's host: the
    /// model calls the CLI makes, never every method and path.
    public let allow: [GatewayAllowance]

    static func rule(_ methods: Set<String>, _ path: String) -> GatewayAllowance {
        .rule(GatewayAccessRule(methods: methods, path: path, query: [:]))
    }

    /// Whether rv keeps this login and leases it to boxes as a placeholder.
    public var holdsLogin: Bool { signIn != .insideBox }

    static let claude = AgentLoginRecipe(
        agent: .claude, displayName: "Claude", providerID: "",
        secretName: "CLAUDE_CODE_OAUTH_TOKEN",
        signIn: .insideBox,
        valuePrefix: nil,
        userSessionFiles: [".claude/.credentials.json"],
        signInIntro: "> Claude will ask you to sign in, once. Every box on this Mac shares it.",
        allow: [])

    /// Codex with an API key. The ChatGPT sign-in path (`CodexChatGPTLogin`)
    /// waits on the OpenAI terms decision in the spike doc.
    static let codex = AgentLoginRecipe(
        agent: .codex, displayName: "Codex (OpenAI API key)", providerID: "openai",
        secretName: "OPENAI_API_KEY",
        signIn: .apiKey(importFrom: ["OPENAI_API_KEY"]),
        valuePrefix: "sk-",
        userSessionFiles: [".codex/auth.json"],
        signInIntro: "rv holds one OpenAI API key for Codex boxes; boxes get a placeholder.",
        allow: KnownSecretDefaults.modelAPI)

    /// Antigravity with a Gemini API key. Google's terms bar its OAuth
    /// tokens outside the official runtime (spike doc), so no sign-in here.
    static let agy = AgentLoginRecipe(
        agent: .agy, displayName: "Antigravity (Gemini API key)", providerID: "gemini",
        secretName: "GEMINI_API_KEY",
        signIn: .apiKey(importFrom: ["GEMINI_API_KEY"]),
        valuePrefix: nil,
        userSessionFiles: [],
        signInIntro: "Antigravity signs in with a Gemini API key only: Google's terms keep its Google sign-in inside "
            + "Antigravity itself. rv holds the key; boxes get a placeholder.",
        allow: [AgentLoginRecipe.rule(["GET", "POST"], "/v1beta/**"), AgentLoginRecipe.rule(["GET", "POST"], "/v1/**")])

    /// OpenCode with the model API keys rv holds (``OpenCodeProviderKey``),
    /// not one login of its own: no provider profile, so `rv login` lists
    /// none for it. The first run takes an OpenAI or Anthropic API key
    /// (`sk-` / `sk-ant-`), never a Claude.ai login.
    static let opencode = AgentLoginRecipe(
        agent: .opencode, displayName: "OpenCode (an OpenAI or Anthropic API key)", providerID: "",
        secretName: "",
        signIn: .apiKey(importFrom: ["ANTHROPIC_API_KEY", "OPENAI_API_KEY"]),
        valuePrefix: "sk-",
        userSessionFiles: [".local/share/opencode/auth.json", ".local/share/opencode/opencode.db"],
        signInIntro: "OpenCode uses the API keys rv holds. Paste an OpenAI or Anthropic API key; "
            + "rv holds it and boxes get a placeholder.",
        allow: [])

    /// Pi on the API keys rv holds for its providers. No single provider
    /// or secret: `providerID` and `secretName` are empty, so no one login
    /// is bound or listed for it; each key is its provider's own secret
    /// (``PiProviders``), imported from that provider's variable or pasted.
    /// Pi's own sign-ins (`/login`) happen inside the box and rv holds none.
    static let pi = AgentLoginRecipe(
        agent: .pi, displayName: "Pi (API keys)", providerID: "",
        secretName: "",
        signIn: .apiKey(importFrom: PiProviders.variables),
        valuePrefix: nil,
        userSessionFiles: [],
        signInIntro: "Pi runs on the API keys rv holds; boxes get placeholders. Sign-ins stay inside the box (/login).",
        allow: [])

    /// The pasted or imported value trimmed, or nil when it is not a
    /// credential of this login: empty, multi-line, not printable ASCII,
    /// an rv placeholder, or missing the expected prefix. Always nil for a
    /// login rv does not hold: there is nothing to paste.
    public func acceptedValue(_ raw: String) -> String? {
        guard holdsLogin else { return nil }
        let text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard (16...8_192).contains(text.utf8.count),
            text.utf8.allSatisfy({ (0x21...0x7E).contains($0) }),
            text.contains("rvph_") == false
        else { return nil }
        if let valuePrefix, text.hasPrefix(valuePrefix) == false { return nil }
        // Another provider's key in OpenAI's `sk-` shape would be sent to
        // api.openai.com, the only host an `sk-` login is pinned to.
        if valuePrefix == "sk-", Self.otherProvidersSKPrefixes.contains(where: text.hasPrefix) { return nil }
        return text
    }

    /// `sk-` keys that are not OpenAI's or Anthropic's: OpenRouter.
    static let otherProvidersSKPrefixes = ["sk-or-"]

    /// The gateway delivery this login is stored with: the profile
    /// credential's upstream, base-URL variable and placeholder prefix, and
    /// this recipe's allow rules. The swap is pinned to that one host. Nil
    /// for a login rv does not hold.
    public func gatewayBinding(
        catalog: ProviderCatalog
    ) -> SecretGatewayBinding? {
        guard holdsLogin, let profile = catalog.profile(id: providerID),
            let credential = profile.credentials.first(where: { $0.variable == secretName }),
            let endpoint = profile.endpoint(named: credential.endpoint)
        else { return nil }
        return SecretGatewayBinding(
            upstream: endpoint.upstream, baseURLEnv: credential.baseURLEnv,
            placeholderPrefix: credential.placeholderPrefix, surfaces: endpoint.surfaces, allow: allow)
    }
}

/// What the box needs for one login at launch: the placeholder the lease
/// minted and the gateway base URL the box reaches rv through.
public struct BoxLoginStage: Sendable, Equatable {
    /// What the placeholder stands for.
    public enum Credential: Sendable, Equatable {
        /// An API key, read by the agent from its variable.
        case keyOrToken
        /// Codex's ChatGPT sign-in: the placeholder is the access token in
        /// the box's `auth.json`; `refreshPlaceholder` is a placeholder no
        /// gateway knows, so a refresh the box tries spends nothing.
        case codexChatGPT(account: CodexChatGPTLogin.Account, refreshPlaceholder: String, now: Date)
    }

    public let agent: BoxAgentLogin
    /// `<prefix>rvph_<hex>`: worthless outside the gateway that minted it.
    public let placeholder: String
    /// `http://127.0.0.1:<port>/s/<NAME>`.
    public let baseURL: String
    public let credential: Credential

    public init(agent: BoxAgentLogin, placeholder: String, baseURL: String, credential: Credential = .keyOrToken) {
        self.agent = agent
        self.placeholder = placeholder
        self.baseURL = baseURL
        self.credential = credential
    }

    /// Box home files the agent needs to use the placeholder, laid over
    /// the user's own staged settings (`existing`, home-relative path to
    /// bytes, from `BoxHomeStaging`). Codex and Antigravity read their model
    /// provider from a settings file, not the environment; Claude needs none.
    func files(over existing: [String: Data]) -> [BoxHomeFile] {
        switch agent {
        case .claude:
            return []
        case .codex:
            let user = existing[CodexConfigFile.path].map { String(decoding: $0, as: UTF8.self) } ?? ""
            if case .codexChatGPT(let account, let refreshPlaceholder, let now) = credential {
                guard let auth = CodexChatGPTLogin.boxAuthFile(
                    accessPlaceholder: placeholder, refreshPlaceholder: refreshPlaceholder, account: account, now: now)
                else { return [] }
                return [
                    BoxHomeFile(
                        path: CodexConfigFile.path,
                        contents: Data(CodexChatGPTLogin.boxConfig(user: user, baseURL: baseURL).utf8)),
                    BoxHomeFile(path: CodexChatGPTLogin.boxAuthPath, contents: auth),
                ]
            }
            return [BoxHomeFile(
                path: CodexConfigFile.path,
                contents: Data(CodexConfigFile.routed(user, baseURL: baseURL, keyVariable: "OPENAI_API_KEY").utf8))]
        case .pi:
            // Pi's routing is per provider, laid over the home by `BoxPiHome`.
            return []
        case .agy:
            let path = ".gemini/antigravity-cli/settings.json"
            var object = existing[path].flatMap { (try? JSONSerialization.jsonObject(with: $0)) as? [String: Any] } ?? [:]
            object["modelProvider"] = "gemini"
            guard let data = try? JSONSerialization.data(withJSONObject: object, options: [.prettyPrinted, .sortedKeys])
            else { return [] }
            return [BoxHomeFile(path: path, contents: data)]
        case .opencode:
            // Its keys go into opencode.json with the rest of rv's settings (``BoxOpenCodeHome``).
            return []
        }
    }
}

/// Codex's `~/.codex/config.toml` in the box: the user's own file with
/// rv's model provider laid over it. Top-level keys must precede every
/// table in TOML, so rv's `model_provider` line goes first and its table
/// last; the user's lines that would fight it are dropped.
enum CodexConfigFile {
    static let path = ".codex/config.toml"
    static let providerID = "rv"
    /// Top-level keys rv owns in the box; a user value would route around the gateway.
    static let ownedKeys: Set<String> = [
        "model_provider", "openai_base_url", "chatgpt_base_url", "cli_auth_credentials_store", "forced_login_method",
    ]

    /// `keyVariable` nil: the provider uses Codex's own sign-in
    /// (`requires_openai_auth`), not a key variable. `topLevel` lines go
    /// with rv's `model_provider` line, ahead of every table.
    static func routed(_ user: String, baseURL: String, keyVariable: String?, topLevel: [String] = []) -> String {
        var kept: [String] = []
        var table: String?
        var skippingTable = false
        for line in user.split(separator: "\n", omittingEmptySubsequences: false).map(String.init) {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            if trimmed.hasPrefix("[") {
                table = trimmed
                skippingTable = trimmed.hasPrefix("[model_providers.\(providerID)]")
                    || trimmed.hasPrefix("[model_providers.\(providerID).")
                if skippingTable { continue }
            }
            if skippingTable { continue }
            if table == nil, let key = tomlKey(trimmed), ownedKeys.contains(key) { continue }
            kept.append(line)
        }
        while kept.last?.isEmpty == true { kept.removeLast() }
        var lines = [
            "# Set by rv for this box: model calls go through rv's gateway, which adds the real key.",
            "model_provider = \(tomlString(providerID))",
        ] + topLevel
        if kept.isEmpty == false { lines += [""] + kept }
        lines += [
            "",
            "[model_providers.\(providerID)]",
            "name = \"OpenAI through rv\"",
            "base_url = \(tomlString(baseURL))",
            keyVariable.map { "env_key = \(tomlString($0))" } ?? "requires_openai_auth = true",
            "wire_api = \"responses\"",
        ]
        return lines.joined(separator: "\n") + "\n"
    }

    /// The bare key of a `key = value` line, or nil.
    static func tomlKey(_ line: String) -> String? {
        guard line.hasPrefix("#") == false, let equals = line.firstIndex(of: "=") else { return nil }
        let key = line[..<equals].trimmingCharacters(in: .whitespaces)
        return key.isEmpty ? nil : key.trimmingCharacters(in: CharacterSet(charactersIn: "\"'"))
    }

    static func tomlString(_ value: String) -> String {
        "\"" + value.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "\"", with: "\\\"") + "\""
    }
}
