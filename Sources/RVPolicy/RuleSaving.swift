import Foundation
import RVDomain

/// What `rv rule` does with a tested rule (F4, Q4: "Proposal or 1-hour
/// expiry"). Saving only tightens, but a rule saved without the owner's
/// check must never lock every agent out for good:
///
/// - confirmed (the owner at a terminal): the rule is permanent;
/// - unconfirmed (an agent, a script): the rule ends on its own an hour
///   after it was saved (`PolicyDocumentRule.unconfirmedLifetime`); the
///   ended row stays in the file as the cooldown record;
/// - unconfirmed, while a softer rule the owner saved covers the same
///   commands: the owner decides, because the one-hour rule would replace
///   it and, ending, leave nothing;
/// - unconfirmed, less than `unconfirmedCooldown` after an agent's rule for
///   the same kind of command ended, in either layer (any `git push` rule
///   for a push, say): the owner decides, so an agent saving again each
///   hour, or saving a near copy, or moving to the other layer, cannot keep
///   a rule for good.
///
/// Pure: `PolicyWorkspace.saveRule` runs it on the live layer under the
/// save lock.
public enum RuleSaving {
    /// `elsewhere` is the other layer's rules, read only for the cooldown.
    public static func plan(
        _ rule: PolicyDocumentRule, into existing: [PolicyDocumentRule],
        elsewhere: [PolicyDocumentRule] = [], confirmed: Bool, now: Date
    ) -> RuleSavePlan {
        var rule = rule
        rule.expiresAt = confirmed ? nil : now.addingTimeInterval(PolicyDocumentRule.unconfirmedLifetime)
        // Whole seconds, as the file keeps it.
        rule = PolicyDocumentRule(
            id: rule.id, verdict: rule.verdict, predicate: rule.predicate, english: rule.english,
            expiresAt: rule.expiresAt)
        // A new hour starts only where no agent's rule of this kind ended
        // in the last six hours.
        let coolingDown = confirmed == false && (existing + elsewhere).contains {
            guard let end = $0.expiresAt, $0.isLive(at: now) == false else { return false }
            return sameKind($0.predicate, rule.predicate)
                && now < end.addingTimeInterval(PolicyDocumentRule.unconfirmedCooldown)
        }
        guard let index = existing.firstIndex(where: { $0.predicate == rule.predicate }) else {
            if coolingDown { return .ownerDecides(.cooldown) }
            return .save(existing + [rule], rule: rule, displaced: nil)
        }
        let current = existing[index]
        func replaced(with next: PolicyDocumentRule, displaced: PolicyDocumentRule?) -> RuleSavePlan {
            var rules = existing
            rules[index] = next
            return .save(rules, rule: next, displaced: displaced)
        }
        guard current.isLive(at: now) else {
            if coolingDown { return .ownerDecides(.cooldown) }
            return replaced(with: rule, displaced: nil)
        }
        let stricter = PolicyDiffRisk.restrictionRank(rule.verdict) - PolicyDiffRisk.restrictionRank(current.verdict)
        if confirmed {
            // The owner's rule replaces a softer one, or makes an agent's
            // rule as strict permanent.
            guard stricter > 0 || (stricter == 0 && current.expiresAt != nil) else { return .alreadyOn }
            return replaced(with: rule, displaced: current)
        }
        guard stricter > 0 else { return .alreadyOn }
        // Over an agent's rule that ends: stricter, but never longer.
        guard let end = current.expiresAt else { return .ownerDecides(.ownersSofterRule) }
        rule.expiresAt = end
        return replaced(with: rule, displaced: current)
    }

    /// The same kind of command: every `git push` rule, whatever its
    /// branch or force; every reset; and so on.
    static func sameKind(_ lhs: PolicyPredicate, _ rhs: PolicyPredicate) -> Bool {
        switch (lhs, rhs) {
        case (.gitPush, .gitPush), (.gitDiscardWorktree, .gitDiscardWorktree), (.gitReset, .gitReset),
             (.gitClean, .gitClean), (.filesystemDelete, .filesystemDelete), (.filesystemMove, .filesystemMove):
            true
        case (.command(let left), .command(let right)):
            left.first == right.first
        default:
            false
        }
    }
}

public enum RuleSavePlan: Sendable, Equatable {
    /// Write `rules`; `rule` is the row saved, `displaced` the live row it replaced.
    case save([PolicyDocumentRule], rule: PolicyDocumentRule, displaced: PolicyDocumentRule?)
    /// A rule at least this strict, lasting at least as long, applies already.
    case alreadyOn
    /// Nothing changes; the owner types it.
    case ownerDecides(RuleSaveWait)
}

/// Why an unconfirmed rule waits for the owner.
public enum RuleSaveWait: String, Sendable, Equatable {
    /// A softer rule the owner saved covers the same commands.
    case ownersSofterRule = "owners-softer-rule"
    /// An agent's rule for the same commands ended less than six hours ago.
    case cooldown
}

public enum RuleSaveResult: Sendable, Equatable {
    public struct Saved: Sendable, Equatable {
        public var rule: PolicyDocumentRule
        public var displaced: PolicyDocumentRule?
        public var document: PolicyDocument
        /// The revision this save created, while the log's head names it.
        public var revision: Int?
        public var hash: String
    }

    case saved(Saved)
    case alreadyOn
    case ownerDecides(RuleSaveWait)
}

/// `rv rule undo`, as read from the revision log.
public struct RuleUndoPlan: Sendable, Equatable {
    public var rule: PolicyDocumentRule
    /// The rule put back: the earlier revision's rule for the same
    /// commands, never an allow and never one that has ended.
    public var restore: PolicyDocumentRule?
    /// The earlier revision had an allow here; it is not put back.
    public var droppedAllow: Bool
    /// The layer's hash at the save `rv rule` made.
    public var hash: String
}

public enum RuleUndoRefusal: Error, Sendable, Equatable {
    /// The layer changed since `rv rule` saved, or the record does not
    /// name that save.
    case notTheLastSave
}

/// A plan that saves nothing: abort the save closure so nothing is written.
struct RuleSaveStop: Error {}
