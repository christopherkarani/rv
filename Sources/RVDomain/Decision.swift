/// Pack-door deny payload. `Decision` is never Ask.
public struct Deny: Sendable, Equatable, Codable {
    public var ruleID: RuleID
    public var reason: String

    public init(ruleID: RuleID, reason: String) {
        self.ruleID = ruleID
        self.reason = reason
    }
}

/// Why evaluate could not finish. `Decision` is never Ask.
public enum IndeterminateReason: String, Sendable, Equatable, Codable {
    case budgetExhausted
    case commandTooLarge
    case corePacksUnavailable
    /// An inline interpreter/awk/sed program carries spawn, eval, delete,
    /// or secret-read markers and no judge was available to score it.
    case inlineProgramNeedsJudge
    /// An `rv` invocation that would weaken rv; the owner runs it in Terminal.
    case selfProtection
    /// A package-manager runner whose script graph could not be resolved
    /// (untracked cd, workspace run, malformed package.json, ...) and no
    /// judge was available to score it.
    case packageScriptUnresolved
    /// The program or git subcommand a command runs is not statically
    /// known: a same-line shell function, a variable head, a dynamic
    /// `eval`, a command after `source`, or an unknown git subcommand
    /// (an alias or extension defined outside the command line).
    case unresolvedInvocation
    /// rv ran out of time looking through the folders a search prints from
    /// for secret files. rv read the command itself, and nothing else in
    /// it stops.
    case secretSearchUnfinished
    /// Observe only: rv could not see what the command runs (a decoded or
    /// dynamic program, an unresolved alias), so an observe host sends it
    /// to Terminal instead of letting it run unchecked. Its own rule id, so
    /// logs and denial rows do not read as rv self-protection.
    case observeUnanalyzable = "observe.floor:unanalyzable"
}

/// Pack-door evaluate result: allow, deny, or indeterminate. Never Ask.
///
/// The one verdict type. The other `…Decision` types feed it, answer a
/// person's question, or record it; CONTEXT.md (Verdicts) says which.
public enum Decision: Sendable, Equatable {
    case allow
    case deny(Deny)
    case indeterminate(IndeterminateReason)
}

/// One line for logs and test failures: `allow`,
/// `deny core.git:reset-hard "discards work"`, `indeterminate budgetExhausted`.
/// Not user text: hooks and the CLI word a decision through RVPresentation.
extension Decision: CustomStringConvertible {
    public var description: String {
        switch self {
        case .allow: "allow"
        case .deny(let deny): "deny \(deny)"
        case .indeterminate(let reason): "indeterminate \(reason.rawValue)"
        }
    }
}

/// `core.git:reset-hard "discards work"`. The reason is quoted and escaped:
/// it can be judge text, so a newline or ESC must not reach a log raw.
extension Deny: CustomStringConvertible {
    public var description: String { "\(ruleID) \(reason.debugDescription)" }
}
