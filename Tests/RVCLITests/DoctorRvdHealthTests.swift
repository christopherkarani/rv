import Foundation
import RVService
import Testing
@testable import RVCLI

/// Doctor's rvd row reads rvd's own health log (PR 746).
@Suite struct DoctorRvdHealthTests {
    static let now = Date(timeIntervalSince1970: 1_800_000_000)

    @Test func aQuietDayShowsNothing() {
        let events = [RVDHealthEvent(at: Self.now.addingTimeInterval(-600), event: .start, pid: 9, previous: .clean)]
        #expect(DoctorEnvironment.rvdHealthLine(events, now: Self.now) == nil)
    }

    @Test func aHangInTheLastDayIsOneLine() throws {
        let events = [RVDHealthEvent(at: Self.now.addingTimeInterval(-600), event: .hangExit, pid: 9, ms: 30_000)]
        let line = try #require(DoctorEnvironment.rvdHealthLine(events, now: Self.now))
        #expect(line.contains("hang"))
    }

    @Test func historyReadsTheHealthLogRvdWrites() {
        #expect(DoctorHistoryRun.healthLog(home: "/Users/c").path == RVDHealthLog.live(home: "/Users/c").path)
        let line = DoctorHealthLog.line(#"{"at":"2026-12-12T01:00:00Z","event":"hang_exit","ms":30000,"pid":9}"#)
        #expect(line?.stall == true)
        #expect(line?.seconds == 30)
    }
}
