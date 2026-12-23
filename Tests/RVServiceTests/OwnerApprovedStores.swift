import Foundation
import RVDomain
@_spi(OwnerCheck) import RVHistory
@testable import RVPolicy
@testable import RVService

/// Store writes with the owner's word, for tests that only need a file in
/// place. Tests of who approved a change pass `by:` themselves.
extension ChangeAuthority {
    static var testOwner: ChangeAuthority { .owner(OwnerApproval(checked: "owner (test)")) }
}

extension TypedRuleStore {
    func saveMachine(_ document: PolicyDocument) throws { try saveMachine(document, by: .testOwner) }
    func saveMachine(_ rules: [TypedRule]) throws { try saveMachine(rules, by: .testOwner) }

    func saveRepo(_ rules: [TypedRule], workspace: URL) throws {
        try saveRepo(rules, workspace: workspace, by: .testOwner)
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
}

extension HostModeStore {
    func save(_ mode: HostMode, for host: HookHost) throws { try save(mode, for: host, by: .testOwner) }
}
