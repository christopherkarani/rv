import RVDomain
import RVPresentation
import Testing

/// PR 7's checks in the repair plan and the `--json` rows.
@Suite("rv doctor more checks")
struct DoctorMoreChecksPresentationTests {
    static let repin = DoctorRepin(
        team: "5V273URY46", teamName: "Bebop",
        binaries: [
            DoctorPinnedBinary(role: "service", path: "/a/rvd", identifier: "dev.rv.rvd"),
            DoctorPinnedBinary(role: "cli", path: "/a/rv-cli", identifier: "dev.rv.rv-cli"),
            DoctorPinnedBinary(role: "workspaceHost", path: "/a/rv-workspace-host", identifier: "dev.rv.rv-workspace-host"),
        ],
        manifest: "[]\n", previousSHA256: String(repeating: "a", count: 64))

    static func check(_ id: String, _ action: DoctorCheckAction?, severity: DoctorProblemSeverity = .warn) -> DoctorMoreCheck {
        DoctorMoreCheck(
            id: id, row: .boxes, severity: severity, what: id, detail: "d", tier: action?.tier ?? .you, action: action)
    }

    @Test("the pin names every binary and the signer")
    func words() {
        #expect(Self.repin.components == "rv, rvd and the box helper")
        #expect(Self.repin.signer == "Bebop (5V273URY46)")
        #expect(DoctorCheckAction.repin(Self.repin).step == "Pin rv, rvd and the box helper to Bebop (5V273URY46)")
        #expect(DoctorCheckAction.repin(Self.repin).tier == .password)
        #expect(DoctorCheckAction.restartJudge.tier == .oneYes)
    }

    @Test("one-yes fixes join the question; password fixes wait for their own")
    func plan() throws {
        var model = DoctorRepairTests.model()
        model.checks = [
            Self.check("judge-pool", .restartJudge), Self.check("trust-pin", .repin(Self.repin), severity: .fail),
            Self.check("login", nil),
        ]
        let plan = try #require(DoctorRepairPlan.plan(model))
        #expect(plan.count == 1)
        #expect(plan.items == ["Restart the judge pool"])
        #expect(plan.admin == [.repin(Self.repin)])
        model.checks = [Self.check("trust-pin", .repin(Self.repin), severity: .fail)]
        let adminOnly = try #require(DoctorRepairPlan.plan(model))
        #expect(adminOnly.count == 0 && adminOnly.admin.count == 1)
        model.checks = [Self.check("login", nil)]
        #expect(DoctorRepairPlan.plan(model) == nil)
    }

    @Test("a failing check fails doctor; a warning does not")
    func health() {
        var model = DoctorRepairTests.model()
        model.checks = [Self.check("x", nil)]
        #expect(model.isHealthy)
        model.checks = [Self.check("x", nil, severity: .fail)]
        #expect(model.isHealthy == false)
    }

    @Test("each check is a --json row with its row, detail and tier")
    func robot() throws {
        var model = DoctorRepairTests.model()
        model.checks = [DoctorMoreCheck(
            id: "login-expired-codex", row: .boxes, severity: .warn, what: "Codex's sign-in expired",
            detail: "Codex's sign-in: rejected", fix: "rv auth login codex", fixIsCommand: true, tier: .you)]
        let payload = doctorRobotPayload(from: model)
        let row = try #require(payload.problems?.first { $0.id == "login-expired-codex" })
        #expect(row.row == "boxes")
        #expect(row.tier == "you")
        #expect(row.detail == "Codex's sign-in: rejected")
        #expect(row.fix == "rv auth login codex")
        #expect(row.summary == "Codex's sign-in expired")
    }
}
