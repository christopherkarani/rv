import RVDomain
import RVPolicy

/// A typed rule tested on its examples (`rv rule "…"`, F4): each command
/// goes through rv's own unwrap and semantic analysis, and the rule's
/// predicate is matched against what the analyzer saw. A rule saves only
/// when every covered example matches and no untouched one does.
public struct RuleProof: Sendable, Equatable {
    public struct Example: Sendable, Equatable {
        public var command: String
        /// The example is one the rule must cover.
        public var shouldMatch: Bool
        /// The rule's predicate matched the analyzed command.
        public var matched: Bool
        public var passed: Bool { matched == shouldMatch }
    }

    public var examples: [Example]
    public var passed: Bool { examples.allSatisfy(\.passed) }

    public static func run(_ rule: PolicyDocumentRule) -> RuleProof {
        let set = RuleExamples.examples(for: rule.predicate)
        // No packs: only the analyzer's reading of each command counts here,
        // never which pack would also stop it.
        let session = EvaluateSession(snapshots: [], enabledPacks: [])
        func matched(_ command: String) -> Bool {
            if rule.predicate.isRestrictOnly { return OwnCommandRules.matches(rule.predicate, command: command) }
            let result = session.evaluateWithSemantics(
                EvaluationRequest(command: ShellCommand(rawValue: command), enabledPacks: []))
            switch result.analysis.innermost {
            case .git(let git): return PolicyMatch.matches(rule.predicate, action: git)
            case .filesystem(let filesystem): return PolicyMatch.matches(rule.predicate, action: filesystem)
            case .wrapper, .unwrapLimited, .unknown: return false
            }
        }
        let examples = set.covered.map { Example(command: $0, shouldMatch: true, matched: matched($0)) }
            + set.untouched.map { Example(command: $0, shouldMatch: false, matched: matched($0)) }
        return RuleProof(examples: examples)
    }
}
