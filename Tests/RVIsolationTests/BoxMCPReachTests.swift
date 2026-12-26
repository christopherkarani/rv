import Foundation
import Testing
@testable import RVIsolation

/// Chris's Codex servers in the box, 19 Dec 2026: npx servers had no proxy,
/// Mac-only ones went in as they were, a key on a split `args` line stayed.
@Suite("Box MCP reach")
struct BoxMCPReachTests {
    @Test func serversTheBoxCannotStartAreMacOnly() {
        #expect(BoxMCPReach.macOnly(command: "node", arguments: ["/Users/me/AgentifyDesktop/mcp-server.mjs"]))
        #expect(BoxMCPReach.macOnly(command: "open-computer-use", arguments: ["mcp"]))
        #expect(BoxMCPReach.macOnly(command: "uvx", arguments: ["mcp-server-time"]))
        #expect(BoxMCPReach.macOnly(command: "/opt/homebrew/bin/mcp-remote", arguments: ["https://huggingface.co/mcp"]))
        #expect(BoxMCPReach.macOnly(command: "node", arguments: ["--config=/Users/me/x.json"]))
        #expect(BoxMCPReach.macOnly(command: "npx", arguments: ["-y", "@upstash/context7-mcp"]) == false)
        // Their entry is for the Mac's browser; the box writes its own.
        #expect(BoxMCPReach.macOnly(command: "npx", arguments: ["@playwright/mcp@latest"]))
        #expect(BoxMCPReach.macOnly(command: "npx", arguments: ["-y", "chrome-devtools-mcp@latest"]))
        #expect(BoxMCPReach.macOnly(command: "npx", arguments: ["-y", "@playwright/mcp-helper"]) == false)
        #expect(BoxMCPReach.macOnly(command: "python3", arguments: ["-m", "server"]) == false)
        #expect(BoxMCPReach.macOnly(command: "/usr/local/bin/node", arguments: ["server.js"]) == false)
    }

    static let chrisCodex = """
        model = "gpt-5"

        [mcp_servers.context7]
        command = "npx"
        args = [
          "-y",
          "@upstash/context7-mcp", # the docs server
          "--api-key",
          "ctx7sk-0123456789abcdef",
        ]

        [mcp_servers.sequential-thinking]
        command = "npx"
        args = ["-y", "@modelcontextprotocol/server-sequential-thinking"]
        startup_timeout_sec = 20

        [mcp_servers.agentify-desktop]
        command = "node"
        args = ["/Users/chriskarani/AgentifyDesktop/mcp-server.mjs"]

        [mcp_servers.open-computer-use]
        command = "open-computer-use"
        args = ["mcp"]

        [mcp_servers.wax]
        url = "http://127.0.0.1:3000/mcp"

        [mcp_servers.revenuecat]
        url = "https://mcp.revenuecat.ai/mcp"
        """

    @Test func theBoxCopyHasNoKeyNoMacServersAndTheProxyForEachNpxServer() throws {
        let (data, masked) = try #require(BoxHomeStaging.apply(.codexConfig, to: Data(Self.chrisCodex.utf8)))
        let text = String(decoding: data, as: UTF8.self)
        #expect(text.contains("ctx7sk") == false)
        #expect(text.contains("\"--api-key\", \"rv-masked\""))
        #expect(masked >= 4)
        for gone in ["agentify-desktop", "open-computer-use", "[mcp_servers.wax]"] {
            #expect(text.contains(gone) == false, "\(gone)")
        }
        #expect(text.contains("[mcp_servers.revenuecat]"))
        let shapes = CodexMCPTables.shapes(text)
        #expect(Set(shapes.keys) == ["context7", "sequential-thinking", "revenuecat"])
        #expect(shapes["context7"]?.arguments.prefix(2) == ["-y", "@upstash/context7-mcp"])

        let tables = text.components(separatedBy: "[mcp_servers.")
        let context7 = try #require(tables.first { $0.hasPrefix("context7]") })
        #expect(context7.contains("env_vars = [\"HTTPS_PROXY\""))
        #expect(context7.contains("startup_timeout_sec = 60"))
        let thinking = try #require(tables.first { $0.hasPrefix("sequential-thinking]") })
        #expect(thinking.contains("startup_timeout_sec = 20"))
        #expect(thinking.contains("startup_timeout_sec = 60") == false)
        #expect(thinking.contains("env_vars"))
        let revenuecat = try #require(tables.first { $0.hasPrefix("revenuecat]") })
        #expect(revenuecat.contains("env_vars") == false)
        #expect(text.hasPrefix("model = \"gpt-5\""))
    }

    @Test func aServerThatAlreadyForwardsVariablesKeepsItsList() {
        let text = "[mcp_servers.x]\ncommand = \"npx\"\nenv_vars = [\"MY_TOKEN\"]\n"
        let out = CodexMCPTables.reachingTheBoxProxy(text)
        #expect(out.components(separatedBy: "env_vars").count == 2)
        #expect(out.contains("startup_timeout_sec = 60"))
    }

    @Test func macOnlyNamesTheCodexServersTheBridgeCanCarry() {
        #expect(CodexMCPTables.macOnly(Self.chrisCodex) == ["agentify-desktop", "open-computer-use", "wax"])
    }
}
