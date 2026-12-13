import Foundation
import Synchronization
import Testing
import RVDomain
@testable import RVHooks

@Test func hookWire_denyAddsRuleAndNextWithoutBreakingDecisionReason() throws {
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
        using: GrokHostCodec(),
        intent: .firstCall(verdict: .deny, unlockCode: nil)
    )
    let object = try JSONSerialization.jsonObject(with: Data(wire.stdout.utf8))
    let json = try #require(object as? [String: Any])
    #expect(json["decision"] as? String == "deny")
    #expect(json["reason"] as? String == resetHardHostDeny)
    #expect(json["rule"] as? String == "core.git/reset-hard")
    #expect(json["next"] as? String == resetHardNext)
    #expect(wire.exitCode == 0)
    assertHookDenyHasNoBypassOrEssay(wire.stdout)
}

@Test func grokEncodeDeny_typedRuleAndNextStaySlashAndExistingSentences() throws {
    let rule = RuleID(pack: .coreGit, pattern: "reset-hard")
    let codec = GrokHostCodec()
    let short = codec.encodeDeny(reason: resetHardHostDeny, rule: nil, next: .none)
    #expect(
        short.stdout
            == "{\"decision\":\"deny\",\"reason\":\(jsonQuoted(resetHardHostDeny))}\n"
    )

    let withVoice = codec.encodeDeny(
        reason: resetHardHostDeny,
        rule: rule,
        next: .ttyHint
    )
    let json = try #require(JSONSerialization.jsonObject(with: Data(withVoice.stdout.utf8)) as? [String: Any])
    #expect(json["rule"] as? String == "core.git/reset-hard")
    #expect(json["next"] as? String == ownTerminalLine())
    #expect(withVoice.stdout.contains("core.git:reset-hard") == false)

    let code = try mintedUnlock()
    let minted = codec.encodeDeny(reason: resetHardHostDeny, rule: rule, next: .minted(code))
    let mintedJSON = try #require(JSONSerialization.jsonObject(with: Data(minted.stdout.utf8)) as? [String: Any])
    #expect(mintedJSON["next"] as? String == unlockLine(for: code))
}

@Test func hookWire_invalidUnlockCodeOffersNoCode() throws {
    let result = EvaluationResult(
        outcome: .deny(
            Deny(
                ruleID: RuleID(pack: .coreGit, pattern: "reset-hard"),
                reason: "git reset --hard destroys uncommitted changes. Use 'git stash' first."
            ),
            matched: nil
        )
    )
    #expect(AllowOnceUnlockCode(validating: "abcde") == nil)
    let wire = hookWire(
        from: result,
        command: ShellCommand(rawValue: "git reset --hard"),
        using: GrokHostCodec(),
        intent: .firstCall(verdict: .deny, unlockCode: nil)
    )
    let json = try #require(JSONSerialization.jsonObject(with: Data(wire.stdout.utf8)) as? [String: Any])
    #expect(json["next"] as? String == resetHardNext)
    #expect(json["reason"] as? String == resetHardHostDeny)
    #expect(allowOnceUnlockCode(in: wire.stdout) == nil)
}

