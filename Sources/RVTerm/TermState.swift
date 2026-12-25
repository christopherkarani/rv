import Foundation
import RVHistory
import RVDomain

/// rv's mode, in the words rv term shows.
public enum TermMode: Equatable, Sendable {
    /// Enforce: rv stops what its rules stop.
    case guarding
    /// Observe: rv lets everything run and notes what it would have stopped.
    case watching
}

/// What one Stream row says happened.
public enum TermEvent: Equatable, Sendable {
    /// ✓ It ran.
    case ran
    /// ◐ It ran after rv kept a way back (`rv undo` brings it back), or
    /// while rv was paused.
    case wouldStop
    /// ✕ rv stopped it.
    case stopped
}

/// The stop card for a ◐ or ✕ row, in the words every stop uses (the
/// command fills it from rv's stop text, `TermState.describeStops`): the
/// harm, one safer command and its note, and the person's line. Never a
/// rule id.
public struct TermStopCard: Equatable, Sendable {
    /// "throws away changes you haven't committed".
    public var headline: String
    public var safer: String?
    public var saferNote: String?
    /// "meant it? run it yourself, in your terminal".
    public var you: String

    public init(headline: String, safer: String? = nil, saferNote: String? = nil, you: String) {
        self.headline = headline
        self.safer = safer
        self.saferNote = saferNote
        self.you = you
    }
}

/// One command (or file action) in the Stream.
public struct TermRow: Equatable, Sendable {
    /// What a row says when only the audit log knew about it.
    public static let notLogged = "(command not logged)"
    /// Why, for the details panel: rv 0.2.2 and older wrote only the
    /// audit log, which keeps the rule and never the command.
    public static let notLoggedReason = "Command not logged: the rvd that saw it kept only the rule. A newer rvd keeps the command too."

    /// Stable while the row lives, so the Stream selection can follow it.
    public var id: Int
    public var time: Date
    public var event: TermEvent
    public var agent: String
    /// The redacted command, or the tool and path for a file action.
    public var text: String
    public var cwd: String?
    public var rule: String?
    /// The box run it crossed the wall of; nil for a command on the Mac.
    public var run: String?
    /// When rv term first showed it, for a row that was new then (nil for
    /// history read at start): Glance lights it for a moment.
    public var arrived: Date?
    /// A command an agent ran inside a box, read from its own session log:
    /// its exit code once it ended (nil while it runs or when the log
    /// gave none). A failed box command failed; rv did not stop it.
    public var exitCode: Int?
    /// Whether this row is a box command from the agent's log, not a
    /// command rv checked.
    public var fromBox = false
    /// A ◐ row rv ran after keeping a copy (`rv undo` brings it back): it
    /// shows as ↶, not as a would-stop.
    public var copied = false
    /// Its stop card, for a ◐ or ✕ row the command could describe.
    public var card: TermStopCard?
    /// The command has looked for `card` (it may have found none).
    public var described = false

    public init(
        id: Int = 0, time: Date, event: TermEvent, agent: String, text: String, cwd: String? = nil, rule: String? = nil,
        run: String? = nil
    ) {
        self.id = id
        self.run = run
        self.time = time
        self.event = event
        self.agent = agent
        self.text = text
        self.cwd = cwd
        self.rule = rule
    }

    /// Something from a box that failed without rv stopping it: a sign-in
    /// at rv's proxy or a connection (`TermWallLine.Verdict.failed`).
    public var trouble = false

    /// A box command that exited non-zero, or a box line that failed.
    public var failed: Bool { fromBox && (exitCode ?? 0) != 0 || trouble }

    /// Whether the decision log had the command itself.
    public var isLogged: Bool { text != Self.notLogged }

    /// What to print for it: the command, or "(command not logged)".
    /// Never the rule id: that shows only in `rv why` and `rv log`.
    public var display: String { text }

    /// The folder's last name ("rv" for "~/src/rv").
    public var project: String? {
        guard let cwd, !cwd.isEmpty else { return nil }
        let name = (cwd as NSString).lastPathComponent
        return name.isEmpty ? cwd : name
    }
}

/// A sheet over the current view.
public enum TermSheet: Equatable, Sendable {
    /// `?`: every key.
    case keys
    /// `⏎`: why one row ran or stopped.
    case why(rowID: Int)
    /// `ctrl-k`: every action, by name.
    case palette(TermPaletteState)
}

/// A short line that takes the headline's place for a moment.
public struct TermMessage: Equatable, Sendable {
    public var text: String
    /// The exact command to type, shown under the text.
    public var command: String?
    public var at: Date
    /// How long it stays up.
    public var hold: TimeInterval

