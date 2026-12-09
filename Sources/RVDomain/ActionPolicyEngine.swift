/// Repo/user overlay. Can only tighten a built-in zone; `.allow` is a no-op.
public enum ActionPolicyOverlay: Sendable, Equatable, Codable {
    case none
    case allow
    case deny(Deny)
    case mandatoryHuman(Deny)
}

/// Pack-engine verdict. Consumed only when no semantic rule covers the action.
public enum PackFallback: Sendable, Equatable, Codable {
    case none
    case allow
    case deny(Deny)
    case ask(Deny)

    public init(_ result: EvaluationResult) {
        switch result.decision {
        case .allow:
            self = .allow
        case .deny(let deny):
            self = .deny(deny)
        case .indeterminate:
            self = .deny(ActionPolicyEngine.Builtin.packIncomplete)
        }
    }
}

/// Effective policy fed to `ActionPolicyEngine`. No I/O; no pack files.
/// `rules` are restrict-only: typed allow cannot weaken a built-in hard deny.
public struct EffectiveActionPolicy: Sendable, Equatable, Codable {
    public var overlay: ActionPolicyOverlay
    package var packFallback: PackFallback
    public var rules: [TypedRule]

    public init(
        overlay: ActionPolicyOverlay = .none,
        packFallback: PackFallback = .none,
        rules: [TypedRule] = []
    ) {
        self.overlay = overlay
        self.packFallback = packFallback
        self.rules = rules
    }

    public static let empty = EffectiveActionPolicy()
}

/// Tiny two-run explanation. Not `rv explain` (OPE-168).
public struct ActionPolicyExplanation: Sendable, Equatable, Codable {
    package var zone: ActionPolicyZone
    public var ruleID: RuleID
    public var reason: String

    package init(zone: ActionPolicyZone, ruleID: RuleID, reason: String) {
        self.zone = zone
        self.ruleID = ruleID
        self.reason = reason
    }
}

public struct ActionPolicyVerdict: Sendable, Equatable, Codable {
    public let decision: HardPolicyDecision
    public let explanation: ActionPolicyExplanation

    package init(decision: HardPolicyDecision, explanation: ActionPolicyExplanation) {
        self.decision = decision
        self.explanation = explanation
    }
}

/// Pure semantic evaluator. Same typed action + policy → same verdict.
/// Typed gitPush rules match analyzed `GitAction` on the shell action when
/// present; missing git analysis fails closed. `supportingCommand` is never
/// consulted.
public enum ActionPolicyEngine: Sendable {
    public enum Builtin {
        public static let pack = BuiltinRule.pack

        public static let workingTreeDiscard = Deny(
            ruleID: BuiltinRule.workingTreeDiscard.ruleID,
            reason: "Discarding working-tree files is a built-in hard deny."
        )

        public static let remoteSharedBranch = Deny(
            ruleID: BuiltinRule.remoteSharedBranchMutation.ruleID,
            reason: "Remote mutation of a shared branch is a built-in hard deny."
        )

        public static let remoteBranchAsk = Deny(
            ruleID: BuiltinRule.remoteBranchMutation.ruleID,
            reason: "Remote branch mutation requires a human."
        )

        public static let localBranchCreate = BuiltinRule.localBranchCreate.ruleID

        public static let localBranchCreateReason =
            "Creating a local branch is a built-in hard allow."

        public static let protectedPath = Deny(
            ruleID: BuiltinRule.protectedPathMutation.ruleID,
            reason: "Mutating a protected host path is a built-in hard deny."
        )

        /// Same rule as `protectedPath`, worded for the agent when the
        /// protected target is the repository root itself.
        public static let repositoryRootPattern = "repository-root"

        public static let repositoryRootDelete = Deny(
            ruleID: BuiltinRule.protectedPathMutation.ruleID,
            reason: "Deleting the repository root removes the whole project and its history."
        )

        public static let inRepository = BuiltinRule.inRepoWrite.ruleID

        public static let inRepositoryReason =
            "In-repository filesystem writes are allowed by built-in policy."

        public static let outsideRepository = Deny(
            ruleID: BuiltinRule.outOfRepoWrite.ruleID,
            reason: "Writing outside the repository is a built-in hard deny."
        )

