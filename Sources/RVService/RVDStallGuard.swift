import Dispatch
import Foundation
import Synchronization

/// Answered-call latency for `RVDHealthLog`'s per-minute `calls` line:
/// transports note each reply's time from frame receipt to reply.
public final class RVDCallStats: Sendable {
    /// rvd's one instance; transports record into it.
    public static let shared = RVDCallStats()
    /// Samples kept per window; later calls still count, unsampled.
    static let sampleCap = 4096
    static let slowMs = 1000

    private struct Window {
        var samples: [Int] = []
        var count = 0
        var slow = 0
        var max = 0
    }

    private let window = Mutex(Window())

    init() {}

    /// Notes one answered call that arrived at `receivedAt`.
    public func record(since receivedAt: ContinuousClock.Instant?) {
        guard let receivedAt else { return }
        record(ms: Self.milliseconds(ContinuousClock.now - receivedAt))
    }

    func record(ms: Int) {
        window.withLock { window in
            window.count += 1
            if ms >= Self.slowMs { window.slow += 1 }
            window.max = Swift.max(window.max, ms)
            if window.samples.count < Self.sampleCap { window.samples.append(ms) }
        }
    }

    /// The window's `calls` event, and a fresh window. Nil when no call was
    /// answered (an idle rvd writes nothing).
    func drain(at: Date = Date()) -> RVDHealthEvent? {
        let taken = window.withLock { window -> Window in
            let taken = window
            window = Window()
            return taken
        }
        guard taken.count > 0 else { return nil }
        let sorted = taken.samples.sorted()
        return RVDHealthEvent(
            at: at, event: .calls, count: taken.count,
            p50: Self.percentile(sorted, 0.50), p95: Self.percentile(sorted, 0.95),
            max: taken.max, slow: taken.slow)
    }

    static func percentile(_ sorted: [Int], _ p: Double) -> Int {
        guard sorted.isEmpty == false else { return 0 }
        let index = Int((Double(sorted.count - 1) * p).rounded(.up))
        return sorted[Swift.min(Swift.max(index, 0), sorted.count - 1)]
    }

    static func milliseconds(_ duration: Duration) -> Int {
        let (seconds, attoseconds) = duration.components
        return Int(seconds) * 1000 + Int(attoseconds / 1_000_000_000_000_000)
    }
}

/// Watches rvd from a thread of its own, outside the Swift concurrency pool
/// and every Dispatch queue rvd serves on, so it keeps running when they
/// are starved.
///
/// Every `interval` it pings the runtime the way a hook's Hello reaches it
/// (a detached task that awaits the `ServiceRuntime` actor). A ping that
/// takes `reportAfter` or more is a `stall` line. One with no answer after
/// `hangLimit` means rvd can answer nobody: rvd writes `hang_exit` and exits,
/// and its supervisor (launchd KeepAlive, systemd Restart=always) starts a
/// fresh one at once. Before this, a wedged rvd held every agent's commands
/// until the owner ran `rv service restart`, which agents may not run.
///
/// The same thread caps drain mode: after an upgrade replaces the binary,
/// rvd admits nothing and exits once in-flight requests finish. One that
/// never finishes kept rvd silent with no limit; after `drainLimit` it
/// exits anyway. Exiting never relaxes anything: the hook fails closed
/// until the fresh rvd answers, as it did for the wedged one.
///
/// It also touches the alive file and writes the minute's `calls` line.
public final class RVDStallGuard: Sendable {
    public struct Limits: Sendable {
        public var interval: Duration
        public var reportAfter: Duration
        public var hangLimit: Duration
        public var drainLimit: Duration
        public var statsEvery: Duration

        /// The hook gives Hello 3 s and hookEvaluate 8 s; a runtime that
        /// cannot answer a ping in 30 s has failed many calls already.
        public static let standard = Limits(
            interval: .seconds(5), reportAfter: .seconds(2), hangLimit: .seconds(30),
            drainLimit: .seconds(20), statsEvery: .seconds(60))
    }

