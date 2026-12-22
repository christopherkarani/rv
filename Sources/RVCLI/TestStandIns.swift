#if RV_TEST_OWNER_PRESENCE
import Foundation
import RVIsolation

// Only in a debug build made with RV_TEST_OWNER_PRESENCE=1, like
// TestOwnerPresence.swift; Scripts/check-no-test-owner-presence.sh fails a
// release whose binaries carry `environmentKey`.

/// Stand-ins for the parts of a Mac that belong to its owner, so rv's key
/// screens can be driven and captured there with made-up keys: a pasteboard
/// and Keychain items of their own names, no browser, no provider asked,
/// and no Touch ID sheet. One variable turns them all on, so a run never
/// has only some of them.
struct TestStandIns: Sendable {
    static let environmentKey = "RV_TEST_STANDINS"

    /// Names this run's pasteboard and Keychain items: `rv.test.<label>`.
    let label: String

    static var current: TestStandIns? { TestStandIns(CLIProcess.environment()) }

    /// Nil only when the variable is not set. A label that can't be used
    /// still never means the owner's own clipboard and keys.
    init?(_ environment: [String: String]) {
        guard let label = environment[Self.environmentKey] else { return nil }
        let fits = (1...32).contains(label.utf8.count)
            && label.utf8.allSatisfy { (97...122).contains($0) || (48...57).contains($0) || $0 == 45 }
        self.label = fits ? label : "run"
    }

    var name: String { "rv.test.\(label)" }

    /// The Keychain service rv's own items go under instead.
    func service(_ service: String) -> String { "\(name).\(service)" }

    func writer(_ real: SecretKeychainWriter) -> SecretKeychainWriter {
        SecretKeychainWriter(
            store: { real.store(service($0), $1, $2) }, delete: { real.delete(service($0), $1) })
    }

    /// Reads only this run's Keychain items; no other source is reached.
    func resolver(_ real: SecretResolver) -> SecretResolver {
        SecretResolver(
            resolve: { source in
                guard case .keychain(let service, let account) = source else { return .failure(.providerUnavailable("not in a test run")) }
                let stood = SecretSource.keychain(service: self.service(service), account: account)
                switch SecretRelease(resolver: real, policy: nil).readSource(stood, named: account) {
                case .success(let value): return .success(value)
                case .failure(let refusal): return .failure(.notFound("\(refusal)"))
                }
            },
            version: { source in
                guard case .keychain(let service, let account) = source else { return nil }
                return real.version(.keychain(service: self.service(service), account: account))
            })
    }

    /// Every provider says a made-up key works; `RV_TEST_STANDINS_ANSWER`
    /// may say `rejected` or `offline` instead.
    var answer: KeyCheck {
        switch CLIProcess.environment()["\(Self.environmentKey)_ANSWER"] {
        case "rejected": .rejected(401)
        case "offline": .offline
        default: .works(200)
        }
    }
}
#endif
