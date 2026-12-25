import Foundation
import Testing
import RVIsolation
@testable import RVMCP
@testable import RVSecrets

/// `rv mcp add` by default: one `rv` entry per app, serving every server.
/// Pure tests: snapshots in memory, nothing written.
@Suite("MCP one rv entry per app")
struct MCPOneEntryTests {
    private let home = URL(fileURLWithPath: "/home/u")
    private let configuration = MCPConfiguration(servers: [
        MCPServerDefinition(name: "wax", command: "wax-mcp"),
        MCPServerDefinition(name: "notes", command: "uvx", args: ["notes-mcp"]),
    ])

    private func snapshot(_ file: MCPHostFile, _ text: String?) -> MCPHostSnapshot {
        MCPHostSnapshot(
            file: file, state: MCPFileState(contents: text.map { .data(Data($0.utf8)) } ?? .missing, isSymbolicLink: false))
    }

    private func file(_ host: MCPHost) -> MCPHostFile {
        MCPHostFile.all(home: home, project: nil, environment: [:]).first { $0.host == host && $0.scope == .user }!
    }

    private func plan(_ snapshots: [MCPHostSnapshot], names: Set<String>, entry: Set<String>) -> Result<MCPSetupPlan, MCPSetupError> {
        MCPHostSetup.plan(
            snapshots: snapshots, manifest: [], configuration: configuration, servers: names, rvPath: "/opt/rv",
            oneEntry: entry)
    }

    @Test func aJSONAppGetsOneEntryAndLosesTheServersRvRuns() throws {
        let cursor = file(.cursor)
        let text = """
            {"mcpServers": {
              "wax": {"command": "wax-mcp"},
              "old": {"command": "/opt/rv", "args": ["mcp", "serve", "--server", "notes"]},
              "mine": {"command": "my-mcp"}
            }}
            """
        let planned = try plan([snapshot(cursor, text)], names: ["wax"], entry: [cursor.path.path]).get()
        #expect(planned.writes.count == 1)
        let written = try JSONValue.parse(planned.writes[0].data, maximumDepth: 64)
        let servers = try #require(written["mcpServers"]?.objectValue)
        // wax (now rv's) and the older one-server rv entry are out; the
        // server rv was not asked to take stays; rv's one entry is in.
        #expect(servers.keys == ["mine", "rv"])
        #expect(servers["rv"] == .object(["command": .string("/opt/rv"), "args": .array([.string("mcp"), .string("serve")])]))
        #expect(planned.writes[0].records.map(\.name) == ["wax", "old", "rv"])
        #expect(planned.writes[0].records.last?.original == .null)
        #expect(planned.writes[0].records.first?.written == .null)
    }

    @Test func undoPutsTheAppBackExactly() throws {
        let cursor = file(.cursor)
        let text = #"{"mcpServers": {"wax": {"command": "wax-mcp"}, "mine": {"command": "my-mcp"}}}"#
        let planned = try plan([snapshot(cursor, text)], names: ["wax"], entry: [cursor.path.path]).get()
        let records = planned.writes[0].records
        let undo = try MCPHostSetup.planUndo(
            manifest: records,
            snapshots: [cursor.path.path: MCPFileState(contents: .data(planned.writes[0].data), isSymbolicLink: false)],
            host: nil, servers: nil
        ).get()
        #expect(undo.writes.count == 1)
        let restored = try JSONValue.parse(undo.writes[0].data, maximumDepth: 64)
        #expect(restored == (try JSONValue.parse(Data(text.utf8), maximumDepth: 64)))
        #expect(undo.report.skipped.isEmpty)
    }

    @Test func anAppThatAlreadyHasTheEntryIsLeftAlone() throws {
        let cursor = file(.cursor)
        let text = #"{"mcpServers": {"rv": {"command": "/opt/rv", "args": ["mcp", "serve"]}}}"#
        let planned = try plan([snapshot(cursor, text)], names: [], entry: [cursor.path.path]).get()
        #expect(planned.writes.isEmpty)
    }

