import RVDomain

/// The answers one evaluation has already derived from a piece of its text,
/// for the five scans every guard calls on every segment. A 4 KB `&&` chain
/// asked `tokenize` 8,499 times about 259 texts.
///
/// `EvaluationMemo` is passed `inout` to the steps of the door and may be
/// kept for the next identical call. These scans sit too deep for that, so
/// this memo is task-local: `forOneEvaluation` opens it, everything the
/// evaluation runs on that thread reads it, and it is freed at the end.
/// Outside an evaluation nothing is remembered.
///
/// Only a total function of its key belongs here: one that throws, takes a
/// `PatternBudget` or reads a clock, a probe or a task-local can end early,
/// and its cut-short answer would later be read as the full one.
/// `remember` takes no throwing closure for that reason. `ShellPipeline.unwrap`
/// is left out because its answer depends on `XargsCheckNesting`.
package struct DerivationMemo: Sendable {
    /// What one evaluation may hold. Past either bound nothing more is
    /// kept: later answers are derived each time, as without a memo.
    struct Limits: Sendable {
        var entries = 32_768
        var bytes = 8 << 20
    }

    struct Table<Key: Hashable & Sendable, Answer: Sendable>: Sendable {
        fileprivate(set) var answers: [Key: Answer] = [:]
        fileprivate(set) var asked = 0
        fileprivate(set) var derived = 0
    }

    var tokens = Table<ExactText, [ShellPipeline.Token]>()
    var segments = Table<ExactText, SegmentSteps>()
    var heredocs = Table<ExactText, HeredocMatch?>()
    var sinks = Table<SinkQuestion, Peel?>()
    var views = Table<ViewQuestion, ShellPipeline.MatchingDerivation>()
    private(set) var entries = 0
    private(set) var bytes = 0
    private let limits: Limits

    init(limits: Limits = Limits()) {
        self.limits = limits
    }

    private mutating func lookUp<Key, Answer>(
        _ key: Key, in table: WritableKeyPath<DerivationMemo, Table<Key, Answer>>
    ) -> Answer? {
        self[keyPath: table].asked += 1
        return self[keyPath: table].answers[key]
    }

    private mutating func keep<Key: MemoSized, Answer: MemoSized>(
        _ answer: Answer, for key: Key, in table: WritableKeyPath<DerivationMemo, Table<Key, Answer>>, bytes cost: Int
    ) {
        self[keyPath: table].derived += 1
        guard entries < limits.entries, cost <= limits.bytes - bytes else { return }
        entries += 1
        bytes += cost
        self[keyPath: table].answers[key] = answer
    }

    @TaskLocal static var current: Locked<DerivationMemo>?

    /// Runs `body` with a memo of its own, or with the one already open: a
    /// door called inside an evaluation is part of it.
    package static func forOneEvaluation<T>(_ body: () -> T) -> T {
        guard current == nil else { return body() }
        return $current.withValue(Locked(DerivationMemo()), operation: body)
    }

    /// The answer kept for `key`, or `derive`'s. `derive` runs outside the
    /// lock, since these scans call each other.
    static func remember<Key: MemoSized, Answer: MemoSized>(
        _ table: WritableKeyPath<DerivationMemo, Table<Key, Answer>> & Sendable, _ key: Key, _ derive: () -> Answer
    ) -> Answer {
        guard let memo = current else { return derive() }
        if let known = memo.withLock({ $0.lookUp(key, in: table) }) { return known }
        let made = derive()
        let cost = key.memoBytes + made.memoBytes
        memo.withLock { $0.keep(made, for: key, in: table, bytes: cost) }
        return made
    }
}

/// Text compared byte for byte. `String` calls `é` and `e` + U+0301 equal,
/// but the scans read bytes and hand back positions in them.
struct ExactText: Hashable, Sendable {
    var text: String

    init(_ text: String) {
        self.text = text
    }

    static func == (one: ExactText, other: ExactText) -> Bool {
        one.text == other.text && one.text.utf8.elementsEqual(other.text.utf8)
    }
}

struct SinkQuestion: Hashable, Sendable {
    var text: ExactText
    var workingDirectory: ExactText?
}

struct ViewQuestion: Hashable, Sendable {
    var input: ExactText
    var revealSearchOperands: Bool
}

/// About how much memory a value holds, for `DerivationMemo.Limits`.
protocol MemoSized: Sendable {
    var memoBytes: Int { get }
}

extension String: MemoSized {
    /// The value itself, a heap header and the text.
    var memoBytes: Int { 48 + utf8.count }
}

extension ExactText: MemoSized {
    var memoBytes: Int { text.memoBytes }
}

extension Array: MemoSized where Element: MemoSized {
    var memoBytes: Int { reduce(32) { $0 + $1.memoBytes } }
}

extension Optional: MemoSized where Wrapped: MemoSized {
    var memoBytes: Int { map(\.memoBytes) ?? 8 }
}

extension SinkQuestion: MemoSized {
    var memoBytes: Int { text.memoBytes + workingDirectory.memoBytes }
}

extension ViewQuestion: MemoSized {
    var memoBytes: Int { input.memoBytes + 8 }
}

extension ShellPipeline.Token: MemoSized {
    var memoBytes: Int { lexeme.memoBytes + 8 }
}

extension SegmentSteps: MemoSized {
    var memoBytes: Int { steps.memoBytes }
}

extension SegmentSteps.Step: MemoSized {
    var memoBytes: Int {
        switch self {
        case .command(let segment): segment.memoBytes
        case .word(.function(let name)): name.memoBytes
        case .word, .opens, .closes, .gap: 24
        }
    }
}

extension HeredocMatch: MemoSized {
    var memoBytes: Int { header.memoBytes + body.memoBytes + 40 }
}

extension Peel: MemoSized {
    var memoBytes: Int {
        switch self {
        case .notWrapper, .limited: 32
        case .next(let text, _, let folder): text.memoBytes + (folder?.rawValue).memoBytes
        }
    }
}

extension ShellPipeline.MatchingDerivation: MemoSized {
    var memoBytes: Int {
        view.rawValue.memoBytes + masked.memoBytes + assignmentValues.memoBytes + prefix.map(\.raw).memoBytes
    }
}
