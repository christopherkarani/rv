import RVIsolation
import RVSecrets

/// One thing a key can be used for, in a person's words, and the rule it is.
struct KeyAction: Sendable, Equatable {
    /// The word `rv keys stripe allow refunds` takes.
    var word: String
    /// `make a refund`.
    var does: String
    var rule: String
}

/// What the rules on a kept key let it do, in words. The rules stay the
/// gateway's; this only reads them aloud.
enum KeyReach {
    static let actions: [String: [KeyAction]] = [
        "stripe": [
            KeyAction(word: "refunds", does: "make a refund", rule: "POST /v1/refunds/**"),
            KeyAction(word: "payments", does: "take a payment", rule: "POST /v1/payment_intents/**"),
            KeyAction(word: "checkout", does: "open a checkout", rule: "POST /v1/checkout/sessions/**"),
            KeyAction(word: "customers", does: "add or change a customer", rule: "POST /v1/customers/**"),
            KeyAction(word: "products", does: "add or change a product", rule: "POST /v1/products/**"),
            KeyAction(word: "prices", does: "add or change a price", rule: "POST /v1/prices/**"),
            KeyAction(word: "subscriptions", does: "change a subscription", rule: "POST /v1/subscriptions/**"),
            KeyAction(word: "invoices", does: "make an invoice", rule: "POST /v1/invoices/**"),
            KeyAction(word: "webhooks", does: "set up a webhook", rule: "POST /v1/webhook_endpoints/**"),
        ],
        "github": [
            KeyAction(word: "issues", does: "open or change an issue", rule: "POST,PATCH /repos/*/*/issues/**"),
            KeyAction(word: "pulls", does: "open or change a pull request", rule: "POST,PATCH /repos/*/*/pulls/**"),
            KeyAction(word: "releases", does: "make a release", rule: "POST,PATCH /repos/*/*/releases/**"),
            KeyAction(word: "graphql", does: "ask GitHub's GraphQL API", rule: "POST /graphql"),
        ],
        "vercel": [
            KeyAction(word: "deploys", does: "start a deploy", rule: "POST /v13/deployments/**"),
        ],
        "cloudflare": [
            KeyAction(word: "purge", does: "clear a cache", rule: "POST /client/v4/zones/*/purge_cache"),
        ],
        "linear": [
            KeyAction(word: "graphql", does: "read and change issues and projects", rule: "POST /graphql"),
        ],
        "notion": [
            KeyAction(word: "pages", does: "add or change a page", rule: "PATCH,POST /v1/pages/**"),
            KeyAction(word: "comments", does: "add a comment", rule: "POST /v1/comments"),
        ],
        "sentry": [
            KeyAction(word: "issues", does: "change an issue", rule: "PUT /api/0/issues/**"),
        ],
        "slack": [
            KeyAction(word: "messages", does: "post a message", rule: "POST /api/chat.postMessage"),
        ],
        "twilio": [
            KeyAction(word: "messages", does: "send a message", rule: "POST /2010-04-01/Accounts/*/Messages.json"),
        ],
        "sendgrid": [
            KeyAction(word: "mail", does: "send an email", rule: "POST /v3/mail/send"),
        ],
        "elevenlabs": [
            KeyAction(word: "speech", does: "make speech", rule: "POST /v1/text-to-speech/**"),
        ],
    ]

    /// Services whose key buys model calls: `run models`.
    private static let models: Set<String> = [
        "openai", "anthropic", "chatgpt", "openrouter", "gemini", "groq", "together", "cerebras", "fireworks",
        "perplexity", "cohere", "mistral", "deepseek", "xai", "moonshot", "kimi-coding", "zai", "minimax", "opencode",
    ]

    struct Words: Equatable, Sendable {
        var can: String
        /// Nil when nothing rv does holds it back.
        var cannot: String?
    }

    static func rules(_ delivery: SecretDelivery) -> [GatewayAllowance]? {
        switch delivery {
        case .gateway(let binding): binding.allow
        case .awsSigV4(let binding): binding.allow
        case .environment: nil
        }
    }

