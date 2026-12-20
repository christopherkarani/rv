import Foundation
import Testing
import RVDomain
@testable import RVIsolation

/// `rv pi`: Pi in the box on every key rv holds that Pi can use.
@Suite("Box Pi")
struct BoxPiTests {
    static let anthropic = "sk-ant-rvph_" + String(repeating: "a", count: 32)
    static let groq = "gsk_rvph_" + String(repeating: "b", count: 32)
    static let openai = "sk-rvph_" + String(repeating: "c", count: 32)
    static let lease = [
        "ANTHROPIC_API_KEY": anthropic, "ANTHROPIC_BASE_URL": "http://127.0.0.1:4400/s/ANTHROPIC_API_KEY",
        "GROQ_API_KEY": groq, "GROQ_BASE_URL": "http://127.0.0.1:4400/s/GROQ_API_KEY",
        "OPENAI_API_KEY": openai, "OPENAI_BASE_URL": "http://127.0.0.1:4400/s/OPENAI_API_KEY",
    ]

    static func catalog() throws -> ProviderCatalog { try ProviderCatalog.shipped.get() }

    static func source(_ files: [String: String] = [:]) -> BoxHomeSource {
        BoxHomeSource(
            readFile: { files[$0].map { Data($0.utf8) } },
            listTree: { root in files.keys.filter { $0.hasPrefix(root + "/") } })
    }

    static func plan(
        lease: [String: String] = lease, files: [String: String] = [:], bridge: BoxMCPBridge.Endpoint? = nil,
        package: String? = "export default function () {}\n"
    ) throws -> BoxAgentLaunchPlan {
        var input = BoxAgentLaunchPlan.Input(
            agent: .pi, login: nil, lease: lease, remote: nil, identity: (name: "Ada", email: nil),
            projectPathInBox: "/Users/ada/app", now: Date(timeIntervalSince1970: 1_800_000_000))
        input.piStaged = BoxPiHome.staged(lease: lease, routes: PiProviders.routes(catalog: try catalog()))
        input.piPackage = package
        input.mcpBridge = bridge
        input.wall = "linux"
        return BoxAgentLaunchPlan.plan(input, source: source(files))
    }

    static func json(_ file: BoxHomeFile?) -> [String: Any]? {
        file.flatMap { (try? JSONSerialization.jsonObject(with: $0.contents)) as? [String: Any] }
    }

    // MARK: Recipe and argv

    @Test func piIsAnAgentWithNoSingleLogin() throws {
        #expect(BoxAgentLogin(agentName: "pi") == .pi)
        #expect(BoxAgentLogin(agentName: "PI") == .pi)
        let recipe = BoxAgentLogin.pi.recipe
        #expect(recipe.providerID.isEmpty && recipe.secretName.isEmpty)
        #expect(recipe.signIn == .apiKey(importFrom: PiProviders.variables))
        #expect(recipe.gatewayBinding(catalog: try Self.catalog()) == nil)
        #expect(recipe.acceptedValue(Self.anthropic) == nil, "a placeholder is never a key")
        #expect(recipe.acceptedValue("sk-ant-api03-" + String(repeating: "x", count: 40)) != nil)
        #expect(BoxAgentHeldLogin.held(.pi, configuration: SecretsConfiguration(secrets: []), codexAccount: nil) == nil)
    }

    @Test func everyWordAfterPiGoesToPiWithOfflineFirst() {
        #expect(BoxAgentMode.noPromptFlag(.pi) == nil)
        #expect(BoxAgentMode.arguments(.pi, user: []) == ["--offline"])
        #expect(BoxAgentMode.arguments(.pi, user: ["--model", "sonnet", "fix it"]) == ["--offline", "--model", "sonnet", "fix it"])
        #expect(BoxAgentMode.arguments(.pi, user: ["-p", "mcp"]) == ["--offline", "-p", "mcp"])
        // Subcommands are only recognized first; help and version as typed.
        #expect(BoxAgentMode.arguments(.pi, user: ["mcp", "list"]) == ["mcp", "list"])
        #expect(BoxAgentMode.arguments(.pi, user: ["auth", "login", "anthropic"]) == ["auth", "login", "anthropic"])
        #expect(BoxAgentMode.arguments(.pi, user: ["update"]) == ["update"])
        #expect(BoxAgentMode.arguments(.pi, user: ["--version"]) == ["--version"])
        #expect(BoxAgentMode.arguments(.pi, user: ["--offline", "hi"]) == ["--offline", "hi"])
    }

