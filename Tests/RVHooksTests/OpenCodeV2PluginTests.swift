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
        // rv's ask goes to OpenCode's own prompt, only when the plugin can
        // show it (`prompt: "ui"`), and with no "always" patterns.
        #expect(source.contains("permission.hook(\"evaluate\""))
        #expect(source.contains("permission.assert("))
        #expect(source.contains("const RV_V2_PROMPT_UI = \"ui\";"))
        #expect(source.contains("save:") == false)
        #expect(source.contains("@opencode/plugin") == false)
        #expect(source.contains("console.") == false)
    }

    @Test func tuiPluginHasAnOpenCode2Setup() throws {
        let tui = try HostAdapterResources.loadOpenCodeTuiPlugin()
        #expect(tui.contains("id: \"rv-guard-tui\""))
        #expect(tui.contains("server:"))
        #expect(tui.contains("setup:"))
    }

    /// The plugin's `prompt: "ui"` is the only way rv answers OpenCode
    /// with an ask; without it (OpenCode 1, no prompt to show) rv stops.
    @Test func promptUIIsTheOnlyWayToAnAsk() throws {
        #expect(AgentPrompt.opencodePromptUI == "ui")
        #expect(AgentPrompt.of(host: .opencode, permissionMode: "ui") == .native)
        #expect(AgentPrompt.of(host: .opencode, permissionMode: nil) == AgentPrompt.none)
        #expect(AgentPrompt.of(host: .opencode, permissionMode: "yes") == AgentPrompt.none)
        let codec = OpenCodeHostCodec()
        let asked = #"{"tool":"bash","args":{"command":"git push --force"},"cwd":"/tmp","sessionID":"ses_1","prompt":"ui"}"#
        guard case .request(let request) = codec.decode(asked) else {
            Issue.record("not a request")
            return
        }
        #expect(request.prompt == .native)
        guard case .request(let plain) = codec.decode(#"{"tool":"bash","args":{"command":"ls"}}"#) else {
            Issue.record("not a request")
            return
        }
        #expect(plain.prompt == AgentPrompt.none)
        let wire = try #require(codec.encodeNativeAsk(reason: "rv: this rewrites main"))
        #expect(wire.exitCode == 0)
        #expect(wire.stdout == "{\"decision\":\"ask\",\"reason\":\"rv: this rewrites main\"}\n")
    }

    /// The TUI part: OpenCode 2's `{ id, setup }`, Solid calls without JSX.
    @Test func tuiPartLoadsWithoutABuildStep() throws {
        let tui = try HostAdapterResources.loadOpenCodeTui()
        #expect(tui.contains("export default { id: \"rv\", setup };"))
        #expect(tui.contains("from \"@opentui/solid\""))
        #expect(tui.contains("</") == false, "no JSX")
        #expect(try HostAdapterResources.loadOpenCodeTuiServer().contains("id: \"rv-tui\""))
    }

    /// Loads the plugin with fake OpenCode 1 and 2 contexts and a stub rv
    /// (`Fixtures/adapters/opencode-v2-plugin.test.mjs`): shell and file
    /// calls gated, fail-closed on a missing / slow / garbled rv, box mode
    /// hooks, MCP servers and receipts.
    @Test func nodeSuitePasses() throws {
        let fixtures = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .appendingPathComponent("Fixtures/adapters")
        let suite = fixtures.appendingPathComponent("opencode-v2-plugin.test.mjs")
        let tuiSuite = fixtures.appendingPathComponent("opencode-v2-tui.test.mjs")
        let template = fixtures
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent()
            .appendingPathComponent("Sources/RVHooks/Resources/hosts/rv-guard.js.tmpl")
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/env")
        process.arguments = ["node", "--test", "--test-timeout=20000", suite.path, tuiSuite.path]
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
