import Foundation

/// A server added, put right or taken away while an agent is running. It
/// comes in the way a restarted one does: initialized and listed by rv
/// before any call reaches it, and the client told that the tools changed.
/// Nothing the agent is in the middle of waits for it.
extension MCPGatewayCore {
    static let joining = "it was just added"

    /// Servers that are not up and will not come back on their own.
    public var downServers: Set<String> {
        Set(phases.compactMap { server, phase in if case .failed = phase { server } else { nil } })
    }

    /// Each server that is up or has been given up on; one still coming
    /// up is neither.
    public var health: [String: MCPServerHealth] {
        phases.compactMapValues { phase in
            switch phase {
            case .ready: .up
            case .failed: .down
            case .starting, .restarting: nil
            }
        }.merging(signedOut.map { ($0, .signedOut) }) { was, refused in was == .up ? was : refused }
    }

    func knows(_ server: String) -> Bool { upstreams[server] != nil }

    /// `upstream` was started: it is asked who it is and for its tools.
    /// Refused (nothing) while a server of that name is up or coming back.
    public mutating func join(_ upstream: Upstream) -> [MCPGatewayOutput] {
        let server = upstream.definition.name
        switch phases[server] {
        case nil, .failed?: break
        case .starting?, .ready?, .restarting?: return []
        }
        upstreams[server] = upstream
        if order.contains(server) == false { order.append(server) }
        launchListed[server] = []
        // What it had before is told again, and an app that asked while it
        // had no tools at all hears of its first.
        clientToldTools = true
        phases[server] = .restarting(Self.joining, .relisting(until: nil))
        return [initialize(server)]
    }

    /// A verified, newer mcp.json: rules and definitions from now on.
    /// Returns the running servers whose own setup changed, which the
    /// runtime stops; they come back on the new one.
    public mutating func adopt(_ newer: MCPConfiguration) -> [String] {
        let old = configuration
        configuration = newer
        return order.filter { server in
            guard let definition = newer.server(named: server) else { return false }
            upstreams[server]?.definition = definition
            return old.server(named: server) != definition
        }
    }

    /// Whether `server` still has a call to answer.
    func isAnswering(_ server: String) -> Bool {
        pending.values.contains { if case .call(let call) = $0 { call.server == server } else { false } }
    }

    /// The person took `server` away while it has a call to answer.
    mutating func startLeaving(_ server: String) -> [MCPGatewayOutput] {
        leaving.insert(server).inserted ? toolsChanged() : []
    }

    /// The person put `server` back before it had left.
    mutating func stay(_ server: String) -> [MCPGatewayOutput] {
        leaving.remove(server) == nil ? [] : toolsChanged()
    }

    /// The person took `server` away: no list or call names it again.
    public mutating func leave(_ server: String) -> [MCPGatewayOutput] {
        leaving.remove(server)
        return setPhase(server, .failed("your user removed it"))
    }

    /// The person took a server's new wording (`rv mcp <server> changes`):
    /// agents read it from their next listing.
    mutating func accept(_ wording: [String: [String: JSONValue]]) {
        for (server, tools) in wording { accepted[server, default: [:]].merge(tools) { $1 } }
    }

    /// Which servers the client may use changed, so it asks again.
    public mutating func toolsChanged() -> [MCPGatewayOutput] {
        guard clientToldTools else { return [] }
        return [.toClient(Self.notification("notifications/tools/list_changed", nil))]
    }
}
