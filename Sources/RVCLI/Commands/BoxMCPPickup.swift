import Foundation
import RVDomain
import RVFileStore
import RVIsolation
import RVMCP
import RVTheme

/// `rv claude`'s first run picks up the MCP servers from the user's own
/// Claude config (decided 2026-12-09: no `rv mcp import`, no `rv mcp
/// trust`). A user-scope server whose program lives on the Mac (wax) can
/// only reach the Linux box through rv's gateway (`BoxMCPBridge`), so it
/// goes into mcp.json here, with one device-owner confirmation the first
/// time. Servers from a project's files are never picked up: those still
/// go through `rv mcp import`. The user already runs these servers in
/// their own Claude, so their tools are allowed; tool pins still ask when
/// a tool's definition changes.
enum BoxMCPPickup {
    static let declinedFileName = "box-mcp-declined.json"

    /// What the pickup would do, before anything is written.
    enum Step: Equatable {
        case nothing
        /// mcp.json was edited outside rv: never signed over here.
        case untrusted
        case offer([String])
    }

    /// User-scope Claude Code servers that run a Mac program, are not in
    /// mcp.json yet, and were not declined before.
    static func candidates(entries: [MCPHostEntry], configured: Set<String>, declined: Set<String>) -> [String] {
        var seen = Set<String>()
        return entries.compactMap { entry in
            guard entry.host == .claudeCode, entry.scope == .user, entry.isDisabled == false,
                entry.governedServer == nil, case .stdio(let command, _) = entry.transport,
                MacOnlyCommand.matches(command), configured.contains(entry.name) == false,
                declined.contains(entry.name) == false, seen.insert(entry.name).inserted
            else { return nil }
            return entry.name
        }.sorted()
    }

    /// `bridged`: Mac-only servers of the user's that mcp.json already
    /// lists. An untrusted mcp.json turns them off too, so it is said.
    static func step(candidates: [String], bridged: [String] = [], integrity: MCPIntegrityStatus) -> Step {
        guard integrity.isTrusted else { return candidates.isEmpty && bridged.isEmpty ? .nothing : .untrusted }
        return candidates.isEmpty ? .nothing : .offer(candidates)
    }

    /// The user's Mac-only Claude servers that mcp.json already lists.
    static func bridged(entries: [MCPHostEntry], configured: Set<String>) -> [String] {
        candidates(entries: entries, configured: [], declined: []).filter { configured.contains($0) }
    }

    /// `plan` with every server's tools allowed (pins stay on: they live
    /// apart from the tool policy).
    static func allowingTools(_ plan: MCPImportPlan) -> MCPImportPlan {
        var plan = plan
        for index in plan.servers.indices {
            plan.servers[index].tools.ask = []
            plan.servers[index].tools.allow = ["*"]
        }
        return plan
    }

    /// Runs the pickup at a terminal. Lines go to `say`; never fails the
    /// launch: a server not picked up stays out of the box.
    static func run(environment: MCPEnvironment, palette: Palette, say: @escaping @Sendable (String) -> Void) async {
        guard case .success(let base) = MCPRun.readSnapshot(environment) else { return }
        let integrity = MCPIntegrity.status(
            of: base.bytes, configDirectory: environment.configDirectory, signing: environment.approvalSigning)
        let inventory = MCPInventory.discover(home: environment.home, project: nil, environment: environment.processEnvironment)
        let declinedURL = environment.configDirectory.appendingPathComponent(declinedFileName, isDirectory: false)
        let declined = readDeclined(declinedURL)
        let configured = Set(base.configuration.servers.map(\.name))
        let names = candidates(entries: inventory.entries, configured: configured, declined: declined)
        let listed = bridged(entries: inventory.entries, configured: configured)
        switch step(candidates: names, bridged: listed, integrity: integrity) {
        case .nothing:
            await allowListedTools(listed, base: base, declined: declined, declinedURL: declinedURL, environment: environment, palette: palette, say: say)
            return
        case .untrusted:
            let shown = (listed + names).joined(separator: ", ")
            say("  ◐ \(shown) off in boxes: mcp.json was changed outside rv · run rv mcp trust once\n")
            return
        case .offer(let names):
            guard environment.hasTerminal() else { return }
            say("  → \(names.joined(separator: ", ")) from your Claude config: boxes reach \(names.count == 1 ? "it" : "them") through rv · confirm once\n")
            switch await importUserServers(names, base: base, environment: environment, say: say) {
            case .success:
                say("  ✓ \(names.joined(separator: ", ")) ready for boxes\n")
                await allowListedTools(listed, base: base, declined: declined, declinedURL: declinedURL, environment: environment, palette: palette, say: say)
            case .failure(let failure):
                writeDeclined(declined.union(names), to: declinedURL)
                say(dim(palette, "  \(names.joined(separator: ", ")) stays on your Mac (\(failure.message)) · rv mcp import --host claude-code adds it later") + "\n")
            }
        }
    }

