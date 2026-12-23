import Foundation
import RVDomain
import RVHistory

public struct RulePinStore: Sendable {
    public var baseDirectory: URL

    public init(baseDirectory: URL) {
        self.baseDirectory = baseDirectory
    }

    /// Exact-command pins require a T1 `matchingView` (Policy does not peel).
    /// Typed git-push pins ignore it; their identity is the predicate.
    /// M-07: callers holding exact text pass `maskedSegments` so the pinned
    /// entry binds the hidden payload; nil pins legacy (fail closed on
    /// masked spends, like any ambiguous stored view).
    public func save(
        record: PendingApproval,
        polarity: PinnedRulePolarity,
        draft: String,
        now: Date,
        matchingView: MatchingView? = nil,
        maskedSegments: [String]? = nil,
        by authority: borrowing ChangeAuthority
    ) throws -> RuleSaveOutcome {
        let expected = RulePinning.draft(record: record, polarity: polarity)
        if draft != expected {
            throw RulePinError.draftMismatch
        }
        if polarity == .allow, RulePinning.hardStop(in: record.action) != nil {
            throw RulePinError.hardStop
        }
        if let predicate = typedPredicate(from: draft) {
            let ruleID = RulePinning.ruleID(polarity: polarity, predicate: predicate)
            try persistTypedRule(
                TypedRule(
                    id: ruleID,
                    predicate: predicate,
                    verdict: polarity == .block ? .deny : .allow,
                    origin: .machine
                ),
                now: now, by: authority
            )
            return RuleSaveOutcome(ruleID: ruleID)
        }
        guard let view = matchingView, view.isEmpty == false else {
            throw RulePinError.missingMatchingView
        }
        let ruleID = RulePinning.ruleID(polarity: polarity, matchingView: view)
        switch polarity {
        case .allow:
            try AllowlistStore(baseDirectory: baseDirectory).pin(
                AllowlistEntry(
                    selector: .exactCommand(view),
                    reason: "Always-allow pin",
                    addedAt: now,
                    maskedPayloadDigest: maskedSegments.map(maskedPayloadContentDigest)
                ),
                by: authority
            )
        case .block:
            try DenylistStore(baseDirectory: baseDirectory).pin(
                DenylistEntry(
                    matchingView: view,
                    reason: "Always-block pin",
                    addedAt: now
                )
            )
        }
        return RuleSaveOutcome(ruleID: ruleID)
    }

    /// v2 git-push draft from `RulePinning`. Fingerprint v1 drafts have no predicate.
    private func typedPredicate(from draft: String) -> PolicyPredicate? {
        guard let data = draft.data(using: .utf8) else {
            return nil
        }
        struct TypedPinDraftBody: Decodable {
            var predicate: PolicyPredicate
            var v: Int
        }
        do {
            let body = try JSONDecoder().decode(TypedPinDraftBody.self, from: data)
            guard body.v == 2 else {
                return nil
            }
            return body.predicate
        } catch {
            // swallow: not a v2 draft; the v1 path needs a matching view or throws
            return nil
        }
    }

    private func persistTypedRule(
        _ rule: TypedRule, now: Date, by authority: borrowing ChangeAuthority
    ) throws {
        try PolicyWorkspace(configDirectory: baseDirectory).upsert(
            PolicyDocumentRule(
                id: rule.id,
                verdict: rule.verdict,
                predicate: rule.predicate
            ),
            layer: .machine,
            now: now,
            by: authority
        )
    }
}