        public static let outsideRepositoryRead = BuiltinRule.outOfRepoRead.ruleID

        public static let outsideRepositoryReadReason =
            "Reading outside the repository is independently governable."

        public static let unresolvedFilesystem = Deny(
            ruleID: BuiltinRule.unresolvedPath.ruleID,
            reason: "An unresolved repository or path cannot be treated as in-repo."
        )

        public static let uncovered = Deny(
            ruleID: BuiltinRule.uncovered.ruleID,
            reason: "No semantic rule covered this action."
        )

        public static let secretRequestApproval = Deny(
            ruleID: BuiltinRule.secretRequestApproval.ruleID,
            reason: "The secret's approve rule requires a human for this request."
        )

        public static let packIncomplete = Deny(
            ruleID: BuiltinRule.packIncomplete.ruleID,
            reason: "Pack evaluation did not finish."
        )

        public static let unwrapLimited = Deny(
            ruleID: BuiltinRule.unwrapLimited.ruleID,
            reason: "Wrapper or interpreter nesting could not be analyzed safely."
        )

        public static let publicHTTPSGet = BuiltinRule.publicHTTPSGet.ruleID

        public static let publicHTTPSGetReason =
            "A public HTTPS GET is allowed by built-in policy."

        public static let forbiddenHTTPDestination = Deny(
            ruleID: BuiltinRule.forbiddenHTTPDestination.ruleID,
            reason: "This HTTP destination is not a public HTTPS target."
        )
    }

    /// The single evaluation door. Both analysis worlds are part of the
    /// interface: `gitWorld` is always stated by the caller;
    /// `filesystemWorld` defaults to `.probed(.empty)`, the world every
    /// caller effectively had before this door stated it (an unresolved
    /// path fails closed). Doors that inject a filesystem world (the
    /// filesystem Apply adapter) pass it explicitly; only there does an
    /// `.unprobed` world defer an unresolved-only hit to the pack floor.
    /// The `bind` and `ReviewRequest` doors state both worlds as
    /// `.probed`: repository facts were supplied with the request.
    public static func evaluate(
        action: ProposedAction,
        context: ReviewContext,
        policy: EffectiveActionPolicy = .empty,
        gitWorld: GitAnalysisWorld,
        filesystemWorld: FilesystemAnalysisWorld = .probed(.empty)
    ) -> ActionPolicyVerdict {
        switch action {
        case .shell(let shell):
            return evaluateShell(
                shell,
                context: context,
                policy: policy,
                gitWorld: gitWorld,
                filesystemWorld: filesystemWorld
            )
        case .file(let file):
            return evaluateFile(file, policy: policy)
        case .http(let http):
            return evaluateHTTP(http, policy: policy)
        case .secretRequest:
            // The secret's own `approve` rule asked for this; nothing downgrades it.
            return ActionPolicyVerdict(
                decision: .mandatoryHuman(Builtin.secretRequestApproval),
                explanation: ActionPolicyExplanation(
                    zone: HardPolicyDecision.mandatoryHuman(Builtin.secretRequestApproval).zone,
                    ruleID: Builtin.secretRequestApproval.ruleID,
                    reason: Builtin.secretRequestApproval.reason))
        }
    }

    /// Saved typed rules only. No builtin wall. Nil when nothing matches.
    public static func typedRestriction(
        _ action: SemanticAction,
        rules: [TypedRule]
    ) -> ActionPolicyVerdict? {
        guard rules.isEmpty == false else { return nil }
        let uncovered = CoreHit(
            reviewEligibleFallback: Builtin.uncovered,
            semanticallyCovered: false
        )
        let hit = applyTypedRules(
            uncovered,
            rules,
            action: action
        )
        switch hit.decision {
        case .hardDeny, .mandatoryHuman:
            return ActionPolicyVerdict(
                decision: hit.decision,
                explanation: ActionPolicyExplanation(
                    zone: hit.decision.zone,
                    ruleID: hit.ruleID,
                    reason: hit.reason
                )
            )
        case .hardAllow, .reviewEligible:
            return nil
        }
    }

