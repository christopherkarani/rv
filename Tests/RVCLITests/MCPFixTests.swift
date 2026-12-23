import Foundation
import RVDomain
import RVIsolation
import RVMCP
import RVTheme
import Synchronization
import Testing
@testable import RVCLI

/// `rv mcp fix` end to end in a temporary HOME shaped like Chris's Mac on
/// 21 Dec 2026: eight app entries that run rv for a server rv no longer
/// has. Presence, the answer check and the question are injected.
@Suite("rv mcp fix")
struct MCPFixTests {
    static func served(_ rv: String, _ name: String) -> String {
        #""\#(name)": {"command": "\#(rv)", "args": ["mcp", "serve", "--server", "\#(name)"]}"#
    }

    /// Cursor, Windsurf, OpenCode and Gemini as they were, with the copies
    /// that were really there.
    static func brokenMac(_ fixture: MCPCommandTests.Fixture) throws -> String {
        let rv = try MCPAddTests.rv(fixture)
        try fixture.write(".cursor/mcp.json", "{\"mcpServers\": {\(served(rv, "wax"))}}")
        try fixture.write(".cursor/mcp.json.waxbak", #"{"mcpServers": {"wax": {"url": "http://127.0.0.1:3000/mcp"}}}"#)
        let windsurf = ["memory", "puppeteer", "sequential-thinking", "perplexity-ask"].map { served(rv, $0) }
        try fixture.write(".codeium/windsurf/mcp_config.json", "{\"mcpServers\": {\(windsurf.joined(separator: ", "))}}")
        let opencode = ["waxmcp", "open-computer-use"].map { name in
            #""\#(name)": {"type": "local", "command": ["\#(rv)", "mcp", "serve", "--server", "\#(name)"]}"#
        }
        try fixture.write(".config/opencode/opencode.json", "{\"mcp\": {\(opencode.joined(separator: ", "))}}")
        try fixture.write(".config/opencode/opencode.json.rv-backup-20261208T153923Z", #"""
            {"mcp": {
              "waxmcp": {"type": "remote", "url": "http://127.0.0.1:3000/mcp"},
              "open-computer-use": {"type": "local", "command": ["open-computer-use", "mcp"]}
            }}
            """#)
        try fixture.write(".gemini/settings.json", "{\"mcpServers\": {\(served(rv, "MCP_DOCKER"))}}")
        try fixture.write(".gemini/settings.json.bak", #"{"mcpServers": {"MCP_DOCKER": {"command": "docker", "args": ["mcp", "gateway", "run"]}}}"#)
        // `rv secrets` still keeps the Perplexity key.
        try fixture.write(".config/rv/secrets.json", #"""
            {"version": 1, "secrets": [{"name": "PERPLEXITY_API_KEY", "source": {"keychain": {"service": "rv.secrets", "account": "PERPLEXITY_API_KEY"}}, "delivery": {"environment": {}}}]}
            """#)
        return rv
    }

    static func run(
        _ fixture: MCPCommandTests.Fixture, rv: String, presence: UserPresence = MCPCommandTests.present,
        hasTerminal: Bool = true, preview: Bool = false, answers: [Int] = [0], palette: Palette = colorOffPalette,
        check: @escaping @Sendable (String) -> MCPAnswer = { $0 == "MCP_DOCKER" ? .needsDocker : .answers(tools: 3) },
        signIn: @escaping @Sendable (String) async -> Result<Void, CommandFailure> = { _ in .failure(CommandFailure("no")) },
        server: String? = nil
    ) async -> (result: Result<Bool, CommandFailure>, text: String, asked: [String]) {
        var steps = InkSteps(palette: palette, animate: false, write: { _ in })
        let left = Mutex(answers)
        let asked = Mutex<[String]>([])
        let seams = MCPFixRun.Seams(
            ask: { choice in
                asked.withLock { $0.append(choice.question) }
                return left.withLock { $0.isEmpty ? choice.answers.count - 1 : $0.removeFirst() }
            },
            check: { servers in Dictionary(uniqueKeysWithValues: servers.map { ($0.name, check($0.name)) }) },
            signIn: signIn)
        let result = await MCPFixRun.run(
            MCPFixRun.Request(server: server, project: nil, rvPath: rv, rvExecutable: rv, preview: preview),
            environment: fixture.environment(presence: presence, hasTerminal: hasTerminal), steps: &steps, width: 66, seams: seams)
        return (result, steps.transcript, asked.withLock { $0 })
    }

    @Test func theMacOf21DecemberComesBackBehindOneTouchID() async throws {
        let fixture = MCPCommandTests.Fixture()
        let rv = try Self.brokenMac(fixture)
        let presence = MCPAddTests.Presence()
        let (result, text, asked) = await Self.run(fixture, rv: rv, presence: presence.presence)
        print("=== rv mcp fix\n" + text)
        #expect(try result.get() == false)
        #expect(asked == ["Put them back for every agent?"])
        #expect(presence.count == 1)
        #expect(text == """
            ◆ rv mcp fix · 8 can't start

              ✓ Found 4 original setups
                wax · waxmcp · open-computer-use · MCP_DOCKER
              ▲ 4 from Windsurf have no copy, so rv uses their standard
                packages: memory · puppeteer · sequential-thinking ·
                perplexity-ask, with your kept Perplexity key

              ✓ Touch ID
              ✓ 6 of 7 servers answer  wax and waxmcp are now one
              ▲ MCP_DOCKER needs Docker open
                rv tries again when it is

            """)
        // Every app now has the one rv entry and no broken ones.
        for path in [".cursor/mcp.json", ".codeium/windsurf/mcp_config.json", ".config/opencode/opencode.json", ".gemini/settings.json"] {
            #expect(fixture.text(path).contains("--server") == false, "\(path)")
            #expect(fixture.text(path).contains("\"rv\""), "\(path)")
        }
        let configuration = try MCPRun.configuration(fixture.environment()).get()
        #expect(Set(configuration.servers.map(\.name))
            == ["wax", "memory", "puppeteer", "sequential-thinking", "perplexity-ask", "open-computer-use", "MCP_DOCKER"])
        #expect(configuration.servers.allSatisfy { $0.tools.allow == ["*"] && $0.tools.ask.isEmpty })
        let perplexity = try #require(configuration.server(named: "perplexity-ask"))
        #expect(perplexity.secrets == ["PERPLEXITY_API_KEY": "PERPLEXITY_API_KEY"])
        #expect(perplexity.args == ["-y", "@perplexity-ai/mcp-server"])

        // Running it again finds nothing broken, and uninstall/remove gives
        // each app what it ran before, never the broken entry.
        let again = await Self.run(fixture, rv: rv, check: { _ in .answers(tools: 1) })
        #expect(try again.result.get())
        #expect(again.text.contains("All 7 servers answer"))
        _ = try await MCPAdoptRun.remove(
            hosts: nil, typed: nil, preview: false, environment: fixture.environment(), show: { _ in }).get()
        #expect(fixture.text(".cursor/mcp.json").contains("127.0.0.1:3000/mcp"))
        #expect(fixture.text(".codeium/windsurf/mcp_config.json").contains("server-memory"))
        #expect(fixture.text(".gemini/settings.json").contains("docker"))
        #expect(fixture.text(".config/opencode/opencode.json").contains("open-computer-use"))
        #expect(fixture.text(".cursor/mcp.json").contains("serve") == false)
    }

    @Test func noLeavesEverythingAsItWasAndShowEachSaysWhatRuns() async throws {
        let fixture = MCPCommandTests.Fixture()
        let rv = try Self.brokenMac(fixture)
        let before = fixture.text(".cursor/mcp.json")
        let presence = MCPAddTests.Presence()
        let (result, text, _) = await Self.run(fixture, rv: rv, presence: presence.presence, answers: [1, 2])
        print("=== rv mcp fix · show each\n" + text)
        #expect(try result.get() == false)
        #expect(presence.count == 0)
        #expect(text.contains("open-computer-use mcp"))
        #expect(text.contains("the same server as wax"))
        #expect(text.contains("Nothing changed."))
        #expect(fixture.text(".cursor/mcp.json") == before)
        #expect(FileManager.default.fileExists(atPath: fixture.config.appendingPathComponent("mcp.json").path) == false)
    }

    @Test func aRefusedTouchIDChangesNothing() async throws {
        let fixture = MCPCommandTests.Fixture()
        let rv = try Self.brokenMac(fixture)
        let before = fixture.text(".cursor/mcp.json")
        let (result, text, _) = await Self.run(
            fixture, rv: rv, presence: MCPAddTests.Presence(.refused("cancelled")).presence)
        guard case .failure = result else { Issue.record("went on without Touch ID"); return }
        #expect(text.contains("✕ Not approved. Nothing changed."))
        #expect(fixture.text(".cursor/mcp.json") == before)
    }

    @Test func anAgentIsRefusedBeforeAnythingIsRead() async throws {
        let fixture = MCPCommandTests.Fixture()
        let rv = try Self.brokenMac(fixture)
        let (result, text, asked) = await Self.run(fixture, rv: rv, hasTerminal: false)
        guard case .failure(let failure) = result else { Issue.record("an agent got through"); return }
        #expect(failure.message.contains("> rv mcp fix"))
        #expect(text.isEmpty && asked.isEmpty)
    }

    @Test func previewChangesNothingAndAsksNobody() async throws {
        let fixture = MCPCommandTests.Fixture()
        let rv = try Self.brokenMac(fixture)
        let before = fixture.text(".gemini/settings.json")
        let (_, text, asked) = await Self.run(fixture, rv: rv, hasTerminal: false, preview: true)
        #expect(asked.isEmpty)
        #expect(text.contains("> Put them back: rv mcp fix"))
        #expect(fixture.text(".gemini/settings.json") == before)
    }

    @Test func anEditedServerListIsTrustedAgainAfterAYes() async throws {
        let fixture = MCPCommandTests.Fixture()
        let rv = try Self.brokenMac(fixture)
        _ = await Self.run(fixture, rv: rv)
        // Edited outside rv: the signature no longer matches.
        let url = fixture.config.appendingPathComponent("mcp.json")
        let text = try String(contentsOf: url, encoding: .utf8)
        try Data((text + "\n").utf8).write(to: url)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
        let (result, shown, asked) = await Self.run(fixture, rv: rv, check: { _ in .answers(tools: 1) })
        print("=== rv mcp fix · edited outside\n" + shown)
        #expect(asked == ["Use the list as it is now?"])
        #expect(try result.get())
        #expect(shown.contains("▲ rv's server list was changed outside rv, so all 7 wait"))
        #expect(shown.contains("All 7 servers answer"))
        #expect(fixture.environment().integrity == .trusted)
    }

    @Test func aRunOutSignInIsSignedInAgain() async throws {
        let fixture = MCPCommandTests.Fixture()
        let rv = try Self.brokenMac(fixture)
        let signedIn = Mutex(false)
        let (_, text, _) = await Self.run(
            fixture, rv: rv,
            check: { name in name == "wax" && signedIn.withLock({ $0 }) == false ? .needsSignIn : .answers(tools: 1) },
            signIn: { _ in signedIn.withLock { $0 = true }; return .success(()) })
        #expect(text.contains("✓ Signed in to wax, in your browser"))
        #expect(text.contains("All 7 servers answer"))
    }

    /// `rv mcp fix wax` looks at wax alone, and signs in to it.
    @Test func oneNamedServerIsFixedAlone() async throws {
        let fixture = MCPCommandTests.Fixture()
        let rv = try Self.brokenMac(fixture)
        _ = await Self.run(fixture, rv: rv)
        let signedIn = Mutex(false)
        let (result, text, asked) = await Self.run(
            fixture, rv: rv,
            check: { name in
                if name != "wax" { Issue.record("asked \(name) too") }
                return signedIn.withLock { $0 } ? .answers(tools: 26) : .needsSignIn
            },
            signIn: { _ in signedIn.withLock { $0 = true }; return .success(()) }, server: "wax")
        print("=== rv mcp fix wax\n" + text)
        #expect(try result.get())
        #expect(asked.isEmpty)
        #expect(text.hasPrefix("\n  ✓"))
        #expect(text.contains("✓ Signed in to wax, in your browser"))
        #expect(text.contains("✓ It answers  26 tools"))
        #expect(text.hasSuffix("  > rv mcp\n"))
        let unknown = await Self.run(fixture, rv: rv, server: "nothing")
        guard case .failure(let failure) = unknown.result else { Issue.record("fixed a server rv has not"); return }
        #expect(failure.message.contains("rv has no server called nothing"))
    }

    @Test func theAnswerIsReadFromWhatServeSaid() {
        let docker = MCPServerDefinition(name: "d", command: "/usr/local/bin/docker", args: ["mcp"])
        #expect(MCPAnswerCheck.answer(docker, tools: 0, refusal: nil, said: ["[rv mcp] MCP server d exited"]) == .needsDocker)
        let notes = MCPServerDefinition(name: "n", command: "notes")
        #expect(MCPAnswerCheck.answer(notes, tools: 4, refusal: nil, said: ["[rv mcp] MCP server n exited"]) == .answers(tools: 4))
        #expect(MCPAnswerCheck.answer(notes, tools: 0, refusal: nil, said: []) == .answers(tools: 0))
        #expect(MCPAnswerCheck.answer(notes, tools: nil, refusal: nil, said: ["[rv mcp] could not start MCP server n: no such file"])
            == .silent("could not start MCP server n: no such file"))
        let linear = MCPServerDefinition(name: "l", remote: MCPRemoteServer(url: URL(string: "https://mcp.linear.app/mcp")!))
        #expect(MCPAnswerCheck.answer(linear, tools: 0, refusal: nil, said: ["[rv mcp] MCP server l failed to initialize: HTTP 401"])
            == .needsSignIn)
    }

    /// The check talks to a real child the way an app does.
    @Test func theCheckAsksAChildProcessForItsTools() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("rv-answer-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let rv = folder.appendingPathComponent("rv")
        try Data(#"""
            #!/bin/sh
            [ "$1 $2 $3 $4" = "mcp serve --server notes" ] || exit 3
            while read -r line; do case "$line" in
              *'"tools/list"'*) echo '{"jsonrpc":"2.0","id":2,"result":{"tools":[{"name":"rv_search_tools"},{"name":"rv_call_tool"}]}}';;
              *'"tools/call"'*) echo '{"jsonrpc":"2.0","id":3,"result":{"structuredContent":{"tools":[],"total":12}}}';;
            esac; done
            """#.utf8).write(to: rv)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: rv.path)
        let check = MCPAnswerCheck(executable: rv.path, timeout: 10)
        #expect(check.ask(MCPServerDefinition(name: "notes", command: "notes")) == .answers(tools: 12))
        guard case .silent = check.ask(MCPServerDefinition(name: "other", command: "notes")) else {
            Issue.record("a child that left was called working")
            return
        }
    }

    @Test func theQuestionMovesAndAnswers() {
        let choice = InkChoice(ink: Ink(colorOffPalette), question: "Keep all 9?", answers: ["Yes", "let me pick", "no"])
        #expect(choice.line(selected: 0) == "  Keep all 9?  Yes  let me pick · no")
        #expect(choice.apply(.right, selected: 0).selected == 1)
        #expect(choice.apply(.left, selected: 0).selected == 2)
        #expect(choice.apply(.letter("n"), selected: 0).selected == 2)
        #expect(choice.apply(.enter, selected: 1) == (1, true))
        #expect(choice.apply(.cancel, selected: 0) == (2, true))
        #expect(InkChoice.key([27, 91, 67]) == .right)
        #expect(InkChoice.key([27]) == .cancel)
    }
}
