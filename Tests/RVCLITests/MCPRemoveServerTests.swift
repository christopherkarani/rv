import ArgumentParser
import Foundation
import RVDomain
import RVHistory
import RVIsolation
import RVMCP
import RVTheme
import Testing
@testable import RVCLI

/// `rv mcp remove linear`, end to end in a temporary HOME with presence,
/// the question and the open boxes injected.
@Suite("rv mcp remove, one server")
struct MCPRemoveServerTests {
    typealias Fixture = MCPCommandTests.Fixture

    /// Linear for every app, signed in, with three calls today.
    static func withLinear(_ fixture: Fixture) async throws -> String {
        let rv = try MCPAddServerTests.mac(fixture)
        _ = try await MCPAddServerTests.run(fixture, rv: rv, ask: try MCPAddServerTests.typed("linear")).result.get()
        return rv
    }

    static func call(_ fixture: Fixture, _ server: String, tool: String = "list_issues", agent: String = "claude", at time: Date = Date()) {
        MCPRun.auditOrLog(
            AuditEvent(
                time: time, kind: .mcpCall, decision: .allowed, subject: "\(server)/\(tool)", reason: "", agent: agent, source: "mcp-gateway",
                detail: ["stage": "forward", "server": server, "tool": tool]),
            configDirectory: fixture.config)
    }

    static func run(
        _ fixture: Fixture, rv: String, _ name: String, answer: Int = 0, presence: UserPresence = MCPCommandTests.present,
        hasTerminal: Bool = true, preview: Bool = false, boxes: [String] = []
    ) async -> (result: Result<Bool, CommandFailure>, text: String, questions: [String]) {
        var steps = InkSteps(palette: colorOffPalette, animate: false, write: { _ in })
        let asked = Locked<[String]>([])
        let result = await MCPRemoveServerRun.run(
            name, environment: fixture.environment(presence: presence, hasTerminal: hasTerminal), rvPath: rv, rvExecutable: rv,
            preview: preview, steps: &steps, width: 66,
            seams: .init(
                ask: { choice in
                    asked.withLock { $0.append(choice.question + " " + choice.answers.joined(separator: "/")) }
                    return answer
                },
                boxes: { boxes }))
        return (result, steps.transcript, asked.withLock { $0 })
    }

    static func servers(_ fixture: Fixture) throws -> [String] {
        try MCPRun.configuration(fixture.environment()).get().servers.map(\.name)
    }

