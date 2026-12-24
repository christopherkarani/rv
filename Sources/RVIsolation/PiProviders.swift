import Foundation
import RVSecrets

/// One model provider Pi can use on an API key rv holds: rv's provider
/// profile, Pi's own provider id and the variable Pi reads the key from.
/// rv's secret for it has the same name as Pi's variable, so the lease
/// puts the placeholder exactly where Pi looks.
///
/// Pi's defaults are its 1.9.1 catalog (`@earendil-works/pi-ai`,
/// `dist/providers/data/*.json`, and `providers.md`). Pi sets one base URL
/// per provider in `models.json` (`providers.<id>.baseUrl`), and that URL
/// applies to every model of the provider. Where Pi's own models of one
/// provider sit under two base paths, rv routes the path most of them use;
/// the rest fail at the provider rather than leave the gateway:
/// - OpenRouter: chat models at `/api/v1`; its Anthropic-messages models are left out.
/// - Fireworks: Anthropic-messages models at `/inference`; its chat-completions models are left out.
/// - OpenCode Zen and Go: OpenAI-API models under `/inference/…/openai/v1`.
public struct PiProvider: Sendable, Equatable {
    /// `providers.json` profile whose credential holds the key.
    public let profileID: String
    /// Pi's provider id: `models.json`, `auth.json` and `--provider`.
    public let piID: String
    /// rv's secret name, and the variable Pi reads.
    public let variable: String
    public let displayName: String
    /// Pi's default base URL for the provider.
    public let piBaseURL: String
    /// Hosts that serve Pi's base path: the profile's upstream must be one.
    public let hosts: Set<String>
    /// Full upstream paths the key may be spent on (GET and POST).
    public let allowPaths: [String]

    public var allow: [GatewayAllowance] {
        allowPaths.map { .rule(GatewayAccessRule(methods: ["GET", "POST"], path: $0, query: [:])) }
    }

    /// The path under the profile's upstream that Pi's base URL names, or
    /// nil when the profile's upstream does not serve it (another host, or
    /// an upstream path that is not a prefix of Pi's). "" when equal.
    public func suffix(under upstream: URL) -> String? {
        guard let pi = URL(string: piBaseURL), let host = upstream.host?.lowercased(), hosts.contains(host),
            upstream.scheme?.lowercased() == "https", upstream.port == nil, upstream.query == nil
        else { return nil }
        let base = upstream.path.hasSuffix("/") ? String(upstream.path.dropLast()) : upstream.path
        let wanted = pi.path.hasSuffix("/") ? String(pi.path.dropLast()) : pi.path
        guard base.isEmpty || wanted == base || wanted.hasPrefix(base + "/") else { return nil }
        return String(wanted.dropFirst(base.count))
    }
}

public enum PiProviders {
    static func row(
        _ profile: String, _ pi: String, _ variable: String, _ name: String, _ url: String, hosts: [String]? = nil,
        allow: [String]
    ) -> PiProvider {
        let host = URL(string: url)?.host?.lowercased() ?? ""
        return PiProvider(
            profileID: profile, piID: pi, variable: variable, displayName: name, piBaseURL: url,
            hosts: Set(hosts ?? [host]), allowPaths: allow)
    }

