#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif
import Foundation
import Synchronization
import Testing
@testable import RVIsolation
@testable import RVSecrets

@Suite("BoxAgentMode")
struct BoxAgentModeTests {
    @Test func eachAgentStartsWithoutPrompts() {
        // Claude's mode is in its box settings, not argv: its exit hint
        // repeats argv, and a host copy of that line would run unboxed.
        #expect(BoxAgentMode.arguments(.claude, user: []) == [])
        #expect(BoxAgentMode.arguments(.claude, user: ["--resume"]) == ["--resume"])
        // With no staged box home (the macOS VM) the flag is the only way.
        #expect(BoxAgentMode.arguments(.claude, user: [], homeStaged: false) == ["--dangerously-skip-permissions"])
        #expect(BoxAgentMode.arguments(.codex, user: ["fix the build"])
            == ["--dangerously-bypass-approvals-and-sandbox", "fix the build"])
        #expect(BoxAgentMode.arguments(.agy, user: ["--resume"]) == ["--dangerously-skip-permissions", "--resume"])
    }

    @Test func aModeTheUserChoseWins() {
        #expect(BoxAgentMode.arguments(.claude, user: ["--permission-mode", "plan"]) == ["--permission-mode", "plan"])
        #expect(BoxAgentMode.arguments(.claude, user: ["--permission-mode=acceptEdits"]) == ["--permission-mode=acceptEdits"])
        #expect(BoxAgentMode.arguments(.codex, user: ["-s", "read-only"]) == ["-s", "read-only"])
        #expect(BoxAgentMode.arguments(.codex, user: ["--full-auto"]) == ["--full-auto"])
        #expect(BoxAgentMode.arguments(.agy, user: ["--mode=plan"]) == ["--mode=plan"])
    }

    @Test func helpVersionAndHousekeepingGetNothingAdded() {
        #expect(BoxAgentMode.arguments(.claude, user: ["--version"]) == ["--version"])
        #expect(BoxAgentMode.arguments(.codex, user: ["login"]) == ["login"])
        #expect(BoxAgentMode.arguments(.claude, user: ["mcp", "list"]) == ["mcp", "list"])
        #expect(BoxAgentMode.arguments(.agy, user: ["models"]) == ["models"])
        #expect(BoxAgentMode.arguments(.codex, user: ["doctor"]) == ["doctor"])
        // A session subcommand still starts without prompts: Codex's flag is global.
        #expect(BoxAgentMode.arguments(.codex, user: ["exec", "fix it"])
            == ["--dangerously-bypass-approvals-and-sandbox", "exec", "fix it"])
        // A prompt that says "login" is a prompt, not the subcommand.
        #expect(BoxAgentMode.arguments(.agy, user: ["-p", "models"]) == ["--dangerously-skip-permissions", "-p", "models"])
        // Words after `--` are the agent's own; a flag-looking prompt there decides nothing.
        #expect(BoxAgentMode.arguments(.codex, user: ["--", "--full-auto"])
            == ["--dangerously-bypass-approvals-and-sandbox", "--", "--full-auto"])
    }
}

@Suite("BoxAgentLaunchPlan")
struct BoxAgentLaunchPlanTests {
    static let account = CodexChatGPTLogin.Account(accountID: "acct_123", planType: "pro")!
    static let remote = GitHubRemote(remoteURL: "git@github.com:acme/app.git")!

    static func source(_ files: [String: String] = [:]) -> BoxHomeSource {
        BoxHomeSource(
            readFile: { files[$0].map { Data($0.utf8) } },
            listTree: { root in files.keys.filter { $0.hasPrefix(root + "/") } })
    }

    static func input(
        _ agent: BoxAgentLogin, login: BoxAgentHeldLogin?, lease: [String: String], project: String? = "/Users/ada/app"
    ) -> BoxAgentLaunchPlan.Input {
        BoxAgentLaunchPlan.Input(
            agent: agent, login: login, lease: lease, remote: remote, identity: (name: "Ada", email: "ada@example.com"),
            projectPathInBox: project, now: Date(timeIntervalSince1970: 1_800_000_000),
            refreshPlaceholder: { "rvph_" + String(repeating: "0", count: 32) })
    }

    static func json(_ file: BoxHomeFile?) -> [String: Any]? {
        file.flatMap { (try? JSONSerialization.jsonObject(with: $0.contents)) as? [String: Any] }
    }

