import Foundation
import Testing
@testable import RVIsolation

@Suite("Box MCP bridge")
struct BoxMCPBridgeTests {
    private let bridge = BoxMCPBridge.Endpoint(port: 41_234, token: String(repeating: "ab", count: 16), servers: ["wax"])

    @Test("a connection must name the token and a bridged server")
    func acceptedServer() {
        let token = bridge.token
        #expect(BoxMCPBridge.acceptedServer("rv-mcp \(token) wax", token: token, servers: ["wax"]) == "wax")
        #expect(BoxMCPBridge.acceptedServer("rv-mcp \(token.dropLast())0 wax", token: token, servers: ["wax"]) == nil)
        #expect(BoxMCPBridge.acceptedServer("rv-mcp \(token) other", token: token, servers: ["wax"]) == nil)
        #expect(BoxMCPBridge.acceptedServer("rv-mcp \(token) wax extra", token: token, servers: ["wax"]) == nil)
        #expect(BoxMCPBridge.acceptedServer("rv-mcp  wax", token: "", servers: ["wax"]) == nil)
        #expect(BoxMCPBridge.acceptedServer("mcp \(token) wax", token: token, servers: ["wax"]) == nil)
    }

    @Test("only Mac-only servers that rv's gateway lists are bridged")
    func bridgeable() throws {
        let home = FileManager.default.temporaryDirectory.appendingPathComponent("rv-bridge-\(UUID().uuidString)").path
        defer { try? FileManager.default.removeItem(atPath: home) }
        try FileManager.default.createDirectory(atPath: "\(home)/.config/rv", withIntermediateDirectories: true)
        let claude = #"""
            {"mcpServers": {
              "wax": {"command": "/Users/me/.local/bin/wax-mcp"},
              "notes": {"command": "osascript", "args": ["notes.js"]},
              "fetch": {"command": "npx", "args": ["-y", "fetch-mcp"]},
              "bad name": {"command": "/Users/me/bin/x"}
            }}
            """#
        let gateway = #"{"version": 1, "servers": [{"name": "wax", "command": "/Users/me/.local/bin/wax-mcp"}, {"name": "fetch", "command": "npx"}]}"#
        try claude.write(toFile: "\(home)/.claude.json", atomically: true, encoding: .utf8)
        try gateway.write(toFile: "\(home)/.config/rv/mcp.json", atomically: true, encoding: .utf8)
        #expect(BoxMCPBridge.bridgeable(hostHome: home) == ["wax"])
        try FileManager.default.removeItem(atPath: "\(home)/.config/rv/mcp.json")
        #expect(BoxMCPBridge.bridgeable(hostHome: home).isEmpty)
    }

    /// An `rv` entry rv picked up before 22 Dec 2026 is still in
    /// mcp.json on some Macs: bridged, it would start rv's gateway inside
    /// rv's gateway without end.
    @Test("rv's own gateway in mcp.json is never bridged into a box")
    func neverBridgesRvItself() throws {
        let home = FileManager.default.temporaryDirectory.appendingPathComponent("rv-bridge-\(UUID().uuidString)").path
        defer { try? FileManager.default.removeItem(atPath: home) }
        try FileManager.default.createDirectory(atPath: "\(home)/.config/rv", withIntermediateDirectories: true)
        let gateway = #"{"version": 1, "servers": [{"name": "rv", "command": "/Users/me/.local/bin/rv", "args": ["mcp", "serve"]}, {"name": "wax", "command": "/Users/me/.local/bin/wax-mcp"}]}"#
        try gateway.write(toFile: "\(home)/.config/rv/mcp.json", atomically: true, encoding: .utf8)
        for agent in [BoxAgentLogin.claude, .codex, .pi, .opencode] {
            #expect(BoxMCPBridge.bridgeable(hostHome: home, agent: agent) == ["wax"], "\(agent)")
        }
    }

    @Test("a server that is off for everyone is not in a new box")
    func offForEveryoneStaysOut() throws {
        let home = FileManager.default.temporaryDirectory.appendingPathComponent("rv-bridge-\(UUID().uuidString)").path
        defer { try? FileManager.default.removeItem(atPath: home) }
        try FileManager.default.createDirectory(atPath: "\(home)/.config/rv", withIntermediateDirectories: true)
        let gateway = #"{"version": 1, "servers": [{"name": "notes", "command": "/Users/me/bin/notes"}, {"name": "wax", "command": "/Users/me/bin/wax"}]}"#
        try gateway.write(toFile: "\(home)/.config/rv/mcp.json", atomically: true, encoding: .utf8)
        try #"{"everyone": ["notes"], "apps": {"codex": ["wax"]}}"#.write(
            toFile: "\(home)/.config/rv/mcp-off.json", atomically: true, encoding: .utf8)
        #expect(BoxMCPBridge.bridgeable(hostHome: home) == ["wax"])
    }

    /// Chris, 19 Dec 2026 ("All of them, desktop too"): a server rv's
    /// gateway lists reaches every boxed agent, also when it came from
    /// another app; only one the agent's box runs itself stays its own.
    @Test("rv's servers from other apps reach every agent's box")
    func serversFromOtherAppsReachEveryAgent() throws {
        let home = FileManager.default.temporaryDirectory.appendingPathComponent("rv-bridge-\(UUID().uuidString)").path
        defer { try? FileManager.default.removeItem(atPath: home) }
        for folder in [".config/rv", ".codex", ".pi/agent", ".config/opencode"] {
            try FileManager.default.createDirectory(atPath: "\(home)/\(folder)", withIntermediateDirectories: true)
        }
        let gateway = #"{"version": 1, "servers": [{"name": "desktop", "command": "/Applications/X.app/mcp"}, {"name": "fetch", "command": "npx"}, {"name": "wax", "command": "/Users/me/.local/bin/wax-mcp"}]}"#
        try gateway.write(toFile: "\(home)/.config/rv/mcp.json", atomically: true, encoding: .utf8)
        // Nothing configured for any agent: every listed server is bridged.
        for agent in [BoxAgentLogin.claude, .codex, .pi, .opencode, .agy] {
            #expect(BoxMCPBridge.bridgeable(hostHome: home, agent: agent) == ["desktop", "fetch", "wax"], "\(agent)")
        }
        // Codex runs fetch itself (npx is in the image) and wax only on the Mac.
        try """
            [mcp_servers.fetch]
            command = "npx"
            args = ["-y", "fetch-mcp"]

            [mcp_servers.wax]
            command = "/Users/me/.local/bin/wax-mcp"
            """.write(toFile: "\(home)/.codex/config.toml", atomically: true, encoding: .utf8)
        #expect(BoxMCPBridge.bridgeable(hostHome: home, agent: .codex) == ["desktop", "wax"])
        try #"{"mcpServers": {"fetch": {"command": "npx", "args": ["fetch-mcp"]}}}"#
            .write(toFile: "\(home)/.pi/agent/mcp.json", atomically: true, encoding: .utf8)
        #expect(BoxMCPBridge.bridgeable(hostHome: home, agent: .pi) == ["desktop", "wax"])
        try #"{"mcp": {"servers": {"fetch": {"type": "local", "command": ["npx", "fetch-mcp"]}}}}"#
            .write(toFile: "\(home)/.config/opencode/opencode.json", atomically: true, encoding: .utf8)
        #expect(BoxMCPBridge.bridgeable(hostHome: home, agent: .opencode) == ["desktop", "wax"])
        // Off in boxes this time (an untrusted mcp.json): none of them is bridged.
        try #"["desktop"]"#.write(toFile: "\(home)/.config/rv/\(BoxMCPBridge.offFileName)", atomically: true, encoding: .utf8)
        #expect(BoxMCPBridge.bridgeable(hostHome: home, agent: .opencode) == ["wax"])
        try #"["desktop", "fetch", "wax"]"#.write(toFile: "\(home)/.config/rv/\(BoxMCPBridge.offFileName)", atomically: true, encoding: .utf8)
        #expect(BoxMCPBridge.bridgeable(hostHome: home, agent: .claude).isEmpty)
    }

    @Test("Claude in the box gets its staged config's path in front of its own words")
    func claudeCommand() throws {
        let token = String(repeating: "c", count: 32)
        let path = try #require(BoxClaudeMCPConfig.guestPath(token: token))
        // The launch's own stage, so a joining agent (its own home) finds it too.
        #expect(path == "/run/rv/home-stage/\(token)/owned/.rv/claude-mcp.json")
        #expect(BoxClaudeMCPConfig.guestPath(token: "../x") == nil)
        let claude = IsolatedCommand(executable: "/usr/local/bin/claude", arguments: ["--dangerously-skip-permissions", "fix it"])!
        let bridged = BoxMCPBridge.command(claude, configPath: path)
        #expect(bridged.executable == claude.executable)
        #expect(bridged.arguments == ["--mcp-config", path] + claude.arguments)
        // Never the servers or the bridge token: argv is in the Mac's process list.
        #expect(bridged.arguments.contains { $0.contains(bridge.token) } == false)

        let viaEnv = IsolatedCommand(executable: "/usr/bin/env", arguments: ["claude", "--resume"])!
        #expect(BoxMCPBridge.command(viaEnv, configPath: path).arguments.prefix(2) == ["claude", "--mcp-config"])
        let bare = IsolatedCommand(executable: "/usr/local/bin/claude", arguments: [])!
        #expect(BoxMCPBridge.command(bare, configPath: path).arguments == ["--mcp-config", path])
    }

    /// The box's `.claude.json` is seeded once, so a server Chris adds on
    /// the Mac later only reaches Claude through the staged config, which
    /// is written every launch from the staged (filtered, scanned) copy.
    @Test("Claude gets the Mac's servers fresh each launch, filtered like the seed")
    func claudeGetsTheMacsServersEveryLaunch() throws {
        let claudeJSON = #"""
            {"oauthAccount": {"x": 1}, "mcpServers": {
              "context7": {"command": "npx", "args": ["-y", "@upstash/context7-mcp", "--api-key", "ctx7sk-abc"]},
              "wax": {"command": "/Users/me/.local/bin/wax-mcp"},
              "docs": {"type": "http", "url": "https://mcp.example.com/mcp"}
            }}
            """#
        let source = BoxHomeSource(
            readFile: { $0 == ".claude.json" ? Data(claudeJSON.utf8) : nil }, listTree: { _ in [] })
        let home = BoxHomeStaging.plan(agent: .claude, source: source, identity: (nil, nil))

        let alone = try #require(BoxClaudeMCPConfig.file(over: home, bridge: nil))
        #expect(alone.path == BoxClaudeMCPConfig.path)
        #expect(alone.rvOwned)
        let text = String(decoding: alone.contents, as: UTF8.self)
        let servers = try #require(
            (JSONSerialization.jsonObject(with: alone.contents) as? [String: Any])?["mcpServers"] as? [String: Any])
        #expect(Set(servers.keys) == ["context7", "docs"])
        #expect(text.contains("ctx7sk") == false)
        #expect(text.contains("oauthAccount") == false)

        let both = try #require(BoxClaudeMCPConfig.file(over: home, bridge: bridge))
        let merged = try #require(
            (JSONSerialization.jsonObject(with: both.contents) as? [String: Any])?["mcpServers"] as? [String: Any])
        #expect(Set(merged.keys) == ["context7", "docs", "wax"])
        #expect((merged["wax"] as? [String: Any])?["command"] as? String == "python3")

        // No servers at all: still a file, so the path Claude is given exists.
        let empty = try #require(BoxClaudeMCPConfig.file(over: BoxHomeStagingPlan(), bridge: nil))
        #expect(String(decoding: empty.contents, as: UTF8.self) == #"{"mcpServers":{}}"#)
    }

    @Test("other agents, housekeeping words and nothing staged stay unchanged")
    func unchanged() throws {
        let path = try #require(BoxClaudeMCPConfig.guestPath(token: String(repeating: "c", count: 32)))
        let claude = IsolatedCommand(executable: "/usr/local/bin/claude", arguments: ["--dangerously-skip-permissions"])!
        #expect(BoxMCPBridge.command(claude, configPath: nil) == claude)
        let housekeeping = IsolatedCommand(executable: "/usr/local/bin/claude", arguments: ["mcp", "list"])!
        #expect(BoxMCPBridge.command(housekeeping, configPath: path) == housekeeping)
        // A prompt first: the config goes after the words (`rv claude "fix it"`).
        let prompt = IsolatedCommand(executable: "/usr/local/bin/claude", arguments: ["fix it", "--model", "opus"])!
        #expect(BoxMCPBridge.command(prompt, configPath: path).arguments == ["fix it", "--model", "opus", "--mcp-config", path])
        let ended = IsolatedCommand(executable: "/usr/local/bin/claude", arguments: ["fix it", "--", "-x"])!
        #expect(BoxMCPBridge.command(ended, configPath: path) == ended)
        let codex = IsolatedCommand(executable: "/usr/local/bin/codex", arguments: ["--yolo"])!
        #expect(BoxMCPBridge.command(codex, configPath: path) == codex)
    }

    @Test("a brief shortage does not end the bridge; a dead socket does")
    func acceptFailures() {
        #expect(BoxMCPBridge.acceptPause(after: EINTR) == 0)
        #expect(BoxMCPBridge.acceptPause(after: ECONNABORTED) == 0)
        for code in [EMFILE, ENFILE, ENOBUFS, ENOMEM] {
            #expect((BoxMCPBridge.acceptPause(after: code) ?? 0) > 0, "\(code)")
        }
        for code in [EBADF, EINVAL, ENOTSOCK] { #expect(BoxMCPBridge.acceptPause(after: code) == nil, "\(code)") }
    }

    @Test("the guest client is valid Python")
    func clientScriptCompiles() throws {
        let python = ["/usr/bin/python3", "/usr/local/bin/python3"].first { FileManager.default.isExecutableFile(atPath: $0) }
        guard let python else { try Test.cancel("no python3 here") }
        let process = Process()
        process.executableURL = URL(fileURLWithPath: python)
        process.arguments = ["-c", "import ast, sys; ast.parse(sys.argv[1])", BoxMCPBridge.clientScript]
        try process.run()
        process.waitUntilExit()
        #expect(process.terminationStatus == 0)
    }
}
