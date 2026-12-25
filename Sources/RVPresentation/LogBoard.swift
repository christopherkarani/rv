import Foundation
import RVDomain

/// One hook call as `rv log`'s day board reads it: every call, allowed
/// ones too, so a run can say how many commands it ran. The CLI builds
/// these from rvd's decision log; nothing here reads a file.
public struct LogActivity: Equatable, Sendable {
    public enum Kind: Equatable, Sendable {
        /// It ran, and rv had nothing to say.
        case ran
        /// rv stopped it: it did not run.
        case stopped
        /// rv kept a copy, then let it run (`rv undo` takes it back).
        case copied
        /// Observe mode let it run; guarding would have stopped it.
        case wouldStop
    }

    /// Whose call it was when it was not an agent's.
    public enum Origin: Equatable, Sendable {
        case agent
        /// rv doctor's or setup's own proof (`HookProof`) or timing probe.
        case rvCheck
    }

    public var time: Date
    /// Host raw value (`claude`, `codex`).
    public var agent: String
    public var session: String?
    /// The working directory, home as `~`.
    public var cwd: String?
    /// The command as logged (rvd redacted it when writing; a renderer
    /// redacts it again before printing), or a file tool's `Read ~/x`; for
    /// a plain run only its program (`git`). Nil when none.
    public var command: String?
    public var kind: Kind
    /// The rule behind a stop, copy or would-stop.
    public var rule: String?
    public var origin: Origin

    public init(
        time: Date, agent: String, session: String? = nil, cwd: String? = nil, command: String? = nil,
        kind: Kind = .ran, rule: String? = nil, origin: Origin = .agent
    ) {
        self.time = time
        self.agent = agent
        self.session = session
        self.cwd = cwd
        self.command = command
        self.kind = kind
        self.rule = rule
        self.origin = origin
    }

    /// A call that counts as rv stepping in (not a plain run).
    public var isEvent: Bool { kind != .ran }
}

/// One cell of a run's activity strip.
public enum LogStripCell: Equatable, Sendable {
    /// No calls in this slice.
    case empty
    /// Calls that ran, 1 (few) to 7 (the run's busiest slice).
    case level(Int)
    case stopped
    case wouldStop
    case copied
}

/// One agent run (a session) on the board.
public struct LogBoardRun: Equatable, Sendable {
    /// `#1` is the newest run in the window.
    public var number: Int
    public var session: String
    public var agent: String
    /// The folder it worked in most, home as `~`; nil when none was sent.
    public var folder: String?
    public var first: Date
    public var last: Date
    public var commands: Int
    public var stopped: Int
    public var copied: Int
    public var wouldStop: Int
    /// Newest first.
    public var events: [LogActivity]
    /// The run's busiest programs: `git ×14`.
    public var topPrograms: [(name: String, count: Int)]

    public static func == (lhs: LogBoardRun, rhs: LogBoardRun) -> Bool {
        lhs.number == rhs.number && lhs.session == rhs.session && lhs.agent == rhs.agent && lhs.folder == rhs.folder
            && lhs.first == rhs.first && lhs.last == rhs.last && lhs.commands == rhs.commands
            && lhs.stopped == rhs.stopped && lhs.copied == rhs.copied && lhs.wouldStop == rhs.wouldStop
            && lhs.events == rhs.events && lhs.topPrograms.map(\.name) == rhs.topPrograms.map(\.name)
            && lhs.topPrograms.map(\.count) == rhs.topPrograms.map(\.count)
    }

    /// The folder's last part (`rv_test`), or `~` for home.
    public var folderName: String? {
        guard let folder, folder.isEmpty == false else { return nil }
        if folder == "~" || folder == "/" { return folder }
        return folder.split(separator: "/").last.map(String.init) ?? folder
    }

    /// `36m`, `2h`, `1h 5m`; under a minute is `<1m`.
    public var lengthLabel: String { LogBoard.length(last.timeIntervalSince(first)) }

