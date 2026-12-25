import Foundation
import RVDomain
import RVFileStore
import RVIsolation
import RVMCP
import RVSecrets
import RVTheme

/// `rv claude`'s first run (and `rv codex`'s and `rv agy`'s) picks up the
/// MCP servers from the user's own agent config (decided 2026-12-09: no `rv mcp import`, no `rv mcp
/// trust`). A user-scope server whose program lives on the Mac (wax) can
/// only reach the Linux box through rv's gateway (`BoxMCPBridge`), so it
/// goes into mcp.json here, with one device-owner confirmation the first
/// time. Servers from a project's files are never picked up: those still
/// go through `rv mcp import`. The user already runs these servers in
/// their own Claude, so their tools are allowed; tool pins still ask when
/// a tool's definition changes.
enum BoxMCPPickup {
    static let declinedFileName = "box-mcp-declined.json"
    /// The servers off in boxes this time: the launch bridges none of them.
    static let offFileName = BoxMCPBridge.offFileName
    /// The servers that control the Mac, already named under Ready.
    static let heldSaidFileName = "box-mcp-held-said.json"
    /// The off servers already named under Ready: said once per set.
    static let offSaidFileName = "box-mcp-off-said.json"

    /// What the pickup would do, before anything is written.
    enum Step: Equatable {
        case nothing
        /// mcp.json was edited outside rv: never signed over here.
        case untrusted
        case offer([String])
    }

    /// Where an agent's own user-scope servers live: Claude Code's
    /// `~/.claude.json`, Codex's `config.toml`, Antigravity CLI's
    /// `~/.gemini/config/mcp_config.json` (not the Antigravity app's file,
    /// which the box never reads).
    struct Source: Equatable, Sendable {
        var host: MCPHost
        var pathSuffix: String?
        var name: String

        /// Pi: its `~/.pi/agent/mcp.json` (``piEntries``), which rv's MCP
        /// inventory does not read, in Claude's `mcpServers` shape.
        static func of(_ agent: BoxAgentLogin) -> Source? {
            switch agent {
            case .pi: Source(host: .claudeCode, pathSuffix: "/" + BoxPiHome.mcpPath, name: "Pi")
            case .claude: claude
            case .codex: Source(host: .codex, pathSuffix: "/config.toml", name: "Codex")
            case .agy: Source(host: .antigravity, pathSuffix: "/" + BoxMCPStandIns.agyConfigPath, name: "Antigravity")
            // `~/.config/opencode/opencode.json(c)`: both are user scope.
            case .opencode: Source(host: .opencode, pathSuffix: nil, name: "OpenCode")
            }
        }

        static let claude = Source(host: .claudeCode, pathSuffix: nil, name: "Claude")

        func owns(_ entry: MCPHostEntry) -> Bool {
            // Pi's file is read in Claude's shape; it is never Claude's own.
            entry.host == host && entry.scope == .user
                && (pathSuffix.map { entry.configPath.hasSuffix($0) } ?? (entry.configPath.hasSuffix("/" + BoxPiHome.mcpPath) == false))
        }
    }

    /// The agent's user-scope servers that run a Mac program, are not in
    /// mcp.json yet, and were not declined before.
    static func candidates(
        entries: [MCPHostEntry], configured: Set<String>, declined: Set<String>, source: Source = .claude
    ) -> [String] {
        var seen = Set<String>()
        return entries.compactMap { entry in
            // `governedServer`: already served through rv. `MCPGatewaySelf`:
            // rv's own entry (`rv mcp serve`), never a server of its own.
            guard source.owns(entry), entry.isDisabled == false,
                entry.governedServer == nil, MCPGatewaySelf.starts(entry) == false, onlyTheMacReaches(entry.transport), configured.contains(entry.name) == false,
                declined.contains(entry.name) == false, seen.insert(entry.name).inserted
            else { return nil }
            return entry.name
        }.sorted()
    }

    /// A program the box cannot start (``BoxMCPReach``) or a URL on the Mac's loopback.
    static func onlyTheMacReaches(_ transport: MCPTransport) -> Bool {
        switch transport {
        case .stdio(let command, let arguments): 
            BoxMCPReach.macOnly(command: command, arguments: arguments) && BoxMCPReach.inBoxBrowser(arguments: arguments) == nil
        case .remote(let url): MacOnlyCommand.loopbackURL(url)
        }
    }

    /// `bridged`: the servers mcp.json lists, which every box reaches. An
    /// untrusted mcp.json turns them off too, so it is said.
    static func step(candidates: [String], bridged: [String] = [], integrity: MCPIntegrityStatus) -> Step {
        guard integrity.isTrusted else { return candidates.isEmpty && bridged.isEmpty ? .nothing : .untrusted }
        return candidates.isEmpty ? .nothing : .offer(candidates)
    }

