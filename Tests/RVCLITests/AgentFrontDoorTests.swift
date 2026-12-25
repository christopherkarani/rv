import ArgumentParser
import Foundation
import RVDomain
import RVIsolation
import RVPolicy
import RVTheme
import Synchronization
import Testing
@testable import RVCLI
@testable import RVSecrets

@Suite("rv claude, rv codex, rv agy")
struct AgentFrontDoorTests {
    /// Codex's detached app-server cannot start in the cage: there it runs
    /// without one. The micro-VM and other agents keep their words as typed.
    @Test func codexInTheCageRunsWithoutItsBackgroundServer() {
        let knows = { true }
        #expect(BoxAgentFrontDoor.cageArguments(agent: "codex", wall: .cage, arguments: ["resume", "x"], knowsNoDaemon: knows)
            == ["--no-daemon", "resume", "x"])
        #expect(BoxAgentFrontDoor.cageArguments(agent: "codex", wall: .cage, arguments: ["--no-daemon"], knowsNoDaemon: knows)
            == ["--no-daemon"])
        #expect(BoxAgentFrontDoor.cageArguments(agent: "codex", wall: .linux, arguments: [], knowsNoDaemon: knows) == [])
        #expect(BoxAgentFrontDoor.cageArguments(agent: "claude", wall: .cage, arguments: [], knowsNoDaemon: knows) == [])
        // An older Codex (0.142) refuses the flag: it starts as typed.
        #expect(BoxAgentFrontDoor.cageArguments(agent: "codex", wall: .cage, arguments: ["x"], knowsNoDaemon: { false })
            == ["x"])
    }

    /// A window whose folder was replaced and whose shell names none: rv
    /// says so instead of starting somewhere it guessed.
    @Test func aWindowWithNoFolderIsToldToCdBack() {
        let refusal = BoxAgentFrontDoor.folderGone(agent: "claude")
        #expect(refusal.text.contains("This window's folder no longer exists"))
        #expect(refusal.fix == "cd into the project folder, then run rv claude again")
    }

    @Test func theFrontDoorsParseAndPassEveryWordThrough() throws {
        let claude = try #require(try RV.parseAsRoot(["claude", "--resume", "-p", "fix it"]) as? ClaudeCommand)
        #expect(claude.agentArguments == ["--resume", "-p", "fix it"])
        let codex = try #require(try RV.parseAsRoot(["codex", "exec", "--json"]) as? CodexCommand)
        #expect(codex.agentArguments == ["exec", "--json"])
        let agy = try #require(try RV.parseAsRoot(["agy"]) as? AgyCommand)
        #expect(agy.agentArguments.isEmpty)
        #expect(BoxAgentFrontDoor.boxWords(agent: "codex", arguments: ["--", "x"]) == ["codex", "--", "--", "x"])
        // `rv box claude …` reads back the same target.
        #expect(BoxPlan.target(BoxAgentFrontDoor.boxWords(agent: "claude", arguments: ["--resume"]))
            == .success(.agent("claude", arguments: ["--resume"])))
    }

    @Test func theExitLinesResumeReachesClaudeInTheBoxWordForWord() throws {
        let id = "38d18e77-4e63-4db2-a4a6-1d532ffd8332"
        let words = BoxPlan.resumeCommand(sessionID: id).split(separator: " ").map(String.init)
        let claude = try #require(try RV.parseAsRoot(Array(words.dropFirst())) as? ClaudeCommand)
        #expect(BoxAgentFrontDoor.arguments("claude", user: claude.agentArguments, wall: .linux) == ["--resume", id])
    }

    @Test func helpIsRvsPageAndTheAgentsHelpIsOneDashDashAway() {
        #expect(HelpDispatch.topic(arguments: ["claude", "--help"]) == .agents)
        #expect(HelpDispatch.topic(arguments: ["help", "agy"]) == .agents)
        #expect(HelpDispatch.topic(arguments: ["codex", "--", "--help"]) == nil)
        let page = HelpDispatch.text(.agents, palette: colorOffPalette, all: true)
        #expect(page.contains("rv claude [args...]"))
        #expect(page.contains("--dangerously-bypass-approvals-and-sandbox"))
    }

    @Test func antigravityIsAgyAndAgentsGetTheirNoPromptFlag() {
        #expect(BoxAgentFrontDoor.executableName("antigravity") == "agy")
        #expect(BoxAgentFrontDoor.executableName("claude") == "claude")
        #expect(BoxAgentFrontDoor.hook("agy") == .antigravity)
        #expect(BoxAgentFrontDoor.hook("claude") == nil)
        #expect(BoxAgentFrontDoor.arguments("antigravity", user: []) == ["--dangerously-skip-permissions"])
        // OpenCode is a box agent too: its `run` takes `--auto` (`OpenCodeFrontDoorTests`).
        #expect(BoxAgentFrontDoor.arguments("opencode", user: ["run"]) == ["run", "--auto"])
        #expect(BoxAgentFrontDoor.arguments("npm", user: ["test"]) == ["test"])
    }

    static let ready = BoxAgentPreflightResult(microVM: true, line: "box: Linux micro-VM · needs 8 GB memory, 4 CPUs")
    static let lean = BoxAgentPreflightResult(microVM: false, line: "box: lean defaults · no /dev/kvm")

    @Test func homeRefusesBeforeTheSignInAndNamesTheAgentsCommand() {
        let home = BoxAgentFrontDoor.projectRoot(
            agent: "claude", directory: "/Users/a", home: "/Users/a", hasGitEntry: { _ in false })
        #expect(home == .failure(BoxRefusal(
            why: "Your home folder can't be a box.", fix: "cd into a project folder, then run rv claude again")))
        let inside = BoxAgentFrontDoor.projectRoot(
            agent: "claude", directory: "/Users/a/app/src", home: "/Users/a", hasGitEntry: { $0 == "/Users/a/app" })
        #expect(inside == .success("/Users/a/app"))
    }

    @Test func aFolderAnotherBoxSetAsideIsNeverBoxedAgain() {
        // 2026-12-09: boxing ~/.rv-saved-X moved it again and copied 27 GB
        // (build output included) into a second box until the disk filled.
        for directory in ["/Users/a/code/.rv-saved-3C39187FCE56", "/Users/a/code/.rv-saved-3C39187FCE56/Sources"] {
            let saved = BoxAgentFrontDoor.projectRoot(
                agent: "claude", directory: directory, home: "/Users/a", hasGitEntry: { _ in true })
            guard case .failure(let refusal) = saved else {
                Issue.record("\(directory) was boxed")
                continue
            }
            #expect(refusal.fix?.contains("project folder itself") == true)
        }
        let lookalike = BoxAgentFrontDoor.projectRoot(
            agent: "claude", directory: "/Users/a/code/rv-saved-notes", home: "/Users/a", hasGitEntry: { $0 == "/Users/a/code/rv-saved-notes" })
        #expect(lookalike == .success("/Users/a/code/rv-saved-notes"))
    }

    @Test func theFirstRunReadsLikeOneHeaderAndCheckLines() {
        let plain = BoxInk.palette(isTerminal: false, environment: [:])
        #expect(BoxFrontDoorLines.header(agent: "claude", project: "/Users/a/rv_test", home: "/Users/a", palette: plain)
            == "◆ rv claude · ~/rv_test\n")
        #expect(BoxFrontDoorLines.readyLines(wall: .linux, seconds: 2.14, firstStart: false, next: nil, palette: plain)
            == "✓ Box ready  Linux micro-VM  [2.1s]\n")
        let first = BoxFrontDoorLines.readyLines(wall: .linux, seconds: 3, firstStart: true, next: nil, palette: plain)
        #expect(first.hasPrefix("✓ Box ready  Linux micro-VM · your folder stays untouched until you keep changes  [3.0s]\n"))
        #expect(first.contains("Ctrl-] d"))
        #expect(first.contains("rv undo can't take back pushes, API calls or uploads"))
        #expect(BoxFrontDoorLines.signedInLine("Claude", seconds: 14.2, palette: plain) == "✓ Signed in to Claude  [14s]\n")
        #expect(BoxFrontDoorLines.timing(125) == "[2m 05s]")
    }

    @Test func theMicroVMIsSilentAndAFallbackSaysWhyInOneLine() {
        let plain = BoxInk.palette(isTerminal: false, environment: [:])
        let vm = BoxAgentFrontDoor.wall(requested: nil, preflight: Self.ready, macOnly: nil)
        #expect(BoxAgentFrontDoor.frontDoorLines(choice: vm, preflight: Self.ready, verbose: false, palette: plain).isEmpty)
        let lean = BoxAgentPreflightResult(
            microVM: false, line: "box: lean defaults · x", reason: "the micro-VM needs macOS 26 or later")
        let cage = BoxAgentFrontDoor.wall(requested: nil, preflight: lean, macOnly: nil)
        #expect(BoxAgentFrontDoor.frontDoorLines(choice: cage, preflight: lean, verbose: false, palette: plain)
            == ["  Mac cage · the micro-VM needs macOS 26 or later\n"])
        #expect(BoxAgentFrontDoor.frontDoorLines(choice: vm, preflight: Self.ready, verbose: true, palette: plain)
            == ["  box: Linux micro-VM · needs 8 GB memory, 4 CPUs\n"])
    }

    @Test func theMicroVMWhenThePreflightSaysSoElseTheCage() {
        let vm = BoxAgentFrontDoor.wall(requested: nil, preflight: Self.ready, macOnly: nil)
        #expect(vm.wall == .linux)
        #expect(vm.lines == ["  box: Linux micro-VM · needs 8 GB memory, 4 CPUs"])
        let cage = BoxAgentFrontDoor.wall(requested: nil, preflight: Self.lean, macOnly: nil)
        #expect(cage.wall == .cage)
        #expect(cage.lines == ["  box: lean defaults · no /dev/kvm"])
        // A Mac-only project takes the cage and says why, whatever the preflight says.
        let xcode = BoxAgentFrontDoor.wall(requested: nil, preflight: Self.ready, macOnly: .xcodeProject("App.xcodeproj"))
        #expect(xcode.wall == .cage)
        #expect(xcode.lines.count == 1)
        #expect(xcode.lines[0].contains("App.xcodeproj"))
        // A flag wins.
        #expect(BoxAgentFrontDoor.wall(requested: .linux, preflight: nil, macOnly: nil) == (wall: .linux, lines: []))
    }

    @Test func anAgentInTheLinuxVMBootsTheAgentImageAndRunsItsOwnBinary() {
        let agent = BoxAgentFrontDoor.vmLaunch(wall: .linux, executable: "/usr/bin/env", arguments: ["claude", "--resume"])
        #expect(agent.options?.image == BoxAgentImage.current.reference)
        // The guest path is what the supervisor reads as a box seat.
        #expect(agent.executable == "/usr/local/bin/claude")
        #expect(agent.arguments == ["--resume"])
        let agy = BoxAgentFrontDoor.vmLaunch(wall: .linux, executable: "/usr/bin/env", arguments: ["agy"])
        #expect(agy.executable == "/usr/local/bin/agy")
        #expect(agy.arguments.isEmpty)
        let npm = BoxAgentFrontDoor.vmLaunch(wall: .linux, executable: "/usr/bin/env", arguments: ["npm", "test"])
        #expect(npm == .init(options: BoxWall.linux.microVM, executable: "/usr/bin/env", arguments: ["npm", "test"]))
        let cage = BoxAgentFrontDoor.vmLaunch(wall: .cage, executable: "/opt/homebrew/bin/claude", arguments: [])
        #expect(cage == .init(options: nil, executable: "/opt/homebrew/bin/claude", arguments: []))
        let mac = BoxAgentFrontDoor.vmLaunch(wall: .mac, executable: "/usr/bin/env", arguments: ["claude"])
        #expect(mac == .init(options: BoxWall.mac.microVM, executable: "/usr/bin/env", arguments: ["claude"]))
    }
}