    /// `cells` slices of the run from first to last call: a stop wins its
    /// slice, then a would-stop, then a copy; else how busy it was.
    public func strip(cells: Int, all: [LogActivity]) -> [LogStripCell] {
        guard cells > 0 else { return [] }
        let span = max(1, last.timeIntervalSince(first))
        var counts = Array(repeating: 0, count: cells)
        var marks = Array(repeating: LogStripCell.empty, count: cells)
        for call in all {
            let at = min(cells - 1, max(0, Int(call.time.timeIntervalSince(first) / span * Double(cells))))
            counts[at] += 1
            switch (call.kind, marks[at]) {
            case (.stopped, _): marks[at] = .stopped
            case (.wouldStop, .stopped): break
            case (.wouldStop, _): marks[at] = .wouldStop
            case (.copied, .empty), (.copied, .level): marks[at] = .copied
            default: break
            }
        }
        let top = max(1, counts.max() ?? 1)
        return (0..<cells).map { index in
            switch marks[index] {
            case .stopped, .wouldStop, .copied: return marks[index]
            default:
                guard counts[index] > 0 else { return .empty }
                return .level(max(1, min(7, Int((Double(counts[index]) / Double(top) * 7).rounded(.up)))))
            }
        }
    }
}

/// A burst of calls with no agent session: usually a script or a test.
public struct LogOtherBurst: Equatable, Sendable {
    public var first: Date
    public var last: Date
    public var agents: [String]
    public var count: Int
    public var commands: [String]
    public var folders: [String]
}

/// `rv log`: the day board (Chris chose direction A, 21 Dec 2026). What
/// rv did today, the week as a chart, one line per agent run, the newest
/// stop, and rv's own checks folded into one hidden line.
public struct LogBoard: Equatable, Sendable {
    /// Runs the board lists before `… N more`.
    public static let shownRuns = 12

    public var now: Date
    public var calendar: Calendar
    public var windowDays: Int
    /// `rv observe on` is on now.
    public var observing: Bool
    public var todayCommands: Int
    public var todayStopped: Int
    public var todayCopied: Int
    public var todayWouldStop: Int
    /// Stops (and would-stops) per day, oldest first, today last.
    public var week: [Int]
    public var weekStopped: Int
    public var weekCopied: Int
    public var weekWouldStop: Int
    /// `Thursday` when one day had the most stops; nil otherwise.
    public var busiestDay: String?
    /// Every run in the window, newest first.
    public var runs: [LogBoardRun]
    /// The newest real stop and its run, if any.
    public var newestStop: (event: LogActivity, run: Int?)?
    /// rv doctor's own calls left out.
    public var rvChecks: Int
    /// Stops, copies and would-stops from calls with no agent session.
    public var other: [LogActivity]
    /// Every call by run, for strips (session -> calls).
    public var callsByRun: [String: [LogActivity]]

    public static func == (lhs: LogBoard, rhs: LogBoard) -> Bool {
        lhs.now == rhs.now && lhs.observing == rhs.observing && lhs.todayCommands == rhs.todayCommands
            && lhs.todayStopped == rhs.todayStopped && lhs.todayCopied == rhs.todayCopied
            && lhs.todayWouldStop == rhs.todayWouldStop && lhs.week == rhs.week && lhs.runs == rhs.runs
            && lhs.newestStop?.event == rhs.newestStop?.event && lhs.newestStop?.run == rhs.newestStop?.run
            && lhs.rvChecks == rhs.rvChecks && lhs.other == rhs.other
    }

