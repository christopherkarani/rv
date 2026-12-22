/// Closed evaluation zone. Carried on `ActionPolicyExplanation` so two runs
/// can compare zone + rule + reason without a full explain pipeline.
package enum ActionPolicyZone: String, Sendable, Equatable, Codable {
    case hardAllow
    case mandatoryHuman
    case hardDeny
    case reviewEligible
}

/// Deterministic hard-policy verdict produced by `ActionPolicyEngine`.
///
/// Not `Decision`: it has two ask zones (`mandatoryHuman`, `reviewEligible`)
/// that `Decision` never has. `BoundReview.decision` projects it onto
/// `Decision`, failing closed (an ask is a deny).
public enum HardPolicyDecision: Sendable, Equatable, Codable {
    case hardAllow
    case hardDeny(Deny)
    case mandatoryHuman(Deny)
    /// Reviewer advice may apply only in this zone. `fallback` is the Ask/Deny
    /// that wins when the review is missing, weak, or conflicting.
    case reviewEligible(fallback: Deny)

    package var zone: ActionPolicyZone {
        switch self {
        case .hardAllow:
            return .hardAllow
        case .hardDeny:
            return .hardDeny
        case .mandatoryHuman:
            return .mandatoryHuman
        case .reviewEligible:
            return .reviewEligible
        }
    }
}

/// Authorization after hard policy and optional advisory review.
public enum BoundReview: Sendable, Equatable {
    case allow
    case deny(Deny)
    case mandatoryHuman(Deny)

    /// Fail-closed projection onto evaluate `Decision`. Ask maps to deny.
    public var decision: Decision {
        switch self {
        case .allow:
            return .allow
        case .deny(let deny), .mandatoryHuman(let deny):
            return .deny(deny)
        }
    }

    /// Pack-door BoundReview when the Evaluate session field is nil.
    /// Pack allow / indeterminate → `.allow`. Pack deny → `.deny`.
    /// Never runs `ActionPolicyEngine`. When the field is present, returns it.
    /// Hook door and encode read `EvaluationResult.live.bound`.
    public static func packProjected(from result: EvaluationResult) -> BoundReview {
        if let bound = result.boundReview {
            return bound
        }
        switch result.decision {
        case .allow, .indeterminate:
            return .allow
        case .deny(let deny):
            return .deny(deny)
        }
    }
}

/// Pure bind of hard policy to a review `Result`. Callers await the reviewer
/// outside Domain; provider identity never enters this type.
package enum ReviewBind: Sendable {
    package static func apply(
        hardDecision: HardPolicyDecision,
        review: Result<ActionReview, ActionReviewerError>
    ) -> BoundReview {
        switch hardDecision {
        case .hardAllow:
            return .allow
        case .hardDeny(let deny):
            return .deny(deny)
        case .mandatoryHuman(let deny):
            return .mandatoryHuman(deny)
        case .reviewEligible(let fallback):
            return bindEligible(fallback: fallback, review: review)
        }
    }

    private static func bindEligible(
        fallback: Deny,
        review: Result<ActionReview, ActionReviewerError>
    ) -> BoundReview {
        switch review {
        case .failure:
            return .mandatoryHuman(fallback)
        case .success(let actionReview):
            guard actionReview.confidence.isSufficientToAdvise else {
                return .mandatoryHuman(fallback)
            }
            switch actionReview.body {
            case .conflicting:
                return .mandatoryHuman(fallback)
            case .aligned(.allow, category: .allow):
                return .allow
            case .aligned(.deny, category: .deny):
                return .deny(fallback)
            case .aligned:
                return .mandatoryHuman(fallback)
            }
        }
    }
}
