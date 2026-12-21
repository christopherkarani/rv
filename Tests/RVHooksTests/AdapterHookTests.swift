import Foundation
import RVDomain
import RVHooks
import Testing

private let resetHardReason =
    "RV · Blocked. Destroys uncommitted changes. Use 'git stash' first."
private let resetHardAskReason =
    "Blocked git reset --hard (core.git/reset-hard). Run it in Terminal, or rv unlock."
private let incompleteReason =
    "rv could not finish evaluating this command. Run it in Terminal."

private func adapterSource(for host: HookHost, rvPath: String) throws -> String {
    try HostAdapterResources.load(for: host).rendered(rvPath: rvPath).guardingTestOwner()
}

private func harnessURL() -> URL {
    URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent()
        .appendingPathComponent("Fixtures/adapters/harness.mjs")
}

private func openCodePluginContractURL() -> URL {
    URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent()
        .appendingPathComponent("Fixtures/adapters/opencode-11818-plugin.mjs")
}

private func runOpenCodePluginContract(_ source: String) async throws -> OpenCodePluginContract {
    let root = FileManager.default.temporaryDirectory
        .appendingPathComponent("rv-tui-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: root) }
    let plugin = root.appendingPathComponent("rv-guard-tui.js")
    try source.write(to: plugin, atomically: true, encoding: .utf8)

    let process = Process()
    process.executableURL = URL(fileURLWithPath: "/usr/bin/env")
    process.arguments = ["node", openCodePluginContractURL().path, plugin.path]
    process.currentDirectoryURL = root
    let stdout = Pipe()
    let stderr = Pipe()
    process.standardOutput = stdout
    process.standardError = stderr
    process.standardInput = FileHandle.nullDevice
    try process.run()
    process.waitUntilExit()
    let text = String(data: stdout.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8) ?? ""
    let err = String(data: stderr.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8) ?? ""
    #expect(process.terminationStatus == 0, "node stderr: \(err) stdout: \(text)")
    let object = try harnessObject(text)
    return OpenCodePluginContract(
        serverLoaded: object["serverLoaded"] as? Bool ?? false,
        serverLoadError: object["serverLoadError"] as? String,
        hasServer: object["hasServer"] as? Bool ?? false,
        hasTui: object["hasTui"] as? Bool ?? false,
        dialogTitle: object["dialogTitle"] as? String,
        dialogMessage: object["dialogMessage"] as? String,
        replied: object["replied"] as? String
    )
}

@Test func grokTemplate_bakesRvPathWithoutMatcher() throws {
    let source = try adapterSource(for: .grok, rvPath: "/opt/rv")
    let object = try JSONSerialization.jsonObject(with: Data(source.utf8))
    let root = try #require(object as? [String: Any])
    let hooks = try #require(root["hooks"] as? [String: Any])
    let preToolUse = try #require(hooks["PreToolUse"] as? [[String: Any]])
    let entry = try #require(preToolUse.first)
    #expect(entry["matcher"] == nil)
    let commands = try #require(entry["hooks"] as? [[String: Any]])
    #expect(commands.first?["command"] as? String == "/opt/rv hook --host grok")
}

@Test func piTemplate_registersToolCallAndDisplayOnlyRenderer() throws {
    let source = try adapterSource(for: .pi, rvPath: "/opt/rv")
    #expect(source.contains("pi.on(\"tool_call\""))
    #expect(source.contains("registerMessageRenderer"))
    #expect(source.contains("rv-decision"))
    #expect(source.contains("Why"))
    #expect(source.contains("Cmd"))
    #expect(source.contains("Meta"))
    #expect(source.contains("Next"))
    #expect(source.contains("confirmAsk") == false)
    #expect(source.contains("consultRvSpend") == false)
    #expect(source.contains("hostAsk") == false)
    #expect(source.contains("unlockable ? \"ask\"") == false)
    #expect(source.contains("terminate: true") == false)
    // The rv package passes your own `!` commands through, unjudged.
    #expect(source.contains("pi.on(\"user_bash\", () => undefined)"))
    #expect(source.contains("permission.ask") == false)
    #expect(source.contains("terminalContentWidth") == false)
    #expect(source.contains("function capitalize") == false)
    #expect(source.contains("function buildWidget") == false)
    #expect(source.contains("card.severity") == false)
    #expect(source.contains("card.pack") == false)
    #expect(source.contains("render(width)"))
    #expect(source.contains("\\u2715 Stopped"))
    #expect(source.contains("function stopLines"))
    #expect(source.contains("· Blocked") == false)
    // Only the ✕ glyph is coloured on the stop card; every word is plain.
    #expect(source.contains("fg(\"error\", RV_STOP_GLYPH)"))
    #expect(source.contains("fg(\"error\", bold(card.title))") == false)
}

@Test func openCodeTemplate_registersExecuteBeforeAndShellEnv() throws {
    let source = try adapterSource(for: .opencode, rvPath: "/opt/rv")
    #expect(source.contains("\"tool.execute.before\""))
    #expect(source.contains("\"shell.env\""))
    #expect(source.contains("session.shell"))
    #expect(source.contains("showToast"))
    #expect(source.contains("\\u2715 Stopped"))
    #expect(source.contains("function stopLines"))
    #expect(source.contains("RV · Blocked") == false)
    #expect(source.contains("confirmAsk") == false)
    #expect(source.contains("consultRvSpend") == false)
    #expect(source.contains("hostAsk") == false)
    #expect(source.contains("unlockable ? \"ask\"") == false)
    #expect(source.contains("onResolution") == false)
    #expect(source.contains("session.permission.create") == false)
    // OpenCode 1's `permission.ask` hook (a plugin answering prompts) is
    // never registered; OpenCode 2's `permission.asked` event is only read.
    #expect(source.contains("\"permission.ask\"") == false)
    #expect(source.contains("permission.ask\"") == false)
    #expect(source.contains("tool: {") == false)
    #expect(source.contains("console.log") == false)
    #expect(source.contains("console.error") == false)
    let tui = try HostAdapterResources.loadOpenCodeTuiPlugin()
    #expect(tui.contains("DialogConfirm"))
    #expect(tui.contains("RV · Ask"))
    #expect(tui.contains("permission.ask") == false)
    #expect(tui.contains("server:"))
    #expect(source.contains("pollOfficialPermissionReply") == false)
    #expect(source.contains("RV_ASK_TIMEOUT_MS") == false)
    #expect(source.contains("attempt < 40") == false)
    #expect(source.contains("event: async") == false)
    #expect(source.contains("permission.v2.replied") == false)
}

@Test func openCodeTuiPlugin_defaultExportsServerAndLoadsOnOpenCode11818() async throws {
    let probe = try await runOpenCodePluginContract(try HostAdapterResources.loadOpenCodeTuiPlugin())
    #expect(probe.hasServer == true)
    #expect(probe.hasTui == false)
    #expect(probe.serverLoaded == true)
    #expect(probe.serverLoadError == nil)
    #expect(probe.dialogTitle == "RV · Ask")
    #expect(probe.dialogMessage?.contains("git reset --hard") == true)
    #expect(probe.replied == "once")
}

@Test func openClawTemplate_registersBeforeToolCallExecAndBlocks() throws {
    let source = try adapterSource(for: .openclaw, rvPath: "/opt/rv")
    #expect(source.contains("before_tool_call"))
    #expect(source.contains("matcher: [\"exec\"]"))
    #expect(source.contains("block: true"))
    #expect(source.contains("blockReason"))
    #expect(source.contains("hook\", \"--host\", host"))
    #expect(source.contains("\"openclaw\""))
    #expect(source.contains("hostAsk") == false)
    #expect(source.contains("spend") == false)
    #expect(source.contains("RV_ASK_CONFIRM") == false)
    #expect(source.contains("plugin.approval.request") == false)
    #expect(source.contains("plugin.approval.waitDecision") == false)
    #expect(source.contains("rv unlock") == false)
    #expect(source.contains("requireApproval") == false)
    #expect(source.contains("allow-always") == false)
    #expect(source.contains("permission.ask") == false)
    #expect(source.contains("RV_BYPASS") == false)
}

@Test func codexTemplate_emitsOfficialBlockAndExitTwoNotClaudeDeny() throws {
    let source = try adapterSource(for: .codex, rvPath: "/opt/rv")
    #expect(source.contains("PreToolUse"))
    #expect(source.contains("\"Bash\""))
    #expect(source.contains("\"codex\""))
    #expect(source.contains("RV_BINARY = \"/opt/rv\""))
    #expect(source.contains("\"decision\":\"block\"") || source.contains("'decision': 'block'"))
    #expect(source.contains("sys.exit(2)"))
    #expect(source.contains("sys.stderr"))
    #expect(source.contains("permissionDecision") == false)
    #expect(source.contains("\"ask\"") == false)
    #expect(source.contains("permission.ask") == false)
    #expect(source.contains("RV_BYPASS") == false)
}

@Test func codexWrapper_resetHardWritesStderrReasonAndExitsTwo() async throws {
    let reason = resetHardReason
    let result = try await runCodexWrapper(
        event: [
            "hook_event_name": "PreToolUse",
            "tool_name": "Bash",
            "tool_input": ["command": "git reset --hard"],
        ],
        stub: .stdout(
            "{\"decision\":\"block\",\"reason\":\"\(reason)\"}\n",
            exit: 2
        )
    )
    let json = try #require(
        JSONSerialization.jsonObject(with: Data(result.stdout.utf8)) as? [String: Any]
    )
    #expect(json["decision"] as? String == "block")
    #expect(json["reason"] as? String == reason)
    #expect(result.stdout.contains("\"permissionDecision\"") == false)
    #expect(result.stderr.contains(reason))
    #expect(result.stderr.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false)
    #expect(result.exitCode == 2)
}

@Test(arguments: [
    "{\"decision\":\"block\"}\n",
    "{\"decision\":\"block\",\"reason\":\"\"}\n",
    "{\"decision\":\"block\",\"reason\":\"\\n\"}\n",
])
func codexWrapper_missingReasonDoesNotExitTwoWithWhitespaceStderr(_ stubStdout: String) async throws {
    let result = try await runCodexWrapper(
        event: [
            "hook_event_name": "PreToolUse",
            "tool_name": "Bash",
            "tool_input": ["command": "git reset --hard"],
        ],
        stub: .stdout(stubStdout, exit: 2)
    )
    let json = try #require(
        JSONSerialization.jsonObject(with: Data(result.stdout.utf8)) as? [String: Any]
    )
    #expect(json["decision"] as? String == "block")
    #expect(result.stdout.contains("\"permissionDecision\"") == false)
    #expect(result.stdout.contains("\"ask\"") == false)
    let trimmed = result.stderr.trimmingCharacters(in: .whitespacesAndNewlines)
    #expect(result.stderr != "\n")
    #expect(trimmed.isEmpty == false)
    #expect(result.exitCode == 2)
}

