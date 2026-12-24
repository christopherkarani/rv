import Foundation
import RVIsolation
import Testing
@testable import RVCLI
@testable import RVSecrets
import ArgumentParser
import Synchronization

@Suite("LoginCommand")
struct LoginCommandTests {
    @Test func catalogKnowsVercelAndGitHub() {
        #expect(LoginProvider.named("vercel")?.secretName == "VERCEL_TOKEN")
        #expect(LoginProvider.named("GitHub")?.secretName == "GITHUB_TOKEN")
        #expect(LoginProvider.named("GITHUB_TOKEN")?.id == "github")
        #expect(LoginProvider.named("gitlab") == nil)
        #expect(KnownSecretDefaults.gateway(for: "VERCEL_TOKEN")?.upstream == "https://api.vercel.com")
    }

    @Test func vercelAuthFileParsing() {
        #expect(LoginRun.vercelAuthToken(Data(#"{"token":"  abc-123  "}"#.utf8)) == Data("abc-123".utf8))
        #expect(LoginRun.vercelAuthToken(Data(#"{"token":""}"#.utf8)) == nil)
        #expect(LoginRun.vercelAuthToken(Data("not json".utf8)) == nil)
        #expect(LoginRun.vercelAuthToken(Data(#"{"other":"x"}"#.utf8)) == nil)
    }

    @Test func connectStoresGatewaySecretAndListReportsIt() throws {
        let fixture = try SecretsCLIFixture()
        defer { fixture.tearDown() }
        let environment = fixture.environment()
        let text = try LoginRun.connect(
            provider: "vercel", value: Data("vercel-token-123".utf8),
            origin: "imported from Vercel CLI login", environment: environment).get()
        #expect(text.hasPrefix("Connected Vercel (imported from Vercel CLI login)."))
        #expect(text.contains("gateway → api.vercel.com via $VERCEL_BASE_URL"))
        #expect(fixture.keychain.items.withLock { $0["rv.secrets/VERCEL_TOKEN"] } == Data("vercel-token-123".utf8))

        let configuration = try SecretsRun.configuration(environment).get()
        let secret = try #require(configuration.secret(named: "VERCEL_TOKEN"))
        #expect(secret.description == "Vercel login (imported from Vercel CLI login)")
        guard case .gateway(let binding) = secret.delivery else {
            Issue.record("expected gateway delivery")
            return
        }
        #expect(binding.upstream.absoluteString == "https://api.vercel.com")
        #expect(binding.baseURLEnv == "VERCEL_BASE_URL")
        #expect(binding.allow == [.preset(.readOnly)])

        let report = LoginRun.list(configuration, profiles: [], environment: environment)
        #expect(report.logins.map(\.provider) == ["vercel", "github", "codex", "agy", "anthropic", "codex-chatgpt"])
        #expect(report.logins[0].connected)
        #expect(report.logins[0].checkOK == true)
        #expect(report.logins[0].fingerprint != nil)
        #expect(report.logins[1].connected == false)
        let listText = LoginRun.listText(report)
        #expect(listText.contains("Vercel"))
        #expect(listText.contains("connected"))
        #expect(listText.contains("GitHub"))
        #expect(listText.contains("○ GitHub "))
        #expect(listText.contains("not connected  rv auth github login"))
        #expect(listText.hasPrefix("◆ rv auth · 1 of 6 connected\n"))
        #expect(listText.hasSuffix("> Connect another: rv auth github login\n"))
        #expect(listText.contains("vercel-token-123") == false)
        let json = SecretsRun.robotJSON(report)
        #expect(json.contains("vercel-token-123") == false)
        #expect(json.contains("\"provider\" : \"vercel\"") || json.contains("\"provider\": \"vercel\""))
    }

    @Test func reconnectUpdatesValueAndLogoutRemovesIt() throws {
        let fixture = try SecretsCLIFixture()
        defer { fixture.tearDown() }
        let environment = fixture.environment()
        _ = try LoginRun.connect(
            provider: "github", value: Data("gh-old-token".utf8), origin: "pasted token",
            environment: environment).get()
        _ = try LoginRun.connect(
            provider: "github", value: Data("gh-new-token".utf8), origin: "pasted token",
            environment: environment).get()
        #expect(fixture.keychain.items.withLock { $0["rv.secrets/GITHUB_TOKEN"] } == Data("gh-new-token".utf8))

        let text = try LoginRun.logout(provider: "github", environment: environment).get()
        #expect(text.hasPrefix("Disconnected GitHub."))
        #expect(fixture.keychain.items.withLock { $0.isEmpty })
        let report = LoginRun.list(
            try SecretsRun.configuration(environment).get(), profiles: [], environment: environment)
        #expect(report.logins.allSatisfy { $0.connected == false })
    }