    public init(text: String, command: String? = nil, at: Date, hold: TimeInterval = TermState.messageWindow) {
        self.text = text
        self.command = command
        self.at = at
        self.hold = hold
    }
}

/// A key, already decoded, that rv term acts on.
public enum TermInput: Equatable, Sendable {
    case navigation(TermNavigationKey)
    case up
    case down
    case left
    case right
    case enter
    /// `f`.
    case filter
    /// `?`.
    case keys
    /// `u`: undo a box run's newest turn (asks first).
    case undo
    /// `b`: Stream shows box lines only.
    case boxOnly
    /// `h`: bring a run that has finished home (`rv box done` in its folder).
    case bringHome
    /// `w`: why the latest risky command in Glance's strip.
    case why
    /// `x`: close a run that is not running, so Glance stops listing it.
    case close
    /// `q` (closes a sheet first).
    case quit
    /// `e`: reopen a finished run's conversation.
    case enterAgent
    /// `ctrl-k`: the palette.
    case palette
    /// A printable key as typed. Outside the palette it means what
    /// `TermInput.command(for:)` says, so the palette can take text.
    case character(Character)
    /// Backspace, in the palette's query.
    case backspace
    /// `c`: a box run's changes, file by file.
    case changes
    /// `U`: rewind a box run to any turn.
    case rewind
    /// `r`: bring back what the last undo or rewind took back.
    case redo
    /// `y`: yes, to a question on screen.
    case yes
    /// `n`: start an agent. Nil opens the palette at "new"; a name hands
    /// the terminal to `rv <agent>` in the folder rv term is about.
    case newAgent(String?)
}

/// Everything rv term draws, as a value. The command feeds it what it read
/// (audit events, decision-log rows, box runs, the mode) and the
/// clock; `TermScreen` turns it into lines. No file, clock or terminal
/// access here.
public struct TermState: Equatable, Sendable {
    /// Stream keeps at most this many rows.
    public static let rowLimit = 500
    /// How close a `command.observed` event and an allowed decision row
    /// must be to be the same command.
    static let pairingWindow: TimeInterval = 2
    /// How long Glance leads with a would-stop or stop that just happened.
    public static let recentRiskWindow: TimeInterval = 9
    /// How long a message holds the headline.
    public static let messageWindow: TimeInterval = 3
    /// How long a line that tells you what to type stays up.
    public static let instructionWindow: TimeInterval = 15

    public var mode: TermMode
    /// The owner's `rv pause` ends here; `mode` is `.watching` meanwhile.
    public var pausedUntil: Date?
    public var tally: TermTally
    /// Oldest first.
    public private(set) var rows: [TermRow] = []
    /// The owner is at this terminal, so `h`, `e`, `n` and the box keys may
    /// run the rv command for a run. False (a pipe, CI, `--once`): the keys
    /// only say what to type.
    public var canAnswer = false
    /// The folder rv term was started in; `n` starts agents here when no
    /// run is picked.
    public var folder: String?
    public var navigation: TermNavigation
    /// Stream's `f`: only stops.
    public var stopsOnly = false
    /// Stream's `b`: only lines that crossed a box's wall.
    public var boxOnly = false
    /// Commands agents ran inside boxes, one per step, for Stream
    /// (`setSteps` builds them).
    public internal(set) var boxRows: [TermRow] = []
    /// This Mac's name, for the breadcrumb.
    public var hostName: String?
    /// Box runs, from the audit log and the guest.
    public var runLedger = TermRunLedger()
    /// When each new wall line and turn appears, so none flashes past.
    public internal(set) var reveal = TermReveal()
    /// The run page on screen (a run's short id); nil shows the view.
    public internal(set) var openRun: String?
    /// Which run Glance's ⏎ opens, counted in `glanceRuns`.
    public internal(set) var glanceRunIndex = 0
    /// The run picked on Glance (its short id): the pick stays on it when
    /// another box starts and the list moves (`pinGlancePick`).
    public internal(set) var glanceRunID: String?
    /// The person moved Glance's pick with ↑↓.
    public internal(set) var glancePickedByHand = false
    /// `u` was pressed on this run: ⏎ undoes its newest turn.
    public internal(set) var confirmingUndo: String?
    /// The undo the command should run next (`takeUndo`).
    public internal(set) var undoRequest: TermUndoRequest?
    /// Runs closed with `x` (runtime ids): Glance no longer lists them.
    /// The command remembers them between launches.
    public var closedRuns: Set<String> = []
    /// `x` was pressed on this run (short id), whose box may still hold
    /// work: ⏎ closes it.
    public internal(set) var confirmingClose: String?
    /// `rv box done` to run in a finished run's folder, once.
    public internal(set) var homeRequest: TermHomeRequest?
    /// `rv <agent> --continue` to run in a finished run's folder, once.
    public internal(set) var enterRequest: TermEnterRequest?
    /// The changes page (`c`), over everything else.
    public internal(set) var changes: TermChanges?
    /// The rewind page (`U`), over everything else.
    public internal(set) var rewind: TermRewind?
    /// What the command should ask or do in a box next (`takeBoxCall`).
    public internal(set) var boxCall: TermBoxCall?
    /// The selected Stream row; nil follows the newest.
    public var selectedRowID: Int?
    public var sheet: TermSheet?
    public var message: TermMessage?
    /// What agents spent today (`rv usage`); nil until rv counted any.
    public var spend: TermSpend?
    /// Decision-log rows read today (the "commands checked" count). Nil
    /// until the log has been seen, so an rvd that writes no log shows no
    /// count instead of a wrong zero.
    public private(set) var checkedToday: Int?
    public private(set) var now: Date
    /// The calendar clocks on screen are drawn in (the person's own).
    public private(set) var calendar: Calendar
    private var countedDay: Date
    private var nextRowID = 1

