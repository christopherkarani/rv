import Foundation
import RVDomain

/// One stop or would-stop as bare `rv` reads it. The CLI builds these from
/// the denial ledger; nothing here reads a file. `what` is already safe to
/// print: a rule id or a redacted path, never argv.
public struct StatusEvent: Equatable, Sendable {
    public var time: Date
    /// Host raw value (`claude`, `codex`, `tty`).
    public var agent: String
    /// `false` for an observed row: watch mode let it run.
    public var stopped: Bool
    /// A judge note in shadow, which bare `rv` leaves out like `rv log` does.
    public var isJudgeNote: Bool
    /// What the row names: the rule id, or `Read ~/.ssh/id_ed25519`.
    public var what: String

    public init(time: Date, agent: String, stopped: Bool, isJudgeNote: Bool = false, what: String) {
        self.time = time
        self.agent = agent
        self.stopped = stopped
        self.isJudgeNote = isJudgeNote
        self.what = what
    }
}

/// `rv auto` as bare `rv` shows it: the on-device judge's switch.
public enum StatusAuto: Equatable, Sendable {
    case on(stoppedToday: Int)
    /// `judge.mode` shadow: it scores and logs, stops nothing.
    case watching
    case off
}

/// Today's spend as bare `rv`'s Spent row shows it (`rv budget`): words
/// already formatted, so the renderer adds only tone and the meter.
public struct StatusSpent: Equatable, Sendable {
    public enum Line: Equatable, Sendable {
        /// No budget: rv counts, nothing stops.
        case none
        case under
        /// Past 80%: told, nothing stops.
        case warned
        /// At or past the line: new commands stop.
        case spent
    }

    /// `$12.40`, `≈ $12.40` for plan sign-ins.
    public var money: String
    /// `$20`: today's line, or nil with no budget.
    public var limit: String?
    public var percent: Int?
    /// `≈ 3.1M tokens`.
    public var tokens: String?
    public var line: Line

    public init(money: String, limit: String? = nil, percent: Int? = nil, tokens: String? = nil, line: Line = .none) {
        self.money = money
        self.limit = limit
        self.percent = percent
        self.tokens = tokens
        self.line = line
    }
}

/// What bare `rv` knows about rvd.
public enum StatusService: Equatable, Sendable {
    /// rvd answered and hooks can use it.
    case running
    /// rvd is installed but did not answer, or answered skewed.
    case down
    /// No rvd is installed.
    case notInstalled
}

/// Everything bare `rv` gathers before it prints. Plain values so a test
/// can build any state without a daemon.
public struct StatusInputs: Equatable, Sendable {
    public var version: String
    public var service: StatusService
    /// Wired agents, each with the mode rvd applies to it.
    public var agents: [HookHost: GuardMode]
    /// Every command rv checked today, when a source counts them (rvd's
    /// decision log); nil leaves the count out rather than guess.
    public var commandsChecked: Int?
    public var events: [StatusEvent]
    /// False when `blocks.enabled` is off: rv keeps no rows to count.
    public var eventsRecorded: Bool
    /// Secrets rv holds for agents (names only; values are never read).
    public var secrets: Int
    public var consoleConnected: Bool
    /// The owner opted into the Monday nudge (`week.recap`): on a Monday
    /// the next command is `rv week`.
    public var weekRecap: Bool
    /// `rv observe on`: nothing stops; every agent is observed.
    public var observingAll: Bool
    /// `rv auto`; nil where the judge cannot run (Linux), so no row.
    public var auto: StatusAuto?
    /// Today's spend; nil when nothing was counted and no budget is set.
    public var spent: StatusSpent?
    /// The folder rv was asked in, as a person reads it (`~/code/app`);
    /// the header's word. Nil leaves the badge alone.
    public var folder: String?

    public init(
        version: String, service: StatusService, agents: [HookHost: GuardMode],
        commandsChecked: Int? = nil, events: [StatusEvent], eventsRecorded: Bool = true,
        secrets: Int, consoleConnected: Bool, weekRecap: Bool = false, observingAll: Bool = false,
        auto: StatusAuto? = nil, folder: String? = nil, spent: StatusSpent? = nil
    ) {
        self.folder = folder
        self.spent = spent
        self.observingAll = observingAll
        self.version = version
        self.service = service
        self.agents = agents
        self.commandsChecked = commandsChecked
        self.events = events
        self.eventsRecorded = eventsRecorded
        self.secrets = secrets
        self.consoleConnected = consoleConnected
        self.weekRecap = weekRecap
        self.auto = auto
    }
}

