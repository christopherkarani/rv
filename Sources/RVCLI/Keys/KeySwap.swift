import Foundation
import RVDomain
import RVHistory
import RVIsolation
import RVSecrets

/// Replaces the value of a key rv already defines. The definition does not
/// change, so `secrets.json` records nothing: the swap is recorded here,
/// write-ahead like every other change to the gate (`secrets.value`, the
/// name only). A swap nobody approved, or that the audit log cannot hold,
/// leaves the old value.
enum KeySwap {
    private struct NotStored: Error {}

    /// `notStored`: the caller's words for a key store that did not take
    /// the value.
    static func store(
        _ value: Data, for name: String, item: SecretKeychainItem, environment: SecretsEnvironment,
        by authority: borrowing ChangeAuthority, notStored: CommandFailure
    ) -> Result<Void, CommandFailure> {
        // Only the item's metadata is asked for, never its value. Linux's
        // Secret Service has none to give and neither has a locked Keychain,
        // so no answer is "unknown", not "absent".
        let held = environment.resolver.version(.keychain(service: item.service, account: item.account)) != nil
        let event = ConfigChangeAudit.setting(
            ConfigChangeAudit.secretValue, from: held ? "stored" : "unknown", to: "replaced",
            direction: .loosening, detail: ["changed": name])
        do {
            try ConfigChangeAudit.commit(event, by: authority, configDirectory: environment.configDirectory) {
                guard environment.keychain.store(item.service, item.account, value) else { throw NotStored() }
            }
            return .success(())
        } catch let refused as ConfigChangeUnrecorded {
            return .failure(CommandFailure(
                "the value of \(DisplayedText.field(name)) was not changed: \(ConfigChangeRefusal.why(refused.reason))",
                exitCode: ConfigChangeRefusal.exitCode(refused.reason)))
        } catch {
            return .failure(notStored)
        }
    }
}

extension SecretsRun {
    /// A secrets.json write failure; one refused at the write exits as
    /// every refused gate change does.
    static func failure(_ error: SecretsConfigurationError) -> CommandFailure {
        let exitCode =
            switch error {
            case .unrecorded: ConfigChangeRefusal.exitCode(.logUnavailable)
            case .ownerNotAsked: ConfigChangeRefusal.exitCode(.ownerNotAsked)
            default: Int32(1)
            }
        return CommandFailure(error.message, exitCode: exitCode)
    }
}
