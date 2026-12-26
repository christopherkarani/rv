import Foundation

/// A word that shapes which commands run, and in which order: what
/// `SegmentHeadState` takes off a segment, and the `fi`, `done` and `for`
/// it leaves on.
enum ShellStructureWord: Equatable, Sendable {
    case `if`, then, elif, `else`, fi
    case `while`, until, `for`, `do`, done
    case `case`, arm, esac
    case not
    /// The command runs beside this shell, in one of its own.
    case coproc
    /// `name() `; the body follows.
    case function(String)

    init?(leading word: String) {
        switch word {
        case "if": self = .if
        case "then": self = .then
        case "elif": self = .elif
        case "else": self = .else
        case "while": self = .while
        case "until": self = .until
        case "do": self = .do
        case "!": self = .not
        case "coproc": self = .coproc
        default: return nil
        }
    }

    /// The structure a command text opens or closes itself: it stays a
    /// segment (`done < list.txt`, `for f in a b`, `then` alone on a line).
    init?(command text: String) {
        let word = String(text.prefix { $0.isLetter || $0 == "!" })
        let after = text.dropFirst(word.count).first
        guard after == nil || after?.isWhitespace == true || after == "<" || after == ">" else { return nil }
        switch word {
        case "fi": self = .fi
        case "done": self = .done
        case "for", "select":
            guard after != nil else { return nil }
            self = .for
        default:
            guard after == nil else { return nil }
            self.init(leading: word)
        }
    }
}

/// What stands between two commands.
enum SegmentConnector: Equatable, Sendable {
    case next, and, or, pipe, background
    /// `;&` and `;;&`: the next arm of a `case` runs too.
    case fallThrough

    /// The connector a gap of the splitter (`TopLevelPiece.gap`) holds.
    init(gap: String) {
        var text = gap.drop(while: \.isWhitespace)
        // The matching view writes `X=$(a) && b` as `$(a) ; && b`.
        let rest = text.dropFirst().drop(while: \.isWhitespace)
        if text.first == ";", rest.hasPrefix("&&") || rest.hasPrefix("||") { text = rest }
        if text.hasPrefix("&&") {
            self = .and
        } else if text.hasPrefix("||") {
            self = .or
        } else if text.hasPrefix("|") {
            self = .pipe
        } else if text.hasPrefix("&") {
            self = .background
        } else if text.hasPrefix(";&") || text.hasPrefix(";;&") {
            self = .fallThrough
        } else {
            self = .next
        }
    }
}

/// Commands that run together, apart from the ones around them.
enum SegmentScope: Equatable, Sendable {
    /// `{ …; }`: in the same shell.
    case group
    /// `( … )`: in a shell of its own.
    case subshell
    /// `$( … )`, backticks, and the redirect after a group: beside the
    /// command they are written in, moving nothing.
    case aside
}

/// The steps of a text, its commands in the order `splitSegments` lists them.
struct SegmentSteps: Sendable {
    enum Step: Sendable {
        case command(String)
        case word(ShellStructureWord)
        case opens(SegmentScope)
        case closes
        case gap(SegmentConnector)
    }

    private(set) var steps: [Step] = []

    init(_ text: String) {
        self = DerivationMemo.remember(\.segments, ExactText(text)) {
            var found = SegmentSteps()
            expandSegment(text, depth: 0, numbers: numericShellNames(text), into: &found)
            return found
        }
    }

    private init() {}

    /// The commands alone.
    var commands: [String] {
        steps.compactMap { if case .command(let segment) = $0 { segment } else { nil } }
    }

    fileprivate mutating func command(_ text: String) { steps.append(.command(text)) }
    fileprivate mutating func word(_ word: ShellStructureWord) { steps.append(.word(word)) }
    fileprivate mutating func opens(_ scope: SegmentScope) { steps.append(.opens(scope)) }
    fileprivate mutating func closes() { steps.append(.closes) }
    fileprivate mutating func gap(_ text: String) { steps.append(.gap(SegmentConnector(gap: text))) }
}

/// Splits shell text into executable segments. Separators: `&&`, `||`,
/// `;`, `|`, newline, and single `&` (background). Grouping
/// (`(...)`, `{...}`) is peeled and re-split; `$(...)`/backtick inners
/// are emitted as extra segments (they execute). Step 8B §24: a benign
/// prefix must not hide a risky later segment.
func splitSegments(_ text: String) -> [String] { SegmentSteps(text).commands }

/// Bounded recursion over grouping/substitution. Every recursion strictly
/// shortens its input; the depth cap is a backstop.
private let maxSegmentDepth = 8

private func expandSegment(_ text: String, depth: Int, numbers: Set<String>, into sink: inout SegmentSteps) {
    let parts = splitTopLevelWithGaps(text).parts
    guard depth < maxSegmentDepth else {
        for part in parts {
            sink.command(part.piece)
            sink.gap(part.gap)
        }
        sink.command(unscannableSegment)
        return
    }
    func expand(_ inner: String, as scope: SegmentScope, into sink: inout SegmentSteps) {
        sink.opens(scope)
        expandSegment(inner, depth: depth + 1, numbers: numbers, into: &sink)
        sink.closes()
    }
    func expandSubstitutions(of text: String, into sink: inout SegmentSteps) {
        for inner in substitutionInners(text, numbers: numbers) { expand(inner, as: .aside, into: &sink) }
    }
    var heads = SegmentHeadState()
    for part in parts {
        let rawPiece = part.piece
        let stripped = heads.strip(rawPiece)
        for word in heads.structure { sink.word(word) }
        // A stripped head (`case $(cmd) in`, arm patterns) still executes
        // its substitutions, even when no command text remains.
        let dropped = stripped.map { rawPiece.hasSuffix($0) ? String(rawPiece.dropLast($0.count)) : rawPiece }
            ?? rawPiece
        if dropped.isEmpty == false { expandSubstitutions(of: dropped, into: &sink) }
        if let piece = stripped {
            let scope: SegmentScope = piece.drop(while: \.isWhitespace).first == "(" ? .subshell : .group
            if let peeled = peelGrouping(piece) {
                expand(peeled, as: scope, into: &sink)
            } else if let (inner, redirect) = groupingWithRedirectTail(piece) {
                // `( cmd ) > file`: the group's commands, plus the redirect alone.
                expand(inner, as: scope, into: &sink)
                sink.opens(.aside)
                sink.command(": " + redirect)
                sink.closes()
            } else {
                if let word = ShellStructureWord(command: piece) { sink.word(word) }
                // A head that is still `{`/`(` but does not peel was not understood.
                sink.command(startsWithGroupOpener(piece) ? unscannableSegment : piece)
                expandSubstitutions(of: piece, into: &sink)
            }
        }
        sink.gap(part.gap)
    }
}