    @Test func unknownProviderIsRefusedEverywhere() throws {
        let fixture = try SecretsCLIFixture()
        defer { fixture.tearDown() }
        let environment = fixture.environment()
        guard case .failure(let connectFailure) = LoginRun.connect(
            provider: "gitlab", value: Data("x-token-123".utf8), origin: "pasted token", environment: environment)
        else {
            Issue.record("unknown provider connected")
            return
        }
        #expect(connectFailure.message.contains("supported: vercel, github"))
        guard case .failure = LoginRun.logout(provider: "gitlab", environment: environment) else {
            Issue.record("unknown provider logged out")
            return
        }
        #expect(fixture.keychain.items.withLock { $0.isEmpty })
    }

    /// GitHub's login read from gh's own item, not rv's: `remove` leaves
    /// the item, and with it the names that share it. Git and gh in boxes
    /// still go with the login, each said once.
    @Test func logoutTakesBoxGitThatSharesANonRVItem() throws {
        let fixture = try SecretsCLIFixture()
        defer { fixture.tearDown() }
        let environment = fixture.environment()
        let configuration = try SecretsConfiguration.decode(Data("""
            {"version":1,"secrets":[
              {"name":"GITHUB_TOKEN","source":{"keychain":{"service":"gh:github.com","account":"octocat"}},
               "delivery":{"gateway":{"upstream":"https://api.github.com","baseURLEnv":"GITHUB_API_URL"}}}
            ]}
            """.utf8)).get()
        try configuration.write(configDirectory: fixture.directory).get()
        fixture.keychain.items.withLock { $0["gh:github.com/octocat"] = Data("gho_fake".utf8) }
        let ensured = try BoxGitSecret.ensure(environment: environment).get()
        let shared = ensured.secret(named: "GITHUB_TOKEN")?.source
        #expect(ensured.secret(named: BoxGitAccess.secretName)?.source == shared)
        #expect(ensured.secret(named: BoxGitHubAPI.secretName)?.source == shared)

        let text = try LoginRun.logout(provider: "github", environment: environment).get()
        let after = try SecretsRun.configuration(environment).get()
        #expect(after.secret(named: "GITHUB_TOKEN") == nil)
        #expect(after.secret(named: BoxGitAccess.secretName) == nil)
        #expect(after.secret(named: BoxGitHubAPI.secretName) == nil)
        for name in ["GITHUB_TOKEN", BoxGitAccess.secretName, BoxGitHubAPI.secretName] {
            #expect(text.components(separatedBy: "Removed \(name) from secrets.json.").count == 2, "\(text)")
        }
        #expect(fixture.keychain.items.withLock { $0["gh:github.com/octocat"] } == Data("gho_fake".utf8), "not rv's item")
    }

    /// rv's own item: the box names go with it in one removal, never twice.
    @Test func logoutSaysEachBoxGitNameOnce() throws {
        let fixture = try SecretsCLIFixture()
        defer { fixture.tearDown() }
        let environment = fixture.environment()
        _ = try LoginRun.connect(
            provider: "github", value: Data("ghp_0123456789abcdefghijklmnopqrstuvwxyzAB".utf8), origin: "pasted",
            environment: environment).get()
        _ = try BoxGitSecret.ensure(environment: environment).get()
        let text = try LoginRun.logout(provider: "github", environment: environment).get()
        for name in ["GITHUB_TOKEN", BoxGitAccess.secretName, BoxGitHubAPI.secretName] {
            #expect(text.components(separatedBy: "Removed \(name) from secrets.json.").count == 2, "\(text)")
        }
        #expect(text.components(separatedBy: "Deleted ").count == 2, "\(text)")
    }

