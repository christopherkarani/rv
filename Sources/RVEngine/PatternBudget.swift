import Foundation

/// One evaluation request's pattern-matching allowance, shared by every
/// pass over it: segments, full view, alias expansions, and the semantic
/// door's own pack pass.
///
/// Counted in work, not time, so the same command gets the same verdict on
/// a quiet Mac and on one busy with a release build. A time budget (wall,
/// then thread CPU) still stopped ordinary long commands under load: a
/// contended or efficiency core does less per CPU second.
///
/// Work is ICU's progress reports (`.reportProgress`). ICU reports once per
/// start position it tries and once per 10,000 steps of its backtracking
/// engine (`TIMER_INITIAL_VALUE`), and the reports carry no kind. A search
/// over `n` UTF-16 units tries at most `n + 1` start positions, so the
/// reports past `n + 1` are proven engine work: that is what is charged
/// and capped, per search and per request. The cap therefore only ever
/// stops a search that has certainly done that much work.
///
/// The caps grow with the text scanned. ICU's report cadence is not the
/// same everywhere: on Linux an ordinary search never reports past its
/// start positions, while on the owner's Mac (build 34) a fixed 10,000 per
/// request stopped ordinary commands whose searches scan 147,000 positions
/// or more (counted on Linux) and passed one at 118,000: under 0.085 a
/// position. A request's allowance is therefore the larger of its floor
/// and `workPerThousandUnits` per 1,000 positions its searches have
/// scanned; one search's is the larger of its floor and the same rate over
/// its own text. Runaway work grows faster than the text (a 6 KB
/// `rm -rrr…` charges 0.6 a position, `(a+)+$` grows exponentially), so it
/// still meets its cap.
///
/// Work the count cannot prove (fewer start positions than `n + 1`, so up
/// to `n + 1` uncounted step reports) has two time backstops: a per-search
/// thread-CPU cap far above any ordinary search, and the wall ceiling,
/// which rvd pulls in to the hook call's deadline. Either ends the search
/// `.exhausted`, never a match or a miss.
///
/// A value threaded `inout` through one evaluation: every pass charges the
/// same copy, so the request has one allowance.
public struct PatternBudget: Sendable {
    /// Proven ICU work one request may always spend: 200 million engine
    /// steps.
    public static let defaultTotalWork = 20_000
    /// Proven ICU work one search may always spend: 20 million engine
    /// steps, so one slow pattern cannot starve the rules after it (a deny
    /// they find still wins). Each unit is 10,000 steps: about 0.1 ms of
    /// CPU.
    public static let defaultPerSearchWork = 2_000
    /// Work allowed per 1,000 positions scanned, past the floors above:
    /// more than four times the 85 the owner's Mac charged ordinary
    /// commands, and under the 600 a 6 KB padded flag charges.
    public static let defaultWorkPerThousandUnits = 400
    /// Thread CPU one search may use whatever its count: bounds the work
    /// the count cannot prove. Ordinary searches use microseconds.
    public static let defaultPerSearchCPU: Duration = .seconds(1)
    public static let defaultWallCeiling: Duration = .seconds(6)

    private let totalWork: Int
    private let perSearchWork: Int
    private let workPerThousandUnits: Int
    private let perSearchCPU: Double
    private let wallDeadline: ContinuousClock.Instant
    private let cpuNow: @Sendable () -> Double
    private var spentWork = 0
    private var scannedUnits = 0

    /// `hardDeadline` pulls the wall ceiling in to an absolute instant: rvd
    /// passes the hook client's deadline, so an evaluation the client has
    /// already given up on stops searching (and can then only end
    /// indeterminate or deny, never allow) instead of running on.
    /// `cpuNow` is the searching thread's CPU clock in seconds (nil: the
    /// real one); tests pass a fast-running one to stand in for a loaded
    /// core.
    public init(
        totalWork: Int = PatternBudget.defaultTotalWork,
        perSearchWork: Int = PatternBudget.defaultPerSearchWork,
        workPerThousandUnits: Int = PatternBudget.defaultWorkPerThousandUnits,
        perSearchCPU: Duration = PatternBudget.defaultPerSearchCPU,
        wallCeiling: Duration = PatternBudget.defaultWallCeiling,
        hardDeadline: ContinuousClock.Instant? = nil,
        cpuNow: (@Sendable () -> Double)? = nil
    ) {
        self.totalWork = totalWork
        self.perSearchWork = perSearchWork
        self.workPerThousandUnits = max(0, workPerThousandUnits)
        self.perSearchCPU = perSearchCPU.seconds
        self.cpuNow = cpuNow ?? { threadCPUSeconds() }
        let ceiling = ContinuousClock.now + wallCeiling
        if let hardDeadline {
            self.wallDeadline = min(ceiling, hardDeadline)
        } else {
            self.wallDeadline = ceiling
        }
    }

