import Foundation
import RVDomain
import RVIsolation
import RVMCP
import RVTheme
import Synchronization
import Testing
@testable import RVCLI

/// `rv mcp add linear` and `rv mcp add` on a copied setup, end to end in a
/// temporary HOME with presence, sign-in and the answer check injected.
@Suite("rv mcp add, one server")
struct MCPAddServerTests {
    static let tokens = MCPOAuthTokens(
        accessToken: "tok-1", tokenEndpoint: URL(string: "https://mcp.linear.app/token")!, clientID: "c", resource: "https://mcp.linear.app/mcp")

    static func run(
        _ fixture: MCPCommandTests.Fixture, rv: String, ask: MCPAddServerRun.Ask, presence: UserPresence = MCPCommandTests.present,
        hasTerminal: Bool = true, check: @escaping @Sendable (String) -> MCPAnswer = { _ in .answers(tools: 3) },
        signIn: @escaping @Sendable (String) -> Result<MCPOAuthTokens, CommandFailure> = { _ in .success(tokens) },
        boxes: [String] = []
    ) async -> (result: Result<Bool, CommandFailure>, text: String) {
        var steps = InkSteps(palette: colorOffPalette, animate: false, write: { _ in })
        let seams = MCPAddServerRun.Seams(
            signIn: { name, configuration, _ in
                configuration.server(named: name) == nil ? .failure(CommandFailure("not planned")) : signIn(name)
            },
            check: { servers in Dictionary(uniqueKeysWithValues: servers.map { ($0.name, check($0.name)) }) },
            wipe: { true }, boxes: { boxes })
        let result = await MCPAddServerRun.run(
            MCPAddServerRun.Request(ask: ask, project: nil, rvPath: rv, rvExecutable: rv),
            environment: fixture.environment(presence: presence, hasTerminal: hasTerminal), steps: &steps, width: 66, seams: seams)
        return (result, steps.transcript)
    }

    static func typed(_ word: String) throws -> MCPAddServerRun.Ask {
        try #require(MCPAddServerRun.ask(typed: word)).get()
    }