@Test func cursorTemplate_emitsOfficialPermissionDenyNotClaudeOrCodex() throws {
    let source = try adapterSource(for: .cursor, rvPath: "/opt/rv")
    #expect(source.contains("beforeShellExecution"))
    #expect(source.contains("\"cursor\""))
    #expect(source.contains("\"Read\""))
    #expect(source.contains("\"Edit\""))
    #expect(source.contains("\"Write\""))
    #expect(source.contains("RV_BINARY = \"/opt/rv\""))
    #expect(source.contains("\"permission\"") || source.contains("'permission'"))
    #expect(source.contains("\"deny\"") || source.contains("'deny'"))
    #expect(source.contains("user_message"))
    #expect(source.contains("agent_message"))
    #expect(source.contains("sys.exit(0)"))
    #expect(source.contains("\"decision\":\"block\"") == false)
    #expect(source.contains("'decision': 'block'") == false)
    #expect(source.contains("\"permissionDecision\"") == false)
    #expect(source.contains("'permissionDecision'") == false)
    #expect(source.contains("\"permission\": \"ask\"") == false)
    #expect(source.contains("'permission': 'ask'") == false)
    #expect(source.contains("permission.ask") == false)
    #expect(source.contains("RV_BYPASS") == false)
    #expect(source.contains("if exit_code == 0") == false)
}

@Test func cursorWrapper_preservesSplitUserAndAgentMessages() async throws {
    let user = "RV · Blocked. Paste in Terminal to allow once: rv allow-once a1b2c3. This unlocks the reviewed command once, including its sudo, env, and path spellings."
    let agent = "RV blocked this command."
    let result = try await runCursorWrapper(
        event: [
            "hook_event_name": "beforeShellExecution",
            "command": "git reset --hard",
            "cwd": "/tmp/ws",
        ],
        stub: .stdout(
            "{\"permission\":\"deny\",\"user_message\":\"\(user)\",\"agent_message\":\"\(agent)\"}\n",
            exit: 0
        )
    )
    let json = try #require(
        JSONSerialization.jsonObject(with: Data(result.stdout.utf8)) as? [String: Any]
    )
    #expect(json["permission"] as? String == "deny")
    #expect(json["user_message"] as? String == user)
    #expect(json["agent_message"] as? String == agent)
    #expect(json["user_message"] as? String != json["agent_message"] as? String)
    #expect(result.exitCode == 0)
}

@Test func cursorWrapper_resetHardWritesPermissionDenyAndExitsZero() async throws {
    let reason = resetHardReason
    let result = try await runCursorWrapper(
        event: [
            "hook_event_name": "beforeShellExecution",
            "command": "git reset --hard",
            "cwd": "/tmp/ws",
        ],
        stub: .stdout(
            "{\"permission\":\"deny\",\"user_message\":\"\(reason)\",\"agent_message\":\"\(reason)\"}\n",
            exit: 0
        )
    )
    let json = try #require(
        JSONSerialization.jsonObject(with: Data(result.stdout.utf8)) as? [String: Any]
    )
    #expect(json["permission"] as? String == "deny")
    #expect(json["user_message"] as? String == reason)
    #expect(json["agent_message"] as? String == reason)
    #expect(json["permissionDecision"] == nil)
    #expect(json["decision"] == nil)
    #expect(result.stdout.contains("\"permissionDecision\"") == false)
    #expect(result.stdout.contains("\"decision\":\"block\"") == false)
    #expect(result.stdout.contains("\"permission\":\"ask\"") == false)
    #expect(result.exitCode == 0)
}

@Test func cursorWrapper_leftoverAskIsDenyNotPermit() async throws {
    let result = try await runCursorWrapper(
        event: [
            "hook_event_name": "beforeShellExecution",
            "command": "git reset --hard",
        ],
        stub: .stdout("{\"permission\":\"ask\",\"user_message\":\"ask\"}\n", exit: 0)
    )
    let json = try #require(
        JSONSerialization.jsonObject(with: Data(result.stdout.utf8)) as? [String: Any]
    )
    #expect(json["permission"] as? String == "deny")
    #expect(json["permission"] as? String != "ask")
    #expect(result.stdout.contains("\"permission\":\"ask\"") == false)
    #expect(result.exitCode == 0)
}

@Test func cursorWrapper_codexBlockMapsToPermissionDeny() async throws {
    let reason = resetHardReason
    let result = try await runCursorWrapper(
        event: [
            "hook_event_name": "beforeShellExecution",
            "command": "git reset --hard",
        ],
        stub: .stdout("{\"decision\":\"block\",\"reason\":\"\(reason)\"}\n", exit: 2)
    )
    let json = try #require(
        JSONSerialization.jsonObject(with: Data(result.stdout.utf8)) as? [String: Any]
    )
    #expect(json["permission"] as? String == "deny")
    #expect(json["user_message"] as? String == reason)
    #expect(json["decision"] == nil)
    #expect(result.exitCode == 0)
}

@Test(arguments: [
    "",
    "\n",
    "   \n",
    "\t",
])
func cursorWrapper_emptyOrWhitespaceStdoutExitZeroIsDenyNotAllow(_ stubStdout: String) async throws {
    let result = try await runCursorWrapper(
        event: [
            "hook_event_name": "beforeShellExecution",
            "command": "git reset --hard",
        ],
        stub: .stdout(stubStdout, exit: 0)
    )
    let json = try #require(
        JSONSerialization.jsonObject(with: Data(result.stdout.utf8)) as? [String: Any]
    )
    #expect(json["permission"] as? String == "deny")
    #expect(json["permission"] as? String != "allow")
    #expect((json["user_message"] as? String)?.contains("exited with code 0") == true)
    #expect((json["user_message"] as? String)?.contains("`rv doctor`") == true)
    #expect(json["agent_message"] as? String == json["user_message"] as? String)
    #expect(json["permissionDecision"] == nil)
    #expect(json["decision"] == nil)
    #expect(result.stdout.contains("\"permission\":\"allow\"") == false)
    #expect(result.stdout.contains("\"permissionDecision\"") == false)
    #expect(result.stdout.contains("\"decision\":\"block\"") == false)
    #expect(result.stdout.contains("\"permission\":\"ask\"") == false)
    #expect(result.exitCode == 0)
}

@Test func cursorWrapper_officialPermissionAllowStillAllows() async throws {
    let result = try await runCursorWrapper(
        event: [
            "hook_event_name": "beforeShellExecution",
            "command": "git status",
        ],
        stub: .stdout("{\"permission\":\"allow\"}\n", exit: 0)
    )
    let json = try #require(
        JSONSerialization.jsonObject(with: Data(result.stdout.utf8)) as? [String: Any]
    )
    #expect(json["permission"] as? String == "allow")
    #expect(json["permission"] as? String != "ask")
    #expect(json["permissionDecision"] == nil)
    #expect(json["decision"] == nil)
    #expect(result.stdout.contains("\"permission\":\"ask\"") == false)
    #expect(result.exitCode == 0)
}

@Test func cursorWrapper_missingRvDenies() async throws {
    let result = try await runCursorWrapper(
        event: [
            "hook_event_name": "beforeShellExecution",
            "command": "git reset --hard",
        ],
        stub: .missing,
        whenDown: "deny"
    )
    let json = try #require(
        JSONSerialization.jsonObject(with: Data(result.stdout.utf8)) as? [String: Any]
    )
    #expect(json["permission"] as? String == "deny")
    #expect((json["user_message"] as? String)?.hasPrefix("rv is not installed at ") == true)
    #expect(result.exitCode == 0)
}

@Test(arguments: [
    "Read",
    "Edit",
    "Write",
    "read_file",
    "edit_file",
    "write_file",
])
func cursorWrapper_preToolUseFileToolMissingRvDenies(_ tool: String) async throws {
    let result = try await runCursorWrapper(
        event: [
            "hook_event_name": "preToolUse",
            "tool_name": tool,
            "tool_input": ["path": "/tmp/ws/.env"],
            "cwd": "/tmp/ws",
        ],
        stub: .missing,
        whenDown: "deny"
    )
    let json = try #require(
        JSONSerialization.jsonObject(with: Data(result.stdout.utf8)) as? [String: Any]
    )
    #expect(json["permission"] as? String == "deny")
    #expect((json["user_message"] as? String)?.hasPrefix("rv is not installed at ") == true)
    #expect(json["permission"] as? String != "allow")
    #expect(result.exitCode == 0)
}

@Test func cursorWrapper_preToolUseReadDenyIsPermissionDeny() async throws {
    let reason = resetHardReason
    let result = try await runCursorWrapper(
        event: [
            "hook_event_name": "preToolUse",
            "tool_name": "Read",
            "tool_input": ["path": "/tmp/ws/.ssh/id_ed25519"],
            "cwd": "/tmp/ws",
        ],
        stub: .stdout(
            "{\"permission\":\"deny\",\"user_message\":\"\(reason)\",\"agent_message\":\"\(reason)\"}\n",
            exit: 0
        )
    )
    let json = try #require(
        JSONSerialization.jsonObject(with: Data(result.stdout.utf8)) as? [String: Any]
    )
    #expect(json["permission"] as? String == "deny")
    #expect(json["user_message"] as? String == reason)
    #expect(json["permission"] as? String != "allow")
    #expect(result.exitCode == 0)
}

@Test(arguments: ["Glob", "Task"])
func cursorWrapper_preToolUseForeignMissingRvAllows(_ tool: String) async throws {
    let result = try await runCursorWrapper(
        event: [
            "hook_event_name": "preToolUse",
            "tool_name": tool,
            "tool_input": ["path": "/tmp/ws/.env"],
            "cwd": "/tmp/ws",
        ],
        stub: .missing
    )
    let json = try #require(
        JSONSerialization.jsonObject(with: Data(result.stdout.utf8)) as? [String: Any]
    )
    #expect(json["permission"] as? String == "allow")
    #expect(result.exitCode == 0)
}

@Test func cursorWrapper_preToolUseGrepMissingRvDenies() async throws {
    let result = try await runCursorWrapper(
        event: [
            "hook_event_name": "preToolUse",
            "tool_name": "Grep",
            "tool_input": ["path": "/tmp/ws/.env"],
            "cwd": "/tmp/ws",
        ],
        stub: .missing,
        whenDown: "deny"
    )
    let json = try #require(
        JSONSerialization.jsonObject(with: Data(result.stdout.utf8)) as? [String: Any]
    )
    #expect(json["permission"] as? String == "deny")
    #expect((json["user_message"] as? String)?.hasPrefix("rv is not installed at ") == true)
    #expect(result.exitCode == 0)
}

@Test func cursorWrapper_beforeReadFileMissingRvDenies() async throws {
    let result = try await runCursorWrapper(
        event: [
            "hook_event_name": "beforeReadFile",
            "file_path": "/tmp/ws/.env",
        ],
        stub: .missing,
        whenDown: "deny"
    )
    let json = try #require(
        JSONSerialization.jsonObject(with: Data(result.stdout.utf8)) as? [String: Any]
    )
    #expect(json["permission"] as? String == "deny")
    #expect((json["user_message"] as? String)?.hasPrefix("rv is not installed at ") == true)
    #expect(result.exitCode == 0)
}

@Test func antigravityTemplate_emitsDecisionDenyExitZeroNotClaudeOrCodex() throws {
    let source = try adapterSource(for: .antigravity, rvPath: "/opt/rv")
    #expect(source.contains("toolCall"))
    #expect(source.contains("\"run_command\""))
    #expect(source.contains("\"view_file\""))
    #expect(source.contains("\"write_to_file\""))
    #expect(source.contains("\"replace_file_content\""))
    #expect(source.contains("\"multi_replace_file_content\""))
    #expect(source.contains("\"antigravity\""))
    #expect(source.contains("RV_BINARY = \"/opt/rv\""))
    #expect(source.contains("\"decision\": \"deny\"") || source.contains("\"decision\":\"deny\""))
    #expect(source.contains("\"decision\": \"allow\"") || source.contains("\"decision\":\"allow\""))
    #expect(source.contains("sys.exit(0)"))
    #expect(source.contains("sys.exit(2)") == false)
    #expect(source.contains("permissionDecision") == false)
    #expect(source.contains("\"ask\"") == false)
    #expect(source.contains("permission.ask") == false)
    #expect(source.contains("RV_BYPASS") == false)
}

