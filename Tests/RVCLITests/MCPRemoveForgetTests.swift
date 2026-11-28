import Foundation
import RVDomain
import RVIsolation
import RVMCP
import Synchronization
import Testing
@testable import RVCLI

/// `rv mcp remove --forget`, in temporary HOMEs: after the hosts are put
/// back, rv forgets the servers no other host runs through it and deletes
/// the keys only they read. One owner confirmation covers everything.
@Suite("rv mcp remove --forget")
struct MCPRemoveForgetTests {
    typealias Fixture = MCPCommandTests.Fixture
    static let token = MCPAddTests.token
    static let waxToken = MCPAddTests.waxToken
    static let github = """
        "github": {"command": "npx", "args": ["-y", "@modelcontextprotocol/server-github"],
                   "env": {"GITHUB_PERSONAL_ACCESS_TOKEN": "\(token)"}}
        """
    static let cursor = """
        {"mcpServers": {
          \(github),
          "wax": {"url": "https://wax.example.com/mcp", "headers": {"Authorization": "Bearer \(waxToken)"}}
        }}
        """
    static let claude = #"{"mcpServers": {"# + github + "}}"

    static func addEverything(_ fixture: Fixture) async throws {
        let rv = try MCPAddTests.rv(fixture)
        _ = try await MCPAdoptRun.add(
            MCPAdoptRun.Request(hosts: nil, typed: nil, project: nil, preview: false, rvPath: rv, rvExecutable: rv),
            environment: fixture.environment(), show: { _ in }
        ).get()
    }

    static func servers(_ fixture: Fixture) throws -> [String] {
        try MCPRun.configuration(fixture.environment()).get().servers.map(\.name).sorted()
    }

    static func keys(_ fixture: Fixture) -> [String] {
        fixture.keychain.items.withLock { $0 }.keys.map { String($0.dropFirst(SecretKeychain.service.count + 1)) }.sorted()
    }

    static func defined(_ fixture: Fixture) throws -> [String] {
        try SecretsConfiguration.load(configDirectory: fixture.config).get().secrets.map(\.name).sorted()
    }

