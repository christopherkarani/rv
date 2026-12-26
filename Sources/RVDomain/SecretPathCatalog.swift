public enum SecretPathCategory: String, Sendable, Equatable, Codable {
    case environment
    case credentials
    case ssh
    case cloud
    case kubernetes
    case container
    case keychain
    case host
}

public enum SecretPathKind: Sendable, Equatable {
    case basename(String)
    case envVariant
    case homeSuffix([String])
    case hostAuth([String])
}

public struct SecretPathRule: Sendable, Equatable {
    public var pattern: String
    public var kind: SecretPathKind
    public var category: SecretPathCategory
    public var reason: String

    /// Category is required since OPE-160; previously `init(pattern:kind:reason:)`
    /// existed but was removed — call sites must now provide an explicit
    /// `SecretPathCategory`. Intentional breaking change to make the closed
    /// category table inspectable.
    package init(
        pattern: String,
        kind: SecretPathKind,
        category: SecretPathCategory,
        reason: String
    ) {
        self.pattern = pattern
        self.kind = kind
        self.category = category
        self.reason = reason
    }
}

/// Inspectable hit from `SecretPathCatalog`. One catalog, one matcher.
public struct SecretPathMatch: Sendable, Equatable, Codable {
    public var pattern: String
    public var category: SecretPathCategory

    public init(pattern: String, category: SecretPathCategory) {
        self.pattern = pattern
        self.category = category
    }

    public init(_ rule: SecretPathRule) {
        self.pattern = rule.pattern
        self.category = rule.category
    }

    public var ruleID: RuleID {
        RuleID(pack: .coreSecrets, pattern: pattern)
    }
}

public struct SecretPathCatalog: Sendable, Equatable {
    public var rules: [SecretPathRule] {
        didSet {
            folded = rules.map { FoldedSecretPathKind($0.kind) }
            gate = SecretPathGate(rules)
        }
    }
    /// `rules`' kinds with their names folded once, in rule order: the
    /// catalog is asked about many paths per evaluation.
    private var folded: [FoldedSecretPathKind]
    /// Turns most paths away before anything is folded or split.
    private var gate: SecretPathGate

    package init(rules: [SecretPathRule]) {
        self.rules = rules
        self.folded = rules.map { FoldedSecretPathKind($0.kind) }
        self.gate = SecretPathGate(rules)
    }

    public static func == (lhs: SecretPathCatalog, rhs: SecretPathCatalog) -> Bool {
        lhs.rules == rhs.rules
    }

    public static let empty = SecretPathCatalog(rules: [])

    public static let dayOne = SecretPathCatalog(rules: dayOneRules)

    /// First configured rule that matches `path`. Reused by the secret-path
    /// guard and the filesystem analyzer — not a second scanner.
    /// Same answer as `rules.first { $0.kind.matches(path) }`; the path is
    /// folded and split once, not once per rule.
    public func firstMatch(of path: String) -> SecretPathRule? {
        guard gate.mayMatch(path) else { return nil }
        return matchByRule(path)
    }

    /// `firstMatch` without the gate: every rule is asked.
    func matchByRule(_ path: String) -> SecretPathRule? {
        var probe = FoldedSecretPath(path)
        for index in rules.indices where folded[index].matches(&probe) {
            return rules[index]
        }
        return nil
    }
}

private let dayOneReason = "Access to a sensitive path is not allowed."

private func dayOneRule(
    _ pattern: String,
    _ kind: SecretPathKind,
    _ category: SecretPathCategory
) -> SecretPathRule {
    SecretPathRule(pattern: pattern, kind: kind, category: category, reason: dayOneReason)
}

/// Conservative host-secret table. Append-only: first match wins, existing
/// secret-path `rule_id`s stay stable. Linux and macOS path shapes only.
private let dayOneRules: [SecretPathRule] = [
    dayOneRule("env", .basename(".env"), .environment),
    dayOneRule("env-variant", .envVariant, .environment),
    dayOneRule("npmrc", .basename(".npmrc"), .credentials),
    dayOneRule("pypirc", .basename(".pypirc"), .credentials),
    dayOneRule("netrc", .basename(".netrc"), .credentials),
    dayOneRule("git-credentials", .basename(".git-credentials"), .credentials),
    dayOneRule("id-rsa", .basename("id_rsa"), .ssh),
    dayOneRule("id-ed25519", .basename("id_ed25519"), .ssh),
    dayOneRule("id-ecdsa", .basename("id_ecdsa"), .ssh),
    dayOneRule("credentials", .basename("credentials"), .credentials),
    dayOneRule("home-ssh", .homeSuffix([".ssh"]), .ssh),
    dayOneRule("home-aws", .homeSuffix([".aws"]), .cloud),
    dayOneRule("home-gcp", .homeSuffix([".gcp"]), .cloud),
    dayOneRule("home-gcloud", .homeSuffix([".config", "gcloud"]), .cloud),
    dayOneRule("home-kube", .homeSuffix([".kube", "config"]), .kubernetes),
    dayOneRule("home-docker", .homeSuffix([".docker", "config.json"]), .container),
    dayOneRule("host-pi-auth", .hostAuth([".pi", "agent", "auth.json"]), .host),
    dayOneRule("host-grok-auth", .hostAuth([".grok", "auth.json"]), .host),
    dayOneRule("host-opencode-auth", .hostAuth([".local", "share", "opencode", "auth.json"]), .host),
    dayOneRule("home-azure", .homeSuffix([".azure"]), .cloud),
    dayOneRule("home-gnupg", .homeSuffix([".gnupg"]), .keychain),
    dayOneRule("home-keychains", .homeSuffix(["Library", "Keychains"]), .keychain),
    dayOneRule("home-keyrings", .homeSuffix([".local", "share", "keyrings"]), .keychain),
    dayOneRule("home-password-store", .homeSuffix([".password-store"]), .keychain),
    dayOneRule("home-gh", .homeSuffix([".config", "gh"]), .credentials),
    dayOneRule("host-claude-auth", .hostAuth([".claude", ".credentials.json"]), .host),
    dayOneRule("host-cursor-auth", .hostAuth([".cursor", "auth.json"]), .host),
    dayOneRule("host-cursor-config-auth", .hostAuth([".config", "cursor", "auth.json"]), .host),
    dayOneRule("host-codex-auth", .hostAuth([".codex", "auth.json"]), .host),
    dayOneRule("host-hermes-auth", .hostAuth([".hermes", "auth.json"]), .host),
    dayOneRule("host-openclaw-auth", .hostAuth([".openclaw", "credentials"]), .host),
    dayOneRule("host-antigravity-auth", .hostAuth([".gemini", "oauth_creds.json"]), .host),
    // rv's own config dir (policy, HMAC keys, packs, models): an agent must
    // not read or rewrite the policy that guards it.
    dayOneRule("home-rv-config", .homeSuffix([".config", "rv"]), .credentials),
    // The organization's policy signing key (`rv managed keygen`): whoever
    // reads it can sign a policy every rv in the org trusts.
    dayOneRule("org-key-private", .basename("org-key.private"), .credentials),
    // OpenCode's remote MCP sign-ins (OAuth tokens, client secrets).
    dayOneRule("host-opencode-mcp-auth", .hostAuth([".local", "share", "opencode", "mcp-auth.json"]), .host),
]

// Matching helpers live in SecretPathMatching.swift — single matcher for catalog and policy.
