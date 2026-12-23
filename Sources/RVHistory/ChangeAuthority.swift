import RVDomain

/// The owner's yes to one gate change. Only an owner check can make one (it
/// imports this module with `@_spi(OwnerCheck)`), and it cannot be copied.
public struct OwnerApproval: ~Copyable, Sendable {
    /// How the owner was checked, as the audit log keeps it (`authorized_by`).
    public let checked: String

    @_spi(OwnerCheck) public init(checked: String) {
        self.checked = checked
    }
}

/// On whose word a gate change is made. `ConfigChangeAudit.commit` weighs it
/// against the direction the store worked out under the file's lock.
public enum ChangeAuthority: ~Copyable, Sendable {
    /// Nobody was asked. Enough only for a change that tightens.
    case notAsked
    /// `notAsked`, for a command that says in the audit log what it tightens.
    case tightening(String)
    case owner(OwnerApproval)
    /// The organization's policy bundle, by who signed it.
    case organization(signedBy: String)
    case unasked(Unasked)

    /// The loosenings rv makes without asking the owner, and why. A closed
    /// list: a new row is a decision about the gate, not a convenience, and
    /// each is good only for the changes it `covers`.
    public enum Unasked: String, Sendable, CaseIterable {
        /// An agent's rule. It can relax a pack's stop to a question, and it
        /// ends on its own (`RuleSaving`).
        case agentRule = "owner not asked (an agent's rule, which ends on its own)"
        /// `rv auto on` put back what was stored, since the judge did not answer.
        case autoNeverAnswered = "owner not asked (put back: the judge never answered)"
        /// What a box's git and gh need, defined from the GitHub sign-in rv
        /// already holds. It names the held item and stores no value.
        case boxGitAccess = "owner not asked (a box's git access, from the GitHub sign-in rv holds)"
        /// A key added, replaced or redefined by rv's own key commands,
        /// which ask nothing and also run without a terminal (`--stdin`).
        /// What keeps an agent from running them is the guard.
        case keyCommand = "owner not asked (a key command)"

        func covers(_ event: AuditEvent) -> Bool {
            switch self {
            case .agentRule:
                event.kind == .policyChanged && event.detail["change"] == ConfigChangeAudit.policySave
                    && event.detail[ConfigChangeAudit.endsAt] != nil
            case .autoNeverAnswered: event.kind == .configChanged && event.subject.hasPrefix("judge.")
            case .boxGitAccess:
                event.kind == .configChanged && event.subject == ConfigChangeAudit.secrets
                    && ConfigChangeAudit.changesOnlyBoxGit(event)
            case .keyCommand:
                event.kind == .configChanged
                    && [ConfigChangeAudit.secrets, ConfigChangeAudit.secretValue].contains(event.subject)
            }
        }
    }

    /// Whether the owner said yes to this change.
    public var isOwner: Bool {
        switch self {
        case .owner: true
        case .notAsked: false
        case .tightening: false
        case .organization: false
        case .unasked: false
        }
    }

    /// `authorized_by` of a change made on this word.
    var word: String {
        switch self {
        case .notAsked: ConfigChangeAudit.unauthorized
        case .tightening(let what): "owner not asked (tightening: \(what))"
        case .owner(let approval): approval.checked
        case .organization(let signer): signer
        case .unasked(let reason): reason.rawValue
        }
    }

    /// Whether this word is enough for `event`, a change that loosens the
    /// gate or might.
    func covers(_ event: AuditEvent) -> Bool {
        switch self {
        case .notAsked: false
        case .tightening: false
        case .owner: true
        case .organization: event.kind == .policyManaged
        case .unasked(let why): why.covers(event)
        }
    }
}