    @Test func forgetsOnlyTheServersNoOtherHostRunsThroughRv() async throws {
        let fixture = Fixture()
        try fixture.write(".cursor/mcp.json", Self.cursor)
        try fixture.write(".claude.json", Self.claude)
        try await Self.addEverything(fixture)
        #expect(try Self.servers(fixture) == ["github", "wax"])
        #expect(Self.keys(fixture) == ["GITHUB_PERSONAL_ACCESS_TOKEN", "WAX_AUTHORIZATION"])

        let preview = try await MCPAdoptRun.remove(
            hosts: [.cursor], typed: "cursor", forget: true, preview: true,
            environment: fixture.environment(hasTerminal: false), show: { _ in }
        ).get()
        #expect(preview.contains("◆ rv forgets 1 server: wax\n  and deletes 1 key from \(SecretKeychain.storeName): WAX_AUTHORIZATION\n"))
        #expect(preview.contains("  ◐ github stays: Claude Code still runs it through rv"))
        #expect(preview.hasSuffix("  nothing changed yet\n→ rv mcp remove cursor --forget\n"))

        let confirmations = Mutex(0)
        let presence = UserPresence { reason, _ in
            confirmations.withLock { $0 += 1 }
            return reason.contains("rv forgets 1 server: wax") ? .confirmed(method: "test") : .refused("forget not shown")
        }
        let text = try await MCPAdoptRun.remove(
            hosts: [.cursor], typed: "cursor", forget: true, preview: false,
            environment: fixture.environment(presence: presence), show: { _ in }
        ).get()
        #expect(text == """
            ✓ Cursor is back as it was.
            ✓ rv forgot 1 server: wax
              1 key deleted: WAX_AUTHORIZATION
              ◐ github stays: Claude Code still runs it through rv
            → rv mcp list

            """)
        #expect(confirmations.withLock { $0 } == 1)
        #expect(try Self.servers(fixture) == ["github"])
        #expect(Self.keys(fixture) == ["GITHUB_PERSONAL_ACCESS_TOKEN"])
        #expect(try Self.defined(fixture) == ["GITHUB_PERSONAL_ACCESS_TOKEN"])
        #expect(fixture.text(".claude.json").contains("\"serve\""))
        let everything = preview + text
        #expect(everything.contains(Self.token) == false && everything.contains(Self.waxToken) == false)
    }

    @Test func decliningChangesNothing() async throws {
        let fixture = Fixture()
        try fixture.write(".cursor/mcp.json", Self.cursor)
        try await Self.addEverything(fixture)
        let routed = fixture.text(".cursor/mcp.json")
        let mcpJSON = fixture.text(".config/rv/mcp.json")
        let result = await MCPAdoptRun.remove(
            hosts: [.cursor], typed: "cursor", forget: true, preview: false,
            environment: fixture.environment(presence: UserPresence { _, _ in .refused("Touch ID was cancelled") }),
            show: { _ in })
        guard case .failure(let failure) = result else {
            Issue.record("remove --forget ran without a confirmation")
            return
        }
        #expect(failure.message.hasPrefix("✕ not confirmed: Touch ID was cancelled; nothing changed"))
        #expect(fixture.text(".cursor/mcp.json") == routed)
        #expect(fixture.text(".config/rv/mcp.json") == mcpJSON)
        #expect(Self.keys(fixture) == ["GITHUB_PERSONAL_ACCESS_TOKEN", "WAX_AUTHORIZATION"])
    }

    @Test func anAgentWithoutATerminalIsRefused() async throws {
        let fixture = Fixture()
        try fixture.write(".cursor/mcp.json", Self.cursor)
        try await Self.addEverything(fixture)
        let result = await MCPAdoptRun.remove(
            hosts: [.cursor], typed: "cursor", forget: true, preview: false,
            environment: fixture.environment(hasTerminal: false), show: { _ in })
        guard case .failure(let failure) = result else {
            Issue.record("remove --forget ran without a terminal")
            return
        }
        #expect(failure.message.hasSuffix("→ rv mcp remove cursor --forget"))
        #expect(try Self.servers(fixture) == ["github", "wax"])
    }

    /// A key whose Keychain item will not delete: the servers are
    /// forgotten, the other key goes, and that one stays defined so
    /// `rv secrets remove` can still find it.
    @Test func aKeyThatWillNotDeleteIsReportedExactly() async throws {
        let fixture = Fixture()
        try fixture.write(".cursor/mcp.json", Self.cursor)
        try await Self.addEverything(fixture)
        let real = fixture.keychain.writer
        let stubborn = SecretKeychainWriter(
            store: real.store,
            delete: { service, account in
                guard account != "WAX_AUTHORIZATION" else { return false }
                return real.delete(service, account)
            })
        let result = await MCPAdoptRun.remove(
            hosts: [.cursor], typed: "cursor", forget: true, preview: false,
            environment: fixture.environment(keychain: stubborn), show: { _ in })
        guard case .failure(let failure) = result else {
            Issue.record("a failed key delete was reported as success")
            return
        }
        #expect(failure.message == """
            ✓ Cursor is back as it was.
            ✓ rv forgot 2 servers: github, wax
              1 key deleted: GITHUB_PERSONAL_ACCESS_TOKEN
            ✕ could not delete WAX_AUTHORIZATION from \(SecretKeychain.storeName); it is still there
            → rv secrets remove WAX_AUTHORIZATION
            """)
        #expect(try Self.servers(fixture) == [])
        #expect(Self.keys(fixture) == ["WAX_AUTHORIZATION"])
        #expect(try Self.defined(fixture) == ["WAX_AUTHORIZATION"])
    }

    @Test func aPlainRemoveSaysWhatStaysAndHowToForgetIt() async throws {
        let fixture = Fixture()
        try fixture.write(".cursor/mcp.json", Self.cursor)
        try await Self.addEverything(fixture)
        let text = try await MCPAdoptRun.remove(
            hosts: [.cursor], typed: "cursor", preview: false, environment: fixture.environment(), show: { _ in }
        ).get()
        #expect(text == """
            ✓ Cursor is back as it was.
              github, wax stay in rv's mcp.json with their keys
            → rv mcp remove cursor --forget

            """)
        #expect(try Self.servers(fixture) == ["github", "wax"])
        // The suggested command still forgets them after the hosts are back.
        let forgot = try await MCPAdoptRun.remove(
            hosts: [.cursor], typed: "cursor", forget: true, preview: false, environment: fixture.environment(), show: { _ in }
        ).get()
        #expect(forgot.hasPrefix("✓ rv forgot 2 servers: github, wax\n  2 keys deleted: GITHUB_PERSONAL_ACCESS_TOKEN, WAX_AUTHORIZATION\n"))
        #expect(try Self.servers(fixture) == [])
        #expect(Self.keys(fixture).isEmpty)
    }
}
