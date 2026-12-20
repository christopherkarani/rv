import Foundation

/// An undo rv term asks its command to carry out: rewind the newest turn
/// of the box run `runtime`, whose project is `project`. The command runs
/// the same guest call `rv undo` makes, only at the owner's terminal.
/// `rv box done` for a finished run, in its folder.
public struct TermHomeRequest: Equatable, Sendable {
    public var run: String
    public var project: String
}

public struct TermUndoRequest: Equatable, Sendable {
    public var run: String
    public var runtime: String
    public var project: String

    public init(run: String, runtime: String, project: String) {
        self.run = run
        self.runtime = runtime
        self.project = project
    }
}

extension TermState {
    /// Runs, running first, as they show now: a line or turn waiting for
    /// its moment (`TermReveal`) is not on them yet.
    public var runs: [TermRun] { runLedger.runs(now: now).map { reveal.visible($0, now: now) } }

    /// The guest's turns for a run (`TermRunLedger.setTurns`), each new
    /// one given its moment.
    public mutating func setTurns(runtime: String, turns: [TermTurn]?, current: TermTurnNow?, reachable: Bool? = nil) {
        runLedger.setTurns(runtime: runtime, turns: turns, current: current, reachable: reachable)
        reveal.observe(runLedger.runs(now: now), now: now)
        pinGlancePick()
    }

    /// Keeps Glance's pick on the run it was on when the list moved (a new
    /// box started, one finished). Once that run left Glance the place stays.
    mutating func pinGlancePick() {
        let all = glanceRuns
        // The pick stays on its run, also once it ended; a pick nobody made
        // by hand moves to a run that started after its run ended.
        if let id = glanceRunID, let index = all.firstIndex(where: { $0.id == id }),
            glancePickedByHand || all[index].isRunning || !all.contains(where: {
                $0.isRunning && $0.facts.started > (all[index].facts.ended ?? .distantFuture)
            })
        {
            glanceRunIndex = index
        } else {
            glanceRunIndex = max(0, min(glanceRunIndex, all.count - 1))
            glanceRunID = all[safe: glanceRunIndex]?.id
        }
    }

    /// What came home from boxes, by project folder.
    public mutating func setLandings(_ all: [String: [TermLanding]]) {
        runLedger.setLandings(all)
    }

    /// The box's kept steps for a project folder (`TermRunLedger.setSteps`).
    public mutating func setSteps(project: String, steps: [TermStep]) {
        runLedger.setSteps(project: project, steps: steps)
        boxRows = Self.boxRows(runLedger.runs(now: now))
        pinGlancePick()
    }

    /// Most box commands Stream keeps.
    static let boxRowLimit = 2000

    /// Each run's commands as Stream rows, tagged with the run. Ids are
    /// negative so they never meet a checked row's.
    static func boxRows(_ runs: [TermRun]) -> [TermRow] {
        var out: [TermRow] = []
        for run in runs {
            for step in run.steps where step.kind == .run {
                var hasher = Hasher()
                hasher.combine(run.id)
                hasher.combine(step.time)
                hasher.combine(step.callID)
                hasher.combine(step.subject)
                var row = TermRow(id: -1 - (hasher.finalize() & Int.max), time: step.time, event: .ran,
                                  agent: run.facts.agent, text: step.subject, cwd: run.facts.project, run: run.id)
                row.exitCode = step.exitCode ?? (step.ok == false ? 1 : step.ok == true ? 0 : nil)
                row.fromBox = true
                out.append(row)
            }
        }
        out.sort { $0.time < $1.time }
        return Array(out.suffix(boxRowLimit))
    }

    /// Glance's runs: the live ones, the box runs that never finished this
    /// week, then up to `TermGlance.earlierShown` finished ones from the week.
    public var glanceGroups: TermGlanceGroups {
        let all = runs
        let week = all.filter { !$0.isRunning && now.timeIntervalSince($0.facts.started) <= TermTally.weekWindow }
        let live = all.filter(\.isRunning)
        // A folder holds one box: an earlier run in a folder whose box runs
        // now did not lose anything. Its work comes home with the live run.
        let liveFolders = Set(live.map(\.facts.project))
        let shown = week.filter { !closedRuns.contains($0.facts.runtime) }
        let stranded = shown.filter { $0.facts.stranded && !liveFolders.contains($0.facts.project) }
        return TermGlanceGroups(live: live, stranded: Array(stranded.prefix(TermGlance.strandedShown)),
                                strandedTotal: stranded.count, earlier: Array(shown.filter { !$0.facts.stranded || liveFolders.contains($0.facts.project) }.prefix(TermGlance.earlierShown)))
    }

    /// What ↑↓ moves through on Glance, in order.
    public var glanceRuns: [TermRun] { glanceGroups.all }

    /// Whether a spinner is on screen, so the loop redraws between reads.
    public var animating: Bool {
        reveal.moving(now: now) || popping || TermActivity.moving(self) || runs.contains { $0.isRunning && $0.status != .idle }
    }

    /// The run page's run.
    public var shownRun: TermRun? {
        guard let openRun else { return nil }
        return runs.first { $0.id == openRun }
    }

