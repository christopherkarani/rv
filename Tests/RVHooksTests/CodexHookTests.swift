import Foundation
import Synchronization
import Testing
import RVDomain
@testable import RVHooks

private let codec = CodexHostCodec()

private func codexFixture(_ name: String) throws -> String {
    let url = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent()
        .appendingPathComponent("Fixtures/codex/\(name)")
    return try String(contentsOf: url, encoding: .utf8)
}

private func codexExpected(_ stem: String) throws -> (stdout: String, stderr: String, exit: Int32) {
    let stdout = try codexFixture("\(stem).out")
    let exitText = try codexFixture("\(stem).exit")
        .trimmingCharacters(in: .whitespacesAndNewlines)
    let code = try #require(Int32(exitText))
    let stderr: String
    if FileManager.default.fileExists(
        atPath: URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .appendingPathComponent("Fixtures/codex/\(stem).err")
            .path
    ) {
        stderr = try codexFixture("\(stem).err")
    } else {
        stderr = ""
    }
    return (stdout, stderr, code)
}

private func isCodexHonorPath(_ wire: HookWire, reason: String) -> Bool {
    let trimmedReason = reason.trimmingCharacters(in: .whitespacesAndNewlines)
    let trimmedStderr = wire.stderr.trimmingCharacters(in: .whitespacesAndNewlines)
    guard trimmedReason.isEmpty == false else { return false }
    guard trimmedStderr.isEmpty == false else { return false }
    guard trimmedStderr == trimmedReason else { return false }
    guard wire.exitCode == 2 else { return false }
    guard let data = wire.stdout.data(using: .utf8),
          let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
          json["decision"] as? String == "block",
          json["reason"] as? String == trimmedReason
    else { return false }
    return true
}

private func assertCodexHonorPath(_ wire: HookWire, reason: String) throws {
    let json = try #require(JSONSerialization.jsonObject(with: Data(wire.stdout.utf8)) as? [String: Any])
    #expect(json["decision"] as? String == "block")
    #expect(json["reason"] as? String == reason)
    #expect(json["permissionDecision"] == nil)
    #expect(json["hookSpecificOutput"] == nil)
    #expect(wire.stdout.contains("\"permissionDecision\":\"deny\"") == false)
    #expect(wire.stdout.contains("\"permissionDecision\":\"ask\"") == false)
    #expect(wire.stdout.contains("\"decision\":\"ask\"") == false)
    #expect(wire.stdout.contains("\"decision\":\"deny\"") == false)
    #expect(wire.exitCode == 2)
    #expect(wire.stdout.hasSuffix("\n"))
    let trimmedReason = reason.trimmingCharacters(in: .whitespacesAndNewlines)
    let trimmedStderr = wire.stderr.trimmingCharacters(in: .whitespacesAndNewlines)
    #expect(trimmedReason.isEmpty == false)
    #expect(wire.stderr.isEmpty == false)
    #expect(trimmedStderr.isEmpty == false)
    #expect(wire.stderr.contains(reason))
    #expect(trimmedStderr == reason)
    #expect(isCodexHonorPath(wire, reason: reason))
}

@Test(arguments: [
    ("allow-git-status.json", "git status"),
    ("deny-git-reset-hard.json", "git reset --hard"),
])
func codexDecode_extractsBashCommand(_ file: String, expected: String) throws {
    guard case .request(let request) = codec.decode(try codexFixture(file)) else {
        Issue.record("expected .request for \(file)")
        return
    }
    #expect(request.host == .codex)
    guard case .shell(_, let command, _, _) = request else {
        Issue.record("expected .shell for \(file)")
        return
    }
    #expect(command.rawValue == expected)
}

@Test func codexDecode_otherToolsAreForeign() throws {
    #expect(codec.decode(try codexFixture("allow-non-shell-read.json")) == .foreign)
}

/// The patch as Codex 0.180.0 sends it: the text is the tool's `command`.
@Test func codexDecode_readsEveryFileAPatchNames() {
    let stdin = """
    {"hook_event_name":"PreToolUse","tool_name":"apply_patch","cwd":"/w","session_id":"s1","turn_id":"t1",\
    "tool_input":{"command":"*** Begin Patch\\n*** Update File: src/a.py\\n@@\\n-x\\n+y\\n*** Add File: b.txt\\n+z\\n*** End Patch"}}
    """
    #expect(filesDecoded(codec.decode(stdin)) == ["codex /w s1 Edit src/a.py", "codex /w s1 Write b.txt"])
    let input = #"{"tool_name":"apply_patch","tool_input":{"input":"*** Delete File: c.txt"}}"#
    #expect(filesDecoded(codec.decode(input)) == ["codex - - Write c.txt"])
}

