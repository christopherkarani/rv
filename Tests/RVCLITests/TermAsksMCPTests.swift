import Foundation
import Testing
import RVDomain
import RVMCP
import RVTerm
@testable import RVCLI

/// The five-word cut's one queue of asks: Needs you (bare `rv`) lists the
/// MCP tool calls rv's gateway paused, beside proposals and host asks, and
/// shows the command to type for each; rv term runs neither answer.
@Suite("rv term lists paused MCP tool calls")
struct TermAsksMCPTests {
    static func configDirectory(with json: String?) throws -> URL {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("rv-term-mcp-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(
            at: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        if let json {
            let file = directory.appendingPathComponent(MCPApprovalStore.fileName)
            try Data(json.utf8).write(to: file)
            try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: file.path)
        }
        return directory
    }

    static func request(id: String, state: String, at date: Date) -> String {
        """
        {"id":"\(id)","server":"github","tool":"create_issue","argumentsHash":"h","argumentKeys":["title"],\
        "requestedAt":"\(ISO8601DateFormatter().string(from: date))","state":"\(state)"}
        """
    }

    @Test("a pending call is one ask; a granted one and an expired one are not")
    func listsPending() throws {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let rows = [
            Self.request(id: "a1", state: "pending", at: now.addingTimeInterval(-60)),
            Self.request(id: "a2", state: "granted", at: now.addingTimeInterval(-60)),
            Self.request(id: "a3", state: "pending", at: now.addingTimeInterval(-2 * 24 * 60 * 60)),
            // Not an id rv writes: it would put words into the command shown.
            Self.request(id: "a4; rv keep", state: "pending", at: now.addingTimeInterval(-60)),
        ]
        let directory = try Self.configDirectory(with: "{\"version\":1,\"requests\":[\(rows.joined(separator: ","))]}")
        defer { try? FileManager.default.removeItem(at: directory) }
        let before = try Data(contentsOf: directory.appendingPathComponent(MCPApprovalStore.fileName))

        let asks = TermAsks.read(configDirectory: directory, rows: [], now: now)

        #expect(asks.count == 1)
        let ask = try #require(asks.first)
        #expect(ask.id == "mcp:a1")
        #expect(ask.kind == "MCP")
        #expect(ask.agent == "github")
        #expect(ask.summary == "asks to call create_issue")
        #expect(ask.allow == .tell("Allow it at your terminal", command: "rv mcp approve a1"))
        #expect(ask.deny == .tell("Deny it at your terminal", command: "rv mcp deny a1"))
        // A look only: the file is not rewritten, and no lock file appears.
        #expect(try Data(contentsOf: directory.appendingPathComponent(MCPApprovalStore.fileName)) == before)
        #expect(FileManager.default.fileExists(atPath: directory.appendingPathComponent(".mcp-approvals.lock").path) == false)
    }

    @Test("no approvals file: nothing waits, and nothing is created")
    func noFile() throws {
        let directory = try Self.configDirectory(with: nil)
        defer { try? FileManager.default.removeItem(at: directory) }
        #expect(TermAsks.read(configDirectory: directory, rows: [], now: Date()).isEmpty)
        #expect(try FileManager.default.contentsOfDirectory(atPath: directory.path).isEmpty)
    }
}
