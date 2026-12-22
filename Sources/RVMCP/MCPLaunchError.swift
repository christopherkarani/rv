/// Whether the leases for this plan's placeholder servers can be bound
/// here, asked once and only when a server lists placeholders.
enum MCPPlaceholderCapability {
    case unprobed
    case available
    case unavailable(String)
}

public enum MCPLaunchError: Error, Sendable, Equatable {
    case unknownServer(String)
    case blocked(String)
    case secretUndefined(server: String, secret: String)
    case secretUnavailable(server: String, secret: String, reason: String)
    case sandbox(String)
    /// mcp.json was not written by rv. A remote entry would send stored
    /// tokens and header secrets to whatever URL the file now names.
    case untrustedRemote(String)

    public var message: String {
        switch self {
        case .unknownServer(let name): "mcp.json has no server named \(MCPDisplayedText.field(name))"
        case .blocked(let name): "\(MCPDisplayedText.field(name)) is blocked by mcp.json or organization policy"
        case .secretUndefined(let server, let secret): "\(server) uses secret \(secret), which secrets.json does not define"
        case .secretUnavailable(let server, let secret, let reason): "\(server) could not read secret \(secret): \(reason)"
        case .sandbox(let reason): "sandbox: \(reason)"
        case .untrustedRemote(let name):
            "\(name) is in an untrusted mcp.json, so rv will not start it, resolve its secrets, or send its tokens"
        }
    }
}
