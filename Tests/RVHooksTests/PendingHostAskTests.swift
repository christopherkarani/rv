import Foundation
import Testing
import RVDomain
@testable import RVHooks

/// Asks are gone from the free product: the hook door never records a
/// pending ask. An ask-tier command with no way back is the plain stop on
/// every host, whatever the record port would have done.
@Suite("PendingHostAsk hook door")
struct PendingHostAskHookTests {
    @Test func PendingHostAsk_askTierRecordsNothing() async throws {
        let probe = PendingHostAskProbe()
        let wire = await hookWire(
            host: .pi,
            stdin: piAskStdin(session: "sess-pi"),
            world: hookWorld(
                evaluate: { _, _ in resetHardDeny },
                recordHostAsk: { request, action in
                    try await probe.record(request, action)
                }
            )
        )
        let json = try askDenyJSON(wire)
        #expect(json["rule"] as? String == "core.git/reset-hard")
        #expect(wire.exitCode == 1)
        #expect(await probe.records.isEmpty)
    }

    @Test func PendingHostAsk_spendEnvelopeIsAnotherPlainStop() async throws {
        let probe = PendingHostAskProbe()
        let wire = await hookWire(
            host: .pi,
            stdin: piSpendStdin(session: "sess-pi", command: "git reset --hard"),
            world: hookWorld(
                evaluate: { _, _ in resetHardDeny },
                recordHostAsk: { request, action in
                    try await probe.record(request, action)
                }
            )
        )
        _ = try askDenyJSON(wire)
        #expect(await probe.records.isEmpty)
    }

    @Test(arguments: HookHost.allCases)
    func PendingHostAsk_allHostsPlainStop(_ host: HookHost) async throws {
        let probe = PendingHostAskProbe()
        await probe.failRecord(with: .encodeFailed)
        let wire = await hookWire(
            host: host,
            stdin: askStdin(host),
            world: hookWorld(
                evaluate: { _, _ in resetHardDeny },
                recordHostAsk: { request, action in
                    try await probe.record(request, action)
                }
            )
        )
        #expect(wire.stdout.isEmpty == false, "\(host)")
        #expect(wire.stdout.contains("\"decision\":\"ask\"") == false, "\(host)")
        #expect(wire.stdout.contains("\"permission\":\"ask\"") == false, "\(host)")
        #expect(wire.stdout.contains("\"permissionDecision\":\"ask\"") == false, "\(host)")
        #expect(wire.stdout.contains("approve it in RV") == false, "\(host)")
        #expect(wire.stdout.contains("rv unlock") == false, "\(host)")
        #expect(hasOwnerStep(wire.stdout), "\(host)")
        #expect(await probe.records.isEmpty, "\(host)")
    }
}

private actor PendingHostAskProbe {
    struct Call: Sendable {
        var request: HookRequest
        var action: ProposedAction
    }

    private(set) var records: [Call] = []
    private var recordFailure: PendingApprovalError?

    func record(_ request: HookRequest, _ action: ProposedAction) throws {
        if let recordFailure {
            throw recordFailure
        }
        records.append(Call(request: request, action: action))
    }

    func failRecord(with error: PendingApprovalError) {
        recordFailure = error
    }
}

private let resetHardDeny = EvaluationResult(
    outcome: .deny(
        Deny(
            ruleID: RuleID(pack: .coreGit, pattern: "reset-hard"),
            reason: "git reset --hard destroys uncommitted changes"
        ),
        matched: nil
    ),
    matchingView: MatchingView("git reset --hard"),
    analysis: .git(.reset(mode: .hard, target: nil))
)

private func piAskStdin(session: String?, command: String = "git reset --hard") -> String {
    if let session {
        return """
        {"toolName":"bash","cwd":"/tmp/ws","sessionId":"\(session)","input":{"command":"\(command)"}}
        """
    }
    return """
    {"toolName":"bash","cwd":"/tmp/ws","input":{"command":"\(command)"}}
    """
}

private func piSpendStdin(session: String, command: String = "git reset --hard") -> String {
    """
    {"toolName":"bash","cwd":"/tmp/ws","sessionId":"\(session)","input":{"command":"\(command)"},"hostAsk":"spend"}
    """
}

private func askStdin(_ host: HookHost) -> String {
    switch host {
    case .grok:
        return """
        {"hookEventName":"pre_tool_use","cwd":"/tmp/ws","sessionId":"sess-grok","toolName":"run_terminal_command","toolInput":{"command":"git reset --hard"}}
        """
    case .codex:
        return """
        {"hook_event_name":"PreToolUse","cwd":"/tmp/ws","session_id":"sess-codex","tool_name":"Bash","tool_input":{"command":"git reset --hard","workdir":"/tmp/ws"}}
        """
    case .cursor:
        return """
        {"hook_event_name":"beforeShellExecution","cwd":"/tmp/ws","conversation_id":"sess-cursor","command":"git reset --hard"}
        """
    case .antigravity:
        return """
        {"conversationId":"sess-antigravity","toolCall":{"name":"run_command","args":{"CommandLine":"git reset --hard","Cwd":"/tmp/ws"}},"workspacePaths":["/tmp/ws"]}
        """
    case .openclaw:
        return """
        {"toolName":"exec","cwd":"/tmp/ws","sessionId":"sess-oc","params":{"command":"git reset --hard","workdir":"/tmp/ws"},"toolKind":"exec"}
        """
    case .pi:
        return piAskStdin(session: "sess-pi")
    case .opencode:
        return """
        {"tool":"bash","cwd":"/tmp/ws","sessionId":"sess-oc","args":{"command":"git reset --hard"}}
        """
    case .claude:
        return """
        {"hook_event_name":"PreToolUse","cwd":"/tmp/ws","session_id":"sess-claude","tool_name":"Bash","tool_input":{"command":"git reset --hard"}}
        """
    case .hermes:
        return """
        {"toolName":"terminal","cwd":"/tmp/ws","sessionId":"sess-hermes","args":{"command":"git reset --hard"}}
        """
    case .muse:
        return """
        {"hook_event_name":"PreToolUse","cwd":"/tmp/ws","session_id":"sess-muse","tool_name":"bash","tool_input":{"command":"git reset --hard","workdir":"/tmp/ws"}}
        """
    }
}

private func askDenyJSON(_ wire: HookWire) throws -> [String: Any] {
    let json = try #require(
        JSONSerialization.jsonObject(with: Data(wire.stdout.utf8)) as? [String: Any]
    )
    #expect(json["decision"] as? String == "deny")
    #expect(wire.stdout.contains("\"decision\":\"allow\"") == false)
    #expect(wire.stdout.contains("\"decision\":\"ask\"") == false)
    #expect(hasOwnerStep(wire.stdout))
    return json
}
