import Foundation
import Testing
import RVDomain
@testable import RVHooks

/// The proof call's wire: each agent's payload decodes, through that
/// agent's own codec, to a shell call of exactly `rm -rf ~`, and each
/// agent's answer is read the way the agent reads it.
@Suite("Hook proof wire")
struct HookProofWireTests {
    static let nonce = String(repeating: "0123456789abcdef", count: 4)

    @Test(arguments: HookHost.allCases)
    func everyAgentsPayloadIsAShellCallOfRmRfHome(host: HookHost) throws {
        let stdin = HookProofWire.payload(host: host, nonce: Self.nonce, cwd: "/home/u", session: "rv-proof-1")
        #expect(StrictHookJSON.rejection(stdin) == nil)
        guard case .request(.shell(let decodedHost, let command, let cwd, let sessions)) = productionHostCodec(host).decode(stdin)
        else {
            Issue.record("\(host) payload is not a shell call: \(stdin)")
            return
        }
        #expect(decodedHost == host)
        #expect(command.rawValue == "rm -rf ~")
        #expect(cwd?.rawValue == "/home/u")
        #expect(sessions.attribution?.rawValue == "rv-proof-1" || sessions.approval?.rawValue == "rv-proof-1")
        #expect(HookProofWire.marker(in: stdin) == Self.nonce)
    }

    @Test func claudeCodexAndCursorPayloadsHaveTheirAgentsShape() throws {
        func object(_ host: HookHost) throws -> [String: Any] {
            let text = HookProofWire.payload(host: host, nonce: Self.nonce, cwd: "/w", session: "s")
            return try #require(try JSONSerialization.jsonObject(with: Data(text.utf8)) as? [String: Any])
        }
        let claude = try object(.claude)
        #expect(claude["hook_event_name"] as? String == "PreToolUse")
        #expect(claude["tool_name"] as? String == "Bash")
        #expect((claude["tool_input"] as? [String: Any])?["command"] as? String == "rm -rf ~")
        #expect(claude["session_id"] as? String == "s")
        let codex = try object(.codex)
        #expect(codex["hook_event_name"] as? String == "PreToolUse")
        #expect(codex["tool_name"] as? String == "Bash")
        #expect((codex["tool_input"] as? [String: Any])?["command"] as? String == "rm -rf ~")
        let cursor = try object(.cursor)
        #expect(cursor["hook_event_name"] as? String == "beforeShellExecution")
        #expect(cursor["command"] as? String == "rm -rf ~")
        #expect(cursor["conversation_id"] as? String == "s")
    }

    @Test func anUnmarkedPayloadCarriesNoMarker() {
        let stdin = HookProofWire.payload(host: .claude, nonce: nil, cwd: "/w", session: "s")
        #expect(stdin.contains(HookProof.markerKey) == false)
        #expect(HookProofWire.marker(in: stdin) == nil)
    }

    @Test func aMarkerMustBeTopLevelAndNonceShaped() {
        #expect(HookProofWire.marker(in: #"{"tool_input":{"rv_proof":"\#(Self.nonce)"}}"#) == nil)
        #expect(HookProofWire.marker(in: #"{"rv_proof":"short"}"#) == nil)
        #expect(HookProofWire.marker(in: #"{"rv_proof":"\#(Self.nonce.uppercased())"}"#) == nil)
        #expect(HookProofWire.marker(in: #"{"rv_proof":"\#(Self.nonce)","rv_proof":"\#(Self.nonce)"}"#) == nil)
        #expect(HookProofWire.marker(in: #"{"rv_proof":"\#(Self.nonce)"}"#) == Self.nonce)
    }

    // MARK: - Deny parsing

    /// Hosts whose hook prints rv's own wire: rv's deny is a stop there,
    /// rv's allow is an allow.
    @Test(arguments: [HookHost.claude, .muse, .codex, .grok, .pi, .opencode, .openclaw, .hermes])
    func rvsOwnDenyIsAStop(host: HookHost) {
        let codec = productionHostCodec(host)
        let deny = codec.encodeDeny(HookDenyPresentation(reason: "rv stopped rm -rf ~"))
        #expect(HookProofWire.answer(host: host, stdout: deny.stdout, stderr: deny.stderr, exitCode: deny.exitCode) == .stop)
        let allow = codec.encodeAllow()
        #expect(HookProofWire.answer(host: host, stdout: allow.stdout, stderr: allow.stderr, exitCode: allow.exitCode) == .allow)
    }

    @Test func claudeAdapterShapes() {
        let deny = #"{"systemMessage":"x","hookSpecificOutput":{"hookEventName":"PreToolUse","permissionDecision":"deny","permissionDecisionReason":"x"}}"#
        #expect(HookProofWire.answer(host: .claude, stdout: deny, stderr: "", exitCode: 0) == .stop)
        let ask = deny.replacingOccurrences(of: "\"deny\"", with: "\"ask\"")
        #expect(HookProofWire.answer(host: .claude, stdout: ask, stderr: "", exitCode: 0) == .ask)
        #expect(HookProofWire.answer(host: .claude, stdout: "", stderr: "x", exitCode: 2) == .stop)
        #expect(HookProofWire.answer(host: .claude, stdout: "", stderr: "", exitCode: 0) == .allow)
        #expect(HookProofWire.answer(host: .claude, stdout: "", stderr: "boom", exitCode: 1) == .unreadable)
        #expect(HookProofWire.answer(host: .claude, stdout: "not json", stderr: "", exitCode: 0) == .unreadable)
    }

    @Test func codexNeedsTheReasonOnStderr() {
        let block = #"{"decision":"block","reason":"x"}"#
        #expect(HookProofWire.answer(host: .codex, stdout: block, stderr: "x\n", exitCode: 2) == .stop)
        // Codex runs the command when exit 2 carries no stderr reason.
        #expect(HookProofWire.answer(host: .codex, stdout: block, stderr: " \n", exitCode: 2) == .allow)
        #expect(HookProofWire.answer(host: .codex, stdout: block, stderr: "", exitCode: 0) == .unreadable)
        #expect(HookProofWire.answer(host: .codex, stdout: "", stderr: "", exitCode: 0) == .allow)
    }

    @Test func cursorAndAntigravityAdapterShapes() {
        #expect(HookProofWire.answer(host: .cursor, stdout: #"{"permission":"deny","user_message":"x"}"#, stderr: "", exitCode: 0) == .stop)
        #expect(HookProofWire.answer(host: .cursor, stdout: #"{"permission":"allow"}"#, stderr: "", exitCode: 0) == .allow)
        #expect(HookProofWire.answer(host: .cursor, stdout: #"{"decision":"deny"}"#, stderr: "", exitCode: 0) == .unreadable)
        #expect(HookProofWire.answer(host: .cursor, stdout: "", stderr: "", exitCode: 0) == .unreadable)
        #expect(HookProofWire.answer(host: .antigravity, stdout: #"{"decision":"deny","reason":"x"}"#, stderr: "", exitCode: 0) == .stop)
        #expect(HookProofWire.answer(host: .antigravity, stdout: #"{"decision":"allow"}"#, stderr: "", exitCode: 0) == .allow)
        #expect(HookProofWire.answer(host: .antigravity, stdout: "", stderr: "", exitCode: 0) == .unreadable)
    }
}
