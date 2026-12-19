import Foundation
import Testing
@testable import RVIsolation

/// Codex and Antigravity at Claude's polish: Mac-only MCP servers through
/// rv's bridge, and the first-start prompts answered in the box.
@Suite("Box agent parity")
struct BoxAgentParityTests {
    static let bridge = BoxMCPBridge.Endpoint(port: 41_234, token: String(repeating: "ab", count: 16), servers: ["wax"])

    static let codexConfig = """
        model = "gpt-5"

        [mcp_servers.wax]
        command = "/Users/me/.local/bin/wax-mcp"
        args = [
          "--stdio",
        ]

        [mcp_servers.wax.env]
        WAX_HOME = "/Users/me/wax"

        [mcp_servers."notes"]
        command = 'osascript'

        [mcp_servers.fetch]
        command = "npx"
        args = ["-y", "fetch-mcp"]
        """

    @Test func codexTablesThatRunAMacProgramAreFound() {
        #expect(CodexMCPTables.macOnly(Self.codexConfig) == ["wax", "notes"])
        #expect(CodexMCPTables.server(header: "[mcp_servers.wax.env]")! == ("wax", false))
        #expect(CodexMCPTables.server(header: "[mcp_servers.\"a.b\"]")! == ("a.b", true))
        #expect(CodexMCPTables.server(header: "[[mcp_servers.x]]") == nil)
        #expect(CodexMCPTables.server(header: "[model_providers.rv]") == nil)
    }

    @Test func droppingRemovesTheServerAndItsSubTablesOnly() {
        let kept = CodexMCPTables.dropping(["wax", "notes"], from: Self.codexConfig)
        #expect(kept.contains("wax") == false)
        #expect(kept.contains("osascript") == false)
        #expect(kept.contains("[mcp_servers.fetch]"))
        #expect(kept.hasPrefix("model = \"gpt-5\""))
    }

    @Test func codexStandInsAreValidOneLineTOMLStrings() {
        let text = CodexMCPTables.standIns(["wax"], endpoint: Self.bridge)
        #expect(text.contains("[mcp_servers.\"wax\"]\ncommand = \"python3\"\nargs = [\"-c\", \""))
        #expect(text.contains("\"41234\", \"\(Self.bridge.token)\", \"wax\"]"))
        // The client script's newlines are escaped: every line is one TOML line.
        let args = text.split(separator: "\n").first { $0.hasPrefix("args = ") }
        #expect(args?.contains("import os, socket, sys, threading\\n") == true)
        #expect(CodexMCPTables.basicString("a\"b\\c\u{1}") == "\"a\\\"b\\\\c\\u0001\"")
    }