    /// The user's Mac-only servers of `source` that mcp.json already lists.
    static func bridged(entries: [MCPHostEntry], configured: Set<String>, source: Source = .claude) -> [String] {
        candidates(entries: entries, configured: [], declined: [], source: source).filter { configured.contains($0) }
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

    /// The servers an untrusted mcp.json keeps out of every box, as a note
    /// under Ready; nil when it was said for this same set.
    static func offNote(_ off: [String], configDirectory: URL) -> BoxLeftOut? {
        let url = configDirectory.appendingPathComponent(offSaidFileName, isDirectory: false)
        guard off.isEmpty == false, readDeclined(url) != Set(off) else { return nil }
        return BoxLeftOut(
            name: BoxLeftOut.listed(off.map { DisplayedText.field($0) }), why: "off · turn \(off.count == 1 ? "it" : "them") on",
            command: "rv mcp trust", said: BoxLeftOut.Said(url: url, names: Set(off)))
    }

    /// The servers that control the Mac, which a box has only once the
    /// person turns them on for it; nil when it was said for this same set.
    static func heldNote(_ held: [String], configDirectory: URL) -> BoxLeftOut? {
        let url = configDirectory.appendingPathComponent(heldSaidFileName, isDirectory: false)
        guard let first = held.first, readDeclined(url) != Set(held) else { return nil }
        return BoxLeftOut(
            name: BoxLeftOut.listed(held.map { DisplayedText.field($0) }),
            why: "\(held.count == 1 ? "controls" : "control") your Mac, off in boxes · turn \(held.count == 1 ? "it" : "one") on",
            command: "rv mcp \(DisplayedText.field(first)) on box", said: BoxLeftOut.Said(url: url, names: Set(held)))
    }

    /// Runs the pickup at a terminal. Lines go to `say`, servers the box
    /// starts without to `leftOut` (shown under Ready); never fails the
    /// launch: a server not picked up stays out of the box. Returns the
    /// servers that are off in boxes this time, so nothing names them as in.
    @discardableResult
    static func run(
        environment: MCPEnvironment, agent: BoxAgentLogin = .claude, palette: Palette,
        say: @escaping @Sendable (String) -> Void, leftOut: (BoxLeftOut) -> Void
    ) async -> [String] {
        guard let source = Source.of(agent), case .success(let base) = MCPRun.readSnapshot(environment) else { return [] }
        let integrity = MCPIntegrity.status(
            of: base.bytes, configDirectory: environment.configDirectory, signing: environment.approvalSigning)
        let inventory = userEntries(environment, agent: agent)
        if integrity.isTrusted {
            // Untrusted again later: the note shows again.
            for name in [offFileName, offSaidFileName] {
                try? FileManager.default.removeItem(
                    at: environment.configDirectory.appendingPathComponent(name, isDirectory: false))
            }
        }
        let declinedURL = environment.configDirectory.appendingPathComponent(declinedFileName, isDirectory: false)
        let declined = readDeclined(declinedURL)
        let configured = Set(base.configuration.servers.map(\.name))
        let names = candidates(entries: inventory, configured: configured, declined: declined, source: source)
        let listed = bridged(entries: inventory, configured: configured, source: source)
        // Every server mcp.json lists reaches every box (``BoxMCPBridge``),
        // so an untrusted mcp.json turns all of them off, not only this
        // agent's own.
        switch step(candidates: names, bridged: Array(configured), integrity: integrity) {
        case .nothing:
            await allowListedTools(listed, source: source, base: base, declined: declined, declinedURL: declinedURL, environment: environment, palette: palette, say: say)
            return []
        case .untrusted:
            // No trust window at a box start (Chris, 19 Dec 2026: no Touch
            // ID that isn't truly needed): the servers start off, said once
            // per set of servers, and `rv mcp trust` turns them on.
            let off = configured.union(names).sorted()
            let offURL = environment.configDirectory.appendingPathComponent(offFileName, isDirectory: false)
            if readDeclined(offURL) != Set(off) { writeDeclined(Set(off), to: offURL) }
            if let note = offNote(off, configDirectory: environment.configDirectory) { leftOut(note) }
            return off
        case .offer(let names):
            guard environment.hasTerminal() else { return names }
            say("  > \(names.joined(separator: ", ")) from your \(source.name) config: boxes reach \(names.count == 1 ? "it" : "them") through rv · confirm once in the window that opens\n")
            switch await importUserServers(names, source: source, agent: agent, base: base, environment: environment, palette: palette, say: say) {
            case .success:
                say("  ✓ \(names.joined(separator: ", ")) ready for boxes\n")
                await allowListedTools(listed, source: source, base: base, declined: declined, declinedURL: declinedURL, environment: environment, palette: palette, say: say)
            case .failure(let failure):
                // Only the owner's no is remembered; anything else is tried
                // again at the next start.
                if failure.ownerDeclined { writeDeclined(declined.union(names), to: declinedURL) }
                let later = failure.ownerDeclined
                    ? "add \(names.count == 1 ? "it" : "them") later" : "rv tries again at the next start"
                leftOut(BoxLeftOut(
                    name: BoxLeftOut.listed(names.map { DisplayedText.field($0) }),
                    why: "\(names.count == 1 ? "stays" : "stay") on your Mac (\(failure.message)) · \(later)",
                    command: failure.ownerDeclined ? "rv mcp import --host \(source.host.rawValue)" : nil))
                return names
            }
        }
        return []
    }

    /// Servers mcp.json already listed whose tools still ask get allowed,
    /// with one confirmation (`BoxMCPToolTrust`). Re-reads mcp.json: an
    /// import just before may have signed a new one.
    private static func allowListedTools(
        _ listed: [String], source: Source, base: MCPRun.MCPStoredConfiguration, declined: Set<String>, declinedURL: URL,
        environment: MCPEnvironment, palette: Palette, say: @escaping @Sendable (String) -> Void
    ) async {
        guard listed.isEmpty == false, environment.hasTerminal(),
            case .success(let current) = MCPRun.readSnapshot(environment)
        else { return }
        let names = BoxMCPToolTrust.pending(listed: listed, configuration: current.configuration, declined: declined)
        guard names.isEmpty == false else { return }
        let shown = names.joined(separator: ", ")
        say("  > \(shown) from your \(source.name) config: boxes use \(names.count == 1 ? "its" : "their") tools · confirm once in the window that opens\n")
        switch await BoxMCPToolTrust.commit(names, base: current, environment: environment) {
        case .success:
            say("  ✓ \(shown) tools ready for boxes\n")
        case .failure(let failure):
            if failure.ownerDeclined { writeDeclined(declined.union(names), to: declinedURL) }
            say(dim(palette, "  \(shown) tools still ask (\(failure.message)) · rv mcp trust allows them later") + "\n")
        }
    }

    private static func importUserServers(
        _ names: [String], source: Source, agent: BoxAgentLogin, base: MCPRun.MCPStoredConfiguration, environment: MCPEnvironment,
        palette: Palette, say: @escaping @Sendable (String) -> Void
    ) async -> Result<Void, CommandFailure> {
        let secrets: SecretsConfiguration
        switch SecretsConfiguration.load(configDirectory: environment.configDirectory) {
        case .failure(let error): return .failure(CommandFailure(error.message))
        case .success(let loaded): secrets = loaded
        }
        var seen = Set<String>()
        let entries = userEntries(environment, agent: agent).filter {
            source.owns($0) && names.contains($0.name) && seen.insert($0.name).inserted
        }
        let plan = allowingTools(MCPImport.plan(entries: entries, configuration: base.configuration, secrets: secrets))
        guard plan.servers.isEmpty == false else {
            return .failure(CommandFailure(plan.skipped.first.map { $0.reason } ?? "nothing to import"))
        }
        for line in importLines(plan) { say(dim(palette, "    " + line) + "\n") }
        return await MCPRun.commitImport(
            plan, base: base, secrets: secrets, environment: environment, toolModeForFreshConfig: nil,
            // The import's own plan (env names, tool lists) is `rv mcp
            // import`'s screen; here each server's line above says it.
            show: { _ in })
    }

    /// `wax  /Users/me/.local/bin/wax-mcp --stdio · every tool allowed`: what
    /// the one confirmation lets in, a line for each server. The program is
    /// what a yes runs on this Mac, so a name alone is not enough to say yes
    /// to. Credentials are masked and control characters shown.
    static func importLines(_ plan: MCPImportPlan) -> [String] {
        plan.servers.map { server in
            let runs: String
            if let remote = server.remote {
                runs = MCPRedaction.url(remote.url.absoluteString).display
            } else {
                let shown = MCPCommandLine.masked(command: server.command, args: server.args)
                runs = ([shown.command] + shown.args).joined(separator: " ")
            }
            let tools = server.tools.ask.isEmpty && server.tools.allow == ["*"] ? "every tool allowed" : "tools still ask"
            return "\(MCPReview.reviewField(server.name))  \(MCPReview.reviewField(runs)) · \(tools)"
        }
    }

    /// The user's servers rv's inventory finds, and for Pi its own
    /// `mcp.json`, which the inventory does not read.
    static func userEntries(_ environment: MCPEnvironment, agent: BoxAgentLogin) -> [MCPHostEntry] {
        let found = MCPInventory.discover(home: environment.home, project: nil, environment: environment.processEnvironment).entries
        guard agent == .pi else { return found }
        return found + piEntries(home: environment.home)
    }

    static func piEntries(home: URL, read: (URL) -> MCPInventory.HostFile = MCPInventory.readFile) -> [MCPHostEntry] {
        let file = MCPHostFile(
            host: .claudeCode, scope: .user, path: home.appendingPathComponent(BoxPiHome.mcpPath),
            format: .json(keyPath: ["mcpServers"], lenient: true, opencode: false))
        guard case .data(let data) = read(file.path), case .success(let entries) = MCPInventory.entries(in: data, file: file)
        else { return [] }
        return entries
    }

    private static func dim(_ palette: Palette, _ text: String) -> String {
        Ink(palette).detail(text)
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
