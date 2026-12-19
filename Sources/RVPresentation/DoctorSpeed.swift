import RVDomain

/// rv doctor's timed speed check: hook-shaped evaluate calls for a benign
/// command, each timed. Doctor used to ask rvd one cheap question with a
/// 1 s wait, so an rvd that was slow only under load read as running.
public struct DoctorSpeedTiming: Equatable, Sendable {
    /// The time each answered call took, in sending order (ms).
    public var answeredMs: [Int]
    /// How many calls doctor sent (answered or not).
    public var sent: Int

    public init(answeredMs: [Int], sent: Int) {
        self.answeredMs = answeredMs
        self.sent = max(sent, answeredMs.count)
    }

    /// How long a hook gives rvd to judge one command (`rv.c`
    /// `RV_EVALUATE_TIMEOUT_MS`).
    public static let hookBudgetMs = 8_000
    /// "Near the hook budget": three quarters of it.
    public static let nearBudgetMs = hookBudgetMs * 3 / 4
    /// A median above this is slow, even when no call came near the budget.
    public static let slowMedianMs = 250

    public var unanswered: Int { sent - answeredMs.count }

    /// The middle answered time (the lower middle for an even count).
    public var medianMs: Int? {
        guard answeredMs.isEmpty == false else { return nil }
        let sorted = answeredMs.sorted()
        return sorted[(sorted.count - 1) / 2]
    }

    public var slowestMs: Int? { answeredMs.max() }

    /// Slow: a call went unanswered, the slowest came near the hook
    /// budget, or the median is over `slowMedianMs`. A run that sent
    /// nothing is not slow (there was nothing to time).
    public var isSlow: Bool {
        guard sent > 0 else { return false }
        if unanswered > 0 { return true }
        if let slowest = slowestMs, slowest >= Self.nearBudgetMs { return true }
        if let median = medianMs, median > Self.slowMedianMs { return true }
        return false
    }

    /// The round bound every answer came in under: `50` for a slowest of
    /// 31 ms. Nil when nothing answered.
    public var underMs: Int? {
        guard let slowest = slowestMs else { return nil }
        let bounds = [10, 20, 50, 100, 250, 500, 1_000, 2_000, 5_000, 10_000]
        return bounds.first { slowest < $0 } ?? ((slowest / 10_000) + 1) * 10_000
    }

    /// `20 of 20 answered under 50 ms`.
    public var answeredLine: String {
        let under = underMs.map { " under \(DoctorSpeedWords.duration(ms: $0))" } ?? ""
        return "\(answeredMs.count) of \(sent) answered\(under)"
    }
}

/// Which way rvd failed a hook, as the hook miss notes say.
public enum DoctorMissKind: String, Equatable, Sendable {
    case slow, down, untrusted
    /// `rv observe on` let a stop rvd still sent run: rvd ran out of time
    /// or could not read the call, so it never finished checking it.
    case unchecked
}

/// One hook stop rvd caused, as doctor shows it.
public struct DoctorMiss: Equatable, Sendable {
    /// Local wall-clock time, `14:40`.
    public var time: String
    public var kind: DoctorMissKind
    /// How long the hook waited before it stopped the command.
    public var waitedMs: Int?
    /// True when `rv observe on` let the command run instead of stopping it.
    public var ran: Bool

    public init(time: String, kind: DoctorMissKind, waitedMs: Int? = nil, ran: Bool = false) {
        self.time = time
        self.kind = kind
        self.waitedMs = waitedMs
        self.ran = ran
    }
}

/// The rvd processes for this user, and its socket.
public struct DoctorRvdInstances: Equatable, Sendable {
    /// Every running rvd of this user.
    public var pids: [Int32]
    /// The one that answers on rv's socket, when rv could tell.
    public var servingPid: Int32?
    /// rv's socket path when it exists but nothing answers on it.
    public var staleSocket: String?

    public init(pids: [Int32], servingPid: Int32? = nil, staleSocket: String? = nil) {
        self.pids = pids.sorted()
        self.servingPid = servingPid
        self.staleSocket = staleSocket
    }

    /// The rvds one yes stops before the restart: all but the one that
    /// answers; every one when none answers and there is more than one or
    /// the socket is stale (none of them is serving hooks).
    public var toStop: [Int32] {
        if let servingPid, pids.contains(servingPid) { return pids.filter { $0 != servingPid } }
        return pids.count > 1 || staleSocket != nil ? pids : []
    }

