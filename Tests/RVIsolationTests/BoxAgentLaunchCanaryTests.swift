#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif
import Foundation
import Testing
@testable import RVIsolation
@testable import RVSecrets

/// Piece 3.5 end to end, through the launch wiring (`BoxAgentLaunchStaging`):
/// the lease a box takes for Codex (ChatGPT sign-in) and Antigravity (Claude
/// signs in inside the box, so its lease holds git only), the git secret
/// narrowed to the project, and the box home written from it. No real login reaches any box file, and the git
/// placeholder works for this project's repository only.
@Suite("BoxAgentLaunchCanary")
struct BoxAgentLaunchCanaryTests {
    static let codexAccess = "eyJhbGciOiJSUzI1NiJ9." + "eyJjb2RleCI6InJlYWwtYWNjZXNzLXRva2VuIn0" + ".c2lnbmF0dXJl"

    static let secrets = """
        {"version":1,"secrets":[
          {"name":"CLAUDE_CODE_OAUTH_TOKEN","source":{"hostEnvironment":{"variable":"FAKE_CLAUDE"}},
           "delivery":{"gateway":{"upstream":"https://api.anthropic.com","baseURLEnv":"ANTHROPIC_BASE_URL",
                                  "placeholderPrefix":"sk-ant-oat01-"}}},
          {"name":"RV_CODEX_ACCESS_TOKEN","source":{"oauth":{"tokenURL":"https://auth.openai.com/oauth/token",
             "clientID":"app_EMoamEEZ73f0CkXaXp7hrann","scope":"openid profile email","requireTokenType":false,
             "refreshToken":{"service":"rv.secrets","account":"RV_CODEX_REFRESH_TOKEN"}}},
           "delivery":{"gateway":{"upstream":"https://chatgpt.com/backend-api/codex","baseURLEnv":"RV_CODEX_BASE_URL",
                                  "surfaces":["header"]}}},
          {"name":"GEMINI_API_KEY","source":{"hostEnvironment":{"variable":"FAKE_GEMINI"}},
           "delivery":{"gateway":{"upstream":"https://generativelanguage.googleapis.com","baseURLEnv":"GOOGLE_GEMINI_BASE_URL"}}},
          {"name":"RV_GIT_GITHUB","source":{"hostEnvironment":{"variable":"FAKE_GH"}},
           "delivery":{"gateway":{"upstream":"https://github.com","baseURLEnv":"RV_GIT_GITHUB_URL"}}}
        ]}
        """

    static let resolver = SecretResolver { source in
        switch source {
        case .hostEnvironment("FAKE_CLAUDE"): .success(SecretValue(BoxLoginCanaryTests.claudeToken)!)
        case .hostEnvironment("FAKE_GH"): .success(SecretValue(BoxLoginCanaryTests.githubToken)!)
        case .hostEnvironment("FAKE_GEMINI"): .success(SecretValue(BoxLoginCanaryTests.geminiKey)!)
        case .oauth: .success(OAuthAccessToken.encode(token: codexAccess, expires: nil)!)
        default: .failure(.notFound("no"))
        }
    }

    /// The login each agent's lease holds. None for Claude.
    static let lease: [String: (secret: String, base: String)] = [
        "codex": ("RV_CODEX_ACCESS_TOKEN", "RV_CODEX_BASE_URL"),
        "agy": ("GEMINI_API_KEY", "GOOGLE_GEMINI_BASE_URL"),
        // OpenCode takes every key rv holds; this fixture holds Gemini's.
        "opencode": ("GEMINI_API_KEY", "GOOGLE_GEMINI_BASE_URL"),
        // Pi holds every key it can use; here the Gemini one.
        "pi": ("GEMINI_API_KEY", "GOOGLE_GEMINI_BASE_URL"),
    ]

