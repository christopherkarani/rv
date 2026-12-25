import ArgumentParser
#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif
import Foundation
import RVDomain
import RVHistory
import RVIsolation
import RVPolicy
import RVPresentation
import RVSecrets
import RVTheme

/// One third-party app `rv login` can hold a credential for. The value
/// itself is an ordinary rv secret (Keychain-backed, gateway delivery);
/// a login only adds the provider's name, upstream, and import sources.
struct LoginProvider: Equatable, Sendable {
    var id: String
    var displayName: String
    var secretName: String
    var upstream: String
    var baseURLEnv: String
    var placeholderPrefix = ""
    /// Allow rules a new login is stored with. Nil: the curated defaults
    /// for its name, else read-only.
    var allow: [GatewayAllowance]?
    /// The agent whose model login this is: its sign-in and value checks.
    var agent: BoxAgentLogin?

    static let all: [LoginProvider] = [
        LoginProvider(
            id: "vercel", displayName: "Vercel", secretName: "VERCEL_TOKEN",
            upstream: "https://api.vercel.com", baseURLEnv: "VERCEL_BASE_URL"),
        LoginProvider(
            id: "github", displayName: "GitHub", secretName: "GITHUB_TOKEN",
            upstream: "https://api.github.com", baseURLEnv: "GITHUB_API_URL"),
    ] + BoxAgentLogin.allCases.compactMap(agentLogin) + [anthropic, codexChatGPT].compactMap { $0 }

    /// An Anthropic API key (never a Claude.ai login: Claude signs in inside
    /// the box). OpenCode boxes use it; stored with the curated model-API
    /// rules for its name, pinned to Anthropic's host.
    static let anthropic: LoginProvider? = KnownSecretDefaults.gateway(for: "ANTHROPIC_API_KEY").map { gateway in
        LoginProvider(
            id: "anthropic", displayName: "Anthropic API key", secretName: "ANTHROPIC_API_KEY",
            upstream: gateway.upstream, baseURLEnv: gateway.baseURLEnv, placeholderPrefix: gateway.placeholderPrefix,
            allow: gateway.allow)
    }

    /// Where an API key pasted for OpenCode goes: `sk-ant-` is Anthropic's,
    /// any other `sk-` OpenAI's (stored as Codex's key, `OPENAI_API_KEY`).
    static func openCodeKey(_ value: Data) -> LoginProvider? {
        String(decoding: value, as: UTF8.self).hasPrefix("sk-ant-") ? anthropic : agentLogin(.codex)
    }

    /// Pi's provider keys: connected by name (`rv auth groq login`),
    /// kept out of `rv auth`, which lists app and agent logins.
    static let pi: [LoginProvider] = piKeys(after: all)

    /// One login per Pi provider key rv routes (`rv auth groq login`),
    /// pinned to the provider's host with Pi's model paths only. A key
    /// another login already holds (OpenAI for Codex, Gemini for agy) is
    /// left to that login.
    static func piKeys(after logins: [LoginProvider]) -> [LoginProvider] {
        var taken = Set(logins.map(\.secretName) + ["VERCEL_TOKEN", "GITHUB_TOKEN"])
        return LoginPiSignIn.routes().compactMap { route in
            guard taken.insert(route.provider.variable).inserted else { return nil }
            return LoginProvider(
                id: route.provider.profileID, displayName: route.provider.displayName,
                secretName: route.provider.variable, upstream: route.upstream.absoluteString,
                baseURLEnv: route.baseURLEnv, placeholderPrefix: route.placeholderPrefix, allow: route.provider.allow)
        }
    }

    /// Codex's ChatGPT sign-in, held by rv and refreshed by it. Listed and
    /// checked like the others; `rv auth codex login` signs it in
    /// (`LoginCodexChatGPT`), never `LoginRun.connect`.
    static let codexChatGPT: LoginProvider? = CodexChatGPTLogin.definition().flatMap { definition in
        guard case .gateway(let binding) = definition.delivery else { return nil }
        return LoginProvider(
            id: "codex-chatgpt", displayName: "Codex (ChatGPT sign-in)", secretName: definition.name,
            upstream: binding.upstream.absoluteString, baseURLEnv: binding.baseURLEnv, allow: binding.allow)
    }

