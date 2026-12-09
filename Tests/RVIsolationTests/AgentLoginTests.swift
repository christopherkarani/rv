import Foundation
import Testing
@testable import RVIsolation

@Suite("AgentLogin")
struct AgentLoginTests {
    private static func catalog() throws -> ProviderCatalog { try ProviderCatalog.shipped.get() }

    @Test func agentNamesMapToTheirLogin() {
        #expect(BoxAgentLogin(agentName: "claude") == .claude)
        #expect(BoxAgentLogin(agentName: "Codex") == .codex)
        #expect(BoxAgentLogin(agentName: "antigravity") == .agy)
        #expect(BoxAgentLogin(agentName: "agy") == .agy)
        #expect(BoxAgentLogin(agentName: "opencode") == nil)
    }

    @Test func eachLoginIsPinnedToItsProviderHost() throws {
        let catalog = try Self.catalog()
        let claude = try #require(BoxAgentLogin.claude.recipe.gatewayBinding(catalog: catalog))
        #expect(claude.upstream.absoluteString == "https://api.anthropic.com")
        #expect(claude.baseURLEnv == "ANTHROPIC_BASE_URL")
        #expect(claude.placeholderPrefix == "sk-ant-oat01-")
        #expect(claude.surfaces == [.header])
        func permits(_ binding: SecretGatewayBinding, _ method: String, _ path: String) -> Bool {
            guard let route = GatewayRoute(target: "/s/K" + path) else { return false }
            let base = URLComponents(url: binding.upstream, resolvingAgainstBaseURL: false)?.percentEncodedPath ?? ""
            return GatewayAccess.refusal(binding.rules, method: method, route: route, basePath: base) == nil
        }
        #expect(permits(claude, "POST", "/v1/messages"))
        #expect(permits(claude, "GET", "/api/oauth/usage"))
        #expect(permits(claude, "DELETE", "/v1/files/x") == false)
        #expect(permits(claude, "POST", "/api/organizations/x/invites") == false)

        let codex = try #require(BoxAgentLogin.codex.recipe.gatewayBinding(catalog: catalog))
        #expect(codex.upstream.absoluteString == "https://api.openai.com/v1")
        #expect(codex.baseURLEnv == "OPENAI_BASE_URL")
        #expect(permits(codex, "POST", "/responses"))
        #expect(permits(codex, "DELETE", "/files/x") == false)

        let agy = try #require(BoxAgentLogin.agy.recipe.gatewayBinding(catalog: catalog))
        #expect(agy.upstream.absoluteString == "https://generativelanguage.googleapis.com")
        #expect(agy.baseURLEnv == "GOOGLE_GEMINI_BASE_URL")
        #expect(permits(agy, "POST", "/v1beta/models/gemini-3-pro:streamGenerateContent"))

        let chatgpt = try #require(catalog.profile(id: "codex-chatgpt")?.endpoint(named: "api"))
        #expect(chatgpt.upstream.absoluteString == "https://chatgpt.com/backend-api/codex")
    }

    @Test func pastedValuesMustLookLikeTheLogin() {
        let claude = BoxAgentLogin.claude.recipe
        let token = "sk-ant-oat01-" + String(repeating: "Ab3_", count: 20)
        #expect(claude.acceptedValue("  \(token)\n") == token)
        #expect(claude.acceptedValue("sk-ant-api03-" + String(repeating: "x", count: 40)) == nil, "an API key is not a setup token")
        #expect(claude.acceptedValue("sk-ant-oat01-rvph_" + String(repeating: "0", count: 32)) == nil, "never store a placeholder")
        #expect(claude.acceptedValue("sk-ant-oat01-abc\ndef" + String(repeating: "x", count: 20)) == nil)
        #expect(claude.acceptedValue("sk-ant-oat01-") == nil)
        #expect(claude.acceptedValue("Login successful. Press Enter") == nil)
        #expect(BoxAgentLogin.agy.recipe.acceptedValue("AIza" + String(repeating: "k", count: 35)) != nil)
        #expect(BoxAgentLogin.codex.recipe.acceptedValue("not-an-openai-key-at-all") == nil)
    }

    @Test func noLoginReadsTheAgentsOwnSession() {
        #expect(BoxAgentLogin.claude.recipe.userSessionFiles.contains(".claude/.credentials.json"))
        #expect(BoxAgentLogin.codex.recipe.userSessionFiles.contains(".codex/auth.json"))
        // Claude signs in with its own command; nothing is imported.
        guard case .printedToken(let executable, let arguments) = BoxAgentLogin.claude.recipe.signIn else {
            Issue.record("claude signs in with setup-token")
            return
        }
        #expect(executable == "claude" && arguments == ["setup-token"])
    }

