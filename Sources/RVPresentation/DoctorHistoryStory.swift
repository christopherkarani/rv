import RVDomain

/// One thing that broke and who fixed it (`rv doctor history`): the event
/// that opened it (`broke`, or `needs-you` for one the keeper can't fix),
/// the one that closed it (`healed`, `fixed-by-you`), and what it cost.
public struct DoctorHistoryStory: Equatable, Sendable {
    public var check: String
    public var opened: DoctorHistoryEvent?
    public var closed: DoctorHistoryEvent?
    /// The keeper said it can't fix this, and nothing has since.
    public var waits: Bool
    /// `3 commands stopped`, when rv knows.
    public var cost: String?

    public init(
        check: String, opened: DoctorHistoryEvent?, closed: DoctorHistoryEvent? = nil, waits: Bool = false,
        cost: String? = nil
    ) {
        self.check = check
        self.opened = opened
        self.closed = closed
        self.waits = waits
        self.cost = cost
    }

    /// When it started.
    public var at: Int64 { opened?.at ?? closed?.at ?? 0 }
    public var healedByRV: Bool { closed?.kind == .healed }
    public var fixedByYou: Bool { closed?.kind == .fixedByYou }
}

/// The week in one line: `3 things broke, rv fixed all 3 itself`.
public struct DoctorWeekSummary: Equatable, Sendable {
    public var broke: Int
    public var healedByRV: Int
    public var fixedByYou: Int
    public var waiting: Int

    public init(broke: Int, healedByRV: Int, fixedByYou: Int, waiting: Int) {
        self.broke = broke
        self.healedByRV = healedByRV
        self.fixedByYou = fixedByYou
        self.waiting = waiting
    }

    /// `3 things broke, rv fixed all 3 itself`; `2 things broke, rv fixed 1
    /// itself, 1 waits on you`; `1 thing broke, you fixed it`.
    public var line: String {
        let things = broke == 1 ? "1 thing broke" : "\(broke) things broke"
        var parts = [things]
        if healedByRV > 0 {
            if healedByRV == broke {
                parts.append(broke == 1 ? "rv fixed it itself" : "rv fixed all \(broke) itself")
            } else {
                parts.append("rv fixed \(healedByRV) itself")
            }
        }
        if fixedByYou > 0 {
            parts.append(fixedByYou == broke ? (broke == 1 ? "you fixed it" : "you fixed all \(broke)")
                : "you fixed \(fixedByYou)")
        }
        if waiting > 0 { parts.append(waiting == 1 ? "1 waits on you" : "\(waiting) wait on you") }
        return parts.joined(separator: ", ")
    }

    /// `history`'s header tail: `3 things broke, all fixed`.
    public var header: String {
        guard broke > 0 else { return "nothing broke" }
        let things = broke == 1 ? "1 thing broke" : "\(broke) things broke"
        let open = broke - healedByRV - fixedByYou
        if open == 0 { return things + (broke == 1 ? ", fixed" : ", all fixed") }
        if waiting > 0 { return things + ", " + (waiting == 1 ? "1 waits on you" : "\(waiting) wait on you") }
        return things + ", \(open) not fixed yet"
    }
}

/// One `Since you last looked:` line in bare `rv`.
public struct DoctorSinceLine: Equatable, Sendable {
    public var healed: Bool
    /// `Put Claude Code's hook back`, `Codex lost rv's hook`.
    public var head: String
    public var at: Int64
    /// `its settings file was rewritten · proved`.
    public var detail: String?

    public init(healed: Bool, head: String, at: Int64, detail: String?) {
        self.healed = healed
        self.head = head
        self.at = at
        self.detail = detail
    }
}

/// History events in, stories out. Pure.
public enum DoctorHistoryStories {
    /// How long before a break a stopped command still counts toward it.
    public static let costLead: Int64 = 15 * 60

    /// The stories in `events`, oldest first. A `broke` while the same
    /// check's story is open is the same story; a `needs-you` marks it
    /// waiting; `healed` or `fixed-by-you` closes it. `stops` (the times of
    /// hook stops rvd caused) cost the rvd stories that have no cost.
    public static func stories(_ events: [DoctorHistoryEvent], stops: [Int64] = []) -> [DoctorHistoryStory] {
        var stories: [DoctorHistoryStory] = []
        var open: [String: Int] = [:]
        for event in events.sorted(by: { $0.at < $1.at }) {
            switch event.kind {
            case .broke, .needsYou:
                if let index = open[event.check] {
                    if event.kind == .needsYou { stories[index].waits = true }
                    if stories[index].cost == nil { stories[index].cost = event.cost }
                    continue
                }
                open[event.check] = stories.count
                stories.append(DoctorHistoryStory(
                    check: event.check, opened: event, waits: event.kind == .needsYou, cost: event.cost))
            case .healed, .fixedByYou:
                if let index = open.removeValue(forKey: event.check) {
                    stories[index].closed = event
                    stories[index].waits = false
                    if stories[index].cost == nil { stories[index].cost = event.cost }
                } else {
                    stories.append(DoctorHistoryStory(check: event.check, opened: nil, closed: event, cost: event.cost))
                }
            }
        }
        return stories.map { story in
            guard story.cost == nil, story.check.hasPrefix("rvd") else { return story }
            var costed = story
            let from = story.at - costLead
            let to = (story.closed?.at ?? story.at) + 60
            let count = stops.filter { $0 >= from && $0 <= to }.count
            if count > 0 { costed.cost = count == 1 ? "1 command stopped" : "\(count) commands stopped" }
            return costed
        }
    }

    /// The week's line; nil when nothing broke.
    public static func week(_ stories: [DoctorHistoryStory]) -> DoctorWeekSummary? {
        let broke = stories.filter { $0.opened != nil }
        guard broke.isEmpty == false else { return nil }
        return DoctorWeekSummary(
            broke: broke.count, healedByRV: broke.filter(\.healedByRV).count,
            fixedByYou: broke.filter(\.fixedByYou).count,
            waiting: broke.filter { $0.closed == nil && $0.waits }.count)
    }

    /// Bare `rv`'s `Since you last looked:` lines: what rv healed, and what
    /// started waiting on the person, after `lastSeen` (everything when
    /// nil); the newest `limit`, oldest first.
    public static func since(_ stories: [DoctorHistoryStory], lastSeen: Int64?, limit: Int = 3) -> [DoctorSinceLine] {
        let after = lastSeen ?? Int64.min
        var lines: [DoctorSinceLine] = []
        for story in stories {
            if let closed = story.closed, closed.kind == .healed, closed.at > after {
                let detail = [story.opened?.why, closed.why].compactMap { $0 }.joined(separator: " · ")
                lines.append(DoctorSinceLine(
                    healed: true, head: closed.head, at: closed.at, detail: detail.isEmpty ? nil : detail))
            } else if story.closed == nil, story.waits, let opened = story.opened, opened.at > after {
                lines.append(DoctorSinceLine(healed: false, head: opened.head, at: opened.at, detail: "waits on you"))
            }
        }
        return Array(lines.sorted { $0.at < $1.at }.suffix(limit))
    }
}