    @Test(arguments: BoxAgentLogin.allCases)
    func noLoginReachesTheBoxAndGitIsPinned(_ agent: BoxAgentLogin) throws {
        let fixture = try BoxHomeFixture()
        defer { fixture.tearDown() }
        try BoxLoginCanaryTests.seed(fixture)
        try fixture.put(".gitconfig", "[user]\n\tname = Ada\n\temail = ada@example.com\n")
        try fixture.put(".config/rv/logins/codex-account.json", #"{"accountID":"acct_123","planType":"pro"}"#)
        try fixture.put(".codex/config.toml", "model = \"gpt-5\"\n")
        let workspace = fixture.root.appendingPathComponent("app").path
        try FileManager.default.createDirectory(atPath: workspace + "/.git", withIntermediateDirectories: true)
        try Data("[remote \"origin\"]\n\turl = git@github.com:acme/app.git\n".utf8).write(
            to: URL(fileURLWithPath: workspace + "/.git/config"))

        let secrets = try SecretsFixture(Self.secrets)
        defer { secrets.tearDown() }
        let upstream = RecordingUpstream(status: 200)
        let broker = SecretLaunchBroker(
            configDirectory: secrets.directory, resolver: Self.resolver, transport: upstream.transport,
            peers: .fixed(.member), workspace: nil)
        defer { broker.stop() }

        let held = Self.lease[agent.rawValue]
        #expect((held == nil) == (agent.recipe.holdsLogin == false))
        let narrowing = BoxAgentLaunchStaging.narrowing(agent: agent, workspace: workspace)
        #expect(narrowing == ["RV_GIT_GITHUB": URL(string: "https://github.com/acme/app.git")!])
        let lease = try broker.lease(
            names: (held.map { [$0.secret] } ?? []) + ["RV_GIT_GITHUB"], agent: agent.rawValue, narrowing: narrowing).get()
        broker.bind(lease, runtime: "R1")
        broker.bind(lease, processGroup: testProcessGroup)
        // The git placeholder reaches this project's repository and no other.
        let gitPlaceholder = try #require(lease.environment.first { $0.name == "RV_GIT_GITHUB" }?.value)
        let credentials = Data("x-access-token:\(gitPlaceholder)".utf8).base64EncodedString()
        let fetch = try gatewayExchange(port: try #require(broker.gatewayPort),
            "GET /s/RV_GIT_GITHUB/info/refs?service=git-upload-pack HTTP/1.1\r\nAuthorization: Basic \(credentials)\r\n\r\n")
        #expect(fetch.status == 200, "\(fetch.status) \(fetch.body)")
        #expect(upstream.requests.first?.url == "https://github.com/acme/app.git/info/refs?service=git-upload-pack")

        let plan = try #require(BoxAgentLaunchStaging.stage(
            agent: agent, lease: lease.environment, boxHome: fixture.box, workspace: workspace,
            projectPathInBox: workspace, hostHome: fixture.host))
        #expect(plan.notes.isEmpty, "\(plan.notes)")
        let files = fixture.boxFiles()
        #expect(files[".gitconfig"].map { String(decoding: $0, as: UTF8.self).contains("acme/app") } == true)
        if agent == .codex {
            let auth = String(decoding: try #require(files[".codex/auth.json"]), as: UTF8.self)
            let secret = try #require(held?.secret)
            let placeholder = try #require(lease.environment.first { $0.name == secret }?.value)
            #expect(auth.contains(placeholder))
        }
        if agent == .pi {
            let modelsData = try #require(files[".pi/agent/models.json"])
            let models = try #require(try JSONSerialization.jsonObject(with: modelsData) as? [String: Any])
            let google = (models["providers"] as? [String: Any])?["google"] as? [String: Any]
            #expect((google?["baseUrl"] as? String)?.hasSuffix("/s/GEMINI_API_KEY/v1beta") == true)
            let context = String(decoding: try #require(files[".pi/agent/extensions/rv/rv-context.json"]), as: UTF8.self)
            #expect(context.contains("\"Gemini\""))
        }
        let canaries = BoxLoginCanaryTests.canaries + [Self.codexAccess]
        for (path, contents) in files {
            for canary in canaries {
                #expect(SecretPatternRules.contains(Array(canary.utf8), in: Array(contents)) == false,
                        "box file \(path) holds a login")
            }
        }
        #expect(BoxLoginCanaryTests.leaks(Array(lease.environment.flatMap { Array($0.value.utf8) })).isEmpty)
    }

    @Test func aRealValueUnderALoginNameNeverLandsInABoxFile() throws {
        let fixture = try BoxHomeFixture()
        defer { fixture.tearDown() }
        try fixture.put(".config/rv/logins/codex-account.json", #"{"accountID":"acct_123"}"#)
        // A profile keychain entry can stage a real value under the same name.
        let plan = try #require(BoxAgentLaunchStaging.stage(
            agent: .codex,
            lease: [("RV_CODEX_ACCESS_TOKEN", Self.codexAccess), ("RV_CODEX_BASE_URL", "http://127.0.0.1:1/s/X")],
            boxHome: fixture.box, workspace: fixture.root.path, projectPathInBox: nil, hostHome: fixture.host))
        #expect(plan.home.file(".codex/auth.json") == nil)
        for (_, contents) in fixture.boxFiles() {
            #expect(SecretPatternRules.contains(Array(Self.codexAccess.utf8), in: Array(contents)) == false)
        }
    }
}
