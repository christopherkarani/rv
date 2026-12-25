#if canImport(Darwin)
import Darwin
#else
import Glibc
#endif
import Foundation
import RVDomain
import Synchronization
import Testing
@testable import RVService

@Suite(.timeLimit(.minutes(2)))
struct RVDHealthTests {
    private func scratchLog() throws -> RVDHealthLog {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("rvd-health-\(UUID().uuidString)", isDirectory: true)
        return RVDHealthLog(path: root.path + "/" + RVDHealthLog.directoryName + "/" + RVDHealthLog.fileName)
    }

    @Test func appendedEventsReadBackOwnerOnlyAndWithoutCommandText() throws {
        let log = try scratchLog()
        let at = Date(timeIntervalSince1970: 1_765_000_000)
        log.append(RVDHealthEvent(at: at, event: .start, pid: 42, version: "0.3.1", previous: .unclean, goneSeconds: 12))
        log.append(RVDHealthEvent(at: at, event: .stall, pid: 42, ms: 2500))
        let events = log.read()
        #expect(events.map(\.event) == [.start, .stall])
        #expect(events.first?.previous == .unclean)
        #expect(events.first?.goneSeconds == 12)
        var info = stat()
        #expect(stat(log.path, &info) == 0)
        #expect(info.st_mode & 0o777 == 0o600)
        let text = try String(contentsOfFile: log.path, encoding: .utf8)
        #expect(text.contains("\"event\":\"stall\""))
        #expect(text.split(separator: "\n").count == 2)
    }

    @Test func aSymlinkedLogIsNeverWritten() throws {
        let log = try scratchLog()
        let directory = (log.path as NSString).deletingLastPathComponent
        try FileManager.default.createDirectory(atPath: directory, withIntermediateDirectories: true)
        let target = directory + "/elsewhere"
        _ = FileManager.default.createFile(atPath: target, contents: Data())
        #expect(symlink(target, log.path) == 0)
        log.append(RVDHealthEvent(event: .stall, ms: 3000))
        #expect(try Data(contentsOf: URL(fileURLWithPath: target)).isEmpty)
    }

    @Test func aliveFileIsTouchedAndRead() throws {
        let log = try scratchLog()
        #expect(log.lastAlive() == nil)
        log.append(RVDHealthEvent(event: .serving, ms: 10))
        log.touchAlive()
        let alive = try #require(log.lastAlive())
        #expect(abs(alive.timeIntervalSinceNow) < 60)
    }