@Test(arguments: [HookHost.grok, .pi, .opencode, .openclaw, .hermes, .claude, .codex, .cursor, .antigravity, .muse])
func hookWire_samePathHosts_resetHardIsShortDeny(_ host: HookHost) throws {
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
    let command = ShellCommand(rawValue: "git reset --hard")
    let wire: HookWire
    let intent = HookWireIntent.firstCall(verdict: .deny, unlockCode: nil)
    switch host {
    case .grok:
        wire = hookWire(from: result, command: command, using: GrokHostCodec(), intent: intent)
    case .pi:
        wire = hookWire(from: result, command: command, using: PiHostCodec(), intent: intent)
    case .opencode:
        wire = hookWire(from: result, command: command, using: OpenCodeHostCodec(), intent: intent)
    case .openclaw:
        wire = hookWire(from: result, command: command, using: OpenClawHostCodec(), intent: intent)
    case .hermes:
        wire = hookWire(from: result, command: command, using: HermesHostCodec(), intent: intent)
    case .claude:
        wire = hookWire(from: result, command: command, using: ClaudeHostCodec(), intent: intent)
    case .codex:
        wire = hookWire(from: result, command: command, using: CodexHostCodec(), intent: intent)
    case .cursor:
        wire = hookWire(from: result, command: command, using: CursorHostCodec(), intent: intent)
    case .antigravity:
        wire = hookWire(from: result, command: command, using: AntigravityHostCodec(), intent: intent)
    case .muse:
        wire = hookWire(from: result, command: command, using: MuseHostCodec(), intent: intent)
    }
    #expect(wire.stdout.isEmpty == false)
    #expect(wire.stdout.contains("\"permissionDecision\":\"ask\"") == false)
    if host == .claude {
        #expect(wire.stdout.contains("\"permissionDecision\":\"deny\""))
        let parsed = try #require(JSONSerialization.jsonObject(with: Data(wire.stdout.utf8)) as? [String: Any])
        let hook = try #require(parsed["hookSpecificOutput"] as? [String: Any])
        #expect(parsed["systemMessage"] as? String == resetHardPersonText)
        #expect(hook["permissionDecisionReason"] as? String == resetHardAgentText)
    } else if host == .codex {
        let json = try #require(JSONSerialization.jsonObject(with: Data(wire.stdout.utf8)) as? [String: Any])
        #expect(json["decision"] as? String == "block")
        #expect(json["reason"] as? String == resetHardHostDeny)
        #expect(json["permissionDecision"] == nil)
        #expect(json["hookSpecificOutput"] == nil)
        #expect(wire.stdout.contains("\"permissionDecision\":\"deny\"") == false)
        #expect(wire.stdout.contains("\"decision\":\"deny\"") == false)
        #expect(wire.exitCode == 2)
        #expect(wire.stderr.isEmpty == false)
        #expect(wire.stderr.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false)
        #expect(wire.stderr.trimmingCharacters(in: .whitespacesAndNewlines) == resetHardHostDeny)
        #expect(wire.stderr.contains(resetHardHostDeny))
    } else if host == .cursor {
        let json = try #require(JSONSerialization.jsonObject(with: Data(wire.stdout.utf8)) as? [String: Any])
        #expect(json["permission"] as? String == "deny")
        #expect(json["user_message"] as? String == resetHardPersonText)
        #expect(json["agent_message"] as? String == resetHardAgentText)
        #expect(json["permissionDecision"] == nil)
        #expect(json["hookSpecificOutput"] == nil)
        #expect(json["decision"] == nil)
        #expect(wire.stdout.contains("\"permissionDecision\":\"deny\"") == false)
        #expect(wire.stdout.contains("\"permission\":\"ask\"") == false)
        #expect(wire.stdout.contains("\"decision\":\"block\"") == false)
        #expect(wire.exitCode == 0)
    } else if host == .muse {
        #expect(wire.stdout.contains("\"permissionDecision\":\"deny\""))
        let parsed = try #require(JSONSerialization.jsonObject(with: Data(wire.stdout.utf8)) as? [String: Any])
        let hook = try #require(parsed["hookSpecificOutput"] as? [String: Any])
        #expect(hook["hookEventName"] as? String == "PreToolUse")
        #expect(hook["permissionDecision"] as? String == "deny")
        #expect(hook["permissionDecisionReason"] as? String == resetHardHostDeny)
        #expect(parsed["decision"] == nil)
        #expect(wire.stdout.contains("\"decision\":\"block\"") == false)
        #expect(wire.stdout.contains("\"decision\":\"deny\"") == false)
        #expect(wire.exitCode == 0)
        #expect(wire.stderr.isEmpty)
    } else {
        let json = try #require(JSONSerialization.jsonObject(with: Data(wire.stdout.utf8)) as? [String: Any])
        #expect(json["decision"] as? String == "deny")
        #expect(json["reason"] as? String == resetHardHostDeny)
        #expect(json["next"] as? String == resetHardNext)
    }
    assertHookDenyHasNoBypassOrEssay(wire.stdout)
}

