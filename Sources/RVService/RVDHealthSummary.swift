import Foundation
import RVDomain

/// What `RVDHealthLog` says about one window of time: how often rvd was
/// down, stalled or slow. `rv doctor` prints `line`.
public struct RVDHealthSummary: Equatable, Sendable {
    /// rvd starts in the window.
    public var starts = 0
    /// Starts whose previous run ended without an orderly stop (crash, kill).
    public var uncleanEnds = 0
    /// Times rvd stopped answering long enough that it restarted itself.
    public var hangExits = 0
    /// Times rvd answered, but late (`RVDStallGuard.reportAfter` or more).
    public var stalls = 0
    public var longestStallMs = 0
    /// Owner restarts (`rv service restart`, `rv setup`).
    public var ownerRestarts = 0
    /// Answered calls and how many took over a second.
    public var calls = 0
    public var slowCalls = 0
    /// The worst one-minute p95 in the window.
    public var worstP95Ms = 0
    /// Lower bound on the time no call could be answered: gaps after
    /// unclean ends, startup crash-loop waits, start-to-serving, hangs.
    public var downSeconds = 0

    public init() {}

    public static func make(_ events: [RVDHealthEvent], since: Date) -> RVDHealthSummary {
        var summary = RVDHealthSummary()
        // Down time is the union of these spans, so overlapping ones count
        // once (18 Dec: kill tests read as 58 min unanswered; it was ~11).
        // A crash-loop wait is inside start-to-serving, so it adds nothing
        // of its own: a wait cut short by a kill ends at the next start's
        // gap instead.
        var down: [(Date, Date)] = []
        for event in events where event.at >= since {
            switch event.event {
            case .start:
                summary.starts += 1
                if event.previous == .unclean {
                    summary.uncleanEnds += 1
                    down.append((event.at.addingTimeInterval(-Double(max(0, event.goneSeconds ?? 0))), event.at))
                }
            case .backoffWait:
                break
            case .serving:
                down.append((event.at.addingTimeInterval(-Double(max(0, event.ms ?? 0)) / 1000), event.at))
            case .stop:
                break
            case .stall:
                summary.stalls += 1
                summary.longestStallMs = max(summary.longestStallMs, event.ms ?? 0)
            case .hangExit:
                summary.hangExits += 1
                down.append((event.at.addingTimeInterval(-Double(max(0, event.ms ?? 0)) / 1000), event.at))
            case .calls:
                summary.calls += max(0, event.count ?? 0)
                summary.slowCalls += max(0, event.slow ?? 0)
                summary.worstP95Ms = max(summary.worstP95Ms, event.p95 ?? 0)
            case .ownerRestart:
                summary.ownerRestarts += 1
            }
        }
        summary.downSeconds = Int(unionSeconds(down, from: since).rounded(.down))
        return summary
    }

    /// The seconds covered by `spans`, each clipped to start at `from`,
    /// overlapping spans counted once.
    static func unionSeconds(_ spans: [(Date, Date)], from: Date) -> Double {
        var total = 0.0
        var current: (Date, Date)?
        for (start, end) in spans.map({ (max($0.0, from), $0.1) }).filter({ $0.1 > $0.0 }).sorted(by: { $0.0 < $1.0 }) {
            if let open = current, start <= open.1 {
                current = (open.0, max(open.1, end))
            } else {
                if let open = current { total += open.1.timeIntervalSince(open.0) }
                current = (start, end)
            }
        }
        if let open = current { total += open.1.timeIntervalSince(open.0) }
        return total
    }

    /// How the last run ended, judged from the log before this start:
    /// `none` with no earlier event, `clean` after an orderly stop, a hang
    /// exit or an owner restart, otherwise `unclean`. rvd's watchdog thread
    /// runs on while it stops, so its `calls` or `stall` line can follow the
    /// stop: what that rvd wrote before it says how it ended.
    public static func previousRun(_ events: [RVDHealthEvent], currentPID: Int32) -> RVDHealthEvent.Previous {
        let earlier = events.filter { $0.pid != currentPID || $0.event == .ownerRestart }
        guard var last = earlier.last else { return .none }
        if last.isWatchLine, let before = earlier.last(where: { $0.pid == last.pid && $0.isWatchLine == false }) {
            last = before
        }
        return last.endsRunCleanly || last.event == .ownerRestart ? .clean : .unclean
    }

    /// True when nothing in the window suggests rvd was unavailable.
    public var isQuiet: Bool {
        uncleanEnds == 0 && hangExits == 0 && stalls == 0 && downSeconds == 0
    }

    /// One plain line for `rv doctor`, e.g. "1 crash, 2 stalls (longest
    /// 12.0 s), about 40 s down; 1,204 calls, 3 over 1 s".
    public var line: String {
        var parts: [String] = []
        if uncleanEnds > 0 { parts.append(Self.count(uncleanEnds, "unexpected exit")) }
        if hangExits > 0 { parts.append(Self.count(hangExits, "hang") + " (restarted itself)") }
        if stalls > 0 {
            let longest = (Double(longestStallMs) / 1000).formatted(c: "%.1f")
            parts.append(Self.count(stalls, "stall") + " (longest \(longest) s)")
        }
        if ownerRestarts > 0 { parts.append(Self.count(ownerRestarts, "restart") + " by you") }
        if downSeconds > 0 { parts.append("about \(Self.duration(downSeconds)) unanswered") }
        if parts.isEmpty { parts.append("no outages") }
        var text = parts.joined(separator: ", ")
        if calls > 0 {
            text += "; \(calls) calls, \(slowCalls) over 1 s"
        }
        return text
    }

    static func count(_ n: Int, _ noun: String) -> String {
        "\(n) \(noun)\(n == 1 ? "" : "s")"
    }

    static func duration(_ seconds: Int) -> String {
        if seconds < 120 { return "\(seconds) s" }
        if seconds < 7200 { return "\(seconds / 60) min" }
        return "\(seconds / 3600) h"
    }
}
