#if canImport(Glibc)
import Glibc
#elseif canImport(Darwin)
import Darwin
#endif
import Foundation
import RVIsolation
import RVMCP
import RVPolicy
import RVTheme
import Testing
@testable import RVCLI
import ArgumentParser
import RVPresentation

/// Bare `rv mcp` on a terminal: one line per server, a health dot, the fix
/// on the row (v2 Reimagined scene 09, the W3 `mcp` frame).
@Suite("rv mcp glance")
struct MCPGlanceTests {
    static let home = URL(fileURLWithPath: "/Users/chris", isDirectory: true)

    static func row(
        _ name: String, _ status: MCPEntryStatus, host: MCPHost = .cursor, routedAs governed: String? = nil,
        command: String = "/usr/local/bin/rv mcp serve"
    ) -> MCPRun.Row {
        MCPRun.Row(
            host: host.rawValue, scope: "user", configPath: "/Users/chris/.cursor/mcp.json", name: name,
            status: status.rawValue, command: command, environmentNames: [], headerNames: [],
            plaintextCredentials: [],
            governedServer: [.governed, .off, .dangling].contains(status) ? (governed ?? name) : nil)
    }

    /// The four servers of the frame.
    static var frameInput: MCPGlance.Input {
        MCPGlance.Input(
            rows: [
                row("github", .governed, host: .claudeCode),
                row("context7", .governed, host: .claudeCode),
                row("wax", .off),
                row("sequential-thinking", .unreviewed),
            ],
            servers: [
                .init(name: "github", kind: .sealed, usesKey: false),
                .init(name: "context7", kind: .remote, usesKey: true),
                .init(name: "wax", kind: .remote, usesKey: false),
            ],
            refusals: ["wax": .untrusted],
            pinnedTools: ["github": 12, "context7": 2],
            keyStore: "Keychain")
    }

    // MARK: The frame

