import Foundation
import Testing
import RVDomain
@testable import RVHooks

/// rv's OpenCode plugin is one module for OpenCode 1 (`default.server`)
/// and OpenCode 2 (`default.setup`; 2.x refuses a module without it and
/// the host then runs unguarded).
@Suite("OpenCode 2 plugin")
struct OpenCodeV2PluginTests {
    @Test func renderedPluginDefaultExportsIdServerAndSetup() throws {
        let source = try HostAdapterResources.load(for: .opencode).rendered(rvPath: "/opt/rv")
        #expect(source.contains("export default {\n  id: \"rv\",\n  server: RvGuard,\n  setup: (ctx) => setupOpenCodeV2(ctx),\n};"))
        #expect(source.contains("ctx.tool.hook(\"execute.before\""))
        #expect(source.contains("ctx.shell.hook(\"create.before\""))
        #expect(source.contains("const RV_BINARY = \"/opt/rv\";"))
        // No OpenCode prompt on the host: an rv ask rejects the call.
        #expect(source.contains("permission.hook") == false)
        #expect(source.contains("permission.assert") == false)
        #expect(source.contains("@opencode/plugin") == false)
        #expect(source.contains("console.") == false)
    }

    @Test func tuiPluginHasAnOpenCode2Setup() throws {
        let tui = try HostAdapterResources.loadOpenCodeTuiPlugin()
        #expect(tui.contains("id: \"rv-guard-tui\""))
        #expect(tui.contains("server:"))
        #expect(tui.contains("setup:"))
    }

    /// Loads the plugin with fake OpenCode 1 and 2 contexts and a stub rv
    /// (`Fixtures/adapters/opencode-v2-plugin.test.mjs`): shell and file
    /// calls gated, fail-closed on a missing / slow / garbled rv, box mode
    /// hooks, MCP servers and receipts.
    @Test func nodeSuitePasses() throws {
        let fixtures = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .appendingPathComponent("Fixtures/adapters")
        let suite = fixtures.appendingPathComponent("opencode-v2-plugin.test.mjs")
        let template = fixtures
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent()
            .appendingPathComponent("Sources/RVHooks/Resources/hosts/rv-guard.js.tmpl")
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/env")
        process.arguments = ["node", "--test", "--test-timeout=20000", suite.path]
        var environment = ProcessInfo.processInfo.environment
        environment["RV_OPENCODE_TEMPLATE"] = template.path
        process.environment = environment
        let stdout = Pipe()
        process.standardOutput = stdout
        process.standardError = stdout
        process.standardInput = FileHandle.nullDevice
        try process.run()
        let output = String(data: stdout.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8) ?? ""
        process.waitUntilExit()
        #expect(process.terminationStatus == 0, "\(output)")
    }
}
