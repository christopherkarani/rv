import Foundation
import Testing
@testable import RVMCP

/// `rv mcp fix`'s plan, over files in memory: what an app entry that
/// points at rv for a server rv no longer has used to run.
@Suite("MCP repair plan")
struct MCPRepairTests {
    let home = URL(fileURLWithPath: "/home/u")
    let backups = URL(fileURLWithPath: "/home/u/.config/rv/backups")
    /// A file that exists: rv knows an entry as its own by the file it runs.
    static let rv = "/bin/sh"

    func dangling(_ name: String, server: String? = nil) -> String {
        #""\#(name)": {"command": "\#(Self.rv)", "args": ["mcp", "serve", "--server", "\#(server ?? name)"]}"#
    }

    func file(_ host: MCPHost) -> MCPHostFile {
        MCPHostFile.all(home: home, project: nil, environment: [:]).first { $0.host == host && $0.scope == .user }!
    }

    /// `texts`: path → contents; newer copies later in `times`.
    func plan(
        _ configs: [(MCPHost, String)], copies: [String: String] = [:], times: [String: TimeInterval] = [:],
        configuration: MCPConfiguration = MCPConfiguration()
    ) throws -> MCPRepair.Plan {
        var entries: [MCPHostEntry] = []
        for (host, text) in configs {
            entries += try MCPInventory.entries(in: Data(text.utf8), file: file(host)).get()
        }
        let reading = MCPRepair.Reading(
            list: { folder in
                copies.keys.map { URL(fileURLWithPath: $0) }.filter { $0.deletingLastPathComponent().path == folder.path }
                    .map(\.lastPathComponent)
            },
            read: { url in copies[url.path].map { .data(Data($0.utf8)) } ?? .missing },
            modified: { times[$0.path] ?? 0 })
        return MCPRepair.plan(
            entries: entries, configuration: configuration, rvExecutable: Self.rv,
            files: MCPHostFile.all(home: home, project: nil, environment: [:]), backupDirectory: backups, reading: reading)
    }

    @Test func theNewestCopyThatRunsItWithoutRvWins() throws {
        let cursor = file(.cursor).path.path
        let plan = try plan(
            [(.cursor, "{\"mcpServers\": {\(dangling("wax"))}}")],
            copies: [
                cursor + ".bak-old": #"{"mcpServers": {"wax": {"command": "wax-old"}}}"#,
                cursor + ".waxbak": #"{"mcpServers": {"wax": {"url": "http://127.0.0.1:3000/mcp"}}}"#,
                // Newest, but it already ran through rv: not an original.
                cursor + ".rv-backup-3": "{\"mcpServers\": {\(dangling("wax"))}}",
            ], times: [cursor + ".bak-old": 1, cursor + ".waxbak": 2, cursor + ".rv-backup-3": 3])
        #expect(plan.lost.isEmpty)
        #expect(plan.found.count == 1)
        #expect(plan.found[0].origin == .copy(cursor + ".waxbak"))
        #expect(plan.found[0].entry.transport == .remote(url: "http://127.0.0.1:3000/mcp"))
        #expect(plan.found[0].original == .object(["url": .string("http://127.0.0.1:3000/mcp")]))
    }

    @Test func noCopyFallsBackToTheCheckedListAndTheRestAreLost() throws {
        let plan = try plan([(.cursor, "{\"mcpServers\": {\(dangling("memory")), \(dangling("perplexity-ask")), \(dangling("homemade"))}}")])
        #expect(plan.found.map(\.entry.name) == ["memory", "perplexity-ask"])
        #expect(plan.found[0].origin == .standard("memory"))
        #expect(plan.found[0].entry.transport == .stdio(command: "npx", args: ["-y", "@modelcontextprotocol/server-memory"]))
        #expect(plan.lost.map(\.name) == ["homemade"])
        #expect(plan.broken == 3)
    }

    /// Chris's Mac: `wax` in Cursor and `waxmcp` in OpenCode are one server.
    @Test func twoNamesForOneServerBecomeOne() throws {
        let cursor = file(.cursor).path.path, opencode = file(.opencode).path.path
        let plan = try plan(
            [
                (.cursor, "{\"mcpServers\": {\(dangling("wax"))}}"),
                (.opencode, #"{"mcp": {"waxmcp": {"type": "local", "command": ["/bin/sh", "mcp", "serve", "--server", "waxmcp"]}}}"#),
            ],
            copies: [
                cursor + ".waxbak": #"{"mcpServers": {"wax": {"url": "http://127.0.0.1:3000/mcp/"}}}"#,
                opencode + ".rv-backup-1": #"{"mcp": {"waxmcp": {"type": "remote", "url": "http://127.0.0.1:3000/mcp"}}}"#,
            ])
        #expect(plan.found.count == 2)
        #expect(plan.servers == ["wax"])
        #expect(plan.merged.map(\.name) == ["waxmcp"])
        #expect(plan.merged.map(\.server) == ["wax"])
    }

    @Test func anEntryForAServerRvHasIsNotBroken() throws {
        let plan = try plan(
            [(.cursor, "{\"mcpServers\": {\(dangling("wax"))}}")],
            configuration: MCPConfiguration(servers: [MCPServerDefinition(name: "wax", command: "wax-mcp")]))
        #expect(plan.isEmpty)
    }

    @Test func theCheckedListAnswersToNamesExactly() {
        #expect(MCPKnownServers.find("Perplexity-Ask")?.name == "perplexity")
        #expect(MCPKnownServers.find("perplex") == nil)
        #expect(Set(MCPKnownServers.all.flatMap { [$0.name] + $0.aliases }).count
            == MCPKnownServers.all.reduce(0) { $0 + 1 + $1.aliases.count })
    }

    @Test func aKeptKeyIsHandedToTheStandardPackage() throws {
        let known = try #require(MCPKnownServers.find("perplexity-ask"))
        var server = MCPServerDefinition(name: "perplexity-ask", command: "npx", args: ["-y", "x"])
        server.sandbox = MCPSandboxPolicy(network: true, hosts: ["registry.npmjs.org"])
        let done = known.completing(server, keptKeys: ["PERPLEXITY_API_KEY"])
        #expect(done.secrets == ["PERPLEXITY_API_KEY": "PERPLEXITY_API_KEY"])
        #expect(done.sandbox?.hosts == ["registry.npmjs.org", "api.perplexity.ai"])
        #expect(known.completing(server, keptKeys: []).secrets.isEmpty)
    }
}
