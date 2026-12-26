/// The one spelling of every rule ID minted under `ActionPolicyEngine.Builtin.pack`.
/// Raw values are the persisted/wire patterns; do not change them.
public enum BuiltinRule: String, CaseIterable, Sendable {
    case workingTreeDiscard = "working-tree-discard"
    case remoteSharedBranchMutation = "remote-shared-branch-mutation"
    case remoteBranchMutation = "remote-branch-mutation"
    case localBranchCreate = "local-branch-create"
    case protectedPathMutation = "protected-path-mutation"
    case inRepoWrite = "in-repo-write"
    case outOfRepoWrite = "out-of-repo-write"
    case outOfRepoRead = "out-of-repo-read"
    case unresolvedPath = "unresolved-path"
    case uncovered = "uncovered"
    case secretRequestApproval = "secret-request-approval"
    case packIncomplete = "pack-incomplete"
    case unwrapLimited = "unwrap-limited"
    case publicHTTPSGet = "public-https-get"
    case forbiddenHTTPDestination = "forbidden-http-destination"
    case leftoverAsk = "leftover-ask"
    case typedRulesInvalid = "typed-rules-invalid"
    /// An agent launching another agent with its permission prompts off
    /// (`claude --dangerously-skip-permissions`, `codex --yolo`): the
    /// nested agent would run asks without a person, so the launch itself
    /// asks (`NestedAgentLaunch`).
    case nestedAgentBypass = "nested-agent-bypass"
    /// An agent launching another agent so that rv's hook never runs in it
    /// (`claude --bare`, `codex --disable hooks`, `CODEX_HOME=/x codex`).
    case nestedAgentWithoutRV = "nested-agent-without-rv"
    /// An agent opening a shell it can then type into (`bash`, `sudo -i`,
    /// `ssh host`), where rv is asked about nothing (`WaitingShell`).
    case waitingShell = "waiting-shell"
    /// Today's spend budget is spent (`rv usage`): new commands, edits
    /// and prompts stop until the owner raises it or the day ends.
    case budgetSpent = "budget-spent"

    static let pack = PackID(unchecked: "builtin.action")

    public var ruleID: RuleID { RuleID(pack: Self.pack, pattern: rawValue) }

    /// Nil for rule IDs of other packs or unknown patterns.
    public init?(_ id: RuleID) {
        guard id.pack == Self.pack else { return nil }
        self.init(rawValue: id.pattern)
    }
}

/// The one spelling of the Laya judge's rule IDs (`PackID.coreJudge`).
public enum JudgeRule: String, CaseIterable, Sendable {
    case block = "laya-block"
    case review = "laya-review"

    public var ruleID: RuleID { RuleID(pack: .coreJudge, pattern: rawValue) }

    public init?(_ id: RuleID) {
        guard id.pack == .coreJudge else { return nil }
        self.init(rawValue: id.pattern)
    }

    /// Not a judge verdict, so not a case: the judge could not read a call
    /// (it failed, was late, busy, loading, circuit-broken or refused), and
    /// on the host's lean stop list the call ran (Chris, 21 Dec 2026). Its
    /// log rows carry this as their would-be rule.
    public static let notReadRuleID = RuleID(pack: .coreJudge, pattern: "not-read")
}
