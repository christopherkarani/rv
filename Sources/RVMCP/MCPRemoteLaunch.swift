import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
import Synchronization

/// How to reach one remote upstream; header secrets are already substituted.
public struct MCPRemoteLaunch: Sendable, Equatable {
    public var server: String
    public var url: URL
    public var headers: [String: String]
    public var transport: MCPRemoteTransport
    /// From `rv mcp connect`; only for servers without an Authorization header.
    public var oauth: MCPOAuthTokens?
    /// How long a request may go without a byte of its reply before the
    /// HTTP layer gives up on it; see `answerTimeout(callTimeoutSeconds:startTimeoutSeconds:)`.
    public var answerTimeout: TimeInterval

    public init(
        server: String, url: URL, headers: [String: String] = [:], transport: MCPRemoteTransport = .http,
        oauth: MCPOAuthTokens? = nil,
        answerTimeout: TimeInterval = MCPRemoteLaunch.answerTimeout(
            callTimeoutSeconds: MCPServerDefinition.defaultCallTimeoutSeconds,
            startTimeoutSeconds: MCPServerDefinition.defaultStartTimeoutSeconds)
    ) {
        self.server = server
        self.url = url
        self.headers = headers
        self.transport = transport
        self.oauth = oauth
        self.answerTimeout = answerTimeout
    }

    /// Past every limit the gateway core sets for this server (a call's
    /// total limit, `initialize`, a `tools/list` page) by a minute, so the
    /// core's deadline is the one that fires: it records the call as timed
    /// out, tells the client why and asks the server to cancel.
    public static func answerTimeout(callTimeoutSeconds: Int, startTimeoutSeconds: Int) -> TimeInterval {
        let core = max(
            TimeInterval(callTimeoutSeconds) * MCPGatewayCore.callTimeoutCeilingFactor,
            TimeInterval(startTimeoutSeconds), MCPGatewayDeadlines.standardList)
        return core + 60
    }
}

/// Why one server is not started while the others serve. Nothing is
/// resolved, leased or caged for it.
public enum MCPServerRefusal: Sendable, Equatable {
    case placeholder(MCPPlaceholderRefusal)
    /// The host cages servers, and this one's entry has no `sandbox` or
    /// asks for open network without listing hosts.
    case sandbox(String)
    /// `${secret:NAME}` is in its `args`. rv never puts a secret value in
    /// a process's arguments: `ps` shows them to every user.
    case secretInArguments(MCPArgumentSecret)
    /// It runs rv's own gateway (``MCPGatewaySelf``), which would start
    /// itself again and again.
    case rvGateway

    public var message: String {
        switch self {
        case .placeholder(let refusal): refusal.message
        case .sandbox(let reason): MCPLaunchError.sandbox(reason).message
        case .secretInArguments(let found): MCPLaunchPlanner.argumentSecretMessage(found)
        case .rvGateway: MCPGatewaySelfWords.reason
        }
    }
}

public enum MCPUpstreamConnection: Sendable, Equatable {
    case process(MCPUpstreamLaunch)
    /// Started suspended in its own process group, its lease bound to that
    /// group, then resumed; it holds placeholders, not those secrets' values.
    case placeholderBound(MCPUpstreamLaunch, MCPPlaceholderBinding)
    /// Not started; the reason is logged and the server reported exited.
    case refused(server: String, MCPServerRefusal)
    case remote(MCPRemoteLaunch)

    public var server: String {
        switch self {
        case .process(let launch): launch.server
        case .placeholderBound(let launch, _): launch.server
        case .refused(let server, _): server
        case .remote(let launch): launch.server
        }
    }

    public var process: MCPUpstreamLaunch? {
        if case .process(let launch) = self { return launch }
        return nil
    }

    public var remote: MCPRemoteLaunch? {
        if case .remote(let launch) = self { return launch }
        return nil
    }
}

/// Bearer tokens for a remote upstream (OAuth). `refresh` gets the token a
/// 401 rejected and is true when a newer one is ready (refreshed now, or
/// already by another request).
public struct MCPRemoteAuthorizer: Sendable {
    public var token: @Sendable () -> String?
    public var refresh: @Sendable (_ rejected: String?) -> Bool

    public init(token: @escaping @Sendable () -> String?, refresh: @escaping @Sendable (_ rejected: String?) -> Bool) {
        self.token = token
        self.refresh = refresh
    }
}
