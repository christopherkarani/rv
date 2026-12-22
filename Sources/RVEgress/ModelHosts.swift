import Synchronization

/// The hosts a model call goes to. Past today's spend line the box's proxy
/// refuses them (`rv usage`; `SpendLine` in RVIsolation reads the line).
package enum ModelHosts {
    /// Model APIs a box agent calls: Claude, Codex (API and ChatGPT plan),
    /// Gemini, OpenRouter, OpenCode's gateway. Sign-in and other hosts
    /// stay open, so the owner can still raise the line and resume.
    private static let hosts: Set<String> = [
        "api.anthropic.com", "api.openai.com", "chatgpt.com", "generativelanguage.googleapis.com",
        "openrouter.ai", "opencode.ai", "api.x.ai", "api.mistral.ai", "api.deepseek.com",
    ]

    package static func contains(_ host: String) -> Bool {
        hosts.contains(host.lowercased())
    }
}

extension EgressProxy {
    /// While `spent` says so, new tunnels to model APIs are refused
    /// (`budget-spent`). Set once, when the box's proxy starts.
    public func refuseModelCalls(when spent: @escaping @Sendable () -> Bool) {
        modelCallsRefused.withLock { $0 = spent }
    }
}
