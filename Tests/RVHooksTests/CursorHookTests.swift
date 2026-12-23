import Foundation
import Synchronization
import Testing
import RVDomain
@testable import RVHooks

private let codec = CursorHostCodec()

private func cursorFixture(_ name: String) throws -> String {
    let url = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent()
        .appendingPathComponent("Fixtures/cursor/\(name)")
    return try String(contentsOf: url, encoding: .utf8)
}

private func cursorExpected(_ stem: String) throws -> (stdout: String, exit: Int32) {
    let stdout = try cursorFixture("\(stem).out")
    let exitText = try cursorFixture("\(stem).exit")
        .trimmingCharacters(in: .whitespacesAndNewlines)
    let code = try #require(Int32(exitText))
    return (stdout, code)
}

/// Official Cursor beforeShellExecution honor path
/// (https://cursor.com/docs/hooks.md): stdout `{permission:deny,user_message,agent_message}`.
/// Claude `permissionDecision` and Codex `decision:block` + exit 2 are not Cursor's wire.
private func isCursorHonorPath(
    _ wire: HookWire,
    reason: String,
    agentMessage: String? = nil
) -> Bool {
    let agentMessage = agentMessage ?? reason.trimmingCharacters(in: .whitespacesAndNewlines)
    let trimmedReason = reason.trimmingCharacters(in: .whitespacesAndNewlines)
    guard trimmedReason.isEmpty == false else { return false }
    guard wire.exitCode == 0 else { return false }
    guard let json = try? JSONSerialization.jsonObject(with: Data(wire.stdout.utf8)) as? [String: Any],
          json["permission"] as? String == "deny",
          json["user_message"] as? String == trimmedReason,
          json["agent_message"] as? String == agentMessage
    else { return false }
    if json["permissionDecision"] != nil { return false }
    if json["hookSpecificOutput"] != nil { return false }
    if json["decision"] != nil { return false }
    if wire.stdout.contains("\"permission\":\"ask\"") { return false }
    if wire.stdout.contains("\"permissionDecision\":\"ask\"") { return false }
    if wire.stdout.contains("\"permissionDecision\":\"deny\"") { return false }
    if wire.stdout.contains("\"decision\":\"block\"") { return false }
    return true
}

private func assertCursorHonorPath(
    _ wire: HookWire,
    reason: String,
    agentMessage: String? = nil
) throws {
    let agentMessage = agentMessage ?? reason
    let json = try #require(JSONSerialization.jsonObject(with: Data(wire.stdout.utf8)) as? [String: Any])
    #expect(json["permission"] as? String == "deny")
    #expect(json["user_message"] as? String == reason)
    #expect(json["agent_message"] as? String == agentMessage)
    #expect(json["permissionDecision"] == nil)
    #expect(json["hookSpecificOutput"] == nil)
    #expect(json["decision"] == nil)
    #expect(wire.stdout.contains("\"permissionDecision\":\"deny\"") == false)
    #expect(wire.stdout.contains("\"permissionDecision\":\"ask\"") == false)
    #expect(wire.stdout.contains("\"permission\":\"ask\"") == false)
    #expect(wire.stdout.contains("\"decision\":\"block\"") == false)
    #expect(wire.stdout.contains("\"decision\":\"deny\"") == false)
    #expect(wire.exitCode == 0)
    #expect(wire.stdout.hasSuffix("\n"))
    #expect(isCursorHonorPath(wire, reason: reason, agentMessage: agentMessage))
}

@Test(arguments: [
    ("allow-git-status.json", "git status"),
    ("deny-git-reset-hard.json", "git reset --hard"),
])
func cursorDecode_extractsBeforeShellCommand(_ file: String, expected: String) throws {
    guard case .request(let request) = codec.decode(try cursorFixture(file)) else {
        Issue.record("expected .request for \(file)")
        return
    }
    #expect(request.host == .cursor)
    guard case .shell(_, let command, _, _) = request else {
        Issue.record("expected .shell for \(file)")
        return
    }
    #expect(command.rawValue == expected)
}

