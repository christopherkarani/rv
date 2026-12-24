import Foundation
import RVIsolation
import RVPolicy
import RVSecrets

/// What `rv mcp list` and `check` report: every MCP server entry in the
/// hosts' configuration files, judged against mcp.json, and the problems
/// serve would refuse. Built by `init(inventory:…)` from values already
/// read, so it is a pure function of them; `MCPReview` renders it.
public struct MCPInventoryReport: Encodable, Equatable, Sendable {
    public struct Row: Encodable, Equatable, Sendable {
        public var host: String
        public var scope: String
        public var configPath: String
        public var name: String
        public var status: String
        public var command: String
        public var environmentNames: [String]
        public var headerNames: [String]
        public var plaintextCredentials: [String]
        public var governedServer: String?
        /// For `off` rows: why serve will not start it ("not governed: …").
        public var offReason: String?
        /// For `off` rows: the command that fixes it.
        public var next: String?

        public init(
            host: String, scope: String, configPath: String, name: String, status: String, command: String,
            environmentNames: [String], headerNames: [String], plaintextCredentials: [String],
            governedServer: String?, offReason: String? = nil, next: String? = nil
        ) {
            self.host = host
            self.scope = scope
            self.configPath = configPath
            self.name = name
            self.status = status
            self.command = command
            self.environmentNames = environmentNames
            self.headerNames = headerNames
            self.plaintextCredentials = plaintextCredentials
            self.governedServer = governedServer
            self.offReason = offReason
            self.next = next
        }
    }

    public struct Problem: Encodable, Equatable, Sendable {
        public var path: String
        public var message: String

        public init(path: String, message: String) {
            self.path = path
            self.message = message
        }
    }

    public var servers: Int
    public var direct: Int
    public var blocked: Int
    /// `none`, `trusted`, or `untrusted` (mcp.json changed outside rv).
    public var integrity: String
    public var integrityProblem: String?
    public var rows: [Row]
    public var problems: [Problem]
    /// Servers whose `sandbox.hosts` serve in audit mode.
    public var sandboxAudit: [String] = []
    /// Servers that ask for audit mode but enforce (organization policy
    /// or an untrusted mcp.json).
    public var sandboxAuditIgnored: [String] = []

    public init(
        servers: Int, direct: Int, blocked: Int, integrity: String, integrityProblem: String?, rows: [Row],
        problems: [Problem], sandboxAudit: [String] = [], sandboxAuditIgnored: [String] = []
    ) {
        self.servers = servers
        self.direct = direct
        self.blocked = blocked
        self.integrity = integrity
        self.integrityProblem = integrityProblem
        self.rows = rows
        self.problems = problems
        self.sandboxAudit = sandboxAudit
        self.sandboxAuditIgnored = sandboxAuditIgnored
    }

    public var failing: [Row] {
        rows.filter { MCPEntryStatus(rawValue: $0.status)?.isAcceptable == false }
    }

    public var passes: Bool { failing.isEmpty && problems.isEmpty && integrityProblem == nil }
}

extension MCPInventoryReport {
    /// The report for an inventory already discovered, judged against
    /// `configuration` and the integrity of the same bytes. `secrets` nil:
    /// secrets.json is unreadable, which turns a governed server that needs
    /// it off. `rvExecutable` is the rv a governed entry must launch.
    public init(
        inventory: MCPInventory, configuration: MCPConfiguration, integrity: MCPIntegrityStatus,
        secrets: SecretsConfiguration?, rvExecutable: String, configDirectory: URL
    ) {
        let rows = MCPInventoryRow.rows(inventory, configuration: configuration, rvExecutable: rvExecutable).map { row in
            let off = row.status == .governed
                ? Self.offRefusal(row.entry, configuration: configuration, integrity: integrity, secrets: secrets)
                : nil
            return Row(
                host: row.entry.host.rawValue,
                scope: row.entry.scope.label,
                configPath: row.entry.configPath,
                name: row.entry.name,
                status: off == nil ? row.status.rawValue : MCPEntryStatus.off.rawValue,
                command: row.display,
                environmentNames: row.environmentNames,
                headerNames: row.headerNames,
                plaintextCredentials: row.plaintextCredentials,
                governedServer: row.entry.governedServer,
                offReason: off.map { "off · " + $0.reason },
                next: off?.next)
        }
        var problems = inventory.problems.map { Problem(path: $0.path, message: $0.message) }
        problems += Self.sandboxProblems(configuration, configDirectory: configDirectory)
        problems += Self.argumentSecretProblems(configuration, configDirectory: configDirectory)
        let auditing = configuration.servers.filter { $0.sandbox?.enforcement == .audit }
        self.init(
            servers: configuration.servers.count,
            direct: configuration.direct.count,
            blocked: configuration.blocked.count,
            integrity: integrity.label,
            integrityProblem: integrity.problem,
            rows: rows,
            problems: problems,
            sandboxAudit: auditing.filter {
                configuration.sandboxEnforcement(for: $0, integrity: integrity) == .audit
            }.map(\.name),
            sandboxAuditIgnored: auditing.filter {
                configuration.sandboxEnforcement(for: $0, integrity: integrity) == .enforce
            }.map(\.name))
    }