@Test func antigravityWrapper_resetHardWritesDecisionDenyAndExitsZero() async throws {
    let reason = resetHardReason
    let result = try await runAntigravityWrapper(
        event: [
            "conversationId": "sess_deny",
            "toolCall": [
                "name": "run_command",
                "args": ["CommandLine": "git reset --hard", "Cwd": "/tmp/ws"],
            ],
            "workspacePaths": ["/tmp/ws"],
        ],
        stub: .stdout(
            "{\"decision\":\"deny\",\"reason\":\"\(reason)\"}\n",
            exit: 0
        )
    )
    let json = try #require(
        JSONSerialization.jsonObject(with: Data(result.stdout.utf8)) as? [String: Any]
    )
    #expect(json["decision"] as? String == "deny")
    #expect(json["reason"] as? String == reason)
    #expect(result.stdout.contains("\"permissionDecision\"") == false)
    #expect(result.stdout.contains("\"decision\":\"block\"") == false)
    #expect(result.exitCode == 0)
}

@Test func antigravityWrapper_allowIsExplicitDecisionAllow() async throws {
    let result = try await runAntigravityWrapper(
        event: [
            "conversationId": "sess_allow",
            "toolCall": [
                "name": "run_command",
                "args": ["CommandLine": "git status", "Cwd": "/tmp/ws"],
            ],
            "workspacePaths": ["/tmp/ws"],
        ],
        stub: .stdout("{\"decision\":\"allow\"}\n", exit: 0)
    )
    let json = try #require(
        JSONSerialization.jsonObject(with: Data(result.stdout.utf8)) as? [String: Any]
    )
    #expect(json["decision"] as? String == "allow")
    #expect(result.stdout.isEmpty == false)
    #expect(result.exitCode == 0)
}

@Test(arguments: [
    "",
    "\n",
    "   \n",
    "not-json",
    "{\"decision\":\"ask\"}\n",
])
func antigravityWrapper_emptyOrAskStdoutIsDenyNotAllow(_ stubStdout: String) async throws {
    let result = try await runAntigravityWrapper(
        event: [
            "conversationId": "sess_fail",
            "toolCall": [
                "name": "run_command",
                "args": ["CommandLine": "git reset --hard", "Cwd": "/tmp/ws"],
            ],
            "workspacePaths": ["/tmp/ws"],
        ],
        stub: .stdout(stubStdout, exit: 0)
    )
    let json = try #require(
        JSONSerialization.jsonObject(with: Data(result.stdout.utf8)) as? [String: Any]
    )
    #expect(json["decision"] as? String == "deny")
    #expect((json["reason"] as? String)?.contains("exited with code 0") == true)
    #expect(result.stdout.contains("\"decision\":\"ask\"") == false)
    #expect(result.exitCode == 0)
}

@Test func antigravityWrapper_missingRvDenies() async throws {
    let result = try await runAntigravityWrapper(
        event: [
            "conversationId": "sess_missing",
            "toolCall": [
                "name": "run_command",
                "args": ["CommandLine": "git reset --hard", "Cwd": "/tmp/ws"],
            ],
            "workspacePaths": ["/tmp/ws"],
        ],
        stub: .missing,
        whenDown: "deny"
    )
    let json = try #require(
        JSONSerialization.jsonObject(with: Data(result.stdout.utf8)) as? [String: Any]
    )
    #expect(json["decision"] as? String == "deny")
    #expect((json["reason"] as? String)?.hasPrefix("rv is not installed at ") == true)
    #expect(result.exitCode == 0)
}

@Test(arguments: [
    "view_file",
    "write_to_file",
    "replace_file_content",
    "multi_replace_file_content",
])
func antigravityWrapper_fileToolMissingRvDenies(_ tool: String) async throws {
    let result = try await runAntigravityWrapper(
        event: [
            "conversationId": "sess_file",
            "toolCall": [
                "name": tool,
                "args": ["TargetFile": "/tmp/ws/file.txt"],
            ],
            "workspacePaths": ["/tmp/ws"],
        ],
        stub: .missing,
        whenDown: "deny"
    )
    let json = try #require(
        JSONSerialization.jsonObject(with: Data(result.stdout.utf8)) as? [String: Any]
    )
    #expect(json["decision"] as? String == "deny")
    #expect(result.exitCode == 0)
}

@Test func antigravityWrapper_foreignToolMissingRvAllows() async throws {
    let result = try await runAntigravityWrapper(
        event: [
            "conversationId": "sess_foreign",
            "toolCall": [
                "name": "web_search",
                "args": ["Query": "swift"],
            ],
            "workspacePaths": ["/tmp/ws"],
        ],
        stub: .missing
    )
    let json = try #require(
        JSONSerialization.jsonObject(with: Data(result.stdout.utf8)) as? [String: Any]
    )
    #expect(json["decision"] as? String == "allow")
    #expect(result.exitCode == 0)
}

@Test func hermesTemplate_registersPreToolCallTerminalAndBlocks() throws {
    let source = try adapterSource(for: .hermes, rvPath: "/opt/rv")
    #expect(source.contains("pre_tool_call"))
    #expect(source.contains("**kwargs"))
    #expect(source.contains("tool_name != \"terminal\""))
    #expect(source.contains("\"action\": \"block\""))
    #expect(source.contains("\"hermes\""))
    #expect(source.contains("RV_BINARY = \"/opt/rv\""))
    #expect(source.contains("\"action\": \"approve\"") == false)
    #expect(source.contains("permission.ask") == false)
    #expect(source.contains("RV_BYPASS") == false)
}

@Test func piAdapter_resetHardBlocksWithHostDenyText() async throws {
    let result = try await runPiAdapter(
        event: ["toolName": "bash", "input": ["command": "git reset --hard"]],
        stub: .stdout(resetHardJSON, exit: 1)
    )
    #expect(result.block == true)
    #expect(result.reason == resetHardReason)
    #expect(result.rendererType == "rv-decision")
    #expect(result.messageCount == 1)
    #expect(result.triggerTurn == false)
    guard case .component(let lines) = result.rendererProbe else {
        Issue.record("expected component renderer, got \(result.rendererProbe)")
        return
    }
    let joined = lines.joined(separator: "\n")
    #expect(joined.contains("✕ Stopped"))
    #expect(joined.contains("Why"))
    #expect(joined.contains(resetHardReason))
    #expect(joined.contains("Cmd"))
    #expect(joined.contains("git reset --hard"))
    #expect(joined.contains("Meta"))
    #expect(joined.contains("core.git/reset-hard"))
    #expect(joined.contains("Next") == false)
    #expect(joined.contains("Run it in Terminal, or rv unlock.") == false)
    #expect((joined.contains("rv allow-once") || joined.contains("rv unlock")) == false)
    #expect(joined.contains("┏") == false)
    #expect(joined.contains("│") == false)
    #expect(result.cardVariant == "block")
    #expect(result.cardRule == "core.git/reset-hard")
    #expect(result.cardPreview == "git reset --hard")
    #expect(result.cardNext == nil)
    #expect((result.narrowLines ?? []).count > lines.count)
}

/// B1: the person's card is rv's stop as rv wrote it: the verdict line on
/// top, then why / safer / who one per line, the who said once, and no
/// raw command echoed. The agent's `{ block, reason }` is unchanged.
@Test func piAdapter_cardIsTheStopShape() async throws {
    let result = try await runPiAdapter(
        event: ["toolName": "bash", "input": ["command": "git reset --hard origin/main"]],
        stub: .stdout(stopShapeJSON, exit: 1)
    )
    #expect(result.block == true)
    #expect(result.reason == stopShapeReason)
    guard case .component(let lines) = result.rendererProbe else {
        Issue.record("expected component renderer, got \(result.rendererProbe)")
        return
    }
    #expect(Array(lines.prefix(4)) == stopShapeReason.split(separator: "\n").map(String.init))
    #expect(lines.filter { $0.contains("rv unlock a7c835") }.count == 1)
    #expect(lines.contains { $0.hasPrefix("Next") || $0.hasPrefix("Cmd") || $0.hasPrefix("Meta") } == false)
    #expect(result.cardNext == nil)
    #expect(result.cardRule == nil)
}

@Test func piAdapter_sendMessageThrowStillBlocks() async throws {
    let result = try await runPiAdapter(
        event: ["toolName": "bash", "input": ["command": "git reset --hard"]],
        stub: .stdout(resetHardJSON, exit: 1),
        sendMessageThrows: true
    )
    #expect(result.block == true)
    #expect(result.reason == resetHardReason)
}

@Test func piAdapter_allowDoesNotPostDecisionCard() async throws {
    let result = try await runPiAdapter(
        event: ["toolName": "bash", "input": ["command": "git status"]],
        stub: .stdout("", exit: 0)
    )
    #expect(result.block == nil)
    #expect(result.messageCount == 0)
    #expect(result.rendererType == "rv-decision")
    #expect(result.rendererProbe == .missing)
}

@Test(arguments: [
    #"{"toolName":"bash","input":{}}"#,
    #"{"toolName":"bash","input":{"command":""}}"#,
    #"{"toolName":"bash","input":{"command":42}}"#,
    #"{"toolName":"bash"}"#,
])
func piAdapter_malformedBashPayloadBlocks(eventJSON: String) async throws {
    let event = try #require(
        JSONSerialization.jsonObject(with: Data(eventJSON.utf8)) as? [String: Any]
    )
    let result = try await runPiAdapter(event: event, stub: .stdout("", exit: 0))
    #expect(result.block == true)
    #expect(result.reason?.isEmpty == false)
    #expect(result.spawnCount == 0)
}

@Test func piAdapter_unguardedToolStillPasses() async throws {
    let result = try await runPiAdapter(
        event: ["toolName": "todo", "input": ["path": "README.md"]],
        stub: .stdout("", exit: 0)
    )
    #expect(result.block == nil)
    #expect(result.spawnCount == 0)
}

@Test func piAdapter_fileToolConsultsRvWithResolvedPathOnly() async throws {
    // Pi's file tools are guarded by path; content never leaves Pi.
    let result = try await runPiAdapter(
        event: ["toolName": "write", "cwd": "/tmp/ws", "input": ["path": "src/a.ts", "content": "SECRET-BODY"]],
        stub: .stdout("", exit: 0)
    )
    #expect(result.block == nil)
    #expect(result.spawnCount == 1)
    #expect(result.lastStdin?.contains("\"toolName\":\"write\"") == true)
    #expect(result.lastStdin?.contains("\"path\":\"/tmp/ws/src/a.ts\"") == true)
    #expect(result.lastStdin?.contains("SECRET-BODY") == false)
}

@Test func piAdapter_fileToolDenyBlocks() async throws {
    let result = try await runPiAdapter(
        event: ["toolName": "read", "cwd": "/tmp/ws", "input": ["path": ".env"]],
        stub: .stdout(resetHardJSON, exit: 1)
    )
    #expect(result.block == true)
    #expect(result.spawnCount == 1)
}

@Test func piAdapter_missingRvBinaryFailsClosed() async throws {
    // The spawn of rv throws (ENOENT); under the owner's
    // RV_HOOK_WHEN_DOWN=deny the handler must block, not pass.
    let result = try await runPiAdapter(
        event: ["toolName": "bash", "input": ["command": "git status"]],
        stub: .missing,
        whenDown: "deny"
    )
    #expect(result.block == true)
    #expect(result.reason?.isEmpty == false)
}