    /// An agent's model login, from its recipe and the shipped provider
    /// profile: the swap is pinned to that provider's own host. Nil when
    /// the shipped catalog does not load.
    static func agentLogin(_ agent: BoxAgentLogin) -> LoginProvider? {
        let recipe = agent.recipe
        guard case .success(let catalog) = ProviderCatalog.shipped,
            let binding = recipe.gatewayBinding(catalog: catalog)
        else { return nil }
        return LoginProvider(
            id: agent.rawValue, displayName: recipe.displayName, secretName: recipe.secretName,
            upstream: binding.upstream.absoluteString, baseURLEnv: binding.baseURLEnv,
            placeholderPrefix: binding.placeholderPrefix, allow: binding.allow, agent: agent)
    }

    static func named(_ raw: String) -> LoginProvider? {
        let key = raw.lowercased()
        return (all + pi).first { $0.id == key || $0.secretName.lowercased() == key }
    }
}

enum LoginRun {
    /// `rv auth codex login`, as an error names the command: the app
    /// first, then the verb (Chris, 2026-12-20). A name that is not a
    /// plain word stays out: `rv auth login`.
    static func spelling(_ provider: String, _ verb: String) -> String {
        let plain = provider.isEmpty == false && provider.count <= 32
            && provider.unicodeScalars.allSatisfy { ("a"..."z").contains($0) || ("0"..."9").contains($0) || $0 == "-" }
        return plain ? "rv auth \(provider) \(verb)" : "rv auth \(verb)"
    }

    struct Row: Encodable, Equatable {
        var provider: String
        var displayName: String
        var secretName: String
        var connected: Bool
        var delivery: String?
        var upstream: String?
        var source: String?
        var profiles: [String]
        var checkOK: Bool?
        var fingerprint: String?
    }

    struct Report: Encodable, Equatable {
        var logins: [Row]
    }

    static func list(
        _ configuration: SecretsConfiguration, profiles: [RuntimeResourceProfile],
        environment: SecretsEnvironment
    ) -> Report {
        let secrets = SecretsRun.list(configuration, profiles: profiles)
        let byName = Dictionary(uniqueKeysWithValues: secrets.secrets.map { ($0.name, $0) })
        let rows = LoginProvider.all.map { provider -> Row in
            guard let secret = byName[provider.secretName] else {
                return Row(
                    provider: provider.id, displayName: provider.displayName,
                    secretName: provider.secretName, connected: false, profiles: [])
            }
            var checkOK: Bool?
            var fingerprint: String?
            if case .success(let checked) = SecretsRun.check(
                configuration, names: [provider.secretName], environment: environment),
                let first = checked.first
            {
                checkOK = first.ok
                fingerprint = first.fingerprint
            }
            return Row(
                provider: provider.id, displayName: provider.displayName,
                secretName: provider.secretName, connected: true,
                delivery: secret.delivery, upstream: secret.upstream,
                source: secret.source, profiles: secret.profiles,
                checkOK: checkOK, fingerprint: fingerprint)
        }
        return Report(logins: rows)
    }

    /// `rv auth`: the header, one row per app (`●` connected, `◐` its
    /// check failed, `○` not connected), then the one login to add.
    static func listText(_ report: Report, ink: Ink = Ink(colorOffPalette), width: Int = 80) -> String {
        guard report.logins.isEmpty == false else {
            return Screen([.header("auth"), .gap, .empty("No logins supported.")]).render(ink, width: width)
        }
        let connected = report.logins.filter(\.connected).count
        var screen = Screen([.header("auth", right: "\(connected) of \(report.logins.count) connected"), .gap])
        screen.blocks.append(.rows(report.logins.map { row -> Screen.Row in
            guard row.connected else {
                return Screen.Row(row.displayName, [
                    Screen.Span("not connected  ", .detail), Screen.Span("rv auth \(row.provider) login", .command),
                ], mark: .off)
            }
            var parts = ["connected", row.delivery ?? ""].filter { $0.isEmpty == false }
            if let checkOK = row.checkOK { parts.append(checkOK ? "ok" : "check failed") }
            if let fingerprint = row.fingerprint { parts.append("fingerprint \(fingerprint)") }
            parts.append("profiles: \(row.profiles.isEmpty ? "-" : row.profiles.joined(separator: ","))")
            return Screen.Row(row.displayName, parts.joined(separator: " · "), tone: .detail,
                              mark: row.checkOK == false ? .watching : .live)
        }))
        if let first = report.logins.first(where: { $0.connected == false }) {
            screen.blocks += [.gap, .next(connected == 0 ? "Connect one" : "Connect another",
                                          command: "rv auth \(first.provider) login")]
        }
        return screen.render(ink, width: width)
    }

