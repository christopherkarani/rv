/// The segments of a text, with where another shell runs some of them: a
/// `cd` there ends with it (`cd /etc && (cd ~/p) && rm x` deletes `/etc/x`).
enum SegmentStep: Equatable, Sendable {
    case command(String)
    case enters(SegmentScope)
    case leaves
}

/// Why a `cd` in some segments may not reach the ones after them.
enum SegmentScope: CaseIterable {
    /// A subshell, a substitution, a part of a pipeline or of a list run
    /// with `&`, a program (`bash -c`).
    case ownShell
    /// The last part of a pipeline: bash runs it in a subshell, zsh does not.
    case pipeEnd
    /// A function's body: it runs where the function is called.
    case functionBody
}

/// Splits shell text into executable segments. Separators: `&&`, `||`,
/// `;`, `|`, newline, and single `&` (background). Grouping
/// (`(...)`, `{...}`) is peeled and re-split; `$(...)`/backtick inners
/// are emitted as extra segments (they execute). Step 8B §24: a benign
/// prefix must not hide a risky later segment.
func splitSegments(_ text: String) -> [String] {
    segmentSteps(text).commands
}

/// `splitSegments`, with the scopes around the segments.
func segmentSteps(_ text: String) -> [SegmentStep] {
    DerivationMemo.remember(\.segments, ExactText(text)) {
        expandSegment(text, depth: 0, numbers: numericShellNames(text))
    }
}

extension [SegmentStep] {
    var commands: [String] {
        compactMap { if case .command(let segment) = $0 { segment } else { nil } }
    }

    mutating func append(contentsOf steps: [SegmentStep], in scope: SegmentScope) {
        append(.enters(scope))
        append(contentsOf: steps)
        append(.leaves)
    }

    /// The steps with each command replaced by the steps `expand` reads in it.
    func expandingCommands(_ expand: (String) -> [SegmentStep]) -> [SegmentStep] {
        flatMap { step in
            if case .command(let segment) = step { expand(segment) } else { [step] }
        }
    }

    func droppingFirstCommand() -> [SegmentStep] {
        var steps = self
        let first = steps.firstIndex { if case .command = $0 { true } else { false } }
        if let first { steps.remove(at: first) }
        return steps
    }

    /// Puts everything from `start` on in `scope`.
    fileprivate mutating func enclose(from start: Int, in scope: SegmentScope) {
        guard start < count else { return }
        insert(.enters(scope), at: start)
        append(.leaves)
    }
}

/// Bounded recursion over grouping/substitution. Every recursion strictly
/// shortens its input; the depth cap is a backstop.
private let maxSegmentDepth = 8

private func expandSegment(_ text: String, depth: Int, numbers: Set<String>) -> [SegmentStep] {
    let parts = splitTopLevelWithGaps(text).parts
    guard depth < maxSegmentDepth else { return parts.map { .command($0.piece) } + [.command(unscannableSegment)] }
    var out: [SegmentStep] = []
    out.reserveCapacity(parts.count * 2)
    func addSubstitutions(of piece: String) {
        for inner in substitutionInners(piece, numbers: numbers) {
            out.append(contentsOf: expandSegment(inner, depth: depth + 1, numbers: numbers), in: .ownShell)
        }
    }
    var heads = SegmentHeadState()
    var lists = ListScopes()
    for (rawPiece, gap) in parts {
        lists.begin(rawPiece, at: out.count)
        defer { lists.end(rawPiece, gap: gap, in: &out) }
        let stripped = heads.strip(rawPiece)
        // A stripped head (`case $(cmd) in`, arm patterns) still executes
        // its substitutions, even when no command text remains.
        let dropped = stripped.map { rawPiece.hasSuffix($0) ? String(rawPiece.dropLast($0.count)) : rawPiece }
            ?? rawPiece
        if dropped.isEmpty == false { addSubstitutions(of: dropped) }
        guard let piece = stripped else { continue }
        let start = out.count
        if let peeled = peelGrouping(piece) {
            out.append(contentsOf: expandSegment(peeled, depth: depth + 1, numbers: numbers))
            if piece.first == "(" { out.enclose(from: start, in: .ownShell) }
        } else if let (inner, redirect) = groupingWithRedirectTail(piece) {
            // `( cmd ) > file`: the group's commands, plus the redirect alone.
            out.append(contentsOf: expandSegment(inner, depth: depth + 1, numbers: numbers))
            if piece.first == "(" { out.enclose(from: start, in: .ownShell) }
            out.append(.command(": " + redirect))
        } else if startsWithGroupOpener(piece) {
            // A head that is still `{`/`(` but does not peel was not understood.
            out.append(.command(unscannableSegment))
            addSubstitutions(of: piece)
        } else {
            out.append(.command(piece))
            addSubstitutions(of: piece)
        }
        if let scope = scopeOpened(by: dropped) { out.enclose(from: start, in: scope) }
    }
    return out
}

/// What the head taken off a piece says of the shell that runs the rest:
/// `f() `, `function f `, `coproc `.
private func scopeOpened(by head: String) -> SegmentScope? {
    let words = head.split(whereSeparator: \.isWhitespace)
    if words.contains("function") || words.joined().hasSuffix("()") { return .functionBody }
    return words.contains("coproc") ? .ownShell : nil
}

/// Where the current list and the current command of a pipeline began, for
/// each loop, `if` and `case` still open. A structure it cannot follow puts
/// less in a scope, which reads as one flat list.
private struct ListScopes {
    private struct Frame {
        var list: Int
        var member: Int
        var inPipeline = false
    }

    private var frames = [Frame(list: 0, member: 0)]

    mutating func begin(_ piece: String, at start: Int) {
        for _ in 0..<max(0, compoundDepthChange(piece)) { frames.append(Frame(list: start, member: start)) }
    }

    mutating func end(_ piece: String, gap: String, in steps: inout [SegmentStep]) {
        if compoundDepthChange(piece) < 0, frames.count > 1 { frames.removeLast() }
        var frame = frames.removeLast()
        defer { frames.append(frame) }
        let connector = gap.filter { $0.isWhitespace == false }
        if connector == "|" || connector == "|&" {
            steps.enclose(from: frame.member, in: .ownShell)
            frame.inPipeline = true
            frame.member = steps.count
            return
        }
        if frame.inPipeline { steps.enclose(from: frame.member, in: .pipeEnd) }
        frame.inPipeline = false
        if connector.hasPrefix("&"), connector != "&&" { steps.enclose(from: frame.list, in: .ownShell) }
        frame.member = steps.count
        if connector != "&&", connector != "||" { frame.list = steps.count }
    }

    /// +1 for a piece that opens a loop, `if` or `case`, -1 for one that
    /// closes it, wherever the words before it (`then`, `do`) leave it.
    private func compoundDepthChange(_ piece: String) -> Int {
        for word in piece.split(whereSeparator: \.isWhitespace) {
            switch word {
            case "then", "do", "else", "!", "time", "{": continue
            case "for", "while", "until", "if", "case", "select": return 1
            case "done", "fi", "esac": return -1
            default: return 0
            }
        }
        return 0
    }
}
