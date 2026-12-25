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

@Test func openCodeDecode_emptyCommandIsMissingCommand() {
    #expect(codec.decode(#"{"tool":"bash","args":{}}"#) == .malformed(.missingCommand))
    #expect(codec.decode(#"{"tool":"bash","args":{"command":""}}"#) == .malformed(.missingCommand))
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