    /// Stores `value` as the provider's secret with gateway delivery.
    /// `origin` names where the value came from (imported CLI login,
    /// environment, pasted); it is recorded in the description, never
    /// alongside the value.
    static func connect(
        provider raw: String, value: Data, origin: String, environment: SecretsEnvironment
    ) -> Result<String, CommandFailure> {
        guard let provider = LoginProvider.named(raw) else {
            return .failure(CommandFailure(unknownProvider(raw)))
        }
        let existing: Bool
        switch SecretsRun.configuration(environment) {
        case .failure(let failure): return .failure(failure)
        case .success(let loaded): existing = loaded.secret(named: provider.secretName) != nil
        }
        // Existing secrets keep their stored delivery; `secrets set`
        // only accepts a delivery when the secret is first defined.
        // A new login gets the curated least-privilege allow rules for its
        // name; a provider without curated rules gets read-only, never everything.
        let definition: SecretsRun.Definition? = existing
            ? nil
            : .gateway(
                upstream: provider.upstream, baseURLEnv: provider.baseURLEnv,
                placeholderPrefix: provider.placeholderPrefix,
                allow: provider.allow
                    ?? KnownSecretDefaults.gateway(for: provider.secretName)?.allow ?? [.preset(.readOnly)])
        switch SecretsRun.set(
            name: provider.secretName, value: value, definition: definition, agents: [],
            description: existing ? nil : "\(provider.displayName) login (\(origin))",
            environment: environment, by: .unasked(.keyCommand))
        {
        case .failure(let failure): return .failure(failure)
        case .success(let text):
            return .success("Connected \(provider.displayName) (\(origin)).\n" + text)
        }
    }

    /// Resolves the named logins' secrets. With no names, only the
    /// connected app logins are checked, never the other secrets in
    /// secrets.json (`SecretsRun.check` treats empty names as "all").
    static func check(
        _ configuration: SecretsConfiguration, providers names: [String], environment: SecretsEnvironment
    ) -> Result<[SecretsRun.CheckRow], CommandFailure> {
        let selected = names.isEmpty
            ? LoginProvider.all.map(\.secretName).filter { configuration.secret(named: $0) != nil }
            : names
        guard selected.isEmpty == false else { return .success([]) }
        return SecretsRun.check(configuration, names: selected, environment: environment)
    }

    static func logout(
        provider raw: String, environment: SecretsEnvironment
    ) -> Result<String, CommandFailure> {
        guard let provider = LoginProvider.named(raw) else {
            return .failure(CommandFailure(unknownProvider(raw)))
        }
        return SecretsRun.remove(
            name: provider.secretName, environment: environment, by: .tightening("sign-in removed")
        )
            .map { "Disconnected \(provider.displayName).\n" + $0 }
            .flatMap { text in
                // Git and gh in boxes read the GitHub login's item: they go
                // with it, even when that item is not rv's own (which
                // `remove` leaves in place, and with it these names). One
                // already gone with the login is not reported twice.
                guard provider.id == "github", case .success(let configuration) = SecretsRun.configuration(environment)
                else { return .success(text) }
                var result: Result<String, CommandFailure> = .success(text)
                for name in [BoxGitAccess.secretName, BoxGitHubAPI.secretName]
                where configuration.secret(named: name) != nil {
                    result = result.flatMap { text in
                        SecretsRun.remove(name: name, environment: environment, by: .tightening("sign-in removed"))
                            .map { text + $0 }
                    }
                }
                return result
            }
    }

    static func unknownProvider(_ raw: String) -> String {
        let known = LoginProvider.all.map(\.id).joined(separator: ", ")
        return "\(DisplayedText.field(raw)) is not a login rv knows (supported: \(known))"
    }

    /// The token inside Vercel CLI's `auth.json` (`{"token": "…"}`), or nil.
    static func vercelAuthToken(_ data: Data) -> Data? {
        guard let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
            let token = object["token"] as? String
        else { return nil }
        let trimmed = token.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.isEmpty == false else { return nil }
        return Data(trimmed.utf8)
    }

