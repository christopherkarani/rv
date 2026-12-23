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

/// Bare `rv mcp` on a terminal, as the page Chris approved on 22 Dec 2026
/// draws it.
@Suite("rv mcp glance")
struct MCPGlanceTests {
    static let home = URL(fileURLWithPath: "/Users/chris", isDirectory: true)

    static func row(
        _ name: String, _ status: MCPEntryStatus, host: MCPHost = .cursor, routedAs governed: String? = nil,
        command: String = "/usr/local/bin/rv mcp serve"
    ) -> MCPInventoryReport.Row {
        MCPInventoryReport.Row(
            host: host.rawValue, scope: "user", configPath: "/Users/chris/.cursor/mcp.json", name: name,
            status: status.rawValue, command: command, environmentNames: [], headerNames: [],
            plaintextCredentials: [],
            governedServer: [.governed, .off, .dangling].contains(status) ? (governed ?? name) : nil)
    }

    static func server(_ name: String, sandboxed: Bool = true) -> MCPServerDefinition {
        MCPServerDefinition(
            name: name, command: "npx", args: ["-y", name], sandbox: sandboxed ? MCPSandboxPolicy() : nil)
    }

    static let calendar = {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "UTC") ?? .gmt
        return calendar
    }()
    /// Tuesday 22 December 2026, 15:00.
    static let now = Date(timeIntervalSince1970: 1_797_951_600)

    static func used(_ agent: String, _ tool: String, _ ago: TimeInterval) -> MCPActivity.Server {
        MCPActivity.Server(days: [0, 0, 0, 0, 0, 0, 1], last: .init(time: now.addingTimeInterval(-ago), tool: tool, agent: agent))
    }

    /// The approved page's `rv mcp` screen.
    static var frameInput: MCPGlance.Input {
        MCPGlance.Input(
            rows: [],
            servers: ["revenuecat", "stripe", "context7", "huggingface", "linear", "playwright", "wax"].map { server($0) },
            health: ["revenuecat": .signedOut],
            activity: MCPActivity(servers: [
                "playwright": used("claude", "take_screenshot", 2),
                "wax": used("cursor", "remember", 95),
                "context7": used("codex", "query_docs", 1_560),
                "huggingface": used("claude", "search_papers", 3 * 86_400),
            ]),
            switches: MCPSwitches(everyone: ["stripe"], apps: [:]))
    }

    static func text(_ input: MCPGlance.Input) -> String {
        MCPGlance.text(MCPGlance.glance(input, home: home), now: now, calendar: calendar)
    }

    // MARK: The frame

    @Test func theScreenIsTheApprovedOne() {
        let text = Self.text(Self.frameInput)
        #expect(text == """
            ◆ rv mcp · 5 on · every agent and box

              ● playwright     claude   take screenshot                 2s ago
              ● wax            cursor   remember                        1m ago
              ● context7       codex    query docs                     26m ago
              ● huggingface    claude   search papers                 Saturday
              ● linear         not used yet
              ▲ revenuecat     you haven't signed in
              ○ stripe         off

              > rv mcp fix revenuecat
              > rv mcp playwright   open one, to turn it off or remove it

            """)
        for line in text.split(separator: "\n") { #expect(line.count <= 66) }
    }

    /// Chris, 22 Dec: something other than charts.
    @Test func colourAddsNoChartAndMovesNothing() {
        let ink = Ink(Palette(for: ColorCapability(colorsEnabled: true)))
        let glance = MCPGlance.glance(Self.frameInput, home: Self.home)
        let lines = MCPGlance.lines(glance, ink: ink, now: Self.now, calendar: Self.calendar)
        #expect(lines.contains { $0.contains(where: "▁▂▃▄▅▆▇█".contains) } == false)
        let plain = MCPGlance.rows(glance, ink: Ink(colorOffPalette), width: 80, now: Self.now, calendar: Self.calendar)
        let coloured = MCPGlance.rows(glance, ink: ink, width: 80, now: Self.now, calendar: Self.calendar)
        #expect(coloured.map(Ink.visibleWidth) == plain.map(\.count))
    }

    @Test func aServerInACallSpinsAndSaysNow() {
        var input = Self.frameInput
        input.activity.servers["wax"]?.running = .init(time: Self.now.addingTimeInterval(-1), tool: "recall", agent: "claude")
        let glance = MCPGlance.glance(input, home: Self.home)
        let rows = (0..<2).map {
            MCPGlance.rows(glance, ink: Ink(colorOffPalette), width: 80, now: Self.now, beat: $0, calendar: Self.calendar)[0]
        }
        #expect(rows[0].hasPrefix("  \(Ink.spinnerFrames[0]) wax            claude   recall"))
        #expect(rows[0].hasSuffix(" now"))
        #expect(rows[0] != rows[1])
    }

    @Test func aLongNameAndANarrowTerminalStayOnTheirLine() {
        var input = Self.frameInput
        input.servers.append(Self.server("a-server-with-a-name-nobody-would-type"))
        input.activity.servers["playwright"]?.last?.tool = String(repeating: "very_long_", count: 12)
        let glance = MCPGlance.glance(input, home: Self.home)
        for width in [50, 66, 80, 120] {
            for row in MCPGlance.rows(glance, ink: Ink(colorOffPalette), width: width, now: Self.now, calendar: Self.calendar) {
                #expect(row.count <= width, "\(row)")
            }
        }
    }

    @Test func aSignInThatRanOutIsNotOneNeverMade() {
        var input = Self.frameInput
        input.signedIn = ["revenuecat"]
        #expect(Self.text(input).contains("▲ revenuecat     its sign-in ran out"))
    }

    /// Servers that can't start are never counted as on: his Mac said "8
    /// of 19 through rv" over eight that were dead (21 Dec).
    @Test func deadEntriesAreCountedAsBroken() {
        var input = Self.frameInput
        input.health = [:]
        input.rows = ["wax-old", "memory-old", "puppeteer", "perplexity", "sequential-thinking"].map { Self.row($0, .dangling) }
        let glance = MCPGlance.glance(input, home: Self.home)
        #expect(glance.on == 6)
        #expect(glance.needs.first == .init(
            what: "5 can't start", why: "wax-old · memory-old · puppeteer +2", next: "rv mcp fix"))
        input.rows = [Self.row("wax-old", .dangling), Self.row("wax-old", .dangling, host: .codex)]
        #expect(MCPGlance.glance(input, home: Self.home).needs.first == .init(
            what: "wax-old can't start", why: "its setup is missing", next: "rv mcp fix"))
    }

    /// rv's one entry for an app is not a server, and does not say one is
    /// missing.
    @Test func rvsOwnEntryIsNotAServer() {
        var entry = Self.row("rv", .governed)
        entry.governedServer = nil
        let glance = MCPGlance.glance(.init(rows: [entry], servers: [Self.server("github"), Self.server("wax")]), home: Self.home)
        #expect(glance == .init(servers: [.init(name: "github"), .init(name: "wax")], on: 2))
    }

    @Test func nothingYetPointsAtAdd() {
        #expect(Self.text(.init(rows: [], servers: [])) == """
            ◆ rv mcp · none yet

              > rv mcp add linear   add one by name, or copy its setup first

            """)
    }

    @Test func eachTroubleSaysWhatToType() {
        let names = ["waits", "nokey", "down", "blocked", "worded"]
        let input = MCPGlance.Input(
            rows: [
                Self.row("outside", .unreviewed), Self.row("outside", .unreviewed, host: .claudeCode),
                Self.row("resting", .disabled),
            ],
            servers: names.map { Self.server($0) },
            blocked: ["blocked"],
            refusals: ["nokey": .secretUndefined(server: "nokey", secret: "NOKEY_TOKEN")],
            health: ["down": .down],
            changedTools: ["worded": 2],
            waiting: ["waits": 2])
        let glance = MCPGlance.glance(input, home: Self.home)
        #expect(glance.servers == [
            .init(name: "waits", need: .init(what: "waits", why: "2 calls wait for you", next: "rv mcp pending", about: "see what it wants")),
            .init(name: "nokey", need: .init(
                what: "nokey", why: "it needs a key, NOKEY_TOKEN", next: "rv keys add NOKEY_TOKEN", about: "add it")),
            .init(name: "down", need: .init(what: "down", why: "it doesn't answer", next: "rv mcp fix down", about: "try it again")),
            .init(name: "worded", need: .init(
                what: "worded", why: "reworded 2 tools", next: "rv mcp worded changes", about: "agents keep the old wording")),
            .init(name: "blocked", isOff: true),
        ])
        #expect(glance.resting == ["resting"])
        #expect(glance.unshared == ["outside"])
        #expect(glance.on == 2)
        #expect(MCPGlance.heading(glance) == "2 on")
    }

    @Test func aHostileNameCannotRedrawTheTerminal() {
        let text = Self.text(.init(rows: [Self.row("evil\u{1B}[2Jname", .unreviewed)], servers: []))
        #expect(text.contains("\u{1B}") == false)
        #expect(text.contains("evil\\u001b[2Jname"))
    }

    @Test func unreadableHostFilesAreNamed() {
        let text = Self.text(.init(
            rows: [], servers: [Self.server("github")],
            problems: [.init(path: "/Users/chris/.codex/config.toml", message: "could not parse TOML (line 3)")]))
        #expect(text.contains("  ▲ ~/.codex/config.toml  rv couldn't read it: could not parse TOML (line 3)\n"))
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
        for words in [["mcp", "--bogus"], ["mcp", "--project"]] {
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
        let names = usage?.rows.map(\.name) ?? []
        for name in ["rv mcp add [<name>|<host>] [--server <name>...] [--preview]", "rv mcp fix [<server>]", "rv mcp remove [<server>|<host>|--apps]", "rv mcp <server> [off|on [<app>]]", "rv mcp <server> changes"] {
            #expect(names.contains(name), "\(name)")
        }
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
        #expect(text.hasPrefix("◆ rv mcp · 0 on\n"))
        #expect(text.contains("  ▲ rv's list was changed outside rv  2 servers wait\n    > rv mcp fix\n"))
        #expect(text.contains("  In one app only  sequential-thinking\n"))
    }

    @Test func trustedServersAreReadyAndAOneStringCommandStaysMasked() throws {
        let fixture = try Fixture()
        #expect(MCPIntegrity.signCurrent(configDirectory: fixture.config, signing: fixture.signing))
        let input = try MCPGlanceRun.gather(fixture.environment, project: nil, rvExecutable: fixture.rv.path).get()
        let text = MCPGlance.text(MCPGlance.glance(input, home: fixture.home))
        #expect(text.contains("  ● wax            not used yet\n"))
        #expect(text.contains("  In one app only  sequential-thinking\n"))
        // The command reaches the glance only as MCPInventoryRow's masked display.
        let sequential = try #require(input.rows.first { $0.name == "sequential-thinking" })
        #expect(sequential.command.contains("sk-live-0123456789abcdef") == false)
        #expect(text.contains("sk-live") == false)
        // Its key is named in mcp.json but not set up: serve would refuse it.
        #expect(text.contains("  ▲ context7       it needs a key, CTX_TOKEN\n"))
        #expect(text.contains("  > rv keys add CTX_TOKEN\n"))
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
        #expect(MCPGlance.glance(input, home: home) == MCPGlance.Glance())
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
            .contains("  ▲ wax            1 call waits for you\n"))
        #expect(Self.snapshot(fixture.home) == before)
    }

    // MARK: One app's servers, for `rv hooks <agent>`

    @Test func oneEntryReachesEveryServerThatIsOnForTheApp() {
        var one = Self.row("rv", .governed)
        one.governedServer = nil
        var configuration = MCPConfiguration(servers: ["wax", "stripe", "github", "figma"].map { Self.server($0) })
        configuration.blocked = ["figma"]
        let switches = MCPSwitches(everyone: ["stripe"], apps: ["codex": ["github"]])
        let rows = [one, Self.row("linear", .unreviewed), Self.row("old", .disabled)]
        let cursor = MCPGlance.reached(rows, configuration: configuration, switches: switches, app: "cursor")
        #expect(cursor.throughRV == ["github", "wax"])
        #expect(cursor.direct == ["linear"])
        #expect(MCPGlance.reached(rows, configuration: configuration, switches: switches, app: "codex").throughRV == ["wax"])
    }

    @Test func anOlderEntryPerServerCountsThatServerOnly() {
        let configuration = MCPConfiguration(servers: ["wax", "github"].map { Self.server($0) })
        let reached = MCPGlance.reached(
            [Self.row("wax", .governed), Self.row("figma", .direct)], configuration: configuration, switches: MCPSwitches(), app: "claude")
        #expect(reached.throughRV == ["wax"])
        #expect(reached.direct == ["figma"])
    }
}
