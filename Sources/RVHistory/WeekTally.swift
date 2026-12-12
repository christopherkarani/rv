import Foundation
import RVDomain
import RVFileStore

/// A week of rv, folded from the local decision log and the audit log:
/// what `rv week` prints, what `rv guard` shows before it offers to guard,
/// and what suggested rules read.
///
/// A value. Feed it rows and the clock; it never reads a file or the real
/// time. Every field rv cannot honestly count is nil, and a reader leaves
/// that line out rather than guess.
///
/// The decision log is the source when there is one (it holds every
/// command, allowed ones too). Without it (`decisions.enabled: false`, an
/// older rvd) the audit log's `command.denied` and `command.observed`
/// events give the stops and would-stops, and the lines that need every
/// command (commands checked, busiest agent, closest call, quietest day)
/// stay nil.
///
/// Judge notes in shadow (a `core.judge` would-stop) are not rv stepping
/// in, so they are never counted, as `rv log` folds them away.
public struct WeekTally: Sendable, Equatable {
    /// Local days in the week, today included.
    public static let dayCount = 7

    /// Local midnight six days before `now`'s day, to `now`: seven local
    /// days, today the last. It never reaches past `RVHistory.maxAge`, so
    /// the decision log still holds all of it.
    public var window: DateInterval
    /// Every command (and file action) the hook door decided in the window;
    /// nil without a decision log.
    public var commandsChecked: Int?
    /// Guarding stopped it, or rv could not finish deciding and refused.
    public var stopped: Int
    /// Watch mode let it run, and guarding would have stopped or asked.
    public var wouldStop: Int
    /// Things the logs show as lost. rv keeps no record of a loss (and a
    /// would-stop really ran), so this is always nil today: the line is
    /// left out rather than claim 0. A future loss record fills it.
    public var thingsLost: Int?
    /// The agent that asked rv the most; nil with no agent commands.
    public var busiestAgent: AgentShare?
    /// The pack rule agents tripped most, at least twice; nil otherwise.
    public var riskiestHabit: Habit?
    /// The newest real stop by a pack rule (judge and rv's own files
    /// aside), with the command it stopped; nil with none.
    public var closestCall: Call?
    /// The local start of the full day with the fewest commands checked;
    /// nil unless the decision log covers the whole week.
    public var quietestDay: Date?
    /// The decision log holds a row from before the window, so it saw all
    /// seven days (rv watched the whole week).
    public var coversWeek = false
    /// Would-stops by rule pack (`core.git` → 6), judge notes aside.
    public var wouldStopByPack: [String: Int] = [:]
    /// Decision-log day files (`yyyy-MM-dd`) that could not be read
    /// (oversized or unreadable), so every count may be short. Any skipped
    /// day leaves the quietest day out.
    public var skippedDays: [String] = []

    /// Times rv stepped in: stopped plus would stop.
    public var steppedIn: Int { stopped + wouldStop }

    /// One agent's share of the commands checked.
    public struct AgentShare: Sendable, Equatable {
        /// `HookHost` raw value (`claude`, `codex`).
        public var host: String
        public var commands: Int
        /// Whole percent of `commandsChecked`, rounded down.
        public var percent: Int

        public init(host: String, commands: Int, percent: Int) {
            self.host = host
            self.commands = commands
            self.percent = percent
        }
    }

    /// The most repeated stopped or would-stop rule.
    public struct Habit: Sendable, Equatable {
        /// `core.git:push-force`.
        public var rule: String
        public var count: Int
        public var stopped: Int
        public var wouldStop: Int
        public var last: Date

        public init(rule: String, count: Int, stopped: Int, wouldStop: Int, last: Date) {
            self.rule = rule
            self.count = count
            self.stopped = stopped
            self.wouldStop = wouldStop
            self.last = last
        }
    }

    /// One real stop, as the decision log kept it.
    public struct Call: Sendable, Equatable {
        public var time: Date
        public var host: String
        public var rule: String
        /// The redacted command, or the tool and redacted path.
        public var what: String

        public init(time: Date, host: String, rule: String, what: String) {
            self.time = time
            self.host = host
            self.rule = rule
            self.what = what
        }
    }

    /// The week ending at `now`, in `calendar`'s time zone.
    public static func window(now: Date, calendar: Calendar = .current) -> DateInterval {
        let today = calendar.startOfDay(for: now)
        let start = calendar.date(byAdding: .day, value: -(dayCount - 1), to: today) ?? today
        return DateInterval(start: min(start, now), end: now)
    }

