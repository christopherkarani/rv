#if os(macOS)
import Testing
import RVIsolation
@testable import RVService

@Suite struct RVDWorkspaceSweepTests {
    private func report(restored: [String] = [], inUse: [String] = [], unclaimed: [String] = [], failed: [String] = [])
        -> WorkspaceSweepReport
    {
        var report = WorkspaceSweepReport()
        report.restored = restored
        report.inUse = inUse
        report.unclaimed = unclaimed
        report.failed = failed
        return report
    }

    @Test func everyRestoreIsLogged() {
        let lines = RVDWorkspaceSweep.lines(report(restored: ["/p"], failed: ["/q"]), previous: report(restored: ["/p"]))
        #expect(lines.count == 2)
        #expect(lines[0].contains("/p back"))
        #expect(lines[1].contains("could not put /q back"))
    }

    @Test func aFailureSaysWhyOnceUntilTheReasonChanges() {
        var first = report(failed: ["/q"])
        first.reasons = ["/q": "the box's disk did not detach"]
        #expect(RVDWorkspaceSweep.lines(first, previous: report())
            == ["rvd: could not put /q back: the box's disk did not detach; every sweep and rv start tries again"])
        #expect(RVDWorkspaceSweep.lines(first, previous: first).isEmpty)
        var next = first
        next.reasons = ["/q": "something else is at its name"]
        #expect(RVDWorkspaceSweep.lines(next, previous: first).count == 1)
    }

    @Test func aVolumeLeftAloneIsLoggedOnceNotEveryMinute() {
        let first = report(inUse: ["/busy"], unclaimed: ["/unknown"])
        #expect(RVDWorkspaceSweep.lines(first, previous: report()).count == 2)
        #expect(RVDWorkspaceSweep.lines(first, previous: first).isEmpty)
        let next = report(inUse: ["/busy", "/other"], unclaimed: ["/unknown"])
        #expect(RVDWorkspaceSweep.lines(next, previous: first) == [
            "rvd: /other is under a stranded rv volume; left mounted while something is still inside it",
        ])
    }
}
#endif