    @Test func codexChatGPTGetsAStandInLoginAndTheGatewayProvider() throws {
        let access = "rvph_" + String(repeating: "a", count: 32)
        let lease = [
            "RV_CODEX_ACCESS_TOKEN": access, "RV_CODEX_BASE_URL": "http://127.0.0.1:4400/s/RV_CODEX_ACCESS_TOKEN",
        ]
        let plan = BoxAgentLaunchPlan.plan(
            Self.input(.codex, login: .codexChatGPT(Self.account), lease: lease),
            source: Self.source([".codex/config.toml": "model = \"gpt-5\"\n[projects.\"/Users/ada/app\"]\ntrust_level = \"untrusted\"\n"]))
        #expect(plan.notes.isEmpty)
        let auth = try #require(Self.json(plan.home.file(".codex/auth.json")))
        let tokens = try #require(auth["tokens"] as? [String: String])
        #expect(tokens["access_token"] == access)
        #expect(tokens["refresh_token"] == "rvph_" + String(repeating: "0", count: 32))
        #expect(tokens["account_id"] == "acct_123")
        let config = String(decoding: try #require(plan.home.file(".codex/config.toml")).contents, as: UTF8.self)
        #expect(config.contains("base_url = \"http://127.0.0.1:4400/s/RV_CODEX_ACCESS_TOKEN\""))
        #expect(config.contains("requires_openai_auth = true"))
        #expect(config.contains("cli_auth_credentials_store = \"file\""))
        #expect(config.contains("model = \"gpt-5\""))
        // The trust table is rv's, once: TOML refuses a table defined twice.
        #expect(config.components(separatedBy: "[projects.\"/Users/ada/app\"]").count == 2)
        #expect(config.hasSuffix("[projects.\"/Users/ada/app\"]\ntrust_level = \"trusted\"\n"))
        #expect(config.contains("untrusted") == false)
    }

    @Test func codexWithAnAPIKeyKeepsTheKeyVariable() throws {
        let plan = BoxAgentLaunchPlan.plan(
            Self.input(.codex, login: .codexAPIKey, lease: [
                "OPENAI_API_KEY": "sk-rvph_" + String(repeating: "b", count: 32),
                "OPENAI_BASE_URL": "http://127.0.0.1:4400/s/OPENAI_API_KEY",
            ]),
            source: Self.source())
        #expect(plan.home.file(".codex/auth.json") == nil)
        let config = String(decoding: try #require(plan.home.file(".codex/config.toml")).contents, as: UTF8.self)
        #expect(config.contains("env_key = \"OPENAI_API_KEY\""))
    }

    @Test func claudeStartsPastItsDialogs() throws {
        let plan = BoxAgentLaunchPlan.plan(
            Self.input(.claude, login: nil, lease: [:]),
            source: Self.source([
                ".claude/settings.json": #"{"model":"opus","permissions":{"allow":["Bash(ls:*)"],"defaultMode":"plan"}}"#,
                ".claude.json": #"{"oauthAccount":{"x":1},"mcpServers":{"fs":{"command":"npx","args":["mcp-fs"]}}}"#,
            ]))
        let settings = try #require(Self.json(plan.home.file(".claude/settings.json")))
        #expect(settings["skipDangerousModePermissionPrompt"] as? Bool == true)
        #expect(settings["model"] as? String == "opus")
        let permissions = try #require(settings["permissions"] as? [String: Any])
        #expect(permissions["defaultMode"] as? String == "bypassPermissions")
        #expect(permissions["allow"] as? [String] == ["Bash(ls:*)"], "the user's own rules stay")
        let state = try #require(Self.json(plan.home.file(".claude.json")))
        #expect(state["hasCompletedOnboarding"] as? Bool == true)
        #expect(state["oauthAccount"] == nil)
        #expect((state["mcpServers"] as? [String: Any])?["fs"] != nil)
        let project = (state["projects"] as? [String: Any])?["/Users/ada/app"] as? [String: Any]
        #expect(project?["hasTrustDialogAccepted"] as? Bool == true)
    }

    @Test func agyGetsTheGeminiProviderAndGitThroughTheGateway() throws {
        let git = "rvph_" + String(repeating: "d", count: 32)
        let plan = BoxAgentLaunchPlan.plan(
            Self.input(.agy, login: .geminiAPIKey, lease: [
                "GEMINI_API_KEY": "rvph_" + String(repeating: "e", count: 32),
                "GOOGLE_GEMINI_BASE_URL": "http://127.0.0.1:4400/s/GEMINI_API_KEY",
                "RV_GIT_GITHUB": git, "RV_GIT_GITHUB_URL": "http://127.0.0.1:4400/s/RV_GIT_GITHUB",
            ]),
            source: Self.source())
        #expect(Self.json(plan.home.file(".gemini/antigravity-cli/settings.json"))?["modelProvider"] as? String == "gemini")
        let gitconfig = String(decoding: try #require(plan.home.file(".gitconfig")).contents, as: UTF8.self)
        #expect(gitconfig.contains("insteadOf = git@github.com:acme/app.git"))
        #expect(gitconfig.contains("name = Ada"))
        #expect(gitconfig.contains(Data("x-access-token:\(git)".utf8).base64EncodedString()))
    }

    @Test func aMissingLoginIsANoteNotAFailure() {
        // Claude signs itself in inside the box: no login is not a gap.
        let claude = BoxAgentLaunchPlan.plan(Self.input(.claude, login: nil, lease: [:]), source: Self.source())
        #expect(claude.notes.isEmpty)
        let none = BoxAgentLaunchPlan.plan(Self.input(.agy, login: nil, lease: [:]), source: Self.source())
        #expect(none.notes == ["rv holds no Antigravity (Gemini API key) login; sign in once: rv auth agy login"])
        let unleased = BoxAgentLaunchPlan.plan(Self.input(.agy, login: .geminiAPIKey, lease: [:]), source: Self.source())
        #expect(unleased.notes.first?.contains("GEMINI_API_KEY is not in this box's profile") == true)
        #expect(unleased.home.file(".gitconfig") != nil)
    }

    @Test func leaseNamesAndHeldLogins() throws {
        let configuration = try SecretsConfiguration.decode(Data("""
            {"version":1,"secrets":[
              {"name":"OPENAI_API_KEY","source":{"keychain":{"service":"rv.secrets","account":"OPENAI_API_KEY"}},
               "delivery":{"gateway":{"upstream":"https://api.openai.com/v1","baseURLEnv":"OPENAI_BASE_URL"}}},
              {"name":"RV_GIT_GITHUB","source":{"keychain":{"service":"rv.secrets","account":"GITHUB_TOKEN"}},
               "delivery":{"gateway":{"upstream":"https://github.com","baseURLEnv":"RV_GIT_GITHUB_URL"}}}
            ]}
            """.utf8)).get()
        #expect(BoxAgentHeldLogin.held(.codex, configuration: configuration, codexAccount: Self.account) == .codexAPIKey)
        #expect(BoxAgentHeldLogin.held(.claude, configuration: configuration, codexAccount: nil) == nil)
        var withSignIn = configuration
        withSignIn.secrets.append(try #require(CodexChatGPTLogin.definition()))
        #expect(BoxAgentHeldLogin.held(.codex, configuration: withSignIn, codexAccount: Self.account)
            == .codexChatGPT(Self.account))
        // Without the account record the sign-in can't be stood in.
        #expect(BoxAgentHeldLogin.held(.codex, configuration: withSignIn, codexAccount: nil) == .codexAPIKey)
        #expect(BoxAgentLaunchPlan.leaseNames(login: .codexAPIKey, remote: Self.remote, configuration: configuration)
            == ["OPENAI_API_KEY", "RV_GIT_GITHUB"])
        #expect(BoxAgentLaunchPlan.leaseNames(login: nil, remote: nil, configuration: configuration).isEmpty)
        #expect(BoxAgentLaunchPlan.narrowing(remote: Self.remote)
            == ["RV_GIT_GITHUB": URL(string: "https://github.com/acme/app.git")!])
        #expect(BoxAgentHeldLogin.leased(.codex, lease: ["OPENAI_API_KEY": "x"], codexAccount: Self.account) == .codexAPIKey)
    }

    @Test func narrowingOnlyEverNarrows() throws {
        let stored = SecretGatewayBinding(
            upstream: URL(string: "https://github.com")!, baseURLEnv: "RV_GIT_GITHUB_URL",
            allow: [.preset(.githubClone)])
        let narrowed = try #require(stored.narrowed(to: URL(string: "https://github.com/acme/app.git")!))
        #expect(narrowed.upstream.absoluteString == "https://github.com/acme/app.git")
        #expect(narrowed.allow == stored.allow)
        #expect(stored.narrowed(to: URL(string: "https://evil.example/acme/app.git")!) == nil)
        #expect(stored.narrowed(to: URL(string: "http://github.com/acme/app.git")!) == nil)
        #expect(stored.narrowed(to: URL(string: "https://github.com:8443/acme/app.git")!) == nil)
        let repo = narrowed
        #expect(repo.narrowed(to: URL(string: "https://github.com/acme/other.git")!) == nil)
        #expect(repo.narrowed(to: URL(string: "https://github.com/acme/app.git/../other.git")!) == nil)
        #expect(repo.narrowed(to: URL(string: "https://github.com/acme/app.gitx")!) == nil)
    }

    @Test func gitConfigText() {
        let text = """
            [core]
            \tbare = false
            [remote "upstream"]
            \turl = git@github.com:other/app.git
            [remote "origin"]
            \turl = https://github.com/acme/app.git
            \tfetch = +refs/heads/*:refs/remotes/origin/*
            [User]
            \tname = "Ada Lovelace"
            \temail = ada@example.com
            """
        #expect(BoxGitConfigText.origin(text) == GitHubRemote(owner: "acme", repo: "app"))
        let identity = BoxGitConfigText.identity(text)
        #expect(identity.name == "Ada Lovelace")
        #expect(identity.email == "ada@example.com")
        #expect(BoxGitConfigText.origin("[remote \"origin\"]\n\turl = https://gitlab.com/a/b.git\n") == nil)
    }

    @Test func theAgentALaunchRuns() {
        #expect(BoxAgentLaunchStaging.agent(executable: "/opt/homebrew/bin/claude", arguments: []) == .claude)
        #expect(BoxAgentLaunchStaging.agent(executable: "/usr/bin/env", arguments: ["codex", "--yolo"]) == .codex)
        #expect(BoxAgentLaunchStaging.agent(executable: "/usr/bin/env", arguments: ["-i", "agy"]) == nil)
        #expect(BoxAgentLaunchStaging.agent(executable: "/usr/local/bin/agy", arguments: []) == .agy)
        #expect(BoxAgentLaunchStaging.agent(executable: "/usr/bin/npm", arguments: []) == nil)
    }
}

/// Codex's ChatGPT sign-in through the refresh grant rv holds.
@Suite("Codex ChatGPT refresh")
struct CodexChatGPTRefreshTests {
    static var source: OAuthSource {
        var source = CodexChatGPTLogin.source(refreshToken: SecretOAuthTests.refreshItem)!
        source.requireTokenType = false
        return source
    }

