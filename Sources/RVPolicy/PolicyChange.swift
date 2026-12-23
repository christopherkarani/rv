import Foundation
import RVDomain
import RVHistory

/// A revision ready to append, with the head it follows. When the head
/// already is the document, `line` is nil and `entry` is that head.
struct PendingRevision {
    let line: Data?
    let entry: PolicyRevision
    let previous: PolicyRevision?
}

/// Which policy layer a save writes and why, for its `policy.changed` event.
struct PolicyChange {
    enum Layer: String {
        case machine
        case repo
    }

    enum Kind {
        case save
        /// Restores this earlier revision.
        case rollback(to: Int)

        var name: String {
            switch self {
            case .save: ConfigChangeAudit.policySave
            case .rollback: "rollback"
            }
        }
    }

    var layer: Layer
    var change: Kind
    /// The live document this write replaces, read under the save lock;
    /// nil when it could not be read, so the change cannot be classified.
    var replacing: PolicyDocument?
    var workspace: URL? = nil

    /// Whether writing `document` changes what the live file says. An
    /// unreadable one counts as changed.
    func changes(to document: PolicyDocument) -> Bool {
        guard let replacing else { return true }
        return PolicyRevisionIdentity.hash(replacing) != PolicyRevisionIdentity.hash(document)
    }

    /// The event for writing `document` as `pending`. The workspace path
    /// is shown with the home directory as `~`. Where the log's head is put
    /// back over a file edited by hand, the prior hash and count are the
    /// edited file's.
    func event(
        _ pending: PendingRevision, to document: PolicyDocument, configDirectory: URL, now: Date
    ) -> AuditEvent {
        var prior = pending.previous.map { (revision: $0.revision, hash: $0.hash, ruleCount: $0.ruleCount) }
        if pending.line == nil, let replacing {
            prior?.hash = PolicyRevisionIdentity.hash(replacing)
            prior?.ruleCount = replacing.rules.count
        }
        var event = ConfigChangeAudit.policy(
            layer: layer.rawValue, change: change.name, revision: pending.entry.revision, hash: pending.entry.hash,
            ruleCount: pending.entry.ruleCount, prior: prior, direction: direction(to: document),
            endsOnItsOwn: end(of: document, now: now),
            workspace: workspace.map { ConfigChangeAudit.redacted($0.path, configDirectory: configDirectory) },
            time: now)
        if case .rollback(let target) = change { event.detail["rollback_to"] = String(target) }
        return event
    }

    /// Tightening only when `PolicyDiffRisk` finds nothing at all in the
    /// replacement (no removed or relaxed deny or ask, no new allow, no
    /// safety downgrade, no new exemption) and no deny or ask ends sooner
    /// than it did; an unreadable live file is unclassified. A new or
    /// changed rule that is not a deny also loosens: an `ask` over an action
    /// a pack denies can relax it, and `PolicyDiffRisk` does not see packs.
    func direction(to document: PolicyDocument) -> ConfigChangeAudit.Direction {
        guard let replacing else { return .loosening }
        guard added(in: document, to: replacing).allSatisfy({ $0.verdict == .deny }) else { return .loosening }
        let report = PolicyDiffRisk.evaluateReplacement(
            existing: replacing, incoming: document, secretExemptionSeverity: .blocking)
        let kept = replacing.rules.allSatisfy { old in
            old.verdict == .allow || document.rules.contains { $0.standsIn(for: old) && $0.lasts(asLongAs: old) }
        }
        return report.findings.isEmpty && kept ? .tightening : .loosening
    }

    /// When the change is over, if it only adds rules that end: none of
    /// them an allow, and nothing still in force taken away or relaxed.
    /// That is all an agent's rule may do (`ChangeAuthority.Unasked.agentRule`).
    func end(of document: PolicyDocument, now: Date) -> Date? {
        guard let replacing, document.safetyLevel == replacing.safetyLevel, document.allowPaths == replacing.allowPaths
        else { return nil }
        let added = added(in: document, to: replacing)
        let ends = added.compactMap(\.expiresAt)
        let kept = replacing.rules.allSatisfy { old in
            old.isLive(at: now) == false || document.rules.contains { $0.standsIn(for: old) && $0.lasts(asLongAs: old) }
        }
        guard kept, ends.count == added.count, added.allSatisfy({ $0.verdict != .allow }) else { return nil }
        return ends.max()
    }

    private func added(in document: PolicyDocument, to replacing: PolicyDocument) -> [PolicyDocumentRule] {
        document.rules.filter { replacing.rules.contains($0) == false }
    }
}

extension PolicyDocumentRule {
    /// Covers the same commands as `other`, at least as strictly.
    fileprivate func standsIn(for other: PolicyDocumentRule) -> Bool {
        predicate == other.predicate && verdict >= other.verdict
    }

    fileprivate func lasts(asLongAs other: PolicyDocumentRule) -> Bool {
        guard let end = expiresAt else { return true }
        guard let otherEnd = other.expiresAt else { return false }
        return end >= otherEnd
    }
}
