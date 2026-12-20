import Foundation
import Testing
import RVDomain
@testable import RVHooks

@Test func hookWire_claudeFirstCallDeny_isRichJSONViaHostCodec() throws {
    let command = ShellCommand(rawValue: "git reset --hard")
    let match = RuleMatch(
        ruleID: RuleID(pack: .coreGit, pattern: "reset-hard"),
        severity: .critical,
        reason: "git reset --hard destroys uncommitted changes. Use 'git stash' first.",
        explanation: "Discards every uncommitted change."
    )
    let result = EvaluationResult(
        outcome: .deny(
            Deny(ruleID: match.ruleID, reason: match.reason),
            matched: match
        )
    )
    let wire = hookWire(
        from: result,
        command: command,
        using: ClaudeHostCodec(),
        intent: .firstCall(verdict: .deny, unlockCode: nil)
    )
    #expect(wire.exitCode == 0)
    #expect(wire.stdout.contains("\"permissionDecision\":\"deny\""))
    #expect(wire.stdout.contains("\"ruleId\":\"core.git:reset-hard\""))
    #expect(wire.stdout.contains("\"packId\":\"core.git\""))
    #expect(wire.stdout.contains("\"severity\":\"critical\""))
    #expect(wire.stdout.contains("\"systemMessage\""))
    #expect(wire.stdout.contains("\"permissionDecision\":\"ask\"") == false)
    #expect(wire.stdout.contains("\"decision\":\"deny\"") == false)
    #expect(wire.stdout.hasSuffix("\n"))
    assertHookDenyHasNoBypassOrEssay(wire.stdout)
}

@Test func hookWire_museFirstCallDeny_isPermissionDecisionViaHostCodec() throws {
    let command = ShellCommand(rawValue: "git reset --hard")
    let match = RuleMatch(
        ruleID: RuleID(pack: .coreGit, pattern: "reset-hard"),
        severity: .critical,
        reason: "git reset --hard destroys uncommitted changes. Use 'git stash' first.",
        explanation: "Discards every uncommitted change."
    )
    let result = EvaluationResult(
        outcome: .deny(
            Deny(ruleID: match.ruleID, reason: match.reason),
            matched: match
        )
    )
    let wire = hookWire(
        from: result,
        command: command,
        using: MuseHostCodec(),
        intent: .firstCall(verdict: .deny, unlockCode: nil)
    )
    #expect(wire.exitCode == 0)
    #expect(wire.stderr.isEmpty)
    #expect(wire.stdout.contains("\"hookEventName\":\"PreToolUse\""))
    #expect(wire.stdout.contains("\"permissionDecision\":\"deny\""))
    #expect(wire.stdout.contains("\"permissionDecisionReason\""))
    #expect(wire.stdout.contains("\"permissionDecision\":\"ask\"") == false)
    #expect(wire.stdout.contains("\"decision\":\"block\"") == false)
    #expect(wire.stdout.contains("\"decision\":\"deny\"") == false)
    #expect(wire.stdout.hasSuffix("\n"))
    assertHookDenyHasNoBypassOrEssay(wire.stdout)
}

@Test func hookWire_evaluatedDeny_leftoverCodecIsEncodeDeny() throws {
    let codec = LeftoverVoiceCodec()
    let command = ShellCommand(rawValue: "git reset --hard")
    let deny = Deny(
        ruleID: RuleID(pack: .coreGit, pattern: "reset-hard"),
        reason: "git reset --hard destroys uncommitted changes. Use 'git stash' first."
    )
    let result = EvaluationResult(outcome: .deny(deny, matched: nil))
    let evaluated = hookWire(
        from: result,
        command: command,
        using: codec,
        intent: .firstCall(verdict: .deny, unlockCode: nil)
    )
    let leftover = codec.encodeDeny(cardPresentation(
        stopCard(command: command, deny: deny, voice: .plain, host: codec.host), deny: deny))
    #expect(evaluated == leftover)
    #expect(evaluated.stdout.contains(jsonQuoted(hostDenyLine(command: command, deny: deny))))

    // An ask-tier verdict is the same plain stop.
    let askEvaluated = hookWire(
        from: result,
        command: command,
        using: codec,
        intent: .firstCall(verdict: .ask, unlockCode: nil)
    )
    #expect(askEvaluated == leftover)
}

@Test func hookFileWire_deny_leftoverCodecIsEncodeDeny() {
    let codec = LeftoverVoiceCodec()
    let result = secretsEnvFileDeny()
    let file = hookFileWire(from: result, using: codec)
    let ruleID = RuleID(pack: .coreSecrets, pattern: "env")
    let deny = Deny(ruleID: ruleID, reason: "Access to a sensitive path is not allowed.")
    let leftover = codec.encodeDeny(cardPresentation(
        stopCard(command: nil, deny: deny, voice: .plain, host: codec.host), deny: deny))
    #expect(file == leftover)
    #expect(file.stdout.contains(jsonQuoted(hostFileDenyLine(deny: deny))))
}