    @Test func theDefinitionRoundTripsThroughSecretsJSON() throws {
        let definition = try #require(CodexChatGPTLogin.definition())
        let encoded = SecretsConfiguration(secrets: [definition]).encoded()
        let decoded = try SecretsConfiguration.decode(encoded).get()
        let stored = try #require(decoded.secret(named: CodexChatGPTLogin.secretName))
        guard case .oauth(let oauth) = stored.source, case .gateway(let binding) = stored.delivery else {
            Issue.record("expected an oauth source and a gateway delivery")
            return
        }
        #expect(oauth.requireTokenType == false)
        #expect(oauth.refreshToken == CodexChatGPTLogin.refreshItem)
        #expect(oauth.tokenURL.host == "auth.openai.com")
        #expect(binding.upstream.absoluteString == "https://chatgpt.com/backend-api/codex")
        #expect(binding.baseURLEnv == "RV_CODEX_BASE_URL")
        #expect(String(decoding: encoded, as: UTF8.self).contains("\"requireTokenType\":false")
            || String(decoding: encoded, as: UTF8.self).contains("\"requireTokenType\" : false"))
    }

    @Test func anAnswerWithoutTokenTypeMintsAndTheRotationIsStoredFirst() throws {
        let issuer = try SecretOAuthTests.Issuer([
            .response(status: 200, body: SecretOAuthTests.json([
                "access_token": "at-chatgpt", "refresh_token": "rt-2", "expires_in": 864_000, "id_token": "x.y.z",
            ])),
        ])
        defer { issuer.tearDown() }
        let order = Mutex<[String]>([])
        var minter = issuer.minter
        let write = minter.write
        minter.write = { item, value in
            order.withLock { $0.append("write") }
            return write(item, value)
        }
        guard case .success(let value) = minter.mint(Self.source), let minted = OAuthAccessToken(value) else {
            Issue.record("expected a token")
            return
        }
        order.withLock { $0.append("use") }
        #expect(minted.token == SecretValue("at-chatgpt"))
        #expect(order.withLock { $0 } == ["write", "use"])
        #expect(issuer.keychain.withLock { $0[SecretOAuthTests.refreshItem] } == "rt-2")
        // OpenAI's form fields: no client secret, Codex's scope.
        #expect(issuer.sent.withLock { $0.first?["scope"] } == "openid profile email")
        #expect(issuer.sent.withLock { $0.first?["client_secret"] } == nil)
    }

