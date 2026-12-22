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

@Test func testExplainRobot_keepsTestSchemaNotExplainSchema() throws {
    let deny = try renderRobot(
        kind: .testExplain,
        result: denyResult(),
        command: "git reset --hard"
    )
    let json = try object(from: deny.stdout)

    #expect(deny.exitCode == 1)
    #expect(json["schema"] as? String == "rv.test.v1")
    #expect(json["schema"] as? String != "rv.explain.v1")
    #expect(json["decision"] as? String == "deny")
    #expect(json["explanation"] == nil)
    #expect(json["next_action"] == nil)
    // The stop card's plain words (the one look): never a pack's raw text.
    #expect(json["harm"] as? String == "throws away changes you haven't committed")
    #expect(
        trimOneNewline(deny.stdout)
            == #"{"decision":"deny","harm":"throws away changes you haven't committed","pack_id":"core.git","reason":"git reset --hard destroys uncommitted changes","rule_id":"core.git:reset-hard","schema":"rv.test.v1"}"#
    )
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

@Test func render_encodesDoctorAndPacksFieldSets() throws {
    let doctor = DoctorViewModel(
        service: DoctorServiceView(
            state: .down,
            protocolName: "rv.ipc.v1",
            serviceSemver: nil,
            label: "dev.rv.evaluate",
            fallback: .unavailable,
            launchAgent: .missing,
            warning: "service reported an error"
        ),
        packs: DoctorPacksView(enabled: [.coreGit], registry: .broken),
        hosts: [DoctorHostView(host: .pi, state: .wired)],
        config: .unreadable
    )
    let doctorJSON = try object(from: try RobotDocument.doctor(doctorRobotPayload(from: doctor)).render())
    let service = try #require(doctorJSON["service"] as? [String: Any])
    let packs = try #require(doctorJSON["packs"] as? [String: Any])

    #expect(doctorJSON["schema"] as? String == "rv.doctor.v1")
    #expect(Set(doctorJSON.keys) == ["schema", "service", "packs", "hosts", "config", "grade", "ok", "problems"])
    #expect(Set(service.keys) == [
        "state", "protocol", "local_packs_ready", "launch_agent", "warning",
    ])
    // A down rvd is a problem too, so a script reading only problems sees it.
    let problems = try #require(doctorJSON["problems"] as? [[String: Any]])
    #expect(problems.first?["id"] as? String == "service-down")
    #expect(problems.first?["severity"] as? String == "fail")
    #expect(Set(packs.keys) == ["registry", "day_one_ready", "enabled", "extras_enabled"])

    let row = PacksRobotRow(
        id: .coreFilesystem,
        name: "Core Filesystem",
        category: "core",
        description: "rm",
        isEnabled: false,
        safePatternCount: 0,
        destructivePatternCount: 4
    )
    let packsJSON = try object(
        from: try RobotDocument.packsList(packsRobotPayload(rows: [row], enabledCount: 1, totalCount: 99)).render()
    )
    let encodedRows = try #require(packsJSON["packs"] as? [[String: Any]])
    let encodedRow = try #require(encodedRows.first)
    #expect(packsJSON["schema"] as? String == "rv.packs.v1")
    #expect(Set(packsJSON.keys) == ["schema", "packs", "enabled_count", "total_count"])
    #expect(Set(encodedRow.keys) == [
        "id", "name", "category", "description", "enabled",
        "safe_pattern_count", "destructive_pattern_count",
    ])
}