    /// Structural bind: reviewer output is applied only through `ReviewBind`.
    /// Like the `ReviewRequest` door, both worlds are stated `.probed`:
    /// repository facts were supplied in `context`.
    public static func bind(
        action: ProposedAction,
        context: ReviewContext,
        policy: EffectiveActionPolicy = .empty,
        review: Result<ActionReview, ActionReviewerError>
    ) -> BoundReview {
        ReviewBind.apply(
            hardDecision: evaluate(
                action: action,
                context: context,
                policy: policy,
                gitWorld: .probed(
                    GitAnalysisContext(
                        currentBranch: context.repository.currentBranch
                    )
                ),
                filesystemWorld: .probed(.empty)
            ).decision,
            review: review
        )
    }

    private static func evaluateShell(
        _ shell: ShellAction,
        context: ReviewContext,
        policy: EffectiveActionPolicy,
        gitWorld: GitAnalysisWorld,
        filesystemWorld: FilesystemAnalysisWorld
    ) -> ActionPolicyVerdict {
        var hit = builtinHit(shell: shell, context: context, gitWorld: gitWorld)
        hit = applyTypedRules(
            hit,
            policy.rules,
            action: semanticAction(of: shell)
        )
        if hit.semanticallyCovered == false {
            hit = applyPackFallback(hit, policy.packFallback)
        }
        hit = applyOverlay(hit, policy.overlay)
        hit = rankUnprobedFilesystem(hit, shell: shell, filesystemWorld: filesystemWorld)
        return ActionPolicyVerdict(
            decision: hit.decision,
            explanation: ActionPolicyExplanation(
                zone: hit.decision.zone,
                ruleID: hit.ruleID,
                reason: hit.reason
            )
        )
    }

    /// Catalog-only file tools. Do not run the git/filesystem builtin wall.
    /// Empty effects follow the uncovered → pack fallback → overlay path.
    /// Public HTTPS GET is a built-in allow. Every other HTTP target is a hard deny.
    /// Overlay can tighten the allow. It cannot loosen a forbidden destination.
    private static func evaluateHTTP(
        _ http: HTTPAction,
        policy: EffectiveActionPolicy
    ) -> ActionPolicyVerdict {
        let hit: CoreHit
        if http.destination.isPublicPinned && http.method == .get {
            hit = CoreHit(
                allowRuleID: Builtin.publicHTTPSGet,
                reason: Builtin.publicHTTPSGetReason,
                semanticallyCovered: true
            )
        } else {
            hit = CoreHit(
                hardDeny: Builtin.forbiddenHTTPDestination,
                semanticallyCovered: true
            )
        }
        let tightened = applyOverlay(hit, policy.overlay)
        return ActionPolicyVerdict(
            decision: tightened.decision,
            explanation: ActionPolicyExplanation(
                zone: tightened.decision.zone,
                ruleID: tightened.ruleID,
                reason: tightened.reason
            )
        )
    }

    private static func evaluateFile(
        _: FileAction,
        policy: EffectiveActionPolicy
    ) -> ActionPolicyVerdict {
        var hit = CoreHit(
            reviewEligibleFallback: Builtin.uncovered,
            semanticallyCovered: false
        )
        hit = applyTypedRules(hit, policy.rules, action: nil)
        if hit.semanticallyCovered == false {
            hit = applyPackFallback(hit, policy.packFallback)
        }
        hit = applyOverlay(hit, policy.overlay)
        return ActionPolicyVerdict(
            decision: hit.decision,
            explanation: ActionPolicyExplanation(
                zone: hit.decision.zone,
                ruleID: hit.ruleID,
                reason: hit.reason
            )
        )
    }

