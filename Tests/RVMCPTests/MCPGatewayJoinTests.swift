import Foundation
import RVHistory
import Testing
@testable import RVMCP

/// Chris, 21 Dec 2026: a server added while an agent runs reaches it with
/// no restart, and one turned off for an app is gone from that app only.
@Suite("MCP gateway: servers joining and switched off")
struct MCPGatewayJoinTests {
    static func initialize(_ name: String) -> String {
        #"{"jsonrpc":"2.0","id":1,"method":"initialize","params":{"protocolVersion":"2025-06-18","capabilities":{},"clientInfo":{"name":"\#(name)","version":"1"}}}"#
    }
    static let list = #"{"jsonrpc":"2.0","id":"l","method":"tools/list"}"#

    /// `notes` up and serving, under rv's one entry.
    static func serving() -> GatewayHarness {
        var harness = GatewayHarness(MCPConfiguration(servers: [MCPGatewayCoreTests.notes]))
        harness.core.alwaysPrefixes = true
        _ = harness.ready()
        return harness
    }

    static func answerInitialize(_ harness: inout GatewayHarness, _ outputs: [MCPGatewayOutput], _ server: String) -> [MCPGatewayOutput] {
        harness.core.handle(.upstream(
            server: server, message: MCPGatewayDeadlineTests.answer(outputs.sent("initialize").first?["id"] ?? .null)))
    }

