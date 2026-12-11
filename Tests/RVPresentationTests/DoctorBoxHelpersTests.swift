import RVDomain
import RVPresentation
import Testing

/// Stale box helpers in doctor's model: health, the one-yes plan, the
/// robot row and the shared words.
@Suite("rv doctor box helpers")
struct DoctorBoxHelpersTests {
    static func helper(
        _ pid: Int32, place: String? = "rv_test", since: String? = nil, stale: Bool = true, attached: Bool? = false
    ) -> DoctorBoxHelper {
        DoctorBoxHelper(
            facts: BoxHelperFacts(
                pid: pid, startSeconds: 100, replacedSinceLaunch: stale, signatureInvalid: stale,
                otherInstall: false, attached: attached),
            place: place, since: since)
    }

    static func model(
        _ helpers: DoctorBoxHelpersView?, service: DoctorServiceState = .running
    ) -> DoctorViewModel {
        var model = DoctorViewModel(
            service: DoctorServiceView(
                state: service, protocolName: "rv.ipc.v1", serviceSemver: "1.0.0", label: "dev.rv.evaluate",
                fallback: .ready, launchAgent: .loaded),
            packs: DoctorPacksView(enabled: dayOnePackIDs, registry: .ready),
            hosts: [DoctorHostView(host: .claude, state: .wired)], config: .readable)
        model.boxHelpers = helpers
        return model
    }

    static let tonight = DoctorBoxHelpersView.checked(
        [helper(30590), helper(60269, place: nil, since: "9 Dec")], unreadable: 0)

    @Test func aStaleHelperFailsDoctorAndAnUnknownScanDoesNot() {
        #expect(Self.model(Self.tonight).isHealthy == false)
        #expect(Self.model(.checked([Self.helper(1, stale: false)], unreadable: 0)).isHealthy)
        #expect(Self.model(.unknown("no list")).isHealthy)
        #expect(Self.model(.notApplicable).isHealthy)
    }

    @Test func theOneYesStopsStaleHelpersWithNothingAttached() throws {
        let plan = try #require(DoctorRepairPlan.plan(Self.model(Self.tonight)))
        #expect(plan.service == nil)
        #expect(plan.stopHelpers.map(\.pid) == [30590, 60269])
        #expect(plan.count == 1)
        #expect(plan.items == ["Stop 2 old box helpers"])
    }

    @Test func aHelperWithAnAgentOrAnUnknownAttachmentIsNeverInTheBatch() {
        let view = DoctorBoxHelpersView.checked(
            [Self.helper(1, attached: true), Self.helper(2, attached: nil), Self.helper(3, stale: false)], unreadable: 0)
        #expect(DoctorRepairPlan.plan(Self.model(view)) == nil)
        #expect(view.needPerson.map(\.pid) == [1, 2])
        #expect(DoctorRepairPlan.plan(Self.model(.unknown("no list"))) == nil)
    }

    @Test func theServiceRepairAndTheStopShareOneYes() throws {
        let plan = try #require(DoctorRepairPlan.plan(Self.model(Self.tonight, service: .down)))
        #expect(plan.service == .restart)
        #expect(plan.count == 2)
        #expect(plan.items == ["rv runs rv service restart", "Stop 2 old box helpers"])
        #expect(DoctorRepairPlan.plan(Self.model(nil, service: .down)) == DoctorRepairPlan(service: .restart))
    }

    @Test func robotOutputNamesTheStaleHelpers() throws {
        let problems = try #require(doctorRobotPayload(from: Self.model(Self.tonight)).problems)
        let row = try #require(problems.first { $0.id == "box-helper-stale" })
        #expect(row.severity == "fail")
        #expect(row.summary.contains("pid 30590 (rv_test) and pid 60269 (from 9 Dec)"))
        #expect(doctorRobotPayload(from: Self.model(.unknown("x"))).problems == nil)
    }

    @Test func theWords() {
        #expect(Self.helper(30590).label == "pid 30590 (rv_test)")
        #expect(Self.helper(60269, place: nil, since: "9 Dec").label == "pid 60269 (from 9 Dec)")
        #expect(Self.helper(7, place: "app", since: "9 Dec").label == "pid 7 (app, from 9 Dec)")
        #expect(Self.helper(7, place: nil).label == "pid 7")
        #expect(BoxHelperWords.stillRunning(1) == "1 box helper is still running an older rv")
        #expect(BoxHelperWords.list(["a", "b", "c"]) == "a, b and c")
        #expect(BoxHelperWords.stopped(2, places: ["rv_test"]) == "Stopped 2 old box helpers · rv_test's files kept")
        #expect(BoxHelperWords.stopped(2, places: ["a", "b"]) == "Stopped 2 old box helpers · a's and b's files kept")
        #expect(BoxHelperWords.stopped(1, places: []) == "Stopped 1 old box helper · its files kept")
        #expect(BoxHelperWords.why([Self.helper(1)]).contains("The update replaced its files, so rv can't trust it."))
    }

    @Test func aHelperFromAnotherInstallSaysSo() {
        let other = DoctorBoxHelper(facts: BoxHelperFacts(
            pid: 5, startSeconds: 1, replacedSinceLaunch: false, signatureInvalid: false, otherInstall: true,
            attached: false))
        #expect(BoxHelperWords.why([other]) == "pid 5. It comes from another rv install, so rv can't trust it. No password needed.")
    }
}