@Test func piAdapter_legacyAskBlocksWithoutConfirmOrSpend() async throws {
    // This harness has no screen (`ctx.hasUI` / `ctx.ui.select`), so rv's
    // ask blocks like a deny; confirm() is never an answer. The inline
    // Allow once / Stop flow is proven in Tests/PiPackage (node --test).
    let result = try await runPiAdapter(
        event: ["toolName": "bash", "input": ["command": "git reset --hard"], "cwd": "/tmp/ws"],
        stub: .stdout(askResetHardJSON, exit: 1),
        confirmYes: true,
        secondStub: .stdout("", exit: 0)
    )
    #expect(result.block == true)
    #expect(result.spawnCount == 1)
    #expect(result.lastStdin?.contains("hostAsk") == false)
    #expect(result.messageCount == 1)
}

@Test func piAdapter_legacyAskBlocksWhenConfirmYes() async throws {
    let result = try await runPiAdapter(
        event: ["toolName": "bash", "input": ["command": "git reset --hard"], "cwd": "/tmp/ws"],
        stub: .stdout(askResetHardJSON, exit: 1),
        confirmYes: true,
        secondStub: .stdout(resetHardJSON, exit: 1)
    )
    #expect(result.block == true)
    #expect(result.spawnCount == 1)
    #expect(result.lastStdin?.contains("hostAsk") == false)
}

@Test func piAdapter_legacyAskBlocksWithoutSecondConsult() async throws {
    let result = try await runPiAdapter(
        event: ["toolName": "bash", "input": ["command": "git reset --hard"], "cwd": "/tmp/ws"],
        stub: .stdout(askResetHardJSON, exit: 1),
        confirmYes: true
    )
    #expect(result.block == true)
    #expect(result.spawnCount == 1)
}

@Test func piAdapter_hasUIFalseBlocks() async throws {
    let result = try await runPiAdapter(
        event: ["toolName": "bash", "input": ["command": "git reset --hard"], "cwd": "/tmp/ws"],
        stub: .stdout(askResetHardJSON, exit: 1),
        confirmYes: true,
        hasUI: false,
        secondStub: .stdout("", exit: 0)
    )
    #expect(result.block == true)
    #expect(result.spawnCount == 1)
}

@Test func piAdapter_denyJSONDoesNotPause() async throws {
    let result = try await runPiAdapter(
        event: ["toolName": "bash", "input": ["command": "git reset --hard"], "cwd": "/tmp/ws"],
        stub: .stdout(resetHardJSON, exit: 1),
        confirmYes: true,
        secondStub: .stdout("", exit: 0)
    )
    #expect(result.block == true)
    #expect(result.spawnCount == 1)
}

@Test func openCodeAdapter_sessionShellResetHardThrowsHostDenyText() async throws {
    let result = try await runOpenCodeAdapter(
        event: ["tool": "session.shell", "args": ["command": "git reset --hard"]],
        stub: .stdout(resetHardJSON, exit: 1)
    )
    #expect(result.threw == resetHardReason)
    #expect(result.spawned == true)
}

@Test func openCodeAdapter_sessionShellAskJSONDoesNotAllow() async throws {
    let result = try await runOpenCodeAdapter(
        event: ["tool": "session.shell", "args": ["command": "git reset --hard"]],
        stub: .stdout(askResetHardJSON, exit: 1)
    )
    #expect(result.threw == resetHardAskReason)
    #expect(result.toastCount == 1)
    #expect(result.spawnCount == 1)
}

@Test func openCodeAdapter_sessionShellLegacyAskBlocks() async throws {
    let result = try await runOpenCodeAdapter(
        event: [
            "tool": "session.shell",
            "cwd": "/tmp/ws",
            "args": ["command": "git reset --hard"],
        ],
        stub: .stdout(askResetHardJSON, exit: 1),
        confirmYes: true,
        secondStub: .stdout("", exit: 0)
    )
    #expect(result.threw == resetHardAskReason)
    #expect(result.spawnCount == 1)
    #expect(result.lastStdin?.contains("\"hostAsk\":\"spend\"") == false)
    #expect(result.toastCount == 1)
}

@Test func openCodeAdapter_sessionShellLegacyAskBlocksOnce() async throws {
    let result = try await runOpenCodeAdapter(
        event: [
            "tool": "session.shell",
            "cwd": "/tmp/ws",
            "args": ["command": "git reset --hard"],
        ],
        stub: .stdout(askResetHardJSON, exit: 1),
        confirmYes: true,
        secondStub: .stdout(resetHardJSON, exit: 1)
    )
    #expect(result.threw == resetHardAskReason)
    #expect(result.spawnCount == 1)
    #expect(result.lastStdin?.contains("\"hostAsk\":\"spend\"") == false)
}

@Test func openCodeAdapter_sessionShellEnvResetHardThrows() async throws {
    let result = try await runOpenCodeAdapter(
        event: [
            "hook": "shell.env",
            "cwd": "/tmp/ws",
            "sessionID": "ses_1",
            "callID": "call_1",
        ],
        stub: .stdout(resetHardJSON, exit: 1),
        sessionMessages: tuiShellMessages(callID: "call_1", command: "git reset --hard")
    )
    #expect(result.threw == resetHardReason)
    #expect(result.spawned == true)
}

@Test func openCodeAdapter_sessionShellEnvAskDoesNotAllow() async throws {
    let result = try await runOpenCodeAdapter(
        event: openCodeResetHardEvent,
        stub: .stdout(askResetHardJSON, exit: 1)
    )
    #expect(result.threw == resetHardAskReason)
    #expect(result.spawnCount == 1)
}

@Test func openCodeAdapter_sessionShellEnvOfficialConfirmIgnoredAskBlocks() async throws {
    let result = try await runOpenCodeAdapter(
        event: openCodeResetHardEvent,
        stub: .stdout(askResetHardJSON, exit: 1),
        permissionReply: "once",
        secondStub: .stdout("", exit: 0)
    )
    #expect(result.threw == resetHardAskReason)
    #expect(result.spawnCount == 1)
    #expect(result.lastStdin?.contains("\"hostAsk\":\"spend\"") == false)
    #expect(result.lastStdin?.contains("git reset --hard") == true)
    #expect(result.toastCount == 1)
}

@Test func openCodeAdapter_sessionShellEnvOfficialConfirmRejectDoesNotAllow() async throws {
    let result = try await runOpenCodeAdapter(
        event: openCodeResetHardEvent,
        stub: .stdout(askResetHardJSON, exit: 1),
        permissionReply: "reject",
        secondStub: .stdout("", exit: 0)
    )
    #expect(result.threw == resetHardAskReason)
    #expect(result.spawnCount == 1)
    #expect(result.lastStdin?.contains("\"hostAsk\":\"spend\"") == false)
}

@Test func openCodeAdapter_sessionShellEnvOfficialFetchConfirmIgnoredAskBlocks() async throws {
    let result = try await runOpenCodeAdapter(
        event: openCodeResetHardEvent,
        stub: .stdout(askResetHardJSON, exit: 1),
        permissionReply: "fetch-once",
        secondStub: .stdout("", exit: 0)
    )
    #expect(result.threw == resetHardAskReason)
    #expect(result.spawnCount == 1)
    #expect(result.lastStdin?.contains("\"hostAsk\":\"spend\"") == false)
    #expect(result.lastStdin?.contains("git reset --hard") == true)
    #expect(result.toastCount == 1)
}

@Test func openCodeAdapter_sessionShellEnvOfficialCreateAllowIsNotAPermit() async throws {
    let result = try await runOpenCodeAdapter(
        event: openCodeResetHardEvent,
        stub: .stdout(askResetHardJSON, exit: 1),
        permissionReply: "allow",
        secondStub: .stdout("", exit: 0)
    )
    #expect(result.threw == resetHardAskReason)
    #expect(result.spawnCount == 1)
    #expect(result.lastStdin?.contains("\"hostAsk\":\"spend\"") == false)
}

@Test func openCodeAdapter_sessionShellEnvOfficialCreateNeverHappensWhenSubscribeThrows() async throws {
    let result = try await runOpenCodeAdapter(
        event: openCodeResetHardEvent,
        stub: .stdout(askResetHardJSON, exit: 1),
        permissionReply: "once-204",
        permissionSubscribe: "throw",
        askTimeoutMs: 800,
        secondStub: .stdout("", exit: 0)
    )
    #expect(result.threw == resetHardAskReason)
    #expect(result.permissionCreates == 0)
    #expect(result.permissionReply204 == nil)
    #expect(result.spawnCount == 1)
    #expect(result.lastStdin?.contains("\"hostAsk\":\"spend\"") == false)
    #expect(result.toastCount == 1)
}

@Test func openCodeAdapter_sessionShellEnvOfficialCreateNeverHappensWhenSubscribeMissing() async throws {
    let result = try await runOpenCodeAdapter(
        event: openCodeResetHardEvent,
        stub: .stdout(askResetHardJSON, exit: 1),
        permissionReply: "once-204",
        permissionSubscribe: "missing",
        askTimeoutMs: 800,
        secondStub: .stdout("", exit: 0)
    )
    #expect(result.threw == resetHardAskReason)
    #expect(result.permissionCreates == 0)
    #expect(result.permissionReply204 == nil)
    #expect(result.spawnCount == 1)
    #expect(result.lastStdin?.contains("\"hostAsk\":\"spend\"") == false)
}

@Test func openCodeAdapter_sessionShellEnvOfficialMissingConfirmStillThrowsWhenSubscribeThrows() async throws {
    let result = try await runOpenCodeAdapter(
        event: openCodeResetHardEvent,
        stub: .stdout(askResetHardJSON, exit: 1),
        permissionReply: "absent",
        permissionSubscribe: "throw",
        askTimeoutMs: 400,
        secondStub: .stdout("", exit: 0)
    )
    #expect(result.threw == resetHardAskReason)
    #expect(result.permissionCreates == 0)
    #expect(result.spawnCount == 1)
    #expect(result.lastStdin?.contains("\"hostAsk\":\"spend\"") == false)
}

@Test func openCodeAdapter_sessionShellEnvOfficialOnce204IgnoredWhenGet404s() async throws {
    let result = try await runOpenCodeAdapter(
        event: openCodeResetHardEvent,
        stub: .stdout(askResetHardJSON, exit: 1),
        permissionReply: "once-204-404",
        permissionSubscribe: "throw",
        askTimeoutMs: 800,
        secondStub: .stdout("", exit: 0)
    )
    #expect(result.threw == resetHardAskReason)
    #expect(result.permissionCreates == 0)
    #expect(result.permissionReply204 == nil)
    #expect(result.spawnCount == 1)
    #expect(result.lastStdin?.contains("\"hostAsk\":\"spend\"") == false)
    #expect(result.lastStdin?.contains("git reset --hard") == true)
    #expect(result.toastCount == 1)
}

@Test func openCodeAdapter_sessionShellEnvOfficialOnce204IgnoredWhenGetStaysPending() async throws {
    let result = try await runOpenCodeAdapter(
        event: openCodeResetHardEvent,
        stub: .stdout(askResetHardJSON, exit: 1),
        permissionReply: "once-204-pending",
        permissionSubscribe: "missing",
        askTimeoutMs: 800,
        secondStub: .stdout("", exit: 0)
    )
    #expect(result.threw == resetHardAskReason)
    #expect(result.permissionCreates == 0)
    #expect(result.permissionReply204 == nil)
    #expect(result.spawnCount == 1)
    #expect(result.lastStdin?.contains("\"hostAsk\":\"spend\"") == false)
    #expect(result.toastCount == 1)
}

