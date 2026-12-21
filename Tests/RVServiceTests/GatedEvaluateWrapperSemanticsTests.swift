import Foundation
import Testing
import RVDomain
import RVPolicy
@testable import RVService

@Suite("GatedEvaluate wrapper semantics")
struct GatedEvaluateWrapperSemanticsTests {
    @Test func bashDashC_matchesDirectGitReset() async throws {
        let direct = try await peek("git reset --hard")
        let wrapped = try await peek("bash -c 'git reset --hard'")
        #expect(direct.decision == wrapped.decision)
        guard case .deny = direct.decision else {
            Issue.record("direct reset --hard must deny")
            return
        }
        #expect(wrapped.analysis.innermost == direct.analysis.innermost)
        #expect(wrapped.analysis.gitAction == .reset(mode: .hard, target: nil))
        #expect(wrapped.analysis.wrappers == [.bash])
    }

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

    @Test func pythonOsSystem_isSurfacedOrDenied() async throws {
        let result = try await peek(#"python -c "os.system('git reset --hard')""#)
        guard case .deny = result.decision else {
            Issue.record("python os.system reset --hard must not silent-allow")
            return
        }
        #expect(result.analysis.gitAction == .reset(mode: .hard, target: nil))
        #expect(result.analysis.wrappers == [.python])
    }

    @Test func pythonPrintReset_isAllowed() async throws {
        let result = try await peek(#"python -c "print('git reset --hard')""#)
        #expect(result.decision == .allow)
        #expect(result.analysis.wrappers.isEmpty)
    }

    @Test func capturedPythonAssignment_isAllowed() async throws {
        let result = try await peek(#"python3 -c "x = 1""#)
        #expect(result.decision == .allow)
        #expect(result.analysis.innermost != .unwrapLimited)
    }

    @Test func pythonDollarPayload_isUnwrapLimited() async throws {
        // Build 29: the host's lean list runs this; the engine's honest
        // verdict is read on the full list (`guard.stops: full`).
        let fullStops = try stopsHome("full")
        defer { remove(fullStops) }
        let result = try await peek(#"python3 -c "$CMD""#, home: fullStops)
        guard case .deny(let deny) = result.decision else {
            Issue.record("python -c $ payload must deny, got \(result.decision)")
            return
        }
        #expect(deny.ruleID == ActionPolicyEngine.Builtin.unwrapLimited.ruleID)
        #expect(result.analysis.innermost == .unwrapLimited)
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
        // Build 29: the host's lean list runs this; the engine's honest
        // verdict is read on the full list (`guard.stops: full`).
        let fullStops = try stopsHome("full")
        defer { remove(fullStops) }
        let unquoted = try await peek("bash -c git reset --hard", home: fullStops)
        guard case .deny = unquoted.decision else {
            Issue.record("unquoted -c must deny, got \(unquoted.decision)")
            return
        }
        #expect(unquoted.analysis.innermost == .unwrapLimited)

        let dollar = try await peek("bash -c $CMD", home: fullStops)
        guard case .deny(let deny) = dollar.decision else {
            Issue.record("$ -c must deny, got \(dollar.decision)")
            return
        }
        #expect(deny.ruleID == ActionPolicyEngine.Builtin.unwrapLimited.ruleID)
        #expect(dollar.analysis.innermost == .unwrapLimited)
    }

    @Test func pythonPrintOsSystem_isSurfacedOrDenied() async throws {
        let result = try await peek(#"python -c "print(os.system('git reset --hard'))""#)
        guard case .deny = result.decision else {
            Issue.record("print(os.system) must not silent-allow")
            return
        }
        #expect(result.analysis.gitAction == .reset(mode: .hard, target: nil))
        #expect(result.analysis.wrappers == [.python])
    }

    @Test func deepWrapperChain_asksOrDenies() async throws {
        // Build 29: the host's lean list runs this; the engine's honest
        // verdict is read on the full list (`guard.stops: full`).
        let fullStops = try stopsHome("full")
        defer { remove(fullStops) }
        let command = "sudo env command sudo env command sudo env command bash -c 'echo hello'"
        let result = try await peek(command, home: fullStops)
        guard case .deny(let deny) = result.decision else {
            Issue.record("deep wrappers must not silent-allow, got \(result.decision)")
            return
        }
        #expect(deny.ruleID == ActionPolicyEngine.Builtin.unwrapLimited.ruleID)
        #expect(result.analysis.innermost == .unwrapLimited)
    }
}

private func peek(_ command: String, home: HomeDirectory? = nil) async throws -> EvaluationResult {
    return await GatedEvaluate().peek(
        EvaluationRequest(command: ShellCommand(rawValue: command), enabledPacks: dayOnePackIDs),
        cwd: WorkingDirectory(validating: "/tmp/ws"),
        home: home,
        grants: EphemeralAllowOnceTable(),
        now: Date(timeIntervalSince1970: 1_700_000_000),
        allowlist: { .empty }
    )
}
