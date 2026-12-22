import Foundation
import RVDomain
import RVIsolation
import RVMCP
import RVPolicy
import RVSecrets
import RVTheme

/// What a fresh install found on the Mac that rv could do more with (bold
/// pass B3): no question during install, just a line each with the
/// command that does it. `curl | sh` has no keyboard of its own, and an
/// agent can't answer.
struct SetupFound: Equatable, Sendable {
    /// Keys agents can read that rv does not keep yet (`rv setup keys`).
    var keys = 0
    /// MCP servers agents run outside rv's gateway (`rv mcp add`).
    var mcpServers = 0

    static let none = SetupFound()

    /// `Found   3 keys your agents can read          rv setup keys`.
    func lines(ink: Ink, returning: Bool = false) -> [String] {
        var rows: [(String, String)] = []
        if keys > 0 { rows.append((keys == 1 ? "1 key your agents can read" : "\(keys) keys your agents can read", "rv setup keys")) }
        if mcpServers > 0 {
            let servers = mcpServers == 1 ? "1 MCP server" : "\(mcpServers) MCP servers"
            rows.append((servers + (returning ? " went back to their apps" : " running outside rv"), "rv mcp add"))
        }
        let width = max(36, (rows.map(\.0.count).max() ?? 0) + 2)
        return rows.enumerated().map { index, row in
            let label = index == 0 ? ink.detail("Found".padding(toLength: 8, withPad: " ", startingAt: 0))
                : String(repeating: " ", count: 8)
            return label + row.0.padding(toLength: width, withPad: " ", startingAt: 0) + ink.command(row.1)
        }
    }

    /// Reads both counts; any read that fails counts 0 (a line left out,
    /// never a guess).
    static func live(home: HomeDirectory, environment: [String: String]) -> SetupFound {
        var found = SetupFound()
        let secrets = SecretsEnvironment.live(home: home)
        if let kept = SetupKeysRun.keptNames(secrets, explicit: false) {
            let loaded = KeyScanSources.load(home: home, environment: environment)
            found.keys = KeyPlan.make(KeyScan.find(loaded.input, names: KnownSecretDefaults.names), kept: kept).offers.count
        }
        let mcp = MCPEnvironment.live(home: home)
        if case .success(let base) = MCPRun.readSnapshot(mcp),
           case .success(let configured) = SecretsConfiguration.load(configDirectory: mcp.configDirectory) {
            let inventory = MCPInventory.discover(home: mcp.home, project: nil, environment: mcp.processEnvironment)
            found.mcpServers = MCPAdoption.survey(
                entries: inventory.entries, configuration: base.configuration, secrets: configured,
                rvExecutable: MCPExecutable.currentPath()).adopting
        }
        return found
    }
}