    @Test func codexConfigRoutesThroughTheGatewayAndKeepsTheRest() {
        let user = """
            model = "gpt-5-codex"
            model_provider = "openai"
            openai_base_url = "https://elsewhere.example/v1"

            [mcp_servers.docs]
            command = "docs-mcp"

            [model_providers.rv]
            base_url = "https://stale.example"
            """
        let routed = CodexConfigFile.routed(user, baseURL: "http://127.0.0.1:4100/s/OPENAI_API_KEY", keyVariable: "OPENAI_API_KEY")
        let lines = routed.split(separator: "\n").map(String.init)
        #expect(lines.filter { $0.hasPrefix("model_provider") } == ["model_provider = \"rv\""])
        #expect(lines.firstIndex(of: "model_provider = \"rv\"")! < lines.firstIndex(of: "[mcp_servers.docs]")!)
        #expect(routed.contains("openai_base_url") == false)
        #expect(routed.contains("stale.example") == false)
        #expect(routed.contains("model = \"gpt-5-codex\""))
        #expect(routed.contains("command = \"docs-mcp\""))
        #expect(routed.hasSuffix("""
            [model_providers.rv]
            name = "OpenAI through rv"
            base_url = "http://127.0.0.1:4100/s/OPENAI_API_KEY"
            env_key = "OPENAI_API_KEY"
            wire_api = "responses"

            """))
        #expect(lines.filter { $0 == "[model_providers.rv]" }.count == 1)
    }

    @Test func antigravitySettingsSelectTheGeminiKey() throws {
        let stage = BoxLoginStage(agent: .agy, placeholder: "rvph_" + String(repeating: "a", count: 32), baseURL: "http://x")
        let files = stage.files(over: [".gemini/antigravity-cli/settings.json": Data(#"{"theme":"dark"}"#.utf8)])
        let file = try #require(files.first)
        let object = try #require(try JSONSerialization.jsonObject(with: file.contents) as? [String: String])
        #expect(object == ["theme": "dark", "modelProvider": "gemini"])
        #expect(BoxLoginStage(agent: .claude, placeholder: "p", baseURL: "u").files(over: [:]).isEmpty)
    }

    // MARK: - The swap, end to end through the gateway

    private static let realToken = "sk-ant-oat01-" + "Zq9vR2mXk4LpT7wNc1HbJ6sYd8FgU3eA5oIu0yQrWtEzVxCnMbPlKjHgFdSa-_AbCdEf"

    static let claudeSecrets = """
        {"version":1,"secrets":[
          {"name":"CLAUDE_CODE_OAUTH_TOKEN","source":{"hostEnvironment":{"variable":"FAKE_CLAUDE"}},
           "delivery":{"gateway":{"upstream":"https://api.anthropic.com","baseURLEnv":"ANTHROPIC_BASE_URL",
                                  "placeholderPrefix":"sk-ant-oat01-"}}}
        ]}
        """

    static let resolver = SecretResolver { source in
        guard case .hostEnvironment("FAKE_CLAUDE") = source else { return .failure(.notFound("no")) }
        return .success(SecretValue(realToken)!)
    }

    @Test func claudeTokenIsSwappedOnlyTowardAnthropic() throws {
        let fixture = try SecretsFixture(Self.claudeSecrets)
        defer { fixture.tearDown() }
        let upstream = RecordingUpstream(status: 200)
        let broker = SecretLaunchBroker(
            configDirectory: fixture.directory, resolver: Self.resolver, transport: upstream.transport,
            peers: .fixed(.member), workspace: nil)
        defer { broker.stop() }
        let lease = try broker.lease(names: ["CLAUDE_CODE_OAUTH_TOKEN"], agent: "claude").get()
        broker.bind(lease, runtime: "R1")
        broker.bind(lease, processGroup: testProcessGroup)
        let placeholder = try #require(lease.placeholders.first).text
        #expect(placeholder.hasPrefix("sk-ant-oat01-rvph_"))
        let port = try #require(broker.gatewayPort)

        let answer = try gatewayExchange(port: port, """
            POST /s/CLAUDE_CODE_OAUTH_TOKEN/v1/messages HTTP/1.1\r
            Authorization: Bearer \(placeholder)\r
            anthropic-beta: oauth-2025-04-20\r
            Content-Length: 2\r
            \r
            {}
            """)
        #expect(answer.status == 200)
        let seen = try #require(upstream.seen.withLock { $0.first })
        #expect(seen.url == "https://api.anthropic.com/v1/messages")
        #expect(seen.headers["authorization"] == "Bearer \(Self.realToken)")

        // Pointed anywhere else, the placeholder is just a string: a
        // different route name is a foreign placeholder and nothing leaves.
        let foreign = try gatewayExchange(port: port, """
            GET /s/OPENAI_API_KEY/v1/models HTTP/1.1\r
            Authorization: Bearer \(placeholder)\r
            \r

            """)
        #expect(foreign.status >= 400)
        #expect(upstream.seen.withLock { $0.count } == 1)
    }
}