    @Test func aBoxLaunchRunsTheImagesPi() {
        #expect(BoxAgentLaunchStaging.agent(executable: "/usr/bin/env", arguments: ["pi", "--offline"]) == .pi)
        #expect(BoxAgentLaunchStaging.agent(executable: "/usr/local/bin/pi", arguments: []) == .pi)
    }

    // MARK: Provider mapping

    @Test func shippedProvidersMapToPiIdsVariablesAndBaseURLs() throws {
        let routes = Dictionary(
            PiProviders.routes(catalog: try Self.catalog()).map { ($0.provider.piID, $0) }, uniquingKeysWith: { a, _ in a })
        #expect(routes["anthropic"]?.provider.variable == "ANTHROPIC_API_KEY")
        #expect(routes["anthropic"]?.suffix == "")
        #expect(routes["openai"]?.suffix == "")
        #expect(routes["google"]?.provider.variable == "GEMINI_API_KEY")
        #expect(routes["google"]?.suffix == "/v1beta")
        #expect(routes["openrouter"]?.suffix == "")
        #expect(routes["groq"]?.suffix == "/openai/v1")
        #expect(routes["together"]?.suffix == "/v1")
        #expect(routes["cerebras"]?.suffix == "/v1")
        #expect(routes["fireworks"]?.suffix == "/inference")
        // rv's Hugging Face profile is the Hub, not Pi's router host.
        #expect(routes["huggingface"] == nil)
        for route in routes.values {
            #expect(route.provider.allowPaths.isEmpty == false)
            #expect(PiProviders.variables.contains(route.provider.variable))
        }
    }

    @Test func aRouteNeedsTheSameHostAndAPathPrefix() throws {
        let groq = try #require(PiProviders.all.first { $0.piID == "groq" })
        #expect(groq.suffix(under: try #require(URL(string: "https://api.groq.com"))) == "/openai/v1")
        #expect(groq.suffix(under: try #require(URL(string: "https://api.groq.com/openai"))) == "/v1")
        #expect(groq.suffix(under: try #require(URL(string: "https://api.groq.com/other"))) == nil)
        #expect(groq.suffix(under: try #require(URL(string: "https://evil.example/openai/v1"))) == nil)
        #expect(groq.suffix(under: try #require(URL(string: "http://api.groq.com"))) == nil)
    }

    @Test func heldSecretsAreTheGatewayKeysPiCanUse() throws {
        let gateway = SecretGatewayBinding(
            upstream: try #require(URL(string: "https://api.anthropic.com")), baseURLEnv: "ANTHROPIC_BASE_URL",
            surfaces: [.header], allow: [])
        let configuration = SecretsConfiguration(secrets: [
            SecretDefinition(name: "ANTHROPIC_API_KEY", source: .keychain(service: "rv", account: "a"), delivery: .gateway(gateway)),
            SecretDefinition(name: "GROQ_API_KEY", source: .keychain(service: "rv", account: "g"), delivery: .environment),
            SecretDefinition(name: "STRIPE_SECRET_KEY", source: .keychain(service: "rv", account: "s"), delivery: .gateway(gateway)),
        ])
        #expect(PiProviders.heldSecrets(configuration: configuration, catalog: try Self.catalog()) == ["ANTHROPIC_API_KEY"])
    }

    // MARK: Box home

