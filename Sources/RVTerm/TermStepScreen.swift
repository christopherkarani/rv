import Foundation

/// What the agent did in the box, drawn as in "rv term: see what the agent
/// does in the box": each turn titled by your prompt, then one timeline of
/// its steps (read, edit, run, said) and what crossed the wall, in the
/// order they happened. Earlier turns fold to one line; the newest is
/// open. Reads in a row fold into one line. The newest line is lit for a
/// moment.
extension TermRunScreen {
    /// How long a new step stays lit.
    static let stepLit: TimeInterval = 2

    /// One line of the open turn's timeline: a step, folded reads, or a
    /// wall line.
    enum StepItem: Equatable {
        case step(TermStep)
        case reads([TermStep])
        case wall(TermWallLine)

        var time: Date {
            switch self {
            case .step(let step): step.time
            case .reads(let steps): steps.first?.time ?? .distantPast
            case .wall(let line): line.time
            }
        }
    }

    /// The open turn's lines, oldest first: its steps with reads in a row
    /// folded, and the wall lines from its time.
    static func items(_ turn: TermStepTurn, next: Date?, run: TermRun, state: TermState) -> [StepItem] {
        var out: [StepItem] = []
        for step in turn.steps {
            if step.kind == .read || step.kind == .search, case .reads(let reads)? = out.last {
                out[out.count - 1] = .reads(reads + [step])
            } else if step.kind == .read || step.kind == .search {
                out.append(.reads([step]))
            } else {
                out.append(.step(step))
            }
        }
        if let said = turn.said {
            var line = TermStep(time: turn.ended ?? turn.lastActivity, kind: .said, subject: said, agent: run.facts.agent)
            if turn.saidError { line.ok = false }
            out.append(.step(line))
        }
        let from = turn.began.addingTimeInterval(-1)
        let to = next ?? .distantFuture
        for line in wallLines(run, state: state) where line.time >= from && line.time < to {
            out.append(.wall(line))
        }
        return out.sorted { $0.time < $1.time }
    }

    /// `▾ ⠹ turn 3  "now wire it to the API"   2 files · 7 commands   [1m 03s]`
    static func turnHeader(_ turn: TermStepTurn, number: Int, open: Bool, run: TermRun, state: TermState, width: Int) -> [TermSpan] {
        let working = run.isRunning && turn.ended == nil
        let mark: TermSpan = working ? TermSpan(spin(state.now) + " ", .watch)
            : turn.saidError ? TermSpan("✕ ", .stop) : TermSpan("✓ ", .ok)
        let prompt = turn.prompt.map { "\"\($0)\"" } ?? "work with no prompt in the log"
        let took = (turn.ended ?? (working ? state.now : turn.lastActivity)).timeIntervalSince(turn.began)
        let right: [TermSpan] = working ? [TermSpan(duration(took), .mute)]
            : [TermSpan(turn.summary, .mute), TermSpan("   [\(duration(took))]", .mute)]
        let room = max(8, width - length(right) - 16)
        return aligned([TermSpan(open ? "▾ " : "▸ ", .ghost), mark, TermSpan("turn \(number)  ", .fg),
                        TermSpan(TermScreen.fit(prompt, room), open ? .fg : .mute, bold: open)],
                       right: right, width: width)
    }

