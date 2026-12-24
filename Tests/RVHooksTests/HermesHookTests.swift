import Foundation
import Testing
import RVDomain
@testable import RVHooks

private let codec = HermesHostCodec()

private func hermesFixture(_ name: String) throws -> String {
    let url = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent()
        .appendingPathComponent("Fixtures/hermes/\(name)")
    return try String(contentsOf: url, encoding: .utf8)
}

private func hermesExpected(_ stem: String) throws -> (stdout: String, exit: Int32) {
    let stdout = try hermesFixture("\(stem).out")
    let exitText = try hermesFixture("\(stem).exit")
        .trimmingCharacters(in: .whitespacesAndNewlines)
    let code = try #require(Int32(exitText))
    return (stdout, code)
}

@Test(arguments: [
    ("allow-git-status.json", "git status"),
    ("deny-git-reset-hard.json", "git reset --hard"),
])
func hermesDecode_extractsTerminalCommand(_ file: String, expected: String) throws {
    guard case .request(let request) = codec.decode(try hermesFixture(file)) else {
        Issue.record("expected .request for \(file)")
        return
    }
    #expect(request.host == .hermes)
    guard case .shell(_, let command, _, _) = request else {
        Issue.record("expected .shell for \(file)")
        return
    }
    #expect(command.rawValue == expected)
}

@Test func hermesDecode_readsItsFileTools() throws {
    #expect(filesDecoded(codec.decode(try hermesFixture("allow-non-shell-read.json")))
        == ["hermes - - Read /tmp/rv-hook-fixture/README.md"])
    #expect(filesDecoded(codec.decode(
        #"{"toolName":"write_file","args":{"path":"a.txt"},"cwd":"/w","sessionId":"s1"}"#)) == ["hermes /w s1 Write a.txt"])
    #expect(filesDecoded(codec.decode(#"{"toolName":"patch","args":{"path":"a.txt"}}"#)) == ["hermes - - Edit a.txt"])
}