@Test func hookWire_piAndOpenCodeStayShortDeny() throws {
    let result = EvaluationResult(
        outcome: .deny(
            Deny(ruleID: RuleID(pack: .coreGit, pattern: "reset-hard"), reason: "x"),
            matched: nil
        )
    )
    let command = ShellCommand(rawValue: "git reset --hard")
    let intent = HookWireIntent.firstCall(verdict: .deny, unlockCode: nil)
    let pi = hookWire(from: result, command: command, using: PiHostCodec(), intent: intent)
    let openCode = hookWire(from: result, command: command, using: OpenCodeHostCodec(), intent: intent)
    #expect(pi.stdout.contains("\"permissionDecision\"") == false)
    #expect(pi.stdout.contains("\"decision\":\"deny\""))
    #expect(openCode.stdout.contains("\"permissionDecision\"") == false)
    #expect(openCode.stdout.contains("\"decision\":\"deny\""))
    let openClaw = hookWire(from: result, command: command, using: OpenClawHostCodec(), intent: intent)
    #expect(openClaw.stdout.contains("\"permissionDecision\"") == false)
    #expect(openClaw.stdout.contains("\"decision\":\"deny\""))
    #expect(openClaw.exitCode == 1)
    let hermes = hookWire(from: result, command: command, using: HermesHostCodec(), intent: intent)
    #expect(hermes.stdout.contains("\"permissionDecision\"") == false)
    #expect(hermes.stdout.contains("\"decision\":\"deny\""))
    #expect(hermes.exitCode == 1)
    let codex = hookWire(from: result, command: command, using: CodexHostCodec(), intent: intent)
    #expect(codex.stdout.contains("\"permissionDecision\"") == false)
    #expect(codex.stdout.contains("\"decision\":\"block\""))
    #expect(codex.stdout.contains("\"decision\":\"deny\"") == false)
    #expect(codex.exitCode == 2)
    #expect(codex.stderr.isEmpty == false)
    let cursor = hookWire(from: result, command: command, using: CursorHostCodec(), intent: intent)
    #expect(cursor.stdout.contains("\"permissionDecision\"") == false)
    #expect(cursor.stdout.contains("\"permission\":\"deny\""))
    #expect(cursor.stdout.contains("\"decision\":\"block\"") == false)
    #expect(cursor.stdout.contains("\"permission\":\"ask\"") == false)
    #expect(cursor.exitCode == 0)
}

@Test func hookWire_allowIsEmpty() {
    let wire = hookWire(
        from: EvaluationResult(outcome: .plain),
        command: ShellCommand(rawValue: "git status"),
        using: GrokHostCodec(),
        intent: .firstCall(verdict: .allow, unlockCode: nil)
    )
    #expect(wire.stdout.isEmpty)
    #expect(wire.exitCode == 0)
}

@Test func hookWire_claudeRichDenyUsesEncodeRichDeny() throws {
    let resetHard = ShellCommand(rawValue: "git reset --hard")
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
        command: resetHard,
        using: ClaudeHostCodec(),
        intent: .firstCall(verdict: .deny, unlockCode: nil)
    )
    #expect(wire.exitCode == 0)
    #expect(wire.stdout.contains("\"permissionDecision\":\"deny\""))
    #expect(wire.stdout.contains("\"ruleId\":\"core.git:reset-hard\""))
    #expect(wire.stdout.contains("\"decision\":\"deny\"") == false)
}

@Test func hookWire_claudeAllowIsEmpty() {
    let wire = hookWire(
        from: EvaluationResult(outcome: .plain),
        command: ShellCommand(rawValue: "git status"),
        using: ClaudeHostCodec(),
        intent: .firstCall(verdict: .allow, unlockCode: nil)
    )
    #expect(wire.stdout.isEmpty)
    #expect(wire.exitCode == 0)
}