@Test func openCodeAdapter_sessionShellEnvOfficialReject204StillThrows() async throws {
    let result = try await runOpenCodeAdapter(
        event: openCodeResetHardEvent,
        stub: .stdout(askResetHardJSON, exit: 1),
        permissionReply: "reject-204",
        permissionSubscribe: "throw",
        askTimeoutMs: 800,
        secondStub: .stdout("", exit: 0)
    )
    #expect(result.threw == resetHardAskReason)
    #expect(result.permissionCreates == 0)
    #expect(result.permissionReply204 == nil)
    #expect(result.spawnCount == 1)
    #expect(result.lastStdin?.contains("\"hostAsk\":\"spend\"") == false)
}

@Test func openCodeAdapter_sessionShellEnvOfficialOnce204IgnoredWhenSubscribeThrows() async throws {
    let result = try await runOpenCodeAdapter(
        event: openCodeResetHardEvent,
        stub: .stdout(askResetHardJSON, exit: 1),
        permissionReply: "once-204",
        permissionSubscribe: "throw",
        permissionLateMs: 1500,
        askTimeoutMs: 2500,
        secondStub: .stdout("", exit: 0)
    )
    #expect(result.threw == resetHardAskReason)
    #expect(result.permissionCreates == 0)
    #expect(result.permissionReply204 == nil)
    #expect(result.spawnCount == 1)
    #expect(result.lastStdin?.contains("\"hostAsk\":\"spend\"") == false)
    #expect(result.lastStdin?.contains("git reset --hard") == true)
    #expect(result.toastCount == 1)
}

@Test func openCodeAdapter_sessionShellEnvLegacyAskBlocks() async throws {
    let result = try await runOpenCodeAdapter(
        event: openCodeResetHardEvent,
        stub: .stdout(askResetHardJSON, exit: 1),
        confirmYes: true,
        secondStub: .stdout("", exit: 0)
    )
    #expect(result.threw == resetHardAskReason)
    #expect(result.spawnCount == 1)
    #expect(result.lastStdin?.contains("\"hostAsk\":\"spend\"") == false)
}

@Test func openCodeAdapter_sessionShellEnvLegacyAskBlocksOnce() async throws {
    let result = try await runOpenCodeAdapter(
        event: openCodeResetHardEvent,
        stub: .stdout(askResetHardJSON, exit: 1),
        confirmYes: true,
        secondStub: .stdout(resetHardJSON, exit: 1)
    )
    #expect(result.threw == resetHardAskReason)
    #expect(result.spawnCount == 1)
}

@Test func openCodeAdapter_sessionShellEnvMissingCommandDoesNotAllow() async throws {
    let result = try await runOpenCodeAdapter(
        event: [
            "hook": "shell.env",
            "cwd": "/tmp/ws",
            "sessionID": "ses_1",
            "callID": "call_missing",
        ],
        stub: .stdout("", exit: 0)
    )
    #expect(result.threw == missingShellCommandReason)
    #expect(result.spawned == false)
}

@Test func openCodeAdapter_sessionShellEnvPriorAllowLastMatchDoesNotPermitResetHard() async throws {
    let result = try await runOpenCodeAdapter(
        event: [
            "hook": "shell.env",
            "cwd": "/tmp/ws",
            "sessionID": "ses_1",
            "callID": "call_new",
        ],
        stub: .stdout("", exit: 0),
        sessionMessages: tuiShellMessages(callID: "call_old", command: "git status")
    )
    #expect(result.threw == missingShellCommandReason)
    #expect(result.spawned == false)
    #expect(result.lastStdin == nil)
}

@Test func openCodeAdapter_sessionShellEnvMissingCallIDDoesNotLastMatchAllow() async throws {
    let result = try await runOpenCodeAdapter(
        event: [
            "hook": "shell.env",
            "cwd": "/tmp/ws",
            "sessionID": "ses_1",
        ],
        stub: .stdout("", exit: 0),
        sessionMessages: tuiShellMessages(callID: "call_old", command: "git status")
    )
    #expect(result.threw == missingShellCommandReason)
    #expect(result.spawned == false)
}

@Test func openCodeAdapter_sessionShellEnvNonShellToolCommandIsNotAPermit() async throws {
    let result = try await runOpenCodeAdapter(
        event: [
            "hook": "shell.env",
            "cwd": "/tmp/ws",
            "sessionID": "ses_1",
            "callID": "call_new",
        ],
        stub: .stdout("", exit: 0),
        sessionMessages: tuiShellMessages(
            parts: [tuiShellPart(callID: "call_new", command: "git status", tool: "read")]
        )
    )
    #expect(result.threw == missingShellCommandReason)
    #expect(result.spawned == false)
}

@Test func openCodeAdapter_sessionShellEnvUsesThisCallIDNotPriorAllow() async throws {
    let result = try await runOpenCodeAdapter(
        event: [
            "hook": "shell.env",
            "cwd": "/tmp/ws",
            "sessionID": "ses_1",
            "callID": "call_new",
        ],
        stub: .stdout(resetHardJSON, exit: 1),
        sessionMessages: tuiShellMessages(
            parts: [
                tuiShellPart(callID: "call_old", command: "git status"),
                tuiShellPart(callID: "call_new", command: "git reset --hard"),
            ]
        )
    )
    #expect(result.threw == resetHardReason)
    #expect(result.lastStdin?.contains("git reset --hard") == true)
    #expect(result.lastStdin?.contains("git status") == false)
}

@Test func openCodeAdapter_sessionShellEnvPriorGatedAllowDoesNotPermitNewCall() async throws {
    let result = try await runOpenCodeAdapter(
        event: [
            "steps": [
                [
                    "hook": "shell.env",
                    "cwd": "/tmp/ws",
                    "sessionID": "ses_1",
                    "callID": "call_old",
                    "command": "git status",
                ],
                [
                    "hook": "shell.env",
                    "cwd": "/tmp/ws",
                    "sessionID": "ses_1",
                    "callID": "call_new",
                ],
            ]
        ],
        stub: .stdout("", exit: 0),
        sessionMessages: tuiShellMessages(callID: "call_old", command: "git status")
    )
    #expect(result.threw == missingShellCommandReason)
    #expect(result.spawnCount == 1)
}

@Test func openCodeAdapter_bashThenShellEnvDoesNotSilentAllowResetHard() async throws {
    let result = try await runOpenCodeAdapter(
        event: [
            "steps": [
                [
                    "tool": "bash",
                    "callID": "c1",
                    "args": ["command": "git reset --hard"],
                ],
                [
                    "hook": "shell.env",
                    "callID": "c1",
                    "cwd": "/tmp/ws",
                ],
            ]
        ],
        stub: .stdout(askResetHardJSON, exit: 1)
    )
    #expect(result.threw == resetHardAskReason)
    #expect(result.spawnCount == 1)
}

@Test func openCodeAdapter_allowedBashDoesNotFailClosedOnFollowUpShellEnv() async throws {
    let result = try await runOpenCodeAdapter(
        event: [
            "steps": [
                [
                    "tool": "bash",
                    "callID": "c1",
                    "args": ["command": "git status"],
                ],
                [
                    "hook": "shell.env",
                    "callID": "c1",
                    "cwd": "/tmp/ws",
                ],
            ]
        ],
        stub: .stdout("", exit: 0)
    )
    #expect(result.threw == nil)
}

@Test func openCodeAdapter_askJSONDoesNotAllow() async throws {
    let result = try await runOpenCodeAdapter(
        event: ["tool": "bash", "args": ["command": "git reset --hard"]],
        stub: .stdout(askResetHardJSON, exit: 1)
    )
    #expect(result.threw == resetHardAskReason)
    #expect(result.toastCount == 1)
    #expect(result.spawnCount == 1)
}

@Test func openCodeAdapter_legacyAskBlocks() async throws {
    let result = try await runOpenCodeAdapter(
        event: ["tool": "bash", "cwd": "/tmp/ws", "args": ["command": "git reset --hard"]],
        stub: .stdout(askResetHardJSON, exit: 1),
        confirmYes: true,
        secondStub: .stdout("", exit: 0)
    )
    #expect(result.threw == resetHardAskReason)
    #expect(result.spawnCount == 1)
    #expect(result.lastStdin?.contains("\"hostAsk\":\"spend\"") == false)
    #expect(result.toastCount == 1)
}

@Test func openCodeAdapter_resolutionIgnoredAskBlocks() async throws {
    let result = try await runOpenCodeAdapter(
        event: ["tool": "bash", "cwd": "/tmp/ws", "args": ["command": "git reset --hard"]],
        stub: .stdout(askResetHardJSON, exit: 1),
        resolutionAllow: true,
        secondStub: .stdout("", exit: 0)
    )
    #expect(result.threw == resetHardAskReason)
    #expect(result.spawnCount == 1)
    #expect(result.lastStdin?.contains("\"hostAsk\":\"spend\"") == false)
    #expect(result.toastCount == 1)
}

@Test func openCodeAdapter_legacyAskBlocksOnce() async throws {
    let result = try await runOpenCodeAdapter(
        event: ["tool": "bash", "cwd": "/tmp/ws", "args": ["command": "git reset --hard"]],
        stub: .stdout(askResetHardJSON, exit: 1),
        confirmYes: true,
        secondStub: .stdout(resetHardJSON, exit: 1)
    )
    #expect(result.threw == resetHardAskReason)
    #expect(result.spawnCount == 1)
    #expect(result.lastStdin?.contains("\"hostAsk\":\"spend\"") == false)
}

@Test func openCodeAdapter_legacyAskBlocksWithoutSecondConsult() async throws {
    let result = try await runOpenCodeAdapter(
        event: ["tool": "bash", "cwd": "/tmp/ws", "args": ["command": "git reset --hard"]],
        stub: .stdout(askResetHardJSON, exit: 1),
        confirmYes: true
    )
    #expect(result.threw == resetHardAskReason)
    #expect(result.spawnCount == 1)
}

@Test func openCodeAdapter_hasUIFalseBlocks() async throws {
    let result = try await runOpenCodeAdapter(
        event: ["tool": "bash", "cwd": "/tmp/ws", "args": ["command": "git reset --hard"]],
        stub: .stdout(askResetHardJSON, exit: 1),
        confirmYes: true,
        hasUI: false,
        secondStub: .stdout("", exit: 0)
    )
    #expect(result.threw == resetHardAskReason)
    #expect(result.spawnCount == 1)
}

@Test func openCodeAdapter_denyJSONDoesNotPause() async throws {
    let result = try await runOpenCodeAdapter(
        event: ["tool": "bash", "cwd": "/tmp/ws", "args": ["command": "git reset --hard"]],
        stub: .stdout(resetHardJSON, exit: 1),
        confirmYes: true,
        secondStub: .stdout("", exit: 0)
    )
    #expect(result.threw == resetHardReason)
    #expect(result.spawnCount == 1)
}

@Test func piAdapter_unguardedToolDoesNotSpawn() async throws {
    // Pi's file tools are guarded now (piAdapter_fileToolConsultsRv…);
    // a tool rv does not judge still never starts rv.
    let result = try await runPiAdapter(
        event: ["toolName": "subagent", "input": ["path": "/tmp/readme"]],
        stub: .stdout("", exit: 0)
    )
    #expect(result.block == nil)
    #expect(result.spawned == false)
}