    private static func builtinHit(
        shell: ShellAction,
        context: ReviewContext,
        gitWorld: GitAnalysisWorld
    ) -> CoreHit {
        let kinds = shell.effects.kinds
        if kinds.contains(.protectedPathMutation) {
            return CoreHit(
                hardDeny: protectedDeny(shell.resources),
                semanticallyCovered: true
            )
        }
        if kinds.contains(.workingTreeDiscard) {
            return CoreHit(
                hardDeny: Builtin.workingTreeDiscard,
                semanticallyCovered: true
            )
        }
        if kinds.contains(.remoteSharedBranchMutation) {
            if isSharedTarget(resources: shell.resources, context: context, gitWorld: gitWorld) {
                return CoreHit(
                    hardDeny: Builtin.remoteSharedBranch,
                    semanticallyCovered: true
                )
            }
            if case .unprobed = gitWorld, shell.resources.gitRef == nil {
                // Implicit HEAD was not injected. Pack floor; do not treat as private.
                return CoreHit(
                    reviewEligibleFallback: Builtin.uncovered,
                    semanticallyCovered: false
                )
            }
            return CoreHit(
                mandatoryHuman: Builtin.remoteBranchAsk,
                semanticallyCovered: true
            )
        }
        if kinds.contains(.remoteBranchMutation) {
            // Plain push: authority-expanding but not destructive. Ask on
            // every target, including shared branches and unknown refs —
            // there is no allow arm for remote mutation.
            return CoreHit(
                mandatoryHuman: Builtin.remoteBranchAsk,
                semanticallyCovered: true
            )
        }
        if kinds.contains(.localBranchCreate) {
            return CoreHit(
                allowRuleID: Builtin.localBranchCreate,
                reason: Builtin.localBranchCreateReason,
                semanticallyCovered: true
            )
        }
        if isFilesystemAction(kinds) {
            return filesystemHit(shell)
        }
        return CoreHit(
            reviewEligibleFallback: Builtin.uncovered,
            semanticallyCovered: false
        )
    }

    /// The protected-path deny, worded for a repository-root delete.
    private static func protectedDeny(_ resources: ResourceScope) -> Deny {
        if case .filesystem(_, let scope, _) = resources,
           scope.protectedMatch?.pattern == Builtin.repositoryRootPattern {
            return Builtin.repositoryRootDelete
        }
        return Builtin.protectedPath
    }

    private static func filesystemHit(_ shell: ShellAction) -> CoreHit {
        let kinds = shell.effects.kinds
        let scope: FilesystemScope?
        switch shell.resources {
        case .filesystem(_, let extracted, _):
            scope = extracted
        case .git, .none:
            scope = nil
        }
        if kinds.contains(.unresolvedFilesystem) || scope == .unknown || scope == nil {
            return CoreHit(
                hardDeny: Builtin.unresolvedFilesystem,
                semanticallyCovered: true
            )
        }
        // Scope alone is enough: a write that omitted `.protectedPathMutation`
        // must not fall through to reviewEligible / overlay allow.
        // Reads (`cat ~/.ssh/config`) are intentionally not filesystem-deny;
        // they are still covered by `SecretPathGuard` (core.secrets) when
        // evaluated via `Evaluate`. Guard like `outsideRepository`.
        if kinds.contains(.protectedPathMutation)
            || (isWriteLike(kinds) && scope?.protectedMatch != nil)
        {
            return CoreHit(
                hardDeny: protectedDeny(shell.resources),
                semanticallyCovered: true
            )
        }
        if kinds.contains(.outsideRepositoryMutation)
            || (isWriteLike(kinds) && scope == .outsideRepository)
        {
            return CoreHit(
                hardDeny: Builtin.outsideRepository,
                semanticallyCovered: true
            )
        }
        if scope == .insideRepository {
            return CoreHit(
                allowRuleID: Builtin.inRepository,
                reason: Builtin.inRepositoryReason,
                semanticallyCovered: true
            )
        }
        if kinds.contains(.filesystemRead) {
            return CoreHit(
                allowRuleID: Builtin.outsideRepositoryRead,
                reason: Builtin.outsideRepositoryReadReason,
                semanticallyCovered: true
            )
        }
        return CoreHit(
            reviewEligibleFallback: Builtin.uncovered,
            semanticallyCovered: false
        )
    }

