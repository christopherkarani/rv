import Foundation
import RVIsolation
import RVSecrets

/// Where a key that was copied goes: its name, the site it may be sent to,
/// and what agents may do with it.
extension KeyAddRun {
    struct Target: Equatable {
        var service: KeyService
        var name: String
        /// Nil when the name is kept already: only its value changes.
        var definition: SecretsRun.Definition?
        var agents: [String] = []
        var recognised: RecognisedKey?
        /// The site the key itself names, when it does.
        var site: String?
        var isLive: Bool { KeyPair.isLive(name) }
        var replaces: Bool { definition == nil }
        /// rv can't say where this key may go, so it asks.
        var needsSite: Bool { definition == .environment }
        /// `a Stripe test key`.
        var phrase: String {
            if let recognised { return recognised.phrase }
            let title = service.title
            return ("AEIOU".contains(title.first ?? "x") ? "an " : "a ") + title + " key"
        }
    }

    /// The agent list of a key only the person uses. An empty list would
    /// mean every agent.
    static let ownerOnly = "owner"

    /// What the word names: a service, and the exact name when one was typed.
    static func place(_ word: String, kept: [SecretDefinition] = []) -> (service: KeyService, name: String?)? {
        if let service = KeyBook.find(word) {
            let name = service.names.first { $0.lowercased() == word.lowercased() }
            return (service, name)
        }
        if let mine = kept.first(where: { KeyBook.service(named: $0.name).id == word.lowercased() }) {
            return (KeyBook.service(named: mine.name), KeyPair.base(mine.name))
        }
        guard SecretsConfiguration.isVariableName(word), word == word.uppercased() else { return nil }
        return (KeyBook.service(named: word), word)
    }

    /// The gateway a new key for `service` gets: rv's own least-privilege
    /// one, else the provider's site from the catalog, read only.
    static func gateway(_ service: KeyService, name: String) -> KnownSecretDefaults.Gateway? {
        // A project's key has nothing to do at Supabase's own API.
        guard KeySupabase.projectNames.contains(KeyPair.base(name)) == false else { return nil }
        for name in [KeyPair.base(name), service.usualName] {
            if let known = KnownSecretDefaults.boxGateway(for: name) { return known }
            guard case .success(let catalog) = ProviderCatalog.shipped, let found = catalog.credential(for: name) else { continue }
            return KnownSecretDefaults.Gateway(
                upstream: found.endpoint.upstream.absoluteString, baseURLEnv: found.credential.baseURLEnv,
                placeholderPrefix: found.credential.placeholderPrefix,
                allow: found.endpoint.allow.isEmpty ? [.preset(.readOnly)] : found.endpoint.allow,
                alsoBaseURLEnvs: [])
        }
        return nil
    }

    static func target(_ value: String, service: KeyService, named: String?, kept: [SecretDefinition]) -> Target {
        let recognised = KeyAddAWS.isKeyID(value) ? KeyAddAWS.recognised : KeyShapes.recognise(value)
        // The names this service is kept under, the ones that own their value first.
        let mine = kept.filter { KeyBook.service(named: $0.name).id == service.id && KeyPair.isLive($0.name) == false }
        let owning = mine.first { $0.source == .keychain(service: SecretKeychain.service, account: $0.name) }
        // Supabase's keys say which of its names they go by.
        let base = named ?? (service.id == "supabase" ? KeySupabase.name(value) : nil) ?? owning?.name ?? service.usualName
        // A live key never takes the place of the one agents use.
        let live = KeyPair.isLive(base) == false && KeyPair.saysLive(value) == true && named == nil
        let name = live ? KeyPair.live(base) : base
        guard kept.contains(where: { $0.name == name }) == false else {
            return Target(service: service, name: name, definition: nil, recognised: recognised)
        }
        guard let gateway = gateway(service, name: name) else {
            // Until its owner says where this key may go, no agent is given it.
            return Target(
                service: service, name: name, definition: .environment, agents: [ownerOnly], recognised: recognised,
                site: KeySupabase.token(value)?.site)
        }
        var only = gateway
        if live || taken(gateway.baseURLEnv, kept) { only.baseURLEnv = "\(name)_BASE_URL" }
        return Target(
            service: service, name: name, definition: KeepPlan.definition(only), agents: live ? [ownerOnly] : [],
            recognised: recognised)
    }

    /// Each key needs an address variable of its own.
    static func taken(_ baseURLEnv: String, _ kept: [SecretDefinition]) -> Bool {
        kept.contains { if case .gateway(let binding) = $0.delivery { binding.baseURLEnv == baseURLEnv } else { false } }
    }

    // MARK: What was copied

    enum Look: Equatable {
        case take(Target)
        /// Another service's key, or not this service's shape.
        case other(String)
        /// A key, and rv can't tell whose.
        case unknown
        case nothing
    }

    /// What a copied or pasted text is to this run.
    static func look(_ text: String, wanted: (service: KeyService, name: String?)?, kept: [SecretDefinition]) -> Look {
        let recognised = KeyAddAWS.isKeyID(text) ? KeyAddAWS.recognised : KeyShapes.recognise(text)
        guard let wanted else {
            guard let recognised, let service = KeyBook.services.first(where: { $0.id == recognised.provider.id }) else {
                return KeyShapes.looksLikeAKey(text) ? .unknown : .nothing
            }
            return .take(target(text, service: service, named: nil, kept: kept))
        }
        // One half on its own is no key.
        if wanted.service.id == KeyAddAWS.service, recognised == nil {
            return KeyAddAWS.isSecret(text) ? .other("the secret half of an AWS key. rv needs the access key ID first") : .nothing
        }
        // A name the person typed takes any value that can be a key.
        if let name = wanted.name, KeyScan.isRealValue(text) || KeyShapes.looksLikeAKey(text) {
            if let recognised, KeyShapes.marked.contains(wanted.service.id), recognised.provider.id != wanted.service.id {
                return .other(recognised.phrase)
            }
            return .take(target(text, service: wanted.service, named: name, kept: kept))
        }
        if let recognised {
            return recognised.provider.id == wanted.service.id
                ? .take(target(text, service: wanted.service, named: nil, kept: kept)) : .other(recognised.phrase)
        }
        guard KeyShapes.marked.contains(wanted.service.id) == false, KeyShapes.looksLikeAKey(text) else { return .nothing }
        return .take(target(text, service: wanted.service, named: nil, kept: kept))
    }
}
