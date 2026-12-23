import Foundation
import Testing
import RVDomain
@testable import RVHooks

private let codec = OpenClawHostCodec()

private func openClawFixture(_ name: String) throws -> String {
    let url = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent()
        .appendingPathComponent("Fixtures/openclaw/\(name)")
    return try String(contentsOf: url, encoding: .utf8)
}

private func openClawExpected(_ stem: String) throws -> (stdout: String, exit: Int32) {
    let stdout = try openClawFixture("\(stem).out")
    let exitText = try openClawFixture("\(stem).exit")
        .trimmingCharacters(in: .whitespacesAndNewlines)
    let code = try #require(Int32(exitText))
    return (stdout, code)
}

@Test(arguments: [
    ("allow-git-status.json", "git status"),
    ("deny-git-reset-hard.json", "git reset --hard"),
])
func openClawDecode_extractsExecCommand(_ file: String, expected: String) throws {
    guard case .request(let request) = codec.decode(try openClawFixture(file)) else {
        Issue.record("expected .request for \(file)")
        return
    }
    #expect(request.host == .openclaw)
    guard case .shell(_, let command, _, _) = request else {
        Issue.record("expected .shell for \(file)")
        return
    }
    #expect(command.rawValue == expected)
}

@Test func openClawDecode_readsItsFileTools() throws {
    #expect(filesDecoded(codec.decode(try openClawFixture("allow-non-shell-read.json")))
        == ["openclaw - - Read /tmp/rv-hook-fixture/README.md"])
    #expect(filesDecoded(codec.decode(
        #"{"toolName":"write","params":{"path":"a.txt"},"cwd":"/w","sessionId":"s1"}"#)) == ["openclaw /w s1 Write a.txt"])
    #expect(filesDecoded(codec.decode(#"{"toolName":"edit","params":{"file_path":"a.txt"}}"#)) == ["openclaw - - Edit a.txt"])
    #expect(filesDecoded(codec.decode(
        #"{"toolName":"apply_patch","params":{"input":"*** Update File: a\n*** Move to: b"}}"#))
        == ["openclaw - - Edit a", "openclaw - - Write b"])
    for tool in ["read", "write", "edit", "apply_patch"] {
        #expect(codec.decode(#"{"toolName":"\#(tool)","params":{}}"#) == .malformed(.missingFile), "\(tool)")
    }
}