    static func tools(_ harness: inout GatewayHarness, _ outputs: [MCPGatewayOutput], _ server: String, _ tool: String) -> [MCPGatewayOutput] {
        let id = outputs.sent("tools/list").first?["id"]?.intValue ?? -1
        return harness.upstream(server, #"{"jsonrpc":"2.0","id":\#(id),"result":{"tools":[{"name":"\#(tool)","inputSchema":{"type":"object"}}]}}"#)
    }

    @Test func aServerJoinsWhileTheAgentRuns() {
        var harness = Self.serving()
        var both = MCPConfiguration(servers: [MCPGatewayCoreTests.notes, MCPGatewayCoreTests.github])
        both.defaultDecision = harness.core.configuration.defaultDecision
        #expect(harness.core.adopt(both).isEmpty)
        let joined = harness.core.join(.init(definition: MCPGatewayCoreTests.github))
        #expect(joined.listChanged == 0)
        // The agent's own work goes on meanwhile.
        #expect(harness.client(Self.list).toUpstream.map(\.0) == ["notes"])
        let answered = Self.answerInitialize(&harness, joined, "github")
        let ready = Self.tools(&harness, answered, "github", "list_issues")
        #expect(ready.listChanged == 1)
        #expect(ready.logs.contains { $0.contains("github joined") })
        #expect(Set(harness.client(Self.list).toUpstream.map(\.0)) == ["notes", "github"])
    }

    /// A box's last entry starts with nothing to serve and waits.
    @Test func anEntryWithNoServersYetAnswersAndTakesTheFirstOne() {
        var harness = GatewayHarness(MCPConfiguration(servers: []))
        harness.core.alwaysPrefixes = true
        #expect(harness.ready().sent("initialize").isEmpty)
        #expect(harness.client(Self.initialize("claude-code")).toClient.first?["result"]?["serverInfo"] != nil)
        #expect(harness.client(Self.list).toClient.first?["result"]?["tools"]?.arrayValue?.isEmpty == true)
        _ = harness.core.adopt(MCPConfiguration(servers: [MCPGatewayCoreTests.github]))
        let joined = harness.core.join(.init(definition: MCPGatewayCoreTests.github))
        let answered = Self.answerInitialize(&harness, joined, "github")
        #expect(Self.tools(&harness, answered, "github", "list_issues").listChanged == 1)
    }

    @Test func aRunningServerIsNotJoinedAgain() {
        var harness = Self.serving()
        #expect(harness.core.join(.init(definition: MCPGatewayCoreTests.notes)).isEmpty)
    }

    /// Docker opened: the server that would not start is started again.
    @Test func aServerThatWasDownJoinsAgain() {
        var harness = Self.serving()
        _ = harness.core.handle(.upstreamExited(server: "notes"))
        _ = harness.core.leave("notes")
        #expect(harness.core.downServers == ["notes"])
        #expect(harness.core.join(.init(definition: MCPGatewayCoreTests.notes)).sent("initialize").count == 1)
        #expect(harness.core.downServers.isEmpty)
    }

    @Test func aChangedSetupNamesTheServerToStartAgain() {
        var harness = Self.serving()
        var notes = MCPGatewayCoreTests.notes
        notes.environment["MODE"] = "new"
        #expect(harness.core.adopt(MCPConfiguration(servers: [notes])) == ["notes"])
        #expect(harness.core.upstreams["notes"]?.definition == notes)
    }

    @Test func aServerOffForCodexIsGoneForCodexAlone() {
        for (client, off) in [("codex-mcp-client", true), ("claude-code", false)] {
            var harness = Self.serving()
            harness.core.isOff = { server, app in server == "notes" && app == "codex" }
            _ = harness.client(Self.initialize(client))
            #expect(harness.client(Self.list).toUpstream.isEmpty == off)
            let called = harness.client(
                #"{"jsonrpc":"2.0","id":9,"method":"tools/call","params":{"name":"notes__read","arguments":{}}}"#)
            let refused = called.toClient.first?["result"]?["content"]?.arrayValue?.first?["text"]?.stringValue
            #expect((refused?.contains("rv mcp notes on") == true) == off)
        }
    }

    /// `rv mcp remove notes` while an agent waits for it: the call it has
    /// is answered, a new one is refused in words the agent can pass on.
    @Test func aServerThatIsLeavingFinishesItsCallAndTakesNoMore() {
        var harness = Self.serving()
        _ = harness.client(Self.initialize("claude-code"))
        let called = harness.client(#"{"jsonrpc":"2.0","id":9,"method":"tools/call","params":{"name":"notes__read","arguments":{}}}"#)
        let id = called.sent("tools/call").first?["id"]?.intValue ?? -1
        #expect(harness.core.isAnswering("notes"))
        _ = harness.core.startLeaving("notes")
        #expect(harness.client(Self.list).toUpstream.isEmpty)
        let refused = harness.client(#"{"jsonrpc":"2.0","id":10,"method":"tools/call","params":{"name":"notes__read","arguments":{}}}"#)
        #expect(refused.toUpstream.isEmpty)
        let said = refused.toClient.first?["result"]?["content"]?.arrayValue?.first?["text"]?.stringValue
        #expect(said?.contains("your user removed notes") == true)
        let answer = harness.upstream("notes", #"{"jsonrpc":"2.0","id":\#(id),"result":{"content":[{"type":"text","text":"hi"}]}}"#)
        #expect(answer.toClient.first?["id"]?.intValue == 9)
        #expect(harness.core.isAnswering("notes") == false)
        // Put back before it had gone, it is there again.
        _ = harness.core.stay("notes")
        #expect(harness.client(Self.list).toUpstream.map(\.0) == ["notes"])
    }

    @Test func everyCallNamesTheAppThatAsked() {
        var harness = Self.serving()
        _ = harness.client(Self.initialize("codex-mcp-client"))
        harness.core.isOff = { _, _ in true }
        let called = harness.client(
            #"{"jsonrpc":"2.0","id":9,"method":"tools/call","params":{"name":"notes__read","arguments":{}}}"#)
        let records = called.compactMap { if case .audit(let record) = $0 { record } else { nil } }
        #expect(records.map(\.client) == ["codex"])
        #expect(records.first?.auditEvent().agent == "codex")
    }

    @Test(arguments: [
        ("claude-code", "claude"), ("claude-ai", "claude desktop"), ("codex-mcp-client", "codex"), ("cursor-vscode", "cursor"),
        ("gemini-cli-mcp-client", "gemini"), ("My\u{1B}[2J Tool", "my2j tool"), ("\u{1B}", nil),
    ] as [(String, String?)])
    func clientNamesAreRvsWords(raw: String, word: String?) {
        #expect(MCPClientName.word(raw) == word)
    }
}

@Suite("MCP switches")
struct MCPSwitchesTests {
    let folder = FileManager.default.temporaryDirectory.appendingPathComponent("rv-switches-\(UUID().uuidString)")

    @Test func offForOneAppThenEveryoneThenOn() {
        defer { try? FileManager.default.removeItem(at: folder) }
        #expect(MCPSwitches.load(configDirectory: folder) == MCPSwitches())
        #expect(MCPSwitches.update(configDirectory: folder) { $0.set("playwright", off: true, for: "codex") })
        var read = MCPSwitches.load(configDirectory: folder)
        #expect(read?.isOff("playwright", for: "codex") == true)
        #expect(read?.isOff("playwright", for: "claude") == false)
        #expect(read?.isOff("playwright", for: nil) == false)
        #expect(MCPSwitches.update(configDirectory: folder) { $0.set("playwright", off: true, for: nil) })
        read = MCPSwitches.load(configDirectory: folder)
        #expect(read?.isOff("playwright", for: "claude") == true)
        // On for everyone means everyone, Codex too.
        #expect(MCPSwitches.update(configDirectory: folder) { $0.set("playwright", off: false, for: nil) })
        #expect(MCPSwitches.load(configDirectory: folder) == MCPSwitches())
    }

    /// Chris, 23 Dec 2026: what controls the Mac is off in every box until
    /// it is turned on for one folder's.
    @Test func onForOneFoldersBoxAndNoOther() {
        defer { try? FileManager.default.removeItem(at: folder) }
        let shop = "/Users/me/code/shop"
        #expect(MCPSwitches.update(configDirectory: folder) { $0.set("open-computer-use", on: true, inBoxOf: shop) })
        // A later switch keeps it.
        #expect(MCPSwitches.update(configDirectory: folder) { $0.set("wax", off: true, for: nil) })
        #expect(MCPSwitches.load(configDirectory: folder)?.boxes == [shop: ["open-computer-use"]])
        #expect(MCPSwitches.update(configDirectory: folder) { $0.set("open-computer-use", on: false, inBoxOf: shop) })
        #expect(MCPSwitches.load(configDirectory: folder) == MCPSwitches(everyone: ["wax"]))
    }

    @Test func aFileThatIsNotOneIsNotEverythingOn() throws {
        defer { try? FileManager.default.removeItem(at: folder) }
        _ = MCPSwitches.update(configDirectory: folder) { $0.set("wax", off: true, for: nil) }
        try Data("nonsense".utf8).write(to: MCPSwitches.fileURL(folder))
        #expect(MCPSwitches.load(configDirectory: folder) == nil)
    }
}
