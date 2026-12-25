import Foundation
import Testing
import RVDomain
@testable import RVHooks

private let codec = ClaudeHostCodec()
private let resetHard = ShellCommand(rawValue: "git reset --hard")

private func claudeFixture(_ name: String) throws -> String {
    let url = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent()
        .appendingPathComponent("Fixtures/claude/\(name)")
    return try String(contentsOf: url, encoding: .utf8)
}

private func claudeExpected(_ stem: String) throws -> (stdout: String, exit: Int32) {
    let stdout = try claudeFixture("\(stem).out")
    let exitText = try claudeFixture("\(stem).exit")
        .trimmingCharacters(in: .whitespacesAndNewlines)
    let code = try #require(Int32(exitText))
    return (stdout, code)
}

private let resetHardMatch = RuleMatch(
    ruleID: RuleID(pack: .coreGit, pattern: "reset-hard"),
    severity: .critical,
    reason: "git reset --hard destroys uncommitted changes. Use 'git stash' first.",
    explanation: "Discards every uncommitted change."
)

private func resetHardDenyResult() -> EvaluationResult {
    EvaluationResult(
        outcome: .deny(
            Deny(
                ruleID: resetHardMatch.ruleID,
                reason: resetHardMatch.reason
            ),
            matched: resetHardMatch
        )
    )
}

@Test(arguments: [
    ("allow-non-shell-read.json", FileToolKind.read, "/tmp/rv-hook-fixture/README.md"),
    ("allow-non-shell-edit.json", FileToolKind.edit, "/tmp/rv-hook-fixture/README.md"),
    ("allow-non-shell-write.json", FileToolKind.write, "/tmp/rv-hook-fixture/README.md"),
    ("deny-file-env.json", FileToolKind.read, "/tmp/rv-oracle/.env"),
])
func claudeDecode_fileToolsExtractPath(_ file: String, kind: FileToolKind, path: String) throws {
    guard case .request(let request) = codec.decode(try claudeFixture(file)) else {
        Issue.record("expected .request for \(file)")
        return
    }
    guard case .file(_, let action, _, _) = request else {
        Issue.record("expected .file for \(file)")
        return
    }
    #expect(action.kind == kind)
    #expect(action.path.rawValue == path)
}

@Test func claudeDecode_emptyCommandIsMissingCommand() throws {
    #expect(codec.decode(try claudeFixture("allow-empty-command.json")) == .malformed(.missingCommand))
}

@Test func claudeDecode_readsCwdWhenPresent() throws {
    let stdin = """
    {"hook_event_name":"PreToolUse","cwd":"/tmp/ws","tool_name":"Bash","tool_input":{"command":"git status"}}
    """
    guard case .request(let request) = codec.decode(stdin) else {
        Issue.record("expected .request for cwd stdin")
        return
    }
    guard case .shell(_, let command, _, _) = request else {
        Issue.record("expected .shell for cwd stdin")
        return
    }
    #expect(command.rawValue == "git status")
    #expect(request.cwd == WorkingDirectory(validating: "/tmp/ws"))
    #expect(request.session == nil)
}

@Test func claudeEncodeAllow_isEmptyExitZero() throws {
    let wire = codec.encodeAllow()
    let expected = try claudeExpected("allow-git-status")
    #expect(wire.stdout == expected.stdout)
    #expect(wire.exitCode == expected.exit)
    #expect(wire.stdout.isEmpty)
}

@Test func claudeHookWireRichDeny_matchesResetHardFixture() throws {
    let wire = hookWire(
        from: resetHardDenyResult(),
        command: resetHard,
        using: codec,
        intent: .firstCall(verdict: .deny, unlockCode: nil)
    )
    let expected = try claudeExpected("deny-git-reset-hard")
    #expect(wire.stdout == expected.stdout)
    #expect(wire.exitCode == expected.exit)
    #expect(wire.stdout.hasSuffix("\n"))
    #expect(wire.stdout.contains("\"permissionDecision\":\"deny\""))
    #expect(wire.stdout.contains("\"systemMessage\""))
    #expect(wire.stdout.contains("\"ruleId\":\"core.git:reset-hard\""))
    #expect(wire.stdout.contains("allowOnceCommand") == false)
    #expect(wire.stdout.contains("allowOnceCode") == false)
    #expect(wire.stdout.contains("allowOnceFullHash") == false)
    assertHookDenyHasNoBypassOrEssay(wire.stdout)
}

@Test func claudeEncodeDeny_indeterminateUsesPlanSentence() throws {
    let wire = codec.encodeDeny(reason: incompleteEvalSentence, rule: nil)
    let expected = try claudeExpected("deny-indeterminate-oversize")
    #expect(wire.stdout == expected.stdout)
    #expect(wire.exitCode == expected.exit)
    #expect(wire.stdout.contains("core.git") == false)
    #expect(wire.stdout.contains("reset-hard") == false)
    #expect(wire.stdout.contains("\"remediation\"") == false)
}

@Test func claudeEncodeDeny_withRuleStillClaudeDenyEnvelope() throws {
    let wire = codec.encodeDeny(
        reason: hostDenyLine(command: resetHard, deny: Deny(ruleID: resetHardMatch.ruleID, reason: resetHardMatch.reason)),
        rule: resetHardMatch.ruleID
    )
    #expect(wire.exitCode == 0)
    #expect(wire.stdout.contains("\"permissionDecision\":\"deny\""))
    #expect(wire.stdout.contains("\"decision\":\"deny\"") == false)
    #expect(wire.stdout.contains("allowOnceCode") == false)
    #expect(wire.stdout.contains("\"remediation\"") == false)
}

@Test func claudeHookWireRichDeny_unmatchedDenyIsFailClosed() throws {
    let result = EvaluationResult(
        outcome: .deny(
            Deny(ruleID: resetHardMatch.ruleID, reason: resetHardMatch.reason),
            matched: nil
        )
    )
    let wire = hookWire(
        from: result,
        command: resetHard,
        using: codec,
        intent: .firstCall(verdict: .deny, unlockCode: nil)
    )
    #expect(wire.exitCode == 0)
    #expect(wire.stdout.contains("\"permissionDecision\":\"deny\""))
    #expect(wire.stdout.contains("allowOnceCode") == false)
    #expect(wire.stdout.isEmpty == false)
}