    @Test func previousRunReadsHowTheLastRunEnded() {
        let start = RVDHealthEvent(event: .start, pid: 1)
        let serving = RVDHealthEvent(event: .serving, pid: 1, ms: 5)
        #expect(RVDHealthSummary.previousRun([], currentPID: 9) == .none)
        #expect(RVDHealthSummary.previousRun([start, serving], currentPID: 9) == .unclean)
        #expect(RVDHealthSummary.previousRun(
            [start, serving, RVDHealthEvent(event: .stop, pid: 1, reason: "replaced")], currentPID: 9) == .clean)
        #expect(RVDHealthSummary.previousRun(
            [start, RVDHealthEvent(event: .hangExit, pid: 1, ms: 30000)], currentPID: 9) == .clean)
        #expect(RVDHealthSummary.previousRun(
            [start, serving, RVDHealthEvent(event: .ownerRestart, pid: 77)], currentPID: 9) == .clean)
        // The stall guard's tick can land while rvd stops.
        let stop = RVDHealthEvent(event: .stop, pid: 1, reason: "replaced")
        let calls = RVDHealthEvent(event: .calls, pid: 1, count: 3)
        #expect(RVDHealthSummary.previousRun([start, serving, stop, calls], currentPID: 9) == .clean)
        #expect(RVDHealthSummary.previousRun([start, serving, calls], currentPID: 9) == .unclean)
        #expect(RVDHealthSummary.previousRun([start, stop, start, calls], currentPID: 9) == .unclean)
    }

    @Test func summaryCountsOutagesInTheWindowOnly() {
        let now = Date()
        let old = now.addingTimeInterval(-3 * 86_400)
        let events = [
            RVDHealthEvent(at: old, event: .hangExit, ms: 30_000),
            RVDHealthEvent(at: now, event: .start, previous: .unclean, goneSeconds: 40),
            RVDHealthEvent(at: now, event: .backoffWait, ms: 5_000, count: 2),
            RVDHealthEvent(at: now, event: .serving, ms: 900),
            RVDHealthEvent(at: now, event: .stall, ms: 4_200),
            RVDHealthEvent(at: now, event: .stall, ms: 2_100),
            RVDHealthEvent(at: now, event: .calls, count: 120, p50: 3, p95: 40, max: 1500, slow: 2),
            RVDHealthEvent(at: now, event: .ownerRestart),
        ]
        let summary = RVDHealthSummary.make(events, since: now.addingTimeInterval(-86_400))
        #expect(summary.starts == 1)
        #expect(summary.uncleanEnds == 1)
        #expect(summary.hangExits == 0)
        #expect(summary.stalls == 2)
        #expect(summary.longestStallMs == 4_200)
        #expect(summary.calls == 120)
        #expect(summary.slowCalls == 2)
        #expect(summary.worstP95Ms == 40)
        // The 40 s gap and the 0.9 s to serving overlap; the 5 s planned
        // wait is inside start-to-serving: 40 s, not 45.
        #expect(summary.downSeconds == 40)
        #expect(summary.ownerRestarts == 1)
        #expect(summary.isQuiet == false)
        #expect(summary.line
            == "1 unexpected exit, 2 stalls (longest 4.2 s), 1 restart by you, about 40 s unanswered; 120 calls, 2 over 1 s")
        #expect(RVDHealthSummary.make([], since: now).line == "no outages")
    }

    /// 18 Dec on Chris's Mac: kill tests read as 58 min unanswered when
    /// rvd was down about 11. Repeated kills inside one outage, each with
    /// a long planned wait, count the outage once.
    @Test func repeatedKillsCountTheOutageOnce() {
        let t0 = Date(timeIntervalSince1970: 1_800_000_000)
        var events: [RVDHealthEvent] = []
        for i in 0..<5 {
            let at = t0.addingTimeInterval(Double(i) * 20)
            events.append(RVDHealthEvent(at: at, event: .start, pid: Int32(100 + i), previous: .unclean, goneSeconds: 30))
            events.append(RVDHealthEvent(at: at, event: .backoffWait, pid: Int32(100 + i), ms: 300_000, count: i))
        }
        let summary = RVDHealthSummary.make(events, since: t0.addingTimeInterval(-3_600))
        // Gaps [t0-30, t0], [t0-10, t0+20], … [t0+50, t0+80]: 110 s in all.
        #expect(summary.downSeconds == 110)
    }

    @Test func callStatsDrainOneWindow() {
        let stats = RVDCallStats()
        #expect(stats.drain() == nil)
        for ms in [1, 2, 3, 4, 5, 6, 7, 8, 9, 1500] { stats.record(ms: ms) }
        let event = stats.drain()
        #expect(event?.event == .calls)
        #expect(event?.count == 10)
        #expect(event?.p50 == 6)
        #expect(event?.p95 == 1500)
        #expect(event?.max == 1500)
        #expect(event?.slow == 1)
        #expect(stats.drain() == nil)
    }

    private func limits(
        report: Duration = .seconds(10), hang: Duration = .seconds(20), drain: Duration = .seconds(20)
    ) -> RVDStallGuard.Limits {
        RVDStallGuard.Limits(
            interval: .milliseconds(50), reportAfter: report, hangLimit: hang,
            drainLimit: drain, statsEvery: .seconds(60))
    }

    /// `round` blocks its thread until the ping answers, as on rvd's own
    /// watchdog thread. Run it there, not on the test's cooperative thread:
    /// tests blocking every cooperative thread at once starve the ping's
    /// task and turn a prompt ping into a 20 s hang.
    private func offPool<T: Sendable>(_ body: @escaping @Sendable () -> T) async -> T {
        await withCheckedContinuation { done in
            Thread { done.resume(returning: body()) }.start()
        }
    }

    @Test func aPromptPingWritesNothing() async throws {
        let log = try scratchLog()
        let guardian = RVDStallGuard(
            limits: limits(), log: log, stats: RVDCallStats(), ping: {}, isDraining: { false }, exit: { _ in })
        let reason = await offPool {
            var draining: ContinuousClock.Instant?
            return guardian.round(drainingSince: &draining)
        }
        #expect(reason == nil)
        #expect(log.read().isEmpty)
    }

    @Test func aLatePingIsAStall() async throws {
        let log = try scratchLog()
        let guardian = RVDStallGuard(
            limits: limits(report: .milliseconds(150)), log: log, stats: RVDCallStats(),
            ping: { try? await Task.sleep(for: .milliseconds(400)) }, isDraining: { false }, exit: { _ in })
        let reason = await offPool {
            var draining: ContinuousClock.Instant?
            return guardian.round(drainingSince: &draining)
        }
        #expect(reason == nil)
        let events = log.read()
        #expect(events.map(\.event) == [.stall])
        #expect((events.first?.ms ?? 0) >= 400)
    }

    /// A runtime that never answers: the guard gives up at the hang limit
    /// and says why, instead of waiting with every hook.
    @Test func anUnansweredPingIsAHangExit() async throws {
        let log = try scratchLog()
        let never = NeverAnswers()
        let guardian = RVDStallGuard(
            limits: limits(hang: .milliseconds(300)), log: log, stats: RVDCallStats(),
            ping: { await never.wait() }, isDraining: { false }, exit: { _ in })
        let reason = await offPool {
            var draining: ContinuousClock.Instant?
            return guardian.round(drainingSince: &draining)
        }
        guard case .hang(let ms) = reason else {
            Issue.record("expected a hang, got \(String(describing: reason))")
            return
        }
        #expect(ms >= 300)
        #expect(log.read().map(\.event) == [.hangExit])
        never.release()
    }

    @Test func aDrainPastItsCapExits() async throws {
        let log = try scratchLog()
        let guardian = RVDStallGuard(
            limits: limits(drain: .milliseconds(100)), log: log, stats: RVDCallStats(),
            ping: {}, isDraining: { true }, exit: { _ in })
        let reason = await offPool { () -> RVDStallGuard.ExitReason? in
            var draining: ContinuousClock.Instant?
            var reason: RVDStallGuard.ExitReason?
            let giveUp = ContinuousClock.now + .seconds(10)
            while reason == nil, ContinuousClock.now < giveUp {
                reason = guardian.round(drainingSince: &draining)
                if reason == nil { Thread.sleep(forTimeInterval: 0.05) }
            }
            return reason
        }
        guard case .drainTimeout(let ms) = reason else {
            Issue.record("expected a drain timeout, got \(String(describing: reason))")
            return
        }
        #expect(ms >= 100)
        let stop = log.read().last
        #expect(stop?.event == .stop)
        #expect(stop?.reason == RVDStopReason.drainTimeout.rawValue)
    }

    @Test func watchdogReportsDraining() {
        let stale = Mutex(false)
        let watchdog = IdleWatchdog(
            interval: .zero, staleCheckInterval: .seconds(3600),
            executableChanged: { stale.withLock { $0 } },
            scheduler: IdleExitScheduler(after: { _, _ in }, detach: { _ in }))
        #expect(watchdog.beginRequest())
        #expect(watchdog.beginRequest())
        #expect(watchdog.isDraining == false)
        stale.withLock { $0 = true }
        watchdog.endRequest()
        #expect(watchdog.isDraining)
    }

    @Test func backoffWaitIsRecorded() throws {
        let log = try scratchLog()
        let plan = StartupBackoff.plan(previous: StartupBackoff.Record(earlyExits: 1, running: true))
        RVDLifecycle.waitOutBackoff(plan, health: log, sleep: { _ in })
        let events = log.read()
        #expect(events.map(\.event) == [.backoffWait])
        #expect(events.first?.ms == 5000)
        #expect(events.first?.count == 2)
    }
}

/// A ping that does not return until released.
private final class NeverAnswers: Sendable {
    private let gate = Mutex<CheckedContinuation<Void, Never>?>(nil)
    private let released = Mutex(false)

    func wait() async {
        await withCheckedContinuation { continuation in
            let resumeNow = released.withLock { $0 }
            if resumeNow {
                continuation.resume()
            } else {
                gate.withLock { $0 = continuation }
            }
        }
    }

    func release() {
        released.withLock { $0 = true }
        gate.withLock { $0 }?.resume()
    }
}
