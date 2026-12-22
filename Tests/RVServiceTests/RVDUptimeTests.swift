import Foundation
import Testing
@testable import RVService

/// `rv doctor`'s rvd uptime line: answered calls (rvd's own `calls`
/// lines) over answered plus missed (the hooks' miss notes), last 7 days.
struct RVDUptimeTests {
    static let now = Date(timeIntervalSince1970: 1_800_000_000)
    static let nowSeconds: Int64 = 1_800_000_000

    static func calls(_ count: Int, hoursAgo: Double) -> RVDHealthEvent {
        RVDHealthEvent(at: now.addingTimeInterval(-hoursAgo * 3600), event: .calls, pid: 9, count: count)
    }

    static func miss(hoursAgo: Double) -> HookMissNote {
        HookMissNote(at: nowSeconds - Int64(hoursAgo * 3600), agent: "claude", reason: "rv.hook/timeout")
    }

    @Test func noDataIsNoCallsYet() {
        let uptime = RVDUptime.make(events: [], misses: [], now: Self.now)
        #expect(uptime.ratio == nil)
        #expect(uptime.line == "rvd, last 7 days: no calls yet")
    }

    @Test func answeredOverAnsweredPlusMissedWithStallsAndSelfRestarts() {
        let events = [
            Self.calls(1_800, hoursAgo: 30),
            Self.calls(1_532, hoursAgo: 2),
            RVDHealthEvent(at: Self.now.addingTimeInterval(-3600), event: .stall, pid: 9, ms: 4_000),
            RVDHealthEvent(at: Self.now.addingTimeInterval(-3000), event: .stall, pid: 9, ms: 2_000),
            RVDHealthEvent(at: Self.now.addingTimeInterval(-2000), event: .hangExit, pid: 9, ms: 30_000),
        ]
        let uptime = RVDUptime.make(events: events, misses: [Self.miss(hoursAgo: 1), Self.miss(hoursAgo: 50)], now: Self.now)
        #expect(uptime.answered == 3_332)
        #expect(uptime.missed == 2)
        #expect(uptime.line == "rvd, last 7 days: 99.94% · 2 stalls · 1 self-restart")
    }

    @Test func onlyTheLastSevenDaysCount() {
        let uptime = RVDUptime.make(
            events: [Self.calls(100, hoursAgo: 24 * 8), Self.calls(10, hoursAgo: 1)],
            misses: [Self.miss(hoursAgo: 24 * 8), Self.miss(hoursAgo: 24 * 6)],
            now: Self.now)
        #expect(uptime.answered == 10)
        #expect(uptime.missed == 1)
    }

    /// `rv observe on` let a stop rvd sent run (the budget stop): answered.
    @Test func aStopObserveLetRunIsNoMiss() {
        let ran = HookMissNote(
            at: Int64(Self.now.timeIntervalSince1970) - 60, agent: "claude", reason: HookMissNote.observeRan)
        let uptime = RVDUptime.make(events: [Self.calls(10, hoursAgo: 1)], misses: [ran], now: Self.now)
        #expect(uptime.line == "rvd, last 7 days: 100%")
    }

    @Test func aMissNeverReadsAsAHundredPercent() {
        let uptime = RVDUptime(answered: 999_999, missed: 1)
        #expect(uptime.percentText == "99.99%")
        #expect(RVDUptime(answered: 50, missed: 0).line == "rvd, last 7 days: 100%")
        #expect(RVDUptime(answered: 0, missed: 3).line == "rvd, last 7 days: 0.00%")
    }

    @Test func unexpectedExitsAreNamed() {
        let uptime = RVDUptime(answered: 10, missed: 0, unexpectedExits: 2)
        #expect(uptime.line == "rvd, last 7 days: 100% · 2 unexpected exits")
    }
}
