import Foundation
import RVDomain
import RVIsolation
import RVMCP
import Synchronization
import Testing
@testable import RVCLI

private typealias JSONValue = RVMCP.JSONValue

/// `rv mcp remove --forget` against routes elsewhere, keys the person made,
/// and files that change during the confirmation. Kept from the review.
@Suite("rv mcp remove --forget: review regressions")
struct MCPRemoveForgetReviewTests {
    typealias Fixture = MCPCommandTests.Fixture
    typealias T = MCPRemoveForgetTests

    static func add(_ fixture: Fixture, hosts: Set<MCPHost>? = nil, project: URL? = nil) async throws {
        let rv = try MCPAddTests.rv(fixture)
        _ = try await MCPAdoptRun.add(
            MCPAdoptRun.Request(hosts: hosts, typed: nil, project: project, preview: false, rvPath: rv, rvExecutable: rv),
            environment: fixture.environment(), show: { _ in }
        ).get()
    }

    static func forget(_ fixture: Fixture, _ hosts: Set<MCPHost>?, presence: UserPresence = MCPCommandTests.present) async -> String {
        let r = await MCPAdoptRun.remove(
            hosts: hosts, typed: hosts.flatMap { $0.first?.rawValue }, forget: true, preview: false,
            environment: fixture.environment(presence: presence), show: { _ in })
        switch r {
        case .success(let t): return "SUCCESS\n" + t
        case .failure(let f): return "FAILURE\n" + f.message
        }
    }