/// Bare `rv` on a terminal: "am I safe?" at a glance and the one next
/// command (the one look, bolder, 2026-12-20).
///
///      rv   ~/code/app                   ● on · guarding 2 agents · 0.4.0
///
///       Today       2 stopped
///       This week   ▁▂▁▃▅▂▇  31 stopped  ·  most on Thursday
///       Agents      claude ● guarding  ·  codex ◐ watching
///       Keys        2 locked  ·  console ● connected
///
///       ▌ ✕ rewrites history others pulled             claude · 4m ago
///
///     > See why: rv why
public struct StatusViewModel: Equatable, Sendable {
    /// Who rv covers, the header's one idea.
    public enum Coverage: Equatable, Sendable {
        /// Agents rvd covers, by mode.
        case agents(guarding: Int, watching: Int)
        /// `rv observe on`: every wired agent's commands run and rv logs
        /// what it would stop.
        case observing(agents: Int)
        /// rvd runs but no agent is wired to it.
        case noAgents
        /// rvd is installed and not answering: rv checks nothing.
        case serviceDown
        /// rv is not set up on this machine.
        case notInstalled
    }

    /// What happened to the newest command, in the v5c event words.
    public enum Verdict: Equatable, Sendable {
        case stopped
        case wouldStop

        public var glyph: CommandVocabulary.Glyph {
            switch self {
            case .stopped: .stopped
            case .wouldStop: .watched
            }
        }

        /// `✕ stopped`, `◐ would stop`.
        public var label: String { glyph.rawValue + " " + (glyph.eventWord ?? glyph.word) }
    }

    public struct Last: Equatable, Sendable {
        /// `now`, `2m`, `3h`, `2d`.
        public var age: String
        public var agent: String
        public var what: String
        public var verdict: Verdict
    }

    public struct Next: Equatable, Sendable {
        public var command: String
        public var hint: String
    }

    /// One wired agent and the mode rvd applies to it.
    public struct Agent: Equatable, Sendable {
        /// Host raw value (`claude`).
        public var name: String
        public var guarding: Bool
    }

    /// Days in the week row, oldest first, today last.
    public static let weekDays = 7

    public var version: String
    public var coverage: Coverage
    public var commandsChecked: Int?
    public var wouldStopToday: Int
    public var stoppedToday: Int
    /// False when rv keeps no log, so the counts mean nothing.
    public var eventsRecorded: Bool
    /// The newest stop or would-stop in the window, or nil.
    public var last: Last?
    public var secrets: Int
    public var consoleConnected: Bool
    public var auto: StatusAuto?
    public var spent: StatusSpent?
    public var next: Next
    /// `rv observe on`, whatever rvd's state.
    public var observingAll: Bool
    /// Stops and would-stops on each of the last `weekDays` days, oldest
    /// first, today last.
    public var week: [Int]
    /// Of `week`, the ones rv stopped.
    public var stoppedThisWeek: Int
    /// `Thursday`: the day with the most, when more than one day had any.
    public var busiestDay: String?
    /// Wired agents in setup order (empty when rvd is not running).
    public var agents: [Agent]
    /// `~/code/app`, or nil.
    public var folder: String?