    /// Places an existing Vercel CLI login may live, most specific first.
    static func vercelAuthFiles(home: URL) -> [URL] {
        [
            home.appendingPathComponent(".local/share/com.vercel.cli/auth.json"),
            home.appendingPathComponent("Library/Application Support/com.vercel.cli/auth.json"),
            home.appendingPathComponent(".vercel/auth.json"),
        ]
    }
}

/// Where a provider's existing credential is found on this machine.
/// Returns the value plus a short origin label; nil means “ask the user”.
enum LoginAcquire {
    static func value(
        provider: LoginProvider, home: URL, variables: [String: String]
    ) -> (value: Data, origin: String)? {
        if let agent = provider.agent { return agentValue(agent.recipe, variables: variables) }
        if PiProviders.variables.contains(provider.secretName), let raw = variables[provider.secretName],
            let value = BoxAgentLogin.pi.recipe.acceptedValue(raw)
        {
            return (Data(value.utf8), "imported from $\(provider.secretName)")
        }
        switch provider.id {
        case "vercel":
            if let token = variables["VERCEL_TOKEN"], isRealToken(token) {
                return (Data(token.utf8), "imported from $VERCEL_TOKEN")
            }
            for file in LoginRun.vercelAuthFiles(home: home) {
                if let data = try? Data(contentsOf: file), let token = LoginRun.vercelAuthToken(data),
                    isRealToken(String(decoding: token, as: UTF8.self))
                {
                    return (token, "imported from Vercel CLI login")
                }
            }
            return nil
        case "github":
            for variable in ["GH_TOKEN", "GITHUB_TOKEN"] {
                if let token = variables[variable], isRealToken(token) {
                    return (Data(token.utf8), "imported from $\(variable)")
                }
            }
            if let token = ghAuthToken(variables: variables), isRealToken(String(decoding: token, as: UTF8.self)) {
                return (token, "imported from gh CLI login")
            }
            return nil
        default:
            return nil
        }
    }

    /// An agent login is never imported from the agent's own files or
    /// Keychain entry (`userSessionFiles`): rv's session is its own. Only an
    /// API key in rv's own environment is taken, and only if it looks like one.
    static func agentValue(_ recipe: AgentLoginRecipe, variables: [String: String]) -> (value: Data, origin: String)? {
        guard case .apiKey(let names) = recipe.signIn else { return nil }
        for name in names where pointsElsewhere(name, variables: variables) == false {
            if let raw = variables[name], let value = recipe.acceptedValue(raw) {
                return (Data(value.utf8), "imported from $\(name)")
            }
        }
        return nil
    }

    /// Whether the shell sends `name`'s key to another host than the one rv
    /// pins it to (`OPENAI_BASE_URL` at OpenRouter or a proxy): that key
    /// belongs to that host, and rv would send it to OpenAI or Anthropic.
    /// It is asked for instead of imported.
    static func pointsElsewhere(_ name: String, variables: [String: String]) -> Bool {
        let pinned = ["OPENAI_API_KEY": ("OPENAI_BASE_URL", "api.openai.com"),
                      "ANTHROPIC_API_KEY": ("ANTHROPIC_BASE_URL", "api.anthropic.com")]
        guard let (variable, host) = pinned[name],
            let base = variables[variable]?.trimmingCharacters(in: .whitespaces), base.isEmpty == false
        else { return false }
        return URL(string: base)?.host?.lowercased() != host
    }

    /// Non-empty and not an rv gateway placeholder. Inside an rv-launched
    /// shell the token variables hold `rvph_` placeholders; storing one
    /// would overwrite the real credential with a worthless value.
    static func isRealToken(_ token: String) -> Bool {
        token.isEmpty == false && token.contains("rvph_") == false
    }

    /// `gh auth token` from the installed GitHub CLI, bounded and silent.
    static func ghAuthToken(variables: [String: String]) -> Data? {
        let searched = LoginAgentSignIn.searchDirectories(path: variables["PATH"] ?? "")
        guard let gh = searched.lazy.map({ ($0 as NSString).appendingPathComponent("gh") })
            .first(where: { access($0, X_OK) == 0 })
        else { return nil }
        let process = Process()
        process.executableURL = URL(fileURLWithPath: gh)
        process.arguments = ["auth", "token"]
        process.environment = variables
        process.standardInput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        let pipe = Pipe()
        process.standardOutput = pipe
        guard (try? process.run()) != nil else { return nil }
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        guard process.terminationStatus == 0 else { return nil }
        let token = String(decoding: data, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
        guard token.isEmpty == false else { return nil }
        return Data(token.utf8)
    }
}

struct Login: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "login",
        abstract: "Log in to apps once; agents use the credential through rv.",
        subcommands: [LoginList.self, LoginCheck.self, LoginConnect.self, LoginLogout.self],
        defaultSubcommand: LoginList.self
    )
}