    /// Two rvds, or a socket no rvd owns.
    public var needsFix: Bool { pids.count > 1 || staleSocket != nil }
}

/// What one yes does about rvd's speed: restart it, or first stop the
/// extra rvds and remove a stale socket, then restart. Neither turns a
/// rule off or relaxes anything: a restarted rvd guards as before.
public enum DoctorSpeedRepair: Equatable, Sendable {
    case restart
    case cleanup(stop: [Int32], socket: String?)

    /// `Restart rvd`; `Stop the extra rvd, remove the stale socket and restart rvd`.
    public var action: String {
        switch self {
        case .restart:
            return "Restart rvd"
        case .cleanup(let stop, let socket):
            var parts: [String] = []
            if stop.isEmpty == false { parts.append(stop.count == 1 ? "stop the extra rvd" : "stop \(stop.count) extra rvds") }
            if socket != nil { parts.append("remove the stale socket") }
            parts.append("restart rvd")
            let joined = parts.count > 1
                ? parts.dropLast().joined(separator: ", ") + " and " + (parts.last ?? "")
                : parts.joined()
            return joined.prefix(1).uppercased() + joined.dropFirst()
        }
    }
}

/// How fast rvd answers hooks, and what the hooks noted when it did not.
public struct DoctorSpeedView: Equatable, Sendable {
    /// The timed check; nil when doctor did not time rvd (it was down).
    public var timing: DoctorSpeedTiming?
    /// Today's hook stops rvd caused, oldest first.
    public var missesToday: [DoctorMiss]
    /// A stop rvd caused in the last hour: it still needs the person.
    public var recentMiss: Bool
    /// The rvd processes and socket, when doctor looked.
    public var instances: DoctorRvdInstances?

    public init(
        timing: DoctorSpeedTiming?, missesToday: [DoctorMiss] = [], recentMiss: Bool = false,
        instances: DoctorRvdInstances? = nil
    ) {
        self.timing = timing
        self.missesToday = missesToday
        self.recentMiss = recentMiss
        self.instances = instances
    }

    public var isSlow: Bool { timing?.isSlow == true }

    /// Healthy: not slow now, no stop in the last hour, one rvd and no
    /// stale socket.
    public var isHealthy: Bool {
        isSlow == false && recentMiss == false && instances?.needsFix != true
    }

    /// The one-yes fix, or nil when there is nothing to fix.
    public var repair: DoctorSpeedRepair? {
        if let instances, instances.needsFix {
            return .cleanup(stop: instances.toStop, socket: instances.staleSocket)
        }
        // 19 Dec: a restart was offered for misses from before an install
        // while rvd answered 20 of 20 under 20 ms. A fast rvd is not
        // restarted for the past (the keeper's rule too); the misses stay a
        // finding.
        return isSlow ? .restart : nil
    }

    /// The rvd row's words after `running`: `answers in 9 ms`, or `slow`
    /// with what it cost (`3 agent commands stopped today`).
    public var rowDetail: String? {
        guard let timing else { return nil }
        if timing.isSlow {
            let stopped = missesToday.filter { $0.ran == false }.count
            if stopped > 0 { return "\(DoctorSpeedWords.commands(stopped)) stopped today" }
            let ran = missesToday.count
            if ran > 0 { return "\(DoctorSpeedWords.commands(ran)) ran unchecked today" }
            if let median = timing.medianMs, let slowest = timing.slowestMs {
                return "answers in \(DoctorSpeedWords.duration(ms: median)), slowest \(DoctorSpeedWords.duration(ms: slowest))"
            }
            return "didn't answer \(timing.unanswered) timed checks"
        }
        return timing.medianMs.map { "answers in \(DoctorSpeedWords.duration(ms: $0))" }
    }

    /// One line per thing that needs the person.
    public struct Finding: Equatable, Sendable {
        public var id: String
        public var fail: Bool
        public var what: String
        public var body: [String]

        public init(id: String, fail: Bool, what: String, body: [String] = []) {
            self.id = id
            self.fail = fail
            self.what = what
            self.body = body
        }
    }

