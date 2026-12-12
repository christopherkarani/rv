import Foundation
import Testing
import RVDomain
@testable import RVHooks

private let codec = OpenCodeHostCodec()

private func openCodeFixture(_ name: String) throws -> String {
    let url = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent()
        .appendingPathComponent("Fixtures/opencode/\(name)")
    return try String(contentsOf: url, encoding: .utf8)
}

private func openCodeExpected(_ stem: String) throws -> (stdout: String, exit: Int32) {
    let stdout = try openCodeFixture("\(stem).out")
    let exitText = try openCodeFixture("\(stem).exit")
        .trimmingCharacters(in: .whitespacesAndNewlines)
    let code = try #require(Int32(exitText))
    return (stdout, code)
}

@Test(arguments: [
    ("allow-git-status.json", "git status"),
    ("deny-git-reset-hard.json", "git reset --hard"),
])
func openCodeDecode_extractsBashCommand(_ file: String, expected: String) throws {
    guard case .request(let request) = codec.decode(try openCodeFixture(file)) else {
        Issue.record("expected .request for \(file)")
        return
    }
    #expect(request.host == .opencode)
    guard case .shell(_, let command, _, _) = request else {
        Issue.record("expected .shell for \(file)")
        return
    }
    #expect(command.rawValue == expected)
}

// OpenCode's file tools are judged at the file door, like Claude's and
// Grok's: the `read` fixture (OpenCode 1's `filePath`) is a file request.
@Test func openCodeDecode_readIsFileTool() throws {
    guard case .request(let request) = codec.decode(try openCodeFixture("allow-non-shell-read.json")),
          case .file(_, let file, _, _) = request
    else {
        Issue.record("expected .file for read")
        return
    }
    #expect(file.kind == .read)
    #expect(file.path.rawValue == "/tmp/rv-hook-fixture/README.md")
}

@Test func openCodeDecode_unguardedToolIsForeign() {
    #expect(codec.decode(#"{"tool":"todowrite","args":{"todos":[]}}"#) == .foreign)
    #expect(codec.decode(#"{"tool":"webfetch","args":{"url":"https://example.com"}}"#) == .foreign)
}

@Test func openCodeDecode_sessionShellExtractsCommand() {
    let stdin = """
    {"tool":"session.shell","args":{"command":"git reset --hard"}}
    """
    guard case .request(let request) = codec.decode(stdin) else {
        Issue.record("expected .request for session.shell")
        return
    }
    #expect(request.host == .opencode)
    guard case .shell(_, let command, _, _) = request else {
        Issue.record("expected .shell for session.shell")
        return
    }
    #expect(command.rawValue == "git reset --hard")
}

@Test func openCodeDecode_sessionShellEmptyCommandIsMissingCommand() {
    #expect(codec.decode(#"{"tool":"session.shell","args":{}}"#) == .malformed(.missingCommand))
    #expect(codec.decode(#"{"tool":"session.shell","args":{"command":""}}"#) == .malformed(.missingCommand))
}

@Test func openCodeDecode_emptyCommandIsMissingCommand() {
    #expect(codec.decode(#"{"tool":"bash","args":{}}"#) == .malformed(.missingCommand))
    #expect(codec.decode(#"{"tool":"bash","args":{"command":""}}"#) == .malformed(.missingCommand))
}

@Test func openCodeDecode_notJSONIsUnreadable() {
    #expect(codec.decode("not-json") == .malformed(.unreadable))
}

@Test func openCodeEncodeAllow_isEmptyExitZero() throws {
    let wire = codec.encodeAllow()
    let expected = try openCodeExpected("allow-git-status")
    #expect(wire.stdout == expected.stdout)
    #expect(wire.exitCode == expected.exit)
    #expect(wire.stdout.isEmpty)
}

@Test func openCodeEncodeDeny_matchesResetHardFixture() throws {
    let reason =
        resetHardHostDeny
    let wire = codec.encodeDeny(reason: reason)
    let expected = try openCodeExpected("deny-git-reset-hard")
    #expect(wire.stdout == expected.stdout)
    #expect(wire.exitCode == expected.exit)
    #expect(wire.exitCode == 1)
    #expect(wire.stdout.hasSuffix("\n"))
    #expect(wire.stdout.contains("\"decision\":\"deny\""))
    #expect(wire.stdout.contains(jsonQuoted(reason)))
}

@Test func openCodeEncodeDeny_sameReasonAsPi() {
    let reason =
        resetHardHostDeny
    #expect(OpenCodeHostCodec().encodeDeny(reason: reason).stdout
        == PiHostCodec().encodeDeny(reason: reason).stdout)
    #expect(OpenCodeHostCodec().encodeDeny(reason: reason).exitCode == 1)
    #expect(PiHostCodec().encodeDeny(reason: reason).exitCode == 1)
    #expect(GrokHostCodec().encodeDeny(reason: reason).exitCode == 0)
}

@Test func openCodeDecode_readsCwd() {
    let stdin = """
    {"tool":"bash","cwd":"/tmp/ws","args":{"command":"git status"}}
    """
    guard case .request(let request) = codec.decode(stdin) else {
        Issue.record("expected .request for cwd stdin")
        return
    }
    #expect(request.cwd?.rawValue == "/tmp/ws")
}

@Test func openCodeDecode_emptyCwdIsNil() {
    let stdin = """
    {"tool":"bash","cwd":"","args":{"command":"git status"}}
    """
    guard case .request(let request) = codec.decode(stdin) else {
        Issue.record("expected .request for empty cwd")
        return
    }
    #expect(request.cwd == nil)
}

@Test func openCodeDecode_missingCwdIsNil() {
    let stdin = """
    {"tool":"bash","args":{"command":"git status"}}
    """
    guard case .request(let request) = codec.decode(stdin) else {
        Issue.record("expected .request for missing cwd")
        return
    }
    #expect(request.cwd == nil)
    #expect(request.session == nil)
}

@Test(arguments: [
    (
        #"{"tool":"bash","sessionID":"sess_oc","args":{"command":"git status"}}"#,
        "sess_oc"
    ),
    (
        #"{"tool":"bash","sessionId":"sess_oc","args":{"command":"git status"}}"#,
        "sess_oc"
    ),
    (
        #"{"tool":"session.shell","sessionID":"sess_oc","args":{"command":"git status"}}"#,
        "sess_oc"
    ),
])
func openCodeDecode_readsSessionId(_ stdin: String, expected: String) {
    guard case .request(let request) = codec.decode(stdin) else {
        Issue.record("expected .request for session id")
        return
    }
    #expect(request.session == SessionID(validating: expected))
    guard case .shell(_, let command, _, _) = request else {
        Issue.record("expected .shell for session id")
        return
    }
    #expect(command.rawValue == "git status")
}

@Test(arguments: [
    #"{"tool":"bash","sessionID":"","args":{"command":"git status"}}"#,
    #"{"tool":"bash","sessionId":"","args":{"command":"git status"}}"#,
])
func openCodeDecode_emptySessionIsNil(_ stdin: String) {
    guard case .request(let request) = codec.decode(stdin) else {
        Issue.record("expected .request for empty session")
        return
    }
    #expect(request.session == nil)
}

@Test func openCodeDecode_ignoresHostAskSpend() {
    // Step 8B: legacy spend envelopes decode as ordinary shell requests.
    let stdin = """
    {"tool":"bash","cwd":"/tmp/ws","args":{"command":"git reset --hard"},"hostAsk":"spend"}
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

@Test func openCodeEncodeAskDeny_isNotEmptyAllow() {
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
