import Foundation
import RVFileStore
import RVIsolation

/// What `rv mcp remove --forget` takes out of rv once the hosts are put
/// back: the servers `rv mcp add` brought in that no host still runs
/// through rv, and the keys rv's import made only for them. Names only; a
/// key's value is never here.
public struct MCPForgetPlan: Sendable, Equatable {
    public struct Kept: Sendable, Equatable {
        public var name: String
        public var reason: String
    }

    /// Servers to take out of mcp.json.
    public var servers: [String] = []
    /// rv keys to delete (Keychain item, then secrets.json definition).
    public var keys: [String] = []
    /// Servers and keys that stay, each with why.
    public var kept: [Kept] = []

    public init(servers: [String] = [], keys: [String] = [], kept: [Kept] = []) {
        self.servers = servers
        self.keys = keys
        self.kept = kept
    }

    public var isEmpty: Bool { servers.isEmpty }

    /// Only what `confirmed` also forgets: a re-plan after the put-back may
    /// keep more, never forget more than the owner saw.
    public func narrowed(to confirmed: MCPForgetPlan) -> MCPForgetPlan {
        let servers = Set(confirmed.servers)
        let keys = Set(confirmed.keys)
        let shown = servers.union(keys).union(confirmed.kept.map(\.name))
        return MCPForgetPlan(
            servers: self.servers.filter(servers.contains), keys: self.keys.filter(keys.contains),
            kept: kept.filter { shown.contains($0.name) })
    }
}

/// The servers `rv mcp add` brought into mcp.json, and the hosts it took
/// each from: what `--forget` may take back out. A server `rv mcp import`
/// or the person added is never in it.
public enum MCPAdoptedServers {
    public static let fileName = "mcp-adopted.json"

    public static func load(configDirectory: URL) -> [String: Set<MCPHost>] {
        let url = configDirectory.appendingPathComponent(fileName)
        guard case .success(let data?) = OwnerOnlyFile.read(url, maximumBytes: 1024 * 1024),
            let root = try? JSONValue.parse(data, maximumDepth: 8), let servers = root["servers"]?.objectValue
        else { return [:] }
        var adopted: [String: Set<MCPHost>] = [:]
        for (name, hosts) in servers.entries {
            adopted[name] = Set((hosts.stringArray ?? []).compactMap(MCPHost.init(rawValue:)))
        }
        return adopted
    }

    @discardableResult
    public static func save(_ adopted: [String: Set<MCPHost>], configDirectory: URL) -> Bool {
        var servers = JSONObject()
        for (name, hosts) in adopted.sorted(by: { $0.key < $1.key }) where hosts.isEmpty == false {
            servers[name] = .array(MCPHost.allCases.filter(hosts.contains).map { .string($0.rawValue) })
        }
        let root = JSONValue.object(["version": .int(1), "servers": .object(servers)])
        return OwnerOnlyFile.write(Data(root.prettyText.utf8), to: configDirectory.appendingPathComponent(fileName))
    }
}

extension MCPAdoption {
    /// Which servers and keys `rv mcp remove --forget` forgets.
    /// - `adopted`: what `rv mcp add` brought in (`MCPAdoptedServers`);
    ///   only those taken from `hosts` (nil: any host) are candidates.
    /// - `removing`: the entries this remove puts back.
    /// - `stillRouted`: every setup-manifest entry still as rv wrote it.
    /// - `entries`: the host entries as they are now.
    ///
    /// A candidate any entry outside `removing` still launches as
    /// `… mcp serve --server NAME` stays, whatever program it names, and
    /// so does one a manifest entry still routes. Only a key rv's import
    /// made (rv's Keychain service, its own name, the import's
    /// description, environment delivery, no agent tags) that no other
    /// server reads is deleted; every other key stays, with why.
    public static func forgetPlan(
        adopted: [String: Set<MCPHost>],
        hosts: Set<MCPHost>?,
        removing: [MCPRouteChange],
        stillRouted: [MCPRouteChange],
        entries: [MCPHostEntry],
        configuration: MCPConfiguration,
        secrets: SecretsConfiguration
    ) -> MCPForgetPlan {
        struct Place: Hashable { var path: String; var name: String }
        let puttingBack = Set(removing.map { Place(path: $0.path, name: $0.name) })
        var plan = MCPForgetPlan()
        for (name, from) in adopted.sorted(by: { $0.key < $1.key }) {
            guard hosts.map({ from.isDisjoint(with: $0) == false }) ?? true, configuration.server(named: name) != nil
            else { continue }
            var routing = Set<MCPHost>()
            for entry in entries where launchesGateway(entry, for: name)
                && puttingBack.contains(Place(path: entry.configPath, name: entry.name)) == false
            {
                routing.insert(entry.host)
            }
            for record in stillRouted where record.name == name
                && puttingBack.contains(Place(path: record.path, name: record.name)) == false
            {
                routing.insert(record.host)
            }
            if routing.isEmpty {
                plan.servers.append(name)
            } else {
                let shown = MCPHost.allCases.filter(routing.contains).map(\.displayName)
                plan.kept.append(.init(
                    name: name, reason: "\(shown.joined(separator: " and ")) still run\(shown.count == 1 ? "s" : "") it through rv"))
            }
        }
        let forgotten = Set(plan.servers)
        let remaining = configuration.servers.filter { forgotten.contains($0.name) == false }
        var keys = Set<String>()
        for server in configuration.servers where forgotten.contains(server.name) {
            keys.formUnion(secretNames(server))
        }
        for key in keys.sorted() {
            guard let definition = secrets.secrets.first(where: { $0.name == key }) else { continue }
            if let user = remaining.first(where: { secretNames($0).contains(key) }) {
                plan.kept.append(.init(name: key, reason: "key: \(user.name) still reads it"))
            } else if let why = keepReason(definition) {
                plan.kept.append(.init(name: key, reason: why))
            } else {
                plan.keys.append(key)
            }
        }
        return plan
    }

    /// Whether `entry` launches rv's gateway for `server`, by any path.
    static func launchesGateway(_ entry: MCPHostEntry, for server: String) -> Bool {
        guard case .stdio(_, let args) = entry.transport else { return false }
        return MCPHostEntry.gatewayServerName(args) == server
    }

    /// Why a key a forgotten server read stays, or nil when rv's import
    /// made it and nothing else is tied to it.
    static func keepReason(_ definition: SecretDefinition) -> String? {
        let madeByImport = definition.source == .keychain(service: SecretKeychain.service, account: definition.name)
            && definition.description.map { $0.hasPrefix("MCP ") && $0.contains(" credential imported from ") } == true
        guard madeByImport else { return "key: rv mcp add did not make it, so rv leaves it" }
        if let agents = definition.agents, agents.isEmpty == false {
            return "key: tagged for \(agents.map(MCPDisplayedText.field).joined(separator: ", ")), so rv leaves it"
        }
        guard case .environment = definition.delivery else { return "key: a gateway definition uses it, so rv leaves it" }
        return nil
    }

    /// mcp.json without the servers `plan` forgets.
    public static func forgetting(_ plan: MCPForgetPlan, in configuration: MCPConfiguration) -> MCPConfiguration {
        var updated = configuration
        let forgotten = Set(plan.servers)
        updated.servers.removeAll { forgotten.contains($0.name) }
        return updated
    }
}
