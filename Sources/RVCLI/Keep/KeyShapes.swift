import Foundation
import RVIsolation
import RVSecrets

/// Whose key a copied value is, for `rv keys add`: `KeyFingerprint`'s four
/// providers first, then the other services whose keys start with a mark of
/// their own. Only this command reads the wider table, so it changes nothing
/// about what the commit check finds.
enum KeyShapes {
    /// One mark: `re_` is Resend's.
    private static let marks: [(prefix: String, service: String, kind: String, least: Int)] = [
        ("sk-or-v1-", "openrouter", "key", 32), ("re_", "resend", "key", 16), ("gsk_", "groq", "key", 32),
        ("hf_", "huggingface", "token", 24), ("pplx-", "perplexity", "key", 32), ("xai-", "xai", "key", 40),
        ("r8_", "replicate", "token", 24), ("fc-", "firecrawl", "key", 24), ("sbp_", "supabase", "token", 32),
        ("sb_secret_", "supabase", "project key", 16), ("sb_publishable_", "supabase", "public key", 16),
        ("lin_api_", "linear", "key", 24), ("ntn_", "notion", "key", 24), ("npm_", "npm", "token", 32),
        ("SG.", "sendgrid", "key", 40), ("AIza", "gemini", "key", 30), ("AQ.", "gemini", "key", 30), ("fw_", "fireworks", "key", 16),
        ("csk-", "cerebras", "key", 24), ("lsv2_", "langsmith", "key", 24), ("sntrys_", "sentry", "token", 32),
        ("sntryu_", "sentry", "token", 32), ("xoxb-", "slack", "token", 24), ("pypi-", "pypi", "token", 40),
    ]

    /// Services whose key says whose it is, so a copied value that lacks the
    /// mark is not taken for one.
    static let marked = Set(marks.map(\.service)).union(KeyFingerprint.providers.map(\.id))

    static func recognise(_ value: String) -> RecognisedKey? {
        if let known = KeyFingerprint.recognise(value) { return known }
        if let kind = KeySupabase.token(value)?.kind, let service = KeyBook.services.first(where: { $0.id == "supabase" }) {
            return RecognisedKey(provider: provider(service), kind: kind)
        }
        guard value.utf8.allSatisfy({ KeyFingerprint.alnumDashUnderscore($0) || $0 == UInt8(ascii: ".") }) else { return nil }
        for mark in marks where value.hasPrefix(mark.prefix) && value.utf8.count >= mark.prefix.utf8.count + mark.least {
            guard let service = KeyBook.services.first(where: { $0.id == mark.service }) else { return nil }
            return RecognisedKey(provider: provider(service), kind: mark.kind)
        }
        return nil
    }

    /// `service` as the keep flow knows a provider, with its read-only check.
    static func provider(_ service: KeyService) -> KeyProvider {
        KeyFingerprint.providers.first { $0.id == service.id }
            ?? KeyProvider(id: service.id, displayName: service.title, secretName: service.usualName, probe: probes[service.id])
    }

    /// One read-only call per service that has one any key may make. A `401`
    /// from these asks before it stops: some providers answer it for a key
    /// that is only narrow.
    private static let probes: [String: KeyProbe] = [
        "openrouter": KeyProbe(host: "openrouter.ai", path: "/api/v1/key", credential: .bearer),
        "groq": KeyProbe(host: "api.groq.com", path: "/openai/v1/models", credential: .bearer),
        "replicate": KeyProbe(host: "api.replicate.com", path: "/v1/account", credential: .bearer),
        "huggingface": KeyProbe(host: "huggingface.co", path: "/api/whoami-v2", credential: .bearer),
        "cloudflare": KeyProbe(host: "api.cloudflare.com", path: "/client/v4/user/tokens/verify", credential: .bearer),
        "mistral": KeyProbe(host: "api.mistral.ai", path: "/v1/models", credential: .bearer),
        "deepseek": KeyProbe(host: "api.deepseek.com", path: "/models", credential: .bearer),
        "xai": KeyProbe(host: "api.x.ai", path: "/v1/models", credential: .bearer),
        "cerebras": KeyProbe(host: "api.cerebras.ai", path: "/v1/models", credential: .bearer),
        "vercel": KeyProbe(host: "api.vercel.com", path: "/v2/user", credential: .bearer),
        "gemini": KeyProbe(
            host: "generativelanguage.googleapis.com", path: "/v1beta/models", credential: .header("x-goog-api-key"),
            // Google answers a key that isn't one with 400.
            rejects: [400]),
        "notion": KeyProbe(
            host: "api.notion.com", path: "/v1/users/me", credential: .bearer, fixedHeaders: ["Notion-Version": "2026-03-11"]),
        "sentry": KeyProbe(host: "sentry.io", path: "/api/0/organizations/", credential: .bearer),
        "sendgrid": KeyProbe(host: "api.sendgrid.com", path: "/v3/scopes", credential: .bearer),
        "elevenlabs": KeyProbe(host: "api.elevenlabs.io", path: "/v1/models", credential: .header("xi-api-key")),
        "supabase": KeyProbe(host: "api.supabase.com", path: "/v1/projects", credential: .bearer),
    ]

    /// Whether a `401` from it settles the matter.
    static func rejectionIsFinal(_ provider: KeyProvider) -> Bool {
        provider.id == "gemini" || KeyFingerprint.providers.contains { $0.id == provider.id }
    }

    /// A value that could be a key at all: one word, long enough, with
    /// digits in it, and not an address or a path.
    static func looksLikeAKey(_ value: String) -> Bool {
        (16...4_096).contains(value.utf8.count) && value.contains { $0.isNumber } && value.contains { $0.isLetter }
            && value.contains("://") == false && value.hasPrefix("/") == false && value.hasPrefix("~") == false
            && value.unicodeScalars.allSatisfy { $0.value > 0x20 && $0.value < 0x7F }
    }
}