struct LoginList: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "list", abstract: "Show which app logins rv holds and whether they resolve.")

    @OptionGroup var format: FormatFlags

    func run() throws {
        let ctx = CommandContext.current(command: "login list", format: format)
        let environment = SecretsEnvironment.live(home: try ctx.requireHome())
        switch SecretsRun.configuration(environment) {
        case .failure(let failure):
            try ctx.failError("\(failure.message)")
        case .success(let configuration):
            let report = LoginRun.list(
                configuration, profiles: SecretsRun.profiles(environment), environment: environment)
            ctx.writeStdout(ctx.explicitRobot ? SecretsRun.robotJSON(report) : LoginRun.listText(
                report, ink: Ink(ctx.appearance.palette), width: terminalColumns(isTerminal: CLIProcess.stdoutIsTTY())))
        }
    }
}

struct LoginCheck: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "check", abstract: "Resolve app logins and show fingerprints, never values.")

    @Argument(help: "Providers (vercel, github, codex, agy). Default: all connected.") var providers: [String] = []
    @OptionGroup var format: FormatFlags

    func run() throws {
        let ctx = CommandContext.current(command: "login check", format: format)
        let environment = SecretsEnvironment.live(home: try ctx.requireHome())
        var names: [String] = []
        for raw in providers {
            guard let provider = LoginProvider.named(raw) else {
                try ctx.failError("\(LoginRun.unknownProvider(raw))")
            }
            names.append(provider.secretName)
        }
        let rows: [SecretsRun.CheckRow]
        switch SecretsRun.configuration(environment).flatMap({
            LoginRun.check($0, providers: names, environment: environment)
        }) {
        case .failure(let failure): try ctx.failError("\(failure.message)")
        case .success(let checked): rows = checked
        }
        let text = ctx.explicitRobot
            ? SecretsRun.robotJSON(rows)
            : (rows.isEmpty ? "No app logins connected.\n" : SecretsRun.checkText(rows))
        if rows.allSatisfy(\.ok) {
            ctx.writeStdout(text)
        } else {
            try ctx.emit(stdout: text, exitCode: 1)
        }
    }
}