    public init(
        activity: [LogActivity], now: Date, calendar: Calendar, windowDays: Int = 7, observing: Bool = false
    ) {
        self.now = now
        self.calendar = calendar
        self.windowDays = windowDays
        self.observing = observing
        let windowStart = now.addingTimeInterval(-Double(windowDays) * 86_400)
        let inWindow = activity.filter { $0.time >= windowStart && $0.time <= now.addingTimeInterval(60) }
        let fromAgents = inWindow.filter { $0.origin == .agent }
        rvChecks = inWindow.count - fromAgents.count
        // Calls with no session (scripts, tests) are set apart in `other`
        // and counted nowhere else, so the counts match the runs shown.
        let agents = fromAgents.filter { ($0.session ?? "").isEmpty == false }

        let today = agents.filter { calendar.isDate($0.time, inSameDayAs: now) }
        todayCommands = today.count
        todayStopped = today.filter { $0.kind == .stopped }.count
        todayCopied = today.filter { $0.kind == .copied }.count
        todayWouldStop = today.filter { $0.kind == .wouldStop }.count

        let startOfToday = calendar.startOfDay(for: now)
        var week = Array(repeating: 0, count: 7)
        for call in agents where call.kind == .stopped || call.kind == .wouldStop {
            let day = calendar.dateComponents([.day], from: calendar.startOfDay(for: call.time), to: startOfToday).day ?? 99
            if (0..<7).contains(day) { week[6 - day] += 1 }
        }
        self.week = week
        weekStopped = agents.filter { $0.kind == .stopped }.count
        weekCopied = agents.filter { $0.kind == .copied }.count
        weekWouldStop = agents.filter { $0.kind == .wouldStop }.count
        if let top = week.max(), top > 0, week.filter({ $0 == top }).count == 1, let index = week.firstIndex(of: top), index < 6 {
            let date = calendar.date(byAdding: .day, value: index - 6, to: startOfToday) ?? now
            busiestDay = Self.weekdayNames[(calendar.component(.weekday, from: date) - 1) % 7]
        } else {
            busiestDay = nil
        }

        var bySession: [String: [LogActivity]] = [:]
        var loose: [LogActivity] = []
        for call in fromAgents {
            if let session = call.session, session.isEmpty == false {
                bySession[session, default: []].append(call)
            } else if call.isEvent {
                loose.append(call)
            }
        }
        callsByRun = bySession
        other = loose.sorted { $0.time > $1.time }
        let ordered = bySession.map { ($0.key, $0.value.sorted { $0.time < $1.time }) }
            .sorted { ($0.1.last?.time ?? .distantPast) > ($1.1.last?.time ?? .distantPast) }
        runs = ordered.enumerated().map { index, pair in
            let (session, calls) = pair
            // rv's saved copy of a box (`.rv-saved-…`) is never the project.
            let folders = Dictionary(grouping: calls.compactMap(\.cwd).filter { Self.isSavedCopy($0) == false }, by: { $0 })
                .mapValues(\.count)
            let folder = folders.max { $0.value == $1.value ? $0.key > $1.key : $0.value < $1.value }?.key
                ?? (calls.contains { $0.cwd.map(Self.isSavedCopy) == true } ? Self.savedCopyLabel : nil)
            let programs = Dictionary(grouping: calls.compactMap { Self.program($0.command) }, by: { $0 }).mapValues(\.count)
            return LogBoardRun(
                number: index + 1, session: session, agent: calls.last?.agent ?? "agent", folder: folder,
                first: calls.first?.time ?? now, last: calls.last?.time ?? now, commands: calls.count,
                stopped: calls.filter { $0.kind == .stopped }.count,
                copied: calls.filter { $0.kind == .copied }.count,
                wouldStop: calls.filter { $0.kind == .wouldStop }.count,
                events: calls.filter(\.isEvent).reversed(),
                topPrograms: programs.sorted { $0.value == $1.value ? $0.key < $1.key : $0.value > $1.value }
                    .prefix(3).map { (name: $0.key, count: $0.value) })
        }
        let stops = agents.filter { $0.kind == .stopped }.sorted { $0.time > $1.time }
        if let stop = stops.first {
            newestStop = (stop, runs.first { $0.session == stop.session }?.number)
        } else {
            newestStop = nil
        }
    }

