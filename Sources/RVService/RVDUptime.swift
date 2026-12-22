import Foundation
import RVDomain

/// rvd's answer rate over the last week, for `rv doctor`'s rvd row:
/// `rvd, last 7 days: 99.94% · 2 stalls · 1 self-restart`.
///
/// Answered calls are what rvd counted itself (`RVDHealthLog`'s per-minute
/// `calls` lines); missed calls are what the hooks noted when rvd did not
/// answer them (`HookMissNotes`, `~/.config/rv/hook-misses.jsonl`), since
/// rvd cannot see a call it never got. Uptime is answered over answered
/// plus missed. Pure: the caller reads both files.
public struct RVDUptime: Equatable, Sendable {
    /// The window the line covers.
    public static let window: TimeInterval = 7 * 86_400

    /// Calls rvd answered in the window.
    public var answered = 0
    /// Calls a hook gave up on in the window.
    public var missed = 0
    /// Times rvd answered, but late (`RVDHealthSummary.stalls`).
    public var stalls = 0
    /// Times rvd stopped answering and restarted itself (`hang_exit`).
    public var selfRestarts = 0
    /// Starts after a run that ended without an orderly stop.
    public var unexpectedExits = 0

    public init(answered: Int = 0, missed: Int = 0, stalls: Int = 0, selfRestarts: Int = 0, unexpectedExits: Int = 0) {
        self.answered = answered
        self.missed = missed
        self.stalls = stalls
        self.selfRestarts = selfRestarts
        self.unexpectedExits = unexpectedExits
    }

    /// The week before `now`: health events from then on, and miss notes
    /// from then on up to a minute ahead (the hooks' own clock skew rule,
    /// `HookMissNotes.retain`).
    public static func make(events: [RVDHealthEvent], misses: [HookMissNote], now: Date) -> RVDUptime {
        let since = now.addingTimeInterval(-window)
        let summary = RVDHealthSummary.make(events.filter { $0.at <= now.addingTimeInterval(60) }, since: since)
        let from = Int64(since.timeIntervalSince1970.rounded(.down))
        let until = Int64(now.timeIntervalSince1970.rounded(.down)) + 60
        return RVDUptime(
            answered: summary.calls,
            // A stop rvd sent that `rv observe on` let run was answered.
            missed: misses.filter { $0.at >= from && $0.at <= until && $0.reason != HookMissNote.observeRan }.count,
            stalls: summary.stalls,
            selfRestarts: summary.hangExits,
            unexpectedExits: summary.uncleanEnds
        )
    }

    /// Answered over all calls, 0...1; nil when there were no calls.
    public var ratio: Double? {
        let total = answered + missed
        guard total > 0 else { return nil }
        return Double(answered) / Double(total)
    }

    /// The percentage as shown: `100%` only when no call was missed, else
    /// two decimals rounded down, so a miss never reads as 100.00%.
    public var percentText: String? {
        guard let ratio else { return nil }
        if missed == 0 { return "100%" }
        let hundredths = (ratio * 10_000).rounded(.down) / 100
        return min(hundredths, 99.99).formatted(c: "%.2f") + "%"
    }

    /// One plain line for doctor's rvd row.
    public var line: String {
        guard let percent = percentText else { return "rvd, last 7 days: no calls yet" }
        var parts = [percent]
        if stalls > 0 { parts.append(RVDHealthSummary.count(stalls, "stall")) }
        if selfRestarts > 0 { parts.append(RVDHealthSummary.count(selfRestarts, "self-restart")) }
        if unexpectedExits > 0 { parts.append(RVDHealthSummary.count(unexpectedExits, "unexpected exit")) }
        return "rvd, last 7 days: " + parts.joined(separator: " · ")
    }
}