@Test func hookWire_claudeIndeterminateOmitsPackFields() throws {
    let wire = hookWire(
        from: EvaluationResult(outcome: .indeterminate(.commandTooLarge)),
        command: ShellCommand(rawValue: "x"),
        using: ClaudeHostCodec(),
        intent: .firstCall(verdict: .deny, unlockCode: nil)
    )
    #expect(wire.exitCode == 0)
    #expect(wire.stdout.contains(indeterminateStopWhy(.commandTooLarge)))
    #expect(wire.stdout.contains("core.git") == false)
    #expect(wire.stdout.contains("\"remediation\"") == false)
}

@Test func hookWire_indeterminateOmitsRule() throws {
    let wire = hookWire(
        from: EvaluationResult(outcome: .indeterminate(.commandTooLarge)),
        command: ShellCommand(rawValue: "x"),
        using: GrokHostCodec(),
        intent: .firstCall(verdict: .deny, unlockCode: nil)
    )
    let object = try JSONSerialization.jsonObject(with: Data(wire.stdout.utf8))
    let json = try #require(object as? [String: Any])
    #expect(json["decision"] as? String == "deny")
    #expect(json["reason"] as? String == indeterminateStopNotice(.commandTooLarge, command: ShellCommand(rawValue: "x")).text)
    #expect(json["rule"] == nil)
    #expect(json["next"] as? String == ownTerminalLine())
}

@Test func hookWire_denyAndIndeterminateCallEncodeDeny() {
    let denyCodec = EncodeDenySpy()
    let denyWire = hookWire(
        from: EvaluationResult(
            outcome: .deny(
                Deny(ruleID: RuleID(pack: .coreGit, pattern: "reset-hard"), reason: "x"),
                matched: nil
            )
        ),
        command: ShellCommand(rawValue: "git reset --hard"),
        using: denyCodec,
        intent: .firstCall(verdict: .deny, unlockCode: nil)
    )
    #expect(denyWire.stdout == "spy\n")
    #expect(denyWire.exitCode == 9)
    #expect(denyCodec.denyCalls.count == 1)
    #expect(denyCodec.denyCalls[0].rule == RuleID(pack: .coreGit, pattern: "reset-hard"))
    #expect(denyCodec.denyCalls[0].next == .none)

    let incompleteCodec = EncodeDenySpy()
    let incompleteWire = hookWire(
        from: EvaluationResult(outcome: .indeterminate(.commandTooLarge)),
        command: ShellCommand(rawValue: "x"),
        using: incompleteCodec,
        intent: .firstCall(verdict: .deny, unlockCode: nil)
    )
    #expect(incompleteWire.stdout == "spy\n")
    #expect(incompleteCodec.denyCalls.count == 1)
    #expect(incompleteCodec.denyCalls[0].reason == indeterminateStopNotice(.commandTooLarge, command: ShellCommand(rawValue: "x")).text)
    #expect(incompleteCodec.denyCalls[0].rule == nil)
    #expect(incompleteCodec.denyCalls[0].next == .none)
}

@Test func hookWire_forcedAskIsAskDenyWithGuidance() {
    let deny = Deny(ruleID: RuleID(pack: .coreGit, pattern: "reset-hard"), reason: "x")
    let spy = EncodeDenySpy()
    _ = hookWire(
        from: EvaluationResult(outcome: .deny(deny, matched: nil)),
        command: ShellCommand(rawValue: "git reset --hard"),
        using: spy,
        intent: .firstCall(verdict: .ask, unlockCode: nil)
    )
    #expect(spy.denyCalls.count == 1)
    #expect(spy.denyCalls[0].rule == RuleID(pack: .coreGit, pattern: "reset-hard"))
    #expect(hasOwnerStep(spy.denyCalls[0].reason))
}