    public init(now: Date, mode: TermMode = .guarding, start: TermView = .glance, calendar: Calendar = .current) {
        self.now = now
        self.calendar = calendar
        self.mode = mode
        self.tally = TermTally(now: now, calendar: calendar)
        self.navigation = TermNavigation(start: start)
        self.countedDay = calendar.startOfDay(for: now)
    }

    // MARK: - Reading

    /// Folds in new audit events: the tally, plus a ◐ / ✕ for Stream.
    /// A would-stop is paired with the allowed decision row it explains
    /// when the decision log has one; a stop is a row of its own unless
    /// the decision log already has the deny.
    public mutating func absorb(audit events: [AuditEvent], now: Date, calendar: Calendar = .current) {
        tick(now, calendar: calendar)
        tally.absorb(events, now: now, calendar: calendar)
        let before = runLedger.wall
        runLedger.absorb(events)
        insertBoxRows(after: before)
        reveal.observe(runLedger.runs(now: now), now: now)
        for event in events {
            guard let mark = TermMark(event) else { continue }
            switch mark.verdict {
            case .watched:
                // Under guard, a would-ask ran after rv kept a copy (↶);
                // watching, it is a would-stop like any other (◐).
                let copied = mark.wouldAsk && mode == .guarding
                if let index = pairableRow(for: mark, event: .ran) {
                    rows[index].event = .wouldStop
                    rows[index].rule = mark.rule
                    rows[index].copied = copied
                } else {
                    var row = TermRow(time: mark.time, event: .wouldStop, agent: mark.agent ?? "terminal",
                                      text: mark.path.map { "file \($0)" } ?? TermRow.notLogged, rule: mark.rule)
                    row.copied = copied
                    insert(row)
                }
            case .stopped:
                guard pairableRow(for: mark, event: .stopped) == nil else { continue }
                insert(TermRow(time: mark.time, event: .stopped, agent: mark.agent ?? "terminal",
                               text: mark.path.map { "file \($0)" } ?? TermRow.notLogged, rule: mark.rule))
            }
        }
        trim()
        pinGlancePick()
    }

    /// Folds in new decision-log rows.
    /// rv doctor's speed probe (`echo rv-doctor-speed-check`) and its
    /// proof calls (`rv-proof-` sessions): rv checking itself, not an
    /// agent's command. They stay in `rv log`, never in Stream or the tally.
    static func isRvsOwnCheck(_ record: DecisionRecord) -> Bool {
        if let session = record.session, session.hasPrefix(HookProof.sessionPrefix) || session.hasPrefix("rv-doctor") { return true }
        return record.command == "echo rv-doctor-speed-check"
    }

    /// Whether `records` alone fill Stream, so rows older than all of them
    /// would only be cut again.
    public static func fillsStream(_ records: [DecisionRecord]) -> Bool {
        records.count { !isRvsOwnCheck($0) } >= rowLimit
    }