    /// One timeline line: `14:20:09  run    npm test -- settings    ✕ exit 1   6.2s`.
    static func itemLine(_ item: StepItem, run: TermRun, state: TermState, width: Int, indent: Int = 4) -> [TermSpan] {
        let pad = TermSpan(String(repeating: " ", count: indent))
        func clock(_ time: Date) -> TermSpan { TermSpan(TermScreen.clock(time, calendar: state.calendar, seconds: true) + "  ", .mute) }
        func kind(_ word: String, _ ink: TermInk) -> TermSpan { TermSpan(TermScreen.pad(word, 5) + "  ", ink) }
        let lit: Bool = switch item {
        case .step(let step): state.now.timeIntervalSince(step.finished ?? step.time) < stepLit
        case .reads(let steps): state.now.timeIntervalSince(steps.last?.time ?? .distantPast) < stepLit
        case .wall: false
        }
        let subjectInk: TermInk = lit ? .fg : .soft
        switch item {
        case .reads(let steps):
            let names = steps.map { TermTurn.lastName($0.subject) }
            var unique: [String] = []
            for name in names where !unique.contains(name) { unique.append(name) }
            let count = unique.count == 1 ? "" : "\(unique.count) files  "
            let shown = unique.prefix(2).joined(separator: ", ") + (unique.count > 2 ? ", +\(unique.count - 2)" : "")
            let word = steps.allSatisfy { $0.kind == .search } ? "find" : "read"
            return [pad, clock(steps[0].time), kind(word, .mute), TermSpan(TermScreen.fit(count + shown, width - indent - 18), .mute)]
        case .wall(let line):
            let stopNote = line.kind == .key ? (line.detail ?? "refused") : (line.note ?? "stopped")
            var note = switch line.verdict {
            case .stopped: "✕ " + stopNote
            case .failed: "✕ failed, not stopped"
            case .wouldStop: "◐ would stop"
            case .ran: "left the box"
            }
            if line.count > 1 { note += "   ×\(line.count)" }
            let noteInk: TermInk = line.verdict == .stopped ? .stop : line.verdict == .wouldStop ? .watch : .mute
            let left = [pad, clock(line.time), kind(line.kind.rawValue, .mute),
                        TermSpan(TermScreen.fit(line.subject + (line.kind == .key && line.verdict == .stopped
                                                    ? line.note.map { " · \($0)" } ?? "" : ""),
                                                max(8, width - indent - 18 - note.count - 2)),
                                 line.verdict == .stopped ? .stop : .soft)]
            return aligned(left, right: [TermSpan(note, noteInk)], width: width)
        case .step(let step):
            switch step.kind {
            case .said where step.ok == false:
                // The turn ended on an error from the model's side.
                return [pad, clock(step.time), kind("error", .stop),
                        TermSpan(TermScreen.fit(step.subject, width - indent - 18), .stop)]
            case .said:
                return [pad, clock(step.time), kind("said", .mute),
                        TermSpan(TermScreen.fit("\"\(step.subject)\"", width - indent - 18), .mute)]
            case .edit, .write:
                var right: [TermSpan] = []
                if let added = step.added, added > 0 || step.kind == .edit { right.append(TermSpan("+\(added)", .ok)) }
                if let removed = step.removed, removed > 0 { right.append(TermSpan(" −\(removed)", .stop)) }
                if step.kind == .write, step.added == nil { right = [TermSpan("new", .mute)] }
                if step.ok == false { right = [TermSpan("✕ failed", .stop)] }
                if step.isOpen, run.isRunning { right = [TermSpan(spin(state.now), .watch)] }
                let left = [pad, clock(step.time), kind(step.kind.rawValue, .go),
                            TermSpan(TermScreen.fit(step.subject, max(8, width - indent - 18 - length(right) - 2)), subjectInk, bold: lit)]
                return aligned(left, right: right, width: width)
            default:
                var right: [TermSpan] = []
                if step.isOpen {
                    if run.isRunning {
                        right = [TermSpan(spin(state.now) + "  ", .watch),
                                 TermSpan(duration(state.now.timeIntervalSince(step.time)), .mute)]
                    }
                } else if step.ok == false {
                    right = [TermSpan(step.exitCode.map { "✕ exit \($0)" } ?? "✕ failed", .stop),
                             TermSpan("   " + duration(step.took ?? 0), .mute)]
                } else if step.kind == .run {
                    right = [TermSpan("✓", .ok), TermSpan("   " + duration(step.took ?? 0), .mute)]
                }
                let word = step.kind == .run ? "run" : step.kind == .tool ? "tool" : step.kind.rawValue
                let left = [pad, clock(step.time), kind(word, step.kind == .run ? .agent : .mute),
                            TermSpan(TermScreen.fit(step.subject, max(8, width - indent - 18 - length(right) - 2)), subjectInk,
                                     bold: lit)]
                return aligned(left, right: right, width: width)
            }
        }
    }

    /// Every turn's header, the newest open with its timeline. When room
    /// runs out the open turn keeps its newest lines and says how many
    /// came before.
    static func stepColumn(_ run: TermRun, state: TermState, width: Int, room: Int) -> [[TermSpan]] {
        let turns = run.stepTurns
        guard let last = turns.indices.last else { return [[TermSpan("  No steps yet.", .mute)]] }
        var head: [[TermSpan]] = []
        for index in turns.indices.dropLast() {
            head.append(turnHeader(turns[index], number: index + 1, open: false, run: run, state: state, width: width))
        }
        let open = turnHeader(turns[last], number: last + 1, open: true, run: run, state: state, width: width)
        let found = items(turns[last], next: nil, run: run, state: state)
        let lines = found.map { itemLine($0, run: run, state: state, width: width) }
        // Folded turns give way first (three kept, the newest), then the
        // open turn's oldest lines.
        let space = max(2, room)
        var headRoom = head.count
        var lineRoom = lines.count
        if headRoom + 1 + lineRoom > space {
            headRoom = min(head.count, 3, max(0, space - 2))
            lineRoom = min(lines.count, space - 1 - headRoom)
            headRoom = min(head.count, space - 1 - lineRoom)
        }
        var out = Array(head.suffix(headRoom))
        if head.count > headRoom, headRoom > 0 {
            out[0] = [TermSpan("▸ ", .ghost), TermSpan("turns 1–\(head.count - headRoom + 1)", .mute),
                      TermSpan("  folded", .ghost)]
        }
        out.append(open)
        if lines.count > lineRoom, lineRoom > 1 {
            let kept = keptLines(found, room: lineRoom - 1)
            let hidden = lines.count - kept.count
            out.append([TermSpan("    … \(hidden) more \(hidden == 1 ? "line" : "lines")", .ghost)])
            out += kept.map { lines[$0] }
        } else {
            out += lines.suffix(lineRoom)
        }
        return out
    }

    /// Which of a turn's lines to keep when they don't all fit: the newest,
    /// but never at the cost of a failed command or a stop, which stay.
    static func keptLines(_ found: [TermRunScreen.StepItem], room: Int) -> [Int] {
        func alarm(_ item: TermRunScreen.StepItem) -> Bool {
            switch item {
            case .reads: false
            case .wall(let line): line.verdict == .stopped
            case .step(let step): step.ok == false
            }
        }
        let newestFirst = Array(found.indices.reversed())
        var kept = Array(newestFirst.filter { alarm(found[$0]) }.prefix(room))
        for index in newestFirst where kept.count < room && !kept.contains(index) { kept.append(index) }
        return kept.sorted()
    }

    /// The live run's verb: `running npm run build`, `editing src/a.ts`.
    static func doing(_ run: TermRun) -> String? {
        guard let step = run.currentStep else { return nil }
        let verb = switch step.kind {
        case .run: "running"
        case .edit: "editing"
        case .write: "writing"
        default: "using"
        }
        return "\(verb) \(step.kind == .run ? step.subject : TermTurn.lastName(step.subject))"
    }

    static func length(_ spans: [TermSpan]) -> Int { TermScreen.length(spans) }
}