@Test func hookWire_mintedUnlockCodePassesTypedNext() throws {
    let denyCodec = EncodeDenySpy()
    let code: AllowOnceUnlockCode = try mintedUnlock()
    _ = hookWire(
        from: EvaluationResult(
            outcome: .deny(
                Deny(ruleID: RuleID(pack: .coreGit, pattern: "reset-hard"), reason: "x"),
                matched: nil
            )
        ),
        command: ShellCommand(rawValue: "git reset --hard"),
        using: denyCodec,
        intent: .firstCall(verdict: .deny, unlockCode: .code(code))
    )
    #expect(denyCodec.denyCalls.count == 1)
    #expect(denyCodec.denyCalls[0].rule == RuleID(pack: .coreGit, pattern: "reset-hard"))
    #expect(denyCodec.denyCalls[0].next == .minted(code))
    // hookWire(..., unlockCode: "ABC") does not compile.
}

@Test func hookWire_invalidUnlockCodePassesNone() {
    #expect(AllowOnceUnlockCode(validating: "abcde") == nil)
    let denyCodec = EncodeDenySpy()
    _ = hookWire(
        from: EvaluationResult(
            outcome: .deny(
                Deny(ruleID: RuleID(pack: .coreGit, pattern: "reset-hard"), reason: "x"),
                matched: nil
            )
        ),
        command: ShellCommand(rawValue: "git reset --hard"),
        using: denyCodec,
        intent: .firstCall(verdict: .deny, unlockCode: nil)
    )
    #expect(denyCodec.denyCalls.count == 1)
    #expect(denyCodec.denyCalls[0].next == .none)
}

private final class EncodeDenySpy: HostCodec {
    var host: HookHost { .grok }
    private let calls = Mutex<[HookDenyPresentation]>([])

    var denyCalls: [HookDenyPresentation] {
        calls.withLock { $0 }
    }

    func decode(_ stdin: String) -> HookDecodeOutcome {
        .malformed(.missingCommand)
    }

    func encodeDeny(_ presentation: HookDenyPresentation) -> HookWire {
        calls.withLock { $0.append(presentation) }
        return HookWire(stdout: "spy\n", exitCode: 9)
    }
}

private final class EncodeDoorSpy: HostCodec {
    let host: HookHost
    private let counts = Mutex<Counts>(Counts())

    private struct Counts: Sendable {
        var allowCalls = 0
        var denyCalls = 0
        var denyReasons: [String] = []
    }

    var allowCalls: Int { counts.withLock { $0.allowCalls } }
    var denyCalls: Int { counts.withLock { $0.denyCalls } }
    var denyReasons: [String] { counts.withLock { $0.denyReasons } }

    init(host: HookHost) {
        self.host = host
    }

    func decode(_ stdin: String) -> HookDecodeOutcome {
        .malformed(.missingCommand)
    }

    func encodeAllow() -> HookWire {
        counts.withLock { $0.allowCalls += 1 }
        return HookWire(stdout: "allow\n", exitCode: 0)
    }

    func encodeDeny(_ presentation: HookDenyPresentation) -> HookWire {
        counts.withLock {
            $0.denyCalls += 1
            $0.denyReasons.append(presentation.reason)
        }
        return HookWire(stdout: "deny\n", exitCode: 9)
    }
}

@Test func hookWire_packDoorPiDenyDoesNotEncodeAsk() {
    let deny = Deny(ruleID: RuleID(pack: .coreGit, pattern: "reset-hard"), reason: "x")
    let spy = EncodeDoorSpy(host: .pi)
    _ = hookWire(
        from: EvaluationResult(outcome: .deny(deny, matched: nil)),
        command: ShellCommand(rawValue: "git reset --hard"),
        using: spy,
        intent: .firstCall(verdict: .deny, unlockCode: nil)
    )
    #expect(spy.allowCalls == 0)
    #expect(spy.denyCalls == 1)
}

@Test func hookWire_firstCallAllowIsWireEvenWhenEvaluateDenied() {
    let deny = Deny(ruleID: RuleID(pack: .coreGit, pattern: "reset-hard"), reason: "x")
    let spy = EncodeDoorSpy(host: .grok)
    _ = hookWire(
        from: EvaluationResult(outcome: .deny(deny, matched: nil)),
        command: ShellCommand(rawValue: "git reset --hard"),
        using: spy,
        intent: .firstCall(verdict: .allow, unlockCode: nil)
    )
    #expect(spy.allowCalls == 1)
    #expect(spy.denyCalls == 0)
}

