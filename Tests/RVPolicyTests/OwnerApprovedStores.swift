import Foundation
import RVDomain
@_spi(OwnerCheck) import RVHistory
@testable import RVPolicy

/// Store writes with the owner's word: most tests here are about what a
/// store writes, not who approved it. `ChangeAuthorityStoreTests` holds the
/// tests that pass any other authority.
extension ChangeAuthority {
    static var testOwner: ChangeAuthority { .owner(OwnerApproval(checked: "owner (test)")) }
}

extension TypedRuleStore {
    func saveMachine(_ document: PolicyDocument) throws { try saveMachine(document, by: .testOwner) }
    func saveMachine(_ rules: [TypedRule]) throws { try saveMachine(rules, by: .testOwner) }

    func saveRepo(_ document: PolicyDocument, workspace: URL) throws {
        try saveRepo(document, workspace: workspace, by: .testOwner)
    }

    func saveRepo(_ rules: [TypedRule], workspace: URL) throws {
        try saveRepo(rules, workspace: workspace, by: .testOwner)
    }

    func reinitializeMachineLog() throws { try reinitializeMachineLog(by: .testOwner) }

    @discardableResult
    func rollbackMachine(
        to revision: Int, expected: PolicyRollbackBinding, admit: ((PolicyDocument) throws -> Void)? = nil
    ) throws -> PolicyRevision {
        try rollbackMachine(to: revision, expected: expected, admit: admit, by: .testOwner)
    }

    @discardableResult
    func rollbackMachine(
        toRevision target: Int, expected: PolicyRollbackBinding?,
        admit: ((PolicyDocument) throws -> Void)? = nil, interlock: RollbackInterlock?
    ) throws -> PolicyRevision {
        try rollbackMachine(
            toRevision: target, expected: expected, admit: admit, interlock: interlock, by: .testOwner)
    }

    @discardableResult
    func rollbackRepo(
        to revision: Int, workspace: URL, expected: PolicyRollbackBinding,
        admit: ((PolicyDocument) throws -> Void)? = nil
    ) throws -> PolicyRevision {
        try rollbackRepo(to: revision, workspace: workspace, expected: expected, admit: admit, by: .testOwner)
    }

    @discardableResult
    func rollbackRepo(
        to revision: Int, workspace: URL, expected: PolicyRollbackBinding?,
        admit: ((PolicyDocument) throws -> Void)? = nil, interlock: RollbackInterlock?
    ) throws -> PolicyRevision {
        try rollbackRepo(
            to: revision, workspace: workspace, expected: expected, admit: admit, interlock: interlock,
            by: .testOwner)
    }
}

extension PolicyWorkspace {
    func replaceCeiling(_ ceiling: PolicyCeiling, now: Date) throws {
        try replaceCeiling(ceiling, now: now, by: .testOwner)
    }

    @discardableResult
    func upsert(_ rule: PolicyDocumentRule, layer: PolicyDocumentLayer, now: Date) throws -> PolicyDocument {
        try upsert(rule, layer: layer, now: now, by: .testOwner)
    }

    @discardableResult
    func mergeIncoming(_ incoming: PolicyDocument, layer: PolicyDocumentLayer, now: Date) throws -> PolicyDocument {
        try mergeIncoming(incoming, layer: layer, now: now, by: .testOwner)
    }

    @discardableResult
    func rollback(
        layer: PolicyDocumentLayer, to revision: Int, expected: PolicyRollbackBinding, now: Date
    ) throws -> PolicyRevision {
        try rollback(layer: layer, to: revision, expected: expected, now: now, by: .testOwner)
    }
}

extension SafetyStore {
    func saveMachine(_ level: SafetyLevel) throws { try saveMachine(level, by: .testOwner) }
}

extension PacksConfigStore {
    static func save(_ config: PacksConfig, home: HomeDirectory) throws {
        try save(config, home: home, by: .testOwner)
    }
}

extension AllowlistStore {
    func add(_ entry: AllowlistEntry, tty: TTYCapability) throws { try add(entry, tty: tty, by: .testOwner) }
    func pin(_ entry: AllowlistEntry) throws { try pin(entry, by: .testOwner) }

    func pinExact(_ entry: AllowlistEntry, accept: ([AllowlistEntry]) -> Bool) throws -> Bool {
        try pinExact(entry, by: .testOwner, accept: accept)
    }
}

extension HostModeStore {
    func save(_ mode: HostMode, for host: HookHost, beforeWrite: () throws -> Void = {}) throws {
        try save(mode, for: host, by: .testOwner, beforeWrite: beforeWrite)
    }

    func savePause(_ window: GuardWindow) throws { try savePause(window, by: .testOwner) }
}

extension RulePinStore {
    @discardableResult
    func save(
        record: PendingApproval, polarity: PinnedRulePolarity, draft: String, now: Date,
        matchingView: MatchingView? = nil, maskedSegments: [String]? = nil
    ) throws -> RuleSaveOutcome {
        try save(
            record: record, polarity: polarity, draft: draft, now: now, matchingView: matchingView,
            maskedSegments: maskedSegments, by: .testOwner)
    }
}
