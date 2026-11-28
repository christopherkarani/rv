import Foundation
import RVIsolation

/// What `rv mcp remove --forget` takes out of rv once the hosts are put
/// back: the servers no host still runs through rv, and the keys only they
/// read. Names only; a key's value is never here.
public struct MCPForgetPlan: Sendable, Equatable {
    public struct Kept: Sendable, Equatable {
        public var name: String
        public var reason: String
    }

    /// Servers to take out of mcp.json.
    public var servers: [String] = []
    /// rv keys to delete (secrets.json definition and Keychain item).
    public var keys: [String] = []
    /// Servers and keys that stay, each with why.
    public var kept: [Kept] = []

    public init(servers: [String] = [], keys: [String] = [], kept: [Kept] = []) {
        self.servers = servers
        self.keys = keys
        self.kept = kept
    }

    public var isEmpty: Bool { servers.isEmpty }
}

extension MCPAdoption {
    /// Which servers `rv mcp remove --forget` forgets: those whose host
    /// entries `removing` puts back, and those rv imported from `hosts`
    /// (nil: any host) that no host runs through rv now. A server another
    /// host entry still routes through rv stays, and so does a key another
    /// server still reads. `entries` are the host entries as they are
    /// before the put-back.
    public static func forgetPlan(
        removing: [MCPRouteChange],
        hosts: Set<MCPHost>?,
        entries: [MCPHostEntry],
        configuration: MCPConfiguration,
        secrets: SecretsConfiguration
    ) -> MCPForgetPlan {
        struct Place: Hashable { var path: String; var name: String }
        let puttingBack = Set(removing.map { Place(path: $0.path, name: $0.name) })
        var candidates = Set(removing.map(\.name))
        for server in configuration.servers {
            if let host = importedHost(server), hosts?.contains(host) ?? true { candidates.insert(server.name) }
        }
        var plan = MCPForgetPlan()
        for name in candidates.sorted() {
            guard configuration.server(named: name) != nil else { continue }
            let still = entries.filter { entry in
                entry.governedServer == name && puttingBack.contains(Place(path: entry.configPath, name: entry.name)) == false
            }
            if still.isEmpty {
                plan.servers.append(name)
            } else {
                let routing = MCPHost.allCases.filter { host in still.contains { $0.host == host } }.map(\.displayName)
                plan.kept.append(.init(
                    name: name, reason: "\(routing.joined(separator: " and ")) still run\(routing.count == 1 ? "s" : "") it through rv"))
            }
        }
        let forgotten = Set(plan.servers)
        let defined = Set(secrets.secrets.map(\.name))
        let remaining = configuration.servers.filter { forgotten.contains($0.name) == false }
        var keys = Set<String>()
        for server in configuration.servers where forgotten.contains(server.name) {
            keys.formUnion(secretNames(server).filter(defined.contains))
        }
        for key in keys.sorted() {
            if let user = remaining.first(where: { secretNames($0).contains(key) }) {
                plan.kept.append(.init(name: key, reason: "key: \(user.name) still reads it"))
            } else {
                plan.keys.append(key)
            }
        }
        return plan
    }

    /// The host rv's import recorded for `server` (`imported from cursor (…)`).
    static func importedHost(_ server: MCPServerDefinition) -> MCPHost? {
        guard let description = server.description, description.hasPrefix("imported from ") else { return nil }
        let rest = description.dropFirst("imported from ".count)
        return MCPHost(rawValue: String(rest.prefix { $0 != " " }))
    }

    /// mcp.json without the servers `plan` forgets.
    public static func forgetting(_ plan: MCPForgetPlan, in configuration: MCPConfiguration) -> MCPConfiguration {
        var updated = configuration
        let forgotten = Set(plan.servers)
        updated.servers.removeAll { forgotten.contains($0.name) }
        return updated
    }
}