    /// Every provider rv can stage for Pi, in the order the start line and
    /// the picker name them. The second half needs the gateway profiles
    /// added with Pi (xAI to Vercel AI Gateway); until the catalog has a
    /// profile with that credential, the row is simply not used.
    public static let all: [PiProvider] = [
        row("anthropic", "anthropic", "ANTHROPIC_API_KEY", "Anthropic", "https://api.anthropic.com", allow: ["/v1/**"]),
        row("openai", "openai", "OPENAI_API_KEY", "OpenAI", "https://api.openai.com/v1", allow: ["/v1/**"]),
        row("gemini", "google", "GEMINI_API_KEY", "Gemini", "https://generativelanguage.googleapis.com/v1beta",
            allow: ["/v1beta/**"]),
        row("openrouter", "openrouter", "OPENROUTER_API_KEY", "OpenRouter", "https://openrouter.ai/api/v1",
            allow: ["/api/v1/**"]),
        row("groq", "groq", "GROQ_API_KEY", "Groq", "https://api.groq.com/openai/v1", allow: ["/openai/v1/**"]),
        // rv's profile names api.together.xyz; Pi's catalog api.together.ai. Both serve /v1.
        row("together", "together", "TOGETHER_API_KEY", "Together AI", "https://api.together.ai/v1",
            hosts: ["api.together.ai", "api.together.xyz"], allow: ["/v1/**"]),
        row("cerebras", "cerebras", "CEREBRAS_API_KEY", "Cerebras", "https://api.cerebras.ai/v1", allow: ["/v1/**"]),
        row("fireworks", "fireworks", "FIREWORKS_API_KEY", "Fireworks", "https://api.fireworks.ai/inference",
            allow: ["/inference/**"]),
        // Pi's Hugging Face models are on router.huggingface.co; rv's profile
        // is the Hub (huggingface.co), so this row waits for a router endpoint.
        row("huggingface", "huggingface", "HF_TOKEN", "Hugging Face", "https://router.huggingface.co/v1",
            allow: ["/v1/**"]),
        row("xai", "xai", "XAI_API_KEY", "xAI", "https://api.x.ai/v1", allow: ["/v1/**"]),
        row("deepseek", "deepseek", "DEEPSEEK_API_KEY", "DeepSeek", "https://api.deepseek.com",
            allow: ["/chat/completions", "/models", "/v1/**"]),
        row("mistral", "mistral", "MISTRAL_API_KEY", "Mistral", "https://api.mistral.ai", allow: ["/v1/**"]),
        row("moonshot", "moonshotai", "MOONSHOT_API_KEY", "Moonshot AI", "https://api.moonshot.ai/v1", allow: ["/v1/**"]),
        row("zai", "zai", "ZAI_API_KEY", "Z.AI", "https://api.z.ai/api/coding/paas/v4",
            allow: ["/api/coding/paas/v4/**"]),
        row("minimax", "minimax", "MINIMAX_API_KEY", "MiniMax", "https://api.minimax.io/anthropic",
            allow: ["/anthropic/**"]),
        row("opencode", "opencode", "OPENCODE_API_KEY", "OpenCode", "https://opencode.ai/inference/openai/v1",
            allow: ["/inference/openai/v1/**", "/inference/go/openai/v1/**"]),
        row("opencode", "opencode-go", "OPENCODE_API_KEY", "OpenCode", "https://opencode.ai/inference/go/openai/v1",
            allow: ["/inference/openai/v1/**", "/inference/go/openai/v1/**"]),
        row("vercel-ai-gateway", "vercel-ai-gateway", "AI_GATEWAY_API_KEY", "Vercel AI Gateway",
            "https://ai-gateway.vercel.sh", allow: ["/v1/**"]),
    ]

    /// Every variable a Pi key can come from, once each, in table order.
    public static var variables: [String] {
        var seen = Set<String>()
        return all.map(\.variable).filter { seen.insert($0).inserted }
    }

    /// One provider row a launch can route: its profile's upstream and the
    /// path Pi's base URL adds below it.
    public struct Route: Sendable, Equatable {
        public let provider: PiProvider
        public let upstream: URL
        public let baseURLEnv: String
        public let placeholderPrefix: String
        public let suffix: String
    }

    /// The rows `catalog` can route: a profile with that id, a credential
    /// named as Pi's variable, and an upstream that serves Pi's base path.
    public static func routes(catalog: ProviderCatalog) -> [Route] {
        all.compactMap { provider in
            guard let profile = catalog.profile(id: provider.profileID),
                let credential = profile.credentials.first(where: { $0.variable == provider.variable }),
                let endpoint = profile.endpoint(named: credential.endpoint),
                let suffix = provider.suffix(under: endpoint.upstream)
            else { return nil }
            return Route(
                provider: provider, upstream: endpoint.upstream, baseURLEnv: credential.baseURLEnv,
                placeholderPrefix: credential.placeholderPrefix, suffix: suffix)
        }
    }

    /// The secrets rv holds that Pi can use, with gateway delivery (only
    /// those reach a box as placeholders), once each in table order.
    public static func heldSecrets(configuration: SecretsConfiguration, catalog: ProviderCatalog) -> [String] {
        var seen = Set<String>()
        return routes(catalog: catalog).map(\.provider.variable).filter { name in
            guard seen.contains(name) == false, let secret = configuration.secret(named: name),
                case .gateway = secret.delivery
            else { return false }
            seen.insert(name)
            return true
        }
    }

    /// Display names, once each, in table order.
    public static func displayNames(_ providers: [PiProvider]) -> [String] {
        var seen = Set<String>()
        return providers.map(\.displayName).filter { seen.insert($0).inserted }
    }
}