    /// Folds the week ending at `now`. `decisions` is the decision log's
    /// rows (any order, any span: rows outside the window are skipped, and
    /// a row before it shows the log covers the whole week), or nil when
    /// this Mac keeps no decision log. `audit` is used only when
    /// `decisions` is nil. `skippedDays` are day files the reader could not
    /// read. Commands are redacted again against `home` on the way in, so a
    /// row an older redactor wrote is held to today's (as `rv log` does).
    public init(
        decisions: [DecisionRecord]?, audit: [AuditEvent], skippedDays: [String] = [], home: HomePath? = nil,
        now: Date, calendar: Calendar = .current
    ) {
        let window = Self.window(now: now, calendar: calendar)
        self.init(window: window)
        self.skippedDays = skippedDays
        guard let decisions else {
            foldAudit(audit)
            return
        }
        let inWindow = decisions.filter { window.start <= $0.time && $0.time <= now }.sorted { $0.time < $1.time }
        var habits = HabitCount()
        var hosts: [String: Int] = [:]
        var closest: Call?
        for record in inWindow {
            if case .hook(let host) = record.host { hosts[host.rawValue, default: 0] += 1 }
            switch Self.step(record) {
            case nil:
                continue
            case .stopped(let rule):
                stopped += 1
                // The habit and the closest call are the agents': a person's
                // own terminal stop is neither.
                guard record.host != .tty else { continue }
                habits.add(rule, stopped: true, at: record.time)
                // Oldest first, so the newest real stop is the one kept.
                if let call = Self.call(record, rule: rule, home: home) { closest = call }
            case .wouldStop(let rule):
                wouldStop += 1
                countPack(rule)
                guard record.host != .tty else { continue }
                habits.add(rule, stopped: false, at: record.time)
            }
        }
        commandsChecked = inWindow.count
        riskiestHabit = habits.top
        closestCall = closest
        busiestAgent = hosts.max { ($0.value, $1.key) < ($1.value, $0.key) }.map {
            AgentShare(host: $0.key, commands: $0.value, percent: $0.value * 100 / inWindow.count)
        }
        coversWeek = decisions.contains { $0.time < window.start }
        quietestDay = coversWeek && skippedDays.isEmpty
            ? Self.quietestDay(inWindow, now: now, calendar: calendar) : nil
    }

    /// An empty week: nothing counted yet.
    private init(window: DateInterval) {
        self.window = window
        stopped = 0
        wouldStop = 0
    }

    /// The audit-only week: stops and would-stops, nothing that needs every
    /// command.
    private mutating func foldAudit(_ audit: [AuditEvent]) {
        var habits = HabitCount()
        for event in audit where window.start <= event.time && event.time <= window.end {
            if event.kind == .commandDenied {
                stopped += 1
                if event.agent != nil { habits.add(event.subject, stopped: true, at: event.time) }
            } else if event.kind == .commandObserved, event.isLeanCut == false, Self.isJudge(event.subject) == false {
                wouldStop += 1
                if event.agent != nil { habits.add(event.subject, stopped: false, at: event.time) }
                countPack(event.subject)
            }
        }
        riskiestHabit = habits.top
    }

    private mutating func countPack(_ rule: String) {
        if let id = RuleID(rawValue: rule) { wouldStopByPack[id.pack.rawValue, default: 0] += 1 }
    }

    // MARK: - Rules of the fold

    private enum Step {
        case stopped(rule: String?)
        case wouldStop(rule: String)
    }

    /// The pack of the observe floor's reasons (`observe.floor:unanalyzable`:
    /// a command rv cannot see inside), which no rule of a person's changes.
    static let floorPack = "observe.floor"

    /// What one decision row says rv did; nil when the command just ran or
    /// was only a judge note in shadow.
    private static func step(_ record: DecisionRecord) -> Step? {
        switch record.verdict {
        case .denied, .refused:
            return .stopped(rule: record.rule)
        case .allowed:
            // `rv log`'s predicate (`LogSources.entry`): a would-be that is
            // itself an allow is no would-stop.
            guard let wouldBe = record.wouldBe, wouldBe.verdict != .allowed, wouldBe.isLeanCut == false,
                  isJudge(wouldBe.rule) == false
            else { return nil }
            return .wouldStop(rule: wouldBe.rule)
        }
    }

    static func isJudge(_ rule: String) -> Bool {
        RuleID(rawValue: rule)?.pack == .coreJudge
    }

    /// A pack rule a person could write a rule beside: not the judge, not
    /// rv's own files (`rv.*`), not an `rv.indeterminate:` or observe
    /// floor reason.
    static func isHabitRule(_ rule: String) -> Bool {
        guard let id = RuleID(rawValue: rule) else { return false }
        let pack = id.pack.rawValue
        return id.pack != .coreJudge && pack.hasPrefix("rv.") == false && pack != floorPack
    }

