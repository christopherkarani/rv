import Foundation
import RVDomain
@_spi(OwnerCheck) import RVHistory
import RVIsolation
import RVPolicy
@testable import RVCLI
import RVSecrets

/// Store writes with the owner's word, for tests that only need a file in
/// place. Tests of who approved a change pass `by:` themselves.
extension OwnerApproval {
    /// What a check that says yes hands out.
    static var test: OwnerApproval { OwnerApproval(checked: OwnerConfirmation.testAuthorization) }
}

extension ChangeAuthority {
    static var testOwner: ChangeAuthority { .owner(.test) }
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
}

extension PolicyWorkspace {
    @discardableResult
    func upsert(_ rule: PolicyDocumentRule, layer: PolicyDocumentLayer, now: Date) throws -> PolicyDocument {
        try upsert(rule, layer: layer, now: now, by: .testOwner)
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
}

extension HostModeStore {
    func save(_ mode: HostMode, for host: HookHost, beforeWrite: () throws -> Void = {}) throws {
        try save(mode, for: host, by: .testOwner, beforeWrite: beforeWrite)
    }

    func savePause(_ window: GuardWindow) throws { try savePause(window, by: .testOwner) }
}

extension SecretsConfiguration {
    func write(configDirectory: URL) -> Result<Void, SecretsConfigurationError> {
        write(configDirectory: configDirectory, by: .testOwner)
    }
}

extension SecretsRun {
    /// As the key commands call it.
    static func set(
        name: String, value: Data, definition: Definition?, agents: [String], description: String?,
        environment: SecretsEnvironment, expires: Date?? = nil, refresh: SecretRefreshInterval?? = nil,
        now: Date = Date()
    ) -> Result<String, CommandFailure> {
        set(
            name: name, value: value, definition: definition, agents: agents, description: description,
            environment: environment, expires: expires, refresh: refresh, now: now, by: .unasked(.keyCommand))
    }

    static func remove(name: String, environment: SecretsEnvironment) -> Result<String, CommandFailure> {
        remove(name: name, environment: environment, by: .notAsked)
    }
}