@Suite("rv auth codex login (ChatGPT)")
struct LoginCodexChatGPTTests {
    static let idToken: String = {
        let claims: [String: Any] = ["https://api.openai.com/auth": ["chatgpt_account_id": "acct_42", "chatgpt_plan_type": "plus"]]
        let body = try! JSONSerialization.data(withJSONObject: claims).base64EncodedString()
            .replacingOccurrences(of: "=", with: "").replacingOccurrences(of: "+", with: "-").replacingOccurrences(of: "/", with: "_")
        return "eyJhbGciOiJSUzI1NiJ9.\(body).c2ln"
    }()

    @Test func codexSignsInWithChatGPTUnlessAKeyIsAsked() throws {
        let codex = try #require(LoginProvider.named("codex"))
        #expect(LoginConnect.signsInToChatGPT(provider: codex, apiKey: false, readStdin: false))
        #expect(LoginConnect.signsInToChatGPT(provider: codex, apiKey: true, readStdin: false) == false)
        #expect(LoginConnect.signsInToChatGPT(provider: codex, apiKey: false, readStdin: true) == false)
        #expect(LoginConnect.signsInToChatGPT(provider: try #require(LoginProvider.named("agy")), apiKey: false, readStdin: false) == false)
        #expect(LoginConnect.signsInToChatGPT(provider: try #require(LoginProvider.named("codex-chatgpt")), apiKey: false, readStdin: false))
        #expect(throws: (any Error).self) { _ = try RV.parseAsRoot(["login", "connect", "claude", "--api-key"]) }
        #expect(throws: Never.self) { _ = try RV.parseAsRoot(["login", "connect", "codex", "--device-code"]) }
    }