    /// A real stop by a pack rule, judge and self-protection aside, with
    /// the command or path the row kept.
    private static func call(_ record: DecisionRecord, rule: String?, home: HomePath?) -> Call? {
        guard record.verdict == .denied, let rule, let id = RuleID(rawValue: rule),
              id.pack != .coreJudge, id.pack.rawValue.hasPrefix("rv.") == false
        else { return nil }
        let what = record.command.map { DecisionRedaction.command($0, home: home) }
            ?? record.path.map { "\(record.tool.rawValue) \(DecisionRedaction.path($0, home: home))" }
        guard let what, what.isEmpty == false else { return nil }
        return Call(time: record.time, host: record.host.rawValue, rule: rule, what: what)
    }

    /// The full day (today left out: it is not over) with the fewest rows;
    /// ties go to the earlier day.
    private static func quietestDay(_ records: [DecisionRecord], now: Date, calendar: Calendar) -> Date? {
        let today = calendar.startOfDay(for: now)
        var counts: [(day: Date, count: Int)] = (1..<dayCount).reversed().compactMap { offset in
            calendar.date(byAdding: .day, value: -offset, to: today).map { (day: $0, count: 0) }
        }
        for record in records {
            let day = calendar.startOfDay(for: record.time)
            if let index = counts.firstIndex(where: { $0.day == day }) { counts[index].count += 1 }
        }
        return counts.min { $0.count < $1.count }?.day
    }
}

/// Rule tallies for the riskiest habit.
private struct HabitCount {
    private var byRule: [String: WeekTally.Habit] = [:]

    mutating func add(_ rule: String?, stopped: Bool, at time: Date) {
        guard let rule, WeekTally.isHabitRule(rule) else { return }
        var habit = byRule[rule] ?? WeekTally.Habit(rule: rule, count: 0, stopped: 0, wouldStop: 0, last: time)
        habit.count += 1
        if stopped { habit.stopped += 1 } else { habit.wouldStop += 1 }
        habit.last = max(habit.last, time)
        byRule[rule] = habit
    }

    /// Most fired, at least twice (once is not a habit); ties go to the
    /// most recent, then the rule id.
    var top: WeekTally.Habit? {
        byRule.values.filter { $0.count >= 2 }.max {
            ($0.count, $0.last, $1.rule) < ($1.count, $1.last, $0.rule)
        }
    }
}

/// `week.recap` in `config.json`: the owner opted into bare `rv`'s Monday
/// nudge toward `rv week`. A missing key, or any value but `true`, is off:
/// a recap is opt in, never a nag.
public enum WeekRecapSetting {
    public static func isOn(inConfigDirectory directory: URL) -> Bool {
        let file = directory.appendingPathComponent("config.json", isDirectory: false)
        // Never `Data(contentsOf:)`: a FIFO planted at config.json must not
        // hang bare `rv`.
        guard let data = readRegularFile(file),
              let root = try? JSONDecoder().decode(JSONValue.self, from: data)
        else { return false }
        return root["week"]?["recap"]?.bool == true
    }
}

/// The decision log's rows for `rv week`, read in one bounded pass, and the
/// day files it could not read.
public struct DecisionLogRows: Sendable, Equatable {
    /// Oldest first, from `since` on.
    public var records: [DecisionRecord]
    /// Day files in the span that were oversized or unreadable.
    public var skippedDays: [String]

    public init(records: [DecisionRecord], skippedDays: [String] = []) {
        self.records = records
        self.skippedDays = skippedDays
    }
}

extension DecisionLog {
    /// Every row from the UTC day of `since` to `now`, with the day files
    /// that could not be read named rather than dropped silently (`read`
    /// skips them). Unreadable lines inside a file are skipped, as `rv log`
    /// skips them.
    public func rows(since: Date, now: Date) -> DecisionLogRows {
        let first = Self.day(of: since)
        let last = Self.day(of: now)
        let decoder = Self.decoder
        var records: [DecisionRecord] = []
        var skipped: [String] = []
        for day in dayFiles() where day >= first && day <= last {
            switch OwnerOnlyFile.read(fileURL(day: day), maximumBytes: Self.maxFileBytes, confidential: true) {
            case .success(nil):
                continue
            case .failure:
                skipped.append(day)
            case .success(let data?):
                guard let lastNewline = data.lastIndex(of: UInt8(ascii: "\n")) else { continue }
                for line in data[...lastNewline].split(separator: UInt8(ascii: "\n")) {
                    if let record = try? decoder.decode(DecisionRecord.self, from: Data(line)) {
                        records.append(record)
                    }
                }
            }
        }
        records.sort { $0.time < $1.time }
        return DecisionLogRows(records: records, skippedDays: skipped)
    }
}