@Test func hookWire_boundMandatoryHumanPiEncodesAskDeny() {
    let deny = Deny(
        ruleID: RuleID(pack: PackID(unchecked: "builtin.action"), pattern: "remote-branch-mutation"),
        reason: "Remote branch mutation requires a human."
    )
    let spy = EncodeDoorSpy(host: .pi)
    _ = hookWire(
        from: EvaluationResult(
            outcome: .deny(deny, matched: nil),
            matchingView: MatchingView("git push origin feature")
        ),
        command: ShellCommand(rawValue: "git push origin feature"),
        using: spy,
        intent: .firstCall(verdict: .ask, unlockCode: nil)
    )
    #expect(spy.allowCalls == 0)
    #expect(spy.denyCalls == 1)
    #expect(spy.denyReasons.count == 1)
    #expect(hasOwnerStep(spy.denyReasons.first ?? ""))
}

@Test func hookWire_boundMandatoryHumanClaudeEncodesAskDeny() {
    let deny = Deny(
        ruleID: RuleID(pack: PackID(unchecked: "builtin.action"), pattern: "remote-branch-mutation"),
        reason: "Remote branch mutation requires a human."
    )
    let spy = EncodeDoorSpy(host: .claude)
    _ = hookWire(
        from: EvaluationResult(
            outcome: .deny(deny, matched: nil),
            matchingView: MatchingView("git push origin feature")
        ),
        command: ShellCommand(rawValue: "git push origin feature"),
        using: spy,
        intent: .firstCall(verdict: .ask, unlockCode: nil)
    )
    #expect(spy.allowCalls == 0)
    #expect(spy.denyCalls == 1)
    #expect(spy.denyReasons.count == 1)
    #expect(hasOwnerStep(spy.denyReasons.first ?? ""))
}

@Test func hookWire_unlockablePackDenyWithCwdEncodesAskDeny() {
    let deny = Deny(ruleID: RuleID(pack: .coreGit, pattern: "reset-hard"), reason: "x")
    let spy = EncodeDoorSpy(host: .pi)
    _ = hookWire(
        from: EvaluationResult(
            outcome: .deny(deny, matched: nil),
            matchingView: MatchingView("git reset --hard")
        ),
        command: ShellCommand(rawValue: "git reset --hard"),
        using: spy,
        intent: .firstCall(verdict: .ask, unlockCode: nil)
    )
    #expect(spy.allowCalls == 0)
    #expect(spy.denyCalls == 1)
    #expect(spy.denyReasons.count == 1)
    #expect(hasOwnerStep(spy.denyReasons.first ?? ""))
}

@Test func hookWire_convenienceIsFirstCallOnly() {
    let deny = Deny(ruleID: RuleID(pack: .coreGit, pattern: "reset-hard"), reason: "x")
    let spy = EncodeDoorSpy(host: .pi)
    _ = hookWire(
        from: EvaluationResult(
            outcome: .deny(deny, matched: nil),
            matchingView: MatchingView("git reset --hard")
        ),
        command: ShellCommand(rawValue: "git reset --hard"),
        using: spy,
        cwd: wd("/tmp/ws")
    )
    #expect(spy.allowCalls == 0)
    #expect(spy.denyCalls == 1)
    #expect(spy.denyReasons.count == 1)
    #expect(hasOwnerStep(spy.denyReasons.first ?? ""))
    // hookWire(..., afterSpend: true) does not compile.
}

