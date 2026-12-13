import Foundation

/// Shareable compiled-rule document. English is provenance, not a matcher.
public struct PolicyDocument: Sendable, Equatable {
    public static let currentSchemaVersion = 1

    public var schemaVersion: Int
    public var rules: [PolicyDocumentRule]
    /// Absent means this layer does not speak. Overlay may raise `normal` → `strict`.
    public var safetyLevel: SafetyLevel?
    /// Literal file or directory paths. Host-auth catalog rows are never exempted.
    public var allowPaths: [String]

    public init(
        schemaVersion: Int = currentSchemaVersion,
        rules: [PolicyDocumentRule] = [],
        safetyLevel: SafetyLevel? = nil,
        allowPaths: [String] = []
    ) {
        self.schemaVersion = schemaVersion
        self.rules = rules
        self.safetyLevel = safetyLevel
        self.allowPaths = allowPaths
    }

    /// The rules that apply at `now`: a rule past its `expiresAt` is kept
    /// in the file (as the agent's cooldown record) but never matches.
    public func typedRules(origin: TypedRuleOrigin, at now: Date = Date()) -> [TypedRule] {
        rules.filter { $0.isLive(at: now) }.map { $0.typedRule(origin: origin) }
    }
}

/// One compiled row. `english` is optional provenance and is dropped at match time.
public struct PolicyDocumentRule: Sendable, Equatable, Codable {
    public var id: RuleID
    public var verdict: TypedRuleVerdict
    public var predicate: PolicyPredicate
    public var english: String?
    /// When the rule stops applying (Q4: an agent's rule saved without the
    /// owner's check lasts an hour). Nil: it lasts until removed. Whole
    /// Unix seconds, as `policy.toml` keeps it.
    public var expiresAt: Date?

    public init(
        id: RuleID,
        verdict: TypedRuleVerdict,
        predicate: PolicyPredicate,
        english: String? = nil,
        expiresAt: Date? = nil
    ) {
        self.id = id
        self.verdict = verdict
        self.predicate = predicate
        self.english = Self.normalizedEnglish(english)
        self.expiresAt = expiresAt.map { Date(timeIntervalSince1970: $0.timeIntervalSince1970.rounded(.down)) }
    }

    /// The rule applies at `now`: it has no end, or its end is later.
    public func isLive(at now: Date) -> Bool {
        expiresAt.map { now < $0 } ?? true
    }

    /// How long a rule saved without the owner's check lasts (Q4).
    public static let unconfirmedLifetime: TimeInterval = 60 * 60
    /// After such a rule ends, how long before another one for the same
    /// commands may be saved without the owner (as `GuardWindow`).
    public static let unconfirmedCooldown: TimeInterval = 6 * 60 * 60

    public func typedRule(origin: TypedRuleOrigin) -> TypedRule {
        TypedRule(id: id, predicate: predicate, verdict: verdict, origin: origin)
    }

    public static func normalizedEnglish(_ text: String?) -> String? {
        guard let text else { return nil }
        let collapsed = text
            .replacingOccurrences(of: "\r\n", with: " ")
            .replacingOccurrences(of: "\n", with: " ")
            .replacingOccurrences(of: "\r", with: " ")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return collapsed.isEmpty ? nil : collapsed
    }
}

extension PackID {
    public static let typedGit = PackID(unchecked: "typed.git")
}
