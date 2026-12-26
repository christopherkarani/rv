import Foundation
import RVDomain
import RVIsolation
import RVTheme
import RVPresentation
import RVSecrets

/// What `rv keep` will do with one value, decided before anything is sent
/// or stored. Pure: a function of the value, the name asked for, and what
/// rv keeps now.
struct KeepPlan: Sendable, Equatable {
    var name: String
    var recognised: RecognisedKey?
    /// The definition a new name gets; nil re-keeps an existing one (only its value changes).
    var definition: SecretsRun.Definition?
    var replaces: Bool { definition == nil }

    enum Refusal: Error, Sendable, Equatable {
        /// Not one printable word of 8 to 16 KiB characters.
        case notAKey
        /// No provider fingerprint matched and the name carries no defaults.
        case unknownProvider(name: String?)
        /// Bare `rv keep`, and rv already keeps the name: `rv keep NAME` replaces it.
        case alreadyKept(String)
        /// The key is one provider's, the name sends to another host.
        case mismatch(name: String, key: RecognisedKey, host: String)
    }

    static func make(
        value: FoundKeyValue, name requested: String?, kept: SecretsConfiguration,
        gateway: (String) -> KnownSecretDefaults.Gateway? = { KnownSecretDefaults.gateway(for: $0) }
    ) -> Result<KeepPlan, Refusal> {
        let text = String(decoding: value.bytes, as: UTF8.self)
        guard Data(text.utf8) == value.bytes, KeyScan.isRealValue(text) else { return .failure(.notAKey) }
        let recognised = KeyFingerprint.recognise(text)
        guard let name = requested ?? recognised?.provider.secretName else {
            return .failure(.unknownProvider(name: nil))
        }
        let keyHost = recognised.flatMap { gateway($0.provider.secretName) }.flatMap { URL(string: $0.upstream)?.host }

        if let existing = kept.secret(named: name) {
            guard requested != nil else { return .failure(.alreadyKept(name)) }
            if let recognised, let keyHost, let host = sendsTo(existing.delivery), host != keyHost {
                return .failure(.mismatch(name: name, key: recognised, host: host))
            }
            return .success(KeepPlan(name: name, recognised: recognised, definition: nil))
        }

        // A new name: its own defaults when it is a well-known name, else the
        // recognised provider's.
        if let own = gateway(name) {
            let host = URL(string: own.upstream)?.host ?? own.upstream
            if let recognised, let keyHost, keyHost != host {
                return .failure(.mismatch(name: name, key: recognised, host: host))
            }
            return .success(KeepPlan(name: name, recognised: recognised, definition: definition(own)))
        }
        guard let recognised, let defaults = gateway(recognised.provider.secretName) else {
            return .failure(.unknownProvider(name: requested))
        }
        return .success(KeepPlan(name: name, recognised: recognised, definition: definition(defaults)))
    }

    static func definition(_ gateway: KnownSecretDefaults.Gateway) -> SecretsRun.Definition {
        .gateway(
            upstream: gateway.upstream, baseURLEnv: gateway.baseURLEnv, placeholderPrefix: gateway.placeholderPrefix,
            allow: gateway.allow)
    }

    static func sendsTo(_ delivery: SecretDelivery) -> String? {
        switch delivery {
        case .gateway(let binding): binding.upstream.host
        case .awsSigV4(let binding): binding.upstream.host
        case .environment: nil
        }
    }
}

/// Where the value came from, as the first line says it.
enum KeepSource: Sendable, Equatable {
    case clipboard
    case stdin

    var phrase: String {
        switch self {
        case .clipboard: "from your clipboard"
        case .stdin: "from stdin"
        }
    }
}

/// The words of `rv keep` (v6c, "Copy. Keep. Done."). One idea a line, no
/// value ever. Colour goes on the leading glyph only.
enum KeepScreen {
    /// `◆ rv a Stripe test key, from your clipboard`.
    static func heading(_ plan: KeepPlan, source: KeepSource) -> String {
        let what = plan.recognised?.phrase ?? "a key for \(DisplayedText.field(plan.name))"
        return "◆ rv \(what), \(source.phrase)\n"
    }

    /// `✓ Kept as STRIPE_SECRET_KEY · works (200) · clipboard wiped`.
    static func kept(_ plan: KeepPlan, check: KeyCheck?, wiped: Bool?, seconds: Double? = nil) -> String {
        var line = "✓ Kept as \(DisplayedText.field(plan.name))"
        if plan.replaces { line += ", replacing the old one" }
        if let check { line += " · \(check.label)" }
        switch wiped {
        case true?: line += " · clipboard wiped"
        case false?: line += " · clipboard changed since, left alone"
        case nil: break
        }
        if let took = Ink.worthTiming(seconds) { line += " " + took }
        return line + "\n"
    }

    static func refusal(_ refusal: KeepPlan.Refusal, source: KeepSource) -> String {
        switch refusal {
        case .notAKey:
            let place = source == .clipboard ? "Your clipboard has" : "That has"
            return "✕ \(place) no key in it. Nothing kept.\n\n  Copy the key, then run:\n    rv keys add\n"
        case .unknownProvider(let name):
            let target = name.map(DisplayedText.field) ?? "NAME"
            return "✕ rv can't tell whose key this is · nothing kept\n> Name it: "
                + "\(CommandVocabulary.Alias.secretsAdd.invocation) \(target)\n"
        case .alreadyKept(let name):
            let field = DisplayedText.field(name)
            return "◐ rv already keeps \(field) · nothing changed\n> Replace it: rv keys add \(field)\n"
        case .mismatch(let name, let key, let host):
            return "✕ That's \(key.phrase), but \(DisplayedText.field(name)) sends to \(host) · nothing kept\n"
        }
    }

    /// The provider said no: nothing is kept and the clipboard stays.
    static func rejected(_ key: RecognisedKey?, check: KeyCheck) -> String {
        let who = key?.provider.displayName ?? "The provider"
        return "✕ \(who) turned it down (\(check.label.filter(\.isNumber))) · nothing kept" + rejectedNext
    }

    /// The way on after a provider said no; callers that say more drop it.
    static let rejectedNext = "\n> Copy a fresh key, then: rv keys add\n"

    static func notStored(_ name: String, reason: String) -> String {
        "✕ \(DisplayedText.field(name)) not kept: \(reason)\n"
    }

    /// The owner check said no: nothing is kept, the clipboard stays.
    static func ownerRefused(_ line: String) -> String {
        "✕ \(line) · nothing kept\n"
    }

    static let emptyClipboard = "✕ Your clipboard is empty. Nothing kept.\n\n  Copy the key, then run:\n    rv keys add\n"

    static func noClipboard(_ why: String) -> String {
        "✕ rv can't read the clipboard: \(why) · nothing kept\n> Read it from a file: rv keys add < key.txt\n"
    }

    /// An agent asked for a key only its person can add, and they were told.
    static func asked(_ title: String) -> String {
        "▲ Only your user can add a key. rv has asked them for \(title).\n"
            + "  Carry on; once it's added, your next `rv run <command>` has it.\n"
    }

    static func gate(_ gate: KeysGate) -> String? {
        switch gate {
        case .open, .automation: nil
        case .noTerminal: "✕ rv keys add needs you at a terminal. Nothing was read or kept.\n"
        case .agent(let host):
            "✕ rv keys add runs only in your own terminal, not inside \(host.displayName). Nothing was read or kept.\n"
        }
    }
}