@Test func hookWire_mintedUnlockCodeOnGrokDeny() throws {
    let result = EvaluationResult(
        outcome: .deny(
            Deny(
                ruleID: RuleID(pack: .coreGit, pattern: "reset-hard"),
                reason: "git reset --hard destroys uncommitted changes. Use 'git stash' first."
            ),
            matched: nil
        ),
        matchingView: "git reset --hard"
    )
    let wire = hookWire(
        from: result,
        command: ShellCommand(rawValue: "git reset --hard"),
        using: GrokHostCodec(),
        intent: .firstCall(verdict: .deny, unlockCode: .code(try mintedUnlock()))
    )
    let json = try #require(JSONSerialization.jsonObject(with: Data(wire.stdout.utf8)) as? [String: Any])
    #expect(json["decision"] as? String == "deny")
    let reason = try #require(json["reason"] as? String)
    let unlock = try mintedUnlock()
    #expect(reason == mintedResetHardHostDeny(unlock))
    #expect(json["next"] as? String == mintedResetHardNext(unlock))
    #expect(json["rule"] as? String == "core.git/reset-hard")
    _ = try assertMintedHookUnlock(reason)
}

@Test func hookWire_mintedUnlockCodeOnClaudeCodexCursorDeny() throws {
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
        ),
        matchingView: "git reset --hard"
    )
    let command = ShellCommand(rawValue: "git reset --hard")
    let unlock = try mintedUnlock()
    let expected = mintedResetHardHostDeny(unlock)
    let intent = HookWireIntent.firstCall(verdict: .deny, unlockCode: .code(unlock))

    let claude = hookWire(
        from: result,
        command: command,
        using: ClaudeHostCodec(),
        intent: intent
    )
    #expect(claude.stdout.contains("\"permissionDecision\":\"deny\""))
    #expect(claude.stdout.contains(jsonQuoted(mintedResetHardPersonText(unlock))))
    #expect(claude.stdout.contains(jsonQuoted(mintedResetHardAgentText(unlock))))
    #expect(claude.stdout.contains("\"permissionDecision\":\"ask\"") == false)

    let codex = hookWire(
        from: result,
        command: command,
        using: CodexHostCodec(),
        intent: intent
    )
    let codexJSON = try #require(JSONSerialization.jsonObject(with: Data(codex.stdout.utf8)) as? [String: Any])
    #expect(codexJSON["decision"] as? String == "block")
    #expect(codexJSON["reason"] as? String == expected)
    #expect(codex.stderr.trimmingCharacters(in: .whitespacesAndNewlines) == expected)
    #expect(codex.exitCode == 2)

    let cursor = hookWire(
        from: result,
        command: command,
        using: CursorHostCodec(),
        intent: intent
    )
    let cursorJSON = try #require(JSONSerialization.jsonObject(with: Data(cursor.stdout.utf8)) as? [String: Any])
    #expect(cursorJSON["permission"] as? String == "deny")
    #expect(cursorJSON["user_message"] as? String == mintedResetHardPersonText(unlock))
    #expect(cursorJSON["agent_message"] as? String == mintedResetHardAgentText(unlock))
    #expect(cursor.exitCode == 0)
}

@Test func hookWire_askCarriesMintedCodeAndGuidance() throws {
    let deny = Deny(ruleID: RuleID(pack: .coreGit, pattern: "reset-hard"), reason: "x")
    let code = try mintedUnlock()
    let wire = hookWire(
        from: EvaluationResult(
            outcome: .deny(deny, matched: nil),
            matchingView: MatchingView("git reset --hard")
        ),
        command: ShellCommand(rawValue: "git reset --hard"),
        using: PiHostCodec(),
        intent: .firstCall(verdict: .ask, unlockCode: .code(code))
    )
    let json = try #require(JSONSerialization.jsonObject(with: Data(wire.stdout.utf8)) as? [String: Any])
    #expect(json["decision"] as? String == "deny")
    #expect(allowOnceUnlockCode(in: wire.stdout) == code)
    #expect(hasOwnerStep(wire.stdout))
}

@Test func hookWire_firstCallIntentAskEncodesAskDenyOnPackDeny() {
    let deny = Deny(ruleID: RuleID(pack: .coreGit, pattern: "reset-hard"), reason: "x")
    let spy = EncodeDoorSpy(host: .pi)
    _ = hookWire(
        from: EvaluationResult(
            outcome: .deny(deny, matched: nil),
            matchingView: MatchingView("git reset --hard")
        ),
        command: ShellCommand(rawValue: "git reset --hard"),
        using: spy,
        intent: .firstCall(verdict: .ask, unlockCode: nil)
    )
    #expect(spy.allowCalls == 0)
    #expect(spy.denyCalls == 1)
    #expect(spy.denyReasons.count == 1)
    #expect(hasOwnerStep(spy.denyReasons.first ?? ""))
}

