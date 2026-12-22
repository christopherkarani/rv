import Dispatch
import Foundation
import RVDomain

/// A running gateway takes what changed without a restart (Chris, 21 Dec
/// 2026): servers added, gone or turned off, swapped keys, new wording.
extension MCPGatewayRuntime {
    /// What changed since serving began (`news`).
    public struct News: Sendable {
        /// A newer mcp.json the owner's rv signed, when there is one.
        public var configuration: MCPConfiguration?
        /// Planned and ready to start.
        public var joining: [(MCPGatewayCore.Upstream, MCPUpstreamConnection)] = []
        /// No longer in mcp.json.
        public var gone: [String] = []
        /// Running, and started again to pick up a changed key.
        public var renewed: [String] = []
        /// A server was turned on or off, or its new wording taken.
        public var switched = false
        /// The accepted wording now, when the person changed it.
        public var accepted: [String: [String: JSONValue]]?

        public init() {}

        var isEmpty: Bool {
            configuration == nil && joining.isEmpty && gone.isEmpty && renewed.isEmpty && switched == false && accepted == nil
        }
    }

    /// Looks for news every `newsInterval` until serving stops. Planning a
    /// server may wait on a key's store, so none of it is on the gateway
    /// queue.
    func watch(_ news: @escaping @Sendable ([String: MCPServerHealth]) -> News) {
        queue.asyncAfter(deadline: .now() + newsInterval) { [self] in
            guard stopping == false else { return }
            let health = core.health
            DispatchQueue.global(qos: .utility).async { [self] in
                let found = news(health)
                queue.async { [self] in
                    if found.isEmpty == false { take(found) }
                    watch(news)
                }
            }
        }
    }

    private func take(_ news: News) {
        guard stopping == false else {
            for (_, connection) in news.joining { Self.abandon(connection) }
            return
        }
        var stale = Set(news.renewed)
        if let configuration = news.configuration { stale.formUnion(core.adopt(configuration)) }
        for server in news.gone { letGo(server, until: Date().addingTimeInterval(Self.longestGoodbye)) }
        // Stopped, and brought back by the core's own restart on what is
        // written now.
        for server in stale.subtracting(news.gone).sorted() where live[server] != nil { stopUpstream(server) }
        for (upstream, connection) in news.joining {
            let server = upstream.definition.name
            guard live[server] == nil, restarting.contains(server) == false, core.downServers.contains(server) || core.knows(server) == false,
                begin(connection)
            else {
                Self.abandon(connection)
                continue
            }
            perform(core.join(upstream))
        }
        if let accepted = news.accepted { core.accept(accepted) }
        if news.switched { perform(core.toolsChanged()) }
    }

    /// How long a removed server may finish the call it is running.
    static let longestGoodbye: TimeInterval = 60

    /// Out of every listing at once, and stopped when the call it is
    /// running has its answer. One put back meanwhile stays.
    private func letGo(_ server: String, until: Date) {
        guard stopping == false else { return }
        guard core.isAnswering(server), Date() < until else {
            stopUpstream(server)
            return perform(core.leave(server))
        }
        perform(core.startLeaving(server))
        queue.asyncAfter(deadline: .now() + 0.25) { [self] in
            guard stopping == false else { return }
            if core.configuration.server(named: server) != nil { return perform(core.stay(server)) }
            letGo(server, until: until)
        }
    }

    /// Starts one planned connection. False when nothing runs.
    private func begin(_ connection: MCPUpstreamConnection) -> Bool {
        switch connection {
        case .process(let launch): return spawn(launch)
        case .placeholderBound(let launch, let binding): return spawnBound(launch, binding)
        case .remote(let launch):
            connect(launch)
            return true
        case .refused(let server, let refusal):
            log("not starting MCP server \(MCPDisplayedText.field(server)): \(refusal.message)")
            return false
        }
    }
}
