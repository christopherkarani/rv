import Foundation

/// Which changes the changes page shows. The box numbers its turns newest
/// first, from 1; rv term keeps that numbering here, so nothing is
/// translated on the way to the guest.
public enum TermChangeSpan: Equatable, Sendable {
    /// What changed since the newest turn ended (the turn in progress).
    case now
    /// What box turn `back` changed: 1 is the newest finished turn.
    case turn(back: Int)
    /// Everything since the run's record began.
    case all

    public var label: String {
        switch self {
        case .now: "since the last turn"
        case .turn(1): "the newest turn"
        case .turn(let back): "\(back) turns back"
        case .all: "the whole run"
        }
    }
}

/// One file on the changes page.
public struct TermChangedFile: Equatable, Sendable {
    public var name: String
    /// Nil for a binary file.
    public var added: Int?
    public var removed: Int?
    /// `u` took it back on this page.
    public var takenBack = false

    public init(name: String, added: Int?, removed: Int?) {
        self.name = name
        self.added = added
        self.removed = removed
    }
}

/// One checkpoint the rewind page offers.
public struct TermRewindTurn: Equatable, Sendable {
    /// The box's number: 1 is the newest.
    public var back: Int
    public var ended: Date
    public var files: Int
    public var names: [String]
    public var start: Bool

    public init(back: Int, ended: Date, files: Int, names: [String], start: Bool = false) {
        self.back = back
        self.ended = ended
        self.files = files
        self.names = names
        self.start = start
    }
}

/// What rewinding to a turn would take back, from the box.
public struct TermRewindPreview: Equatable, Sendable {
    public var back: Int
    public var turnsBack: Int
    public var files: [TermChangedFile]
    public var total: Int

    public init(back: Int, turnsBack: Int, files: [TermChangedFile], total: Int) {
        self.back = back
        self.turnsBack = turnsBack
        self.files = files
        self.total = total
    }
}

/// `c`: a box run's changes, file by file, with `u` to take one back.
public struct TermChanges: Equatable, Sendable {
    public static let spansBack = 5

    public var run: String
    public var project: String
    public var span: TermChangeSpan = .now
    /// Nil while the box is asked.
    public var files: [TermChangedFile]?
    public var total = 0
    public var selected = 0
    /// The picked file's diff, terminal-safe; nil while asked.
    public var diff: [String]?
    public var cut = false
    /// When the list arrived: rows pop in one after another from here.
    public var arrived: Date?
    /// `u` was pressed: ⏎ or y takes the picked file back.
    public var confirming = false
    /// Why the box could not answer.
    public var unavailable: String?

    public init(run: String, project: String) {
        self.run = run
        self.project = project
    }

    public var picked: TermChangedFile? { files?[safe: selected] }

    /// The spans ← → walk, in order.
    public static let spans: [TermChangeSpan] = [.now] + (1...spansBack).map { .turn(back: $0) } + [.all]
}

/// `U`: pick a turn to rewind to, see what goes back, then y.
public struct TermRewind: Equatable, Sendable {
    public var run: String
    public var project: String
    /// Nil while the box is asked.
    public var turns: [TermRewindTurn]?
    public var selected = 0
    public var preview: TermRewindPreview?
    /// Why the box could not say what the picked turn takes back.
    public var previewUnavailable: String?
    public var arrived: Date?
    public var unavailable: String?

    public init(run: String, project: String) {
        self.run = run
        self.project = project
    }

    public var picked: TermRewindTurn? { turns?[safe: selected] }
}

/// What the command should ask or do in the box next.
public enum TermBoxCall: Equatable, Sendable {
    case stat(project: String, span: TermChangeSpan)
    case diff(project: String, span: TermChangeSpan, path: String)
    case restore(project: String, back: Int, path: String)
    case turns(project: String)
    case preview(project: String, back: Int)
    case rewind(project: String, back: Int)
    case redo(project: String)
}

extension TermState {
    /// How long apart rows pop in, and how long a new row stays lit.
    static let popGap: TimeInterval = 0.06
    static let popLit: TimeInterval = 0.6

    /// The box call the command should make, once.
    public mutating func takeBoxCall() -> TermBoxCall? {
        defer { boxCall = nil }
        return boxCall
    }