    static func words(_ service: KeyService, _ delivery: SecretDelivery) -> Words {
        if case .awsSigV4(let binding) = delivery { return KeyAddAWS.words(binding) }
        guard let allow = rules(delivery) else { return Words(can: "do anything the key can, with its real value") }
        guard allow.isEmpty == false else { return Words(can: "do anything the key can") }
        let known = actions[service.id] ?? []
        let asks = readsByPost.contains(service.id) ? Set(shippedRules(service)) : []
        var reads = false
        var makes: [String] = []
        for allowance in allow {
            if case .preset(let preset) = allowance {
                switch preset {
                case .readOnly, .githubRead: reads = true
                case .githubClone: makes.append("clone repositories")
                case .githubPush: makes.append("clone and push")
                }
            } else if case .rule(let rule) = allowance {
                if let action = known.first(where: { GatewayAllowance($0.rule) == allowance }) {
                    makes.append(action.does)
                } else if let methods = rule.methods, methods.isSubset(of: ["GET", "HEAD", "OPTIONS"]) {
                    reads = true
                } else if asks.contains(allowance.text) {
                    reads = true
                } else if models.contains(service.id) {
                    if makes.contains("run models") == false { makes.append("run models") }
                } else if rule.path == "/**" {
                    makes.append("read and send")
                } else {
                    makes.append(allowance.text)
                }
            }
        }
        if reads {
            let tables = sendsTo(delivery)?.hasSuffix(".supabase.co") == true ? "read your project's tables" : nil
            makes.insert(tables ?? reading[service.id] ?? "read", at: 0)
        }
        return Words(can: joined(makes), cannot: refused(service, reads: reads, makes: makes))
    }

    private static let reading = [
        "stripe": "read customers, payments and balances",
        "github": "read repositories, issues and pull requests",
        "vercel": "read projects and deploys",
        "cloudflare": "read zones, records and settings",
        "notion": "read and search pages",
        "sentry": "read projects and issues",
        "slack": "read channels, messages and people",
        "twilio": "read messages, calls and numbers",
        "sendgrid": "read templates, contacts and stats",
        "elevenlabs": "read voices and models",
        "supabase": "read organizations and projects",
    ]

    /// Services some of whose questions are a POST: the rules rv ships for
    /// them only read, whatever the method.
    private static let readsByPost: Set<String> = ["notion", "slack"]

    private static func shippedRules(_ service: KeyService) -> [String] {
        guard case .success(let catalog) = ProviderCatalog.shipped, let found = catalog.credential(for: service.usualName) else { return [] }
        return found.endpoint.allow.map(\.text)
    }

    /// The one site its key is sent to: `api.stripe.com`.
    static func sendsTo(_ delivery: SecretDelivery) -> String? { KeepPlan.sendsTo(delivery) }

    private static func refused(_ service: KeyService, reads: Bool, makes: [String]) -> String {
        if models.contains(service.id) { return "delete anything or touch the account" }
        let only = makes.count == 1
        if service.id == "stripe" { return only ? "move money or change anything" : "do anything else, like delete" }
        if reads, only { return "change or delete anything" }
        return makes.contains("read and send") ? "replace or delete anything" : "do anything else"
    }

    private static func joined(_ parts: [String]) -> String {
        guard parts.count > 1, let last = parts.last else { return parts.first ?? "do nothing" }
        return parts.dropLast().joined(separator: ", ") + " and " + last
    }

    // MARK: A refused call

    /// `make a refund` and `refunds` for `POST /v1/refunds`; the call itself
    /// where rv has no words for it.
    static func refusal(_ service: KeyService, rule: String) -> (does: String, allow: String) {
        let parts = rule.split(separator: " ", maxSplits: 1).map(String.init)
        if parts.count == 2,
            let action = (actions[service.id] ?? []).first(where: { action in
                GatewayAllowance(action.rule).map { GatewayAllowance.admits([$0], method: parts[0], path: parts[1]) } ?? false
            })
        {
            return (action.does, action.word)
        }
        return ("call \(rule)", SecretsEditRun.quoted(rule))
    }

    /// The rule for what a person typed after `allow`: a word from the
    /// table, or a rule as the gateway writes it.
    static func rule(_ service: KeyService, typed: String) -> GatewayAllowance? {
        let word = typed.lowercased()
        if let action = (actions[service.id] ?? []).first(where: { $0.word == word || $0.word == word + "s" }) {
            return GatewayAllowance(action.rule)
        }
        return GatewayAllowance(typed)
    }
}