    @Test func logoutFailsWhileTheTokenIsStillThere_andCanBeRunAgain() throws {
        let fixture = try SecretsCLIFixture()
        defer { fixture.tearDown() }
        let account = CodexChatGPTLogin.accountFile(configDirectory: fixture.directory)
        try FileManager.default.createDirectory(at: account.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("{}".utf8).write(to: account)
        var environment = fixture.environment()
        environment.keychain.delete = { _, _ in false }
        for _ in 0..<2 {
            guard case .failure(let failure) = LoginCodexChatGPT.logout(environment: environment) else {
                Issue.record("a token still there is not disconnected")
                return
            }
            #expect(failure.message.hasPrefix("could not delete the ChatGPT sign-in"))
        }
        #expect(try LoginCodexChatGPT.logout(environment: fixture.environment()).get() == "Disconnected Codex (ChatGPT sign-in).\n")
        #expect(FileManager.default.fileExists(atPath: account.path) == false)
    }

    @Test func theSignInRunsInRvsFolderAndKeepsOnlyWhatRvNeeds() throws {
        let fixture = try SecretsCLIFixture()
        defer { fixture.tearDown() }
        let environment = fixture.environment()
        var ran: (arguments: [String], extra: [String: String])?
        var said: [String] = []
        let text = try LoginCodexChatGPT.connect(
            environment: environment, deviceCode: false, atTerminal: true, variables: [:],
            run: { executable, arguments, extra in
                #expect(executable == "codex")
                ran = (arguments, extra)
                let home = extra["CODEX_HOME"]!
                let auth = #"{"auth_mode":"chatgpt","tokens":{"id_token":"\#(Self.idToken)","access_token":"eyJreal","refresh_token":"rt_REAL_refresh"}}"#
                try! Data(auth.utf8).write(to: URL(fileURLWithPath: home).appendingPathComponent("auth.json"))
                return 0
            },
            say: { said.append($0) }).get()
        #expect(text.contains("Connected Codex (ChatGPT sign-in (plus))"))
        #expect(said.first?.contains("never ~/.codex") == true)
        let home = CodexChatGPTLogin.signInHome(configDirectory: fixture.directory)
        #expect(ran?.extra == ["CODEX_HOME": home.path])
        #expect(ran?.arguments == CodexChatGPTLogin.signInArguments)
        // The sign-in's file is gone; the refresh token is in the key store only.
        #expect(FileManager.default.fileExists(atPath: home.appendingPathComponent("auth.json").path) == false)
        let item = CodexChatGPTLogin.refreshItem
        #expect(fixture.keychain.items.withLock { $0["\(item.service)/\(item.account)"] } == Data("rt_REAL_refresh".utf8))
        let account = try #require(FileManager.default.contents(
            atPath: CodexChatGPTLogin.accountFile(configDirectory: fixture.directory).path))
        #expect(CodexChatGPTLogin.Account(encoded: account) == CodexChatGPTLogin.Account(accountID: "acct_42", planType: "plus"))
        let configuration = try SecretsRun.configuration(environment).get()
        let secret = try #require(configuration.secret(named: CodexChatGPTLogin.secretName))
        guard case .oauth(let oauth) = secret.source else {
            Issue.record("expected the refresh grant")
            return
        }
        #expect(oauth.refreshToken == item)
        #expect(oauth.requireTokenType == false)
        let files = (try? FileManager.default.contentsOfDirectory(atPath: fixture.directory.path)) ?? []
        for file in files where file.hasSuffix(".json") {
            let data = FileManager.default.contents(atPath: fixture.directory.appendingPathComponent(file).path) ?? Data()
            #expect(String(decoding: data, as: UTF8.self).contains("rt_REAL_refresh") == false, "\(file)")
        }
        #expect(LoginFirstRun.offer(agentName: "codex", executable: "codex", configuration: configuration, atTerminal: true) == nil)
        // A launch reads the record rv kept, with nothing to say.
        var notes: [String] = []
        #expect(LoginCodexChatGPT.account(configuration: configuration, environment: environment, say: { notes.append($0) })
            == CodexChatGPTLogin.Account(accountID: "acct_42", planType: "plus"))
        let empty = try SecretsConfiguration.decode(Data(#"{"version":1,"secrets":[]}"#.utf8)).get()
        _ = unlink(CodexChatGPTLogin.accountFile(configDirectory: fixture.directory).path)
        #expect(LoginCodexChatGPT.account(configuration: empty, environment: environment, say: { notes.append($0) }) == nil)
        #expect(notes.isEmpty)
        // A sign-in ChatGPT refused (rv's recorded block): the box starts
        // without it, with one line naming the fix.
        let block = OAuthRefreshBlock.stateFile(item, configDirectory: fixture.directory)
        try FileManager.default.createDirectory(at: block.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(#"{"recovery":"reauthorize","token":"old"}"#.utf8).write(to: block)
        #expect(LoginCodexChatGPT.account(configuration: configuration, environment: environment, say: { notes.append($0) }) == nil)
        #expect(notes.count == 1 && notes.first?.contains("sign in once more: rv auth codex login") == true)
        #expect(LoginCodexChatGPT.account(configuration: empty, environment: environment, say: { notes.append($0) }) == nil)
        #expect(notes.count == 1)
        // Codex says it itself, as a stop before the box (`codexRefusal`).
        #expect(LoginCodexChatGPT.account(
            configuration: configuration, environment: environment, sayRefused: false, say: { notes.append($0) }) == nil)
        #expect(notes.count == 1)
        #expect(LoginCodexChatGPT.refused(configuration: configuration, environment: environment))
        #expect(LoginCodexChatGPT.refused(configuration: empty, environment: environment) == false)
        // A refused sign-in is offered again in place, at a terminal.
        #expect(LoginFirstRun.offer(
            agentName: "codex", executable: "codex", configuration: configuration, atTerminal: true,
            codexAccount: CodexChatGPTLogin.Account(accountID: "acct_42", planType: "plus"), codexSignInRefused: true) == .codex)
        #expect(LoginFirstRun.offer(
            agentName: "codex", executable: "codex", configuration: configuration, atTerminal: false,
            codexSignInRefused: true) == nil)
        let stop = try #require(LoginCodexChatGPT.codexRefusal(held: ["RV_GIT_GITHUB"], refused: true))
        #expect(stop.fix == "sign in once more: rv auth codex login")
        #expect(LoginCodexChatGPT.codexRefusal(held: ["RV_GIT_GITHUB", "OPENAI_API_KEY"], refused: true) == nil)
        #expect(LoginCodexChatGPT.codexRefusal(held: [], refused: false) == nil)

        // Logout takes the definition, the refresh token and the record.
        #expect(try LoginCodexChatGPT.logout(environment: environment).get() != nil)
        #expect(try SecretsRun.configuration(environment).get().secret(named: CodexChatGPTLogin.secretName) == nil)
        #expect(fixture.keychain.items.withLock { $0["\(item.service)/\(item.account)"] } == nil)
        #expect(try LoginCodexChatGPT.logout(environment: environment).get() == nil)
    }

    @Test func aFailedSignInStoresNothing() throws {
        let fixture = try SecretsCLIFixture()
        defer { fixture.tearDown() }
        let environment = fixture.environment()
        let failed = LoginCodexChatGPT.connect(
            environment: environment, deviceCode: true, atTerminal: true, variables: [:],
            run: { _, arguments, _ in
                #expect(arguments.contains("--device-auth"))
                return 1
            },
            say: { _ in })
        guard case .failure(let failure) = failed else {
            Issue.record("a failed sign-in must not connect")
            return
        }
        #expect(failure.message.contains("did not finish"))
        #expect(LoginCodexChatGPT.connect(
            environment: environment, deviceCode: false, atTerminal: false, run: { _, _, _ in 0 }, say: { _ in }).isFailure)
        #expect(try SecretsRun.configuration(environment).get().secrets.isEmpty)
        #expect(fixture.keychain.items.withLock { $0.isEmpty })
    }
}