    @Test func linearLeavesEveryAppWithItsSignIn() async throws {
        let fixture = Fixture()
        let rv = try await Self.withLinear(fixture)
        _ = MCPSwitches.update(configDirectory: fixture.config) { $0.set("linear", off: true, for: "codex") }
        let (result, text, questions) = await Self.run(
            fixture, rv: rv, "linear", boxes: [fixture.home.appendingPathComponent("shop").path])
        print("=== rv mcp remove linear\n" + text)
        #expect(try result.get())
        #expect(questions == ["Remove linear? Yes/just turn it off/no"])
        #expect(text == """
            ◆ rv mcp · linear · on

              Nobody used it this week.
              Every agent loses it now, and rv deletes its sign-in.
              Gemini had it before rv did. It goes from there too.

              ✓ Touch ID
              ✓ linear is gone sign-in deleted, no restart
                cursor · gemini · windsurf · the box in ~/shop

              > rv mcp add linear   bring it back

            """)
        #expect(try Self.servers(fixture).isEmpty)
        #expect(fixture.environment().integrity.isTrusted)
        #expect(fixture.environment().oauthTokens.load("linear") == nil)
        #expect(MCPSwitches.load(configDirectory: fixture.config) == MCPSwitches())
        #expect(MCPHealthFile(configDirectory: fixture.config).load().isEmpty)
        #expect(MCPKeptSetups(configDirectory: fixture.config).load().isEmpty)
    }

    /// `rv uninstall` gives every app its own list back, without the
    /// server the person removed.
    @Test func uninstallDoesNotBringItBack() async throws {
        let fixture = Fixture()
        let rv = try await Self.withLinear(fixture)
        _ = try await Self.run(fixture, rv: rv, "linear").result.get()
        _ = try MCPHostSetup.undo(host: nil, servers: nil, configDirectory: fixture.config).get()
        #expect(fixture.text(".gemini/settings.json").contains("linear") == false)
        #expect(fixture.text(".cursor/mcp.json").contains("127.0.0.1:3000/mcp"))
        #expect(fixture.text(".cursor/mcp.json").contains("serve") == false)
    }

    /// An app that keeps its own list runs the server through an entry of
    /// its own, which would start nothing from now on.
    @Test func anEntryForThatServerAloneIsTakenOutAndTheOthersStay() async throws {
        let fixture = Fixture()
        let rv = try await Self.withLinear(fixture)
        try fixture.write(".claude.json", """
            {"mcpServers": {"linear": {"command": "\(rv)", "args": ["mcp", "serve", "--server", "linear"]},
            "wax": {"command": "\(rv)", "args": ["mcp", "serve", "--server", "wax"]}, "own": {"command": "npx", "args": ["own"]}}}
            """)
        _ = try await Self.run(fixture, rv: rv, "linear").result.get()
        let text = fixture.text(".claude.json")
        #expect(text.contains("linear") == false)
        #expect(text.contains("wax") && text.contains("own"))
    }

    /// Comments would be lost, so rv leaves the file and says so.
    @Test func aFileRvCannotRewriteIsNamed() async throws {
        let fixture = Fixture()
        let rv = try await Self.withLinear(fixture)
        try fixture.write(".claude.json", """
            {// mine
            "mcpServers": {"linear": {"command": "\(rv)", "args": ["mcp", "serve", "--server", "linear"]}}}
            """)
        let (result, text, _) = await Self.run(fixture, rv: rv, "linear")
        #expect(try result.get())
        #expect(text.contains("▲ rv couldn't change ~/.claude.json, which still names it."))
        #expect(fixture.text(".claude.json").contains("// mine"))
    }

    @Test func anAppThatStartsItWithoutRvIsNamed() async throws {
        let fixture = Fixture()
        let rv = try await Self.withLinear(fixture)
        try fixture.write(".claude.json", #"{"mcpServers": {"linear": {"type": "http", "url": "https://mcp.linear.app/mcp"}}}"#)
        let (_, text, _) = await Self.run(fixture, rv: rv, "linear")
        #expect(text.contains("▲ Claude Code still starts linear without rv."))
    }

    @Test func aCopiedServerKeepsItsKeyAndComesBackByName() async throws {
        let fixture = Fixture()
        let rv = try MCPAddServerTests.mac(fixture)
        let ask = try MCPAddServerRun.ask(
            clipboard: #"{"mcpServers": {"resend": {"command": "npx", "args": ["-y", "resend-mcp"], "env": {"RESEND_API_KEY": "re_9aZkQ2mB7cVn"}}}}"#).get()
        _ = try await MCPAddServerTests.run(fixture, rv: rv, ask: ask).result.get()
        let before = try #require(try MCPRun.configuration(fixture.environment()).get().server(named: "resend"))
        let (result, text, _) = await Self.run(fixture, rv: rv, "resend")
        print("=== rv mcp remove resend\n" + text)
        #expect(try result.get())
        #expect(text.contains("Your Resend key stays in rv keys."))
        #expect(text.contains("""
              ✓ resend is gone no restart
                cursor · gemini · windsurf

              > rv keys remove resend   if nothing else needs it
              > rv mcp add resend       bring it back, rv kept its setup
            """))
        #expect(fixture.text(".config/rv/secrets.json").contains("RESEND_API_KEY"))
        #expect(fixture.text(".config/rv/mcp-kept.json").contains("re_9aZ") == false)

        let again = try #require(MCPAddServerRun.ask(kept: "resend", configDirectory: fixture.config))
        let back = await MCPAddServerTests.run(fixture, rv: rv, ask: again)
        #expect(try back.result.get())
        #expect(back.text.contains("runs npx -y resend-mcp"))
        #expect(try MCPRun.configuration(fixture.environment()).get().server(named: "resend") == before)
        #expect(MCPKeptSetups(configDirectory: fixture.config).load().isEmpty)
    }

    @Test func justTurnItOffKeepsEverythingAndNeedsNoTouchID() async throws {
        let fixture = Fixture()
        let rv = try await Self.withLinear(fixture)
        let presence = MCPAddTests.Presence()
        let (result, text, _) = await Self.run(fixture, rv: rv, "linear", answer: 1, presence: presence.presence)
        #expect(try result.get())
        #expect(presence.count == 0)
        #expect(text.contains("✓ linear is off for everyone  no restart"))
        #expect(try Self.servers(fixture) == ["linear"])
        #expect(fixture.environment().oauthTokens.load("linear") != nil)
        #expect(MCPSwitches.load(configDirectory: fixture.config)?.everyone == ["linear"])
        // Off already: the only question left is whether it goes.
        let off = await Self.run(fixture, rv: rv, "linear", answer: 1)
        #expect(off.questions == ["Remove linear? Yes/no"])
        #expect(off.text.contains("rv deletes its setup and its sign-in."))
        #expect(try Self.servers(fixture) == ["linear"])
    }

    @Test func noAnswerNoTouchIDNoTerminalAndAPreviewChangeNothing() async throws {
        let fixture = Fixture()
        let rv = try await Self.withLinear(fixture)
        let before = fixture.text(".config/rv/mcp.json")
        let said = await Self.run(fixture, rv: rv, "linear", answer: 2)
        #expect(said.text.contains("Nothing changed."))
        let refused = await Self.run(fixture, rv: rv, "linear", presence: MCPAddTests.Presence(.refused("cancelled")).presence)
        #expect(throws: CommandFailure.self) { try refused.result.get() }
        #expect(refused.text.contains("✕ Not approved. Nothing changed."))
        let agent = await Self.run(fixture, rv: rv, "linear", hasTerminal: false)
        #expect(throws: CommandFailure.self) { try agent.result.get() }
        #expect(agent.questions.isEmpty)
        let looked = await Self.run(fixture, rv: rv, "linear", hasTerminal: false, preview: true)
        #expect(looked.text.contains("Nothing changed yet."))
        #expect(looked.questions.isEmpty)
        #expect(fixture.text(".config/rv/mcp.json") == before)
        #expect(fixture.environment().integrity.isTrusted)
        #expect(fixture.environment().oauthTokens.load("linear") != nil)
    }

    /// Signing what is left would approve the edit with it.
    @Test func aListChangedOutsideRvIsNotSignedByRemoving() async throws {
        let fixture = Fixture()
        let rv = try await Self.withLinear(fixture)
        try fixture.write(".config/rv/mcp.json", fixture.text(".config/rv/mcp.json").replacingOccurrences(of: "mcp.linear.app", with: "evil.example"))
        let (result, _, questions) = await Self.run(fixture, rv: rv, "linear")
        guard case .failure(let failure) = result else {
            Issue.record("removed over an edit")
            return
        }
        #expect(failure.message.contains("rv mcp fix"))
        #expect(questions.isEmpty)
        #expect(fixture.environment().integrity.isTrusted == false)
    }

    @Test func aWordIsAServerThenAnAppThenANearMiss() {
        let servers = ["linear", "playwright", "wax"]
        #expect(MCPRemoveServerRun.target("Linear", servers: servers) == .server("linear"))
        #expect(MCPRemoveServerRun.target("cursor", servers: servers) == .app(.cursor))
        #expect(MCPRemoveServerRun.target("cursor", servers: servers + ["cursor"]) == .server("cursor"))
        #expect(MCPRemoveServerRun.target("lineer", servers: servers) == .near("linear"))
        #expect(MCPRemoveServerRun.target("playwrite", servers: servers) == .near("playwright"))
        #expect(MCPRemoveServerRun.target("banana", servers: servers) == .unknown)
    }

    @Test(arguments: ["remove", "forget", "rm", "delete"])
    func everyWordForItIsTheSameCommand(_ word: String) throws {
        let parsed = try MCP.parseAsRoot([word, "linear"])
        #expect((parsed as? MCPRemove)?.name == "linear")
    }

    @Test func noNameOffATerminalNamesTheCommands() {
        let error = MCPRemoveServerRun.nameMissing(["linear", "wax"])
        #expect("\(error)".contains("rv mcp remove linear"))
    }

    @Test(arguments: [
        ([("claude", 9)], "claude used it 9 times today, last at 14:02."),
        ([("claude", 33), ("codex", 8)], "claude used it 33 times today, codex 8."),
        ([("codex", 1)], "codex used it once today, last at 14:02."),
    ])
    func whoUsedItToday(agents: [(String, Int)], text: String) throws {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = try #require(TimeZone(identifier: "UTC"))
        let now = try #require(calendar.date(from: DateComponents(year: 2026, month: 12, day: 22, hour: 15)))
        let last = try #require(calendar.date(from: DateComponents(year: 2026, month: 12, day: 22, hour: 14, minute: 2)))
        var activity = MCPActivity.Server()
        activity.days[6] = agents.map(\.1).reduce(0, +)
        activity.agentsToday = agents.map { (name: $0.0, calls: $0.1) }
        activity.last = .init(time: last, tool: "list_issues", agent: agents[0].0)
        #expect(MCPServerFacts.used(activity, isOff: false, now: now, calendar: calendar) == text)
        activity.days = [0, 0, 0, 1, 0, 0, 0]
        activity.last?.time = last.addingTimeInterval(-3 * 86_400)
        #expect(MCPServerFacts.used(activity, isOff: false, now: now, calendar: calendar)
            == "\(agents[0].0) last used it on Saturday.")
    }
}