    /// What a word after `rv log` names on this board.
    public enum RunMatch: Equatable, Sendable {
        case none
        case one(LogBoardRun)
        /// More than one session starts with it, newest first. Never a guess.
        case several([LogBoardRun])
    }

    /// The run `word` names: `1`, `#1`, `last`, or a session id or the
    /// start of one (old `rv log 5eab7` keeps working). A session id can
    /// start with digits, so digits are a run number only when the board
    /// shows a run with exactly that number.
    public func match(_ word: String) -> RunMatch {
        var key = word.lowercased()
        if key == "last" { return runs.first.map(RunMatch.one) ?? .none }
        if key.hasPrefix("#") { key.removeFirst() }
        guard key.isEmpty == false else { return .none }
        if let run = runs.first(where: { String($0.number) == key }) { return .one(run) }
        let exact = runs.filter { $0.session.lowercased() == key }
        if exact.count == 1 { return .one(exact[0]) }
        let found = runs.filter { $0.session.lowercased().hasPrefix(key) }
        return found.isEmpty ? .none : found.count == 1 ? .one(found[0]) : .several(found)
    }

    /// The one run `word` names, else nil.
    public func run(named word: String) -> LogBoardRun? {
        guard case .one(let run) = match(word) else { return nil }
        return run
    }

    /// Calls with no session, grouped where they came within two minutes
    /// of each other: what `rv log other` lists.
    public var otherBursts: [LogOtherBurst] {
        var bursts: [LogOtherBurst] = []
        var current: [LogActivity] = []
        func close() {
            guard let first = current.last, let last = current.first else { return }
            var commands: [String] = []
            for call in current { if let text = call.command, commands.contains(text) == false { commands.append(text) } }
            var agents: [String] = []
            for call in current.reversed() where agents.contains(call.agent) == false { agents.append(call.agent) }
            var folders: [String] = []
            for call in current { if let cwd = call.cwd, folders.contains(cwd) == false { folders.append(cwd) } }
            bursts.append(LogOtherBurst(first: first.time, last: last.time, agents: agents, count: current.count,
                                        commands: commands, folders: folders))
            current = []
        }
        for call in other {
            if let previous = current.last, previous.time.timeIntervalSince(call.time) > 120 { close() }
            current.append(call)
        }
        close()
        return bursts
    }

    static let weekdayNames = ["Sunday", "Monday", "Tuesday", "Wednesday", "Thursday", "Friday", "Saturday"]

    /// What a run that only worked in rv's saved copy shows as its folder.
    public static let savedCopyLabel = "saved box copy"

    /// A folder under rv's saved copy of a box: `~/.rv-saved-B6342C5588A4/…`.
    static func isSavedCopy(_ folder: String) -> Bool {
        folder.split(separator: "/").contains { $0.hasPrefix(".rv-saved-") }
    }

    /// `21:30` today; `Yesterday 21:30`, `Saturday 21:30` or
    /// `Mon 14 Dec 21:30` on another day.
    public static func when(_ time: Date, now: Date, calendar: Calendar) -> String {
        let clock = LogViewModel.timeLabel(time, calendar: calendar)
        let day = dayHeading(time, now: now, calendar: calendar)
        return day == "Today" ? clock : day + " " + clock
    }

    /// A run's span: `21:03 → 21:40 · 37m` within one day, else
    /// `Saturday 21:03 → Today 04:14 · 55h`.
    public static func span(_ first: Date, _ last: Date, now: Date, calendar: Calendar) -> String {
        let length = length(last.timeIntervalSince(first))
        if calendar.isDate(first, inSameDayAs: last) {
            return dayHeading(last, now: now, calendar: calendar) + " " + LogViewModel.timeLabel(first, calendar: calendar)
                + " → " + LogViewModel.timeLabel(last, calendar: calendar) + " · " + length
        }
        return dayHeading(first, now: now, calendar: calendar) + " " + LogViewModel.timeLabel(first, calendar: calendar)
            + " → " + dayHeading(last, now: now, calendar: calendar) + " " + LogViewModel.timeLabel(last, calendar: calendar)
            + " · " + length
    }

