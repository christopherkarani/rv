import Foundation

/// The short list of MCP servers rv has checked by hand: what each one
/// runs or where it lives, the key it needs, and what it reaches beyond a
/// sealed server. `rv mcp add linear` and `rv mcp fix` read it, so a name
/// never turns into a search of a registry anyone can publish to
/// (Chris, 21 Dec 2026: a short checked list, plus anything he copies).
public struct MCPKnownServer: Sendable, Equatable {
    public enum Launch: Sendable, Equatable {
        /// An npm package run by `npx -y`.
        case npm(String)
        /// The provider's own server, over HTTPS.
        case remote(String)
    }

    /// The provider key it needs, and the variable or header that carries it.
    public struct Key: Sendable, Equatable {
        public var variable: String
        /// As people say it: `Perplexity`.
        public var provider: String

        public init(variable: String, provider: String) {
            self.variable = variable
            self.provider = provider
        }
    }

    public var name: String
    /// Other names apps give the same server.
    public var aliases: [String]
    /// As people say it: `Linear`.
    public var title: String
    /// What it does for an agent, for the server's own page.
    public var does: String
    public var launch: Launch
    public var key: Key?
    /// Signs in through the browser (`rv mcp connect`).
    public var signsIn: Bool
    /// Sites it calls, besides the package registry.
    public var hosts: [String]
    /// Opens pages of the person's choosing, so its network is logged
    /// instead of limited to a list.
    public var browses: Bool

    public init(
        _ name: String, title: String, does: String, _ launch: Launch, aliases: [String] = [], key: Key? = nil,
        signsIn: Bool = false, hosts: [String] = [], browses: Bool = false
    ) {
        self.name = name
        self.aliases = aliases
        self.title = title
        self.does = does
        self.launch = launch
        self.key = key
        self.signsIn = signsIn
        self.hosts = hosts
        self.browses = browses
    }

    public var transport: MCPTransport {
        switch launch {
        case .npm(let package): .stdio(command: "npx", args: ["-y", package])
        case .remote(let url): .remote(url: url)
        }
    }

    /// Whether `definition` runs exactly this, with nothing of its own.
    public func runs(_ definition: MCPServerDefinition) -> Bool {
        guard definition.environment.isEmpty else { return false }
        func trimmed(_ url: String) -> String { url.hasSuffix("/") ? String(url.dropLast()) : url }
        switch transport {
        case .stdio(let command, let args): return definition.remote == nil && definition.command == command && definition.args == args
        case .remote(let url):
            guard let remote = definition.remote else { return false }
            return trimmed(remote.url.absoluteString) == trimmed(url)
                && remote.headers.keys.allSatisfy { key != nil && $0.lowercased() == "authorization" }
        }
    }

    /// `definition` with what the list knows that a config entry cannot
    /// say: the sites it calls, and its key by the name rv keeps it under.
    public func completing(_ definition: MCPServerDefinition, keptKeys: Set<String>) -> MCPServerDefinition {
        var definition = definition
        if definition.remote == nil, var sandbox = definition.sandbox {
            for host in hosts where sandbox.hosts.contains(host) == false { sandbox.hosts.append(host) }
            if browses { sandbox.enforcement = .audit }
            definition.sandbox = sandbox
        }
        if let key, definition.remote == nil, definition.secrets[key.variable] == nil,
            definition.environment[key.variable] == nil, keptKeys.contains(key.variable)
        {
            definition.secrets[key.variable] = key.variable
        }
        if let key, keptKeys.contains(key.variable), let remote = definition.remote,
            remote.headers.keys.contains(where: { $0.lowercased() == "authorization" }) == false
        {
            definition.remote?.headers["Authorization"] = "Bearer ${secret:\(key.variable)}"
        }
        return definition
    }
}

public enum MCPKnownServers {
    public static let all: [MCPKnownServer] = [
        MCPKnownServer(
            "memory", title: "Memory", does: "keeps notes between chats", .npm("@modelcontextprotocol/server-memory")),
        MCPKnownServer(
            "sequential-thinking", title: "Sequential Thinking", does: "helps an agent plan in steps",
            .npm("@modelcontextprotocol/server-sequential-thinking"), aliases: ["sequentialthinking"]),
        MCPKnownServer(
            "puppeteer", title: "Puppeteer", does: "opens pages, clicks and fills in forms",
            .npm("@modelcontextprotocol/server-puppeteer"), browses: true),
        MCPKnownServer(
            "perplexity", title: "Perplexity", does: "searches the web and answers with sources",
            .npm("@perplexity-ai/mcp-server"), aliases: ["perplexity-ask"],
            key: .init(variable: "PERPLEXITY_API_KEY", provider: "Perplexity"), hosts: ["api.perplexity.ai"]),
        MCPKnownServer(
            "playwright", title: "Playwright", does: "opens pages, clicks and fills in forms", .npm("@playwright/mcp"),
            browses: true),
        MCPKnownServer(
            "chrome-devtools", title: "Chrome DevTools", does: "opens pages in Chrome and reads what they do",
            .npm("chrome-devtools-mcp"), aliases: ["chrome-devtools-mcp"], browses: true),
        MCPKnownServer(
            "context7", title: "Context7", does: "looks up current docs for libraries",
            .remote("https://mcp.context7.com/mcp")),
        MCPKnownServer(
            "linear", title: "Linear", does: "reads and edits your Linear issues", .remote("https://mcp.linear.app/mcp"),
            signsIn: true),
        MCPKnownServer(
            "notion", title: "Notion", does: "reads and edits your Notion pages", .remote("https://mcp.notion.com/mcp"),
            signsIn: true),
        MCPKnownServer(
            "sentry", title: "Sentry", does: "reads your Sentry errors", .remote("https://mcp.sentry.dev/mcp"), signsIn: true),
        MCPKnownServer(
            "vercel", title: "Vercel", does: "reads your Vercel projects and deploys", .remote("https://mcp.vercel.com"),
            signsIn: true),
        MCPKnownServer(
            "stripe", title: "Stripe", does: "reads and edits your Stripe account", .remote("https://mcp.stripe.com"),
            signsIn: true),
        MCPKnownServer(
            "supabase", title: "Supabase", does: "works with your Supabase projects",
            .remote("https://mcp.supabase.com/mcp"), signsIn: true),
        MCPKnownServer(
            "github", title: "GitHub", does: "works with your GitHub repositories",
            .remote("https://api.githubcopilot.com/mcp/"),
            key: .init(variable: "GITHUB_TOKEN", provider: "GitHub")),
        MCPKnownServer(
            "huggingface", title: "Hugging Face", does: "searches models, datasets and papers",
            .remote("https://huggingface.co/mcp"), aliases: ["hf", "hugging-face"]),
    ]

    /// The server a person means by `word`: its name, title or an alias,
    /// in any case. Exact, never the nearest: a guess would run a program.
    public static func find(_ word: String) -> MCPKnownServer? {
        let word = word.lowercased()
        return all.first { $0.name == word || $0.title.lowercased() == word || $0.aliases.contains(word) }
    }
}