    /// Whether rows on the changes or rewind page are still popping in.
    var popping: Bool {
        if let changes, changes.files == nil || (changes.diff == nil && changes.files?.isEmpty == false) { return true }
        if let rewind, rewind.turns == nil { return true }
        if let rewind, rewind.preview == nil, rewind.previewUnavailable == nil, rewind.turns?.isEmpty == false { return true }
        let arrived = changes?.arrived ?? rewind?.arrived
        let count = changes?.files?.count ?? rewind?.turns?.count ?? 0
        guard let arrived else { return false }
        return now.timeIntervalSince(arrived) < Double(min(count, 12)) * Self.popGap + Self.popLit
    }

    /// Row `index` of a list that arrived at `arrived`: hidden, lit, or settled.
    public func pop(_ index: Int, arrived: Date?) -> TermPop {
        guard let arrived else { return .settled }
        let at = arrived.addingTimeInterval(Double(min(index, 12)) * Self.popGap)
        if now < at { return .hidden }
        return now.timeIntervalSince(at) < Self.popLit ? .lit : .settled
    }

    // MARK: - Opening

    /// `c` on a box run.
    mutating func openChanges(_ run: TermRun) {
        guard run.isRunning else {
            message = TermMessage(text: "\(run.facts.agent)'s box is asleep. Its changes show while it runs; h brings them home.",
                                  at: now, hold: Self.instructionWindow)
            return
        }
        changes = TermChanges(run: run.id, project: run.facts.project)
        boxCall = .stat(project: run.facts.project, span: .now)
    }

    /// `U` on a box run.
    mutating func openRewind(_ run: TermRun) {
        guard run.isRunning else {
            message = TermMessage(text: "\(run.facts.agent)'s box is asleep. Turns rewind while it runs.", at: now,
                                  hold: Self.instructionWindow)
            return
        }
        guard canAnswer else {
            message = TermMessage(text: "Rewind it at your own terminal", command: "cd \(run.facts.project) && rv undo --list",
                                  at: now, hold: Self.instructionWindow)
            return
        }
        rewind = TermRewind(run: run.id, project: run.facts.project)
        boxCall = .turns(project: run.facts.project)
    }

    /// `r`: bring back what the last undo or rewind took back.
    mutating func redo(_ run: TermRun) {
        guard run.isRunning else {
            message = TermMessage(text: "\(run.facts.agent)'s box is asleep. Redo works while it runs.", at: now)
            return
        }
        guard canAnswer else {
            message = TermMessage(text: "Redo needs you at your own terminal", at: now)
            return
        }
        boxCall = .redo(project: run.facts.project)
        message = TermMessage(text: "Bringing back the last rewind", at: now, hold: Self.instructionWindow)
    }

    // MARK: - Answers from the box

    /// The file list for the changes page (nil: the box did not answer).
    public mutating func applyStat(_ files: [TermChangedFile]?, total: Int, unavailable: String? = nil) {
        guard var page = changes else { return }
        page.files = files ?? []
        page.total = files == nil ? 0 : total
        page.unavailable = files == nil ? (unavailable ?? "The box did not answer") : nil
        page.selected = 0
        page.diff = nil
        page.arrived = now
        changes = page
        if let first = page.files?.first { boxCall = .diff(project: page.project, span: page.span, path: first.name) }
    }

    /// The picked file's diff.
    public mutating func applyDiff(_ lines: [String]?, cut: Bool, for path: String) {
        guard var page = changes, page.picked?.name == path else { return }
        page.diff = (lines ?? ["The box did not answer"]).map(TermText.clean)
        page.cut = cut
        changes = page
    }

    /// What came of `u` on a file.
    public mutating func finishRestore(ok: Bool, line: String, path: String) {
        if ok, var page = changes, let index = page.files?.firstIndex(where: { $0.name == path }) {
            page.files?[index].takenBack = true
            changes = page
        }
        message = TermMessage(text: (ok ? "✓ " : "✕ ") + line, at: now, hold: Self.instructionWindow)
    }