/// The environment a call sets is part of the command: rv judges it there.
@Test(arguments: [
    (#""env":{}"#, "claude -p x"),
    (#""env":{"CLAUDE_CODE_SIMPLE":"1","A":"it's"}"#, #"export A='it'\''s' CLAUDE_CODE_SIMPLE=1; claude -p x"#),
])
func openClawDecode_readsTheEnvironmentOfACall(env: String, expected: String) {
    guard case .request(.shell(_, let command, _, _)) = codec.decode(
        #"{"toolName":"exec","params":{"command":"claude -p x",\#(env)}}"#)
    else {
        Issue.record("expected .shell for \(env)")
        return
    }
    #expect(command.rawValue == expected)
}

@Test func openClawDecode_anEnvironmentItCantReadIsRefused() {
    #expect(codec.decode(#"{"toolName":"exec","params":{"command":"ls","env":{"A":1}}}"#) == .malformed(.unreadable))
    #expect(codec.decode(#"{"toolName":"exec","params":{"env":{"A":"1"}}}"#) == .malformed(.missingCommand))
}

/// OpenClaw cleans a name up before it opens it; the name as written and the
/// name it opens are both judged.
@Test(arguments: [
    ("@.env", ["@.env", ".env"]),
    (".env</arg_value>>", [".env</arg_value>>", ".env"]),
    ("file:///w/%2Eenv", ["file:///w/%2Eenv", "/w/.env"]),
    ("file://localhost/w/.env", ["file://localhost/w/.env", "/w/.env"]),
    ("src/a@b.txt", ["src/a@b.txt"]),
])
func openClawDecode_readsTheNameItOpens(path: String, expected: [String]) {
    let stdin = #"{"toolName":"read","params":{"path":"\#(path)"}}"#
    #expect(filesDecoded(codec.decode(stdin)) == expected.map { "openclaw - - Read \($0)" })
}

@Test func openClawDecode_otherToolsAreForeign() {
    #expect(codec.decode(#"{"toolName":"web_fetch","params":{"url":"https://example.com"}}"#) == .foreign)
}

@Test func openClawDecode_codeModeExecIsForeign() {
    let stdin = """
    {"toolName":"exec","toolKind":"code_mode_exec","params":{"command":"console.log(1)"}}
    """
    #expect(codec.decode(stdin) == .foreign)
}

@Test func openClawDecode_emptyCommandIsMissingCommand() {
    #expect(codec.decode(#"{"toolName":"exec","params":{}}"#) == .malformed(.missingCommand))
    #expect(codec.decode(#"{"toolName":"exec","params":{"command":""}}"#) == .malformed(.missingCommand))
}

@Test func openClawDecode_notJSONIsUnreadable() {
    #expect(codec.decode("not-json") == .malformed(.unreadable))
}

@Test func openClawEncodeAllow_isEmptyExitZero() throws {
    let wire = codec.encodeAllow()
    let expected = try openClawExpected("allow-git-status")
    #expect(wire.stdout == expected.stdout)
    #expect(wire.exitCode == expected.exit)
    #expect(wire.stdout.isEmpty)
}

@Test func openClawEncodeDeny_matchesResetHardFixture() throws {
    let reason =
        resetHardHostDeny
    let wire = codec.encodeDeny(reason: reason)
    let expected = try openClawExpected("deny-git-reset-hard")
    #expect(wire.stdout == expected.stdout)
    #expect(wire.exitCode == expected.exit)
    #expect(wire.exitCode == 1)
    #expect(wire.stdout.hasSuffix("\n"))
    #expect(wire.stdout.contains("\"decision\":\"deny\""))
    #expect(wire.stdout.contains(jsonQuoted(reason)))
}

@Test func openClawEncodeDeny_sameReasonAsPi() {
    let reason =
        resetHardHostDeny
    #expect(OpenClawHostCodec().encodeDeny(reason: reason).stdout
        == PiHostCodec().encodeDeny(reason: reason).stdout)
    #expect(OpenClawHostCodec().encodeDeny(reason: reason).exitCode == 1)
    #expect(PiHostCodec().encodeDeny(reason: reason).exitCode == 1)
}

@Test func openClawDecode_readsCwdSessionAndProposedAction() throws {
    guard case .request(let request) = codec.decode(try openClawFixture("allow-git-status.json")) else {
        Issue.record("expected .request for cwd stdin")
        return
    }
    #expect(request.cwd?.rawValue == "/tmp/ws")
    #expect(request.session == SessionID(validating: "sess_1"))
    let action = codec.proposedAction(from: request)
    guard case .shell(let shell) = action else {
        Issue.record("expected ProposedAction.shell")
        return
    }
    #expect(shell.supportingCommand?.rawValue == "git status")
    #expect(shell.scope.workingDirectory?.rawValue == "/tmp/ws")
    #expect(shell.fingerprint.rawValue == "openclaw:sess_1:/tmp/ws:git status")
}

@Test func openClawDecode_prefersWorkdirThenEnvelopeCwd() {
    let stdin = """
    {"toolName":"exec","params":{"command":"git status","workdir":"/tmp/from-params"},"cwd":"/tmp/from-envelope"}
    """
    guard case .request(let request) = codec.decode(stdin) else {
        Issue.record("expected .request for workdir stdin")
        return
    }
    #expect(request.cwd?.rawValue == "/tmp/from-params")
}

@Test func openClawDecode_emptyCwdIsNil() {
    let stdin = """
    {"toolName":"exec","cwd":"","params":{"command":"git status"}}
    """
    guard case .request(let request) = codec.decode(stdin) else {
        Issue.record("expected .request for empty cwd")
        return
    }
    #expect(request.cwd == nil)
    #expect(request.session == nil)
}

@Test func openClawDecode_sessionKeyWhenSessionIdMissing() {
    let stdin = """
    {"toolName":"exec","sessionKey":"agent:main","params":{"command":"git status"}}
    """
    guard case .request(let request) = codec.decode(stdin) else {
        Issue.record("expected .request for sessionKey")
        return
    }
    #expect(request.session == SessionID(validating: "agent:main"))
}

@Test func openClawDecode_ignoresHostAskSpend() {
    // Step 8B: legacy spend envelopes decode as ordinary shell requests.
    let stdin = """
    {"toolName":"exec","cwd":"/tmp/ws","params":{"command":"git reset --hard"},"hostAsk":"spend"}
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

@Test func openClawEncodeAskDeny_sameAsHermes() {
    let deny = Deny(
        ruleID: RuleID(pack: .coreGit, pattern: "reset-hard"),
        reason: "git reset --hard destroys uncommitted changes"
    )
    let result = EvaluationResult(outcome: .deny(deny, matched: nil))
    let command = ShellCommand(rawValue: "git reset --hard")
    let openclaw = hookWire(
        from: result,
        command: command,
        using: OpenClawHostCodec(),
        intent: .firstCall(verdict: .ask, unlockCode: nil)
    )
    let hermes = hookWire(
        from: result,
        command: command,
        using: HermesHostCodec(),
        intent: .firstCall(verdict: .ask, unlockCode: nil)
    )
    #expect(openclaw.stdout == hermes.stdout)
    #expect(openclaw.exitCode == 1)
    #expect(openclaw.stdout.contains("\"decision\":\"deny\""))
    #expect(openclaw.stdout.contains("\"decision\":\"ask\"") == false)
    #expect(hasOwnerStep(openclaw.stdout))
}
