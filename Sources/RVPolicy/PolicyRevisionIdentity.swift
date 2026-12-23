import Foundation
import RVDomain

/// Order-independent policy identity, mirroring OpenShell's
/// `canonical_rule_bytes` + `deterministic_policy_hash`. Rules are encoded to a
/// canonical string each, then sorted, so rule order never changes the hash.
/// `english` is provenance, not a matcher, and is excluded.
public enum PolicyRevisionIdentity {
    public static func hash(_ document: PolicyDocument) -> String {
        RVDigest.sha256Hex(canonicalBytes(document))
    }

    public static func canonicalBytes(_ document: PolicyDocument) -> [UInt8] {
        var bytes: [UInt8] = []
        func field(_ text: String) {
            bytes.append(contentsOf: text.utf8)
            bytes.append(0)
        }
        field("rv.policy.v1")
        field(String(document.schemaVersion))
        for rule in document.rules.map(canonicalRule).sorted() {
            field(rule)
        }
        field(document.safetyLevel?.rawValue ?? "-")
        for path in document.allowPaths.sorted() {
            field(path)
        }
        return bytes
    }

    /// A rule with an end adds it, so a permanent rule hashes as before.
    public static func canonicalRule(_ rule: PolicyDocumentRule) -> String {
        let base = "\(rule.id.rawValue)\u{0}\(rule.verdict.rawValue)\u{0}\(canonicalPredicate(rule.predicate))"
        guard let expiresAt = rule.expiresAt else { return base }
        return base + "\u{0}expires:\(Int64(expiresAt.timeIntervalSince1970))"
    }

    public static func canonicalPredicate(_ predicate: PolicyPredicate) -> String {
        switch predicate {
        case .gitPush(let force, let branch):
            let forceText: String
            switch force {
            case .any:
                forceText = "any"
            case .exactly(let value):
                forceText = value.rawValue
            }
            return "gitPush:\(forceText):\(branch ?? "-")"
        case .gitDiscardWorktree(let pathspec):
            return "gitDiscardWorktree:\(pathspec ?? "-")"
        case .gitReset(let mode):
            return "gitReset:\(mode?.rawValue ?? "-")"
        case .gitClean(let force, let directories):
            return "gitClean:\(flag(force)):\(flag(directories))"
        case .filesystemDelete(let recursive, let force):
            return "filesystemDelete:\(flag(recursive)):\(flag(force))"
        case .filesystemMove: return "filesystemMove"
        case .command(let words): return "command:\(words.joined(separator: "\u{1}"))"
        }
    }

    private static func flag(_ value: Bool?) -> String {
        guard let value else { return "-" }
        return value ? "true" : "false"
    }
}