    public mutating func absorb(decisions records: [DecisionRecord], now: Date, calendar: Calendar = .current) {
        tick(now, calendar: calendar)
        let dayEnd = calendar.date(byAdding: .day, value: 1, to: countedDay) ?? countedDay.addingTimeInterval(86_400)
        var checked = checkedToday ?? 0
        for record in records where !Self.isRvsOwnCheck(record) {
            if record.time >= countedDay, record.time < dayEnd { checked += 1 }
            let event: TermEvent = record.verdict == .allowed ? .ran : .stopped
            var row = TermRow(
                time: record.time, event: event, agent: Self.agentName(record.host),
                text: Self.text(of: record), cwd: record.cwd, rule: record.rule)
            // An audit row that arrived first and stood in for this command.
            if let index = standIn(for: event, at: record.time) {
                row.event = rows[index].event
                row.rule = rows[index].rule ?? row.rule
                if selectedRowID == rows[index].id { selectedRowID = nil }
                rows.remove(at: index)
            }
            insert(row)
        }
        checkedToday = checked
        trim()
    }

    /// Moves the clock on: a new day restarts the count, an old message
    /// clears.
    public mutating func tick(_ now: Date, calendar: Calendar = .current) {
        self.now = now
        tally.advance(to: now, calendar: calendar)
        if let message, now.timeIntervalSince(message.at) > message.hold { self.message = nil }
        let day = calendar.startOfDay(for: now)
        if day != countedDay {
            countedDay = day
            if checkedToday != nil {
                checkedToday = rows.filter { $0.time >= day && $0.isLogged }.count
            }
        }
    }

    // MARK: - What the views show

    /// Stream's rows, newest first, with `f` and `b` applied. Box commands
    /// from the agents' own logs join rv's checked commands.
    public var streamRows: [TermRow] {
        let all = boxRows.isEmpty ? rows : (rows + boxRows).sorted { $0.time < $1.time }
        return all.reversed().filter { row in
            (!stopsOnly || row.event == .stopped) && (!boxOnly || row.run != nil)
        }
    }

    /// Fills the stop card of each ◐ and ✕ row not yet described, from
    /// the command's stop text (`describe` returns nil when it has none).
    public mutating func describeStops(_ describe: (TermRow) -> TermStopCard?) {
        for index in rows.indices where rows[index].event != .ran && !rows[index].described {
            rows[index].card = describe(rows[index])
            rows[index].described = true
        }
    }

    /// The newest row.
    public var latest: TermRow? { rows.last }

    /// The newest would-stop or stop, if it happened within `window`.
    public func recentRisk(within window: TimeInterval) -> TermRow? {
        guard let row = rows.last(where: { $0.event != .ran }),
            now.timeIntervalSince(row.time) <= window
        else { return nil }
        return row
    }

    /// The selected row's index in `streamRows`; the newest when nothing
    /// (or something filtered away) was selected.
    public var selectedIndex: Int {
        streamRows.firstIndex { $0.id == selectedRowID } ?? 0
    }

    public func row(id: Int) -> TermRow? {
        id < 0 ? boxRows.first { $0.id == id } : rows.first { $0.id == id }
    }

    // MARK: - Keys