@Test func codexDecode_aPatchWithoutAFileIsMalformed() {
    for input in [#"{}"#, #"{"command":""}"#, #"{"command":"*** Begin Patch\n*** End Patch"}"#] {
        let stdin = #"{"hook_event_name":"PreToolUse","tool_name":"apply_patch","tool_input":\#(input)}"#
        #expect(codec.decode(stdin) == .malformed(.missingFile), "\(input)")
    }
    #expect(codec.decode(#"{"tool_name":"apply_patch","tool_input":{"command":["*** Add File: x"]}}"#)
        == .malformed(.unreadable))
}

@Test func codexDecode_nonPreToolUseIsForeign() {
    let stdin = """
    {"hook_event_name":"PostToolUse","tool_name":"Bash","tool_input":{"command":"git status"}}
    """
    #expect(codec.decode(stdin) == .foreign)
}

@Test func codexDecode_emptyCommandIsMissingCommand() {
    #expect(codec.decode(#"{"hook_event_name":"PreToolUse","tool_name":"Bash","tool_input":{}}"#)
        == .malformed(.missingCommand))
    #expect(
        codec.decode(#"{"hook_event_name":"PreToolUse","tool_name":"Bash","tool_input":{"command":""}}"#)
            == .malformed(.missingCommand)
    )
}

@Test func codexDecode_notJSONIsUnreadable() {
    #expect(codec.decode("not-json") == .malformed(.unreadable))
}

@Test func codexEncodeAllow_isEmptyExitZero() throws {
    let wire = codec.encodeAllow()
    let expected = try codexExpected("allow-git-status")
    #expect(wire.stdout == expected.stdout)
    #expect(wire.exitCode == expected.exit)
    #expect(wire.stdout.isEmpty)
    #expect(wire.stderr.isEmpty)
}

@Test func codexHonorPath_stdoutOnlyBlockWithoutStderrReasonIsNotEnough() throws {
    let stdoutOnly = HookWire(
        stdout: hookBlockJSON(reason: resetHardHostDeny),
        exitCode: 2
    )
    #expect(stdoutOnly.stderr.isEmpty)
    #expect(stdoutOnly.stdout.contains("\"decision\":\"block\""))
    #expect(stdoutOnly.exitCode == 2)
    #expect(isCodexHonorPath(stdoutOnly, reason: resetHardHostDeny) == false)
    let live = codec.encodeDeny(reason: resetHardHostDeny)
    #expect(live.stderr.isEmpty == false)
    #expect(live.stderr.contains(resetHardHostDeny))
    #expect(live.stdout == stdoutOnly.stdout)
    #expect(live.exitCode == 2)
    #expect(live != stdoutOnly)
}

@Test(arguments: ["", "\n", " \n", "\n\n", "   ", "\t"])
func codexHonorPath_missingReasonExitTwoWithWhitespaceStderrIsNotEnough(_ missing: String) throws {
    let bad = HookWire(
        stdout: "{\"decision\":\"block\"}\n",
        exitCode: 2,
        stderr: missing
    )
    #expect(bad.exitCode == 2)
    #expect(bad.stdout.contains("\"decision\":\"block\""))
    #expect(bad.stderr.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
    #expect(isCodexHonorPath(bad, reason: resetHardHostDeny) == false)
    #expect(isCodexHonorPath(bad, reason: missing) == false)

    let emitted = hookBlockStderr(reason: missing)
    #expect(emitted != "\n")
    #expect(emitted.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false)

    let liveMissing = codec.encodeDeny(reason: missing)
    #expect(liveMissing.exitCode == 2)
    #expect(liveMissing.stdout.contains("\"decision\":\"block\""))
    #expect(liveMissing.stdout.contains("\"permissionDecision\":\"ask\"") == false)
    #expect(liveMissing.stderr.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false)
    #expect(liveMissing.stderr != "\n")
    #expect(liveMissing != bad)

    let live = codec.encodeDeny(reason: resetHardHostDeny)
    try assertCodexHonorPath(live, reason: resetHardHostDeny)
}

@Test func codexEncodeDeny_isOfficialBlockAndExitTwo() throws {
    let wire = codec.encodeDeny(reason: resetHardHostDeny)
    let expected = try codexExpected("deny-git-reset-hard")
    #expect(wire.stdout == expected.stdout)
    #expect(wire.stderr == expected.stderr)
    #expect(wire.exitCode == expected.exit)
    try assertCodexHonorPath(wire, reason: resetHardHostDeny)
}