private extension Result {
    var isFailure: Bool {
        if case .failure = self { return true }
        return false
    }
}

@Suite("rv claude wires the logins rv holds into the project's profile")
struct BoxAgentProfileWiringTests {
    static let project = "/Users/chris/code/app"

    static func configuration() throws -> SecretsConfiguration {
        try SecretsConfiguration.decode(Data("""
            {"version":1,"secrets":[
              {"name":"CLAUDE_CODE_OAUTH_TOKEN","source":{"keychain":{"service":"rv.secrets","account":"CLAUDE_CODE_OAUTH_TOKEN"}},
               "delivery":{"gateway":{"upstream":"https://api.anthropic.com","baseURLEnv":"ANTHROPIC_BASE_URL"}}},
              {"name":"RV_GIT_GITHUB","source":{"keychain":{"service":"rv.secrets","account":"GITHUB_TOKEN"}},
               "delivery":{"gateway":{"upstream":"https://github.com","baseURLEnv":"RV_GIT_GITHUB_URL"}}},
              {"name":"GEMINI_API_KEY","source":{"keychain":{"service":"rv.secrets","account":"GEMINI_API_KEY"}},
               "delivery":{"environment":{}}}
            ]}
            """.utf8)).get()
    }

    @Test func onlyGatewayLoginsAndGitForAGitHubProjectAreWired() throws {
        let configuration = try Self.configuration()
        let remote = GitHubRemote(remoteURL: "git@github.com:acme/app.git")
        // Claude signs in inside the box: even a token an earlier rv kept
        // is never leased, only git.
        let claude = BoxAgentHeldLogin.held(.claude, configuration: configuration, codexAccount: nil)
        #expect(claude == nil)
        #expect(BoxAgentProfileWiring.heldSecrets(login: claude, remote: remote, configuration: configuration)
            == ["RV_GIT_GITHUB"])
        #expect(BoxAgentProfileWiring.heldSecrets(login: claude, remote: nil, configuration: configuration).isEmpty)
        // A key delivered as a real value never goes into a box profile.
        #expect(BoxAgentProfileWiring.heldSecrets(login: .geminiAPIKey, remote: nil, configuration: configuration).isEmpty)
    }

    @Test func noProfileGetsAPlaceholderOnlyOneTheVMCanTake() {
        let wiring = BoxAgentProfileWiring.plan(
            agent: "antigravity", wall: .linux, project: Self.project, policy: RuntimeResourcePolicy(),
            held: ["GEMINI_API_KEY"])
        guard case .create(let profile) = wiring else {
            Issue.record("expected a new profile, got \(wiring)")
            return
        }
        #expect(profile.id == "box-agy")
        #expect(profile.projects == [Self.project])
        #expect(profile.agents == ["antigravity", "agy"])
        #expect(profile.secrets == ["GEMINI_API_KEY"])
        #expect(profile.managedBy == RuntimeResourceProfile.managedByRV)
        #expect(profile.grantsHostPaths == false)
        #expect(wiring.line?.contains("box-agy") == true)
        // Next time the profile serves the agent and nothing changes.
        let policy = RuntimeResourcePolicy(profiles: [profile])
        #expect(BoxAgentProfileWiring.plan(
            agent: "agy", wall: .linux, project: Self.project, policy: policy, held: ["GEMINI_API_KEY"]) == .none)
        // A login connected later is added to it; one logged out leaves it.
        var both = profile
        both.secrets = ["GEMINI_API_KEY", "RV_GIT_GITHUB"]
        #expect(BoxAgentProfileWiring.plan(
            agent: "agy", wall: .cage, project: Self.project, policy: policy, held: ["GEMINI_API_KEY", "RV_GIT_GITHUB"])
            == .replace(both))
        var none = profile
        none.secrets = []
        #expect(BoxAgentProfileWiring.plan(agent: "agy", wall: .cage, project: Self.project, policy: policy, held: [])
            == .replace(none))
        // The user's own profile is only ever added to.
        let mine = RuntimeResourceProfile(
            id: "main", projects: [Self.project], agents: ["agy"], readFiles: ["/Users/chris/.npmrc"],
            secrets: ["GEMINI_API_KEY", "MY_TOKEN"])
        #expect(BoxAgentProfileWiring.plan(
            agent: "agy", wall: .cage, project: Self.project, policy: RuntimeResourcePolicy(profiles: [mine]),
            held: ["RV_GIT_GITHUB"]) == .attach(profileID: "main", secrets: ["RV_GIT_GITHUB"]))
    }

    /// The store refuses a profile that names a variable twice or stages
    /// more than 16 secrets; the box then started with no login at all.
    @Test func theWiredProfileStaysOneTheStoreAccepts() throws {
        var mine = RuntimeResourceProfile(id: "main", projects: [Self.project], agents: ["opencode"])
        mine.keychain = [RuntimeResourceProfile.KeychainEntry(service: "s", account: "a", env: "ANTHROPIC_API_KEY")]
        mine.environment = [RuntimeResourceProfile.Environment(name: "OPENAI_API_KEY", hostVariable: "OPENAI_API_KEY")]
        let wiring = BoxAgentProfileWiring.plan(
            agent: "opencode", wall: .linux, project: Self.project, policy: RuntimeResourcePolicy(profiles: [mine]),
            held: ["ANTHROPIC_API_KEY", "OPENAI_API_KEY", "OPENROUTER_API_KEY"])
        #expect(wiring == .attach(profileID: "main", secrets: ["OPENROUTER_API_KEY"]))

        let many = (1...20).map { "KEY_\($0)" }
        guard case .create(let made) = BoxAgentProfileWiring.plan(
            agent: "pi", wall: .linux, project: Self.project, policy: RuntimeResourcePolicy(), held: many)
        else {
            Issue.record("expected a new profile")
            return
        }
        #expect(made.secrets == Array(many.prefix(16)))
        let written = RuntimeResourcePolicyFile.encode(RuntimeResourcePolicy(profiles: [made]))
        #expect((try? RuntimeResourcePolicyStore.decode(written).get()) != nil)
    }

    /// Chris's Mac, 19 Dec 2026: 32 profiles (the store's cap), nearly all
    /// rv-made for test folders, so a new folder's profile was refused and
    /// the box started with no logins. Folders now share one.
    @Test func aNewFolderJoinsAProfileWithTheSameAgentAndSecrets() {
        let other = RuntimeResourceProfile(
            id: "box-opencode", projects: ["/Users/me/qa-1"], agents: ["opencode"], secrets: ["ANTHROPIC_API_KEY"],
            managedBy: RuntimeResourceProfile.managedByRV)
        let policy = RuntimeResourcePolicy(profiles: [other])
        #expect(BoxAgentProfileWiring.plan(
            agent: "opencode", wall: .linux, project: Self.project, policy: policy, held: ["ANTHROPIC_API_KEY"])
            == .join(profileID: "box-opencode", project: Self.project))
        // Other secrets, or a profile the user wrote: a profile of its own.
        guard case .create = BoxAgentProfileWiring.plan(
            agent: "opencode", wall: .linux, project: Self.project, policy: policy,
            held: ["ANTHROPIC_API_KEY", "RV_GIT_GITHUB"])
        else {
            Issue.record("different secrets must not share")
            return
        }
        var users = other
        users.managedBy = nil
        guard case .create = BoxAgentProfileWiring.plan(
            agent: "opencode", wall: .linux, project: Self.project, policy: RuntimeResourcePolicy(profiles: [users]),
            held: ["ANTHROPIC_API_KEY"])
        else {
            Issue.record("a profile the user wrote is never joined")
            return
        }
    }

    /// A shared profile whose secrets would change for one folder: that
    /// folder leaves it; the others keep theirs.
    @Test func aFolderWhoseSecretsChangeLeavesASharedProfile() {
        let shared = RuntimeResourceProfile(
            id: "box-opencode", projects: ["/Users/me/qa-1", Self.project], agents: ["opencode"],
            secrets: ["ANTHROPIC_API_KEY"], managedBy: RuntimeResourceProfile.managedByRV)
        let wiring = BoxAgentProfileWiring.plan(
            agent: "opencode", wall: .linux, project: Self.project, policy: RuntimeResourcePolicy(profiles: [shared]),
            held: ["ANTHROPIC_API_KEY", "RV_GIT_GITHUB"])
        guard case .leave("box-opencode", Self.project, .create(let made)) = wiring else {
            Issue.record("expected leave then create, got \(wiring)")
            return
        }
        #expect(made.projects == [Self.project])
        #expect(made.secrets == ["ANTHROPIC_API_KEY", "RV_GIT_GITHUB"])
        #expect(made.id == "box-opencode-2")
    }

    /// A full file makes room only from rv-made profiles: gone folders are
    /// forgotten and same-agent, same-secret profiles merge. The user's
    /// profiles and the default stay as they are.
    @Test func aFullFileMergesRvMadeProfilesAndForgetsGoneFolders() {
        func made(_ id: String, _ project: String, secrets: [String] = ["ANTHROPIC_API_KEY"]) -> RuntimeResourceProfile {
            RuntimeResourceProfile(
                id: id, projects: [project], agents: ["opencode"], secrets: secrets,
                managedBy: RuntimeResourceProfile.managedByRV)
        }
        let users = RuntimeResourceProfile(id: "mine", projects: ["/gone/mine"], agents: ["opencode"])
        let policy = RuntimeResourcePolicy(
            profiles: [made("a", "/qa/1"), users, made("b", "/qa/2"), made("c", "/gone/3"),
                       made("d", "/qa/4", secrets: ["OPENAI_API_KEY"]), made("e", "/qa/5")],
            defaultProfile: "e")
        let compacted = BoxAgentProfileWiring.compacted(policy, exists: { $0.hasPrefix("/gone") == false })
        #expect(compacted.profiles.map(\.id) == ["a", "mine", "d", "e"])
        #expect(compacted.profiles[0].projects == ["/qa/1", "/qa/2"])
        #expect(compacted.profiles[1] == users)
        #expect(compacted.profiles[3].projects == ["/qa/5"])
        #expect((try? RuntimeResourcePolicyStore.decode(RuntimeResourcePolicyFile.encode(compacted)).get()) != nil)
    }

    /// Through the real file: 32 rv-made profiles, one per test folder; a
    /// new folder still gets its profile, and a file nothing frees says so.
    @Test func applyMakesRoomInAFullFileOrSaysTooManyProfiles() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("rv-wiring-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: directory) }
        let full = RuntimeResourcePolicy(profiles: (1...32).map { index in
            RuntimeResourceProfile(
                id: "box-opencode-\(index)", projects: ["/qa/\(index)"], agents: ["opencode"],
                secrets: ["KEY_\(index % 2)"], managedBy: RuntimeResourceProfile.managedByRV)
        })
        guard case .success = RuntimeResourcePolicyFile.write(full, configDirectory: directory) else {
            Issue.record("could not write the fixture")
            return
        }
        let wiring = BoxAgentProfileWiring.plan(
            agent: "opencode", wall: .linux, project: Self.project, policy: full, held: ["OTHER_KEY"])
        guard case .success = wiring.apply(configDirectory: directory, exists: { _ in true }) else {
            Issue.record("a full file of rv's own profiles must make room")
            return
        }
        let after = try RuntimeResourcePolicyStore.load(from: directory).get()
        #expect(after.profiles.count == 3)
        #expect(after.profiles.contains { $0.projects == [Self.project] && $0.secrets == ["OTHER_KEY"] })

        let users = RuntimeResourcePolicy(profiles: (1...32).map { index in
            RuntimeResourceProfile(id: "mine-\(index)", projects: ["/mine/\(index)"])
        })
        guard case .success = RuntimeResourcePolicyFile.write(users, configDirectory: directory) else {
            Issue.record("could not write the fixture")
            return
        }
        guard case .failure(let failure) = wiring.apply(configDirectory: directory, exists: { _ in true }) else {
            Issue.record("nothing to free: the launch must say so")
            return
        }
        #expect(failure.message.contains("too many box profiles"))
    }

    @Test func nothingHeldOrAnAmbiguousChoiceChangesNothing() {
        #expect(BoxAgentProfileWiring.plan(
            agent: "claude", wall: .cage, project: Self.project, policy: RuntimeResourcePolicy(), held: []) == .none)
        let one = RuntimeResourceProfile(id: "a", projects: [Self.project], agents: ["claude"])
        let two = RuntimeResourceProfile(id: "b", projects: [Self.project], agents: ["claude"])
        #expect(BoxAgentProfileWiring.plan(
            agent: "claude", wall: .cage, project: Self.project, policy: RuntimeResourcePolicy(profiles: [one, two]),
            held: ["CLAUDE_CODE_OAUTH_TOKEN"]) == .none)
        // The id never collides with a profile the user has.
        let taken = RuntimeResourceProfile(id: "box-claude", projects: ["/elsewhere"])
        guard case .create(let made) = BoxAgentProfileWiring.plan(
            agent: "claude", wall: .cage, project: Self.project, policy: RuntimeResourcePolicy(profiles: [taken]),
            held: ["CLAUDE_CODE_OAUTH_TOKEN"])
        else {
            Issue.record("expected a new profile")
            return
        }
        #expect(made.id == "box-claude-2")
    }
}

