import RVDomain
import RVPacks
import Testing

/// `RuleEffect.bundled` is the one place a rule's effect is written down.
/// These tests keep it in step with the packs rv ships: a new rule whose
/// name reads like a force push or a work-losing discard, or a renamed
/// rule, fails here instead of silently changing `--always`, rebase
/// recovery or the secret pin.
@Suite struct RuleEffectDriftTests {
    static let documents: [PackDocument] = (try? PackRegistry.loadAllDocuments()) ?? []

    static var bundledRules: Set<RuleID> {
        Set(documents.flatMap { document in
            document.destructive.map { RuleID(pack: document.id, pattern: $0.name) }
        })
    }

    @Test func packsLoad() {
        #expect(Self.documents.isEmpty == false)
    }

    @Test func everyListedRuleShips() {
        let missing = Set(RuleEffect.bundled.keys).subtracting(Self.bundledRules)
        #expect(missing.isEmpty, "RuleEffect.bundled names rules no pack ships: \(missing.map(\.rawValue).sorted())")
    }

    @Test func everyListedPackShips() {
        let shipped = Set(Self.documents.map(\.id))
        #expect(RuleEffect.bundledPacks.isSubset(of: shipped))
    }

    /// The name checks rv used before effects were typed. A shipped rule
    /// they would tag must be listed with at least those effects.
    @Test func noShippedRuleLosesAnEffectTheNameCheckGave() {
        for rule in Self.bundledRules {
            let legacy = Self.legacyEffects(rule)
            let typed = RuleEffect.of(rule)
            #expect(legacy.isSubset(of: typed), "\(rule.rawValue): legacy \(legacy) not in \(typed)")
        }
    }

    /// The relaxing effect comes only from the exact list, never a guess.
    @Test func guessNeverRelaxesAPin() {
        for pattern in ["rm-rf-anything", "unlink-x", "shred-y", "find-delete-z", "truncate-zero-w"] {
            #expect(RuleEffect.of(RuleID(pack: PackID(unchecked: "custom.pack"), pattern: pattern)).contains(.destroysOperandOnly) == false)
        }
    }

    @Test func customPackForcePushStillRefusesAlways() {
        let rule = RuleID(pack: PackID(unchecked: "custom.git"), pattern: "push-force-anywhere")
        #expect(StopReach(rule: rule) == .rewritesShared)
    }

    static func legacyEffects(_ rule: RuleID) -> Set<RuleEffect> {
        var effects: Set<RuleEffect> = []
        let name = rule.pattern
        let workLosing: Set<String> = [
            "reset-hard", "reset-merge", "checkout-discard", "checkout-ref-discard",
            "restore-worktree", "restore-worktree-explicit", "clean-force", "stash-clear",
        ]
        if rule.pack == .coreGit, workLosing.contains(name) { effects.insert(.losesUncommittedWork) }
        if ["reset-hard", "reset-merge", "clean-force"].contains(name) { effects.insert(.discardsHistoryOrUntracked) }
        if name.contains("push-force") || name.contains("force-push") { effects.insert(.forcePush) }
        if name.hasPrefix("push-main") || name.hasPrefix("push-master") || name.hasPrefix("push-mirror") {
            effects.insert(.pushesSharedBranch)
        }
        if rule.pack == .coreFilesystem {
            if name.hasPrefix("find-delete-") { effects.formUnion([.destroysOperandOnly, .findSelectsOperand]) }
            if ["rm-", "unlink-", "shred-", "truncate-zero-"].contains(where: name.hasPrefix) {
                effects.insert(.destroysOperandOnly)
            }
        }
        return effects
    }
}