    public var findings: [Finding] {
        var out: [Finding] = []
        if let instances, instances.needsFix {
            if instances.pids.count > 1 {
                let pids = instances.pids.map(String.init).joined(separator: ", ")
                out.append(Finding(
                    id: "rvd-two", fail: true,
                    what: instances.pids.count == 2 ? "Two rvds are running" : "\(instances.pids.count) rvds are running",
                    body: ["pids \(pids). Hooks may reach one that isn't answering."]))
            }
            if let socket = instances.staleSocket {
                out.append(Finding(
                    id: "rvd-stale-socket", fail: true, what: "rvd's socket is stale",
                    body: ["\(socket) exists, but no rvd answers on it."]))
            }
        }
        if let timing, timing.isSlow {
            var body: [String] = []
            if let median = timing.medianMs, let slowest = timing.slowestMs {
                body.append("\(timing.answeredLine) · middle \(DoctorSpeedWords.duration(ms: median)), "
                    + "slowest \(DoctorSpeedWords.duration(ms: slowest)) · hooks wait \(DoctorSpeedWords.duration(ms: DoctorSpeedTiming.hookBudgetMs))")
            } else {
                body.append("none of \(timing.sent) timed checks answered")
            }
            out.append(Finding(id: "rvd-slow", fail: true, what: "rvd is slow", body: body))
        }
        // Every miss today is one finding, and only while one is recent
        // (the last hour): older ones are a grey line under the rvd row
        // (`missedLine`). 18 Dec: three red findings, most from rvd being
        // stopped on purpose, read as three problems on a working Mac.
        if recentMiss, missesToday.isEmpty == false {
            let allRan = missesToday.allSatisfy(\.ran)
            out.append(Finding(
                id: "rvd-misses", fail: allRan == false,
                what: DoctorSpeedWords.missedLine(missesToday), body: [DoctorSpeedWords.missedDetail(missesToday)]))
        }
        return out
    }
}

/// The words doctor's speed check prints.
public enum DoctorSpeedWords {
    /// `9 ms`, `412 ms`, `6.1s`, `14s`.
    public static func duration(ms: Int) -> String {
        if ms < 1_000 { return "\(ms) ms" }
        if ms < 10_000 {
            let tenths = (ms + 50) / 100
            return "\(tenths / 10).\(tenths % 10)s"
        }
        return "\((ms + 500) / 1_000)s"
    }

    /// `1 agent command`, `3 agent commands`.
    public static func commands(_ count: Int) -> String {
        count == 1 ? "1 agent command" : "\(count) agent commands"
    }

    /// `rvd missed 36 agent commands today, so they were stopped`, or
    /// `…; rv is observing, so they ran` when observe let all of them run.
    public static func missedLine(_ misses: [DoctorMiss]) -> String {
        let count = misses.count
        let what = count == 1 ? "1 agent command" : "\(count) agent commands"
        if misses.allSatisfy(\.ran) {
            return "rvd missed \(what) today; rv is observing, so \(count == 1 ? "it" : "they") ran"
        }
        return "rvd missed \(what) today, so \(count == 1 ? "it was" : "they were") stopped"
    }

    /// `22 too slow, 8 not running, 6 it still tried to stop · last at 03:05`.
    public static func missedDetail(_ misses: [DoctorMiss]) -> String {
        let words: [(DoctorMissKind, String)] = [
            (.slow, "too slow"), (.down, "not running"), (.untrusted, "not trusted"), (.unchecked, "it still tried to stop"),
        ]
        let parts = words.compactMap { kind, word -> String? in
            let n = misses.filter { $0.kind == kind }.count
            return n == 0 ? nil : "\(n) \(word)"
        }
        return (parts.count > 1 ? parts.joined(separator: ", ") + " · " : "") + "last at " + (misses.last?.time ?? "")
    }

    /// The grey line under the rvd row for misses earlier today that need
    /// nothing now: `missed 36 earlier today, last at 03:05`.
    public static func earlierLine(_ misses: [DoctorMiss]) -> String {
        "missed \(misses.count) earlier today, last at \(misses.last?.time ?? "")"
    }

    /// `14:40, 14:41 and 14:52`; past six, the first five and `+3 more`.
    public static func times(_ times: [String]) -> String {
        if times.count > 6 { return times.prefix(5).joined(separator: ", ") + " +\(times.count - 5) more" }
        if times.count < 2 { return times.joined() }
        return times.dropLast().joined(separator: ", ") + " and " + (times.last ?? "")
    }
}