@Suite("Git in the box comes from the GitHub login")
struct BoxGitSecretTests {
    @Test func theGitSecretSharesTheLoginsItemAndPushesUnderTheEdgeRules() throws {
        let configuration = try SecretsConfiguration.decode(Data("""
            {"version":1,"secrets":[
              {"name":"GITHUB_TOKEN","source":{"keychain":{"service":"rv.secrets","account":"GITHUB_TOKEN"}},
               "delivery":{"gateway":{"upstream":"https://api.github.com","baseURLEnv":"GITHUB_API_URL"}}}
            ]}
            """.utf8)).get()
        let git = try #require(BoxGitSecret.missing(configuration))
        #expect(git.name == BoxGitAccess.secretName)
        #expect(git.source == .keychain(service: "rv.secrets", account: "GITHUB_TOKEN"))
        guard case .gateway(let binding) = git.delivery else {
            Issue.record("expected gateway delivery")
            return
        }
        #expect(binding.upstream.absoluteString == "https://github.com")
        #expect(binding.allow == [.preset(.githubPush)])
        // A box lease narrows it to one repository.
        let remote = try #require(GitHubRemote(remoteURL: "https://github.com/acme/app.git"))
        let pinned = try #require(BoxAgentLaunchPlan.narrowing(remote: remote)[BoxGitAccess.secretName])
        #expect(binding.narrowed(to: pinned)?.upstream == pinned)
        // Defined once; nothing without a login in rv's key store.
        var defined = configuration
        defined.secrets.append(git)
        #expect(BoxGitSecret.missing(defined) == nil)
        #expect(BoxGitSecret.missing(SecretsConfiguration()) == nil)
    }