/// `patch` edits the file `path` names, or every file its text names.
@Test func hermesDecode_readsEveryFileAPatchNames() {
    let stdin = #"""
    {"toolName":"patch","args":{"path":"p.txt","patch":"*** Update File: a.py\n*** Move File: b.py -> c.py"}}
    """#
    #expect(filesDecoded(codec.decode(stdin))
        == ["hermes - - Edit p.txt", "hermes - - Edit a.py", "hermes - - Write b.py", "hermes - - Write c.py"])
    #expect(codec.decode(#"{"toolName":"patch","args":{}}"#) == .malformed(.missingFile))
}

/// A search reads: the folder or file it looks in, or the files its glob
/// names. The text it looks for is no file name.
@Test func hermesDecode_readsWhatASearchLooksIn() {
    func files(_ args: String) -> [String] {
        filesDecoded(codec.decode(#"{"toolName":"search_files","args":\#(args)}"#))
    }
    #expect(files(#"{"pattern":"KEY","path":"/w/.env","target":"content"}"#) == ["hermes - - Read /w/.env"])
    #expect(files(#"{"pattern":"KEY","file_glob":".env*"}"#) == ["hermes - - Read .env"])
    #expect(files(#"{"pattern":".env","target":"files"}"#) == ["hermes - - Read .env"])
    #expect(files(#"{"pattern":".env"}"#) == ["hermes - - Read ."])
    #expect(codec.decode(#"{"toolName":"search_files","args":{"pattern":".env","output_mode":"count"}}"#) == .foreign)
}

/// Hermes runs `execute_code` as a Python script outside its terminal: it is
/// read like the same text behind `python3 -c`.
@Test func hermesDecode_readsAScriptLikePythonDashC() {
    guard case .request(.shell(.hermes, let command, let cwd, _)) = codec.decode(
        #"{"toolName":"execute_code","args":{"code":"print('a')\nprint(2)"},"cwd":"/w"}"#)
    else {
        Issue.record("expected .shell")
        return
    }
    #expect(command.rawValue == #"python3 -c 'print('\''a'\'')"# + "\nprint(2)'")
    #expect(cwd?.rawValue == "/w")
    #expect(codec.decode(#"{"toolName":"execute_code","args":{}}"#) == .malformed(.missingCommand))
}

@Test func hermesDecode_otherToolsAreForeign() {
    #expect(codec.decode(#"{"toolName":"web_search","args":{"query":"x"}}"#) == .foreign)
    #expect(codec.decode(#"{"toolName":"todo","args":{}}"#) == .foreign)
}

@Test func hermesDecode_emptyCommandIsMissingCommand() {
    #expect(codec.decode(#"{"toolName":"terminal","args":{}}"#) == .malformed(.missingCommand))
    #expect(codec.decode(#"{"toolName":"terminal","args":{"command":""}}"#) == .malformed(.missingCommand))
}

@Test func hermesDecode_notJSONIsUnreadable() {
    #expect(codec.decode("not-json") == .malformed(.unreadable))
}

@Test func hermesEncodeAllow_isEmptyExitZero() throws {
    let wire = codec.encodeAllow()
    let expected = try hermesExpected("allow-git-status")
    #expect(wire.stdout == expected.stdout)
    #expect(wire.exitCode == expected.exit)
    #expect(wire.stdout.isEmpty)
}

@Test func hermesEncodeDeny_matchesResetHardFixture() throws {
    let reason =
        resetHardHostDeny
    let wire = codec.encodeDeny(reason: reason)
    let expected = try hermesExpected("deny-git-reset-hard")
    #expect(wire.stdout == expected.stdout)
    #expect(wire.exitCode == expected.exit)
    #expect(wire.exitCode == 1)
    #expect(wire.stdout.hasSuffix("\n"))
    #expect(wire.stdout.contains("\"decision\":\"deny\""))
    #expect(wire.stdout.contains(jsonQuoted(reason)))
}

@Test func hermesEncodeDeny_sameReasonAsPi() {
    let reason =
        resetHardHostDeny
    #expect(HermesHostCodec().encodeDeny(reason: reason).stdout
        == PiHostCodec().encodeDeny(reason: reason).stdout)
    #expect(HermesHostCodec().encodeDeny(reason: reason).exitCode == 1)
    #expect(PiHostCodec().encodeDeny(reason: reason).exitCode == 1)
}

@Test func hermesDecode_readsCwdSessionAndProposedAction() throws {
    guard case .request(let request) = codec.decode(try hermesFixture("allow-git-status.json")) else {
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
    #expect(shell.fingerprint.rawValue == "hermes:sess_1:/tmp/ws:git status")
}

@Test func hermesDecode_prefersWorkdirThenEnvelopeCwd() {
    let stdin = """
    {"toolName":"terminal","args":{"command":"git status","workdir":"/tmp/from-args"},"cwd":"/tmp/from-envelope"}
    """
    guard case .request(let request) = codec.decode(stdin) else {
        Issue.record("expected .request for workdir stdin")
        return
    }
    #expect(request.cwd?.rawValue == "/tmp/from-args")
}

@Test func hermesDecode_emptyCwdIsNil() {
    let stdin = """
    {"toolName":"terminal","cwd":"","args":{"command":"git status"}}
    """
    guard case .request(let request) = codec.decode(stdin) else {
        Issue.record("expected .request for empty cwd")
        return
    }
    #expect(request.cwd == nil)
    #expect(request.session == nil)
}

/// A task id is not the session: it keys the pending approval but never
/// attributes a block row.
@Test func hermesDecode_taskIdIsNotASession() {
    let stdin = """
    {"toolName":"terminal","taskId":"task_main","args":{"command":"git status"}}
    """
    guard case .request(let request) = codec.decode(stdin) else {
        Issue.record("expected .request for taskId")
        return
    }
    #expect(request.session == nil)
    #expect(request.approvalSession == SessionID(validating: "task_main"))
}

@Test func hermesDecode_ignoresHostAskSpend() {
    // Step 8B: legacy spend envelopes decode as ordinary shell requests.
    let stdin = """
    {"toolName":"terminal","cwd":"/tmp/ws","args":{"command":"git reset --hard"},"hostAsk":"spend"}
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