    public init(_ inputs: StatusInputs, now: Date, calendar: Calendar) {
        self.observingAll = inputs.observingAll
        self.folder = inputs.folder
        let events = inputs.events.filter { $0.isJudgeNote == false }
        let today = events.filter { calendar.isDate($0.time, inSameDayAs: now) }
        let startOfToday = calendar.startOfDay(for: now)
        var week = Array(repeating: 0, count: Self.weekDays)
        var stoppedThisWeek = 0
        var weekdays = Array(repeating: 1, count: Self.weekDays)
        for offset in 0..<Self.weekDays {
            guard let day = calendar.date(byAdding: .day, value: offset - (Self.weekDays - 1), to: startOfToday) else { continue }
            weekdays[offset] = calendar.component(.weekday, from: day)
            let inDay = events.filter { calendar.isDate($0.time, inSameDayAs: day) && $0.time <= now }
            week[offset] = inDay.count
            stoppedThisWeek += inDay.filter(\.stopped).count
        }
        self.week = week
        self.stoppedThisWeek = stoppedThisWeek
        if week.filter({ $0 > 0 }).count > 1, let top = week.max(),
           let index = week.lastIndex(of: top) {
            self.busiestDay = Self.weekdayNames[(weekdays[index] - 1 + 7) % 7]
        } else {
            self.busiestDay = nil
        }
        self.agents = inputs.service == .running
            ? HookHost.setupSlotOrder.compactMap { host in
                inputs.agents[host].map { Agent(name: host.rawValue, guarding: $0 == .enforce) }
            }
            : []
        self.version = inputs.version
        self.coverage = Self.coverage(inputs)
        self.commandsChecked = inputs.commandsChecked
        self.stoppedToday = today.filter(\.stopped).count
        self.wouldStopToday = today.count - stoppedToday
        self.eventsRecorded = inputs.eventsRecorded
        self.last = events.max { $0.time < $1.time }.map { event in
            Last(
                age: Self.age(from: event.time, to: now),
                agent: event.agent,
                what: event.what,
                verdict: event.stopped ? .stopped : .wouldStop
            )
        }
        self.secrets = inputs.secrets
        self.consoleConnected = inputs.consoleConnected
        self.auto = inputs.auto
        self.spent = inputs.spent
        let recapDay = inputs.weekRecap && calendar.component(.weekday, from: now) == Self.recapWeekday
        self.next = Self.next(
            coverage: coverage, today: today.count, recapDay: recapDay,
            lastStopped: today.contains(where: \.stopped) && last?.verdict == .stopped)
    }

    /// `Calendar`'s weekdays, Sunday first, in rv's words.
    static let weekdayNames = ["Sunday", "Monday", "Tuesday", "Wednesday", "Thursday", "Friday", "Saturday"]

    /// Of `week`, the would-stops.
    public var wouldStopThisWeek: Int { week.reduce(0, +) - stoppedThisWeek }

    private static func coverage(_ inputs: StatusInputs) -> Coverage {
        switch inputs.service {
        case .notInstalled:
            return .notInstalled
        case .down:
            return .serviceDown
        case .running:
            guard inputs.agents.isEmpty == false else { return .noAgents }
            if inputs.observingAll { return .observing(agents: inputs.agents.count) }
            let guarding = inputs.agents.values.filter { $0 == .enforce }.count
            return .agents(guarding: guarding, watching: inputs.agents.count - guarding)
        }
    }

    /// The one command worth typing next, last on screen and ready to copy.
    /// Monday, in `Calendar`'s weekday numbering (Sunday is 1).
    public static let recapWeekday = 2

    private static func next(coverage: Coverage, today: Int, recapDay: Bool, lastStopped: Bool = false) -> Next {
        switch coverage {
        case .notInstalled:
            Next(command: CommandVocabulary.Command.setup.invocation, hint: "cover your agents")
        case .serviceDown:
            Next(command: "\(CommandVocabulary.Command.service.invocation) restart",
                 hint: "rv can't check commands until it runs")
        case .noAgents:
            Next(command: CommandVocabulary.Command.setup.invocation, hint: "connect your agents")
        case .observing:
            today > 0
                ? Next(command: logCommand, hint: "see what rv would have stopped")
                : Next(command: "rv observe off", hint: "stop when you're done observing")
        case .agents where recapDay:
            Next(command: CommandVocabulary.Alias.logWeek.invocation, hint: "your week with rv")
        case .agents where lastStopped:
            // `rv why` tells the newest stop's story.
            Next(command: CommandVocabulary.Alias.why.invocation, hint: "see why")
        case .agents:
            today > 0
                ? Next(command: logCommand, hint: "see what rv saw today")
                : Next(command: CommandVocabulary.Command.doctor.invocation, hint: "check every part of rv")
        }
    }

    /// Where the day's rows are listed.
    public static let logCommand = CommandVocabulary.Command.log.invocation

    /// Whole minutes, hours or days, never seconds: `now`, `2m`, `3h`, `2d`.
    public static func age(from time: Date, to now: Date) -> String {
        let seconds = max(0, Int(now.timeIntervalSince(time)))
        switch seconds {
        case ..<60: return "now"
        case ..<3_600: return "\(seconds / 60)m"
        case ..<86_400: return "\(seconds / 3_600)h"
        default: return "\(seconds / 86_400)d"
        }
    }
}