@Test func cursorDecode_preToolUseShellIsShell() {
    let stdin = """
    {"hook_event_name":"preToolUse","tool_name":"Shell","tool_input":{"command":"git status","working_directory":"/tmp/from-input"},"cwd":"/tmp/from-envelope","conversation_id":"conv_shell"}
    """
    guard case .request(let request) = codec.decode(stdin) else {
        Issue.record("expected .request for preToolUse Shell")
        return
    }
    #expect(request.host == .cursor)
    guard case .shell(_, let command, _, _) = request else {
        Issue.record("expected .shell for preToolUse Shell")
        return
    }
    #expect(command.rawValue == "git status")
    #expect(request.cwd?.rawValue == "/tmp/from-input")
    #expect(request.session == SessionID(validating: "conv_shell"))
}

@Test func cursorDecode_preToolUseReadIsFileTool() throws {
    guard case .request(let request) = codec.decode(try cursorFixture("allow-non-shell-read.json")) else {
        Issue.record("expected .request for preToolUse Read")
        return
    }
    guard case .file(_, let file, _, _) = request else {
        Issue.record("expected .file for preToolUse Read")
        return
    }
    #expect(file.kind == .read)
    #expect(file.path.rawValue == "/tmp/ws/README.md")
}

@Test func cursorDecode_preToolUseReadSshIsCatalogPath() throws {
    guard case .request(let request) = codec.decode(try cursorFixture("deny-file-ssh.json")) else {
        Issue.record("expected .request for deny-file-ssh")
        return
    }
    guard case .file(_, let file, _, _) = request else {
        Issue.record("expected .file for deny-file-ssh")
        return
    }
    #expect(file.kind == .read)
    #expect(file.path.rawValue == "/tmp/rv-oracle/.ssh/id_ed25519")
}

private func cursorDecodedFile(_ stdin: String) -> FileToolAction? {
    guard case .request(let request) = codec.decode(stdin),
          case .file(_, let action, _, _) = request
    else { return nil }
    return action
}

private func cursorPre(_ tool: String, _ input: String) -> String {
    #"{"hook_event_name":"preToolUse","tool_name":"\#(tool)","tool_input":\#(input)}"#
}

