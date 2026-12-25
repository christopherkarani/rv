import Foundation
import Testing
import RVDomain
import RVPresentation
import RVTheme
@testable import RVCLI

private func robotProbe() -> ThemeProbe {
    ThemeProbe(
        stdinIsTTY: false,
        stdoutIsTTY: false,
        jsonFlag: true,
        robotFlag: true,
        plainFlag: false,
        noColorFlag: false,
        ci: false,
        noColorEnv: false,
        termDumb: false
    )
}

private func trimOneNewline(_ text: String) -> String {
    text.hasSuffix("\n") ? String(text.dropLast()) : text
}

private func denyResult() -> EvaluationResult {
    EvaluationResult(
        outcome: .deny(
            Deny(
                ruleID: RuleID(pack: .coreGit, pattern: "reset-hard"),
                reason: "git reset --hard destroys uncommitted changes"
            ),
            matched: nil
        )
    )
}

private func renderRobot(kind: CLIKind, result: EvaluationResult, command: String) throws -> CLIResult {
    try CommandRun.render(
        kind: kind,
        result: result,
        command: ShellCommand(rawValue: command),
        probe: robotProbe(),
        requested: .robot
    )
}

private func object(from stdout: String) throws -> [String: Any] {
    try #require(JSONSerialization.jsonObject(with: Data(stdout.utf8)) as? [String: Any])
}

@Test func explainRobot_stdoutSchemaIsNotTestSchema() throws {
    let rendered = try renderRobot(
        kind: .explain,
        result: denyResult(),
        command: "git reset --hard"
    )
    let json = try object(from: rendered.stdout)

    #expect(rendered.exitCode == 0)
    #expect(json["schema"] as? String == "rv.explain.v1")
    #expect(json["schema"] as? String != "rv.test.v1")
    #expect(json["decision"] as? String == "deny")
}

@Test func testRobot_stdoutKeepsStableTestSchemaAndBytes() throws {
    let allow = try renderRobot(kind: .test, result: EvaluationResult(outcome: .plain), command: "git status")
    #expect(allow.exitCode == 0)
    // An allow has no harm key.
    #expect(trimOneNewline(allow.stdout) == #"{"decision":"allow","schema":"rv.test.v1"}"#)

    let deny = try renderRobot(kind: .test, result: denyResult(), command: "git reset --hard")
    #expect(deny.exitCode == 1)
    #expect(
        trimOneNewline(deny.stdout)
            == #"{"decision":"deny","harm":"throws away changes you haven't committed","pack_id":"core.git","reason":"git reset --hard destroys uncommitted changes","rule_id":"core.git:reset-hard","schema":"rv.test.v1"}"#
    )
}

@Test func commandRunRobot_encodesPresentationPayloads() throws {
    let result = denyResult()
    let testOut = try renderRobot(kind: .test, result: result, command: "git reset --hard")
    var testPayload = testRobotPayload(from: result)
    testPayload.harm = "throws away changes you haven't committed"
    let testJSON = try RobotDocument.test(testPayload).render()
    #expect(trimOneNewline(testOut.stdout) == testJSON)

    let model = explainViewModel(
        from: result,
        command: ShellCommand(rawValue: "git reset --hard")
    )
    let explainOut = try renderRobot(kind: .explain, result: result, command: "git reset --hard")
    var explainPayload = explainRobotPayload(from: model)
    explainPayload.harm = "throws away changes you haven't committed"
    let explainJSON = try RobotDocument.explain(explainPayload).render()
    #expect(trimOneNewline(explainOut.stdout) == explainJSON)
}
