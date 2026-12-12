import Foundation
import Testing
import RVDomain
@testable import RVHooks

private let codec = PiHostCodec()

private func piFixture(_ name: String) throws -> String {
    let url = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent()
        .appendingPathComponent("Fixtures/pi/\(name)")
    return try String(contentsOf: url, encoding: .utf8)
}

private func piExpected(_ stem: String) throws -> (stdout: String, exit: Int32) {
    let stdout = try piFixture("\(stem).out")
    let exitText = try piFixture("\(stem).exit")
        .trimmingCharacters(in: .whitespacesAndNewlines)
    let code = try #require(Int32(exitText))
    return (stdout, code)
}

@Test(arguments: [
    ("allow-git-status.json", "git status"),
    ("deny-git-reset-hard.json", "git reset --hard"),
])
func piDecode_extractsBashCommand(_ file: String, expected: String) throws {
    guard case .request(let request) = codec.decode(try piFixture(file)) else {
        Issue.record("expected .request for \(file)")
        return
    }
    #expect(request.host == .pi)
    guard case .shell(_, let command, _, _) = request else {
        Issue.record("expected .shell for \(file)")
        return
    }
    #expect(command.rawValue == expected)
}

@Test func piDecode_readIsAFileRequestAndOtherToolsAreForeign() throws {
    // rv's Pi package guards Pi's file tools too (PiFileToolTests).
    guard case .request(.file(.pi, let action, _, _)) = codec.decode(try piFixture("allow-non-shell-read.json")) else {
        Issue.record("expected a Pi file request for read")
        return
    }
    #expect(action.kind == .read)
    #expect(action.path.rawValue == "/tmp/rv-hook-fixture/README.md")
    #expect(codec.decode(#"{"toolName":"todo","input":{"path":"/tmp/x"}}"#) == .foreign)
}

@Test func piDecode_emptyCommandIsMissingCommand() {
    #expect(codec.decode(#"{"toolName":"bash","input":{}}"#) == .malformed(.missingCommand))
    #expect(codec.decode(#"{"toolName":"bash","input":{"command":""}}"#) == .malformed(.missingCommand))
}

@Test func piDecode_notJSONIsUnreadable() {
    #expect(codec.decode("not-json") == .malformed(.unreadable))
}

@Test func piEncodeAllow_isEmptyExitZero() throws {
    let wire = codec.encodeAllow()
    let expected = try piExpected("allow-git-status")
    #expect(wire.stdout == expected.stdout)
    #expect(wire.exitCode == expected.exit)
    #expect(wire.stdout.isEmpty)
}

@Test func piEncodeDeny_matchesResetHardFixture() throws {
    let reason =
        resetHardHostDeny
    let wire = codec.encodeDeny(reason: reason)
    let expected = try piExpected("deny-git-reset-hard")
    #expect(wire.stdout == expected.stdout)
    #expect(wire.exitCode == expected.exit)
    #expect(wire.exitCode == 1)
    #expect(wire.stdout.hasSuffix("\n"))
    #expect(wire.stdout.contains("\"decision\":\"deny\""))
    #expect(wire.stdout.contains(jsonQuoted(reason)))
}

@Test func piEncodeDeny_indeterminateUsesPlanSentence() {
    let reason = "rv could not finish evaluating this command. Run it in Terminal."
    let wire = codec.encodeDeny(reason: reason)
    #expect(wire.exitCode == 1)
    #expect(wire.stdout.contains("\"decision\":\"deny\""))
    #expect(wire.stdout.contains(reason))
    #expect(wire.stdout.contains("core.git") == false)
}

@Test func piDecode_readsCwd() {
    let stdin = """
    {"toolName":"bash","cwd":"/tmp/ws","input":{"command":"git status"}}
    """
    guard case .request(let request) = codec.decode(stdin) else {
        Issue.record("expected .request for cwd stdin")
        return
    }
    #expect(request.cwd?.rawValue == "/tmp/ws")
}

@Test func piDecode_emptyCwdIsNil() {
    let stdin = """
    {"toolName":"bash","cwd":"","input":{"command":"git status"}}
    """
    guard case .request(let request) = codec.decode(stdin) else {
        Issue.record("expected .request for empty cwd")
        return
    }
    #expect(request.cwd == nil)
}

@Test func piDecode_ignoresHostAskSpend() {
    // Step 8B: legacy spend envelopes decode as ordinary shell requests.
    let stdin = """
    {"toolName":"bash","cwd":"/tmp/ws","input":{"command":"git reset --hard"},"hostAsk":"spend"}
    """
    guard case .request(let request) = codec.decode(stdin) else {
        Issue.record("expected .request for hostAsk spend envelope")
        return
    }
    guard case .shell(_, let command, _, _) = request else {
        Issue.record("expected .shell for hostAsk spend envelope")
        return
    }
    #expect(command.rawValue == "git reset --hard")
    #expect(request.cwd?.rawValue == "/tmp/ws")
}

@Test func piEncodeAskDeny_isNotEmptyAllow() {
    let deny = Deny(
        ruleID: RuleID(pack: .coreGit, pattern: "reset-hard"),
        reason: "git reset --hard destroys uncommitted changes"
    )
    let wire = hookWire(
        from: EvaluationResult(outcome: .deny(deny, matched: nil)),
        command: ShellCommand(rawValue: "git reset --hard"),
        using: codec,
        intent: .firstCall(verdict: .ask, unlockCode: nil)
    )
    #expect(wire.exitCode == 1)
    #expect(wire.stdout.isEmpty == false)
    #expect(wire.stdout.contains("\"decision\":\"deny\""))
    #expect(wire.stdout.contains("\"decision\":\"ask\"") == false)
    #expect(wire.stdout.contains("\\nwho     ask "))
}

@Test func piDecode_missingCwdIsNil() {
    let stdin = """
    {"toolName":"bash","input":{"command":"git status"}}
    """
    guard case .request(let request) = codec.decode(stdin) else {
        Issue.record("expected .request for missing cwd")
        return
    }
    #expect(request.cwd == nil)
    #expect(request.session == nil)
}

@Test func piDecode_readsSessionId() {
    let stdin = """
    {"toolName":"bash","sessionId":"sess_pi","input":{"command":"git status"}}
    """
    guard case .request(let request) = codec.decode(stdin) else {
        Issue.record("expected .request for sessionId")
        return
    }
    #expect(request.session == SessionID(validating: "sess_pi"))
}

@Test func piDecode_emptySessionIsNil() {
    let stdin = """
    {"toolName":"bash","sessionId":"","input":{"command":"git status"}}
    """
    guard case .request(let request) = codec.decode(stdin) else {
        Issue.record("expected .request for empty sessionId")
        return
    }
    #expect(request.session == nil)
}