    /// `36m`, `2h`, `1h 5m`, `<1m`.
    public static func length(_ seconds: TimeInterval) -> String {
        let minutes = Int(seconds / 60)
        if minutes < 1 { return "<1m" }
        if minutes < 60 { return "\(minutes)m" }
        let hours = minutes / 60
        let rest = minutes % 60
        if hours >= 10 || rest == 0 { return "\(hours)h" }
        return "\(hours)h \(rest)m"
    }

    /// `11m ago`, `3h ago`, `2d ago`.
    public static func ago(_ time: Date, now: Date) -> String {
        let seconds = max(0, now.timeIntervalSince(time))
        if seconds < 60 { return "just now" }
        if seconds < 3600 { return "\(Int(seconds / 60))m ago" }
        if seconds < 86_400 { return "\(Int(seconds / 3600))h ago" }
        return "\(Int(seconds / 86_400))d ago"
    }

    /// `Today`, `Yesterday`, `Saturday`, or `Mon 14 Dec` past a week.
    public static func dayHeading(_ time: Date, now: Date, calendar: Calendar) -> String {
        if calendar.isDate(time, inSameDayAs: now) { return "Today" }
        let days = calendar.dateComponents([.day], from: calendar.startOfDay(for: time), to: calendar.startOfDay(for: now)).day ?? 0
        if days == 1 { return "Yesterday" }
        if days < 7 { return weekdayNames[(calendar.component(.weekday, from: time) - 1) % 7] }
        return LogViewModel.dayLabel(time, calendar: calendar)
    }

    /// The commands that run another one, and their options whose value is
    /// the next word: letters for `-u www`, names for `--user www`.
    private static let prefixOptionsWithValue: [String: (letters: String, names: Set<String>)] = [
        "sudo": ("ughpCTRDrtU", [
            "--user", "--group", "--host", "--prompt", "--close-from", "--command-timeout", "--chroot", "--chdir",
            "--role", "--type", "--other-user",
        ]),
        "env": ("uCP", ["--unset", "--chdir"]),
        "time": ("fo", ["--format", "--output"]),
        "nice": ("n", ["--adjustment"]),
    ]

    /// Whether `option` leaves its value to the next word: `-u` and `-nu`
    /// do, `-uwww`, `--user=www` and `-i` don't.
    private static func prefixOptionTakesNext(_ option: Substring, of prefix: Substring) -> Bool {
        guard let known = prefixOptionsWithValue[String(prefix)] else { return false }
        if option.hasPrefix("--") { return known.names.contains(String(option)) }
        let letters = option.dropFirst()
        guard let first = letters.firstIndex(where: { known.letters.contains($0) }) else { return false }
        return letters.index(after: first) == letters.endIndex
    }

    /// The first word of a shell command, without a path or env prefix:
    /// `git`, `npm`. Nil for file tools and empty commands.
    public static func program(_ command: String?) -> String? {
        guard let command else { return nil }
        let segments = command.split(whereSeparator: { ";&|\n".contains($0) })
        for segment in segments {
            var prefix: Substring?
            var skipValue = false
            for word in segment.split(separator: " ") {
                if skipValue {
                    skipValue = false
                    continue
                }
                if let prefix, word.hasPrefix("-") {
                    skipValue = prefixOptionTakesNext(word, of: prefix)
                    continue
                }
                if word.contains("=") { continue }
                if prefixOptionsWithValue[String(word)] != nil {
                    prefix = word
                    continue
                }
                if word == "cd" || word == "export" { break }
                let name = word.split(separator: "/").last.map(String.init) ?? String(word)
                guard name.isEmpty == false, name.allSatisfy({ $0.isLetter || $0.isNumber || "-_.+".contains($0) }) else { return nil }
                if ["Read", "Write", "Edit"].contains(name) { return nil }
                return name
            }
        }
        return nil
    }
}