    @Test func aRotationThatCannotBeStoredIsNeverUsed() throws {
        let issuer = try SecretOAuthTests.Issuer([
            .response(status: 200, body: SecretOAuthTests.json(["access_token": "at-x", "refresh_token": "rt-2"])),
        ])
        defer { issuer.tearDown() }
        issuer.writable.withLock { $0 = false }
        guard case .failure(let error) = issuer.minter.mint(Self.source) else {
            Issue.record("a token whose rotation was lost must not be served")
            return
        }
        #expect(error.message.contains("reauthorize"))
    }

    @Test func tokenTypeStaysRequiredElsewhereAndAWrongTypeIsAlwaysRefused() {
        let missing = OAuthTokenMinter.Exchange.response(status: 200, body: SecretOAuthTests.json(["access_token": "at"]))
        guard case .failed = OAuthTokenMinter.classify(missing, grant: .refreshToken) else {
            Issue.record("a source that requires token_type refuses an answer without it")
            return
        }
        guard case .minted = OAuthTokenMinter.classify(missing, grant: .refreshToken, requireTokenType: false) else {
            Issue.record("Codex's source accepts it")
            return
        }
        let mac = OAuthTokenMinter.Exchange.response(
            status: 200, body: SecretOAuthTests.json(["access_token": "at", "token_type": "mac"]))
        guard case .failed = OAuthTokenMinter.classify(mac, grant: .refreshToken, requireTokenType: false) else {
            Issue.record("a non-bearer token is refused")
            return
        }
    }

