import RVDomain
import Testing

/// The three laws `VerdictFloor.hold` enforces for every floor, checked
/// over every pair of a representative set of results (each outcome
/// kind, pinned and unpinned denies, each review bind).
@Suite struct VerdictFloorLawTests {
    static let gitDeny = Deny(ruleID: RuleID(pack: .coreGit, pattern: "reset-hard"), reason: "r")
    static let secretDeny = Deny(ruleID: RuleID(pack: .coreSecrets, pattern: "ssh"), reason: "s")
    static let builtinDeny = Deny(ruleID: RuleID(pack: ActionPolicyEngine.Builtin.pack, pattern: "x"), reason: "b")

    static var samples: [EvaluationResult] {
        let outcomes: [EvaluationOutcome] = [
            .quickRejected, .plain,
            .safeOnly(SafeMatch(packID: .coreGit, patternName: "status")),
            .deny(gitDeny, matched: nil), .deny(secretDeny, matched: nil), .deny(builtinDeny, matched: nil),
            .indeterminate(.budgetExhausted), .indeterminate(.selfProtection), .indeterminate(.commandTooLarge),
        ]
        let binds: [BoundReview?] = [nil, .allow, .deny(gitDeny), .mandatoryHuman(gitDeny)]
        return outcomes.flatMap { outcome in
            binds.map { EvaluationResult(outcome: outcome, matchingView: MatchingView("x"), analysis: .unknown, boundReview: $0) }
        }
    }

    @Test func aStopNeverBecomesAllow() {
        for original in Self.samples where original.decision != .allow {
            for proposed in Self.samples {
                #expect(VerdictFloor.hold(original, proposed).decision != .allow)
            }
        }
    }

    @Test func aPinnedDenyNeverBecomesUnlockable() {
        for original in Self.samples where HookAuthorization.isPinned(original) {
            guard case .deny = original.decision else { continue }
            for proposed in Self.samples {
                let held = VerdictFloor.hold(original, proposed)
                if case .deny = held.decision { #expect(HookAuthorization.isPinned(held)) }
            }
        }
    }

    /// An indeterminate is run in Terminal or not at all; a floor must not
    /// trade it for a deny a person can unlock.
    @Test func anIndeterminateNeverBecomesUnlockable() {
        for original in Self.samples {
            guard case .indeterminate = original.decision else { continue }
            for proposed in Self.samples {
                let held = VerdictFloor.hold(original, proposed)
                if case .deny = held.decision { #expect(HookAuthorization.isPinned(held)) }
            }
        }
    }

    /// Anything that does not loosen passes through unchanged.
    @Test func aTighterProposalIsKept() {
        for original in Self.samples where original.decision == .allow {
            for proposed in Self.samples {
                #expect(VerdictFloor.hold(original, proposed) == proposed)
            }
        }
    }

    /// `hold` is idempotent: holding against a held result changes nothing.
    @Test func holdIsIdempotent() {
        for original in Self.samples {
            for proposed in Self.samples {
                let once = VerdictFloor.hold(original, proposed)
                #expect(VerdictFloor.hold(original, once) == once)
            }
        }
    }
}