@Test func codexForcedAsk_failClosesToBlockNotLeftoverAsk() throws {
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
        using: CodexHostCodec(),
        intent: .firstCall(verdict: .ask, unlockCode: nil)
    )
    try assertCodexHonorPath(
        wire,
        reason: hostDenyLine(command: command, deny: deny)
    )
    #expect(HostNativeAsk.leftoverAskIsPermit == false)
    #expect(hasOwnerStep(wire.stdout))
    #expect(wire.stdout.contains("\"decision\":\"ask\"") == false)
    #expect(wire.stdout.contains("\"permissionDecision\":\"ask\"") == false)
}

@Test func codexHookWire_resetHardIsBlockNotClaudeDeny() throws {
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
        using: CodexHostCodec()
    )
    try assertCodexHonorPath(wire, reason: resetHardHostDeny)
}

@Test func codexHookWire_malformedDenies() async throws {
    let probe = CodexEvaluateProbe()
    let wire = await hookWire(host: .codex, stdin: "not-json", world: hookWorld { command, _ in
        probe.record(command)
        return EvaluationResult(outcome: .plain)
    })
    #expect(probe.commands.isEmpty)
    try assertCodexHonorPath(wire, reason: malformedHookSentence(.unreadable))
}

@Test func codexHookWire_mandatoryHumanIsAskDeny() throws {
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
        using: CodexHostCodec(),
        cwd: wd("/tmp/ws")
    )
    // Step 8B: host-free ASK. The wire renders deny-with-guidance.
    let verdict = HookAuthorization.project(result: result, cwd: wd("/tmp/ws")).verdict
    #expect(verdict != .allow)
    #expect(verdict == .ask)
    #expect(wire.stdout.isEmpty == false)
    #expect(wire.exitCode == 2)
    #expect(wire.stdout.contains("\"decision\":\"block\""))
    #expect(wire.stdout.contains("\"decision\":\"ask\"") == false)
    #expect(hasOwnerStep(wire.stdout))
}

@Test func codexDecode_readsCwdSessionAndProposedAction() throws {
    guard case .request(let request) = codec.decode(try codexFixture("allow-git-status.json")) else {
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
                host: .codex,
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
    #expect(shell.fingerprint.rawValue == "codex:sess_1:/tmp/ws:git status")
}

@Test func codexDecode_prefersWorkdirThenEnvelopeCwd() {
    let stdin = """
    {"hook_event_name":"PreToolUse","tool_name":"Bash","tool_input":{"command":"git status","workdir":"/tmp/from-args"},"cwd":"/tmp/from-envelope"}
    """
    guard case .request(let request) = codec.decode(stdin) else {
        Issue.record("expected .request for workdir stdin")
        return
    }
    #expect(request.cwd?.rawValue == "/tmp/from-args")
}

@Test func codexDecode_emptyCwdIsNil() {
    let stdin = """
    {"hook_event_name":"PreToolUse","tool_name":"Bash","cwd":"","tool_input":{"command":"git status"}}
    """
    guard case .request(let request) = codec.decode(stdin) else {
        Issue.record("expected .request for empty cwd")
        return
    }
    #expect(request.cwd == nil)
    #expect(request.session == nil)
}

/// A turn id names one turn, not the session: it keys the pending
/// approval but never attributes a block row.
@Test func codexDecode_turnIdIsNotASession() {
    let stdin = """
    {"hook_event_name":"PreToolUse","tool_name":"Bash","turn_id":"turn_main","tool_input":{"command":"git status"}}
    """
    guard case .request(let request) = codec.decode(stdin) else {
        Issue.record("expected .request for turn_id")
        return
    }
    #expect(request.session == nil)
    #expect(request.approvalSession == SessionID(validating: "turn_main"))
}

@Test func codexDecode_sessionIdKeysBothRolesOverTurnId() {
    let stdin = """
    {"hook_event_name":"PreToolUse","tool_name":"Bash","session_id":"sess_1","turn_id":"turn_main","tool_input":{"command":"git status"}}
    """
    guard case .request(let request) = codec.decode(stdin) else {
        Issue.record("expected .request")
        return
    }
    #expect(request.session == SessionID(validating: "sess_1"))
    #expect(request.approvalSession == SessionID(validating: "sess_1"))
}

@Test func codexHookRequest_emptySessionStringIsNil() {
    let request = HookRequest.shell(
        host: .codex,
        command: ShellCommand(rawValue: "git status"),
        cwd: nil,
        session: SessionID(validating: "")
    )
    #expect(request.session == nil)
    #expect(
        codec.proposedAction(from: request).fingerprint
            == ActionFingerprint.make(
                host: .codex,
                session: nil,
                cwd: nil,
                command: ShellCommand(rawValue: "git status")
            )
    )
}

private final class CodexEvaluateProbe: Sendable {
    private let commandsBox = Mutex<[String]>([])

    var commands: [String] { commandsBox.withLock { $0 } }

    func record(_ command: ShellCommand) {
        commandsBox.withLock { $0.append(command.rawValue) }
    }
}