    @Test func signInArgumentsAndDeviceCode() {
        #expect(CodexChatGPTLogin.signInArguments(deviceCode: true).contains("--device-auth"))
        #expect(CodexChatGPTLogin.signInArguments(deviceCode: false).contains("--device-auth") == false)
        #expect(CodexChatGPTLogin.wantsDeviceCode(asked: false, environment: ["SSH_CONNECTION": "1 2 3 4"]))
        #expect(CodexChatGPTLogin.wantsDeviceCode(asked: false, environment: [:]) == false)
    }

    @Test func takeSessionReadsOnceAndDeletes() throws {
        let home = FileManager.default.temporaryDirectory.appendingPathComponent("rv-codex-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: home) }
        let auth = home.appendingPathComponent("auth.json")
        try Data(#"{"auth_mode":"chatgpt","tokens":{"refresh_token":"rt_real","account_id":"acct_9"}}"#.utf8).write(to: auth)
        let session = try CodexChatGPTLogin.takeSession(signInHome: home).get()
        #expect(session.accountID == "acct_9")
        #expect(FileManager.default.fileExists(atPath: auth.path) == false)
        #expect(CodexChatGPTLogin.takeSession(signInHome: home) == .failure(.noFile))
        // A link is not followed, and is removed.
        try FileManager.default.createSymbolicLink(atPath: auth.path, withDestinationPath: "/etc/hosts")
        #expect(CodexChatGPTLogin.takeSession(signInHome: home) == .failure(.noFile))
        #expect((try? FileManager.default.destinationOfSymbolicLink(atPath: auth.path)) == nil)
    }

    @Test func accountRecordRoundTrips() throws {
        let account = try #require(CodexChatGPTLogin.Account(accountID: "acct_1", planType: "plus"))
        #expect(CodexChatGPTLogin.Account(encoded: account.encoded) == account)
        #expect(CodexChatGPTLogin.Account(accountID: "acct 1", planType: nil) == nil)
    }
}