struct LoginConnect: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "connect",
        abstract: "Connect an app login: import the existing CLI login, or paste a token.",
        discussion: """
            rv first looks for a login you already have (the provider's CLI
            auth file, its token environment variable, or `gh auth token`).
            Agent logins are rv's own: `rv auth codex login` signs in to
            ChatGPT in rv's own folder; rv never reads Codex's own login
            files. Claude is not connected here: it signs in inside the
            box when you run `rv claude`, and rv never holds that login.
            If none is found, the token is read from a hidden prompt, or
            from stdin when piped:
              rv auth vercel login
              printf %s "$VERCEL_TOKEN" | rv auth vercel login --stdin
            The value is stored in the Keychain (macOS) or the Secret
            Service keyring through secret-tool (Linux) as the provider's
            secret with gateway delivery; agents receive a placeholder,
            never it.
            """
    )

    @Argument(help: "Provider: vercel, github, codex, agy, pi, or a model provider Pi uses (anthropic, groq, ...).")
    var provider: String
    @Flag(name: .customLong("stdin"), help: "Skip importing; read the token from stdin (hidden prompt on a terminal).")
    var readStdin = false
    @Flag(name: .customLong("api-key"), help: "Codex: hold an OpenAI API key instead of the ChatGPT sign-in.")
    var apiKey = false
    @Flag(name: .customLong("device-code"), help: "Codex: sign in with a device code (automatic over ssh).")
    var deviceCode = false
    @Option(name: .customLong("resource-profile"), help: "Wire the secret into this runtime profile (see `rv init`).")
    var profile: String?

    func validate() throws {
        if BoxAgentLogin(agentName: provider) == .pi {
            if apiKey || deviceCode || readStdin || profile != nil {
                throw ValidationError("rv auth pi login takes no flags; it asks which provider's key to hold")
            }
            return
        }
        if let agent = BoxAgentLogin(agentName: provider), agent.recipe.holdsLogin == false {
            throw ValidationError(ClaudeSignInWords.loginRefusal)
        }
        guard let known = LoginProvider.named(provider) else {
            throw ValidationError(LoginRun.unknownProvider(provider))
        }
        if apiKey || deviceCode, known.agent != .codex, known.id != "codex-chatgpt" {
            throw ValidationError("--api-key and --device-code are for codex")
        }
    }

    /// `rv auth codex login` (or `codex-chatgpt`) signs in to ChatGPT
    /// unless an API key was asked for, by flag or by piping one in.
    static func signsInToChatGPT(provider: LoginProvider, apiKey: Bool, readStdin: Bool) -> Bool {
        if provider.id == "codex-chatgpt" { return true }
        return provider.agent == .codex && apiKey == false && readStdin == false
    }

    func run() throws {
        let ctx = CommandContext.current(command: "login connect", json: false, robot: false, plain: true, noColor: true)
        let home = try ctx.requireHome()
        let environment = SecretsEnvironment.live(home: home)
        if BoxAgentLogin(agentName: provider) == .pi {
            // Why nothing was stored is said on the way.
            guard LoginPiSignIn.run(home: home, forced: true, say: { ctx.writeStderr($0) }) else { throw ExitCode(1) }
            return
        }
        guard let known = LoginProvider.named(provider) else {
            try ctx.fail("\(LoginRun.spelling(provider, "login")): \(LoginRun.unknownProvider(provider))\n")
        }
        if let profile {
            switch RuntimeResourcePolicyStore.load(from: environment.configDirectory) {
            case .failure(let error):
                try ctx.fail("\(LoginRun.spelling(provider, "login")): \(RuntimeResourcePolicyFile.message(error))\n")
            case .success(let policy):
                if policy.profiles.contains(where: { $0.id == profile }) == false {
                    try ctx.fail(
                        "\(LoginRun.spelling(provider, "login")): profile \(DisplayedText.field(profile)) does not exist; run `rv init` to create it\n")
                }
            }
        }
        if LoginConnect.signsInToChatGPT(provider: known, apiKey: apiKey, readStdin: readStdin) {
            let atTerminal = isatty(STDIN_FILENO) == 1 && isatty(STDERR_FILENO) == 1
            switch LoginCodexChatGPT.connect(
                environment: environment, deviceCode: deviceCode, atTerminal: atTerminal, say: { ctx.writeStderr($0) })
            {
            case .failure(let failure): try ctx.fail("\(LoginRun.spelling(provider, "login")): \(failure.message)\n")
            case .success(var text):
                if let profile {
                    switch InitRun.attachSecret(
                        CodexChatGPTLogin.secretName, profileID: profile, configDirectory: environment.configDirectory)
                    {
                    case .failure(let failure):
                        text += "warning: stored but not wired into profile \(DisplayedText.field(profile)): \(failure.message)\n"
                    case .success(true):
                        text += "Wired \(CodexChatGPTLogin.secretName) into profile \(DisplayedText.field(profile)).\n"
                    case .success(false):
                        break
                    }
                }
                ctx.writeStdout(text)
            }
            return
        }
        let acquired: (value: Data, origin: String)?
        if let agent = known.agent {
            let atTerminal = isatty(STDIN_FILENO) == 1 && isatty(STDERR_FILENO) == 1
            let variables = ProcessInfo.processInfo.environment
            if atTerminal, readStdin == false, let ask = KeyFirstRun.Ask(agent),
                LoginAgentSignIn.step(agent.recipe, readStdin: false, atTerminal: true, variables: variables) == .prompt
            {
                // The same wait `rv agy`'s first run has.
                guard let secret = KeyFirstRun.live(ask, environment: environment, launching: false) else { throw ExitCode(1) }
                if let profile, case .failure(let failure) = InitRun.attachSecret(
                    secret, profileID: profile, configDirectory: environment.configDirectory)
                {
                    ctx.writeStderr("warning: stored but not wired into profile \(DisplayedText.field(profile)): \(failure.message)\n")
                }
                return
            }
            switch LoginAgentSignIn.acquire(
                agent.recipe, readStdin: readStdin, atTerminal: atTerminal,
                variables: ProcessInfo.processInfo.environment,
                prompt: { SecretsRun.readValue(name: known.secretName, stdinIsTTY: isatty(STDIN_FILENO) == 1) },
                say: { ctx.writeStderr($0) })
            {
            case .failure(let failure):
                try ctx.fail("\(LoginRun.spelling(provider, "login")): \(failure.message)\n")
            case .success(let found): acquired = found
            }
        } else if readStdin {
            acquired = SecretsRun.readValue(name: known.secretName, stdinIsTTY: isatty(STDIN_FILENO) == 1)
                .map { (value: $0, origin: "pasted token") }
        } else if let found = LoginAcquire.value(
            provider: known, home: URL(fileURLWithPath: home.rawValue), variables: ProcessInfo.processInfo.environment)
        {
            acquired = found
        } else {
            acquired = SecretsRun.readValue(name: known.secretName, stdinIsTTY: isatty(STDIN_FILENO) == 1)
                .map { (value: $0, origin: "pasted token") }
        }
        guard let acquired, acquired.value.isEmpty == false else {
            try ctx.fail("\(LoginRun.spelling(provider, "login")): no token found for \(known.displayName); log in with its CLI first, or paste one\n")
        }
        switch LoginRun.connect(
            provider: provider, value: acquired.value, origin: acquired.origin, environment: environment)
        {
        case .failure(let failure): try ctx.fail("\(LoginRun.spelling(provider, "login")): \(failure.message)\n")
        case .success(var text):
            if known.id == "github" { BoxGitHubPickup.clearDeclined(configDirectory: environment.configDirectory) }
            if let profile {
                switch InitRun.attachSecret(
                    known.secretName, profileID: profile, configDirectory: environment.configDirectory)
                {
                case .failure(let failure):
                    text += "warning: stored but not wired into profile \(DisplayedText.field(profile)): \(failure.message)\n"
                case .success(true):
                    text += "Wired \(DisplayedText.field(known.secretName)) into profile \(DisplayedText.field(profile)).\n"
                case .success(false):
                    break
                }
            }
            ctx.writeStdout(text)
        }
    }
}

