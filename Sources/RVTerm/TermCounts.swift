import Foundation

/// The numbers rv term shows, from one place, so Glance's headline, its
/// strip, Stream's filter row and the run page never disagree. A count is
/// labelled by its window: "Today" or "Last 30 minutes".
///
///     Today   279 commands · ✕ 2 stopped · ◐ 9 would stop · ↶ 14 ran with a copy
public struct TermCounts: Equatable, Sendable {
    /// Commands agents ran: the ones rv checked on this Mac (nil when rvd
    /// keeps no decision log, so no wrong zero shows) plus box commands
    /// from the agents' own logs.
    public var commands: Int?
    /// ✕ rv stopped it: a command on this Mac, or something at a box's edge
    /// (a key it doesn't hold, an upload, a blocked site).
    public var stopped = 0
    /// ◐ guarding would have stopped it; observe mode let it run.
    public var wouldStop = 0
    /// ↶ rv kept a copy, then let it run (`rv undo` brings it back).
    public var copied = 0
    /// Of `stopped`, the ones at a box's edge (a key, an upload, a site),
    /// which `rv status` doesn't count: said, so the two can be squared.
    public var atEdge = 0

    public init(commands: Int? = nil, stopped: Int = 0, wouldStop: Int = 0, copied: Int = 0, atEdge: Int = 0) {
        self.commands = commands
        self.stopped = stopped
        self.wouldStop = wouldStop
        self.copied = copied
        self.atEdge = atEdge
    }

    /// The longest form that fits `width`: every word, then shorter words,
    /// then the marks alone. Never cut mid-word.
    public func spans(fitting width: Int) -> [TermSpan] {
        for form in [Form.full, .medium, .compact, .short] {
            let spans = spans(form)
            if TermScreen.length(spans) <= width { return spans }
        }
        return spans(.short)
    }

    /// full: every word; medium: short words; compact: ◐ and ↶ as marks
    /// and numbers, ✕ keeps "stopped" and its box-edge note; short: marks.
    enum Form { case full, medium, compact, short }

    /// `279 commands · ✕ 2 stopped · ◐ 9 would stop · ↶ 14 ran with a copy`.
    /// ◐ and ↶ show only when there are some; ✕ always shows, so "0
    /// stopped" can reassure. `short` drops the words after the marks.
    public func spans(short: Bool = false) -> [TermSpan] { spans(short ? .short : .full) }

    func spans(_ form: Form) -> [TermSpan] {
        let short = form == .short
        let compact = form == .compact
        let medium = form == .medium || compact
        var out: [TermSpan] = []
        func dot() { if !out.isEmpty { out.append(TermSpan(short ? "  " : medium ? " · " : "  ·  ", .ghost)) } }
        if let commands {
            out.append(TermSpan(TermScreen.format(commands) + (short ? "" : medium ? " cmds" : commands == 1 ? " command" : " commands"), .soft))
        }
        dot()
        out.append(TermSpan("✕ \(TermScreen.format(stopped))" + (short ? "" : " stopped"), stopped > 0 ? .stop : .ghost))
        if !short, atEdge > 0 {
            let all = atEdge == stopped
            let note = medium ? (all ? " (box edge)" : " (\(TermScreen.format(atEdge)) at box edge)")
                : (all ? " (at a box's edge)" : " (\(TermScreen.format(atEdge)) at a box's edge)")
            out.append(TermSpan(note, .mute))
        }
        if wouldStop > 0 {
            dot()
            out.append(TermSpan("◐ \(TermScreen.format(wouldStop))" + (short || compact ? "" : " would stop"), .watch))
        }
        if copied > 0 {
            dot()
            out.append(TermSpan("↶ \(TermScreen.format(copied))" + (short || compact ? "" : medium ? " copied" : " ran with a copy"), .back))
        }
        return out
    }
}

extension TermState {
    /// Today's counts. Box-edge refusals count as stopped; under guard a
    /// would-ask ran with a copy (↶), and watching every would-stop is ◐.
    public var today: TermCounts {
        let day = calendar.startOfDay(for: now)
        let boxCommands = boxRows.filter { $0.time >= day && $0.time <= now }.count
        let boxStops = runLedger.wall.byOwner.values.joined()
            .filter { $0.verdict == .stopped && $0.time >= day && $0.time <= now }.count
        let copied = mode == .guarding ? tally.askedToday : 0
        return TermCounts(
            commands: checkedToday.map { $0 + boxCommands },
            stopped: tally.stoppedToday + boxStops,
            wouldStop: max(0, tally.watchedToday - copied),
            copied: copied,
            atEdge: boxStops)
    }

    /// The last 30 minutes, from the same rows the strip draws, so the
    /// strip's marks add up to its numbers.
    public var lastHalfHour: TermCounts {
        let rows = TermActivity.rows(self)
        let box = TermActivity.boxCommands(self)
        return TermCounts(
            commands: rows.filter { $0.run == nil }.count + box.count,
            stopped: rows.filter { $0.event == .stopped }.count,
            wouldStop: rows.filter { $0.event == .wouldStop && !$0.copied }.count,
            copied: rows.filter { $0.event == .wouldStop && $0.copied }.count)
    }

    /// Runs numbered like `rv log`: 1 is the newest, by start.
    public var runNumbers: [String: Int] {
        let ordered = runs.sorted { $0.facts.started > $1.facts.started }
        var out: [String: Int] = [:]
        for (index, run) in ordered.enumerated() { out[run.id] = index + 1 }
        return out
    }

    /// `run 3`, or the short id when the run isn't numbered.
    public func runName(_ run: TermRun) -> String {
        runNumbers[run.id].map { "run \($0)" } ?? "run \(run.id)"
    }
}