    /// The box's checkpoints for the rewind page, newest first.
    public mutating func applyTurns(_ turns: [TermRewindTurn]?, unavailable: String? = nil) {
        guard var page = rewind else { return }
        page.turns = turns ?? []
        page.unavailable = turns == nil ? (unavailable ?? "The box did not answer") : nil
        page.selected = 0
        page.arrived = now
        rewind = page
        if let first = page.turns?.first { boxCall = .preview(project: page.project, back: first.back) }
    }

    /// What rewinding to the picked turn takes back (nil: the box did not answer).
    public mutating func applyPreview(_ preview: TermRewindPreview?, unavailable: String? = nil) {
        guard var page = rewind else { return }
        // An answer about another turn is no answer for the picked one.
        page.preview = preview?.back == page.picked?.back ? preview : nil
        page.previewUnavailable = page.preview == nil ? (unavailable ?? "The box did not answer") : nil
        rewind = page
    }

    /// What came of a rewind or redo.
    public mutating func finishRewind(ok: Bool, line: String) {
        if ok { rewind = nil }
        message = TermMessage(text: (ok ? "✓ " : "✕ ") + line, at: now, hold: Self.instructionWindow)
    }

    // MARK: - Keys

    mutating func pressOnChanges(_ input: TermInput) -> Bool {
        guard var page = changes else { return true }
        if page.confirming {
            page.confirming = false
            changes = page
            if input == .enter || input == .yes, let file = page.picked, !file.takenBack, case .turn(let back) = page.span {
                boxCall = .restore(project: page.project, back: back, path: file.name)
            }
            return true
        }
        let count = page.files?.count ?? 0
        switch input {
        case .quit: return false
        case .navigation(.escape): changes = nil
        case .up, .down:
            guard count > 0 else { break }
            page.selected = max(0, min(count - 1, page.selected + (input == .down ? 1 : -1)))
            page.diff = nil
            changes = page
            if let file = page.picked { boxCall = .diff(project: page.project, span: page.span, path: file.name) }
        case .left, .right:
            let spans = TermChanges.spans
            let index = spans.firstIndex(of: page.span) ?? 0
            let next = max(0, min(spans.count - 1, index + (input == .right ? 1 : -1)))
            guard next != index else { break }
            page.span = spans[next]
            page.files = nil
            page.diff = nil
            page.arrived = nil
            changes = page
            boxCall = .stat(project: page.project, span: page.span)
        case .undo:
            guard canAnswer else {
                message = TermMessage(text: "Take files back at your own terminal", at: now)
                break
            }
            guard let file = page.picked, !file.takenBack else { break }
            guard case .turn = page.span else {
                message = TermMessage(text: "Pick a turn with ← → to take a file back to before it", at: now)
                break
            }
            page.confirming = true
            changes = page
        default: break
        }
        return true
    }

    mutating func pressOnRewind(_ input: TermInput) -> Bool {
        guard var page = rewind else { return true }
        let count = page.turns?.count ?? 0
        switch input {
        case .quit: return false
        case .navigation(.escape): rewind = nil
        case .up, .down:
            guard count > 0 else { break }
            let next = max(0, min(count - 1, page.selected + (input == .down ? 1 : -1)))
            guard next != page.selected else { break }
            page.selected = next
            page.preview = nil
            page.previewUnavailable = nil
            rewind = page
            if let turn = page.picked { boxCall = .preview(project: page.project, back: turn.back) }
        case .enter, .yes:
            guard let turn = page.picked else { break }
            if page.previewUnavailable != nil {
                page.previewUnavailable = nil
                rewind = page
                boxCall = .preview(project: page.project, back: turn.back)
                break
            }
            guard page.preview != nil else { break }
            if turn.back == 1, page.preview?.total == 0 {
                message = TermMessage(text: "Nothing to take back: the box is at the end of its newest turn", at: now)
                break
            }
            boxCall = .rewind(project: page.project, back: turn.back)
            message = TermMessage(text: "Rewinding", at: now, hold: Self.instructionWindow)
        case .redo:
            boxCall = .redo(project: page.project)
        default: break
        }
        return true
    }
}

/// How a popping row draws.
public enum TermPop: Equatable, Sendable {
    case hidden
    case lit
    case settled
}