    /// Why serve would refuse the server a governed host entry launches;
    /// nil when it would start it. `secrets` nil: secrets.json is unreadable.
    public static func offRefusal(
        _ entry: MCPHostEntry, configuration: MCPConfiguration, integrity: MCPIntegrityStatus,
        secrets: SecretsConfiguration?
    ) -> MCPServeRefusal? {
        guard let server = entry.governedServer else { return nil }
        return MCPServeRefusal.cause(
            serving: server, configuration: configuration, integrity: integrity, secrets: secrets
        ).map { MCPServeRefusal(servers: [server], cause: $0, log: "") }
    }

    /// Governed local servers `rv mcp serve` will refuse. Where the cage
    /// is enforced every local server needs an explicit sandbox, and a
    /// sandbox reaches the network only through `sandbox.hosts`.
    /// Elsewhere there is no cage yet: bare servers are named as uncaged,
    /// sandboxed ones (every one under the organization's
    /// `requireSandbox`) are refused. Blocked servers are refused either way.
    public static func sandboxProblems(
        _ configuration: MCPConfiguration, configDirectory: URL, requireSandbox: Bool = MCPSandbox.enforced
    ) -> [Problem] {
        let path = MCPConfiguration.fileURL(configDirectory: configDirectory).path
        return configuration.servers.compactMap { server -> Problem? in
            guard server.remote == nil, configuration.isBlocked(server.name) == false else { return nil }
            if requireSandbox {
                if server.sandbox == nil {
                    return Problem(
                        path: path,
                        message: "\(server.name) has no sandbox; add \"sandbox\" to its mcp.json entry")
                }
                if server.sandbox?.network == true {
                    return Problem(
                        path: path,
                        message: "\(server.name) has sandbox network on; list the hosts it needs in sandbox.hosts")
                }
                return nil
            }
            let message = configuration.managed?.mcp.requireSandbox == true
                ? MCPPlatformSupport.organizationSandboxUnenforced(server: server.name)
                : server.sandbox == nil
                    ? MCPPlatformSupport.runsUncaged(server: server.name)
                    : MCPPlatformSupport.sandboxUnenforced(server: server.name)
            return Problem(path: path, message: message)
        }
    }

    /// Local servers that name a secret in their args: serve never starts
    /// them, because a process's arguments are readable by every user.
    public static func argumentSecretProblems(_ configuration: MCPConfiguration, configDirectory: URL) -> [Problem] {
        let path = MCPConfiguration.fileURL(configDirectory: configDirectory).path
        return configuration.servers.compactMap { server in
            MCPLaunchPlanner.argumentSecret(server).map {
                Problem(path: path, message: "\(server.name): " + MCPLaunchPlanner.argumentSecretMessage($0))
            }
        }
    }
}

/// One MCP tool call waiting for the owner's approval, as `rv mcp pending` lists it.
public struct MCPPendingRow: Encodable, Equatable, Sendable {
    public var id: String
    public var server: String
    public var tool: String
    public var argumentKeys: [String]
    /// False when the stored names are not the names inside the key MAC.
    public var argumentKeysBound: Bool
    public var requestedAt: Date

    public init(
        id: String, server: String, tool: String, argumentKeys: [String], argumentKeysBound: Bool, requestedAt: Date
    ) {
        self.id = id
        self.server = server
        self.tool = tool
        self.argumentKeys = argumentKeys
        self.argumentKeysBound = argumentKeysBound
        self.requestedAt = requestedAt
    }

    /// The store's pending requests. Argument names the key MAC does not
    /// bind are dropped and the row says so.
    public static func rows(_ store: MCPApprovalStore) -> [MCPPendingRow] {
        store.pending().map { request in
            let bound = store.argumentKeysAreBound(request)
            return MCPPendingRow(
                id: request.id, server: request.server, tool: request.tool,
                argumentKeys: bound ? request.argumentKeys : [], argumentKeysBound: bound,
                requestedAt: request.requestedAt)
        }
    }
}
