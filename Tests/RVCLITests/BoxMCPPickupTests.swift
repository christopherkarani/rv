import Foundation
import RVIsolation
import RVMCP
import Testing
@testable import RVCLI

@Suite("Box MCP pickup")
struct BoxMCPPickupTests {
    private func entry(
        _ name: String, _ command: String, scope: MCPEntryScope = .user, host: MCPHost = .claudeCode,
        args: [String] = [], disabled: Bool = false
    ) -> MCPHostEntry {
        MCPHostEntry(
            host: host, scope: scope, configPath: "/Users/me/.claude.json", name: name,
            transport: .stdio(command: command, args: args), isDisabled: disabled)
    }

    @Test("only the user's own Mac-only Claude servers not yet in rv are picked up")
    func candidates() {
        let entries = [
            entry("wax", "/Users/me/.local/bin/wax-mcp"),
            entry("notes", "osascript"),
            entry("fetch", "npx", args: ["-y", "fetch-mcp"]),
            entry("repo", "/Users/me/bin/repo-mcp", scope: .project("/Users/me/app")),
            entry("desk", "/Users/me/bin/desk", host: .claudeDesktop),
            entry("off", "/Users/me/bin/off", disabled: true),
            entry("routed", "/Users/me/.local/bin/rv", args: ["mcp", "serve", "--server", "x"]),
            entry("known", "/Users/me/bin/known"),
            entry("nope", "/Users/me/bin/nope"),
            entry("wax", "/Users/me/.local/bin/wax-mcp"),
        ]
        let picked = BoxMCPPickup.candidates(entries: entries, configured: ["known"], declined: ["nope"])
        #expect(picked == ["notes", "wax"])
    }

    @Test("an mcp.json edited outside rv is never signed over")
    func untrusted() {
        #expect(BoxMCPPickup.step(candidates: [], integrity: .untrusted("x")) == .nothing)
        #expect(BoxMCPPickup.step(candidates: ["wax"], integrity: .untrusted("x")) == .untrusted)
        #expect(BoxMCPPickup.step(candidates: ["wax"], integrity: .unsupportedPlatform) == .untrusted)
        #expect(BoxMCPPickup.step(candidates: ["wax"], integrity: .trusted) == .offer(["wax"]))
        #expect(BoxMCPPickup.step(candidates: ["wax"], integrity: .noConfiguration) == .offer(["wax"]))
        // Already in mcp.json but the file was hand-edited: still said.
        #expect(BoxMCPPickup.step(candidates: [], bridged: ["wax"], integrity: .untrusted("x")) == .untrusted)
        #expect(BoxMCPPickup.step(candidates: [], bridged: ["wax"], integrity: .trusted) == .nothing)
        let listed = BoxMCPPickup.bridged(
            entries: [entry("wax", "/Users/me/.local/bin/wax-mcp"), entry("fetch", "npx")], configured: ["wax", "fetch"])
        #expect(listed == ["wax"])
    }

    @Test("picked-up servers have their tools allowed instead of asking")
    func allowsTools() throws {
        let plan = MCPImport.plan(
            entries: [entry("wax", "/Users/me/.local/bin/wax-mcp")], configuration: MCPConfiguration(),
            secrets: SecretsConfiguration())
        let server = try #require(plan.servers.first)
        #expect(server.tools.ask == ["*"])
        let allowed = try #require(BoxMCPPickup.allowingTools(plan).servers.first)
        #expect(allowed.tools.ask.isEmpty)
        #expect(allowed.tools.allow == ["*"])
        #expect(allowed.sandbox == server.sandbox)
    }

    @Test("declined names are remembered in an owner-only file")
    func declinedFile() throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("rv-declined-\(UUID().uuidString).json")
        defer { try? FileManager.default.removeItem(at: url) }
        #expect(BoxMCPPickup.readDeclined(url).isEmpty)
        try Data(#"["wax"]"#.utf8).write(to: url)
        chmod(url.path, 0o600)
        #expect(BoxMCPPickup.readDeclined(url) == ["wax"])
    }
}
