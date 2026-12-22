import Foundation

/// A service rv knows keys for: what a person calls it, the variable names
/// its keys go by, and the page where one is made.
package struct KeyService: Sendable, Equatable {
    /// `stripe`: the word `rv keys stripe` takes, and the provider
    /// catalog's id where it has one.
    package var id: String
    /// `Stripe`.
    package var title: String
    /// The names its key is kept under, the usual one first.
    package var names: [String]
    /// What it is besides the title: `git, gh and the API`.
    package var note: String?
    /// The page its keys are made on, without `https://`.
    package var page: String?
    /// The page for live keys, where test ones have their own.
    package var livePage: String?
    /// Who makes the key and answers for it, where that is another name:
    /// `Google` for Gemini.
    package var maker: String?
    /// Other words a person may type for it.
    package var words: [String] = []

    package var usualName: String { names.first ?? id }

    /// `resend.com`: where the page opens, short enough for a hint.
    package var pageHost: String? { page.flatMap { $0.split(separator: "/").first.map(String.init) } }

    /// What `rv keys add` takes for it: `stripe`, or the name itself when
    /// rv does not know the service.
    package var typed: String { KeyBook.find(id) == nil && id == usualName.lowercased() ? usualName : id }

    package var answersAs: String { maker ?? title }

    /// The page to open, for a live key when asked for one.
    package func url(live: Bool = false) -> URL? {
        ((live ? livePage : nil) ?? page).flatMap { URL(string: "https://" + $0) }
    }
}

