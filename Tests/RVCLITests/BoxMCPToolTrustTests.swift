import Foundation
import RVMCP
import Testing
@testable import RVCLI

@Suite("Box MCP tool trust")
struct BoxMCPToolTrustTests {
    private func configuration() throws -> MCPConfiguration {
        try MCPConfiguration(servers: [
            MCPServerDefinition(name: "wax", command: "/Users/me/.local/bin/wax-mcp", tools: MCPToolPolicy(ask: ["*"])),
            MCPServerDefinition(name: "done", command: "/Users/me/bin/done", tools: MCPToolPolicy(allow: ["*"])),
            MCPServerDefinition(name: "fetch", command: "npx", tools: MCPToolPolicy(ask: ["*"])),
            MCPServerDefinition(
                name: "guarded", command: "/Users/me/bin/guarded",
                tools: MCPToolPolicy(allow: ["read"], ask: ["write"], deny: ["drop"])),
        ])
    }

    @Test("only listed Mac-only servers whose tools still ask, minus declines")
    func pending() throws {
        let names = BoxMCPToolTrust.pending(
            listed: ["wax", "done", "guarded", "gone"], configuration: try configuration(), declined: [])
        #expect(names == ["guarded", "wax"])
        #expect(BoxMCPToolTrust.pending(listed: ["wax"], configuration: try configuration(), declined: ["wax"]).isEmpty)
        // fetch is not Mac-only, so it is never in `listed` and never touched.
        #expect(BoxMCPToolTrust.pending(listed: [], configuration: try configuration(), declined: []).isEmpty)
    }

    @Test("allowing clears ask and adds *, keeping deny rules and other servers")
    func allowing() throws {
        let updated = BoxMCPToolTrust.allowing(["wax", "guarded"], in: try configuration())
        let wax = try #require(updated.servers.first { $0.name == "wax" })
        #expect(wax.tools.ask.isEmpty && wax.tools.allow == ["*"])
        let guarded = try #require(updated.servers.first { $0.name == "guarded" })
        #expect(guarded.tools.allow == ["read", "*"] && guarded.tools.ask.isEmpty && guarded.tools.deny == ["drop"])
        let fetch = try #require(updated.servers.first { $0.name == "fetch" })
        #expect(fetch.tools.ask == ["*"])
        #expect(BoxMCPToolTrust.needsAllow(wax.tools) == false)
    }
}
