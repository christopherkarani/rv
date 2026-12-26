import Foundation
import RVDomain
import RVHistory
import RVIsolation
import RVSecrets

/// Taking keys out of rv: `rv secrets remove`, `rv keys remove` and
/// signing out all go through `drop`.
extension SecretsRun {
    /// What `drop` took out.
    struct Dropped {
        var secrets: [SecretDefinition] = []
        /// Items gone from rv's own store.
        var deleted: [String] = []
        /// Profiles that still list one of them.
        var profiles: [(id: String, names: [String])] = []
        /// Items the store would not delete: no key uses them any more, but
        /// the value is still there.
        var stuck: [String] = []
    }

    /// Takes `names` out of secrets.json in one write, then deletes the
    /// items in rv's store that no key left reads.
    ///
    /// The definitions go first (and are recorded): a write the audit log
    /// refuses leaves the values where they are.
    static func drop(
        _ names: Set<String>, environment: SecretsEnvironment, by authority: borrowing ChangeAuthority
    ) -> Result<Dropped, CommandFailure> {
        configuration(environment).flatMap { current in
            var dropped = Dropped(secrets: current.secrets.filter { names.contains($0.name) })
            var updated = current
            updated.secrets.removeAll { names.contains($0.name) }
            if updated != current,
                case .failure(let error) = updated.write(configDirectory: environment.configDirectory, by: authority)
            {
                return .failure(SecretsRun.failure(error))
            }
            let stillRead = Set(updated.secrets.compactMap(ownItem))
            for item in Set(dropped.secrets.compactMap(ownItem)).subtracting(stillRead).sorted() {
                if environment.keychain.delete(SecretKeychain.service, item) { dropped.deleted.append(item) } else { dropped.stuck.append(item) }
            }
            let gone = dropped.deleted
            KeyFacts.update(environment.configDirectory) { facts in for item in gone { facts.items[item] = nil } }
            dropped.profiles = profiles(environment).compactMap { profile in
                let listed = profile.secrets.filter(names.contains)
                return listed.isEmpty ? nil : (profile.id, listed)
            }
            return .success(dropped)
        }
    }

    /// The item in rv's own store `secret` reads, if it reads one.
    static func ownItem(_ secret: SecretDefinition) -> String? {
        guard case .keychain(let service, let account) = secret.source, service == SecretKeychain.service else { return nil }
        return account
    }

    static func remove(
        name: String, environment: SecretsEnvironment, by authority: borrowing ChangeAuthority
    ) -> Result<String, CommandFailure> {
        let current: SecretsConfiguration
        switch configuration(environment) {
        case .failure(let failure): return .failure(failure)
        case .success(let loaded): current = loaded
        }
        let shown = DisplayedText.field(name)
        let deleted = "Deleted \(shown) from \(SecretKeychain.storeName) (\(SecretKeychain.service))."
        let failed = CommandFailure("could not delete \(shown) from \(SecretKeychain.storeName)")
        guard let existing = current.secret(named: name) else {
            // A value left behind with no definition is still cleaned up.
            guard environment.keychain.delete(SecretKeychain.service, name) else { return .failure(failed) }
            return .success(deleted + "\n" + profileWarning(name, environment: environment))
        }
        // The names that read this key's own item can't work without it:
        // they go too (git and gh in boxes read the GitHub login's).
        let own = existing.source == .keychain(service: SecretKeychain.service, account: name)
        let names = own ? current.secrets.filter { $0.source == existing.source }.map(\.name) : [name]
        return drop(Set(names), environment: environment, by: authority).flatMap { dropped in
            guard dropped.stuck.isEmpty else { return .failure(failed) }
            var text = own ? deleted + "\n" : "Left the value in place at \(existing.source.locator).\n"
            for gone in names { text += "Removed \(DisplayedText.field(gone)) from secrets.json.\n" }
            for gone in names { text += profileWarning(gone, environment: environment) }
            return .success(text)
        }
    }

    private static func profileWarning(_ name: String, environment: SecretsEnvironment) -> String {
        let users = profiles(environment).filter { $0.secrets.contains(name) }.map(\.id)
        guard users.isEmpty == false else { return "" }
        return "warning: profiles \(users.joined(separator: ", ")) still list \(DisplayedText.field(name)); their launches will fail until you remove it.\n"
    }
}