    public enum ExitReason: Sendable, Equatable {
        case hang(ms: Int)
        case drainTimeout(ms: Int)
    }

    private let limits: Limits
    private let ping: @Sendable () async -> Void
    private let isDraining: @Sendable () -> Bool
    private let log: RVDHealthLog?
    private let stats: RVDCallStats
    private let exit: @Sendable (ExitReason) -> Void
    private let started = Mutex(false)

    public init(
        limits: Limits = .standard,
        log: RVDHealthLog?,
        stats: RVDCallStats = .shared,
        ping: @escaping @Sendable () async -> Void,
        isDraining: @escaping @Sendable () -> Bool,
        exit: @escaping @Sendable (ExitReason) -> Void
    ) {
        self.limits = limits
        self.ping = ping
        self.isDraining = isDraining
        self.log = log
        self.stats = stats
        self.exit = exit
    }

    /// Starts the guard thread once.
    public func start() {
        let first = started.withLock { started -> Bool in
            defer { started = true }
            return started == false
        }
        guard first else { return }
        let thread = Thread { [self] in self.loop() }
        thread.name = "rv.stall-guard"
        thread.qualityOfService = .userInitiated
        thread.start()
    }

    private func loop() {
        var drainingSince: ContinuousClock.Instant?
        var lastStats = ContinuousClock.now
        while true {
            if let reason = round(drainingSince: &drainingSince) {
                exit(reason)
                return
            }
            if ContinuousClock.now - lastStats >= limits.statsEvery {
                lastStats = .now
                if let calls = stats.drain() { log?.append(calls) }
            }
            log?.touchAlive()
            Thread.sleep(forTimeInterval: Self.seconds(limits.interval))
        }
    }

    /// One ping, waited for in short slices so a stuck drain is still seen.
    /// Returns why rvd must exit, or nil to keep going.
    func round(drainingSince: inout ContinuousClock.Instant?) -> ExitReason? {
        let answered = DispatchSemaphore(value: 0)
        let sent = ContinuousClock.now
        let ping = self.ping
        Task.detached(priority: .userInitiated) {
            await ping()
            answered.signal()
        }
        let slice = Swift.min(limits.interval, .seconds(1))
        while answered.wait(timeout: .now() + Self.dispatchInterval(slice)) == .timedOut {
            let waited = ContinuousClock.now - sent
            if waited >= limits.hangLimit {
                let ms = RVDCallStats.milliseconds(waited)
                log?.append(RVDHealthEvent(event: .hangExit, ms: ms))
                return .hang(ms: ms)
            }
            if let reason = drainCheck(&drainingSince) { return reason }
        }
        let waited = ContinuousClock.now - sent
        if waited >= limits.reportAfter {
            log?.append(RVDHealthEvent(event: .stall, ms: RVDCallStats.milliseconds(waited)))
        }
        return drainCheck(&drainingSince)
    }

    private func drainCheck(_ drainingSince: inout ContinuousClock.Instant?) -> ExitReason? {
        guard isDraining() else {
            drainingSince = nil
            return nil
        }
        let since = drainingSince ?? .now
        drainingSince = since
        let waited = ContinuousClock.now - since
        guard waited >= limits.drainLimit else { return nil }
        let ms = RVDCallStats.milliseconds(waited)
        log?.append(RVDHealthEvent(event: .stop, reason: RVDStopReason.drainTimeout.rawValue, ms: ms))
        return .drainTimeout(ms: ms)
    }

    static func seconds(_ duration: Duration) -> TimeInterval {
        Double(RVDCallStats.milliseconds(duration)) / 1000
    }

    static func dispatchInterval(_ duration: Duration) -> DispatchTimeInterval {
        .milliseconds(Swift.max(1, RVDCallStats.milliseconds(duration)))
    }
}