    @Test func acquirePrefersEnvironmentThenVercelAuthFile() throws {
        let fixture = try SecretsCLIFixture()
        defer { fixture.tearDown() }
        let provider = try #require(LoginProvider.named("vercel"))
        let fromEnv = LoginAcquire.value(
            provider: provider, home: fixture.directory, variables: ["VERCEL_TOKEN": "env-token"])
        #expect(fromEnv?.value == Data("env-token".utf8))
        #expect(fromEnv?.origin == "imported from $VERCEL_TOKEN")

        let authFile = LoginRun.vercelAuthFiles(home: fixture.directory)[0]
        try FileManager.default.createDirectory(
            at: authFile.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(#"{"token":"file-token"}"#.utf8).write(to: authFile)
        let fromFile = LoginAcquire.value(provider: provider, home: fixture.directory, variables: [:])
        #expect(fromFile?.value == Data("file-token".utf8))
        #expect(fromFile?.origin == "imported from Vercel CLI login")

        let github = try #require(LoginProvider.named("github"))
        let ghEnv = LoginAcquire.value(
            provider: github, home: fixture.directory, variables: ["GH_TOKEN": "gh-env-token", "PATH": "/nonexistent"])
        #expect(ghEnv?.value == Data("gh-env-token".utf8))
    }

    /// A key the shell sends to OpenRouter or a proxy is that host's key:
    /// rv would send it to OpenAI or Anthropic, so it asks instead.
    @Test func anAgentKeyAimedAtAnotherHostIsNotImported() {
        let key = "sk-" + String(repeating: "k", count: 48)
        let recipe = BoxAgentLogin.opencode.recipe
        #expect(LoginAcquire.agentValue(recipe, variables: ["OPENAI_API_KEY": key])?.value == Data(key.utf8))
        #expect(LoginAcquire.agentValue(recipe, variables: [
            "OPENAI_API_KEY": key, "OPENAI_BASE_URL": "https://api.openai.com/v1",
        ])?.value == Data(key.utf8))
        #expect(LoginAcquire.agentValue(recipe, variables: [
            "OPENAI_API_KEY": key, "OPENAI_BASE_URL": "https://openrouter.ai/api/v1",
        ]) == nil)
        let anthropic = "sk-ant-" + String(repeating: "a", count: 40)
        #expect(LoginAcquire.agentValue(recipe, variables: [
            "OPENAI_API_KEY": key, "OPENAI_BASE_URL": "http://localhost:4000",
            "ANTHROPIC_API_KEY": anthropic,
        ])?.value == Data(anthropic.utf8))
        #expect(LoginAcquire.agentValue(recipe, variables: [
            "ANTHROPIC_API_KEY": anthropic, "ANTHROPIC_BASE_URL": "https://gateway.example/anthropic",
        ]) == nil)
    }

    @Test func acquireSkipsGatewayPlaceholders() throws {
        let fixture = try SecretsCLIFixture()
        defer { fixture.tearDown() }
        let placeholder = "rvph_" + String(repeating: "a", count: 32)
        let github = try #require(LoginProvider.named("github"))
        #expect(LoginAcquire.value(
            provider: github, home: fixture.directory,
            variables: ["GITHUB_TOKEN": placeholder, "GH_TOKEN": placeholder, "PATH": "/nonexistent"]) == nil)
        let real = LoginAcquire.value(
            provider: github, home: fixture.directory,
            variables: ["GH_TOKEN": placeholder, "GITHUB_TOKEN": "real-token", "PATH": "/nonexistent"])
        #expect(real?.value == Data("real-token".utf8))

        let vercel = try #require(LoginProvider.named("vercel"))
        #expect(LoginAcquire.value(
            provider: vercel, home: fixture.directory, variables: ["VERCEL_TOKEN": "pre_" + placeholder]) == nil)
    }

    @Test func checkWithoutProvidersCoversOnlyConnectedLogins() throws {
        let fixture = try SecretsCLIFixture()
        defer { fixture.tearDown() }
        let environment = fixture.environment()
        _ = try SecretsRun.set(
            name: "UNRELATED_TOKEN", value: Data("sk-unrelated-123".utf8), definition: .environment,
            agents: [], description: nil, environment: environment).get()

        // No login connected: the unrelated secret must not be checked.
        let none = try LoginRun.check(
            try SecretsRun.configuration(environment).get(), providers: [], environment: environment).get()
        #expect(none.isEmpty)

        _ = try LoginRun.connect(
            provider: "vercel", value: Data("vercel-token-123".utf8), origin: "pasted token",
            environment: environment).get()
        let rows = try LoginRun.check(
            try SecretsRun.configuration(environment).get(), providers: [], environment: environment).get()
        #expect(rows.map(\.name) == ["VERCEL_TOKEN"])
    }

    // MARK: - Agent logins (box-first 3.1)

    @Test func agentLoginsComeFromTheirRecipes() throws {
        // Claude signs in inside the box: rv offers no Claude login to hold.
        #expect(LoginProvider.named("claude") == nil)
        #expect(LoginProvider.named("CLAUDE_CODE_OAUTH_TOKEN") == nil)
        #expect(LoginProvider.named("codex")?.secretName == "OPENAI_API_KEY")
        #expect(LoginProvider.named("agy")?.secretName == "GEMINI_API_KEY")
    }

    @Test func rvRefusesToHoldAClaudeLogin() throws {
        let fixture = try SecretsCLIFixture()
        defer { fixture.tearDown() }
        let environment = fixture.environment()
        let token = "sk-ant-oat01-" + String(repeating: "Zx9_", count: 20)
        guard case .failure = LoginRun.connect(
            provider: "claude", value: Data(token.utf8), origin: "pasted", environment: environment)
        else { Issue.record("rv must not store a Claude login"); return }
        #expect(try SecretsRun.configuration(environment).get().secret(named: "CLAUDE_CODE_OAUTH_TOKEN") == nil)
        #expect(fixture.keychain.items.withLock { $0.isEmpty })
        #expect(throws: (any Error).self) { try LoginConnect.parse(["claude"]).validate() }
        #expect(throws: (any Error).self) { try LoginConnect.parse(["claude", "--stdin"]).validate() }
    }

    @Test func agentLoginsAreNeverImportedFromTheAgentsOwnLogin() throws {
        let home = FileManager.default.temporaryDirectory.appendingPathComponent("rv-login-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: home.appendingPathComponent(".claude"), withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: home) }
        try Data(#"{"claudeAiOauth":{"accessToken":"sk-ant-oat01-REALREALREALREALREAL"}}"#.utf8)
            .write(to: home.appendingPathComponent(".claude/.credentials.json"))
        let codex = try #require(LoginProvider.named("codex"))
        let key = "sk-proj-" + String(repeating: "k", count: 40)
        #expect(LoginAcquire.value(provider: codex, home: home, variables: ["OPENAI_API_KEY": key])?.value == Data(key.utf8))
        #expect(LoginAcquire.value(
            provider: codex, home: home, variables: ["OPENAI_API_KEY": "sk-rvph_" + String(repeating: "0", count: 32)]) == nil)
    }

    @Test func claudeSignInIsNeverRunOrPastedByRv() {
        let recipe = BoxAgentLogin.claude.recipe
        for (stdin, terminal) in [(false, true), (true, false), (true, true), (false, false)] {
            let step = LoginAgentSignIn.step(recipe, readStdin: stdin, atTerminal: terminal, variables: [
                "CLAUDE_CODE_OAUTH_TOKEN": "sk-ant-oat01-" + String(repeating: "a", count: 40),
                "ANTHROPIC_API_KEY": "sk-ant-api03-" + String(repeating: "b", count: 40),
            ])
            guard case .refuse(let reason) = step else { Issue.record("expected a refusal"); continue }
            #expect(reason.contains("rv claude"))
            #expect(reason.contains("setup-token") == false)
        }
        let acquired = LoginAgentSignIn.acquire(
            recipe, readStdin: true, atTerminal: true, variables: [:],
            prompt: { Issue.record("rv never prompts for a Claude login"); return nil }, say: { _ in })
        #expect((try? acquired.get()) == nil)
    }

    @Test func claudeLogoutDeletesTheSharedLoginUnopenedAndAnOldToken() throws {
        let fixture = try SecretsCLIFixture()
        defer { fixture.tearDown() }
        let environment = fixture.environment()
        let folder = BoxClaudeLoginHost.folder(configDirectory: fixture.directory)
        #expect(folder == fixture.directory.path + "/microvm/claude-login")
        #expect(try BoxClaudeLoginHost.logout(environment: environment).get() == "No Claude login was in rv's boxes.\n")

        try FileManager.default.createDirectory(atPath: folder, withIntermediateDirectories: true)
        // Unreadable: rv must not need to open it to remove it.
        let file = folder + "/.credentials.json"
        #expect(FileManager.default.createFile(atPath: file, contents: Data(#"{"claudeAiOauth":{}}"#.utf8)))
        chmod(file, 0o000)
        #expect(BoxClaudeLoginHost.hasLogin(configDirectory: fixture.directory))
        // A token an earlier rv kept, written the way `login connect` did.
        _ = try SecretsRun.set(
            name: "CLAUDE_CODE_OAUTH_TOKEN", value: Data(("sk-ant-oat01-" + String(repeating: "q", count: 40)).utf8),
            definition: .gateway(
                upstream: "https://api.anthropic.com", baseURLEnv: "ANTHROPIC_BASE_URL",
                placeholderPrefix: "sk-ant-oat01-", allow: []),
            agents: [], description: "Claude Code (subscription) login (signed in with claude setup-token)",
            environment: environment).get()

        let said = try BoxClaudeLoginHost.logout(environment: environment).get()
        #expect(said.contains("Signed out of Claude in every box"))
        #expect(said.contains("Removed the Claude token an earlier rv kept."))
        #expect(FileManager.default.fileExists(atPath: file) == false)
        #expect(FileManager.default.fileExists(atPath: folder), "the folder stays; only the login goes")
        #expect(BoxClaudeLoginHost.hasLogin(configDirectory: fixture.directory) == false)
        #expect(try SecretsRun.configuration(environment).get().secret(named: "CLAUDE_CODE_OAUTH_TOKEN") == nil)
    }

    @Test func aSecretTheUserNamedLikeTheOldTokenIsLeftAlone() throws {
        let fixture = try SecretsCLIFixture()
        defer { fixture.tearDown() }
        let environment = fixture.environment()
        _ = try SecretsRun.set(
            name: "CLAUDE_CODE_OAUTH_TOKEN", value: Data(("sk-ant-oat01-" + String(repeating: "u", count: 40)).utf8),
            definition: .gateway(
                upstream: "https://api.anthropic.com", baseURLEnv: "ANTHROPIC_BASE_URL",
                placeholderPrefix: "sk-ant-oat01-", allow: []),
            agents: [], description: "my CI token", environment: environment).get()
        #expect(try BoxClaudeLoginHost.forgetHeldToken(environment: environment).get() == false)
        #expect(try SecretsRun.configuration(environment).get().secret(named: "CLAUDE_CODE_OAUTH_TOKEN") != nil)
    }

    @Test func theSignInHintShowsOnlyForClaudeInTheVMBeforeItSignsIn() throws {
        let fixture = try SecretsCLIFixture()
        defer { fixture.tearDown() }
        let config = fixture.directory
        #expect(BoxClaudeLoginHost.hint(agent: .claude, wall: .linux, configDirectory: config) == BoxClaudeLoginHost.signInHint)
        #expect(BoxClaudeLoginHost.hint(agent: .claude, wall: .cage, configDirectory: config) == nil)
        #expect(BoxClaudeLoginHost.hint(agent: .codex, wall: .linux, configDirectory: config) == nil)
        #expect(BoxClaudeLoginHost.hint(agent: nil, wall: .linux, configDirectory: config) == nil)
        let folder = BoxClaudeLoginHost.folder(configDirectory: config)
        try FileManager.default.createDirectory(atPath: folder, withIntermediateDirectories: true)
        // A link is not Claude's login.
        try FileManager.default.createSymbolicLink(atPath: folder + "/.credentials.json", withDestinationPath: "/etc/hosts")
        #expect(BoxClaudeLoginHost.hint(agent: .claude, wall: .linux, configDirectory: config) != nil)
        try FileManager.default.removeItem(atPath: folder + "/.credentials.json")
        #expect(FileManager.default.createFile(atPath: folder + "/.credentials.json", contents: Data("{}".utf8)))
        #expect(BoxClaudeLoginHost.hint(agent: .claude, wall: .linux, configDirectory: config) == nil)
    }

    @Test func firstBoxRunOffersTheSignInOnlyWhenNoLoginIsHeld() throws {
        let fixture = try SecretsCLIFixture()
        defer { fixture.tearDown() }
        let environment = fixture.environment()
        let empty = try SecretsRun.configuration(environment).get()
        // Claude is never offered: it signs itself in inside the box.
        #expect(LoginFirstRun.offer(agentName: "claude", executable: "/usr/local/bin/claude", configuration: empty, atTerminal: true) == nil)
        #expect(LoginFirstRun.offer(agentName: nil, executable: "/opt/bin/agy", configuration: empty, atTerminal: true) == .agy)
        #expect(LoginFirstRun.offer(agentName: "agy", executable: "agy", configuration: empty, atTerminal: false) == nil)
        #expect(LoginFirstRun.offer(agentName: nil, executable: "/usr/bin/vim", configuration: empty, atTerminal: true) == nil)
        _ = try LoginRun.connect(
            provider: "agy", value: Data(("AIza" + String(repeating: "a", count: 35)).utf8), origin: "pasted",
            environment: environment).get()
        let held = try SecretsRun.configuration(environment).get()
        #expect(LoginFirstRun.offer(agentName: "agy", executable: "agy", configuration: held, atTerminal: true) == nil)
    }
}