    /// Applies one key. Returns false when rv term should quit. `width`
    /// says which Stream columns are on screen.
    @discardableResult
    public mutating func press(_ input: TermInput, width: Int) -> Bool {
        if case .palette(let palette) = sheet { return pressPalette(palette, input, width: width) }
        if case .character(let character) = input {
            guard let command = TermInput.command(for: character) else { return true }
            return press(command, width: width)
        }
        if input == .palette || input == .newAgent(nil) {
            confirmingClose = nil
            confirmingUndo = nil
            sheet = .palette(TermPaletteState(query: input == .palette ? "" : "new "))
            return true
        }
        if case .newAgent(let agent?) = input {
            startAgent(agent)
            return true
        }
        // A sheet lies over the run page too, so it takes the key first.
        if sheet != nil {
            switch input {
            case .navigation(.escape), .navigation(.space), .enter, .quit, .keys:
                sheet = nil
            default:
                break
            }
            return true
        }
        if changes != nil { return pressOnChanges(input) }
        if rewind != nil { return pressOnRewind(input) }
        if openRun != nil { return pressOnRun(input, width: width) }
        if let closing = confirmingClose {
            confirmingClose = nil
            if input == .enter, let run = runs.first(where: { $0.id == closing }) { close(run) }
            return true
        }
        let view = navigation.current
        switch input {
        case .quit:
            return false
        case .navigation(let key):
            navigation.handle(key)
        case .filter:
            navigation.open(.stream)
            stopsOnly.toggle()
            selectedRowID = nil
        case .keys:
            sheet = .keys
        case .undo:
            break
        case .bringHome:
            if view == .glance, let run = glanceRuns[safe: glanceRunIndex] { bringHome(run) }
        case .boxOnly where view == .glance && spend != nil:
            // On Glance, b is today's budget (mockup "rv term, near the line").
            message = spend?.message(at: now)
        case .boxOnly:
            navigation.open(.stream)
            boxOnly.toggle()
            selectedRowID = nil
        case .close:
            if view == .glance, let run = glanceRuns[safe: glanceRunIndex] { askToClose(run) }
        case .enterAgent:
            if view == .glance, let run = glanceRuns[safe: glanceRunIndex] { enterAgent(run) }
        case .changes, .rewind, .redo:
            guard view == .glance, let run = glanceRuns[safe: glanceRunIndex] else { break }
            switch input {
            case .changes: openChanges(run)
            case .rewind: openRewind(run)
            default: redo(run)
            }
        case .palette, .character, .backspace, .yes, .newAgent:
            break
        case .why:
            if let row = TermActivity.whyRow(self) ?? recentRisk(within: TermTally.riverWindow) { sheet = .why(rowID: row.id) }
        case .enter:
            if view == .glance, let run = glanceRuns[safe: glanceRunIndex] {
                openRun = run.id
            } else if view == .glance, let risk = recentRisk(within: Self.recentRiskWindow) {
                sheet = .why(rowID: risk.id)
            } else if view == .stream, let row = streamRows[safe: selectedIndex], row.event == .ran {
                // A ✕ or ◐ row's card is already open in place under it.
                sheet = .why(rowID: row.id)
            }
        case .up where view == .glance, .down where view == .glance:
            let count = glanceRuns.count
            if count > 0 {
                glanceRunIndex = max(0, min(count - 1, glanceRunIndex + (input == .down ? 1 : -1)))
                glanceRunID = glanceRuns[safe: glanceRunIndex]?.id
                glancePickedByHand = true
            }
        case .up, .down:
            guard view == .stream else { break }
            let list = streamRows
            let index = selectedIndex + (input == .down ? 1 : -1)
            if list.indices.contains(index) { selectedRowID = list[index].id }
        case .left, .right:
            break
        }
        return true
    }

    // MARK: - Rows

    private func pairableRow(for mark: TermMark, event: TermEvent) -> Int? {
        rows[rowsNear(mark.time)].lastIndex(where: {
            $0.event == event && $0.isLogged && (event != .stopped || $0.rule == mark.rule)
        })
    }

    /// The oldest row only the audit log knew about that a decision row at
    /// `time` can be.
    private func standIn(for event: TermEvent, at time: Date) -> Int? {
        rows[rowsNear(time)].firstIndex(where: {
            !$0.isLogged && ($0.event == .wouldStop && event == .ran || $0.event == .stopped && event == .stopped)
        })
    }

    /// The rows within `pairingWindow` of `time`. A first read folds in a
    /// week of records before `trim`, so pairing must not search every row.
    func rowsNear(_ time: Date) -> Range<Int> {
        let start = firstRow { $0.timeIntervalSince(time) >= -Self.pairingWindow }
        return start..<firstRow { $0.timeIntervalSince(time) > Self.pairingWindow }
    }

    /// The first row whose time passes `isPast`, by halving: rows are sorted
    /// by time, so once one passes every later one does.
    private func firstRow(where isPast: (Date) -> Bool) -> Int {
        var low = 0
        var high = rows.count
        while low < high {
            let middle = low + (high - low) / 2
            if isPast(rows[middle].time) { high = middle } else { low = middle + 1 }
        }
        return low
    }

    mutating func insertRow(_ row: TermRow) {
        insert(row)
        trim()
    }

    private mutating func insert(_ new: TermRow) {
        var row = new
        if now.timeIntervalSince(row.time) < 10 { row.arrived = now }
        row.id = nextRowID
        nextRowID += 1
        rows.insert(row, at: firstRow { $0 > row.time })
    }

    private mutating func trim() {
        if rows.count > Self.rowLimit { rows.removeFirst(rows.count - Self.rowLimit) }
    }

    static func agentName(_ host: LedgerHost) -> String {
        switch host {
        case .tty: "terminal"
        case .hook(let host): host.rawValue
        }
    }

    static func text(of record: DecisionRecord) -> String {
        if let command = record.command { return command }
        let verb: String
        switch record.tool {
        case .bash: verb = "run"
        case .file(let kind): verb = kind.ledgerName.lowercased()
        }
        return [verb, record.path].compactMap { $0 }.joined(separator: " ")
    }
}

extension Array {
    subscript(safe index: Int) -> Element? {
        indices.contains(index) ? self[index] : nil
    }
}