    /// Depth for the unprobed filesystem world: the ranking the Apply
    /// adapter used to perform on this module's verdict now lives behind
    /// this interface. `filesystemHit` ranks unresolved first; an
    /// `.unprobed` world does not tighten on unresolved alone (the pack
    /// floor decides, spelled `.reviewEligible`), but a catalog or
    /// boundary hit on another target must still deny. Ranking runs on
    /// the final hit, after typed rules, pack fallback, and overlay —
    /// the exact verdict the adapter ranked — so a typed deny that
    /// replaced the unresolved deny is left alone. A `.probed` world
    /// keeps the fail-closed unresolved deny untouched.
    private static func rankUnprobedFilesystem(
        _ hit: CoreHit,
        shell: ShellAction,
        filesystemWorld: FilesystemAnalysisWorld
    ) -> CoreHit {
        guard case .unprobed = filesystemWorld,
            case .hardDeny(let deny) = hit.decision,
            BuiltinRule(deny.ruleID) == .unresolvedPath
        else {
            return hit
        }
        if let boundary = catalogOrBoundaryDeny(kinds: shell.effects.kinds) {
            return CoreHit(
                hardDeny: boundary,
                semanticallyCovered: true
            )
        }
        return CoreHit(
            reviewEligibleFallback: Builtin.uncovered,
            semanticallyCovered: false
        )
    }

    /// Catalog (protected-path) outranks boundary (out-of-repo), matching
    /// target severity. The protected kind normally denies earlier in
    /// `builtinHit`; the arm keeps this ranking total over effect kinds.
    private static func catalogOrBoundaryDeny(kinds: [ActionEffectKind]) -> Deny? {
        if kinds.contains(.protectedPathMutation) {
            return Builtin.protectedPath
        }
        if kinds.contains(.outsideRepositoryMutation) {
            return Builtin.outsideRepository
        }
        return nil
    }

    private static func isFilesystemAction(_ kinds: [ActionEffectKind]) -> Bool {
        kinds.contains(where: {
            switch $0 {
            case .filesystemDelete, .filesystemMove, .filesystemOverwrite,
                .filesystemModeChange, .filesystemCreate, .filesystemRead,
                .outsideRepositoryMutation, .unresolvedFilesystem:
                return true
            case .remoteSharedBranchMutation, .remoteBranchMutation, .localBranchCreate,
                .workingTreeDiscard, .protectedPathMutation:
                return false
            }
        })
    }

    private static func isWriteLike(_ kinds: [ActionEffectKind]) -> Bool {
        kinds.contains(where: {
            switch $0 {
            case .filesystemDelete, .filesystemMove, .filesystemOverwrite, .filesystemModeChange,
                .filesystemCreate, .outsideRepositoryMutation:
                return true
            case .filesystemRead, .remoteSharedBranchMutation, .remoteBranchMutation,
                .localBranchCreate, .workingTreeDiscard, .protectedPathMutation, .unresolvedFilesystem:
                return false
            }
        })
    }

    private static func isSharedTarget(
        resources: ResourceScope,
        context: ReviewContext,
        gitWorld: GitAnalysisWorld
    ) -> Bool {
        switch gitWorld {
        case .unprobed:
            break
        case .probed(let git):
            // Unprobed never consults implicit HEAD. Probed uses the name
            // against the shared set, not a stored bool on world or ReviewContext.
            if GitSharedBranch.contains(git.currentBranch.map(BranchName.init(rawValue:)))
                || GitSharedBranch.contains(
                    context.repository.currentBranch.map(BranchName.init(rawValue:))
                )
            {
                return true
            }
        }
        switch resources {
        case .git(_, .some(.branch(let name))):
            return GitSharedBranch.contains(name)
        case .git(_, .some(.refspec(let spec))):
            // Legacy exact-match: pre-T2 the refspec traveled in `branchName`
            // and matched only by string equality, so `main` denies while
            // `HEAD:main` falls through to ask. Preserved, not repaired.
            return GitSharedBranch.names.contains(spec)
        case .git(_, .some(.tag)), .git(_, nil), .filesystem, .none:
            return false
        }
    }

    private static func semanticAction(of shell: ShellAction) -> SemanticAction? {
        switch shell {
        case .effectOnly:
            return nil
        case .analyzed(let analyzed):
            return analyzed.analysis
        }
    }