    @Test func codexBoxConfigDropsMacServersAndGetsStandIns() throws {
        var input = BoxAgentLaunchPlanTests.input(.codex, login: nil, lease: [:])
        input.mcpBridge = Self.bridge
        let plan = BoxAgentLaunchPlan.plan(
            input, source: BoxAgentLaunchPlanTests.source([".codex/config.toml": Self.codexConfig]))
        let config = String(decoding: try #require(plan.home.file(".codex/config.toml")).contents, as: UTF8.self)
        #expect(config.contains("wax-mcp") == false)
        #expect(config.contains("osascript") == false)
        #expect(config.contains("[mcp_servers.fetch]"))
        #expect(config.contains("[mcp_servers.\"wax\"]\ncommand = \"python3\""))
        #expect(config.contains("[projects.\"/Users/ada/app\"]\ntrust_level = \"trusted\""))
        #expect(config.contains("[notice]\nhide_full_access_warning = true"))
        #expect(try #require(plan.home.file(".codex/config.toml")).rvOwned)
        // Without a bridge the Mac-only tables are still gone, and nothing stands in.
        let plain = BoxAgentLaunchPlan.plan(
            BoxAgentLaunchPlanTests.input(.codex, login: nil, lease: [:]),
            source: BoxAgentLaunchPlanTests.source([".codex/config.toml": Self.codexConfig]))
        let plainConfig = String(decoding: try #require(plain.home.file(".codex/config.toml")).contents, as: UTF8.self)
        #expect(plainConfig.contains("mcp_servers.\"wax\"") == false)
        #expect(plainConfig.contains("wax-mcp") == false)
    }

    @Test func theFullAccessNoticeKeepsTheUsersNoticeTable() {
        let text = CodexConfigFile.acknowledgingFullAccess("[notice]\nhide_rate_limit_model_nudge = true\nhide_full_access_warning = false\n")
        #expect(text == "[notice]\nhide_full_access_warning = true\nhide_rate_limit_model_nudge = true\n")
        #expect(CodexConfigFile.acknowledgingFullAccess("") == "[notice]\nhide_full_access_warning = true\n")
        #expect(CodexConfigFile.acknowledgingFullAccess("model = \"x\"\n")
            == "model = \"x\"\n\n[notice]\nhide_full_access_warning = true\n")
    }

    /// Build 11: Codex's own "Update now" ran `npm install` in the box,
    /// which failed, and Codex quit. The box turns the check off.
    @Test func codexInTheBoxNeverOffersItsOwnUpdate() throws {
        #expect(CodexConfigFile.withoutUpdateCheck("") == "check_for_update_on_startup = false\n")
        let text = CodexConfigFile.withoutUpdateCheck(
            "model = \"x\"\ncheck_for_update_on_startup = true\n\n[tools]\ncheck_for_update_on_startup = 1\n")
        #expect(text == "check_for_update_on_startup = false\nmodel = \"x\"\n\n[tools]\ncheck_for_update_on_startup = 1\n")
        let plan = BoxAgentLaunchPlan.plan(
            BoxAgentLaunchPlanTests.input(.codex, login: nil, lease: [:]), source: BoxAgentLaunchPlanTests.source([:]))
        let config = String(decoding: try #require(plan.home.file(CodexConfigFile.path)).contents, as: UTF8.self)
        // A top-level key: above every table (on the Mac rv's `notify` line may come first).
        let topLevel = config.range(of: "\n[").map { config[..<$0.lowerBound] } ?? config[...]
        #expect(topLevel.split(separator: "\n").contains("check_for_update_on_startup = false"))
    }

    @Test func agyGetsItsMCPFileWithStandInsAndTheProjectTrusted() throws {
        let mcp = #"""
            {"mcpServers": {
              "wax": {"command": "/Users/me/.local/bin/wax-mcp"},
              "fetch": {"command": "npx", "args": ["-y", "fetch-mcp"], "env": {"FETCH_TOKEN": "abc"}}
            }}
            """#
        var input = BoxAgentLaunchPlanTests.input(.agy, login: nil, lease: [:])
        input.mcpBridge = Self.bridge
        let plan = BoxAgentLaunchPlan.plan(
            input,
            source: BoxAgentLaunchPlanTests.source([
                BoxMCPStandIns.agyConfigPath: mcp,
                ".gemini/antigravity-cli/settings.json": #"{"trustedWorkspaces": ["/Users/ada/other"], "theme": "dark"}"#,
            ]))
        let file = try #require(plan.home.file(BoxMCPStandIns.agyConfigPath))
        #expect(file.rvOwned)
        let servers = try #require(BoxAgentLaunchPlanTests.json(file)?["mcpServers"] as? [String: Any])
        let wax = try #require(servers["wax"] as? [String: Any])
        #expect(wax["command"] as? String == "python3")
        #expect((wax["args"] as? [String])?.suffix(3) == ["41234", Self.bridge.token, "wax"])
        let fetch = try #require(servers["fetch"] as? [String: Any])
        #expect((fetch["env"] as? [String: Any])?["FETCH_TOKEN"] == nil)
        let settings = try #require(BoxAgentLaunchPlanTests.json(plan.home.file(".gemini/antigravity-cli/settings.json")))
        #expect(settings["trustedWorkspaces"] as? [String] == ["/Users/ada/other", "/Users/ada/app"])
        #expect(settings["theme"] as? String == "dark")
    }

    @Test func agyWithoutABridgeStillGetsTheMacListFreshMinusMacOnlyServers() throws {
        let plan = BoxAgentLaunchPlan.plan(
            BoxAgentLaunchPlanTests.input(.agy, login: nil, lease: [:]),
            source: BoxAgentLaunchPlanTests.source([
                BoxMCPStandIns.agyConfigPath: #"{"mcpServers": {"wax": {"command": "/Users/me/.local/bin/wax-mcp"}}}"#,
            ]))
        let servers = try #require(
            BoxAgentLaunchPlanTests.json(plan.home.file(BoxMCPStandIns.agyConfigPath))?["mcpServers"] as? [String: Any])
        #expect(servers.isEmpty)
        // A trust list in a shape rv does not know is left alone.
        let odd = BoxAgentLaunchPlan.plan(
            BoxAgentLaunchPlanTests.input(.agy, login: nil, lease: [:]),
            source: BoxAgentLaunchPlanTests.source([
                ".gemini/antigravity-cli/settings.json": #"{"trustedWorkspaces": {"/x": true}}"#,
            ]))
        let settings = try #require(BoxAgentLaunchPlanTests.json(odd.home.file(".gemini/antigravity-cli/settings.json")))
        #expect(settings["trustedWorkspaces"] as? [String: Bool] == ["/x": true])
    }

    @Test func everyListedServerIsBridgedUnlessTheAgentRunsItInTheBox() throws {
        let home = FileManager.default.temporaryDirectory.appendingPathComponent("rv-parity-\(UUID().uuidString)").path
        defer { try? FileManager.default.removeItem(atPath: home) }
        for folder in [".config/rv", ".codex", ".gemini/config"] {
            try FileManager.default.createDirectory(atPath: "\(home)/\(folder)", withIntermediateDirectories: true)
        }
        try Self.codexConfig.write(toFile: "\(home)/.codex/config.toml", atomically: true, encoding: .utf8)
        try #"{"mcpServers": {"notes": {"command": "osascript"}, "fetch": {"command": "npx"}}}"#
            .write(toFile: "\(home)/.gemini/config/mcp_config.json", atomically: true, encoding: .utf8)
        try #"{"version": 1, "servers": [{"name": "wax"}, {"name": "notes"}, {"name": "fetch"}]}"#
            .write(toFile: "\(home)/.config/rv/mcp.json", atomically: true, encoding: .utf8)
        // Every server rv lists reaches every agent, except one the agent's
        // own config runs in the box (fetch, npx): Chris, 19 Dec 2026.
        #expect(BoxMCPBridge.bridgeable(hostHome: home, agent: .codex) == ["notes", "wax"])
        #expect(BoxMCPBridge.bridgeable(hostHome: home, agent: .agy) == ["notes", "wax"])
        #expect(BoxMCPBridge.bridgeable(hostHome: home, agent: .claude) == ["fetch", "notes", "wax"])
    }
}