    /// True once no further search may start.
    public var isSpent: Bool {
        spentWork >= allowance(floor: totalWork, units: scannedUnits) || ContinuousClock.now >= wallDeadline
    }

    /// `floor`, or the rate over `units` positions when that is larger.
    private func allowance(floor: Int, units: Int) -> Int {
        let (scaled, overflow) = units.multipliedReportingOverflow(by: workPerThousandUnits)
        return overflow ? .max : max(floor, scaled / 1_000)
    }

    /// Proven work charged so far.
    var spent: Int { spentWork }

    /// Starts one search over a text of `textUnits` UTF-16 units: that
    /// many reports plus one are start positions and free. Its `progress`
    /// turns true past the per-search work cap, the remaining total (this
    /// search's positions counted), the CPU backstop or the wall ceiling;
    /// `finish` charges the work it did.
    public func beginSearch(textUnits: Int) -> Search {
        let positions = textUnits + 1
        let (scanned, overflow) = scannedUnits.addingReportingOverflow(positions)
        let total = allowance(floor: totalWork, units: overflow ? .max : scanned)
        let own = allowance(floor: perSearchWork, units: positions)
        let granted = max(0, min(own, total - spentWork))
        let (stopAfter, past) = positions.addingReportingOverflow(granted)
        return Search(
            positions: positions,
            stopAfter: past ? .max : stopAfter,
            started: ContinuousClock.now,
            startCPU: cpuNow(),
            perSearchCPU: perSearchCPU,
            wallDeadline: wallDeadline,
            cpuNow: cpuNow
        )
    }

    /// Charges the proven work `search` did and counts the text it scanned.
    public mutating func finish(_ search: Search) {
        let (spent, overflow) = spentWork.addingReportingOverflow(search.work)
        spentWork = overflow ? .max : spent
        let (scanned, past) = scannedUnits.addingReportingOverflow(search.positions)
        scannedUnits = past ? .max : scanned
    }

    public struct Search: Sendable {
        fileprivate let positions: Int
        fileprivate let stopAfter: Int
        fileprivate let started: ContinuousClock.Instant
        fileprivate let startCPU: Double
        fileprivate let perSearchCPU: Double
        fileprivate let wallDeadline: ContinuousClock.Instant
        fileprivate let cpuNow: @Sendable () -> Double
        fileprivate var reports = 0

        /// The reports past the start positions: proven engine work.
        var work: Int { max(0, reports - positions) }

        /// Counts one progress report; true once the search must stop.
        /// Reads the wall clock first: a thread never uses more CPU than
        /// the time that passed, and the thread clock is a system call.
        public mutating func progress() -> Bool {
            reports += 1
            if reports > stopAfter { return true }
            let now = ContinuousClock.now
            if now >= wallDeadline { return true }
            if (now - started).seconds < perSearchCPU { return false }
            return cpuNow() - startCPU >= perSearchCPU
        }
    }
}

private extension Duration {
    var seconds: Double {
        let parts = components
        return Double(parts.seconds) + Double(parts.attoseconds) / 1e18
    }
}

/// CPU time consumed by the calling thread, in seconds.
func threadCPUSeconds() -> Double {
    var spec = timespec()
    // unsafe: `&spec` passes a pointer to a local timespec that clock_gettime fills.
    guard unsafe clock_gettime(CLOCK_THREAD_CPUTIME_ID, &spec) == 0 else {
        // No thread clock: charge nothing and let the wall ceiling bound it.
        return 0
    }
    return Double(spec.tv_sec) + Double(spec.tv_nsec) / 1e9
}