/// The services rv knows by name (the approved keys page, 21 Dec 2026).
/// It only names and opens things: where a key may be sent is the provider
/// catalog's and secrets.json's to say, never this table's.
package enum KeyBook {
    package static let services: [KeyService] = [
        KeyService(
            id: "github", title: "GitHub", names: ["GITHUB_TOKEN", "GH_TOKEN", "RV_GIT_GITHUB", "RV_GH_GITHUB"],
            page: "github.com/settings/personal-access-tokens", words: ["gh", "git"]),
        KeyService(
            id: "openai", title: "OpenAI", names: ["OPENAI_API_KEY"], page: "platform.openai.com/api-keys", words: ["gpt"]),
        KeyService(
            id: "anthropic", title: "Anthropic", names: ["ANTHROPIC_API_KEY"], page: "platform.claude.com/settings/keys",
            words: ["claude"]),
        KeyService(
            id: "chatgpt", title: "ChatGPT", names: ["RV_CODEX_ACCESS_TOKEN"], note: "Codex sign-in",
            words: ["codex", "codex-chatgpt"]),
        KeyService(
            id: "stripe", title: "Stripe", names: ["STRIPE_SECRET_KEY", "STRIPE_API_KEY"],
            page: "dashboard.stripe.com/test/apikeys", livePage: "dashboard.stripe.com/apikeys"),
        KeyService(
            id: "openrouter", title: "OpenRouter", names: ["OPENROUTER_API_KEY"], page: "openrouter.ai/settings/keys"),
        KeyService(id: "resend", title: "Resend", names: ["RESEND_API_KEY"], page: "resend.com/api-keys"),
        KeyService(
            id: "cloudflare", title: "Cloudflare", names: ["CLOUDFLARE_API_TOKEN"],
            page: "dash.cloudflare.com/profile/api-tokens"),
        KeyService(id: "vercel", title: "Vercel", names: ["VERCEL_TOKEN"], page: "vercel.com/account/settings/tokens"),
        KeyService(
            id: "supabase", title: "Supabase", names: [
                "SUPABASE_ACCESS_TOKEN", "SUPABASE_SERVICE_ROLE_KEY", "SUPABASE_SECRET_KEY", "SUPABASE_ANON_KEY", "SUPABASE_PUBLISHABLE_KEY",
            ],
            page: "supabase.com/dashboard/account/tokens"),
        KeyService(
            id: "gemini", title: "Gemini", names: ["GEMINI_API_KEY", "GOOGLE_API_KEY", "GOOGLE_GENERATIVE_AI_API_KEY"],
            page: "aistudio.google.com/apikey", maker: "Google", words: ["google"]),
        KeyService(
            id: "huggingface", title: "Hugging Face", names: ["HF_TOKEN", "HUGGINGFACE_API_KEY", "HUGGING_FACE_HUB_TOKEN"],
            page: "huggingface.co/settings/tokens", words: ["hf", "hugging-face"]),
        KeyService(
            id: "perplexity", title: "Perplexity", names: ["PERPLEXITY_API_KEY"], page: "www.perplexity.ai/account/api/keys",
            words: ["pplx"]),
        KeyService(id: "opencode", title: "OpenCode", names: ["OPENCODE_API_KEY"], page: "opencode.ai/auth"),
        KeyService(
            id: "zai", title: "Z.ai", names: ["ZAI_API_KEY", "Z_AI_API_KEY"], page: "z.ai/manage-apikey/apikey-list",
            words: ["z.ai", "z-ai", "glm"]),
        KeyService(id: "linear", title: "Linear", names: ["LINEAR_API_KEY"], page: "linear.app/settings/account/security"),
        KeyService(
            id: "notion", title: "Notion", names: ["NOTION_API_KEY", "NOTION_TOKEN"], page: "www.notion.so/profile/integrations"),
        KeyService(
            id: "sentry", title: "Sentry", names: ["SENTRY_AUTH_TOKEN"], page: "sentry.io/settings/account/api/auth-tokens/"),
        KeyService(id: "groq", title: "Groq", names: ["GROQ_API_KEY"], page: "console.groq.com/keys"),
        KeyService(id: "mistral", title: "Mistral", names: ["MISTRAL_API_KEY"], page: "console.mistral.ai/api-keys"),
        KeyService(id: "deepseek", title: "DeepSeek", names: ["DEEPSEEK_API_KEY"], page: "platform.deepseek.com/api_keys"),
        KeyService(id: "xai", title: "xAI", names: ["XAI_API_KEY"], page: "console.x.ai", words: ["grok"]),
        KeyService(
            id: "together", title: "Together AI", names: ["TOGETHER_API_KEY"], page: "api.together.ai/settings/api-keys"),
        KeyService(id: "fireworks", title: "Fireworks", names: ["FIREWORKS_API_KEY"], page: "app.fireworks.ai/settings/users/api-keys"),
        KeyService(id: "cerebras", title: "Cerebras", names: ["CEREBRAS_API_KEY"], page: "cloud.cerebras.ai"),
        KeyService(id: "cohere", title: "Cohere", names: ["COHERE_API_KEY", "CO_API_KEY"], page: "dashboard.cohere.com/api-keys"),
        KeyService(
            id: "replicate", title: "Replicate", names: ["REPLICATE_API_TOKEN"], page: "replicate.com/account/api-tokens"),
        KeyService(id: "exa", title: "Exa", names: ["EXA_API_KEY"], page: "dashboard.exa.ai/api-keys"),
        KeyService(id: "firecrawl", title: "Firecrawl", names: ["FIRECRAWL_API_KEY"], page: "www.firecrawl.dev/app/api-keys"),
        KeyService(id: "langsmith", title: "LangSmith", names: ["LANGSMITH_API_KEY"], page: "smith.langchain.com/settings"),
        KeyService(
            id: "moonshot", title: "Moonshot", names: ["MOONSHOT_API_KEY"], page: "platform.moonshot.ai/console/api-keys"),
        KeyService(id: "kimi-coding", title: "Kimi", names: ["KIMI_API_KEY"], words: ["kimi"]),
        KeyService(id: "minimax", title: "MiniMax", names: ["MINIMAX_API_KEY"]),
        KeyService(id: "elevenlabs", title: "ElevenLabs", names: ["ELEVENLABS_API_KEY", "ELEVEN_API_KEY"], page: "elevenlabs.io/app/settings/api-keys"),
        KeyService(id: "sendgrid", title: "SendGrid", names: ["SENDGRID_API_KEY"], page: "app.sendgrid.com/settings/api_keys"),
        KeyService(id: "twilio", title: "Twilio", names: ["TWILIO_AUTH_TOKEN"], page: "console.twilio.com"),
        KeyService(id: "slack", title: "Slack", names: ["SLACK_BOT_TOKEN", "SLACK_TOKEN"], page: "api.slack.com/apps"),
        KeyService(id: "npm", title: "npm", names: ["NPM_TOKEN", "NODE_AUTH_TOKEN"], page: "www.npmjs.com/settings/~/tokens"),
        KeyService(id: "pypi", title: "PyPI", names: ["TWINE_PASSWORD"], page: "pypi.org/manage/account/token/"),
        KeyService(
            id: "aws", title: "AWS", names: ["AWS_SECRET_ACCESS_KEY"], page: "console.aws.amazon.com/iam/home#/security_credentials", words: ["amazon"]),
    ]

    /// The service a kept name belongs to: the table's; `Acme` for
    /// `ACME_API_KEY`, which rv knows nothing else about; else the name alone.
    package static func service(named name: String) -> KeyService {
        let base = KeyPair.base(name)
        if let known = services.first(where: { $0.names.contains(base) }) { return known }
        if let ending = endings.first(where: { base.hasSuffix($0) && base.count > $0.count }) {
            let words = base.dropLast(ending.count).split(separator: "_").map { $0.lowercased() }
            let id = words.joined(separator: "-")
            // `GITHUB_API_KEY` is a name of its own, not another of GitHub's.
            if words.isEmpty == false, find(id) == nil {
                return KeyService(id: id, title: words.map { $0.prefix(1).uppercased() + $0.dropFirst() }.joined(separator: " "), names: [base])
            }
        }
        return KeyService(id: base.lowercased(), title: base, names: [base])
    }

    private static let endings = ["_API_KEY", "_API_TOKEN", "_ACCESS_TOKEN", "_AUTH_TOKEN", "_SECRET_KEY", "_TOKEN"]

    /// `ACME_API_KEY` for `acme`: the name a key of a service rv does not
    /// know is kept under. Nil when the word can't be made into one.
    package static func name(for word: String) -> String? {
        let letters = word.trimmingCharacters(in: .whitespaces).uppercased()
        let base = String(letters.map { " -.".contains($0) ? "_" : $0 })
        let name = endings.contains(where: { base.hasSuffix($0) && base.count > $0.count }) ? base : base + "_API_KEY"
        return base.first?.isLetter == true && SecretsConfiguration.isVariableName(name) ? name : nil
    }

    /// What a person typed: a service (`stripe`, `Stripe`, `hf`) or a
    /// variable name. Nil when it is neither.
    package static func find(_ word: String) -> KeyService? {
        let typed = word.lowercased()
        return services.first { service in
            service.id == typed || service.title.lowercased() == typed || service.words.contains(typed)
                || service.names.contains { $0.lowercased() == typed }
        }
    }

    /// The names a row about `kept` keys says it is: GitHub's one token
    /// serves git, gh and the API.
    package static func note(_ service: KeyService, kept: [String]) -> String? {
        guard service.id == "github" else { return service.note }
        var parts: [String] = []
        if kept.contains("RV_GIT_GITHUB") { parts.append("git") }
        if kept.contains("RV_GH_GITHUB") { parts.append("gh") }
        if kept.contains("GITHUB_TOKEN") || kept.contains("GH_TOKEN") { parts.append("the API") }
        guard parts.count > 1 else { return parts.first == "the API" ? nil : parts.first.map { "\($0) only" } }
        return parts.dropLast().joined(separator: ", ") + " and " + (parts.last ?? "")
    }
}