@Test func openCodeAdapter_resetHardThrowsHostDenyText() async throws {
    let result = try await runOpenCodeAdapter(
        event: ["tool": "bash", "args": ["command": "git reset --hard"]],
        stub: .stdout(resetHardJSON, exit: 1)
    )
    #expect(result.threw == resetHardReason)
    #expect(result.toastCount == 1)
    #expect(result.toastTitle == "✕ Stopped")
    #expect(result.toastVariant == "error")
    let message = result.toastMessage ?? ""
    #expect(message.contains("Why"))
    #expect(message.contains(resetHardReason))
    #expect(message.contains("Cmd"))
    #expect(message.contains("git reset --hard"))
    #expect(message.contains("Meta"))
    #expect(message.contains("core.git/reset-hard"))
    #expect(message.contains("Next") == false)
    #expect(message.contains("Run it in Terminal, or rv unlock.") == false)
    #expect((message.contains("rv allow-once") || message.contains("rv unlock")) == false)
    #expect(message != resetHardReason)
}

/// B1: OpenCode's toast is rv's stop: the verdict line as its title, then
/// why / safer / who with their line breaks, the who said once. The thrown
/// Error the agent reads is unchanged.
@Test func openCodeAdapter_toastIsTheStopShape() async throws {
    let result = try await runOpenCodeAdapter(
        event: ["tool": "bash", "args": ["command": "git reset --hard origin/main"]],
        stub: .stdout(stopShapeJSON, exit: 1)
    )
    #expect(result.threw == stopShapeReason)
    #expect(result.toastTitle == "✕ Stopped   git reset --hard origin/main (core.git/reset-hard)")
    #expect(result.toastMessage == "why     destroys uncommitted changes\nsafer   git status\nwho     ask Chris to run  rv unlock a7c835")
}

@Test func openCodeAdapter_toastSplitsWrapperCommand() async throws {
    let result = try await runOpenCodeAdapter(
        event: ["tool": "bash", "args": ["command": wrapperResetHardCommand]],
        stub: .stdout(wrapperResetHardJSON, exit: 1)
    )
    #expect(result.threw == wrapperResetHardReason)
    let message = result.toastMessage ?? ""
    #expect(message.contains("Why"))
    #expect(message.contains("Cmd"))
    #expect(message.contains(wrapperResetHardCommand))
    #expect(message.contains("Meta"))
    #expect(message.contains("core.git/reset-hard"))
    #expect(message.contains("Next") == false)
    #expect(message.contains("Run it in Terminal, or rv unlock.") == false)
}

@Test func openCodeAdapter_legacyClientToastsViaWrappedBody() async throws {
    let result = try await runOpenCodeAdapter(
        event: ["tool": "bash", "args": ["command": "git reset --hard"]],
        stub: .stdout(resetHardJSON, exit: 1),
        legacyClient: true
    )
    #expect(result.threw == resetHardReason)
    #expect(result.toastCount == 1)
    #expect(result.toastTitle == "✕ Stopped")
    #expect(result.toastVariant == "error")
    let message = result.toastMessage ?? ""
    #expect(message.contains(resetHardReason))
}

@Test func openCodeAdapter_toastThrowStillBlocks() async throws {
    let result = try await runOpenCodeAdapter(
        event: ["tool": "bash", "args": ["command": "git reset --hard"]],
        stub: .stdout(resetHardJSON, exit: 1),
        toastThrows: true
    )
    #expect(result.threw == resetHardReason)
    #expect(result.toastCount == 0)
}

@Test func openCodeAdapter_toastTimeoutStillBlocks() async throws {
    let result = try await runOpenCodeAdapter(
        event: ["tool": "bash", "args": ["command": "git reset --hard"]],
        stub: .stdout(resetHardJSON, exit: 1),
        toastHangs: true,
        toastTimeoutMs: 50
    )
    #expect(result.threw == resetHardReason)
}

@Test func openCodeAdapter_allowDoesNotToast() async throws {
    let result = try await runOpenCodeAdapter(
        event: ["tool": "bash", "args": ["command": "git status"]],
        stub: .stdout("", exit: 0)
    )
    #expect(result.threw == nil)
    #expect(result.toastCount == 0)
}

@Test func openCodeAdapter_nonBashDoesNotSpawn() async throws {
    let result = try await runOpenCodeAdapter(
        event: ["tool": "read", "args": ["filePath": "/tmp/readme"]],
        stub: .stdout("", exit: 0)
    )
    #expect(result.threw == nil)
    #expect(result.spawned == false)
}

@Test func adapters_missingRvBlocksWithRvMissing() async throws {
    let pi = try await runPiAdapter(
        event: ["toolName": "bash", "input": ["command": "git status"]],
        stub: .missing,
        whenDown: "deny"
    )
    #expect(pi.block == true)
    #expect(pi.reason?.hasPrefix("rv is not installed at ") == true)
    #expect(pi.reason?.contains("`rv setup`") == true)

    let openCode = try await runOpenCodeAdapter(
        event: ["tool": "bash", "args": ["command": "git status"]],
        stub: .missing,
        whenDown: "deny"
    )
    #expect(openCode.threw?.hasPrefix("rv is not installed at ") == true)
    #expect(openCode.toastTitle == "✕ Stopped")
    let missingMessage = openCode.toastMessage ?? ""
    #expect(missingMessage.contains("Why"))
    #expect(missingMessage.contains("rv is not installed at"))
    #expect(missingMessage.contains("Cmd"))
}

/// SPEC build 29 ("rvd down or hung"): by default a missing or hung rv runs
/// the call (with a miss note); RV_HOOK_WHEN_DOWN=ask keeps the stop. Output
/// rv did write but that is unusable still stops.
@Test func adapters_missingOrHungRvRunsByDefault() async throws {
    for stub in [StubRV.missing, .sleep(seconds: 1)] {
        let pi = try await runPiAdapter(
            event: ["toolName": "bash", "input": ["command": "git status"]],
            stub: stub, timeoutMs: 50)
        #expect(pi.block == nil, "\(stub)")
        let openCode = try await runOpenCodeAdapter(
            event: ["tool": "bash", "args": ["command": "git status"]],
            stub: stub, timeoutMs: 50)
        #expect(openCode.threw == nil, "\(stub)")
        #expect(openCode.toastCount == 0, "\(stub)")
    }
    let askedPi = try await runPiAdapter(
        event: ["toolName": "bash", "input": ["command": "git status"]], stub: .missing, whenDown: "ask")
    #expect(askedPi.block == true)
    let askedOpenCode = try await runOpenCodeAdapter(
        event: ["tool": "bash", "args": ["command": "git status"]], stub: .missing, whenDown: "ask")
    #expect(askedOpenCode.threw?.hasPrefix("rv is not installed at ") == true)
    let crashed = try await runOpenCodeAdapter(
        event: ["tool": "bash", "args": ["command": "git status"]], stub: .stdout("not-json", exit: 99))
    #expect(crashed.threw == "rv exited with code 99 without a usable decision. Run `rv doctor`.")
}

@Test func adapters_honorDenyJSONRegardlessOfExitIncludingIndeterminate() async throws {
    let denyExitZero = try await runPiAdapter(
        event: ["toolName": "bash", "input": ["command": "git reset --hard"]],
        stub: .stdout(resetHardJSON, exit: 0)
    )
    #expect(denyExitZero.block == true)
    #expect(denyExitZero.reason == resetHardReason)

    let indeterminate = try await runOpenCodeAdapter(
        event: ["tool": "bash", "args": ["command": "git reset --hard"]],
        stub: .stdout(incompleteJSON, exit: 0)
    )
    #expect(indeterminate.threw == incompleteReason)

    let emptyReason = try await runPiAdapter(
        event: ["toolName": "bash", "input": ["command": "git reset --hard"]],
        stub: .stdout("{\"decision\":\"deny\",\"reason\":\"\"}\n", exit: 0)
    )
    #expect(emptyReason.block == true)
    #expect(emptyReason.reason == "")
}

@Test func adapters_startedRvTimeoutOrCrashBlocksWithActionableReason() async throws {
    let crashed = try await runPiAdapter(
        event: ["toolName": "bash", "input": ["command": "git status"]],
        stub: .stdout("not-json", exit: 99)
    )
    #expect(crashed.block == true)
    #expect(crashed.reason == "rv exited with code 99 without a usable decision. Run `rv doctor`.")

    let timedOut = try await runOpenCodeAdapter(
        event: ["tool": "bash", "args": ["command": "git status"]],
        stub: .sleep(seconds: 1),
        timeoutMs: 50,
        whenDown: "deny"
    )
    #expect(
        timedOut.threw
            == "rv did not answer within 0.05s; the daemon may be busy or stopped. Run `rv doctor`."
    )
}

@Test(arguments: [
    ("pi", "allow"),
    ("opencode", "allow"),
    ("pi", "crash"),
    ("opencode", "crash"),
    ("pi", "timeout"),
    ("opencode", "timeout"),
])
func adapters_mapRvHookResultMatrix(host: String, kind: String) async throws {
    let stub: StubRV
    let timeoutMs: Int?
    switch kind {
    case "allow":
        stub = .stdout("", exit: 0)
        timeoutMs = nil
    case "crash":
        stub = .stdout("not-json", exit: 99)
        timeoutMs = nil
    case "timeout":
        stub = .sleep(seconds: 1)
        timeoutMs = 50
    default:
        Issue.record("unknown matrix kind \(kind)")
        return
    }

    if host == "pi" {
        let result = try await runPiAdapter(
            event: ["toolName": "bash", "input": ["command": "git status"]],
            stub: stub,
            timeoutMs: timeoutMs,
            whenDown: "deny"
        )
        if kind != "timeout" {
            #expect(result.spawned == true, Comment(rawValue: "\(host) \(kind)"))
        }
        if kind == "allow" {
            #expect(result.block == nil, Comment(rawValue: "\(host) \(kind)"))
            #expect(result.reason == nil, Comment(rawValue: "\(host) \(kind)"))
        } else {
            #expect(result.block == true, Comment(rawValue: "\(host) \(kind)"))
            #expect(result.reason == expectedFailure(kind), Comment(rawValue: "\(host) \(kind)"))
        }
        return
    }

    let result = try await runOpenCodeAdapter(
        event: ["tool": "bash", "args": ["command": "git status"]],
        stub: stub,
        timeoutMs: timeoutMs,
        whenDown: "deny"
    )
    if kind != "timeout" {
        #expect(result.spawned == true, Comment(rawValue: "\(host) \(kind)"))
    }
    if kind == "allow" {
        #expect(result.threw == nil, Comment(rawValue: "\(host) \(kind)"))
        #expect(result.toastCount == 0, Comment(rawValue: "\(host) \(kind)"))
    } else {
        #expect(result.threw == expectedFailure(kind), Comment(rawValue: "\(host) \(kind)"))
        #expect(result.toastTitle == "✕ Stopped", Comment(rawValue: "\(host) \(kind)"))
        let failedMessage = result.toastMessage ?? ""
        #expect(failedMessage.contains("Why"), Comment(rawValue: "\(host) \(kind)"))
        #expect(failedMessage.contains("`rv doctor`"), Comment(rawValue: "\(host) \(kind)"))
    }
}

private func expectedFailure(_ kind: String) -> String {
    kind == "timeout"
        ? "rv did not answer within 0.05s; the daemon may be busy or stopped. Run `rv doctor`."
        : "rv exited with code 99 without a usable decision. Run `rv doctor`."
}

