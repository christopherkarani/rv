import Foundation
import RVDomain
import RVIsolation
import Testing
@testable import RVMCP
@testable import RVSecrets

private typealias JSONValue = RVMCP.JSONValue

/// Command lines a host may write, judged on the survey row (add, list,
/// check), the preview diff and the import. Kept from the adoption review.
@Suite("MCP command lines: credentials across command and args")
struct MCPCommandLineTests {
    static let secret = "hunter2pw"
    static let file = MCPHostFile(
        host: .cursor, scope: .user, path: URL(fileURLWithPath: "/nonexistent/.cursor/mcp.json"),
        format: .json(keyPath: ["mcpServers"], lenient: false, opencode: false))

    static func judge(_ json: String) throws -> (row: String, diff: String, imported: Bool, mcpJSONHasSecret: Bool, skip: String?) {
        let value = try JSONValue.parse(json)
        let object = try #require(value.objectValue)
        let entry = try #require(MCPInventory.standardEntry(name: "srv", object: object, file: file))
        let row = MCPInventoryRow.row(entry, configuration: MCPConfiguration(), rvExecutable: "/nonexistent/rv").display
        let diff = MCPAdoption.shownEntry("srv", value)
        let plan = MCPImport.plan(entries: [entry], configuration: MCPConfiguration(), secrets: SecretsConfiguration())
        let server = plan.servers.first
        let stored = server.map { [$0.command] + $0.args + Array($0.environment.values) } ?? []
        return (row, diff, server != nil, stored.contains { $0.contains(secret) }, plan.skipped.first?.reason)
    }

    @Test(arguments: [
        #"{"command":"srv-mcp\t--api-key\thunter2pw"}"#,
        #"{"command":"srv-mcp   --api-key    hunter2pw"}"#,
        #"{"command":"srv-mcp --api-key=hunter2pw"}"#,
        #"{"command":"srv-mcp --token hunter2pw --verbose"}"#,
        #"{"command":"srv-mcp --password \"hunter2pw\""}"#,
        #"{"command":"srv-mcp --api-key 'hunter2pw extra'"}"#,
        #"{"command":"srv-mcp --api-key","args":["hunter2pw"]}"#,
        #"{"command":"srv-mcp","args":["--api-key hunter2pw"]}"#,
        #"{"command":"API_KEY=hunter2pw srv-mcp"}"#,
        #"{"command":"srv-mcp\n--api-key\nhunter2pw"}"#,
        #"{"command":"srv-mcp\u00a0--api-key\u00a0hunter2pw"}"#,
    ])
    func flaggedSecretNeverShowsOrLands(_ json: String) throws {
        let r = try Self.judge(json)
        #expect(r.row.contains(Self.secret) == false, "ROW LEAK \(json): \(r.row)")
        #expect(r.diff.contains(Self.secret) == false, "DIFF LEAK \(json): \(r.diff)")
        #expect(r.mcpJSONHasSecret == false, "MCP.JSON LEAK \(json)")
    }

    // A short flag (`-k X`) is not judged: `-y`, `-p` and the like take
    // plain values, and rv cannot know which letter means a key.

    /// A bare value before any flag: unknowable; consistency with an args array.
    @Test func bareValueConsistency() throws {
        let one = try Self.judge(#"{"command":"srv-mcp hunter2pw"}"#)
        let two = try Self.judge(#"{"command":"srv-mcp","args":["hunter2pw"]}"#)
        #expect(one.imported == two.imported)
        let token = try Self.judge(#"{"command":"srv-mcp ghp_abcdefghijklmnopqrstuvwxyz0123456789"}"#)
        let tokenArgs = try Self.judge(#"{"command":"srv-mcp","args":["ghp_abcdefghijklmnopqrstuvwxyz0123456789"]}"#)
        #expect(token.row.contains("ghp_") == false && token.diff.contains("ghp_") == false)
        #expect(token.imported == tokenArgs.imported)
    }

    @Test(arguments: [
        #"{"command":"/Applications/My App/bin/srv-mcp"}"#,
        #"{"command":"/Applications/My App/bin/srv-mcp","args":["--port","8080"]}"#,
        #"{"command":"C:\\Program Files\\srv\\srv.exe"}"#,
    ])
    func pathWithSpacesStillImports(_ json: String) throws {
        let r = try Self.judge(json)
        #expect(r.imported, "path with spaces not imported: \(r.skip ?? "")")
    }
}
