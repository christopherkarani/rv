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

    @Test("Claude in the box gets the stand-ins in front of its own words")
    func claudeCommand() throws {
        let claude = IsolatedCommand(executable: "/usr/local/bin/claude", arguments: ["--dangerously-skip-permissions", "fix it"])!
        let bridged = BoxMCPBridge.command(claude, bridge: bridge)
        #expect(bridged.executable == claude.executable)
        #expect(Array(bridged.arguments.dropFirst(2)) == claude.arguments)
        #expect(bridged.arguments.first == "--mcp-config")
        let config = try #require(
            JSONSerialization.jsonObject(with: Data(bridged.arguments[1].utf8)) as? [String: Any])
        let wax = try #require((config["mcpServers"] as? [String: Any])?["wax"] as? [String: Any])
        #expect(wax["command"] as? String == "python3")
        let args = try #require(wax["args"] as? [String])
        #expect(args.count == 5)
        #expect(Array(args.suffix(3)) == ["41234", bridge.token, "wax"])

        let viaEnv = IsolatedCommand(executable: "/usr/bin/env", arguments: ["claude", "--resume"])!
        #expect(BoxMCPBridge.command(viaEnv, bridge: bridge).arguments.prefix(2) == ["claude", "--mcp-config"])
        let bare = IsolatedCommand(executable: "/usr/local/bin/claude", arguments: [])!
        #expect(BoxMCPBridge.command(bare, bridge: bridge).arguments.count == 2)
    }

    /// The box's `.claude.json` is seeded once, so a server Chris adds on
    /// the Mac later only reaches Claude through the command line.
    @Test("Claude gets the Mac's servers fresh each launch, filtered like the seed")
    func claudeGetsTheMacsServersEveryLaunch() throws {
        let home = FileManager.default.temporaryDirectory.appendingPathComponent("rv-claude-mcp-\(UUID().uuidString)").path
        try FileManager.default.createDirectory(atPath: home, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(atPath: home) }
        let claudeJSON = #"""
            {"oauthAccount": {"x": 1}, "mcpServers": {
              "context7": {"command": "npx", "args": ["-y", "@upstash/context7-mcp", "--api-key", "ctx7sk-abc"]},
              "wax": {"command": "/Users/me/.local/bin/wax-mcp"},
              "docs": {"type": "http", "url": "https://mcp.example.com/mcp"}
            }}
            """#
        try claudeJSON.write(toFile: "\(home)/.claude.json", atomically: true, encoding: .utf8)
        let claude = IsolatedCommand(executable: "/usr/local/bin/claude", arguments: ["--dangerously-skip-permissions"])!

        let alone = BoxMCPBridge.command(claude, bridge: nil, hostHome: home)
        #expect(alone.arguments.first == "--mcp-config")
        let config = try #require(JSONSerialization.jsonObject(with: Data(alone.arguments[1].utf8)) as? [String: Any])
        let servers = try #require(config["mcpServers"] as? [String: Any])
        #expect(Set(servers.keys) == ["context7", "docs"])
        #expect(alone.arguments[1].contains("ctx7sk") == false)
        #expect(alone.arguments[1].contains("oauthAccount") == false)

        let both = BoxMCPBridge.command(claude, bridge: bridge, hostHome: home)
        let merged = try #require(
            (JSONSerialization.jsonObject(with: Data(both.arguments[1].utf8)) as? [String: Any])?["mcpServers"] as? [String: Any])
        #expect(Set(merged.keys) == ["context7", "docs", "wax"])
        #expect((merged["wax"] as? [String: Any])?["command"] as? String == "python3")
    }

    @Test("other agents, housekeeping words and no bridge stay unchanged")
    func unchanged() {
        let claude = IsolatedCommand(executable: "/usr/local/bin/claude", arguments: ["--dangerously-skip-permissions"])!
        #expect(BoxMCPBridge.command(claude, bridge: nil) == claude)
        let empty = BoxMCPBridge.Endpoint(port: 1, token: bridge.token, servers: [])
        #expect(BoxMCPBridge.command(claude, bridge: empty) == claude)
        let housekeeping = IsolatedCommand(executable: "/usr/local/bin/claude", arguments: ["mcp", "list"])!
        #expect(BoxMCPBridge.command(housekeeping, bridge: bridge) == housekeeping)
        // A prompt first: the config goes after the words (`rv claude "fix it"`).
        let prompt = IsolatedCommand(executable: "/usr/local/bin/claude", arguments: ["fix it", "--model", "opus"])!
        #expect(Array(BoxMCPBridge.command(prompt, bridge: bridge).arguments.prefix(4)) == ["fix it", "--model", "opus", "--mcp-config"])
        let ended = IsolatedCommand(executable: "/usr/local/bin/claude", arguments: ["fix it", "--", "-x"])!
        #expect(BoxMCPBridge.command(ended, bridge: bridge) == ended)
        let codex = IsolatedCommand(executable: "/usr/local/bin/codex", arguments: ["--yolo"])!
        #expect(BoxMCPBridge.command(codex, bridge: bridge) == codex)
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