    /// Restrict-only. Rank is deny > ask > allow, independent of list order.
    /// Ask beats allow when both match. Typed allow cannot loosen a built-in hit.
    private static func applyTypedRules(
        _ hit: CoreHit,
        _ rules: [TypedRule],
        action: SemanticAction?
    ) -> CoreHit {
        var strongest: TypedRule?
        for rule in rules {
            guard let action, PolicyMatch.matches(rule.predicate, action) else {
                continue
            }
            if let current = strongest {
                if typedRestrictionRank(rule.verdict) > typedRestrictionRank(current.verdict) {
                    strongest = rule
                }
            } else {
                strongest = rule
            }
        }
        guard let rule = strongest else {
            return hit
        }
        switch rule.verdict {
        case .deny:
            let deny = Deny(ruleID: rule.id, reason: "A typed rule denied this action.")
            return CoreHit(
                hardDeny: deny,
                semanticallyCovered: true
            )
        case .ask:
            if case .hardDeny = hit.decision {
                return hit
            }
            let deny = Deny(ruleID: rule.id, reason: "A typed rule requires a human.")
            return CoreHit(
                mandatoryHuman: deny,
                semanticallyCovered: true
            )
        case .allow:
            return hit
        }
    }

    private static func typedRestrictionRank(_ verdict: TypedRuleVerdict) -> Int {
        switch verdict {
        case .allow:
            return 0
        case .ask:
            return 1
        case .deny:
            return 2
        }
    }

    private static func applyPackFallback(_ hit: CoreHit, _ fallback: PackFallback) -> CoreHit {
        switch fallback {
        case .none, .allow:
            return hit
        case .deny(let deny):
            return CoreHit(
                hardDeny: deny,
                semanticallyCovered: false
            )
        case .ask(let deny):
            return CoreHit(
                mandatoryHuman: deny,
                semanticallyCovered: false
            )
        }
    }

    private static func applyOverlay(_ hit: CoreHit, _ overlay: ActionPolicyOverlay) -> CoreHit {
        switch overlay {
        case .none, .allow:
            return hit
        case .mandatoryHuman(let deny):
            if case .hardDeny = hit.decision {
                return hit
            }
            return CoreHit(
                mandatoryHuman: deny,
                semanticallyCovered: hit.semanticallyCovered
            )
        case .deny(let deny):
            if case .hardDeny = hit.decision {
                return hit
            }
            return CoreHit(
                hardDeny: deny,
                semanticallyCovered: hit.semanticallyCovered
            )
        }
    }
}

/// One policy hit. A decision that carries a `Deny` derives its rule and
/// reason from it, so an explanation can never name a different rule than
/// the deny it describes. Only allow carries them explicitly.
private struct CoreHit: Sendable, Equatable {
    private enum Outcome: Sendable, Equatable {
        case allow(ruleID: RuleID, reason: String)
        case hardDeny(Deny)
        case mandatoryHuman(Deny)
        case reviewEligible(fallback: Deny)
    }

    private let outcome: Outcome
    let semanticallyCovered: Bool

    init(allowRuleID: RuleID, reason: String, semanticallyCovered: Bool) {
        outcome = .allow(ruleID: allowRuleID, reason: reason)
        self.semanticallyCovered = semanticallyCovered
    }

    init(hardDeny deny: Deny, semanticallyCovered: Bool) {
        outcome = .hardDeny(deny)
        self.semanticallyCovered = semanticallyCovered
    }

    init(mandatoryHuman deny: Deny, semanticallyCovered: Bool) {
        outcome = .mandatoryHuman(deny)
        self.semanticallyCovered = semanticallyCovered
    }

    init(reviewEligibleFallback deny: Deny, semanticallyCovered: Bool) {
        outcome = .reviewEligible(fallback: deny)
        self.semanticallyCovered = semanticallyCovered
    }

    var decision: HardPolicyDecision {
        switch outcome {
        case .allow: return .hardAllow
        case .hardDeny(let deny): return .hardDeny(deny)
        case .mandatoryHuman(let deny): return .mandatoryHuman(deny)
        case .reviewEligible(let deny): return .reviewEligible(fallback: deny)
        }
    }

    var ruleID: RuleID {
        switch outcome {
        case .allow(let ruleID, _): return ruleID
        case .hardDeny(let deny), .mandatoryHuman(let deny), .reviewEligible(let deny):
            return deny.ruleID
        }
    }

    var reason: String {
        switch outcome {
        case .allow(_, let reason): return reason
        case .hardDeny(let deny), .mandatoryHuman(let deny), .reviewEligible(let deny):
            return deny.reason
        }
    }
}
