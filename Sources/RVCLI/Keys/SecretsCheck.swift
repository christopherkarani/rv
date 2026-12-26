import Foundation
import RVDomain
import RVPolicy
import RVSecrets

/// `rv secrets check`: whether a launch would get each secret now.
extension SecretsRun {
    struct CheckRow: Encodable, Equatable {
        var name: String
        var source: String
        var ok: Bool
        var fingerprint: String?
        var error: String?
        /// True for a `platform` source, so scripts can tell "no fingerprint" from "none available".
        var heldByPlatform: Bool? = nil
    }

    static func check(
        _ configuration: SecretsConfiguration, names: [String], environment: SecretsEnvironment
    ) -> Result<[CheckRow], CommandFailure> {
        let selected: [SecretDefinition]
        if names.isEmpty {
            selected = configuration.secrets
        } else {
            var picked: [SecretDefinition] = []
            for name in names {
                guard let secret = configuration.secret(named: name) else {
                    return .failure("\(DisplayedText.field(name)) is not defined in secrets.json")
                }
                picked.append(secret)
            }
            selected = picked
        }
        let fingerprinter = SecretFingerprinter.load(configDirectory: environment.configDirectory)
        // Check answers "would a launch get this value?": the same release a cage launch runs.
        let release = SecretRelease(resolver: environment.resolver, managed: environment.managed, now: environment.now)
        return .success(selected.map { secret in
            switch release.release([secret], to: .cage) {
            case .success(let released):
                // The gateway audits the access token itself, not the JSON an oauth source resolves to.
                let held = secret.source.isHeldByPlatform
                let fingerprint = held ? nil : released.first.flatMap { fingerprinter?.fingerprint(of: $0.value) }
                return CheckRow(
                    name: secret.name, source: secret.source.locator, ok: true, fingerprint: fingerprint, error: nil,
                    heldByPlatform: held ? true : nil)
            case .failure(let refusal):
                return CheckRow(
                    name: secret.name, source: secret.source.locator, ok: false, fingerprint: nil,
                    error: checkError(refusal, secret))
            }
        })
    }

    static func checkError(_ refusal: SecretRefusal, _ secret: SecretDefinition) -> String {
        switch refusal {
        case .policyInvalid(let reason): return "organization policy: \(reason)"
        case .refused(_, let reason):
            switch reason {
            case .organizationPolicy(let rule): return "organization policy: \(rule.message(secret: secret.name))"
            case .expired(let date): return "expired at \(SecretExpiry.text(date))"
            case .resolution(let error): return error.message
            case .unusableToken, .unusableCredentials: return secret.unusableCredentials
            case .gatewayOnly, .unusableEnvironmentValue, .notText, .lineBreak:
                return "cannot be delivered as an environment variable (not UTF-8 text or over 8 KiB)"
            }
        }
    }

    static func checkText(_ rows: [CheckRow]) -> String {
        guard rows.isEmpty == false else { return "No secrets configured.\n" }
        let width = rows.map(\.name.count).max() ?? 0
        return rows.map { row in
            let name = row.name.padding(toLength: width, withPad: " ", startingAt: 0)
            let found = row.heldByPlatform == true
                ? "no value in rv to check" : "fingerprint \(row.fingerprint ?? "unavailable")"
            if row.ok { return "ok    \(name)  \(found)  \(row.source)" }
            return "FAIL  \(name)  \(row.error ?? "unresolved")  \(row.source)"
        }.joined(separator: "\n") + "\n"
    }
}