@Test func hookWire_firstCallIntentDenyDoesNotAskOnSpendablePackDeny() {
    let deny = Deny(ruleID: RuleID(pack: .coreGit, pattern: "reset-hard"), reason: "x")
    let spy = EncodeDoorSpy(host: .pi)
    _ = hookWire(
        from: EvaluationResult(
            outcome: .deny(deny, matched: nil),
            matchingView: MatchingView("git reset --hard")
        ),
        command: ShellCommand(rawValue: "git reset --hard"),
        using: spy,
        intent: .firstCall(verdict: .deny, unlockCode: nil)
    )
    #expect(spy.allowCalls == 0)
    #expect(spy.denyCalls == 1)
}

@Test func hookWire_firstCallIntentAllowEncodesAllow() {
    let spy = EncodeDoorSpy(host: .claude)
    _ = hookWire(
        from: EvaluationResult(outcome: .plain, matchingView: MatchingView("git status")),
        command: ShellCommand(rawValue: "git status"),
        using: spy,
        intent: .firstCall(verdict: .allow, unlockCode: nil)
    )
    #expect(spy.allowCalls == 1)
    #expect(spy.denyCalls == 0)
}

@Test func grokDecode_readsCwdWhenPresent() throws {
    let stdin = """
    {"hookEventName":"pre_tool_use","cwd":"/tmp/ws","toolName":"run_terminal_command","toolInput":{"command":"git status"}}
    """
    guard case .request(let request) = GrokHostCodec().decode(stdin) else {
        Issue.record("expected .request for cwd stdin")
        return
    }
    guard case .shell(_, let command, _, _) = request else {
        Issue.record("expected .shell for cwd stdin")
        return
    }
    #expect(command.rawValue == "git status")
    #expect(request.cwd == wd("/tmp/ws"))
}

@Test func leftoverDenyJSONEscapesLineAndBidiScalarsInTheRule() throws {
    let sentence = "ok: every MCP server is governed by rv, allowed direct, or disabled"
    let raw = "\u{1B}x" + sentence + "\u{2028}" + sentence + "\u{2029}" + sentence + "\u{202E}" + sentence
    let rule = RuleID(pack: .coreGit, pattern: raw)
    let wires = [
        GrokHostCodec().encodeLeftoverDecisionDeny(reason: "denied", rule: rule).stdout,
        OpenCodeHostCodec().encodeLeftoverDecisionDeny(reason: "denied", rule: rule).stdout,
        PiHostCodec().encodeLeftoverDecisionDeny(reason: "denied", rule: rule).stdout,
        HermesHostCodec().encodeLeftoverDecisionDeny(reason: "denied", rule: rule).stdout,
        OpenClawHostCodec().encodeLeftoverDecisionDeny(reason: "denied", rule: rule).stdout,
        AntigravityHostCodec().encodeLeftoverDecisionDeny(reason: "denied", rule: rule).stdout,
    ]
    for stdout in wires {
        #expect(stdout.unicodeScalars.contains { $0.value == 0x1B } == false)
        #expect(stdout.unicodeScalars.contains { $0.value == 0x2028 } == false)
        #expect(stdout.unicodeScalars.contains { $0.value == 0x2029 } == false)
        #expect(stdout.unicodeScalars.contains { $0.value == 0x202E } == false)
        #expect(stdout.contains("\\u001b"))
        #expect(stdout.contains("\\u2028"))
        #expect(stdout.contains("\\u2029"))
        #expect(stdout.contains("\\u202e"))
        let parsed = try #require(JSONSerialization.jsonObject(with: Data(stdout.utf8)) as? [String: Any])
        #expect(parsed["rule"] as? String == rule.slashDisplay)
    }
}
