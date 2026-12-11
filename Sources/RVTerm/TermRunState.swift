import Foundation

/// An undo rv term asks its command to carry out: rewind the newest turn
/// of the box run `runtime`, whose project is `project`. The command runs
/// the same guest call `rv undo` makes, only at the owner's terminal.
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
    /// Runs, running first.
    public var runs: [TermRun] { runLedger.runs(asks: waiting, now: now) }

    /// What Glance lists: every running run, then up to three finished
    /// ones from the last week.
    public var glanceRuns: [TermRun] {
        let all = runs
        let running = all.filter(\.isRunning)
        let recent = all.filter { !$0.isRunning && now.timeIntervalSince($0.facts.started) <= TermTally.weekWindow }
        return running + recent.prefix(3)
    }

    /// Whether a spinner is on screen, so the loop redraws between reads.
    public var animating: Bool {
        runs.contains { $0.isRunning && $0.status != .idle }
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
            wouldStopsOnly.toggle()
        case .allow, .deny:
            if let ask = shownRun?.asks.first, let index = waiting.firstIndex(of: ask) {
                // `answer` takes the first waiting request: put this run's first.
                let saved = asks
                asks = [waiting[index]] + waiting.filter { $0.id != ask.id }
                answer(input == .allow ? .allow : .deny)
                asks = saved
            }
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
                case .ran: .ran
                case .wouldStop: .wouldStop
                case .stopped: .stopped
                }
                let text = [line.kind == .net ? nil : line.kind.rawValue, line.subject, line.note].compactMap { $0 }
                    .joined(separator: " ")
                insertRow(TermRow(time: line.time, event: event, agent: run?.agent ?? "box", text: text,
                                  cwd: run?.project, run: run?.id ?? TermRunID.short(owner)))
            }
        }
    }
}
