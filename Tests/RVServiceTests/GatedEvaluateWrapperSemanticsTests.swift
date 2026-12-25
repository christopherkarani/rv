import Foundation
import Testing
import RVDomain
import RVPolicy
@testable import RVService

@Suite("GatedEvaluate wrapper semantics")
struct GatedEvaluateWrapperSemanticsTests {
    @Test func sudoEnvSh_showsWrappersAndInnerAction() async throws {
        let result = try await peek("sudo env FOO=bar sh -c 'git reset --hard'")
        guard case .deny(let deny) = result.decision else {
            Issue.record("wrapped reset --hard must deny")
            return
        }
        #expect(deny.ruleID.pack == .coreGit)
        #expect(result.analysis.wrappers == [.sudo, .env, .sh])
        #expect(result.analysis.gitAction == .reset(mode: .hard, target: nil))
    }

    @Test func echoQuotedRm_isNotExecutedDelete() async throws {
        let result = try await peek("echo 'rm -rf /'")
        #expect(result.decision == .allow)
        #expect(result.analysis.filesystemAction == nil)
        #expect(result.analysis.innermost == .unknown)
    }

    @Test func capturedPythonAssignment_isAllowed() async throws {
        let result = try await peek(#"python3 -c "x = 1""#)
        #expect(result.decision == .allow)
        #expect(result.analysis.innermost != .unwrapLimited)
    }

    @Test func pythonQuotedHeredocOsSystem_isDenied() async throws {
        let result = try await peek("python3 <<'PY'\nimport os\nos.system('git reset --hard')\nPY")
        guard case .deny(let deny) = result.decision else {
            Issue.record("python heredoc os.system reset must deny, got \(result.decision)")
            return
        }
        #expect(deny.ruleID.pack == .coreGit)
    }

    @Test func unquotedAndDollarDashC_neverSilentAllow() async throws {
        let unquoted = try await peek("bash -c git reset --hard")
        guard case .deny = unquoted.decision else {
            Issue.record("unquoted -c must deny, got \(unquoted.decision)")
            return
        }
        #expect(unquoted.analysis.innermost == .unwrapLimited)

        let dollar = try await peek("bash -c $CMD")
        guard case .deny(let deny) = dollar.decision else {
            Issue.record("$ -c must deny, got \(dollar.decision)")
            return
        }
        #expect(deny.ruleID == ActionPolicyEngine.Builtin.unwrapLimited.ruleID)
        #expect(dollar.analysis.innermost == .unwrapLimited)
    }

    @Test func deepWrapperChain_asksOrDenies() async throws {
        let command = "sudo env command sudo env command sudo env command bash -c 'echo hello'"
        let result = try await peek(command)
        guard case .deny(let deny) = result.decision else {
            Issue.record("deep wrappers must not silent-allow, got \(result.decision)")
            return
        }
        #expect(deny.ruleID == ActionPolicyEngine.Builtin.unwrapLimited.ruleID)
        #expect(result.analysis.innermost == .unwrapLimited)
    }
}

private func peek(_ command: String) async throws -> EvaluationResult {
    return await GatedEvaluate().peek(
        EvaluationRequest(command: ShellCommand(rawValue: command), enabledPacks: dayOnePackIDs),
        cwd: WorkingDirectory(validating: "/tmp/ws"),
        grants: EphemeralAllowOnceTable(),
        now: Date(timeIntervalSince1970: 1_700_000_000),
        allowlist: { .empty }
    )
}
