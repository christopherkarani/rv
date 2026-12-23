import Foundation

/// A provider rv can tell from a key's own shape, the name the key goes by,
/// and the one read-only call that says whether the key works.
struct KeyProvider: Sendable, Equatable {
    /// The provider catalog id (`ProviderCatalog`): `stripe`.
    var id: String
    /// `Stripe`, as a person reads it.
    var displayName: String
    /// The well-known name rv keeps it under (`KnownSecretDefaults.names`),
    /// which carries the gateway and least-privilege allow rules.
    var secretName: String
    /// The read-only call that checks the key, or nil when the provider has none.
    var probe: KeyProbe?
}

/// One read-only HTTPS call: a fixed host and path, and the headers that
/// carry the key. The key goes only to `host`; the checker follows no redirect.
struct KeyProbe: Sendable, Equatable {
    enum Credential: Sendable, Equatable {
        /// `Authorization: Bearer <key>`.
        case bearer
        /// `<name>: <key>`.
        case header(String)
    }

    var host: String
    var path: String
    var credential: Credential
    /// Headers the provider needs beside the key (`anthropic-version`).
    var fixedHeaders: [String: String] = [:]
    /// What it answers a key it doesn't take with, besides 401.
    var rejects: Set<Int> = []

    /// `https://<host><path>`, or nil if the pair is not a URL.
    var url: URL? {
        var components = URLComponents()
        components.scheme = "https"
        components.host = host
        components.path = path
        return components.url
    }

    /// Every header the request sends, the key's included. Callers never print it.
    func headers(for value: FoundKeyValue) -> [String: String] {
        var headers = fixedHeaders
        headers["User-Agent"] = "rv"
        let key = String(decoding: value.bytes, as: UTF8.self)
        switch credential {
        case .bearer: headers["Authorization"] = "Bearer \(key)"
        case .header(let name): headers[name] = key
        }
        return headers
    }
}

/// A key whose provider rv recognised, and how it reads aloud:
/// `a Stripe test key`.
struct RecognisedKey: Sendable, Equatable {
    var provider: KeyProvider
    /// `test key`, `restricted live key`, `key`, `token`.
    var kind: String

    /// `a Stripe test key`, `an OpenAI key`, `an Anthropic key`.
    var phrase: String {
        let words = "\(provider.displayName) \(kind)"
        let article = "AEIOU".contains(words.first ?? "x") ? "an" : "a"
        return "\(article) \(words)"
    }
}

/// The provider fingerprint table: which provider a key belongs to, read
/// from the key alone. Pure. Only shapes a provider documents as its own
/// (a fixed prefix and a charset and length after it) are recognised, and
/// only for providers rv can keep with no flags (`KnownSecretDefaults`).
/// Anything else is unrecognised, never guessed.
enum KeyFingerprint {
    static let openAI = KeyProvider(
        id: "openai", displayName: "OpenAI", secretName: "OPENAI_API_KEY",
        probe: KeyProbe(host: "api.openai.com", path: "/v1/models", credential: .bearer))
    static let anthropic = KeyProvider(
        id: "anthropic", displayName: "Anthropic", secretName: "ANTHROPIC_API_KEY",
        probe: KeyProbe(
            host: "api.anthropic.com", path: "/v1/models", credential: .header("x-api-key"),
            fixedHeaders: ["anthropic-version": "2023-06-01"]))
    static let stripe = KeyProvider(
        id: "stripe", displayName: "Stripe", secretName: "STRIPE_SECRET_KEY",
        probe: KeyProbe(host: "api.stripe.com", path: "/v1/balance", credential: .bearer))
    static let github = KeyProvider(
        id: "github", displayName: "GitHub", secretName: "GITHUB_TOKEN",
        probe: KeyProbe(
            host: "api.github.com", path: "/user", credential: .bearer,
            fixedHeaders: ["Accept": "application/vnd.github+json"]))

    static let providers = [openAI, anthropic, stripe, github]

    private struct Shape: Sendable {
        var prefix: String
        var provider: KeyProvider
        var kind: String
        /// Length of the part after the prefix.
        var body: ClosedRange<Int>
        var bodyBytes: @Sendable (UInt8) -> Bool = alnumDashUnderscore
    }

