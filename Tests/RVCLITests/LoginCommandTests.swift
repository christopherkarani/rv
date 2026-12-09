import Foundation
import RVIsolation
import Testing
@testable import RVCLI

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
        #expect(report.logins.map(\.provider) == ["vercel", "github", "claude", "codex", "agy", "codex-chatgpt"])
        #expect(report.logins[0].connected)
        #expect(report.logins[0].checkOK == true)
        #expect(report.logins[0].fingerprint != nil)
        #expect(report.logins[1].connected == false)
        let listText = LoginRun.listText(report)
        #expect(listText.contains("Vercel"))
        #expect(listText.contains("connected"))
        #expect(listText.contains("GitHub"))
        #expect(listText.contains("not connected  run: rv login connect github"))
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
        let claude = try #require(LoginProvider.named("claude"))
        #expect(claude.secretName == "CLAUDE_CODE_OAUTH_TOKEN")
        #expect(claude.upstream == "https://api.anthropic.com")
        #expect(claude.baseURLEnv == "ANTHROPIC_BASE_URL")
        #expect(claude.placeholderPrefix == "sk-ant-oat01-")
        #expect(claude.agent == .claude)
        #expect(LoginProvider.named("codex")?.secretName == "OPENAI_API_KEY")
        #expect(LoginProvider.named("agy")?.secretName == "GEMINI_API_KEY")
    }

    @Test func claudeLoginIsStoredAsAPlaceholderBoundToAnthropic() throws {
        let fixture = try SecretsCLIFixture()
        defer { fixture.tearDown() }
        let environment = fixture.environment()
        let token = "sk-ant-oat01-" + String(repeating: "Zx9_", count: 20)
        _ = try LoginRun.connect(
            provider: "claude", value: Data(token.utf8), origin: "signed in with claude setup-token",
            environment: environment).get()
        let secret = try #require(try SecretsRun.configuration(environment).get().secret(named: "CLAUDE_CODE_OAUTH_TOKEN"))
        guard case .gateway(let binding) = secret.delivery else {
            Issue.record("expected gateway delivery")
            return
        }
        #expect(binding.upstream.absoluteString == "https://api.anthropic.com")
        #expect(binding.placeholderPrefix == "sk-ant-oat01-")
        #expect(binding.allow == BoxAgentLogin.claude.recipe.allow)
        #expect(fixture.keychain.items.withLock { $0["rv.secrets/CLAUDE_CODE_OAUTH_TOKEN"] } == Data(token.utf8))
    }

    @Test func agentLoginsAreNeverImportedFromTheAgentsOwnLogin() throws {
        let claude = try #require(LoginProvider.named("claude"))
        let home = FileManager.default.temporaryDirectory.appendingPathComponent("rv-login-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: home.appendingPathComponent(".claude"), withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: home) }
        try Data(#"{"claudeAiOauth":{"accessToken":"sk-ant-oat01-REALREALREALREALREAL"}}"#.utf8)
            .write(to: home.appendingPathComponent(".claude/.credentials.json"))
        #expect(LoginAcquire.value(
            provider: claude, home: home,
            variables: ["CLAUDE_CODE_OAUTH_TOKEN": "sk-ant-oat01-" + String(repeating: "a", count: 40)]) == nil)
        let codex = try #require(LoginProvider.named("codex"))
        let key = "sk-proj-" + String(repeating: "k", count: 40)
        #expect(LoginAcquire.value(provider: codex, home: home, variables: ["OPENAI_API_KEY": key])?.value == Data(key.utf8))
        #expect(LoginAcquire.value(
            provider: codex, home: home, variables: ["OPENAI_API_KEY": "sk-rvph_" + String(repeating: "0", count: 32)]) == nil)
    }

    @Test func claudeSignInReadsTheTokenItPrintedSoNothingIsPasted() throws {
        let recipe = BoxAgentLogin.claude.recipe
        let token = "sk-ant-oat01-" + String(repeating: "Qw3_", count: 20) + "AA"
        let shown = "\u{1B}[2K\u{1B}[1m✓ Long-lived authentication token created\u{1B}[22m\r\n"
            + "Your OAuth token (valid for 1 year):\r\n\r\n\u{1B}[33m\(token)\u{1B}[39m\r\n\r\n"
            + "Store this token securely. You won't be able to see it again.\r\n"
        var said = ""
        let found = try LoginAgentSignIn.acquire(
            recipe, readStdin: false, atTerminal: true, variables: [:],
            run: { _, _ in .init(status: 0, output: Data(shown.utf8)) },
            prompt: { Issue.record("no paste when the token was read"); return nil }, say: { said += $0 }).get()
        #expect(found.value == Data(token.utf8))
        #expect(said.contains("Paste") == false)
        #expect(said.contains(token) == false)
    }

    @Test func aWrappedTokenIsJoinedAndAnUnclearOneFallsBackToThePaste() {
        let head = "sk-ant-oat01-" + String(repeating: "a", count: 60)
        let tail = String(repeating: "b", count: 37) + "AA"
        let wrapped = "Your OAuth token:\n  \(head)\n  \(tail)\nStore this token securely.\n"
        #expect(LoginPrintedToken.find(prefix: "sk-ant-oat", in: Data(wrapped.utf8)) == head + tail)
        let other = "sk-ant-oat01-" + String(repeating: "z", count: 90)
        let two = "\(head)\(tail)\n\(other)\n"
        #expect(LoginPrintedToken.find(prefix: "sk-ant-oat", in: Data(two.utf8)) == nil)
        #expect(LoginPrintedToken.find(prefix: "sk-ant-oat", in: Data("no token here\n".utf8)) == nil)
        let cut = "│ sk-ant-oat01-" + String(repeating: "c", count: 40) + " │\n"
        #expect(LoginPrintedToken.find(prefix: "sk-ant-oat", in: Data(cut.utf8)) == nil)
        let twice = "\(head)\(tail)\nexport CLAUDE_CODE_OAUTH_TOKEN=\(head)\(tail)\n"
        #expect(LoginPrintedToken.find(prefix: "sk-ant-oat", in: Data(twice.utf8)) == head + tail)
    }

    @Test func claudeSignInRunsItsOwnCommandThenTakesThePastedToken() throws {
        let recipe = BoxAgentLogin.claude.recipe
        let token = "sk-ant-oat01-" + String(repeating: "Qw3_", count: 20)
        var ran: [String] = []
        var said = ""
        let found = try LoginAgentSignIn.acquire(
            recipe, readStdin: false, atTerminal: true, variables: [:],
            run: { executable, arguments in ran = [executable] + arguments; return .init(status: 0, output: nil) },
            prompt: { Data("\(token)\n".utf8) }, say: { said += $0 }).get()
        #expect(ran == ["claude", "setup-token"])
        #expect(found.value == Data(token.utf8))
        #expect(found.origin == "signed in with claude setup-token")
        #expect(said.contains("Paste the token claude printed."))
        #expect(said.contains(token) == false)

        let failed = LoginAgentSignIn.acquire(
            recipe, readStdin: false, atTerminal: true, variables: [:], run: { _, _ in .init(status: 130, output: nil) },
            prompt: { Issue.record("no prompt after a failed sign-in"); return nil }, say: { _ in })
        #expect((try? failed.get()) == nil)
        let missing = LoginAgentSignIn.acquire(
            recipe, readStdin: false, atTerminal: true, variables: [:], run: { _, _ in nil }, prompt: { nil }, say: { _ in })
        guard case .failure(let failure) = missing else { Issue.record("expected failure"); return }
        #expect(failure.message.contains("not on your PATH"))
        let wrongShape = LoginAgentSignIn.acquire(
            recipe, readStdin: true, atTerminal: false, variables: [:], prompt: { Data("sk-ant-api03-abcdefghijklmnopqrstuvwxyz".utf8) },
            say: { _ in })
        guard case .failure(let shape) = wrongShape else { Issue.record("an API key is not a setup token"); return }
        #expect(shape.message.contains("sk-ant-oat"))
        #expect(shape.message.contains("abcdefghijkl") == false)
    }

    @Test func claudeSignInNeedsATerminalOrStdin() {
        let step = LoginAgentSignIn.step(BoxAgentLogin.claude.recipe, readStdin: false, atTerminal: false, variables: [:])
        guard case .refuse(let reason) = step else { Issue.record("expected a refusal"); return }
        #expect(reason.contains("claude setup-token"))
        #expect(reason.contains("rv login connect claude --stdin"))
        #expect(LoginAgentSignIn.step(BoxAgentLogin.claude.recipe, readStdin: true, atTerminal: false, variables: [:]) == .prompt)
    }

    @Test func firstBoxRunOffersTheSignInOnlyWhenNoLoginIsHeld() throws {
        let fixture = try SecretsCLIFixture()
        defer { fixture.tearDown() }
        let environment = fixture.environment()
        let empty = try SecretsRun.configuration(environment).get()
        #expect(LoginFirstRun.offer(agentName: "claude", executable: "/usr/local/bin/claude", configuration: empty, atTerminal: true) == .claude)
        #expect(LoginFirstRun.offer(agentName: nil, executable: "/opt/bin/agy", configuration: empty, atTerminal: true) == .agy)
        #expect(LoginFirstRun.offer(agentName: "claude", executable: "claude", configuration: empty, atTerminal: false) == nil)
        #expect(LoginFirstRun.offer(agentName: nil, executable: "/usr/bin/vim", configuration: empty, atTerminal: true) == nil)
        _ = try LoginRun.connect(
            provider: "claude", value: Data(("sk-ant-oat01-" + String(repeating: "a", count: 40)).utf8), origin: "pasted",
            environment: environment).get()
        let held = try SecretsRun.configuration(environment).get()
        #expect(LoginFirstRun.offer(agentName: "claude", executable: "claude", configuration: held, atTerminal: true) == nil)
    }
}