    /// A project-scoped Cursor entry still routes github through rv.
    @Test func projectRoutedServerElsewhereIsKept() async throws {
        let fixture = Fixture()
        let project = fixture.home.appendingPathComponent("proj", isDirectory: true)
        try fixture.write(".claude.json", T.claude)
        try fixture.write("proj/.cursor/mcp.json", #"{"mcpServers": {"# + T.github + "}}")
        try await Self.add(fixture, project: project)
        let text = await Self.forget(fixture, [.claudeCode])
        #expect(try T.servers(fixture).contains("github"), "forgot github though a Cursor project entry still runs it through rv")
        #expect(text.contains("◐ github stays: Cursor still runs it through rv"))
    }

    /// An entry the person wired by hand (`rv` on PATH) still routes github.
    @Test func handRoutedEntryKeepsTheServer() async throws {
        let fixture = Fixture()
        try fixture.write(".claude.json", T.claude)
        try await Self.add(fixture, hosts: [.claudeCode])
        try fixture.write(".cursor/mcp.json", #"{"mcpServers": {"github": {"command": "rv", "args": ["mcp", "serve", "--server", "github"]}}}"#)
        let text = await Self.forget(fixture, [.claudeCode])
        #expect(try T.servers(fixture).contains("github"), "forgot github though Cursor launches `rv mcp serve --server github`")
        #expect(text.contains("◐ github stays: Cursor still runs it through rv"))
    }

    /// The import note tells people to `rv secrets add` and use ${secret:NAME};
    /// a key they made (1Password, or a Keychain item under another account) must not be deleted.
    @Test func aKeyThePersonMadeIsNotDeleted() async throws {
        let fixture = Fixture()
        try fixture.write(".cursor/mcp.json", T.cursor)
        try await Self.add(fixture, hosts: [.cursor])
        var secrets = try SecretsConfiguration.load(configDirectory: fixture.config).get()
        secrets.secrets.append(SecretDefinition(
            name: "TEAM_WAX", description: "my team key", source: .onePassword(reference: "op://team/wax/credential"),
            delivery: .environment))
        secrets.secrets.append(SecretDefinition(
            name: "SHARED_GH", description: "used by rv run too", source: .keychain(service: "my.service", account: "gh"),
            delivery: .environment))
        _ = secrets.write(configDirectory: fixture.config)
        fixture.keychain.items.withLock { $0["\(SecretKeychain.service)/SHARED_GH"] = Data("unrelated-default-item".utf8) }
        var configuration = try MCPRun.configuration(fixture.environment()).get()
        for index in configuration.servers.indices where configuration.servers[index].name == "wax" {
            configuration.servers[index].remote?.headers["Authorization"] = "Bearer ${secret:TEAM_WAX}"
        }
        for index in configuration.servers.indices where configuration.servers[index].name == "github" {
            configuration.servers[index].secrets["GITHUB_PERSONAL_ACCESS_TOKEN"] = "SHARED_GH"
        }
        let env = fixture.environment()
        _ = configuration.write(configDirectory: env.configDirectory, signing: env.approvalSigning)
        let text = await Self.forget(fixture, [.cursor])
        #expect(text.contains("◐ TEAM_WAX stays: key: rv mcp add did not make it, so rv leaves it"))
        let defined = try T.defined(fixture)
        #expect(defined.contains("TEAM_WAX"), "deleted a 1Password-backed key the person made")
        #expect(defined.contains("SHARED_GH"), "deleted a key the person made")
        #expect(T.keys(fixture).contains("SHARED_GH"), "deleted an unrelated rv-service Keychain item by name")
    }

    /// The owner confirms; then a routed entry changes (still routed) so undo
    /// skips it. The server must not be forgotten while that entry runs it.
    @Test func anEntryUndoSkipsKeepsItsServer() async throws {
        let fixture = Fixture()
        let cursorURL = try fixture.write(".cursor/mcp.json", T.cursor)
        try await Self.add(fixture, hosts: [.cursor])
        let presence = UserPresence { _, _ in
            if var root = try? JSONValue.parse(String(contentsOf: cursorURL, encoding: .utf8)),
               case .object(var o) = root, case .object(var s)? = o["mcpServers"], case .object(var g)? = s["github"]
            {
                g["timeout"] = .number("5")
                s["github"] = .object(g); o["mcpServers"] = .object(s); root = .object(o)
                try? Data(root.prettyText.utf8).write(to: cursorURL)
            }
            return .confirmed(method: "test")
        }
        _ = await Self.forget(fixture, [.cursor], presence: presence)
        let cursorStillRoutes = fixture.text(".cursor/mcp.json").contains("\"serve\"")
        let serversNow = try T.servers(fixture)
        #expect(cursorStillRoutes == false || serversNow.contains("github"),
            "forgot github while the skipped Cursor entry still runs it through rv")
    }

    /// mcp.json changes during the confirmation (the owner adds a server).
    @Test func mcpJSONChangedDuringConfirmIsNotClobbered() async throws {
        let fixture = Fixture()
        try fixture.write(".cursor/mcp.json", T.cursor)
        try await Self.add(fixture, hosts: [.cursor])
        let env = fixture.environment()
        let presence = UserPresence { _, _ in
            if var c = try? MCPRun.configuration(env).get() {
                c.servers.append(MCPServerDefinition(name: "mine", command: "mine-mcp"))
                _ = c.write(configDirectory: env.configDirectory, signing: env.approvalSigning)
            }
            return .confirmed(method: "test")
        }
        let text = await Self.forget(fixture, [.cursor], presence: presence)
        #expect(text.contains("✕ mcp.json changed since you confirmed; nothing forgotten"))
        let servers = (try? T.servers(fixture)) ?? ["<unreadable>"]
        #expect(servers.contains("mine"), "forget rewrote mcp.json from the pre-confirmation copy and dropped a server")
    }

    /// A bare `--forget` only reaches servers `rv mcp add` brought in: a
    /// plain `rv mcp import` never routed its servers, so they stay.
    @Test func bareForgetLeavesWhatAPlainImportBroughtIn() async throws {
        let fixture = Fixture()
        try fixture.write(".cursor/mcp.json", T.cursor)
        _ = try await MCPRun.importServers(host: .cursor, names: [], project: nil, dryRun: false, environment: fixture.environment()).get()
        let preview = try await MCPAdoptRun.remove(
            hosts: nil, typed: nil, forget: true, preview: true, environment: fixture.environment(hasTerminal: false), show: { _ in }
        ).get()
        #expect(preview == "◆ rv has nothing to put back or forget\n")
        #expect(try T.servers(fixture) == ["github", "wax"])
    }
}