    /// Opens a run page by its short id; false when no run has it.
    @discardableResult
    public mutating func open(run id: String) -> Bool {
        guard runs.contains(where: { $0.id == id.lowercased() }) else { return false }
        openRun = id.lowercased()
        return true
    }

    /// The undo the command should run, once; nil afterwards.
    public mutating func takeUndo() -> TermUndoRequest? {
        defer { undoRequest = nil }
        return undoRequest
    }

    /// The `rv box done` the command should run, once; nil afterwards.
    public mutating func takeHome() -> TermHomeRequest? {
        defer { homeRequest = nil }
        return homeRequest
    }

    /// `h`: a finished run's work comes home through `rv box done` in its
    /// folder, which shows the review. A running one finishes first.
    mutating func bringHome(_ run: TermRun) {
        guard !run.isRunning else {
            message = TermMessage(text: "\(run.facts.agent) is still running; its work comes home when it finishes", at: now)
            return
        }
        if canAnswer {
            homeRequest = TermHomeRequest(run: run.id, project: run.facts.project)
        } else {
            message = TermMessage(text: "Bring it home at your own terminal", command: "cd \(run.facts.project) && rv box done",
                                  at: now, hold: Self.instructionWindow)
        }
    }

    /// `x`: a running run can't be closed; one whose box may still hold
    /// work asks first; a run that came home just goes.
    mutating func askToClose(_ run: TermRun) {
        if run.isRunning {
            message = TermMessage(text: "\(run.facts.agent) is still running; it closes when it finishes", at: now)
        } else if run.facts.stranded && !runs.contains(where: { $0.isRunning && $0.facts.project == run.facts.project }) {
            confirmingClose = run.id
        } else {
            close(run)
        }
    }

    /// Hides a run from Glance. Its box and any work in it stay as they are.
    mutating func close(_ run: TermRun) {
        closedRuns.insert(run.facts.runtime)
        glanceRunIndex = max(0, min(glanceRunIndex, glanceRuns.count - 1))
        glanceRunID = glanceRuns[safe: glanceRunIndex]?.id
        message = TermMessage(text: "Closed \(run.id)", at: now)
    }

    /// What came of `rv box done`.
    public mutating func finishHome(ok: Bool, line: String) {
        message = TermMessage(text: (ok ? "✓ " : "✕ ") + line, at: now, hold: Self.instructionWindow)
    }

    /// What came of an undo. `line` is the result in rv's words.
    public mutating func finishUndo(ok: Bool, line: String) {
        message = TermMessage(text: (ok ? "✓ " : "✕ ") + line, at: now, hold: Self.instructionWindow)
    }

    /// Keys on a run page.
    mutating func pressOnRun(_ input: TermInput, width: Int) -> Bool {
        if let confirming = confirmingUndo {
            confirmingUndo = nil
            if input == .enter, let run = runs.first(where: { $0.id == confirming }), run.isRunning {
                if canAnswer {
                    undoRequest = TermUndoRequest(run: run.id, runtime: run.facts.runtime, project: run.facts.project)
                    message = TermMessage(text: "Rewinding the newest turn", at: now, hold: Self.instructionWindow)
                } else {
                    message = TermMessage(text: "Undo it at your own terminal", command: "cd \(run.facts.project) && rv undo",
                                          at: now, hold: Self.instructionWindow)
                }
            }
            return true
        }
        switch input {
        case .quit:
            return false
        case .navigation(.escape), .navigation(.space):
            openRun = nil
        case .navigation(let key):
            openRun = nil
            navigation.handle(key)
        case .undo:
            guard let run = shownRun, run.isRunning, !run.facts.turns.isEmpty else {
                message = TermMessage(text: "No turn to undo in this run", at: now)
                return true
            }
            confirmingUndo = run.id
        case .filter:
            stopsOnly.toggle()
        case .bringHome:
            if let run = shownRun { bringHome(run) }
        case .enterAgent:
            if let run = shownRun { enterAgent(run) }
        case .changes:
            if let run = shownRun { openChanges(run) }
        case .rewind:
            if let run = shownRun { openRewind(run) }
        case .redo:
            if let run = shownRun { redo(run) }
        case .keys:
            sheet = .keys
            openRun = nil
        default:
            break
        }
        return true
    }

    /// Adds a Stream row for each wall line that is new (not a fold).
    mutating func insertBoxRows(after before: TermWallStore) {
        for (owner, lines) in runLedger.wall.byOwner {
            let old = before.lines(for: owner)
            for line in lines where !old.contains(where: { $0.foldKey != nil && $0.foldKey == line.foldKey }) && !old.contains(line) {
                let run = runLedger.facts[owner] ?? runLedger.facts.values.first { $0.workspace == owner }
                let event: TermEvent = switch line.verdict {
                case .ran, .failed: .ran
                case .wouldStop: .wouldStop
                case .stopped: .stopped
                }
                // The same plain words as the run page's "Left the box".
                let text = TermRunScreen.edgeWords(line).text
                // A line with no box id is "a box", never a guessed run.
                var row = TermRow(time: line.time, event: event, agent: run?.agent ?? "a box", text: text,
                                  cwd: run?.project, run: owner.isEmpty ? "" : run?.id ?? TermRunID.short(owner))
                row.trouble = line.verdict == .failed
                insertRow(row)
            }
        }
    }
}