struct LoginLogout: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "logout", abstract: "Remove an app login: its definition and rv-stored Keychain value. Claude: signs out every box.")

    @Argument(help: "Provider: vercel, github, claude, codex or agy.") var provider: String

    func run() throws {
        let ctx = CommandContext.current(command: "login logout", json: false, robot: false, plain: true, noColor: true)
        let environment = SecretsEnvironment.live(home: try ctx.requireHome())
        var text = ""
        // Claude: its own login in the boxes' shared folder, and any token
        // an earlier rv kept.
        if BoxAgentLogin(agentName: provider) == .claude {
            switch BoxClaudeLoginHost.logout(environment: environment) {
            case .failure(let failure): try ctx.fail("\(LoginRun.spelling(provider, "logout")): \(failure.message)\n")
            case .success(let line): ctx.writeStdout(line)
            }
            return
        }
        // Codex: both the ChatGPT sign-in and an API key go.
        let known = LoginProvider.named(provider)
        if known?.agent == .codex || known?.id == "codex-chatgpt" {
            switch LoginCodexChatGPT.logout(environment: environment) {
            case .failure(let failure): try ctx.fail("\(LoginRun.spelling(provider, "logout")): \(failure.message)\n")
            case .success(let line): text += line ?? ""
            }
            var apiKeyHeld = false
            if case .success(let configuration) = SecretsRun.configuration(environment) {
                apiKeyHeld = configuration.secret(named: BoxAgentLogin.codex.recipe.secretName) != nil
            }
            if known?.id == "codex-chatgpt" || apiKeyHeld == false {
                ctx.writeStdout(text.isEmpty ? "No Codex login was connected.\n" : text)
                return
            }
        }
        switch LoginRun.logout(provider: provider, environment: environment) {
        case .failure(let failure): try ctx.fail("\(LoginRun.spelling(provider, "logout")): \(failure.message)\n")
        case .success(let line):
            if known?.id == "github" { BoxGitHubPickup.markDeclined(configDirectory: environment.configDirectory) }
            ctx.writeStdout(text + line)
        }
    }
}
