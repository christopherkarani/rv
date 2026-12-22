/// Compiled matcher. English is not a field; the hook matches this form.
public struct TypedRule: Sendable, Equatable, Codable {
    public var id: RuleID
    public var predicate: PolicyPredicate
    public var verdict: TypedRuleVerdict
    public var origin: TypedRuleOrigin

    public init(
        id: RuleID,
        predicate: PolicyPredicate,
        verdict: TypedRuleVerdict,
        origin: TypedRuleOrigin
    ) {
        self.id = id
        self.predicate = predicate
        self.verdict = verdict
        self.origin = origin
    }
}

public enum TypedRuleVerdict: String, Sendable, Equatable, Codable, CaseIterable {
    case allow
    case ask
    case deny
}

/// The one verdict order: allow < ask < deny. Tighten-only merges take
/// `max`, so a merge never returns anything looser than its inputs
/// (`VerdictOrderTests`). Do not write another rank table: compare verdicts.
extension TypedRuleVerdict: Comparable {
    public static func < (lhs: TypedRuleVerdict, rhs: TypedRuleVerdict) -> Bool {
        lhs.strictness < rhs.strictness
    }

    /// The only rank table; private so callers compare verdicts instead.
    private var strictness: Int {
        switch self {
        case .allow: 0
        case .ask: 1
        case .deny: 2
        }
    }
}

public enum TypedRuleOrigin: String, Sendable, Equatable, Codable {
    case builtin
    case machine
    case repo
}