@Test func hookWire_claudeEvaluatedAllowOrIncomplete_isIncompleteDeny() {
    let codec = ClaudeHostCodec()
    let command = ShellCommand(rawValue: "git status")
    let allow = hookWire(
        from: EvaluationResult(outcome: .plain),
        command: command,
        using: codec,
        intent: .firstCall(verdict: .deny, unlockCode: nil)
    )
    let incomplete = codec.encodeDeny(noticePresentation(indeterminateStopNotice(nil, command: command)))
    #expect(allow == incomplete)
    #expect(allow != codec.encodeAllow())
    #expect(allow.stdout.contains("rv couldn't finish checking it"))

    let oversize = hookWire(
        from: EvaluationResult(outcome: .indeterminate(.commandTooLarge)),
        command: command,
        using: codec,
        intent: .firstCall(verdict: .deny, unlockCode: nil)
    )
    #expect(
        oversize
            == codec.encodeDeny(noticePresentation(indeterminateStopNotice(.commandTooLarge, command: command))))

    let live = hookWire(
        from: EvaluationResult(outcome: .plain),
        command: command,
        using: codec,
        intent: .firstCall(verdict: .deny, unlockCode: nil)
    )
    #expect(live == incomplete)
}

@Test func hookFileWire_claudeMatchedDenyIsRichJSON() {
    let wire = hookFileWire(from: secretsEnvFileDeny(), using: ClaudeHostCodec())
    #expect(wire.exitCode == 0)
    #expect(wire.stdout.contains("\"permissionDecision\":\"deny\""))
    #expect(wire.stdout.contains("\"ruleId\":\"core.secrets:env\""))
    #expect(wire.stdout.contains("\"packId\":\"core.secrets\""))
    #expect(wire.stdout.contains("\"decision\":\"deny\"") == false)
}

@Test func hookFileWire_claudeUnmatchedAndIncompleteUseEncodeDeny() {
    let codec = ClaudeHostCodec()
    let deny = Deny(
        ruleID: RuleID(pack: .coreSecrets, pattern: "env"),
        reason: "Access to a sensitive path is not allowed."
    )
    let unmatched = EvaluationResult(outcome: .deny(deny, matched: nil))
    #expect(
        hookFileWire(from: unmatched, using: codec)
            == codec.encodeDeny(cardPresentation(
                stopCard(command: nil, deny: deny, voice: .plain, host: .claude), deny: deny))
    )
    #expect(
        hookFileWire(
            from: EvaluationResult(outcome: .indeterminate(.commandTooLarge)),
            using: codec
        )
            == codec.encodeDeny(noticePresentation(indeterminateStopNotice(.commandTooLarge, command: nil)))
    )
    #expect(
        hookFileWire(from: EvaluationResult(outcome: .plain), using: codec)
            == codec.encodeAllow()
    )
}

/// REQ-T4 at the presentation seam: evaluated allow composes the
/// incomplete deny, file allow composes no deny; the matched rule and
/// both voices cross the seam as data. An ask-tier verdict is the same
/// plain stop.
@Test func presentation_carriesMatchedRuleAndBothVoices() {
    let command = ShellCommand(rawValue: "git reset --hard")
    let match = RuleMatch(
        ruleID: RuleID(pack: .coreGit, pattern: "reset-hard"),
        severity: .critical,
        reason: "git reset --hard destroys uncommitted changes. Use 'git stash' first."
    )
    let denied = EvaluationResult(
        outcome: .deny(Deny(ruleID: match.ruleID, reason: match.reason), matched: match)
    )

    let deny = denyPresentation(from: denied, command: command, unlockCode: nil)
    #expect(deny.matched == match)
    #expect(deny.rule == match.ruleID)
    #expect(deny.agentText == resetHardAgentText)
    #expect(deny.personText == resetHardPersonText)
    #expect(deny.reason == resetHardHostDeny)
    #expect(deny.nextText == resetHardNext)

    let ask = askDenyPresentation(from: denied, command: command, unlockCode: nil, askRecorded: true)
    #expect(ask == deny)
    let askUnrecorded = askDenyPresentation(from: denied, command: command, unlockCode: nil, askRecorded: false)
    #expect(askUnrecorded == deny)

    let evaluatedAllow = denyPresentation(
        from: EvaluationResult(outcome: .plain),
        command: command,
        unlockCode: nil
    )
    #expect(evaluatedAllow.reason == indeterminateStopNotice(nil, command: command).text)
    #expect(evaluatedAllow.matched == nil)
    #expect(fileDenyPresentation(from: EvaluationResult(outcome: .plain)) == nil)
    #expect(fileDenyPresentation(from: denied)?.matched == match)
}

private func secretsEnvFileDeny() -> EvaluationResult {
    let reason = "Access to a sensitive path is not allowed."
    let ruleID = RuleID(pack: .coreSecrets, pattern: "env")
    let matched = RuleMatch(
        ruleID: ruleID,
        severity: .high,
        reason: reason
    )
    return EvaluationResult(
        outcome: .deny(Deny(ruleID: ruleID, reason: reason), matched: matched)
    )
}

private struct LeftoverVoiceCodec: HostCodec {
    var host: HookHost { .pi }

    func decode(_ stdin: String) -> HookDecodeOutcome {
        .malformed(.missingCommand)
    }

    func encodeDeny(_ presentation: HookDenyPresentation) -> HookWire {
        encodeLeftoverDecisionDeny(presentation)
    }
}
