import Foundation
import Testing
@testable import RVIsolation
@testable import RVSecrets

/// `rv opencode` as a box agent: OpenCode 2 with every model key rv
/// holds as a stand-in, rv's plugin in box mode, MCP through the bridge.
@Suite("Box OpenCode")
struct BoxOpenCodeTests {
    static func placeholder(_ fill: Character) -> String { "rvph_" + String(repeating: fill, count: 32) }

    static let lease: [String: String] = [
        "ANTHROPIC_API_KEY": "sk-ant-" + placeholder("a"),
        "ANTHROPIC_BASE_URL": "http://127.0.0.1:4400/s/ANTHROPIC_API_KEY",
        "OPENAI_API_KEY": "sk-" + placeholder("b"),
        "OPENAI_BASE_URL": "http://127.0.0.1:4400/s/OPENAI_API_KEY",
        "GEMINI_API_KEY": placeholder("c"),
        "GOOGLE_GEMINI_BASE_URL": "http://127.0.0.1:4400/s/GEMINI_API_KEY",
    ]

    static let bridge = BoxMCPBridge.Endpoint(port: 41_234, token: String(repeating: "ab", count: 16), servers: ["wax"])

    static let userConfig = """
        // the user's own global config (JSONC)
        {
          "$schema": "https://opencode.ai/config.json",
          "model": "anthropic/claude-sonnet-5-5",
          "plugins": ["-rv", "opencode-example-plugin", "/Users/ada/.config/opencode/plugins/rv-guard-tui-ask"],
          "providers": {
            "anthropic": {"settings": {"apiKey": "sk-ant-real", "headerTimeout": 600000}},
            "openai": {"settings": {"baseURL": "https://proxy.example/v1"}, "models": {"coding": {"modelID": "gpt-6.1-sol"}}},
          },
          "mcp": {"servers": {
            "wax": {"type": "local", "command": ["/Users/ada/.local/bin/wax-mcp"]},
            "fetch": {"type": "local", "command": ["npx", "-y", "fetch-mcp"], "environment": {"FETCH_TOKEN": "abc", "HOME_DIR": "/x"}},
          }},
        }
        """

    static func plan(
        lease: [String: String] = lease, files: [String: String] = [BoxOpenCodeHome.configJSONCPath: userConfig],
        bridge: BoxMCPBridge.Endpoint? = nil, linuxVM: Bool = false
    ) -> BoxAgentLaunchPlan {
        let login = BoxAgentHeldLogin.leased(.opencode, lease: lease, codexAccount: nil)
        var input = BoxAgentLaunchPlanTests.input(.opencode, login: login, lease: lease)
        input.mcpBridge = bridge
        input.wall = linuxVM ? "linux" : "cage"
        return BoxAgentLaunchPlan.plan(input, source: BoxAgentLaunchPlanTests.source(files))
    }

    // MARK: Agent, recipe, mode