    @Test func anotherServerNamedRvIsRefused() {
        let cursor = file(.cursor)
        let text = #"{"mcpServers": {"rv": {"command": "rv-the-other-one"}}}"#
        #expect(plan([snapshot(cursor, text)], names: [], entry: [cursor.path.path]) == .failure(.taken(cursor.path.path)))
    }

    @Test func anAppWithNoServersYetGetsTheEntry() throws {
        let desktop = file(.claudeDesktop)
        let planned = try plan([snapshot(desktop, #"{"globalShortcut": "Cmd+K"}"#)], names: [], entry: [desktop.path.path]).get()
        let written = try JSONValue.parse(planned.writes[0].data, maximumDepth: 64)
        #expect(written["globalShortcut"] == .string("Cmd+K"))
        #expect(written["mcpServers"]?["rv"]?["command"] == .string("/opt/rv"))
    }

    @Test func codexGetsOneTableAndKeepsEverythingElse() throws {
        let codex = file(.codex)
        let text = """
            model = "o3"

            [mcp_servers.notes]
            command = "uvx"
            args = ["notes-mcp"]
            startup_timeout_sec = 20

            [mcp_servers.mine]
            command = "my-mcp"

            [profile]
            name = "work"

            """
        let planned = try plan([snapshot(codex, text)], names: ["notes"], entry: [codex.path.path]).get()
        let written = String(decoding: planned.writes[0].data, as: UTF8.self)
        #expect(written.contains("[mcp_servers.notes]") == false)
        #expect(written.contains("# notes runs through rv now"))
        #expect(written.contains("[mcp_servers.mine]\ncommand = \"my-mcp\""))
        #expect(written.contains("[profile]\nname = \"work\""))
        let tables = try #require(try MiniTOML.parse(written)["mcp_servers"]?.tableValue)
        #expect(Set(tables.keys) == ["mine", "rv"])
        #expect(tables["rv"]?.tableValue?["command"]?.stringValue == "/opt/rv")
        let undo = try MCPHostSetup.planUndo(
            manifest: planned.writes[0].records,
            snapshots: [codex.path.path: MCPFileState(contents: .data(planned.writes[0].data), isSymbolicLink: false)],
            host: nil, servers: nil
        ).get()
        #expect(String(decoding: undo.writes[0].data, as: UTF8.self) == text)
    }

    /// `[[hooks.X]]` after a server's table is not part of that server. An
    /// array of tables under the server is.
    @Test func codexHooksAfterAServerStay() throws {
        let codex = file(.codex)
        let hooks = """
            [[hooks.PreToolUse]]
            matcher = "Bash"

            [[hooks.PreToolUse.hooks]]
            type = "command"
            command = "/usr/local/bin/guard"

            """
        let text = """
            [mcp_servers.notes]
            command = "uvx"
            args = ["notes-mcp"]

            [[mcp_servers.notes.rules]]
            tool = "x"


            """ + hooks + "\n[features]\nfoo = true\n"
        for one: Set<String>? in [[codex.path.path], nil] {
            let planned = try MCPHostSetup.plan(
                snapshots: [snapshot(codex, text)], manifest: [], configuration: configuration, servers: ["notes"],
                rvPath: "/opt/rv", oneEntry: one).get()
            let written = String(decoding: try #require(planned.writes.first).data, as: UTF8.self)
            #expect(written.contains(hooks))
            #expect(written.contains("[[mcp_servers.notes.rules]]") == (one == nil))
            let before = try MiniTOML.parse(text), after = try MiniTOML.parse(written)
            #expect(after["hooks"] == before["hooks"])
            #expect(after["hooks"]?["PreToolUse"] == .array([.table([
                "matcher": .string("Bash"),
                "hooks": .array([.table(["type": .string("command"), "command": .string("/usr/local/bin/guard")])]),
            ])]))
            let undo = try MCPHostSetup.planUndo(
                manifest: planned.writes[0].records,
                snapshots: [codex.path.path: MCPFileState(contents: .data(planned.writes[0].data), isSymbolicLink: false)],
                host: nil, servers: nil
            ).get()
            #expect(String(decoding: undo.writes[0].data, as: UTF8.self) == text)
        }
        // The check itself sees a lost hook.
        let gone = MCPCodexRewrite.appendOneEntry("[features]\nfoo = true\n", rvPath: "/opt/rv").text
        #expect(MCPCodexRewrite.verifyOneEntry(
            before: hooks + "\n[features]\nfoo = true\n", after: gone, removed: [], rvPath: "/opt/rv") == false)
    }

    /// The one command rv prints for an inline table names the server as
    /// mcp.json does, not as the app did.
    @Test func theCodexCommandNamesARenamedServer() throws {
        let planned = try MCPHostSetup.plan(
            snapshots: [snapshot(file(.codex), "[mcp_servers]\ndb = { command = \"db-mcp\" }\n")], manifest: [],
            configuration: configuration, servers: nil, rvPath: "/opt/rv", aliases: ["db": "notes"]).get()
        #expect(planned.report.manualSteps == [
            "codex mcp remove 'db' && codex mcp add 'db' -- '/opt/rv' mcp serve --server 'notes'",
        ])
    }

    /// The app's whole server list was deleted after setup: undo makes it
    /// again. When something else took its place, the record is kept.
    @Test func undoRestoresAServerWhoseListIsGone() throws {
        let cursor = file(.cursor)
        let text = #"{"mcpServers": {"wax": {"command": "wax-mcp"}}}"#
        let records = try plan([snapshot(cursor, text)], names: ["wax"], entry: [cursor.path.path]).get().writes[0].records
        func undo(_ now: String) throws -> MCPUndoPlan {
            try MCPHostSetup.planUndo(
                manifest: records,
                snapshots: [cursor.path.path: MCPFileState(contents: .data(Data(now.utf8)), isSymbolicLink: false)],
                host: nil, servers: nil).get()
        }
        for now in [#"{"theme": "dark"}"#, #"{"theme": "dark", "mcpServers": null}"#, #"{"theme": "dark", "mcpServers": {}}"#] {
            let undone = try undo(now)
            let restored = try JSONValue.parse(try #require(undone.writes.first).data, maximumDepth: 64)
            #expect(restored == (try JSONValue.parse(#"{"theme": "dark", "mcpServers": {"wax": {"command": "wax-mcp"}}}"#)))
            #expect(undone.manifest(written: [cursor.path.path]).isEmpty)
        }
        let blocked = try undo(#"{"mcpServers": ["mine"]}"#)
        #expect(blocked.writes.isEmpty)
        #expect(blocked.report.skipped.contains { $0.hasPrefix("wax (cursor): mcpServers is not a server list now") })
        #expect(blocked.manifest(written: []).map(\.name) == ["wax"])
    }

    @Test func routePreviewAddsTheEntryToEveryAppAsked() throws {
        let cursor = file(.cursor)
        let desktop = file(.claudeDesktop)
        let files = [
            cursor.path.path: #"{"mcpServers": {"wax": {"command": "wax-mcp"}}}"#,
            desktop.path.path: #"{}"#,
        ]
        let read: (URL) -> MCPInventory.HostFile = { url in files[url.path].map { .data(Data($0.utf8)) } ?? .missing }
        let inventory = MCPInventory.discover(
            home: home, project: nil, environment: [:], managedDirectory: home.path + "/managed", read: read, list: { _ in [] })
        let planned = try MCPAdoption.plan(
            entries: inventory.entries, configuration: configuration, secrets: SecretsConfiguration(),
            rvExecutable: "/opt/rv", files: MCPHostFile.all(home: home, project: nil, environment: [:]), rvPath: "/opt/rv",
            oneEntry: true, read: read
        ).get()
        #expect(planned.preview.joining == [.claudeDesktop, .cursor])
        #expect(planned.preview.changes.map(\.name) == ["rv", "wax", "rv"])
        let added = try #require(planned.preview.changes.first { $0.host == .claudeDesktop })
        #expect(added.before == #""rv": (none)"#)
        let removed = try #require(planned.preview.changes.first { $0.name == "wax" })
        #expect(removed.after == #""wax": (none)"#)
    }
}
