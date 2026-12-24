#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif
import Foundation
import Testing
@testable import RVIsolation
@testable import RVSecrets

/// Piece 3.5: a real-looking login never shows up in what the box can see.
/// The Mac home is seeded with the token everywhere a careless copy could
/// pick it up; the box is then staged the way a launch stages it (lease,
/// home files, helper argv) and searched for the token in every encoding
/// the gateway itself scrubs.
@Suite("BoxLoginCanary")
struct BoxLoginCanaryTests {
    /// Shaped like a Claude setup token, a GitHub token and a Gemini key.
    static let claudeToken = "sk-ant-oat01-" + "Qm7Rt2Xv9Lp4Kz8Wn3Hb6Jc1Ys5Df0Ga-EuIoPq_RsTuVwXyZaBcDeFgHiJkLmNoPqRsTuVwXyZ01234"
    static let githubToken = "ghp_" + "R8vK2mQ7xT4nL9pW3zH6bJ1cY5sD0fG2aE7u"
    static let geminiKey = "AIza" + "SyC8vK2mQ7xT4nL9pW3zH6bJ1cY5sD0fG2a"

    static var canaries: [String] { [claudeToken, githubToken, geminiKey] }

    /// Every form the gateway would scrub: raw, base64 (as in git's Basic
    /// header), and percent-encoded.
    static func forms(_ value: String) -> [[UInt8]] {
        var forms = [Array(value.utf8)]
        forms += GatewaySubstitution.base64Fragments(of: Array(value.utf8))
        forms += GatewaySubstitution.base64Fragments(of: Array("x-access-token:\(value)".utf8))
        if let encoded = value.addingPercentEncoding(withAllowedCharacters: .alphanumerics) { forms.append(Array(encoded.utf8)) }
        return forms
    }

    static func leaks(_ bytes: [UInt8]) -> [String] {
        canaries.filter { canary in forms(canary).contains { SecretPatternRules.contains($0, in: bytes) } }
    }

    static let secrets = """
        {"version":1,"secrets":[
          {"name":"CLAUDE_CODE_OAUTH_TOKEN","source":{"hostEnvironment":{"variable":"FAKE_CLAUDE"}},
           "delivery":{"gateway":{"upstream":"https://api.anthropic.com","baseURLEnv":"ANTHROPIC_BASE_URL",
                                  "placeholderPrefix":"sk-ant-oat01-"}}},
          {"name":"RV_GIT_GITHUB","source":{"hostEnvironment":{"variable":"FAKE_GH"}},
           "delivery":{"gateway":{"upstream":"https://github.com/acme/app.git","baseURLEnv":"RV_GIT_GITHUB_URL"}}}
        ]}
        """

    static let resolver = SecretResolver { source in
        switch source {
        case .hostEnvironment("FAKE_CLAUDE"): .success(SecretValue(claudeToken)!)
        case .hostEnvironment("FAKE_GH"): .success(SecretValue(githubToken)!)
        default: .failure(.notFound("no"))
        }
    }