    /// Three apps, each with a server of its own.
    static func mac(_ fixture: MCPCommandTests.Fixture) throws -> String {
        let rv = try MCPAddTests.rv(fixture)
        try fixture.write(".cursor/mcp.json", #"{"mcpServers": {"wax": {"url": "http://127.0.0.1:3000/mcp"}}}"#)
        try fixture.write(".codeium/windsurf/mcp_config.json", #"{"mcpServers": {}}"#)
        try fixture.write(".gemini/settings.json", #"{"mcpServers": {"linear": {"url": "https://mcp.linear.app/mcp"}}}"#)
        return rv
    }

    /// `rv uninstall` runs this undo: every app has its own list again.
    @Test func uninstallHandsEveryAppItsListBack() async throws {
        let fixture = MCPCommandTests.Fixture()
        let rv = try Self.mac(fixture)
        let files = [".cursor/mcp.json", ".codeium/windsurf/mcp_config.json", ".gemini/settings.json"]
        func lists() throws -> [NSDictionary] {
            try files.map { try #require(try JSONSerialization.jsonObject(with: Data(fixture.text($0).utf8)) as? NSDictionary) }
        }
        let before = try lists()
        let (result, _) = await Self.run(fixture, rv: rv, ask: try Self.typed("linear"))
        #expect(try result.get())
        #expect(try lists() != before)
        #expect(MCPHostSetup.adoptedRecords(configDirectory: fixture.config).isEmpty == false)
        _ = try MCPHostSetup.undo(host: nil, servers: nil, configDirectory: fixture.config).get()
        #expect(try lists() == before)
    }

    @Test func linearByNameSignsInOnceAndReachesEveryApp() async throws {
        let fixture = MCPCommandTests.Fixture()
        let rv = try Self.mac(fixture)
        let presence = MCPAddTests.Presence()
        let (result, text) = await Self.run(
            fixture, rv: rv, ask: try Self.typed("linear"), presence: presence.presence,
            boxes: [fixture.home.appendingPathComponent("shop").path])
        print("=== rv mcp add linear\n" + text)
        #expect(try result.get())
        #expect(presence.count == 1)
        #expect(text == """

              ✓ Linear's own server  mcp.linear.app
              ✓ Signed in, in your browser
              ✓ Touch ID
              ✓ Every agent has it now
                cursor · gemini · windsurf · the box in ~/shop
                restart cursor, gemini and windsurf once, the last time a new server needs it

              > Ask any of them: what's on my list in Linear?

            """)
        let environment = fixture.environment()
        let server = try #require(try MCPRun.configuration(environment).get().server(named: "linear"))
        #expect(server.tools.allow == ["*"])
        #expect(environment.oauthTokens.load("linear") != nil)
        // The app that had its own Linear has it once, through rv; another
        // app's own server stays as it was.
        #expect(fixture.text(".gemini/settings.json").contains("mcp.linear.app") == false)
        #expect(fixture.text(".cursor/mcp.json").contains("127.0.0.1:3000/mcp"))
        #expect(MCPHealthFile(configDirectory: fixture.config).load() == ["linear": .up])

        let again = await Self.run(fixture, rv: rv, ask: try Self.typed("linear"), presence: presence.presence)
        #expect(try again.result.get())
        #expect(again.text.contains("already have linear"))
        #expect(presence.count == 1)
    }

    @Test func aCopiedSetupKeepsItsKeyAndCallsOnlyItsOwnSite() async throws {
        let fixture = MCPCommandTests.Fixture()
        let rv = try Self.mac(fixture)
        let ask = try MCPAddServerRun.ask(
            clipboard: #"{"mcpServers": {"resend": {"command": "npx", "args": ["-y", "resend-mcp"], "env": {"RESEND_API_KEY": "re_9aZkQ2mB7cVn"}}}}"#).get()
        let (result, text) = await Self.run(fixture, rv: rv, ask: ask)
        print("=== rv mcp add (copied)\n" + text)
        #expect(try result.get())
        #expect(text.contains("✓ resend  and the key inside it\n    runs npx -y resend-mcp"))
        #expect(text.contains("✓ Key moved to rv keys clipboard wiped"))
        let server = try #require(try MCPRun.configuration(fixture.environment()).get().server(named: "resend"))
        #expect(server.secrets == ["RESEND_API_KEY": "RESEND_API_KEY"])
        #expect(server.sandbox?.enforcement == .audit || server.sandbox?.hosts.contains("api.resend.com") == true)
        for path in [".config/rv/mcp.json", ".config/rv/secrets.json", ".cursor/mcp.json"] {
            #expect(fixture.text(path).contains("re_9aZkQ2mB7cVn") == false, "\(path)")
        }
        #expect(text.contains("re_9aZ") == false)
    }

    @Test func aMissingKeyIsNamedAndTheServerIsStillAdded() async throws {
        let fixture = MCPCommandTests.Fixture()
        let rv = try Self.mac(fixture)
        let (result, text) = await Self.run(fixture, rv: rv, ask: try Self.typed("perplexity"))
        print("=== rv mcp add perplexity (no key)\n" + text)
        #expect(try result.get() == false)
        #expect(text.contains("▲ perplexity needs your Perplexity key, then it starts on its own"))
        #expect(text.contains("> rv keys add perplexity"))
        #expect(try MCPRun.configuration(fixture.environment()).get().server(named: "perplexity")?.secrets
            == ["PERPLEXITY_API_KEY": "PERPLEXITY_API_KEY"])
    }

    @Test func noSignInNoTouchIDAndNoTerminalChangeNothing() async throws {
        let fixture = MCPCommandTests.Fixture()
        let rv = try Self.mac(fixture)
        let before = fixture.text(".cursor/mcp.json")
        let presence = MCPAddTests.Presence()
        let ask = try Self.typed("linear")
        let signedOut = await Self.run(
            fixture, rv: rv, ask: ask, presence: presence.presence, signIn: { _ in .failure(CommandFailure("closed")) })
        #expect(throws: CommandFailure.self) { try signedOut.result.get() }
        #expect(presence.count == 0)
        let refused = await Self.run(fixture, rv: rv, ask: ask, presence: MCPAddTests.Presence(.refused("cancelled")).presence)
        #expect(refused.text.contains("Not approved. Nothing changed."))
        let agent = await Self.run(fixture, rv: rv, ask: ask, presence: presence.presence, hasTerminal: false)
        #expect(throws: CommandFailure.self) { try agent.result.get() }
        #expect(presence.count == 0)
        #expect(fixture.text(".cursor/mcp.json") == before)
        #expect(fixture.environment().oauthTokens.load("linear") == nil)
        #expect(FileManager.default.fileExists(atPath: fixture.config.appendingPathComponent("mcp.json").path) == false)
    }

    @Test func anotherServerUnderATakenNameGetsItsOwn() async throws {
        let fixture = MCPCommandTests.Fixture()
        let rv = try Self.mac(fixture)
        _ = await Self.run(fixture, rv: rv, ask: try Self.typed("npx -y @acme/linear"))
        let (result, _) = await Self.run(fixture, rv: rv, ask: try Self.typed("linear"))
        #expect(try result.get())
        let names = try MCPRun.configuration(fixture.environment()).get().servers.map(\.name)
        #expect(names == ["linear", "linear-2"])
    }

    @Test func aBlankPathStopsBeforeAnything() async throws {
        let fixture = MCPCommandTests.Fixture()
        let rv = try Self.mac(fixture)
        let ask = try Self.typed("npx -y @modelcontextprotocol/server-filesystem /path/to/dir")
        let (result, _) = await Self.run(fixture, rv: rv, ask: ask)
        guard case .failure(let failure) = result else {
            Issue.record("a blank path was taken")
            return
        }
        #expect(failure.message.contains("a blank to fill in: /path/to/dir"))
    }

    @Test func appsAndUnknownWordsAreNotServers() throws {
        #expect(MCPAddServerRun.ask(typed: "codex") == nil)
        #expect(MCPAddServerRun.ask(typed: "lineer") == nil)
        #expect(MCPAddServerText.unknown("lineer", ink: Ink(colorOffPalette), width: 66).contains("linear · notion"))
        // Every name on the list resolves to itself.
        for known in MCPKnownServers.all { #expect(try Self.typed(known.name).known == known) }
    }
}