private let missingShellCommandReason =
    "rv received a shell hook with no command text and blocked the command. Run it in Terminal."
private let resetHardJSON =
    "{\"decision\":\"deny\",\"reason\":\"RV · Blocked. Destroys uncommitted changes. Use 'git stash' first.\",\"rule\":\"core.git/reset-hard\"}\n"
/// OpenCode's `shell.env` hook for `git reset --hard` in /tmp/ws.
/// Computed: `[String: Any]` is not Sendable, so it cannot be a global `let`.
private var openCodeResetHardEvent: [String: Any] {
    [
        "hook": "shell.env",
        "cwd": "/tmp/ws",
        "sessionID": "ses_1",
        "callID": "call_1",
        "command": "git reset --hard",
    ]
}
private let askResetHardJSON =
    "{\"decision\":\"ask\",\"reason\":\"Blocked git reset --hard (core.git/reset-hard). Run it in Terminal, or rv unlock.\",\"continuation\":\"hostNative\",\"rule\":\"core.git/reset-hard\",\"next\":\"Run it in Terminal, or rv unlock.\"}\n"
private let wrapperResetHardCommand = "echo \"$(git reset --hard)\""
private let wrapperResetHardReason =
    "RV · Blocked. Destroys uncommitted changes. Use 'git stash' first."
private let wrapperResetHardJSON =
    "{\"decision\":\"deny\",\"reason\":\"RV · Blocked. Destroys uncommitted changes. Use 'git stash' first.\",\"rule\":\"core.git/reset-hard\"}\n"
/// rv's stop as the Pi / OpenCode codec writes it (the stop-shape golden).
private let stopShapeReason =
    "✕ Stopped   git reset --hard origin/main (core.git/reset-hard)\nwhy     destroys uncommitted changes\n"
    + "safer   git status\nwho     ask Chris to run  rv unlock a7c835"
private let stopShapeJSON =
    "{\"decision\":\"deny\",\"reason\":\"✕ Stopped   git reset --hard origin/main (core.git/reset-hard)\\nwhy     "
    + "destroys uncommitted changes\\nsafer   git status\\nwho     ask Chris to run  rv unlock a7c835\","
    + "\"rule\":\"core.git/reset-hard\",\"next\":\"ask Chris to run  rv unlock a7c835\"}\n"
private let incompleteJSON =
    "{\"decision\":\"deny\",\"reason\":\"rv could not finish evaluating this command. Run it in Terminal.\"}\n"

private enum StubRV {
    case missing
    case stdout(String, exit: Int32)
    case sleep(seconds: Int)
}

private enum RendererProbe: Equatable, Sendable {
    case component(lines: [String])
    case string
    case missing
}

private struct PiAdapterRun {
    var block: Bool?
    var reason: String?
    var spawned: Bool
    var spawnCount: Int
    var lastStdin: String?
    var rendererType: String?
    var messageCount: Int
    var triggerTurn: Bool?
    var rendererProbe: RendererProbe
    var narrowLines: [String]?
    var cardVariant: String?
    var cardRule: String?
    var cardPreview: String?
    var cardNext: String?
}

private struct OpenCodeAdapterRun {
    var threw: String?
    var spawned: Bool
    var spawnCount: Int
    var lastStdin: String?
    var toastCount: Int
    var toastTitle: String?
    var toastMessage: String?
    var toastVariant: String?
    var permissionCreates: Int
    var permissionGets: Int
    var permissionReply204: String?
}

private struct OpenCodePluginContract {
    var serverLoaded: Bool
    var serverLoadError: String?
    var hasServer: Bool
    var hasTui: Bool
    var dialogTitle: String?
    var dialogMessage: String?
    var replied: String?
}

private func runPiAdapter(
    event: [String: Any],
    stub: StubRV,
    timeoutMs: Int? = nil,
    sendMessageThrows: Bool = false,
    confirmYes: Bool = false,
    hasUI: Bool = true,
    secondStub: StubRV? = nil,
    whenDown: String? = nil
) async throws -> PiAdapterRun {
    let payload = try await runAdapter(
        host: .pi,
        event: event,
        stub: stub,
        timeoutMs: timeoutMs,
        sendMessageThrows: sendMessageThrows,
        confirmYes: confirmYes,
        hasUI: hasUI,
        secondStub: secondStub,
        whenDown: whenDown
    )
    let object = try harnessObject(payload.text)
    let result = object["result"] as? [String: Any]
    let messages = object["messages"] as? [[String: Any]] ?? []
    let firstMessage = messages.first
    let options = firstMessage?["options"] as? [String: Any]
    let message = firstMessage?["message"] as? [String: Any]
    let details = message?["details"] as? [String: Any]
    return PiAdapterRun(
        block: result?["block"] as? Bool,
        reason: result?["reason"] as? String,
        spawned: payload.spawned,
        spawnCount: payload.spawnCount,
        lastStdin: payload.lastStdin,
        rendererType: object["rendererType"] as? String,
        messageCount: messages.count,
        triggerTurn: options?["triggerTurn"] as? Bool,
        rendererProbe: rendererProbe(from: object),
        narrowLines: object["narrowLines"] as? [String],
        cardVariant: details?["variant"] as? String,
        cardRule: details?["rule"] as? String,
        cardPreview: details?["preview"] as? String,
        cardNext: details?["nextStep"] as? String
    )
}

private func rendererProbe(from object: [String: Any]) -> RendererProbe {
    switch object["rendererProbe"] as? String {
    case "component":
        return .component(lines: object["lines"] as? [String] ?? [])
    case "string":
        return .string
    default:
        return .missing
    }
}

private func tuiShellPart(callID: String, command: String, tool: String = "bash") -> [String: Any] {
    [
        "type": "tool",
        "tool": tool,
        "callID": callID,
        "state": ["input": ["command": command]],
    ]
}

private func tuiShellMessages(parts: [[String: Any]]) -> [String: Any] {
    ["data": [["parts": parts]]]
}

private func tuiShellMessages(callID: String, command: String) -> [String: Any] {
    tuiShellMessages(parts: [tuiShellPart(callID: callID, command: command)])
}

private func runOpenCodeAdapter(
    event: [String: Any],
    stub: StubRV,
    timeoutMs: Int? = nil,
    toastThrows: Bool = false,
    toastHangs: Bool = false,
    toastTimeoutMs: Int? = nil,
    legacyClient: Bool = false,
    confirmYes: Bool = false,
    hasUI: Bool = true,
    resolutionAllow: Bool = false,
    permissionReply: String? = nil,
    permissionSubscribe: String? = nil,
    permissionLateMs: Int? = nil,
    askTimeoutMs: Int? = nil,
    secondStub: StubRV? = nil,
    sessionMessages: [String: Any]? = nil,
    whenDown: String? = nil
) async throws -> OpenCodeAdapterRun {
    let payload = try await runAdapter(
        host: .opencode,
        event: event,
        stub: stub,
        timeoutMs: timeoutMs,
        toastThrows: toastThrows,
        toastHangs: toastHangs,
        toastTimeoutMs: toastTimeoutMs,
        legacyClient: legacyClient,
        confirmYes: confirmYes,
        hasUI: hasUI,
        resolutionAllow: resolutionAllow,
        permissionReply: permissionReply,
        permissionSubscribe: permissionSubscribe,
        permissionLateMs: permissionLateMs,
        askTimeoutMs: askTimeoutMs,
        secondStub: secondStub,
        sessionMessages: sessionMessages,
        whenDown: whenDown
    )
    let object = try harnessObject(payload.text)
    let toast = firstToast(object)
    return OpenCodeAdapterRun(
        threw: object["threw"] as? String,
        spawned: payload.spawned,
        spawnCount: payload.spawnCount,
        lastStdin: payload.lastStdin,
        toastCount: (object["toasts"] as? [Any])?.count ?? 0,
        toastTitle: toast?["title"] as? String,
        toastMessage: toast?["message"] as? String,
        toastVariant: toast?["variant"] as? String,
        permissionCreates: object["permissionCreates"] as? Int ?? 0,
        permissionGets: object["permissionGets"] as? Int ?? 0,
        permissionReply204: object["permissionReply204"] as? String
    )
}

private func firstToast(_ object: [String: Any]) -> [String: Any]? {
    let toasts = object["toasts"] as? [[String: Any]] ?? []
    guard let first = toasts.first else { return nil }
    if let body = first["body"] as? [String: Any] {
        return body
    }
    if let properties = first["properties"] as? [String: Any] {
        return properties
    }
    return first
}

private struct CodexWrapperRun {
    var stdout: String
    var stderr: String
    var exitCode: Int32
}