@Test(arguments: [
    (#"{"pattern":"x","path":"/tmp/ws/.env"}"#, "/tmp/ws/.env"),
    (#"{"pattern":"x","path":"/p","glob":".env*"}"#, "/p/.env"),
    (#"{"pattern":"x","glob":"**/.env.*"}"#, "**/.env.*"),
    (#"{"pattern":"x","path":"/p","glob":"*.{js,npmrc}"}"#, "/p/.npmrc"),
])
func cursorDecode_grepSecretTargetsAreReadAction(input: String, path: String) {
    let action = cursorDecodedFile(cursorPre("Grep", input))
    #expect(action?.kind == .read)
    #expect(action?.path.rawValue == path)
}

@Test func cursorDecode_grepBenignExplicitPathIsRead() {
    let action = cursorDecodedFile(cursorPre("Grep", #"{"pattern":"x","path":"/p/src"}"#))
    #expect(action?.kind == .read)
    #expect(action?.path.rawValue == "/p/src")
}

@Test(arguments: [
    #"{"pattern":"TODO","output_mode":"files_with_matches"}"#,
    #"{"pattern":"TODO","glob":"*.swift","output_mode":"count"}"#,
])
func cursorDecode_grepCwdWideForNamesIsForeign(input: String) {
    #expect(codec.decode(cursorPre("Grep", input)) == .foreign)
}

@Test func cursorDecode_grepBraceOverflowFailsClosed() {
    let glob = "{a,b,c,d}{a,b,c,d}{a,b,c,d}{a,b,c,d}.txt"
    let action = cursorDecodedFile(cursorPre("Grep", #"{"pattern":"x","glob":"\#(glob)"}"#))
    #expect(action?.kind == .read)
    if let action {
        #expect(SecretPathCatalog.dayOne.firstMatch(of: action.path.rawValue) != nil)
    }
}

@Test func cursorDecode_beforeReadFileSecretIsReadAction() {
    let stdin = #"{"hook_event_name":"beforeReadFile","file_path":"/Users/me/.ssh/id_rsa","content":"x","attachments":[]}"#
    let action = cursorDecodedFile(stdin)
    #expect(action?.kind == .read)
    #expect(action?.path.rawValue == "/Users/me/.ssh/id_rsa")
}

@Test func cursorDecode_beforeReadFileBenignIsReadAction() {
    let action = cursorDecodedFile(#"{"hook_event_name":"beforeReadFile","file_path":"/p/README.md"}"#)
    #expect(action?.kind == .read)
    #expect(action?.path.rawValue == "/p/README.md")
}

@Test func cursorDecode_beforeReadFileWithoutPathFailsClosed() {
    let action = cursorDecodedFile(#"{"hook_event_name":"beforeReadFile"}"#)
    #expect(action?.path.isEmpty == true)
}

@Test func cursorDecode_unrelatedToolsStayForeign() {
    #expect(codec.decode(cursorPre("Task", #"{"prompt":"x"}"#)) == .foreign)
    #expect(codec.decode(#"{"hook_event_name":"afterFileEdit","file_path":"/p/.env"}"#) == .foreign)
}

@Test func cursorDecode_preToolUseReadWithoutPathIsFileToolNotForeign() {
    let stdin = #"{"hook_event_name":"preToolUse","tool_name":"Read","tool_input":{}}"#
    guard case .request(let request) = codec.decode(stdin) else {
        Issue.record("expected .request for Read with empty path")
        return
    }
    guard case .file(_, let file, _, _) = request else {
        Issue.record("expected .file for Read with empty path")
        return
    }
    #expect(file.kind == .read)
    #expect(file.path.isEmpty == true)
}

@Test func cursorDecode_afterShellIsForeign() {
    let stdin = """
    {"hook_event_name":"afterShellExecution","command":"git status","cwd":"/tmp/ws"}
    """
    #expect(codec.decode(stdin) == .foreign)
}

@Test func cursorDecode_emptyCommandIsMissingCommand() {
    #expect(codec.decode(#"{"hook_event_name":"beforeShellExecution","command":""}"#)
        == .malformed(.missingCommand))
    #expect(codec.decode(#"{"hook_event_name":"beforeShellExecution"}"#)
        == .malformed(.missingCommand))
    #expect(
        codec.decode(#"{"hook_event_name":"preToolUse","tool_name":"Shell","tool_input":{}}"#)
            == .malformed(.missingCommand)
    )
}

@Test func cursorDecode_notJSONIsUnreadable() {
    #expect(codec.decode("not-json") == .malformed(.unreadable))
}

@Test func cursorEncodeAllow_isOfficialPermissionAllowNotEmpty() throws {
    let wire = codec.encodeAllow()
    let expected = try cursorExpected("allow-git-status")
    #expect(wire.stdout == expected.stdout)
    #expect(wire.exitCode == expected.exit)
    let json = try #require(JSONSerialization.jsonObject(with: Data(wire.stdout.utf8)) as? [String: Any])
    #expect(json["permission"] as? String == "allow")
    #expect(json["permission"] as? String != "ask")
    #expect(wire.stdout.contains("\"permission\":\"ask\"") == false)
    #expect(wire.stdout.isEmpty == false)
    #expect(wire.exitCode == 0)
}

@Test func cursorHonorPath_claudePermissionDecisionIsNotCursor() throws {
    let claude = HookWire(
        stdout: "{\"hookSpecificOutput\":{\"permissionDecision\":\"deny\",\"permissionDecisionReason\":\"\(resetHardHostDeny)\"}}\n",
        exitCode: 0
    )
    #expect(isCursorHonorPath(claude, reason: resetHardHostDeny) == false)
    let live = codec.encodeDeny(reason: resetHardHostDeny)
    try assertCursorHonorPath(live, reason: resetHardHostDeny)
    #expect(live.stdout.contains("\"permissionDecision\"") == false)
}

@Test func cursorHonorPath_codexBlockExitTwoIsNotCursor() throws {
    let codex = HookWire(
        stdout: hookBlockJSON(reason: resetHardHostDeny),
        exitCode: 2,
        stderr: resetHardHostDeny + "\n"
    )
    #expect(codex.stdout.contains("\"decision\":\"block\""))
    #expect(codex.exitCode == 2)
    #expect(isCursorHonorPath(codex, reason: resetHardHostDeny) == false)
    let live = codec.encodeDeny(reason: resetHardHostDeny)
    try assertCursorHonorPath(live, reason: resetHardHostDeny)
    #expect(live.exitCode == 0)
    #expect(live.stdout.contains("\"decision\":\"block\"") == false)
}

@Test func cursorHonorPath_permissionAskIsNotHonorPath() throws {
    let ask = HookWire(
        stdout: "{\"permission\":\"ask\",\"user_message\":\"\(resetHardHostDeny)\"}\n",
        exitCode: 0
    )
    #expect(isCursorHonorPath(ask, reason: resetHardHostDeny) == false)
    let live = codec.encodeDeny(reason: resetHardHostDeny)
    try assertCursorHonorPath(live, reason: resetHardHostDeny)
}

@Test func cursorEncodeDeny_isOfficialPermissionDeny() throws {
    let wire = codec.encodeDeny(reason: resetHardHostDeny)
    let expected = try cursorExpected("deny-git-reset-hard")
    #expect(wire.stdout == expected.stdout)
    #expect(wire.exitCode == expected.exit)
    try assertCursorHonorPath(wire, reason: resetHardHostDeny)
}

@Test func cursorForcedAsk_failClosesToDenyNotLeftoverAsk() throws {
    let command = ShellCommand(rawValue: "git reset --hard")
    let deny = Deny(
        ruleID: RuleID(pack: .coreGit, pattern: "reset-hard"),
        reason: "git reset --hard destroys uncommitted changes"
    )
    let result = EvaluationResult(
        outcome: .deny(deny, matched: nil),
        matchingView: MatchingView("git reset --hard")
    )
    let wire = hookWire(
        from: result,
        command: command,
        using: CursorHostCodec(),
        intent: .firstCall(verdict: .ask, unlockCode: nil)
    )
    let card = stopCard(command: command, deny: deny, voice: .plain, host: .cursor)
    try assertCursorHonorPath(wire, reason: card.personText, agentMessage: card.agentText)
    #expect(HostNativeAsk.leftoverAskIsPermit == false)
    #expect(hasOwnerStep(wire.stdout))
    #expect(wire.stdout.contains("\"permission\":\"ask\"") == false)
    #expect(wire.stdout.contains("\"permissionDecision\":\"ask\"") == false)
}

@Test func cursorHookWire_resetHardIsPermissionDenyNotClaudeOrCodex() throws {
    let result = EvaluationResult(
        outcome: .deny(
            Deny(
                ruleID: RuleID(pack: .coreGit, pattern: "reset-hard"),
                reason: "git reset --hard destroys uncommitted changes. Use 'git stash' first."
            ),
            matched: nil
        )
    )
    let wire = hookWire(
        from: result,
        command: ShellCommand(rawValue: "git reset --hard"),
        using: CursorHostCodec()
    )
    try assertCursorHonorPath(wire, reason: resetHardPersonText, agentMessage: resetHardAgentText)
}

@Test func cursorHookWire_malformedDenies() async throws {
    let probe = CursorEvaluateProbe()
    let wire = await hookWire(host: .cursor, stdin: "not-json", world: hookWorld { command, _ in
        probe.record(command)
        return EvaluationResult(outcome: .plain)
    })
    #expect(probe.commands.isEmpty)
    let notice = hookCallStopNotice(.malformed(.unreadable))
    try assertCursorHonorPath(wire, reason: notice.personText, agentMessage: notice.text)
}

@Test func cursorHookWire_mandatoryHumanIsAskDeny() throws {
    let deny = Deny(
        ruleID: RuleID(pack: PackID(unchecked: "builtin.action"), pattern: "remote-branch-mutation"),
        reason: "Remote branch mutation requires a human."
    )
    let result = EvaluationResult(
        outcome: .deny(deny, matched: nil),
        matchingView: "git push origin feature",
        analysis: .unknown,
        boundReview: .mandatoryHuman(deny)
    )
    let wire = hookWire(
        from: result,
        command: ShellCommand(rawValue: "git push origin feature"),
        using: CursorHostCodec(),
        cwd: wd("/tmp/ws")
    )
    // Step 8B: host-free ASK. The wire renders deny-with-guidance.
    let verdict = HookAuthorization.project(result: result, cwd: wd("/tmp/ws")).verdict
    #expect(verdict != .allow)
    #expect(verdict == .ask)
    let json = try #require(
        JSONSerialization.jsonObject(with: Data(wire.stdout.utf8)) as? [String: Any]
    )
    #expect(json["permission"] as? String == "deny")
    #expect(wire.exitCode == 0)
    #expect(wire.stdout.contains("\"permission\":\"ask\"") == false)
    #expect(json["agent_message"] as? String != json["user_message"] as? String)
    #expect(hasOwnerStep((json["user_message"] as? String) ?? ""))
}

@Test func cursorDecode_readsCwdSessionAndProposedAction() throws {
    guard case .request(let request) = codec.decode(try cursorFixture("allow-git-status.json")) else {
        Issue.record("expected .request for cwd stdin")
        return
    }
    #expect(request.cwd?.rawValue == "/tmp/ws")
    #expect(request.session == SessionID(validating: "sess_1"))
    guard case .shell(_, let command, _, _) = request else {
        Issue.record("expected .shell for cwd stdin")
        return
    }
    let action = codec.proposedAction(from: request)
    #expect(
        action.fingerprint
            == ActionFingerprint.make(
                host: .cursor,
                session: request.session,
                cwd: request.cwd,
                command: command
            )
    )
    guard case .shell(let shell) = action else {
        Issue.record("expected ProposedAction.shell")
        return
    }
    #expect(shell.supportingCommand?.rawValue == "git status")
    #expect(shell.scope.workingDirectory?.rawValue == "/tmp/ws")
    #expect(shell.fingerprint.rawValue == "cursor:sess_1:/tmp/ws:git status")
}

@Test func cursorDecode_prefersWorkingDirectoryThenCwdThenWorkspaceRoot() {
    let stdin = """
    {"hook_event_name":"preToolUse","tool_name":"Shell","tool_input":{"command":"git status","working_directory":"/tmp/from-input"},"cwd":"/tmp/from-envelope","workspace_roots":["/tmp/from-root"]}
    """
    guard case .request(let request) = codec.decode(stdin) else {
        Issue.record("expected .request for working_directory stdin")
        return
    }
    #expect(request.cwd?.rawValue == "/tmp/from-input")
}

@Test func cursorDecode_workspaceRootWhenCwdMissing() {
    let stdin = """
    {"hook_event_name":"beforeShellExecution","command":"git status","workspace_roots":["/tmp/from-root"]}
    """
    guard case .request(let request) = codec.decode(stdin) else {
        Issue.record("expected .request for workspace_roots")
        return
    }
    #expect(request.cwd?.rawValue == "/tmp/from-root")
}

@Test func cursorDecode_emptyCwdIsNil() {
    let stdin = """
    {"hook_event_name":"beforeShellExecution","command":"git status","cwd":""}
    """
    guard case .request(let request) = codec.decode(stdin) else {
        Issue.record("expected .request for empty cwd")
        return
    }
    #expect(request.cwd == nil)
    #expect(request.session == nil)
}

@Test func cursorDecode_generationIdWhenConversationIdMissing() {
    let stdin = """
    {"hook_event_name":"beforeShellExecution","command":"git status","generation_id":"gen_main"}
    """
    guard case .request(let request) = codec.decode(stdin) else {
        Issue.record("expected .request for generation_id")
        return
    }
    #expect(request.session == SessionID(validating: "gen_main"))
}

@Test func cursorHookRequest_emptySessionStringIsNil() {
    let request = HookRequest.shell(
        host: .cursor,
        command: ShellCommand(rawValue: "git status"),
        cwd: nil,
        session: SessionID(validating: "")
    )
    #expect(request.session == nil)
    #expect(
        codec.proposedAction(from: request).fingerprint
            == ActionFingerprint.make(
                host: .cursor,
                session: nil,
                cwd: nil,
                command: ShellCommand(rawValue: "git status")
            )
    )
}

private final class CursorEvaluateProbe: Sendable {
    private let commandsBox = Mutex<[String]>([])

    var commands: [String] { commandsBox.withLock { $0 } }

    func record(_ command: ShellCommand) {
        commandsBox.withLock { $0.append(command.rawValue) }
    }
}