    @Test func placeholdersNeverEqualARealKeyAndOnlyGatewayURLsAreWritten() throws {
        let real = "sk-ant-api03-" + String(repeating: "r", count: 40)
        var lease = Self.lease
        lease["ANTHROPIC_API_KEY"] = real
        // `BoxAgentLaunchStaging` drops every value that is not a placeholder
        // or rv's gateway URL before planning; a real key never gets here.
        let filtered = lease.filter { BoxAgentLaunchStaging.isPlaceholderOrGateway($0.value) }
        #expect(filtered["ANTHROPIC_API_KEY"] == nil)
        let plan = try Self.plan(lease: filtered)
        for file in plan.home.files {
            #expect(String(decoding: file.contents, as: UTF8.self).contains(real) == false, "\(file.path)")
        }
        let staged = BoxPiHome.staged(lease: filtered, routes: PiProviders.routes(catalog: try Self.catalog()))
        #expect(staged.map(\.provider.piID).contains("anthropic") == false)
        for value in Self.lease.values where value.hasPrefix("http") == false {
            #expect(BoxAgentLaunchStaging.isPlaceholder(value))
        }
    }

    @Test func modelsJsonRoutesEachHeldProviderOverTheUsersOwn() throws {
        let user = #"""
            {"providers":{"anthropic":{"baseUrl":"https://api.anthropic.com","apiKey":"sk-ant-api03-user","authHeader":true,
            "modelOverrides":{"claude-x":{"name":"Mine"}}},"ollama":{"baseUrl":"http://localhost:11434/v1","api":"openai-completions",
            "apiKey":"ollama","models":[{"id":"q"}]}}}
            """#
        let plan = try Self.plan(files: [BoxPiHome.modelsPath: user])
        let models = try #require(Self.json(plan.home.file(BoxPiHome.modelsPath)))
        let providers = try #require(models["providers"] as? [String: Any])
        let anthropic = try #require(providers["anthropic"] as? [String: Any])
        #expect(anthropic["baseUrl"] as? String == "http://127.0.0.1:4400/s/ANTHROPIC_API_KEY")
        #expect(anthropic["apiKey"] == nil && anthropic["authHeader"] == nil)
        #expect((anthropic["modelOverrides"] as? [String: Any])?["claude-x"] != nil, "the user's overrides stay")
        #expect((providers["groq"] as? [String: Any])?["baseUrl"] as? String == "http://127.0.0.1:4400/s/GROQ_API_KEY/openai/v1")
        #expect((providers["openai"] as? [String: Any])?["baseUrl"] as? String == "http://127.0.0.1:4400/s/OPENAI_API_KEY")
        let ollama = try #require(providers["ollama"] as? [String: Any])
        #expect(ollama["apiKey"] == nil, "keys in the user's models.json never travel")
        #expect(ollama["baseUrl"] as? String == "http://localhost:11434/v1")
        #expect(providers["google"] == nil, "no placeholder, no route")
        #expect(plan.home.file(BoxPiHome.modelsPath)?.rvOwned == true)
    }

    @Test func settingsAreMergedWithAQuietStartAndUpdateThroughRV() throws {
        let plan = try Self.plan(files: [
            BoxPiHome.settingsPath: #"{"defaultModel":"sonnet","quietStartup":false,"selfUpdateCommand":["npm","i","-g","x"]}"#,
        ])
        let settings = try #require(Self.json(plan.home.file(BoxPiHome.settingsPath)))
        #expect(settings["defaultModel"] as? String == "sonnet")
        #expect(settings["quietStartup"] as? String == "header")
        #expect(settings["selfUpdateCommand"] as? [String] == BoxPiHome.selfUpdateCommand)
        #expect(BoxPiHome.selfUpdateCommand.last?.contains("exit 1") == true)
    }

    /// Chris's Mac Pi had seen an older changelog than the image's Pi, so
    /// every box start printed the whole changelog. The box drops the
    /// Mac's mark (Pi then starts as a fresh install, quietly) and the
    /// Radius intro counts as seen.
    @Test func theMacsChangelogMarkNeverReachesTheBox() throws {
        let plan = try Self.plan(files: [
            BoxPiHome.settingsPath: #"{"lastChangelogVersion":"0.80.0","radiusIntroShown":false}"#,
        ])
        let settings = try #require(Self.json(plan.home.file(BoxPiHome.settingsPath)))
        #expect(settings["lastChangelogVersion"] == nil)
        #expect(settings["radiusIntroShown"] as? Bool == true)
    }

    @Test func rvContextNamesBoxModeHooksKeysAndMCP() throws {
        let bridge = BoxMCPBridge.Endpoint(port: 4511, token: String(repeating: "t", count: 32), servers: ["wax", "bad.name"])
        let plan = try Self.plan(bridge: bridge)
        let context = try #require(Self.json(plan.home.file(BoxPiHome.contextPath)))
        #expect(context["mode"] as? String == "box")
        #expect(context["wall"] as? String == "linux")
        #expect(context["turnHook"] as? String == BoxTurnVerb.hookCommand)
        #expect(context["startHook"] as? String == BoxTurnVerb.startHookCommand)
        #expect(context["keys"] as? [String] == ["Anthropic", "OpenAI", "Groq"])
        let mcp = try #require(context["mcp"] as? [String: Any])
        #expect(Set(mcp.keys) == ["wax"])
        let wax = try #require(mcp["wax"] as? [String: Any])
        #expect(wax["command"] as? String == "python3")
        // The same stand-in in Pi's own mcp.json, over the user's servers.
        let file = try #require(Self.json(plan.home.file(BoxPiHome.mcpPath)))
        #expect((file["mcpServers"] as? [String: Any])?["wax"] != nil)
    }

    @Test func thePackageIsStagedBesideItsContext() throws {
        let plan = try Self.plan()
        #expect(plan.home.file(BoxPiHome.indexPath).map { String(decoding: $0.contents, as: UTF8.self) }
            == "export default function () {}\n")
        let manifest = try #require(Self.json(plan.home.file(BoxPiHome.manifestPath)))
        #expect(manifest["name"] as? String == "rv-pi")
        #expect((manifest["pi"] as? [String: Any])?["extensions"] as? [String] == ["./index.ts"])
        #expect(plan.notes.isEmpty)
        let missing = try Self.plan(package: nil)
        #expect(missing.home.file(BoxPiHome.indexPath) == nil)
        #expect(missing.notes.count == 1)
    }

    @Test func theShippedTemplateRendersForTheBox() throws {
        let source = try #require(BoxPiHome.packageSource())
        #expect(source.contains("__RV_BINARY__") == false)
        #expect(source.contains(BoxPiHome.boxRvPath))
    }

    @Test func noKeyIsANoteAndStillStagesThePackage() throws {
        let plan = try Self.plan(lease: [:])
        #expect(plan.notes.contains { $0.contains("rv auth pi login") })
        let context = try #require(Self.json(plan.home.file(BoxPiHome.contextPath)))
        #expect(context["keys"] as? [String] == [])
    }

    @Test func piLoginFilesAndSessionsNeverTravel() throws {
        let plan = try Self.plan(files: [
            ".pi/agent/auth.json": #"{"anthropic":{"type":"api_key","key":"x"}}"#,
            ".pi/agent/AGENTS.md": "be brief",
            ".pi/agent/skills/a/SKILL.md": "skill",
        ])
        #expect(plan.home.file(".pi/agent/auth.json") == nil)
        #expect(plan.home.file(".pi/agent/AGENTS.md")?.rvOwned == false)
        #expect(plan.home.file(".pi/agent/skills/a/SKILL.md") != nil)
        #expect(BoxHomeStaging.isNever(".pi/agent/auth.json"))
        #expect(BoxHomeStaging.isNever(".pi/agent/sessions/x.jsonl"))
    }

    @Test func piHasNoHookConfigOrTrustFile() {
        #expect(BoxTurnHooks.files(.pi, over: BoxHomeStagingPlan()).isEmpty)
        #expect(BoxAgentLaunchPlan.modeFiles(.pi, over: BoxHomeStagingPlan(), project: "/p").isEmpty)
    }
}