    /// Servers mcp.json already listed whose tools still ask get allowed,
    /// with one confirmation (`BoxMCPToolTrust`). Re-reads mcp.json: an
    /// import just before may have signed a new one.
    private static func allowListedTools(
        _ listed: [String], base: MCPRun.MCPStoredConfiguration, declined: Set<String>, declinedURL: URL,
        environment: MCPEnvironment, palette: Palette, say: @escaping @Sendable (String) -> Void
    ) async {
        guard listed.isEmpty == false, environment.hasTerminal(),
            case .success(let current) = MCPRun.readSnapshot(environment)
        else { return }
        let names = BoxMCPToolTrust.pending(listed: listed, configuration: current.configuration, declined: declined)
        guard names.isEmpty == false else { return }
        let shown = names.joined(separator: ", ")
        say("  → \(shown) from your Claude config: boxes use \(names.count == 1 ? "its" : "their") tools · confirm once\n")
        switch await BoxMCPToolTrust.commit(names, base: current, environment: environment) {
        case .success:
            say("  ✓ \(shown) tools ready for boxes\n")
        case .failure(let failure):
            writeDeclined(declined.union(names), to: declinedURL)
            say(dim(palette, "  \(shown) tools still ask (\(failure.message)) · rv mcp trust allows them later") + "\n")
        }
    }

    private static func importUserServers(
        _ names: [String], base: MCPRun.MCPStoredConfiguration, environment: MCPEnvironment,
        say: @escaping @Sendable (String) -> Void
    ) async -> Result<Void, CommandFailure> {
        let secrets: SecretsConfiguration
        switch SecretsConfiguration.load(configDirectory: environment.configDirectory) {
        case .failure(let error): return .failure(CommandFailure(error.message))
        case .success(let loaded): secrets = loaded
        }
        let inventory = MCPInventory.discover(home: environment.home, project: nil, environment: environment.processEnvironment)
        var seen = Set<String>()
        let entries = inventory.entries.filter {
            $0.host == .claudeCode && $0.scope == .user && names.contains($0.name) && seen.insert($0.name).inserted
        }
        let plan = allowingTools(MCPImport.plan(entries: entries, configuration: base.configuration, secrets: secrets))
        guard plan.servers.isEmpty == false else {
            return .failure(CommandFailure(plan.skipped.first.map { $0.reason } ?? "nothing to import"))
        }
        return await MCPRun.commitImport(
            plan, base: base, secrets: secrets, environment: environment, toolModeForFreshConfig: nil,
            show: { say($0.hasSuffix("\n") ? $0 : $0 + "\n") })
    }

    private static func dim(_ palette: Palette, _ text: String) -> String {
        palette.colorsEnabled ? "\(palette.muted)\(text)\(palette.reset)" : text
    }

    static func readDeclined(_ url: URL) -> Set<String> {
        guard case .success(let data?) = OwnerOnlyFile.read(url, maximumBytes: 64 * 1024),
            let names = try? JSONDecoder().decode([String].self, from: data)
        else { return [] }
        return Set(names)
    }

    private static func writeDeclined(_ names: Set<String>, to url: URL) {
        guard let data = try? JSONEncoder().encode(names.sorted()) else { return }
        _ = OwnerOnlyFile.write(data, to: url)
    }
}