    @Test func theGlanceMatchesTheFrame() {
        let text = MCPGlance.text(MCPGlance.glance(Self.frameInput, home: Self.home))
        #expect(text == """
            ◆ rv mcp · 3 of 4 servers through rv

              ● github               12 tools   sandboxed
              ● context7              2 tools   remote · key in Keychain
              ◐ wax                  paused     edited outside rv > rv mcp trust
              ○ sequential-thinking  not routed > rv mcp add cursor

            """)
        for line in text.split(separator: "\n") { #expect(line.count <= 80) }
    }

    @Test func everyServerRoutedSaysSoInTheHeading() {
        var input = Self.frameInput
        input.rows.removeLast()
        let text = MCPGlance.text(MCPGlance.glance(input, home: Self.home))
        #expect(text.hasPrefix("◆ rv mcp · 3 servers through rv\n"))
        #expect(MCPGlance.heading(.init(rows: [.init(health: .ready, name: "a", state: "ready")], routed: 1, unreadable: []))
            == "1 server through rv")
    }

    /// rv's one entry for an app serves every server: the glance shows the
    /// servers, routed, and never a server called "rv".
    @Test func oneRvEntryRoutesEveryServer() {
        var entry = Self.row("rv", .governed)
        entry.governedServer = nil
        let input = MCPGlance.Input(
            rows: [entry],
            servers: [.init(name: "github", kind: .sealed, usesKey: false), .init(name: "wax", kind: .remote, usesKey: false)],
            keyStore: "Keychain")
        let text = MCPGlance.text(MCPGlance.glance(input, home: Self.home))
        #expect(text.hasPrefix("◆ rv mcp · 2 servers through rv\n"))
        #expect(text.contains("● github") && text.contains("● wax"))
        #expect(text.split(separator: "\n").dropFirst().contains { $0.contains(" rv ") } == false)
    }

    @Test func nothingYetPointsAtAdd() {
        let text = MCPGlance.text(MCPGlance.glance(.init(rows: [], servers: [], keyStore: "Keychain"), home: Self.home))
        #expect(text == "◆ rv mcp\n\n> Nothing here yet. Add one: rv mcp add\n")
    }

    // MARK: Health

    @Test func eachStateHasItsDotWordsAndFix() {
        let input = MCPGlance.Input(
            rows: [
                Self.row("ready", .governed),
                Self.row("waits", .governed),
                Self.row("half", .governed, host: .claudeCode),
                Self.row("half", .unreviewed, host: .cursor),
                Self.row("gone", .dangling, host: .codex),
                Self.row("nokey", .governed),
                Self.row("outside", .bypass, host: .claudeCode),
                Self.row("outside", .unreviewed, host: .cursor),
                Self.row("allowed", .direct),
                Self.row("nope", .blocked),
                Self.row("quiet", .disabled),
            ],
            servers: [
                .init(name: "ready", kind: .auditing, usesKey: false),
                .init(name: "waits", kind: .sealed, usesKey: true),
                .init(name: "half", kind: .unsealed, usesKey: false),
                .init(name: "nokey", kind: .remote, usesKey: true),
                .init(name: "spare", kind: .remote, usesKey: false),
            ],
            refusals: ["nokey": .secretUndefined(server: "nokey", secret: "NOKEY_TOKEN")],
            pinnedTools: nil,
            waiting: ["waits": 2],
            keyStore: "Keychain")
        let rows = MCPGlance.glance(input, home: Self.home).rows
        func find(_ name: String) -> MCPGlance.Row? { rows.first { $0.name == name } }
        #expect(find("ready") == .init(health: .ready, name: "ready", state: "ready", detail: "sandbox in audit mode"))
        #expect(find("waits") == .init(
            health: .needsYou, name: "waits", state: "waiting", detail: "2 calls wait for you", next: "rv mcp pending"))
        #expect(find("half") == .init(
            health: .needsYou, name: "half", state: "not routed", detail: "in Cursor", next: "rv mcp add cursor"))
        #expect(find("gone")?.health == .needsYou)
        #expect(find("gone")?.next == #"rv mcp setup --host codex --server "gone" --undo"#)
        #expect(find("nokey") == .init(
            health: .needsYou, name: "nokey", state: "off", detail: "secret NOKEY_TOKEN is not set up",
            next: "rv secrets add NOKEY_TOKEN"))
        #expect(find("outside") == .init(health: .notRouted, name: "outside", state: "not routed", next: "rv mcp add"))
        #expect(find("allowed") == .init(
            health: .notRouted, name: "allowed", state: "direct", detail: "runs outside rv, as mcp.json allows"))
        #expect(find("nope") == .init(health: .notRouted, name: "nope", state: "blocked", detail: "in mcp.json"))
        #expect(find("quiet") == .init(health: .notRouted, name: "quiet", state: "turned off", detail: "in Cursor"))
        #expect(find("spare") == .init(health: .notRouted, name: "spare", state: "not routed", detail: "no agent uses it yet"))
        // Ready first, then needs you, then not routed; each in found order.
        #expect(rows.map(\.health) == rows.map(\.health).sorted())
    }

    @Test func claudeCodeIsTypedAsClaude() {
        #expect(MCPGlance.addCommand([Self.row("x", .unreviewed, host: .claudeCode)]) == "rv mcp add claude")
    }

    @Test func withoutAKeyCustodianEveryRoutedServerIsPausedWithTheInstall() {
        let row = MCPGlance.refused("wax", .trustUnavailable)
        #expect(row == .init(
            health: .needsYou, name: "wax", state: "paused", detail: "no key custodian here",
            next: "sudo rv mcp custodian install"))
    }

    // MARK: Rendering

    /// A fix too long for the row goes whole on the next line.
    @Test func aLongFixWrapsUnderTheRowAt80Columns() {
        let input = MCPGlance.Input(
            rows: [Self.row("filesystem", .governed), Self.row("github", .governed)],
            servers: [
                .init(name: "filesystem", kind: .unsealed, usesKey: false),
                .init(name: "github", kind: .sealed, usesKey: false),
            ],
            refusals: ["filesystem": .noSandbox("filesystem")],
            pinnedTools: ["github": 9],
            keyStore: "Keychain")
        let text = MCPGlance.text(MCPGlance.glance(input, home: Self.home))
        #expect(text == """
            ◆ rv mcp · 2 servers through rv

              ● github      9 tools sandboxed
              ◐ filesystem  off     not sealed: it has no sandbox
                            > add "sandbox": {"network": false} to filesystem in mcp.json, then rv mcp trust

            """)
        let wrapped = text.split(separator: "\n").map(String.init).filter { $0.count > 80 }
        #expect(wrapped.allSatisfy { $0.hasPrefix(String(repeating: " ", count: 16) + "> ") })
    }

    @Test func aHostileNameCannotRedrawTheTerminal() {
        let input = MCPGlance.Input(
            rows: [Self.row("evil\u{1B}[2Jname", .unreviewed)], servers: [], keyStore: "Keychain")
        let text = MCPGlance.text(MCPGlance.glance(input, home: Self.home))
        #expect(text.contains("\u{1B}") == false)
        #expect(text.contains("evil\\u001b[2Jname"))
    }

    @Test func unreadableHostFilesAreNamed() {
        let input = MCPGlance.Input(
            rows: [Self.row("github", .unreviewed)], servers: [],
            problems: [.init(path: "/Users/chris/.codex/config.toml", message: "could not parse TOML (line 3)")],
            keyStore: "Keychain")
        let text = MCPGlance.text(MCPGlance.glance(input, home: Self.home))
        #expect(text.hasSuffix("  ◐ rv could not read ~/.codex/config.toml (could not parse TOML (line 3))\n"))
    }

    @Test func coloursOnlyTheGlyphs() {
        let palette = Palette(for: ColorCapability(colorsEnabled: true))
        let text = MCPGlance.text(MCPGlance.glance(Self.frameInput, home: Self.home), palette: palette)
        #expect(text.contains(palette.allow + "●" + palette.reset + " github"))
        #expect(text.contains(palette.mark + "◐" + palette.reset + " wax"))
        #expect(text.contains(palette.silver + ">" + palette.reset + " " + palette.command + "rv mcp trust" + palette.reset))
        #expect(text.hasPrefix(Ink(palette).header("mcp", right: "3 of 4 servers through rv") + "\n\n"))
    }

    // MARK: Who gets it

    @Test(arguments: [
        (true, true, false, false, true),
        (true, true, false, true, false),   // --json / --robot
        (false, true, false, false, false), // stdin piped
        (true, false, false, false, false), // stdout piped
        (true, true, true, false, false),   // CI
    ])
    func onlyAPersonAtATerminalGetsTheGlance(stdin: Bool, stdout: Bool, ci: Bool, robot: Bool, glance: Bool) {
        #expect(MCPGlanceRun.showsGlance(
            tty: TTYCapability(stdinIsTTY: stdin, stdoutIsTTY: stdout, ci: ci), explicitRobot: robot) == glance)
    }

    /// `MCPList` stays the default, so parsing and every usage error are
    /// the ones bare `rv mcp` always had.
    @Test func bareMCPStillParsesAsListWithItsOwnErrors() throws {
        #expect(MCP.configuration.defaultSubcommand == MCPList.self)
        #expect(MCP.configuration.subcommands.contains { $0 == MCPList.self })
        #expect(try RV.parseAsRoot(["mcp"]) is MCPList)
        let json = try #require(try RV.parseAsRoot(["mcp", "--json", "--project", "/tmp"]) as? MCPList)
        #expect(json.format.json && json.project == "/tmp")
        for words in [["mcp", "lsit"], ["mcp", "--bogus"], ["mcp", "--project"]] {
            var message = ""
            do {
                _ = try RV.parseAsRoot(words)
                Issue.record("\(words) must not parse")
            } catch {
                message = RV.fullMessage(for: error)
            }
            #expect(message.contains("glance") == false, "\(words): \(message)")
            #expect(message.contains("rv mcp list"), "\(words): \(message)")
        }
    }

    @Test(arguments: [
        (["mcp"], false),
        (["mcp", "--json"], false),
        (["mcp", "--project", "list"], false),
        (["mcp", "list"], true),
        (["mcp", "--project", "/tmp", "list"], true),
        (["mcp", "list", "--project", "/tmp"], true),
        (["status"], false),
    ])
    func onlyTheWordListNamesTheList(arguments: [String], names: Bool) {
        #expect(MCPGlanceRun.namesList(arguments) == names)
    }

    @Test func theHelpPageNamesTheGlance() {
        let usage = HelpCatalog.mcp.sections.first { $0.heading == "Usage" }
        #expect(usage?.rows.first?.name == "rv mcp")
        let glance = HelpCatalog.mcp.sections.first { $0.heading == "At a glance" }
        #expect(glance?.rows.map(\.name) == ["●", "◐", "○"])
    }

    // MARK: From real files

    final class Fixture {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("rv-mcp-glance-\(UUID().uuidString)")
        var home: URL { root.appendingPathComponent("home") }
        var config: URL { home.appendingPathComponent(".config/rv") }
        var rv: URL { home.appendingPathComponent("bin/rv") }

        init() throws {
            try write(".config/rv/mcp.json", #"""
                {"version":1,"servers":[
                  {"name":"wax","url":"https://mcp.example/mcp"},
                  {"name":"context7","url":"https://ctx.example/mcp","headers":{"Authorization":"Bearer ${secret:CTX_TOKEN}"}}
                ]}
                """#)
            chmod(config.appendingPathComponent("mcp.json").path, 0o600)
            chmod(config.path, 0o700)
            try write("bin/rv", "")
            try write(".cursor/mcp.json", """
                {"mcpServers": {
                  "wax": {"command": "\(rv.path)", "args": ["mcp", "serve", "--server", "wax"]},
                  "context7": {"command": "\(rv.path)", "args": ["mcp", "serve", "--server", "context7"]},
                  "sequential-thinking": {"command": "npx -y seq-think --api-key sk-live-0123456789abcdef"}
                }}
                """)
        }

        func write(_ relative: String, _ text: String) throws {
            let url = home.appendingPathComponent(relative)
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data(text.utf8).write(to: url)
        }

        var signing: MCPApprovalSigning {
            let backing = MCPApprovalSigning.file(configDirectory: config)
            return MCPApprovalSigning(honorsGrants: true, status: backing.status, mac: backing.mac, verify: backing.verify)
        }

        var environment: MCPEnvironment {
            MCPEnvironment(
                configDirectory: config, home: home, processEnvironment: [:], keychain: FakeKeychain().writer,
                approvalSigning: signing, oauthTokens: .file(configDirectory: config))
        }

        func text() throws -> String {
            let input = try MCPGlanceRun.gather(environment, project: nil, rvExecutable: rv.path).get()
            return MCPGlance.text(MCPGlance.glance(input, home: home))
        }

        deinit { try? FileManager.default.removeItem(at: root) }
    }

    @Test func untrustedMCPJSONPausesEveryRoutedServer() throws {
        let fixture = try Fixture()
        let text = try fixture.text()
        #expect(text.hasPrefix("◆ rv mcp · 2 of 3 servers through rv\n"))
        #expect(text.contains("◐ wax                  paused     edited outside rv > rv mcp trust"))
        #expect(text.contains("◐ context7             paused     edited outside rv > rv mcp trust"))
        #expect(text.contains("○ sequential-thinking  not routed > rv mcp add cursor"))
    }

    @Test func trustedServersAreReadyAndAOneStringCommandStaysMasked() throws {
        let fixture = try Fixture()
        #expect(MCPIntegrity.signCurrent(configDirectory: fixture.config, signing: fixture.signing))
        let input = try MCPGlanceRun.gather(fixture.environment, project: nil, rvExecutable: fixture.rv.path).get()
        let text = MCPGlance.text(MCPGlance.glance(input, home: fixture.home))
        #expect(text.contains("● wax                  ready      remote\n"))
        #expect(text.contains("○ sequential-thinking  not routed > rv mcp add cursor"))
        // The command reaches the glance only as MCPInventoryRow's masked display.
        let sequential = try #require(input.rows.first { $0.name == "sequential-thinking" })
        #expect(sequential.command.contains("sk-live-0123456789abcdef") == false)
        #expect(text.contains("sk-live") == false)
        // Its key is named in mcp.json but not set up: serve would refuse it.
        // At 85 columns the fix wraps, whole, under the row.
        #expect(text.contains("""
              ◐ context7             off        secret CTX_TOKEN is not set up
                                     > rv secrets add CTX_TOKEN
            """))
    }

    /// Every file and directory under `root`, with its bytes.
    static func snapshot(_ root: URL) -> [String: Data] {
        var found: [String: Data] = [:]
        let enumerator = FileManager.default.enumerator(at: root, includingPropertiesForKeys: nil)
        while let url = enumerator?.nextObject() as? URL {
            found[url.path] = (try? Data(contentsOf: url)) ?? Data()
        }
        return found
    }

    @Test func aGlanceOnAFreshHomeWritesNothing() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("rv-mcp-glance-fresh-\(UUID().uuidString)")
        let home = root.appendingPathComponent("home")
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let config = home.appendingPathComponent(".config/rv")
        let environment = MCPEnvironment(
            configDirectory: config, home: home, processEnvironment: [:], keychain: FakeKeychain().writer,
            approvalSigning: .file(configDirectory: config, honorsGrants: true), oauthTokens: .file(configDirectory: config))
        let input = try MCPGlanceRun.gather(environment, project: home, rvExecutable: "/usr/local/bin/rv").get()
        #expect(MCPGlance.text(MCPGlance.glance(input, home: home)) == "◆ rv mcp\n\n> Nothing here yet. Add one: rv mcp add\n")
        #expect(Self.snapshot(home).isEmpty)
    }

    /// Waiting calls are read without the approvals lock and an expired
    /// one is dropped in memory only: the file stays as it was.
    @Test func waitingCallsAreCountedWithoutTouchingTheApprovalsFile() throws {
        let fixture = try Fixture()
        #expect(MCPIntegrity.signCurrent(configDirectory: fixture.config, signing: fixture.signing))
        let now = ISO8601DateFormatter().string(from: Date())
        let old = ISO8601DateFormatter().string(from: Date().addingTimeInterval(-3 * 24 * 60 * 60))
        try fixture.write(".config/rv/\(MCPApprovalStore.fileName)", """
            {"version":1,"requests":[
              {"id":"a1","server":"wax","tool":"stats","argumentsHash":"h","argumentKeys":[],"requestedAt":"\(now)","state":"pending"},
              {"id":"a2","server":"wax","tool":"stats","argumentsHash":"h","argumentKeys":[],"requestedAt":"\(old)","state":"pending"},
              {"id":"a3","server":"wax","tool":"stats","argumentsHash":"h","argumentKeys":[],"requestedAt":"\(now)","state":"granted"}
            ]}
            """)
        chmod(fixture.config.appendingPathComponent(MCPApprovalStore.fileName).path, 0o600)
        let before = Self.snapshot(fixture.home)
        let input = try MCPGlanceRun.gather(fixture.environment, project: nil, rvExecutable: fixture.rv.path).get()
        #expect(input.waiting == ["wax": 1])
        #expect(MCPGlance.text(MCPGlance.glance(input, home: fixture.home))
            .contains("◐ wax                  waiting    1 call waits for you > rv mcp pending"))
        #expect(Self.snapshot(fixture.home) == before)
    }
}
