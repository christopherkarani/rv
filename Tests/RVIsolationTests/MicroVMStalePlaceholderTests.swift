import Foundation
import Testing
@testable import RVIsolation

@Suite("Micro-VM stale MCP placeholder")
struct MicroVMStalePlaceholderTests {
    @Test("only the old exact {} MCP placeholder counts as stale")
    func staleText() {
        let old = Array("{}\n".utf8)
        #expect(MicroVMControlLayout.isStalePlaceholder(".mcp.json", old))
        #expect(MicroVMControlLayout.isStalePlaceholder(".cursor/mcp.json", old))
        #expect(MicroVMControlLayout.isStalePlaceholder(".mcp.json", Array("{\"mcpServers\":{}}\n".utf8)) == false)
        #expect(MicroVMControlLayout.isStalePlaceholder(".mcp.json", Array("{}".utf8)) == false)
        #expect(MicroVMControlLayout.isStalePlaceholder(".claude/settings.json", old) == false)
    }

    @Test("an old {} .mcp.json becomes today's placeholder; a user's file is left alone")
    func upgrades() throws {
        let workspace = FileManager.default.temporaryDirectory
            .appendingPathComponent("rv-stale-\(UUID().uuidString)").path
        try FileManager.default.createDirectory(atPath: workspace, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(atPath: workspace) }
        let mcp = "\(workspace)/.mcp.json"
        try Data("{}\n".utf8).write(to: URL(fileURLWithPath: mcp))
        let placeholders = MicroVMControlPlaceholders()
        _ = try placeholders.acquire(workspace: workspace).get()
        #expect(FileManager.default.contents(atPath: mcp) == Data("{\"mcpServers\":{}}\n".utf8))
        placeholders.release(workspace: workspace)
        #expect(FileManager.default.fileExists(atPath: mcp) == false)

        let mine = Data("{\"mcpServers\":{\"x\":{\"command\":\"x\"}}}\n".utf8)
        try mine.write(to: URL(fileURLWithPath: mcp))
        _ = try placeholders.acquire(workspace: workspace).get()
        #expect(FileManager.default.contents(atPath: mcp) == mine)
        placeholders.release(workspace: workspace)
        #expect(FileManager.default.contents(atPath: mcp) == mine)
    }
}