    @Test func ensureWritesTheDefinitionOnce() throws {
        let fixture = try SecretsCLIFixture()
        defer { fixture.tearDown() }
        let environment = fixture.environment()
        _ = try LoginRun.connect(
            provider: "github", value: Data("ghp_0123456789abcdefghijklmnopqrstuvwxyzAB".utf8), origin: "pasted",
            environment: environment).get()
        let ensured = try BoxGitSecret.ensure(environment: environment).get()
        #expect(ensured.secret(named: BoxGitAccess.secretName) != nil)
        // gh in boxes gets its key from the same login, once.
        let gh = try #require(ensured.secret(named: BoxGitHubAPI.secretName))
        #expect(gh.source == ensured.secret(named: "GITHUB_TOKEN")?.source)
        #expect(BoxGitSecret.missingGitHubAPI(ensured) == nil)
        let reloaded = try SecretsRun.configuration(environment).get()
        #expect(reloaded.secret(named: BoxGitAccess.secretName) == ensured.secret(named: BoxGitAccess.secretName))
        #expect(try BoxGitSecret.ensure(environment: environment).get() == reloaded)
    }
}

extension BoxGitSecretTests {
    @Test func loggingOutOfGitHubTakesGitInBoxesWithIt() throws {
        let fixture = try SecretsCLIFixture()
        defer { fixture.tearDown() }
        let environment = fixture.environment()
        _ = try LoginRun.connect(
            provider: "github", value: Data("ghp_0123456789abcdefghijklmnopqrstuvwxyzAB".utf8), origin: "pasted",
            environment: environment).get()
        _ = try BoxGitSecret.ensure(environment: environment).get()
        _ = try LoginRun.logout(provider: "github", environment: environment).get()
        let after = try SecretsRun.configuration(environment).get()
        #expect(after.secret(named: "GITHUB_TOKEN") == nil)
        #expect(after.secret(named: BoxGitAccess.secretName) == nil)
        #expect(after.secret(named: BoxGitHubAPI.secretName) == nil)
    }
}