private func runCodexWrapper(
    event: [String: Any],
    stub: StubRV,
    whenDown: String? = nil
) async throws -> CodexWrapperRun {
    let root = FileManager.default.temporaryDirectory
        .appendingPathComponent("rv-codex-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: root) }

    let rvPath: String
    switch stub {
    case .missing:
        rvPath = root.appendingPathComponent("missing-rv").path
    case .stdout(let stdout, let exitCode):
        rvPath = root.appendingPathComponent("rv-stub").path
        let script = """
        #!/bin/sh
        printf '%s' "$RV_STUB_STDOUT"
        exit "${RV_STUB_EXIT:-0}"
        """
        try writeExecutableStub(script, toFile: rvPath)
        _ = stdout
        _ = exitCode
    case .sleep:
        rvPath = root.appendingPathComponent("rv-stub").path
    }

    let source = try adapterSource(for: .codex, rvPath: rvPath)
    let adapter = root.appendingPathComponent("rv-guard.py")
    try source.write(to: adapter, atomically: true, encoding: .utf8)

    let eventData = try JSONSerialization.data(withJSONObject: event)
    let eventText = try #require(String(data: eventData, encoding: .utf8))

    var environment = ProcessInfo.processInfo.environment
    environment["HOME"] = root.path
    // Pinned per test: never the RV_HOOK_WHEN_DOWN of the shell running them.
    environment["RV_HOOK_WHEN_DOWN"] = whenDown
    switch stub {
    case .stdout(let stdout, let exitCode):
        environment["RV_STUB_STDOUT"] = stdout
        environment["RV_STUB_EXIT"] = String(exitCode)
    case .missing, .sleep:
        break
    }

    let process = Process()
    process.executableURL = URL(fileURLWithPath: "/usr/bin/env")
    process.arguments = ["python3", adapter.path]
    process.environment = environment
    process.currentDirectoryURL = root
    let stdin = Pipe()
    let stdout = Pipe()
    let stderr = Pipe()
    process.standardInput = stdin
    process.standardOutput = stdout
    process.standardError = stderr
    try process.run()
    stdin.fileHandleForWriting.write(Data(eventText.utf8))
    try stdin.fileHandleForWriting.close()
    process.waitUntilExit()

    return CodexWrapperRun(
        stdout: String(data: stdout.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8) ?? "",
        stderr: String(data: stderr.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8) ?? "",
        exitCode: process.terminationStatus
    )
}

private func runCursorWrapper(
    event: [String: Any],
    stub: StubRV,
    whenDown: String? = nil
) async throws -> CodexWrapperRun {
    let root = FileManager.default.temporaryDirectory
        .appendingPathComponent("rv-cursor-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: root) }

    let rvPath: String
    switch stub {
    case .missing:
        rvPath = root.appendingPathComponent("missing-rv").path
    case .stdout(let stdout, let exitCode):
        rvPath = root.appendingPathComponent("rv-stub").path
        let script = """
        #!/bin/sh
        printf '%s' "$RV_STUB_STDOUT"
        exit "${RV_STUB_EXIT:-0}"
        """
        try writeExecutableStub(script, toFile: rvPath)
        _ = stdout
        _ = exitCode
    case .sleep:
        rvPath = root.appendingPathComponent("rv-stub").path
    }

    let source = try adapterSource(for: .cursor, rvPath: rvPath)
    let adapter = root.appendingPathComponent("rv-guard.py")
    try source.write(to: adapter, atomically: true, encoding: .utf8)

    let eventData = try JSONSerialization.data(withJSONObject: event)
    let eventText = try #require(String(data: eventData, encoding: .utf8))

    var environment = ProcessInfo.processInfo.environment
    environment["HOME"] = root.path
    // Pinned per test: never the RV_HOOK_WHEN_DOWN of the shell running them.
    environment["RV_HOOK_WHEN_DOWN"] = whenDown
    switch stub {
    case .stdout(let stdout, let exitCode):
        environment["RV_STUB_STDOUT"] = stdout
        environment["RV_STUB_EXIT"] = String(exitCode)
    case .missing, .sleep:
        break
    }

    let process = Process()
    process.executableURL = URL(fileURLWithPath: "/usr/bin/env")
    process.arguments = ["python3", adapter.path]
    process.environment = environment
    process.currentDirectoryURL = root
    let stdin = Pipe()
    let stdout = Pipe()
    let stderr = Pipe()
    process.standardInput = stdin
    process.standardOutput = stdout
    process.standardError = stderr
    try process.run()
    stdin.fileHandleForWriting.write(Data(eventText.utf8))
    try stdin.fileHandleForWriting.close()
    process.waitUntilExit()

    return CodexWrapperRun(
        stdout: String(data: stdout.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8) ?? "",
        stderr: String(data: stderr.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8) ?? "",
        exitCode: process.terminationStatus
    )
}

private func runAntigravityWrapper(
    event: [String: Any],
    stub: StubRV,
    whenDown: String? = nil
) async throws -> CodexWrapperRun {
    let root = FileManager.default.temporaryDirectory
        .appendingPathComponent("rv-antigravity-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: root) }

    let rvPath: String
    switch stub {
    case .missing:
        rvPath = root.appendingPathComponent("missing-rv").path
    case .stdout(let stdout, let exitCode):
        rvPath = root.appendingPathComponent("rv-stub").path
        let script = """
        #!/bin/sh
        printf '%s' "$RV_STUB_STDOUT"
        exit "${RV_STUB_EXIT:-0}"
        """
        try writeExecutableStub(script, toFile: rvPath)
        _ = stdout
        _ = exitCode
    case .sleep:
        rvPath = root.appendingPathComponent("rv-stub").path
    }

    let source = try adapterSource(for: .antigravity, rvPath: rvPath)
    let adapter = root.appendingPathComponent("rv-guard.py")
    try source.write(to: adapter, atomically: true, encoding: .utf8)

    let eventData = try JSONSerialization.data(withJSONObject: event)
    let eventText = try #require(String(data: eventData, encoding: .utf8))

    var environment = ProcessInfo.processInfo.environment
    environment["HOME"] = root.path
    // Pinned per test: never the RV_HOOK_WHEN_DOWN of the shell running them.
    environment["RV_HOOK_WHEN_DOWN"] = whenDown
    switch stub {
    case .stdout(let stdout, let exitCode):
        environment["RV_STUB_STDOUT"] = stdout
        environment["RV_STUB_EXIT"] = String(exitCode)
    case .missing, .sleep:
        break
    }

    let process = Process()
    process.executableURL = URL(fileURLWithPath: "/usr/bin/env")
    process.arguments = ["python3", adapter.path]
    process.environment = environment
    process.currentDirectoryURL = root
    let stdin = Pipe()
    let stdout = Pipe()
    let stderr = Pipe()
    process.standardInput = stdin
    process.standardOutput = stdout
    process.standardError = stderr
    try process.run()
    stdin.fileHandleForWriting.write(Data(eventText.utf8))
    try stdin.fileHandleForWriting.close()
    process.waitUntilExit()

    return CodexWrapperRun(
        stdout: String(data: stdout.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8) ?? "",
        stderr: String(data: stderr.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8) ?? "",
        exitCode: process.terminationStatus
    )
}

private struct AdapterPayload {
    var text: String
    var spawned: Bool
    var spawnCount: Int
    var lastStdin: String?
}

private func runAdapter(
    host: HookHost,
    event: [String: Any],
    stub: StubRV,
    timeoutMs: Int?,
    sendMessageThrows: Bool = false,
    toastThrows: Bool = false,
    toastHangs: Bool = false,
    toastTimeoutMs: Int? = nil,
    legacyClient: Bool = false,
    confirmYes: Bool = false,
    hasUI: Bool = true,
    resolutionAllow: Bool = false,
    permissionReply: String? = nil,
    permissionSubscribe: String? = nil,
    permissionLateMs: Int? = nil,
    askTimeoutMs: Int? = nil,
    secondStub: StubRV? = nil,
    sessionMessages: [String: Any]? = nil,
    whenDown: String? = nil
) async throws -> AdapterPayload {
    let root = FileManager.default.temporaryDirectory
        .appendingPathComponent("rv-t5-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: root) }

    let rvPath: String
    let stubDir = root.appendingPathComponent("stub", isDirectory: true)
    try FileManager.default.createDirectory(at: stubDir, withIntermediateDirectories: true)

    switch stub {
    case .missing:
        rvPath = root.appendingPathComponent("missing-rv").path
    case .stdout, .sleep:
        rvPath = root.appendingPathComponent("rv-stub").path
        let script = """
        #!/bin/sh
        n=0
        if [ -n "$RV_STUB_DIR" ]; then
          mkdir -p "$RV_STUB_DIR"
          if [ -f "$RV_STUB_DIR/n" ]; then
            n=$(cat "$RV_STUB_DIR/n")
          fi
          n=$((n+1))
          echo "$n" > "$RV_STUB_DIR/n"
          echo spawned > "$RV_STUB_DIR/spawned"
          cat > "$RV_STUB_DIR/stdin.$n"
          cp "$RV_STUB_DIR/stdin.$n" "$RV_STUB_DIR/stdin"
        fi
        if [ -n "$RV_STUB_SLEEP" ]; then
          sleep "$RV_STUB_SLEEP"
        fi
        if [ "$n" -ge 2 ] && [ -n "${RV_STUB_STDOUT_2+x}" ]; then
          printf '%s' "$RV_STUB_STDOUT_2"
          exit "${RV_STUB_EXIT_2:-0}"
        fi
        if [ -n "$RV_STUB_STDOUT" ]; then
          printf '%s' "$RV_STUB_STDOUT"
        fi
        exit "${RV_STUB_EXIT:-0}"
        """
        try writeExecutableStub(script, toFile: rvPath)
    }

    var source = try adapterSource(for: host, rvPath: rvPath)
    if let timeoutMs {
        source = source.replacingOccurrences(
            of: "const RV_HOOK_TIMEOUT_MS = 15000;",
            with: "const RV_HOOK_TIMEOUT_MS = \(timeoutMs);"
        )
    }
    if let toastTimeoutMs {
        source = source.replacingOccurrences(
            of: "const RV_TOAST_TIMEOUT_MS = 1500;",
            with: "const RV_TOAST_TIMEOUT_MS = \(toastTimeoutMs);"
        )
    }
    if let askTimeoutMs {
        source = source.replacingOccurrences(
            of: "const RV_ASK_TIMEOUT_MS = 120000;",
            with: "const RV_ASK_TIMEOUT_MS = \(askTimeoutMs);"
        )
    }
    let adapter = root.appendingPathComponent("adapter.mjs")
    try source.write(to: adapter, atomically: true, encoding: .utf8)

    let eventData = try JSONSerialization.data(withJSONObject: event)
    let eventText = try #require(String(data: eventData, encoding: .utf8))

    var environment = ProcessInfo.processInfo.environment
    environment["HOME"] = root.path
    environment["RV_STUB_DIR"] = stubDir.path
    // Pinned per test: never the RV_HOOK_WHEN_DOWN of the shell running them.
    environment["RV_HOOK_WHEN_DOWN"] = whenDown
    if sendMessageThrows {
        environment["RV_SEND_MESSAGE_THROWS"] = "1"
    }
    if toastThrows {
        environment["RV_TOAST_THROWS"] = "1"
    }
    if toastHangs {
        environment["RV_TOAST_HANGS"] = "1"
    }
    if legacyClient {
        environment["RV_TOAST_LEGACY_CLIENT"] = "1"
    }
    if confirmYes {
        environment["RV_CONFIRM_YES"] = "1"
    }
    if hasUI == false {
        environment["RV_HAS_UI"] = "0"
    }
    if resolutionAllow {
        environment["RV_RESOLUTION_ALLOW"] = "1"
    }
    if let permissionReply {
        environment["RV_PERMISSION_REPLY"] = permissionReply
    }
    if let permissionSubscribe {
        environment["RV_PERMISSION_SUBSCRIBE"] = permissionSubscribe
    }
    if let permissionLateMs {
        environment["RV_PERMISSION_LATE_MS"] = String(permissionLateMs)
    }
    if let sessionMessages {
        let data = try JSONSerialization.data(withJSONObject: sessionMessages)
        environment["RV_SESSION_MESSAGES"] = String(decoding: data, as: UTF8.self)
    }
    if let secondStub {
        switch secondStub {
        case .stdout(let stdout, let exitCode):
            environment["RV_STUB_STDOUT_2"] = stdout
            environment["RV_STUB_EXIT_2"] = String(exitCode)
        case .missing, .sleep:
            break
        }
    }
    switch stub {
    case .missing:
        break
    case .stdout(let stdout, let exitCode):
        environment["RV_STUB_STDOUT"] = stdout
        environment["RV_STUB_EXIT"] = String(exitCode)
    case .sleep(let seconds):
        environment["RV_STUB_SLEEP"] = String(seconds)
        environment["RV_STUB_EXIT"] = "0"
    }

    let process = Process()
    process.executableURL = URL(fileURLWithPath: "/usr/bin/env")
    process.arguments = [
        "node",
        harnessURL().path,
        host.rawValue,
        adapter.path,
        eventText,
    ]
    process.environment = environment
    process.currentDirectoryURL = root
    let stdout = Pipe()
    let stderr = Pipe()
    process.standardOutput = stdout
    process.standardError = stderr
    process.standardInput = FileHandle.nullDevice
    try process.run()
    process.waitUntilExit()

    let text = String(data: stdout.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8) ?? ""
    let err = String(data: stderr.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8) ?? ""
    #expect(process.terminationStatus == 0, "node stderr: \(err) stdout: \(text)")

    let spawned = FileManager.default.fileExists(
        atPath: stubDir.appendingPathComponent("spawned").path
    )
    let spawnCountText = (
        try? String(
            contentsOf: stubDir.appendingPathComponent("n"),
            encoding: .utf8
        )
    )?.trimmingCharacters(in: .whitespacesAndNewlines)
    let spawnCount = Int(spawnCountText ?? "0") ?? 0
    let lastStdin = try? String(
        contentsOf: stubDir.appendingPathComponent("stdin"),
        encoding: .utf8
    )
    return AdapterPayload(
        text: text,
        spawned: spawned,
        spawnCount: spawnCount,
        lastStdin: lastStdin
    )
}

private func harnessObject(_ text: String) throws -> [String: Any] {
    let data = try #require(text.data(using: .utf8))
    return try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
}
