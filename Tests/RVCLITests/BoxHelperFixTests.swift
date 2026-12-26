import Foundation
import RVDomain
import RVPolicy
import RVPresentation
import RVTheme
import Testing
@testable import RVCLI
#if os(macOS) || os(Linux)
import RVIsolation
#endif

/// 2026-12-11: `rv claude` said the trust pin was wrong when box helpers
/// from an older rv were still running. A trust-shaped refusal with stale
/// helpers found now says so; a real pin mismatch keeps its own line.
@Suite("Old box helpers at a box start and in doctor")
struct BoxHelperFixTests {
    static let refused = "the workspace host was refused: the installed workspace host is not pinned to this build"

    @Test func aTrustShapedRefusalWithStaleHelpersSaysSo() {
        for message in [Self.refused, "unauthorized workspace client", WorkspaceCommandRun.hostNotReachableText] {
            let refusal = BoxStartFailure.refusal(message, hostTrustReason: "pin", staleHelpers: 2)
            #expect(refusal.why == "Boxes can't open: 2 box helpers are still running an older rv.")
            #expect(refusal.fix == "rv doctor")
            #expect(refusal.text.contains("administrator") == false)
        }
        #expect(BoxStartFailure.refusal(Self.refused, hostTrustReason: nil, staleHelpers: 1).why
            == "Boxes can't open: 1 box helper is still running an older rv.")
    }

    @Test func aRealPinMismatchKeepsTheTrustPinLine() {
        #expect(BoxStartFailure.refusal(Self.refused, hostTrustReason: "pin", staleHelpers: 0) == BoxStartFailure.trustPin)
        #expect(BoxStartFailure.refusal("unauthorized workspace client", hostTrustReason: nil, staleHelpers: 0)
            == BoxStartFailure.trustPin)
    }

    @Test func otherFailuresAreNotAboutHelpers() {
        #expect(BoxStartFailure.refusal("workspace host timed out", hostTrustReason: nil, staleHelpers: 2).why
            == "The box helper did not answer in time.")
    }

    @Test func theQuestionNamesTheAgent() {
        #expect(BoxStartFailure.stopQuestion(count: 2, agent: "Claude") == "  Stop them and start Claude? [Y/n] ")
        #expect(BoxStartFailure.stopQuestion(count: 1, agent: nil) == "  Stop it and start the box? [Y/n] ")
    }

    @Test func placesAreHomeRelative() {
        #expect(BoxHelperFix.place("/Users/me/rv_test", home: "/Users/me") == "rv_test")
        #expect(BoxHelperFix.place("/Users/me/code/app", home: "/Users/me/") == "code/app")
        #expect(BoxHelperFix.place("/Volumes/x/app", home: "/Users/me") == "/Volumes/x/app")
        #expect(BoxHelperFix.place("/Users/me", home: "/Users/me") == "~")
        #expect(BoxHelperFix.place("/Users/me/a\nb", home: "/Users/me").contains("\n") == false)
    }

    @Test func aHelperFromAnotherDayShowsTheDay() throws {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = try #require(TimeZone(identifier: "UTC"))
        let now = Date(timeIntervalSince1970: 1_796_990_400)  // 2026-12-11 12:00 UTC
        let today = BoxHelperFacts(pid: 1, startSeconds: 1_796_983_200)  // 10:00
        let ninth = BoxHelperFacts(pid: 2, startSeconds: 1_796_817_600)  // 2026-12-09 12:00
        #expect(BoxHelperFix.since(today, now: now, calendar: calendar) == nil)
        #expect(BoxHelperFix.since(ninth, now: now, calendar: calendar) == "9 Dec")
        let view = BoxHelperFix.view(
            .scanned([BoxHelperFacts(pid: 3, startSeconds: 1_796_817_600, workspace: "/Users/me/rv_test")], unreadable: 1),
            home: "/Users/me", now: now, calendar: calendar)
        #expect(view == .checked([DoctorBoxHelper(
            facts: BoxHelperFacts(pid: 3, startSeconds: 1_796_817_600, workspace: "/Users/me/rv_test"),
            place: "rv_test", since: "9 Dec")], unreadable: 1))
        #expect(BoxHelperFix.view(.unavailable, home: nil, now: now) == .unknown("rv could not list this user's processes"))
        #expect(BoxHelperFix.view(.notApplicable, home: nil, now: now) == .notApplicable)
    }

    #if os(macOS) || os(Linux)
    @Test func theStopLineKeepsTheFilesAndNamesWhatIsLeft() {
        let helpers = [
            DoctorBoxHelper(facts: BoxHelperFacts(pid: 30590, startSeconds: 1), place: "rv_test"),
            DoctorBoxHelper(facts: BoxHelperFacts(pid: 60269, startSeconds: 1), place: "rv_test", since: "9 Dec"),
        ]
        var report = BoxHelperStopReport()
        report.stopped = [30590]
        report.alreadyGone = [60269]
        let ink = Ink(colorOffPalette)
        #expect(BoxHelperFix.resultLines(report, helpers: helpers, seconds: 0.6, ink: ink)
            == ["✓ Stopped 2 old box helpers · rv_test's files kept [0.6s]"])
        report = BoxHelperStopReport()
        report.stopped = [30590]
        report.failed = [60269]
        #expect(BoxHelperFix.resultLines(report, helpers: helpers, seconds: 0.6, ink: ink) == [
            "✓ Stopped 1 old box helper · rv_test's files kept [0.6s]",
            "✕ pid 60269 (rv_test, from 9 Dec) is still running",
            "  stop it by hand: kill -9 60269",
        ])
    }
    #endif

    @Test func theDoctorQuestionAsksOnce() {
        let helper = DoctorBoxHelper(facts: BoxHelperFacts(pid: 1, startSeconds: 1), place: "a")
        #expect(Doctor.question(DoctorRepairPlan(service: .setup), palette: colorOffPalette)
            == "\n  Fix it? rv runs rv setup [Y/n] ")
        #expect(Doctor.question(DoctorRepairPlan(stopHelpers: [helper, helper]), palette: colorOffPalette)
            == "\n  Fix it? Stop 2 old box helpers [Y/n] ")
        #expect(Doctor.question(DoctorRepairPlan(service: .restart, stopHelpers: [helper]), palette: colorOffPalette)
            == "\n  Fix 2 now? rv runs rv service restart, and stop 1 old box helper [Y/n] ")
    }

    /// 22 Dec end to end: a live box's roster with a claude seat and no
    /// live rv run note reads as a box whose window is gone; a seat
    /// stepped away from on purpose, or claimed by a live run, does not.
    @Test func doctorFindsTheWindowlessSeatInARealRoster() throws {
        let home = FileManager.default.temporaryDirectory.appendingPathComponent("rv-windowless-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: home) }
        let project = home.appendingPathComponent("CodingProjects/Pantaa_Website").path
        try FileManager.default.createDirectory(atPath: project, withIntermediateDirectories: true)
        let homeDirectory = testHomeDirectory(home.path)
        let config = RVPolicyPaths.configDirectory(home: homeDirectory)
        let id = try #require(BoxProjectIdentity.id(forCanonicalProject: project))
        let layout = BoxProjectVMLayout(stateRoot: config.appendingPathComponent("microvm").path, project: id)
        try FileManager.default.createDirectory(
            at: URL(fileURLWithPath: layout.seatRoster).deletingLastPathComponent(), withIntermediateDirectories: true)
        func write(_ seats: [BoxSeatRoster.Seat]) throws {
            // The holder is this test process: alive, as a real holder is.
            let roster = BoxSeatRoster(holderPID: getpid(), seats: seats)
            try JSONEncoder().encode(roster).write(to: URL(fileURLWithPath: layout.seatRoster))
        }
        try write([BoxSeatRoster.Seat(agent: "claude", ordinal: 0, branch: nil, detached: false)])
        let found = BoxHelperFix.windowless(home: homeDirectory, projects: [project, project])
        #expect(found.map(\.agents) == [["claude"]])
        #expect(found.first?.path == "~/CodingProjects/Pantaa_Website")

        try write([BoxSeatRoster.Seat(agent: "claude", ordinal: 0, branch: nil, detached: true)])
        #expect(BoxHelperFix.windowless(home: homeDirectory, projects: [project]).isEmpty)

        try write([BoxSeatRoster.Seat(agent: "claude", ordinal: 0, branch: nil, detached: false)])
        BoxRunNotes(configDirectory: config).write(
            BoxRunNote(project: project, agent: "claude", pid: getpid(), tty: "ttys004", startedAt: Date()))
        #expect(BoxHelperFix.windowless(home: homeDirectory, projects: [project]).isEmpty)
    }

    /// 22 Dec: a seat no live rv claims is an agent whose window is gone;
    /// each live run claims one seat of its agent.
    @Test func aSeatNoLiveRunClaimsHasNoWindow() {
        #expect(BoxHelperFix.agentsWithoutWindow(seats: ["claude"], live: []) == ["claude"])
        #expect(BoxHelperFix.agentsWithoutWindow(seats: ["claude"], live: ["claude"]).isEmpty)
        #expect(BoxHelperFix.agentsWithoutWindow(seats: ["claude", "claude", "codex"], live: ["claude"]) == ["claude", "codex"])
        #expect(BoxHelperFix.agentsWithoutWindow(seats: [], live: ["claude"]).isEmpty)
    }
}
