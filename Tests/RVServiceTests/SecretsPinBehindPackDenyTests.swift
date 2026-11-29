import Testing
import RVDomain
@testable import RVService

/// A pack deny no longer hides a secret read or an rv-weakening command in
/// the same line: the secret-path fold and self-protection run behind it,
/// and their verdict (pinned) replaces the pack deny.
@Suite struct SecretsPinBehindPackDenyTests {
    let session = EvaluateSession()

    func pack(_ command: String) -> EvaluationResult {
        session.evaluate(EvaluationRequest(command: ShellCommand(rawValue: command), enabledPacks: dayOnePackIDs))
    }

    func door(_ command: String) -> EvaluationResult {
        session.evaluateWithSemantics(EvaluationRequest(command: ShellCommand(rawValue: command), enabledPacks: dayOnePackIDs))
    }

    @Test(arguments: [
        "git reset --hard && cat ~/.ssh/id_rsa",
        "cat ~/.ssh/id_rsa && git reset --hard",
        "git reset --hard; cat ~/.aws/credentials",
        "rm -rf / ; cat ~/.ssh/id_rsa",
        "git reset --hard && echo x > ~/.config/rv/packs/evil.json",
        "rm -rf ~/.ssh && cat ~/.aws/credentials",
    ])
    func secretBehindAPackDeny_isPinned(_ command: String) {
        for result in [pack(command), door(command)] {
            guard case .deny(let deny) = result.decision else {
                Issue.record("\(command) must deny, got \(result.decision)")
                continue
            }
            #expect(deny.ruleID.pack == .coreSecrets, "\(command): \(deny.ruleID.rawValue)")
            #expect(HookAuthorization.isPinned(result), "\(command)")
        }
    }

    @Test func weakeningRVBehindAPackDeny_isSelfProtection() {
        let result = pack("git reset --hard && rv packs disable core.git")
        #expect(result.decision == .indeterminate(.selfProtection))
    }

    @Test(arguments: [
        ("git reset --hard", "core.git:reset-hard"),
        ("git reset --hard && echo done", "core.git:reset-hard"),
        // The secret path is the denied operation's own operand: the pinned
        // 0.11.0 rule id stands (deny.json rm-rf-ssh-stays-filesystem).
        ("rm -rf ~/.ssh", "core.filesystem:rm-rf-root-home"),
        ("unlink ~/.ssh/id_ed25519", "core.filesystem:unlink-root-home"),
    ])
    func packDenyAlone_isUnchanged(_ command: String, _ rule: String) {
        guard case .deny(let deny) = pack(command).decision else {
            Issue.record("\(command) must deny")
            return
        }
        #expect(deny.ruleID.rawValue == rule)
        #expect(HookAuthorization.isPinned(pack(command)) == false)
    }
}