    /// Chris, 19 Dec 2026: boxed OpenCode drew its default theme, a dark
    /// background inside Kaku's window padding. The box takes the Mac's.
    @Test func boxedOpenCodeTakesTheMacsThemeAndNothingElse() throws {
        func theme(_ files: [String: String]) throws -> [String: String] {
            let plan = BoxAgentLaunchPlan.plan(
                BoxAgentLaunchPlanTests.input(.opencode, login: nil, lease: [:]), source: BoxAgentLaunchPlanTests.source(files))
            let file = try #require(plan.home.file(BoxOpenCodeTheme.cliPath))
            #expect(file.rvOwned)
            let object = try #require(JSONSerialization.jsonObject(with: file.contents) as? [String: Any])
            #expect(Set(object.keys) == ["theme"])
            return try #require(object["theme"] as? [String: String])
        }
        // OpenCode 1 on the Mac (Chris's): kv.json's theme.
        #expect(try theme([BoxOpenCodeTheme.legacyStatePath: #"{"theme": "lucent-orng", "other": 1}"#]) == ["name": "lucent-orng"])
        // OpenCode 2's cli.json wins, mode kept, its other keys left out.
        #expect(try theme([
            BoxOpenCodeTheme.cliPath: #"{"theme": {"name": "tokyonight", "mode": "dark"}, "keybinds": {"x": "y"}}"#,
            BoxOpenCodeTheme.legacyStatePath: #"{"theme": "lucent-orng"}"#,
        ]) == ["name": "tokyonight", "mode": "dark"])
        // Nothing on the Mac, or a name that is not one: the terminal's colours.
        #expect(try theme([:]) == ["name": "system"])
        #expect(try theme([BoxOpenCodeTheme.legacyStatePath: #"{"theme": "../../x"}"#]) == ["name": "system"])
    }

    /// Build 11: with Chris's `claude-agent/opus` config the box started on
    /// OpenCode's free model, since Claude Agent shows only once connected.
    /// With the shared box Claude login, rv's config names it.
    @Test func claudeAgentIsNamedWhenTheSharedClaudeLoginExists() throws {
        let user = #"""
            {"model": "claude-agent/opus", "agent": {"plan": {"model": "claude-agent/claude-fable-5-2[1m]#high"},
             "explore": {"model": "opencode/free"}}, "providers": {"opencode": {}}}
            """#
        func config(claudeAgent: Bool, _ text: String = user) throws -> [String: Any] {
            var input = BoxAgentLaunchPlanTests.input(.opencode, login: nil, lease: [:])
            input.claudeAgent = claudeAgent
            let plan = BoxAgentLaunchPlan.plan(input, source: BoxAgentLaunchPlanTests.source([BoxOpenCodeHome.configPath: text]))
            let file = try #require(plan.home.file(BoxOpenCodeHome.configPath))
            return try #require(JSONSerialization.jsonObject(with: file.contents) as? [String: Any])
        }
        let on = try config(claudeAgent: true)
        let providers = try #require(on["providers"] as? [String: Any])
        #expect(providers["opencode"] != nil)
        let models = try #require((providers["claude-agent"] as? [String: Any])?["models"] as? [String: Any])
        #expect(Set(models.keys) == ["haiku", "opus", "sonnet", "claude-fable-5-2[1m]"])
        #expect(on["model"] as? String == "claude-agent/opus")
        // No shared login: nothing named, so no model that would only fail.
        #expect((try config(claudeAgent: false)["providers"] as? [String: Any])?["claude-agent"] == nil)
        // The user's own entry stays as they wrote it.
        let own = try config(claudeAgent: true, #"{"providers": {"claude-agent": {"models": {"opus": {"name": "Mine"}}}}}"#)
        let kept = try #require(((own["providers"] as? [String: Any])?["claude-agent"] as? [String: Any])?["models"] as? [String: Any])
        #expect(Set(kept.keys) == ["opus"])
    }

    @Test func opencodeIsABoxAgent() throws {
        #expect(BoxAgentLogin(agentName: "opencode") == .opencode)
        #expect(BoxAgentLogin(agentName: "open-code") == .opencode)
        #expect(BoxAgentLaunchStaging.agent(executable: "/usr/local/bin/opencode", arguments: []) == .opencode)
        #expect(BoxAgentLaunchStaging.agent(executable: "/usr/bin/env", arguments: ["opencode", "run"]) == .opencode)
        let recipe = BoxAgentLogin.opencode.recipe
        #expect(recipe.holdsLogin)
        #expect(recipe.signIn == .apiKey(importFrom: ["ANTHROPIC_API_KEY", "OPENAI_API_KEY"]))
        // No one login of its own: `rv login` lists none, the keys are the others'.
        #expect(recipe.gatewayBinding(catalog: try ProviderCatalog.shipped.get()) == nil)
        #expect(recipe.acceptedValue("sk-ant-" + String(repeating: "k", count: 40)) != nil)
        #expect(recipe.acceptedValue("AIza" + String(repeating: "k", count: 35)) == nil)
        #expect(BoxHomeStaging.isNever(".local/share/opencode/auth.json"))
        #expect(BoxHomeStaging.isNever(".config/opencode/plugins/rv-guard.js"))
    }

    @Test func opencodeStartsWithAutoUnlessTheUserChoseAMode() {
        #expect(BoxAgentMode.arguments(.opencode, user: []) == ["--auto"])
        #expect(BoxAgentMode.arguments(.opencode, user: ["-c"]) == ["--auto", "-c"])
        // `run` takes the flag as its own.
        #expect(BoxAgentMode.arguments(.opencode, user: ["run", "fix it"]) == ["run", "--auto", "fix it"])
        #expect(BoxAgentMode.arguments(.opencode, user: ["--yolo"]) == ["--yolo"])
        #expect(BoxAgentMode.arguments(.opencode, user: ["run", "--auto", "x"]) == ["run", "--auto", "x"])
        #expect(BoxAgentMode.arguments(.opencode, user: ["--dangerously-skip-permissions"]) == ["--dangerously-skip-permissions"])
        #expect(BoxAgentMode.arguments(.opencode, user: ["mcp", "list"]) == ["mcp", "list"])
        #expect(BoxAgentMode.arguments(.opencode, user: ["mini"]) == ["mini"])
        #expect(BoxAgentMode.arguments(.opencode, user: ["--version"]) == ["--version"])
    }

    @Test func theImageBakesOpenCode2() throws {
        let agent = try #require(BoxAgentImage.current.agents.first { $0.command == "opencode" })
        #expect(agent.source == "npm:@opencode/cli")
        #expect(agent.version == "2.6.6")
    }

    // MARK: Keys

    @Test func keyRoutesMatchTheProviderCatalog() throws {
        let catalog = try ProviderCatalog.shipped.get()
        for key in OpenCodeProviderKey.all {
            let found = try #require(catalog.credential(for: key.secretName), "\(key.secretName)")
            #expect(found.credential.baseURLEnv == key.baseURLVariable, "\(key.secretName)")
        }
    }

    @Test func everyGatewayKeyRvHoldsIsHeldOnePerProvider() throws {
        func gateway(_ name: String, _ upstream: String, _ variable: String) -> String {
            #"{"name":"\#(name)","source":{"keychain":{"service":"rv.secrets","account":"\#(name)"}},"delivery":{"gateway":{"upstream":"\#(upstream)","baseURLEnv":"\#(variable)"}}}"#
        }
        let configuration = try SecretsConfiguration.decode(Data("""
            {"version":1,"secrets":[
              \(gateway("OPENAI_API_KEY", "https://api.openai.com/v1", "OPENAI_BASE_URL")),
              \(gateway("GEMINI_API_KEY", "https://generativelanguage.googleapis.com", "GOOGLE_GEMINI_BASE_URL")),
              \(gateway("ANTHROPIC_API_KEY", "https://api.anthropic.com", "ANTHROPIC_BASE_URL")),
              {"name":"GROQ_API_KEY","source":{"keychain":{"service":"rv.secrets","account":"GROQ_API_KEY"}},
               "delivery":{"environment":{}}}
            ]}
            """.utf8)).get()
        let held = try #require(BoxAgentHeldLogin.held(.opencode, configuration: configuration, codexAccount: nil))
        guard case .openCodeKeys(let keys, _) = held else { Issue.record("not OpenCode's keys"); return }
        // An environment-delivered key would be a real value in the box.
        #expect(keys.map(\.secretName) == ["ANTHROPIC_API_KEY", "OPENAI_API_KEY", "GEMINI_API_KEY"])
        #expect(BoxAgentLaunchPlan.leaseNames(login: held, remote: nil, configuration: configuration)
            == ["ANTHROPIC_API_KEY", "OPENAI_API_KEY", "GEMINI_API_KEY"])
        // Gemini's two names share one base-URL variable: the first held wins.
        #expect(OpenCodeProviderKey.chosen { $0 == "GOOGLE_API_KEY" || $0 == "GEMINI_API_KEY" }.map(\.secretName)
            == ["GEMINI_API_KEY"])
        #expect(OpenCodeProviderKey.chosen { $0 == "GOOGLE_API_KEY" }.map(\.providerID) == ["google"])
        let empty = try SecretsConfiguration.decode(Data(#"{"version":1,"secrets":[]}"#.utf8)).get()
        #expect(BoxAgentHeldLogin.held(.opencode, configuration: empty, codexAccount: nil) == nil)
    }

    // MARK: Home staging

    @Test func opencodeJSONRoutesEveryLeasedKeyThroughTheGateway() throws {
        let plan = Self.plan()
        let file = try #require(plan.home.file(BoxOpenCodeHome.configPath))
        #expect(file.rvOwned)
        let config = try #require(BoxAgentLaunchPlanTests.json(file))
        let providers = try #require(config["providers"] as? [String: Any])
        func settings(_ id: String) -> [String: Any]? { (providers[id] as? [String: Any])?["settings"] as? [String: Any] }
        #expect(settings("anthropic")?["baseURL"] as? String == "http://127.0.0.1:4400/s/ANTHROPIC_API_KEY/v1")
        #expect(settings("anthropic")?["apiKey"] as? String == Self.lease["ANTHROPIC_API_KEY"])
        #expect(settings("anthropic")?["headerTimeout"] as? Int == 600000)
        #expect(settings("openai")?["baseURL"] as? String == "http://127.0.0.1:4400/s/OPENAI_API_KEY")
        #expect(settings("google")?["baseURL"] as? String == "http://127.0.0.1:4400/s/GEMINI_API_KEY/v1beta")
        #expect(settings("google")?["apiKey"] as? String == Self.lease["GEMINI_API_KEY"])
        // The user's other provider settings stay.
        #expect(((providers["openai"] as? [String: Any])?["models"] as? [String: Any])?["coding"] != nil)
        #expect(config["model"] as? String == "anthropic/claude-sonnet-5-5")
        // rv's plugin on, the removal and Mac paths gone, the user's package kept.
        #expect(config["plugins"] as? [String] == ["opencode-example-plugin", "./plugins/rv"])
        #expect(config["update"] as? String == "disable")
        // Mac-only servers come back through the plugin; the rest stay, keys masked.
        let servers = try #require((config["mcp"] as? [String: Any])?["servers"] as? [String: Any])
        #expect(servers["wax"] == nil)
        let fetch = try #require(servers["fetch"] as? [String: Any])
        #expect((fetch["environment"] as? [String: Any])?["FETCH_TOKEN"] == nil)
        #expect((fetch["environment"] as? [String: Any])?["HOME_DIR"] as? String == "/x")
        // One global config: the JSONC copy was merged in, not left beside it.
        #expect(plan.home.file(BoxOpenCodeHome.configJSONCPath) == nil)
        // Never the user's real key.
        #expect(String(decoding: file.contents, as: UTF8.self).contains("sk-ant-real") == false)
        #expect(plan.notes.isEmpty)
    }

    @Test func thePluginIsStagedForBoxModeWithAnRvPathThatNeverExists() throws {
        let plan = Self.plan()
        let plugin = String(decoding: try #require(plan.home.file(BoxOpenCodeHome.pluginPath)).contents, as: UTF8.self)
        #expect(plugin.contains("const RV_BINARY = \"/proc/rv-box/no-rv-binary\";"))
        #expect(plugin.contains("__RV_BINARY__") == false)
        #expect(plugin.contains("rv-context.json"))
        #expect(FileManager.default.fileExists(atPath: BoxOpenCodeHome.absentRVBinary) == false)
        let package = try #require(BoxAgentLaunchPlanTests.json(plan.home.file(BoxOpenCodeHome.pluginPackagePath)))
        #expect(package["type"] as? String == "module")
        #expect(package["name"] == nil)
        #expect(try #require(plan.home.file(BoxOpenCodeHome.pluginPath)).rvOwned)
    }

    /// The TUI part beside it: OpenCode's `tui` entry of the directory
    /// (no package.json `exports`, so `tui.js` at its root).
    @Test func theTuiPartIsStagedBesideThePlugin() throws {
        let plan = Self.plan()
        let tui = try #require(plan.home.file(BoxOpenCodeHome.pluginTuiPath))
        #expect(BoxOpenCodeHome.pluginTuiPath == ".config/opencode/plugins/rv/tui.js")
        let text = String(decoding: tui.contents, as: UTF8.self)
        #expect(text.contains("export default { id: \"rv\", setup };"))
        #expect(text.contains("\"sidebar.content\""))
        #expect(tui.rvOwned)
    }

    @Test func theContextSaysBoxModeWithHooksKeysAndStandIns() throws {
        let cage = try #require(BoxAgentLaunchPlanTests.json(Self.plan().home.file(BoxOpenCodeHome.contextPath)))
        #expect(cage["mode"] as? String == "box")
        #expect(cage["wall"] as? String == "cage")
        #expect(cage["turnHook"] as? String == BoxTurnVerb.hookCommand)
        #expect(cage["startHook"] as? String == BoxTurnVerb.startHookCommand)
        #expect(cage["keys"] as? [String] == ["ANTHROPIC_API_KEY", "OPENAI_API_KEY", "GEMINI_API_KEY"])
        #expect(cage["receipts"] == nil)
        #expect((cage["mcp"] as? [String: Any])?.isEmpty == true)
        let vm = try #require(BoxAgentLaunchPlanTests.json(
            Self.plan(bridge: Self.bridge, linuxVM: true).home.file(BoxOpenCodeHome.contextPath)))
        #expect(vm["wall"] as? String == "linux")
        #expect(vm["receipts"] as? String == "/rv/project/.rv-runs")
        let wax = try #require((vm["mcp"] as? [String: Any])?["wax"] as? [String: Any])
        #expect(wax["type"] as? String == "local")
        let command = try #require(wax["command"] as? [String])
        #expect(command.first == "python3")
        #expect(command.suffix(3) == ["41234", Self.bridge.token, "wax"])
        // Nothing secret-shaped in any file rv writes for the box.
        for file in Self.plan(bridge: Self.bridge, linuxVM: true).home.files {
            #expect(String(decoding: file.contents, as: UTF8.self).contains("sk-ant-real") == false, "\(file.path)")
        }
    }

    /// Chris, 19 Dec 2026 ("Yes, lend it"): boxed OpenCode gets Codex's
    /// ChatGPT models through the sign-in rv holds for `rv codex`. The box
    /// gets the lease's placeholder and route only, in the plugin's context;
    /// OpenAI's API key stays out (both would be OpenCode's `openai`).
    @Test func rvsChatGPTSignInIsLentToOpenCodeAsAStandIn() throws {
        func gateway(_ name: String, _ upstream: String, _ variable: String) -> String {
            #"{"name":"\#(name)","source":{"keychain":{"service":"rv.secrets","account":"\#(name)"}},"delivery":{"gateway":{"upstream":"\#(upstream)","baseURLEnv":"\#(variable)"}}}"#
        }
        let configuration = try SecretsConfiguration.decode(Data("""
            {"version":1,"secrets":[
              \(gateway("OPENAI_API_KEY", "https://api.openai.com/v1", "OPENAI_BASE_URL")),
              \(gateway("ANTHROPIC_API_KEY", "https://api.anthropic.com", "ANTHROPIC_BASE_URL")),
              \(gateway(CodexChatGPTLogin.secretName, "https://chatgpt.com/backend-api/codex", CodexChatGPTLogin.baseURLEnv))
            ]}
            """.utf8)).get()
        let account = try #require(CodexChatGPTLogin.Account(accountID: "acct-1", planType: "plus"))
        let held = try #require(BoxAgentHeldLogin.held(.opencode, configuration: configuration, codexAccount: account))
        #expect(held == .openCodeKeys(OpenCodeProviderKey.all.filter { $0.secretName == "ANTHROPIC_API_KEY" }, chatGPT: account))
        #expect(BoxAgentLaunchPlan.leaseNames(login: held, remote: nil, configuration: configuration)
            == ["ANTHROPIC_API_KEY", CodexChatGPTLogin.secretName])
        // No account file: OpenAI's key as before.
        let unlent = try #require(BoxAgentHeldLogin.held(.opencode, configuration: configuration, codexAccount: nil))
        #expect(unlent.secretNames == ["ANTHROPIC_API_KEY", "OPENAI_API_KEY"])
        // The sign-in alone is enough to start.
        let onlyChatGPT = try SecretsConfiguration.decode(Data("""
            {"version":1,"secrets":[\(gateway(CodexChatGPTLogin.secretName, "https://chatgpt.com/backend-api/codex", CodexChatGPTLogin.baseURLEnv))]}
            """.utf8)).get()
        #expect(BoxAgentHeldLogin.held(.opencode, configuration: onlyChatGPT, codexAccount: account)?.secretNames
            == [CodexChatGPTLogin.secretName])

        var lease = Self.lease
        lease[CodexChatGPTLogin.secretName] = Self.placeholder("d")
        lease[CodexChatGPTLogin.baseURLEnv] = "http://127.0.0.1:4400/s/RV_CODEX_ACCESS_TOKEN"
        let login = BoxAgentHeldLogin.leased(.opencode, lease: lease, codexAccount: account)
        var input = BoxAgentLaunchPlanTests.input(.opencode, login: login, lease: lease)
        input.wall = "linux"
        let plan = BoxAgentLaunchPlan.plan(
            input, source: BoxAgentLaunchPlanTests.source([BoxOpenCodeHome.configJSONCPath: Self.userConfig]))
        #expect(plan.notes.isEmpty)
        let context = try #require(BoxAgentLaunchPlanTests.json(plan.home.file(BoxOpenCodeHome.contextPath)))
        let chatGPT = try #require(context["chatgpt"] as? [String: Any])
        #expect(chatGPT["accountID"] as? String == "acct-1")
        #expect(chatGPT["token"] as? String == Self.placeholder("d"))
        #expect(chatGPT["baseURL"] as? String == "http://127.0.0.1:4400/s/RV_CODEX_ACCESS_TOKEN")
        #expect(context["keys"] as? [String] == ["ANTHROPIC_API_KEY", "GEMINI_API_KEY"])
        let config = try #require(BoxAgentLaunchPlanTests.json(plan.home.file(BoxOpenCodeHome.configPath)))
        let openAI = try #require((config["providers"] as? [String: Any])?["openai"] as? [String: Any])
        let settings = try #require(openAI["settings"] as? [String: Any])
        // Plain HTTP, which the plugin routes; no URL or key of the user's around the gateway.
        #expect(settings["transport"] as? String == "http")
        #expect(settings["baseURL"] == nil && settings["apiKey"] == nil)
        #expect((openAI["models"] as? [String: Any])?["coding"] != nil)
        for file in plan.home.files {
            #expect(String(decoding: file.contents, as: UTF8.self).contains(Self.placeholder("b")) == false, "\(file.path)")
        }

        // A route that is not the sign-in's own: no lend, and a note.
        lease[CodexChatGPTLogin.baseURLEnv] = "http://127.0.0.1:4400/s/OPENAI_API_KEY"
        var bad = BoxAgentLaunchPlanTests.input(.opencode, login: login, lease: lease)
        bad.wall = "linux"
        let refused = BoxAgentLaunchPlan.plan(bad, source: BoxAgentLaunchPlanTests.source([:]))
        #expect(try #require(BoxAgentLaunchPlanTests.json(refused.home.file(BoxOpenCodeHome.contextPath)))["chatgpt"] == nil)
        #expect(refused.notes == ["RV_CODEX_ACCESS_TOKEN is not in this box's profile; OpenCode starts without ChatGPT"])
    }

    @Test func aKeyWhoseRouteIsNotItsOwnIsLeftOutWithANote() throws {
        var lease = Self.lease
        lease["GOOGLE_GEMINI_BASE_URL"] = "http://127.0.0.1:4400/s/GOOGLE_API_KEY"
        let plan = Self.plan(lease: lease)
        let config = try #require(BoxAgentLaunchPlanTests.json(plan.home.file(BoxOpenCodeHome.configPath)))
        #expect((config["providers"] as? [String: Any])?["google"] == nil)
        #expect(plan.notes == ["GEMINI_API_KEY is not in this box's profile; OpenCode starts without it"])
        // A real value under a key's name is never taken as its placeholder.
        lease = Self.lease
        lease["OPENAI_API_KEY"] = "sk-real-" + String(repeating: "x", count: 40)
        let real = Self.plan(lease: lease)
        #expect(String(decoding: try #require(real.home.file(BoxOpenCodeHome.configPath)).contents, as: UTF8.self)
            .contains("sk-real-") == false)
    }

    @Test func noKeyStillStagesThePluginAndSaysHowToAddOne() throws {
        let plan = Self.plan(lease: [:], files: [:])
        #expect(plan.notes == ["rv holds no API key OpenCode can use; add one: rv auth anthropic login, "
            + "or rv auth codex login for an OpenAI key"])
        let config = try #require(BoxAgentLaunchPlanTests.json(plan.home.file(BoxOpenCodeHome.configPath)))
        #expect(config["plugins"] as? [String] == ["./plugins/rv"])
        #expect(config["providers"] == nil)
        #expect(plan.home.file(BoxOpenCodeHome.pluginPath) != nil)
        #expect(plan.home.file(".gitconfig") != nil)
    }

    @Test func aUserConfigThatDoesNotParseIsLeftOut() {
        let plan = Self.plan(files: [BoxOpenCodeHome.configPath: "{ not json"])
        #expect(plan.home.leftOut.contains { $0.path == BoxOpenCodeHome.configPath })
    }

    @Test func v1ShapesAreReadToo() throws {
        let v1 = #"""
            {"plugin": ["-*", "foo"], "provider": {"openai": {"options": {"baseURL": "https://elsewhere/v1"}}},
             "mcp": {"wax": {"type": "local", "command": ["/Users/ada/bin/wax"]}, "web": {"type": "remote", "url": "https://x"}}}
            """#
        let plan = Self.plan(files: [BoxOpenCodeHome.configPath: v1])
        let config = try #require(BoxAgentLaunchPlanTests.json(plan.home.file(BoxOpenCodeHome.configPath)))
        #expect(config["plugin"] as? [String] == ["foo"])
        let legacy = (config["provider"] as? [String: Any])?["openai"] as? [String: Any]
        #expect((legacy?["options"] as? [String: Any])?["baseURL"] == nil)
        let mcp = try #require(config["mcp"] as? [String: Any])
        #expect(mcp["wax"] == nil)
        #expect(mcp["web"] != nil)
        #expect(BoxOpenCodeHome.servers(BoxOpenCodeHome.parseObject(Data(v1.utf8))).macOnly == ["wax"])
    }

    /// The Codex Context7 leak, OpenCode's shape: a key in a server's
    /// command or URL, or nested in provider headers, never reaches the box.
    @Test func keysInsideServerCommandsURLsAndNestedHeadersAreMasked() throws {
        let config = #"""
            {
              "provider": {"gw": {"options": {"baseURL": "https://gw.example/v1",
                "headers": {"Authorization": "Bearer opaque-gw-1", "Helicone-Auth": "opaque-gw-2", "X-Org": "acme"}},
                "models": {"m": {"options": {"headers": {"X-Auth": "opaque-gw-3"}}}}}},
              "mcp": {"servers": {
                "context7": {"type": "local", "command": ["npx", "-y", "@upstash/context7-mcp", "--api-key", "ctx7sk-real-1"]},
                "kept": {"type": "local", "command": ["npx", "-y", "srv", "--token", "{env:SRV_TOKEN}"]},
                "untyped": {"command": ["npx", "srv2", "--api-key=ctx7sk-real-2"]},
                "web": {"type": "remote", "url": "https://mcp.example/mcp?token=ctx7sk-real-3&team=a",
                  "oauth": {"clientId": "id-1", "clientSecret": "ctx7sk-real-4"}}
              }}
            }
            """#
        let (data, masked) = try #require(BoxOpenCodeHome.filtered(Data(config.utf8)))
        let text = String(decoding: data, as: UTF8.self)
        for secret in ["ctx7sk-real", "opaque-gw"] { #expect(text.contains(secret) == false, "\(secret)") }
        #expect(masked == 7)
        let object = try #require(BoxOpenCodeHome.parseObject(data))
        let servers = try #require((object["mcp"] as? [String: Any])?["servers"] as? [String: Any])
        #expect((servers["context7"] as? [String: Any])?["command"] as? [String]
            == ["npx", "-y", "@upstash/context7-mcp", "--api-key", BoxHomeSecretMask.masked])
        #expect((servers["kept"] as? [String: Any])?["command"] as? [String] == ["npx", "-y", "srv", "--token", "{env:SRV_TOKEN}"])
        #expect((servers["web"] as? [String: Any])?["url"] as? String == "https://mcp.example/mcp?token=rv-masked&team=a")
        #expect(((servers["web"] as? [String: Any])?["oauth"] as? [String: Any])?["clientId"] as? String == "id-1")
        let gw = try #require((object["provider"] as? [String: Any])?["gw"] as? [String: Any])
        let headers = try #require((gw["options"] as? [String: Any])?["headers"] as? [String: Any])
        #expect(headers.keys.sorted() == ["X-Org"])
    }

    /// OpenCode merges `opencode.json` and `opencode.jsonc` deeply: a server
    /// in one file stays when the other lists its own.
    @Test func bothGlobalConfigsKeepTheirServers() throws {
        let json = #"{"mcp": {"servers": {"a": {"type": "remote", "url": "https://a"}}}, "model": "x"}"#
        let jsonc = #"{"mcp": {"servers": {"b": {"type": "remote", "url": "https://b"}}}, "model": "y"}"#
        let plan = Self.plan(files: [BoxOpenCodeHome.configPath: json, BoxOpenCodeHome.configJSONCPath: jsonc])
        let config = try #require(BoxAgentLaunchPlanTests.json(plan.home.file(BoxOpenCodeHome.configPath)))
        let servers = try #require((config["mcp"] as? [String: Any])?["servers"] as? [String: Any])
        #expect(servers.keys.sorted() == ["a", "b"])
        #expect(config["model"] as? String == "y")
    }

    @Test func aProjectThatTurnsRvOffIsSeen() {
        #expect(BoxOpenCodeHome.disablesRV(Data("{\n  // off here\n  \"plugins\": [\"-rv\",],\n}".utf8)))
        #expect(BoxOpenCodeHome.disablesRV(Data(#"{"plugin": ["-*"]}"#.utf8)))
        #expect(BoxOpenCodeHome.disablesRV(Data(#"{"plugins": ["-opencode.provider.openai-context-caps"]}"#.utf8)) == false)
        #expect(BoxOpenCodeHome.disablesRV(Data("not json".utf8)) == false)
    }

    @Test func opencodeTurnHooksAndStandInsLiveOnlyInTheContext() {
        let home = BoxHomeStagingPlan()
        #expect(BoxTurnHooks.files(.opencode, over: home).isEmpty)
        #expect(BoxMCPStandIns.files(.opencode, over: home, bridge: Self.bridge).isEmpty)
    }
}