extension BoxAgentProfileWiringTests {
    /// rv takes out only the logins and git it put in, and only from a
    /// profile it marked as its own; whatever the user added stays.
    @Test func aProfileRVMadeKeepsWhatTheUserAdded() {
        let made = RuntimeResourceProfile(
            id: "box-claude", projects: [Self.project], agents: ["claude"],
            secrets: ["CLAUDE_CODE_OAUTH_TOKEN", "RV_GIT_GITHUB", "MY_NPM_TOKEN", "GEMINI_API_KEY"],
            managedBy: RuntimeResourceProfile.managedByRV)
        let policy = RuntimeResourcePolicy(profiles: [made])
        // Git left (no GitHub remote now), and the Claude token an earlier
        // rv kept is never held now: both go, nothing else.
        guard case .replace(let updated) = BoxAgentProfileWiring.plan(
            agent: "claude", wall: .cage, project: Self.project, policy: policy, held: [])
        else {
            Issue.record("expected the profile rv made to be updated")
            return
        }
        #expect(updated.secrets == ["MY_NPM_TOKEN", "GEMINI_API_KEY"])
        #expect(updated.managedBy == RuntimeResourceProfile.managedByRV)
        // Nothing to change: none.
        var current = made
        current.secrets = ["MY_NPM_TOKEN"]
        #expect(BoxAgentProfileWiring.plan(
            agent: "claude", wall: .cage, project: Self.project, policy: RuntimeResourcePolicy(profiles: [current]),
            held: []) == .none)
    }

    /// A `box-` name is not rv's mark: the user's own profile so named is
    /// only ever added to.
    @Test func aBoxNamedProfileTheUserWroteIsOnlyAddedTo() {
        let mine = RuntimeResourceProfile(
            id: "box-claude", projects: [Self.project], agents: ["claude"], secrets: ["CLAUDE_CODE_OAUTH_TOKEN"])
        #expect(BoxAgentProfileWiring.madeByRV(mine) == false)
        #expect(BoxAgentProfileWiring.plan(
            agent: "claude", wall: .cage, project: Self.project, policy: RuntimeResourcePolicy(profiles: [mine]),
            held: []) == .none)
        #expect(BoxAgentProfileWiring.plan(
            agent: "claude", wall: .cage, project: Self.project, policy: RuntimeResourcePolicy(profiles: [mine]),
            held: ["CLAUDE_CODE_OAUTH_TOKEN", "RV_GIT_GITHUB"]) == .attach(profileID: "box-claude", secrets: ["RV_GIT_GITHUB"]))
    }

    @Test func theMarkSurvivesTheFile() throws {
        let made = RuntimeResourceProfile(
            id: "box-claude", projects: [Self.project], agents: ["claude"], secrets: ["X"],
            managedBy: RuntimeResourceProfile.managedByRV)
        let data = try JSONEncoder().encode(RuntimeResourcePolicy(profiles: [made]))
        let decoded = try RuntimeResourcePolicyStore.decode(data).get()
        #expect(decoded.profiles == [made])
    }
}