    private static let shapes: [Shape] = [
        // Anthropic API keys: sk-ant-api03-…; admin keys are not kept here.
        Shape(prefix: "sk-ant-api", provider: anthropic, kind: "key", body: 34...300),
        Shape(prefix: "sk-proj-", provider: openAI, kind: "key", body: 32...300),
        Shape(prefix: "sk-svcacct-", provider: openAI, kind: "key", body: 32...300),
        Shape(prefix: "sk_test_", provider: stripe, kind: "test key", body: 10...255, bodyBytes: alnum),
        Shape(prefix: "sk_live_", provider: stripe, kind: "live key", body: 10...255, bodyBytes: alnum),
        Shape(prefix: "rk_test_", provider: stripe, kind: "restricted test key", body: 10...255, bodyBytes: alnum),
        Shape(prefix: "rk_live_", provider: stripe, kind: "restricted live key", body: 10...255, bodyBytes: alnum),
        Shape(prefix: "github_pat_", provider: github, kind: "token", body: 82...82, bodyBytes: alnumUnderscore),
        Shape(prefix: "ghp_", provider: github, kind: "token", body: 36...36, bodyBytes: alnum),
        Shape(prefix: "gho_", provider: github, kind: "token", body: 36...36, bodyBytes: alnum),
    ]

    /// The provider of `value`, or nil when no shape matches it exactly.
    static func recognise(_ value: String) -> RecognisedKey? {
        let bytes = Array(value.utf8)
        for shape in shapes {
            let prefix = Array(shape.prefix.utf8)
            guard bytes.starts(with: prefix) else { continue }
            let body = bytes.dropFirst(prefix.count)
            guard shape.body.contains(body.count), body.allSatisfy(shape.bodyBytes) else { continue }
            return RecognisedKey(provider: shape.provider, kind: shape.kind)
        }
        // Legacy OpenAI user keys: sk-, 20 characters, T3BlbkFJ, 20 more.
        if bytes.count == 51, bytes.starts(with: Array("sk-".utf8)),
            String(decoding: bytes[23..<31], as: UTF8.self) == "T3BlbkFJ",
            bytes.dropFirst(3).allSatisfy(alnum)
        {
            return RecognisedKey(provider: openAI, kind: "key")
        }
        return nil
    }

    /// The provider rv keeps a well-known name for (`OPENAI_API_KEY` → OpenAI).
    static func provider(forSecretName name: String) -> KeyProvider? {
        providers.first { $0.secretName == name }
    }

    /// Every recognised key inside `line`: each maximal run of key
    /// characters (letters, digits, `_`, `-`) that is one key exactly.
    /// Returns the keys in order, never more than one per run.
    static func keys(in line: String) -> [(value: String, key: RecognisedKey)] {
        var found: [(String, RecognisedKey)] = []
        var run: [UInt8] = []
        func flush() {
            defer { run.removeAll() }
            guard run.isEmpty == false else { return }
            let text = String(decoding: run, as: UTF8.self)
            if let key = recognise(text) { found.append((text, key)) }
        }
        for byte in line.utf8 {
            if alnumDashUnderscore(byte) { run.append(byte) } else { flush() }
        }
        flush()
        return found
    }

    static func alnum(_ byte: UInt8) -> Bool {
        (48...57).contains(byte) || (65...90).contains(byte) || (97...122).contains(byte)
    }

    static func alnumUnderscore(_ byte: UInt8) -> Bool { alnum(byte) || byte == UInt8(ascii: "_") }

    static func alnumDashUnderscore(_ byte: UInt8) -> Bool { alnumUnderscore(byte) || byte == UInt8(ascii: "-") }
}

/// What the one live call said about a key.
enum KeyCheck: Sendable, Equatable {
    /// 2xx: the provider took the key.
    case works(Int)
    /// 403: the key is real but may not read this endpoint (a restricted key).
    case limited(Int)
    /// 401: the provider turned the key down.
    case rejected(Int)
    /// Any other status: rv cannot tell.
    case unsure(Int)
    /// No answer: offline, DNS, TLS, the time limit.
    case offline

    static func classify(status: Int) -> KeyCheck {
        switch status {
        case 200..<300: .works(status)
        case 401: .rejected(status)
        case 403: .limited(status)
        default: .unsure(status)
        }
    }

    /// `works (200)`, as the kept line shows it.
    var label: String {
        switch self {
        case .works(let code): "works (\(code))"
        case .limited(let code): "works, limited (\(code))"
        case .rejected(let code): "rejected (\(code))"
        case .unsure(let code): "not checked (\(code))"
        case .offline: "not checked (offline)"
        }
    }
}
