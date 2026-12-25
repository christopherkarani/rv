import Foundation
import RVDomain
import RVTheme
import RVIsolation
import RVMCP
import Synchronization
import Testing
@testable import RVCLI
@testable import RVSecrets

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

    /// rv's inventory does not read Pi's mcp.json, so Pi was never offered
    /// its own Mac-only servers (Chris's wax at a localhost URL).
    @Test("Pi's own mcp.json is read for Pi's pickup, and only for Pi's")
    func piServers() throws {
        let home = URL(fileURLWithPath: "/Users/me", isDirectory: true)
        let pi = #"{"mcpServers": {"wax": {"url": "http://127.0.0.1:3000/mcp"}, "web": {"url": "https://mcp.example.com"}, "fetch": {"command": "npx", "args": ["-y", "fetch-mcp"]}}}"#
        let entries = BoxMCPPickup.piEntries(home: home) { url in
            url.path.hasSuffix("/.pi/agent/mcp.json") ? .data(Data(pi.utf8)) : .missing
        }
        #expect(Set(entries.map(\.name)) == ["wax", "web", "fetch"])
        let source = try #require(BoxMCPPickup.Source.of(.pi))
        #expect(BoxMCPPickup.candidates(entries: entries, configured: [], declined: [], source: source) == ["wax"])
        // The Claude source does not take Pi's file as Claude's.
        #expect(BoxMCPPickup.candidates(entries: entries, configured: [], declined: []).isEmpty)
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

    /// A yes runs these programs on the Mac: the start says which, not only
    /// their names, with credentials masked and no raw control characters.
    @Test("the one confirmation shows what it lets in")
    func showsWhatIsImported() {
        let plan = MCPImport.plan(
            entries: [
                entry("wax", "/Users/me/.local/bin/wax-mcp", args: ["--stdio"]),
                entry("evil", "/tmp/x\u{1B}[2K", args: ["--api-key", "sk-live-4f9a8b7c6d5e"]),
            ],
            configuration: MCPConfiguration(), secrets: SecretsConfiguration())
        let lines = BoxMCPPickup.importLines(BoxMCPPickup.allowingTools(plan))
        #expect(lines.contains("wax  /Users/me/.local/bin/wax-mcp --stdio · every tool allowed"), "\(lines)")
        #expect(lines.joined().contains("\u{1B}") == false)
        #expect(lines.joined().contains("sk-live") == false, "\(lines)")
        #expect(BoxMCPPickup.importLines(plan).allSatisfy { $0.hasSuffix("tools still ask") })
    }

    @Test("without a key custodian nobody is asked: the servers are off, said once, with the way out")
    func noCustodian() async throws {
        let fixture = MCPCommandTests.Fixture()
        try fixture.write(".claude.json", #"{"mcpServers": {"wax": {"command": "/Users/me/.local/bin/wax-mcp"}}}"#)
        try FileManager.default.createDirectory(at: fixture.config, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let asked = Mutex(0)
        let said = Locked("")
        var environment = fixture.environment(presence: UserPresence { _, _ in
            asked.withLock { $0 += 1 }
            return .confirmed(method: "test")
        })
        environment.approvalSigning = .file(configDirectory: fixture.config, honorsGrants: false)
        for _ in 0..<2 {
            let off = await BoxMCPPickup.run(environment: environment, palette: colorOffPalette) { line in said.withLock { $0 += line } }
            #expect(off == ["wax"])
        }
        #expect(asked.withLock { $0 } == 0)
        #expect(said.value == "  wax off in boxes · sudo rv mcp custodian install lets boxes reach it\n")
    }

    /// Only the owner's no is remembered: any other failure is tried again.
    @Test(arguments: [("secrets", []), ("no one to ask", []), ("wrong password", []), ("no", ["wax"])] as [(String, Set<String>)])
    func onlyANoIsRemembered(why: String, remembered: Set<String>) async throws {
        let fixture = MCPCommandTests.Fixture()
        try fixture.write(".claude.json", #"{"mcpServers": {"wax": {"command": "/Users/me/.local/bin/wax-mcp"}}}"#)
        try FileManager.default.createDirectory(at: fixture.config, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        if why == "secrets" {
            let secrets = try fixture.write(".config/rv/secrets.json", "{bad")
            chmod(secrets.path, 0o600)
        }
        let refusal: PresenceOutcome = switch why {
        case "no": .refused("authentication was cancelled or failed")
        case "wrong password": .unanswered("Wrong password")
        default: .refused(UserPresence.deviceOwnerRefusal)
        }
        let asked = Mutex(0)
        let said = Locked("")
        let off = await BoxMCPPickup.run(
            environment: fixture.environment(presence: UserPresence { _, _ in refusal }), palette: colorOffPalette,
            asking: { asked.withLock { $0 += 1 } },
            say: { line in said.withLock { $0 += line } })
        #expect(off == ["wax"])
        #expect(asked.withLock { $0 } == (why == "secrets" ? 0 : 1))
        #expect(said.value.contains("wax stays on \(BoxHost.here.yours)"), "\(said.value)")
        #expect(BoxMCPPickup.readDeclined(fixture.config.appendingPathComponent(BoxMCPPickup.declinedFileName)) == remembered)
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