extension BoxGitSecretTests {
    /// An earlier rv's clone-only definition is replaced so push works;
    /// one the user changed is left alone.
    @Test func ensureMovesTheEarlierCloneOnlyDefinitionToPush() throws {
        let fixture = try SecretsCLIFixture()
        defer { fixture.tearDown() }
        let environment = fixture.environment()
        _ = try LoginRun.connect(
            provider: "github", value: Data("ghp_0123456789abcdefghijklmnopqrstuvwxyzAB".utf8), origin: "pasted",
            environment: environment).get()
        var configuration = try SecretsRun.configuration(environment).get()
        let login = try #require(configuration.secret(named: "GITHUB_TOKEN"))
        var earlier = try #require(BoxGitAccess.definition(sharing: login))
        guard case .gateway(var binding) = earlier.delivery else {
            Issue.record("expected gateway delivery")
            return
        }
        binding.allow = [.preset(.githubClone)]
        earlier.delivery = .gateway(binding)
        configuration.secrets.append(earlier)
        configuration = try SecretsConfiguration.decode(configuration.encoded()).get()
        _ = configuration.write(configDirectory: environment.configDirectory)
        #expect(BoxGitSecret.missing(configuration) != nil)

        let ensured = try BoxGitSecret.ensure(environment: environment).get()
        guard case .gateway(let moved)? = ensured.secret(named: BoxGitAccess.secretName)?.delivery else {
            Issue.record("expected the git secret")
            return
        }
        #expect(moved.allow == [.preset(.githubPush)])
        #expect(ensured.secrets.filter { $0.name == BoxGitAccess.secretName }.count == 1)
        #expect(BoxGitSecret.missing(ensured) == nil)

        // A definition the user narrowed by hand is theirs.
        var mine = ensured
        let index = try #require(mine.secrets.firstIndex { $0.name == BoxGitAccess.secretName })
        guard case .gateway(var custom) = mine.secrets[index].delivery else { return }
        custom.allow = [.preset(.githubClone)]
        custom.upstream = URL(string: "https://github.com/acme")!
        mine.secrets[index].delivery = .gateway(custom)
        #expect(BoxGitSecret.missing(mine) == nil)
    }
}

@Suite("rv claude sets rv up on first run")
struct AgentFirstSetupTests {
    @Test("only a person at a terminal on a machine rvd was never set up on")
    func onlyWhenNeverSetUpAndAPersonIsThere() {
        #expect(AgentFirstSetup.shouldRun(serviceFileExists: false, gate: .open))
        #expect(AgentFirstSetup.shouldRun(serviceFileExists: true, gate: .open) == false)
        for gate: KeysGate in [.noTerminal, .automation, .agent(.claude)] {
            #expect(AgentFirstSetup.shouldRun(serviceFileExists: false, gate: gate) == false)
        }
        #expect(AgentFirstSetup.line == "◆ First run: setting rv up on this machine")
    }
}