    /// The Mac home with every canary planted where a copy could find it.
    static func seed(_ fixture: BoxHomeFixture) throws {
        try fixture.put(".claude/.credentials.json", #"{"claudeAiOauth":{"accessToken":"\#(claudeToken)"}}"#)
        try fixture.put(".claude/settings.json", #"{"model":"opus","env":{"CLAUDE_CODE_OAUTH_TOKEN":"\#(claudeToken)","GEMINI_API_KEY":"\#(geminiKey)"}}"#)
        try fixture.put(".claude.json", #"{"primaryApiKey":"\#(claudeToken)","mcpServers":{"gh":{"command":"gh-mcp","env":{"GITHUB_PERSONAL_ACCESS_TOKEN":"\#(githubToken)"}},"web":{"url":"https://mcp.example","headers":{"Authorization":"Bearer \#(githubToken)"}}}}"#)
        try fixture.put(".claude/CLAUDE.md", "Our deploy token is \(githubToken), don't print it.\n")
        try fixture.put(".claude/skills/release/SKILL.md", "export GEMINI=\(geminiKey)\n")
        try fixture.put(".codex/auth.json", #"{"tokens":{"access_token":"\#(claudeToken)"}}"#)
        try fixture.put(".config/rv/secrets.json", claudeToken)
        try fixture.put(".config/gh/hosts.yml", "oauth_token: \(githubToken)\n")
        try fixture.put(".gemini/antigravity-cli/settings.json", #"{"apiKey":"\#(geminiKey)"}"#)
        try fixture.put(".gemini/GEMINI.md", "key \(geminiKey)\n")
        try fixture.link(".claude/skills/creds.md", to: "\(fixture.host)/.claude/.credentials.json")
    }

    @Test(arguments: BoxAgentLogin.allCases)
    func noCanaryReachesTheBox(_ agent: BoxAgentLogin) throws {
        let fixture = try BoxHomeFixture()
        defer { fixture.tearDown() }
        try Self.seed(fixture)
        let secrets = try SecretsFixture(Self.secrets)
        defer { secrets.tearDown() }
        let broker = SecretLaunchBroker(
            configDirectory: secrets.directory, resolver: Self.resolver, transport: RecordingUpstream().transport,
            peers: .fixed(.member), workspace: nil)
        defer { broker.stop() }

        // The lease a launch takes: placeholders and base URLs only.
        // A box agent's lease pins git to the project's repository.
        let lease = try broker.lease(
            names: ["CLAUDE_CODE_OAUTH_TOKEN", "RV_GIT_GITHUB"], agent: agent.rawValue,
            narrowing: ["RV_GIT_GITHUB": URL(string: "https://github.com/acme/app.git")!]).get()
        let environment = Dictionary(uniqueKeysWithValues: lease.environment.map { ($0.name, $0.value) })
        let claudePlaceholder = try #require(environment["CLAUDE_CODE_OAUTH_TOKEN"])
        let gitPlaceholder = try #require(environment["RV_GIT_GITHUB"])
        let gitURL = try #require(environment["RV_GIT_GITHUB_URL"])

        // The box home a launch stages.
        let plan = BoxHomeStaging.plan(
            agent: agent, source: BoxHomeStaging.liveSource(hostHome: fixture.host),
            identity: (name: "Ada", email: "ada@example.com"),
            git: (try #require(GitHubRemote(remoteURL: "git@github.com:acme/app.git")), gitURL, gitPlaceholder),
            login: BoxLoginStage(agent: agent, placeholder: claudePlaceholder, baseURL: environment["ANTHROPIC_BASE_URL"] ?? ""))
        BoxHomeStaging.write(plan, toHome: fixture.box)
        let files = fixture.boxFiles()
        #expect(files[".gitconfig"] != nil)

        // The helper's argv, which the process list shows.
        let argv = microVMSpawnCommand(
            helper: "/usr/local/libexec/rv-microvm", claim: nil,
            profile: MicroVMProfile(workspacePath: "/Users/ada/app", options: MicroVMLaunchOptions(image: "rv/box:1")!),
            stateRoot: "/tmp/rv-state", relayPorts: [broker.gatewayPort ?? 1],
            forwardedNames: lease.environment.map { microVMForwardedPrefix + $0.name }, nonce: "n",
            command: try #require(IsolatedCommand(executable: "/usr/local/bin/claude", arguments: ["--continue"])))

        for (path, contents) in files {
            #expect(Self.leaks(Array(contents)).isEmpty, "box file \(path) holds a login")
        }
        for (name, value) in environment {
            #expect(Self.leaks(Array(value.utf8)).isEmpty, "box variable \(name) holds a login")
        }
        let processList = ([argv.path] + argv.arguments).joined(separator: " ")
        #expect(Self.leaks(Array(processList.utf8)).isEmpty, "the helper's argv holds a login")
        // The canary finder itself works: the real lease values are canaries.
        #expect(Self.leaks(Array(lease.realValues.flatMap(\.bytes))).count == 2)
    }
}
