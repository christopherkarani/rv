#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif
import ArgumentParser
import Foundation
import RVDomain
import RVFileStore
import RVHistory
import RVIsolation
import RVMCP
import RVPolicy
import RVSecrets
import Synchronization

/// `rv mcp import`, `onboard` and `setup`: bring host servers under rv.
extension MCPRun {
    static func importServers(
        host: MCPHost, names: [String], project: URL?, dryRun: Bool, environment: MCPEnvironment,
        toolModeForFreshConfig: MCPToolMode? = nil,
        show: @escaping @Sendable (String) -> Void = { _ in }
    ) async -> Result<String, CommandFailure> {
        let base: MCPStoredConfiguration
        switch readSnapshot(environment) {
        case .failure(let failure): return .failure(failure)
        case .success(let loaded): base = loaded
        }
        let configuration = base.configuration
        let secrets: SecretsConfiguration
        switch SecretsConfiguration.load(configDirectory: environment.configDirectory) {
        case .failure(let error): return .failure(CommandFailure(error.message))
        case .success(let loaded): secrets = loaded
        }
        let inventory = MCPInventory.discover(home: environment.home, project: project, environment: environment.processEnvironment)
        var seen = Set<String>()
        let entries = inventory.entries.filter { entry in
            entry.host == host && (names.isEmpty || names.contains(entry.name)) && seen.insert(entry.name).inserted
        }
        // A file rv can't read may hold servers it can't name: that is never
        // "nothing to import". Servers asked for by name and found still go.
        let paths = MCPHostFile.all(home: environment.home, project: project, environment: environment.processEnvironment)
            .filter { $0.host == host }.map(\.path.path)
        let unread = inventory.problems.filter { paths.contains($0.path) }
        if unread.isEmpty == false, names.isEmpty || names.contains(where: { name in entries.contains { $0.name == name } == false }) {
            let shown = unread.map {
                MCPReview.reviewField(MCPReview.abbreviate($0.path, home: environment.home)) + ": " + MCPReview.reviewField($0.message)
            }
            return .failure(CommandFailure(shown.joined(separator: "\n") + "\nnothing imported; fix the file, then run it again"))
        }
        let missing = names.filter { name in entries.contains { $0.name == name } == false }
        guard missing.isEmpty else {
            let shown = missing.map(MCPReview.reviewField).joined(separator: ", ")
            return .failure(CommandFailure("\(host.rawValue) has no MCP server named \(shown)"))
        }
        let plan = MCPImport.plan(entries: entries, configuration: configuration, secrets: secrets)
        var lines: [String] = []
        for server in plan.servers {
            var detail = "import \(MCPReview.reviewField(server.name)): \(MCPReview.reviewField(server.command))"
            var names = Set(server.secrets.values).union(server.args.flatMap { MCPSecretReference.names(in: $0) ?? [] })
            if let remote = server.remote {
                detail = "import \(MCPReview.reviewField(server.name)): "
                    + "\(MCPReview.reviewField(MCPRedaction.url(remote.url.absoluteString).display)) (\(remote.transport.rawValue))"
                names.formUnion(remote.secretNames)
            }
            if names.isEmpty == false {
                detail += " (credentials → rv secrets " + names.sorted().map(MCPReview.reviewField).joined(separator: ", ") + ")"
            }
            if server.remote == nil, let sandbox = server.sandbox {
                detail += " · " + MCPImport.sealedNote(sandbox)
            }
            lines.append(detail)
        }
        lines += plan.skipped.map { "skip \(MCPReview.reviewField($0.name)): \(MCPReview.reviewField($0.reason))" }
        lines += plan.notes.map { "note \(MCPReview.reviewField($0))" }
        guard plan.servers.isEmpty == false else {
            return .success((lines + ["nothing to import"]).joined(separator: "\n") + "\n")
        }
        if dryRun { return .success((lines + ["dry run: nothing written"]).joined(separator: "\n") + "\n") }
        if case .failure(let failure) = await commitImport(
            plan, base: base, secrets: secrets, environment: environment,
            toolModeForFreshConfig: toolModeForFreshConfig, show: show)
        {
            return .failure(failure)
        }
        lines.append("wrote mcp.json\(plan.secrets.isEmpty ? "" : " and secrets.json (values in \(SecretKeychain.storeName), service \(SecretKeychain.service))")")
        if toolModeForFreshConfig != nil, configuration.servers.isEmpty {
            lines.append("tool mode search: clients see only rv_search_tools and rv_call_tool")
        }
        if plan.servers.contains(where: { $0.remote == nil }) {
            lines.append("local servers are sealed: each reaches only the sites in its sandbox.hosts; add any it needs to mcp.json, then `rv mcp trust`")
        }
        lines.append("every tool asks for approval until you allow it (mcp.json \"tools\" or `rv mcp approve <id> --always`)")
        lines.append("next: `rv mcp setup --host \(host.rawValue)` routes the host through rv")
        return .success(lines.joined(separator: "\n") + "\n")
    }

    /// One-command onboarding: import the host's servers, then route the host
    /// through `rv mcp serve`. The import asks for presence once; setup asks
    /// nothing, so the whole flow needs a single confirmation.
    static func onboard(
        host: MCPHost, names: [String], project: URL?, dryRun: Bool,
        rvPath: String, environment: MCPEnvironment,
        show: @escaping @Sendable (String) -> Void = { _ in }
    ) async -> Result<String, CommandFailure> {
        if dryRun == false, environment.hasTerminal() == false {
            return .failure(needsTerminal("onboard --host \(host.rawValue)", "nothing was imported"))
        }
        let imported: String
        switch await importServers(
            host: host, names: names, project: project, dryRun: dryRun,
            environment: environment, toolModeForFreshConfig: .search, show: show)
        {
        case .failure(let failure): return .failure(failure)
        case .success(let text): imported = text
        }
        if dryRun {
            return .success(imported + "dry run: setup not run\n")
        }
        switch setup(
            host: host, names: names, project: project, undo: false, rvPath: rvPath,
            environment: environment)
        {
        case .failure(let failure):
            return .failure(CommandFailure(imported + "setup failed: \(failure.message)"))
        case .success(let routed):
            return .success(imported + routed)
        }
    }

    static func setup(
        host: MCPHost, names: [String], project: URL?, undo: Bool, rvPath: String, environment: MCPEnvironment
    ) -> Result<String, CommandFailure> {
        let filter = names.isEmpty ? nil : Set(names)
        let outcome: Result<MCPSetupResult, MCPSetupError>
        if undo {
            outcome = MCPHostSetup.undo(host: host, servers: filter, configDirectory: environment.configDirectory)
        } else {
            let configuration: MCPConfiguration
            switch self.configuration(environment) {
            case .failure(let failure): return .failure(failure)
            case .success(let loaded): configuration = loaded
            }
            let files = MCPHostFile.all(home: environment.home, project: project, environment: environment.processEnvironment)
                .filter { $0.host == host }
            outcome = MCPHostSetup.setup(
                files: files, configuration: configuration, servers: filter, rvPath: rvPath,
                configDirectory: environment.configDirectory)
        }
        switch outcome {
        case .failure(.partial(let applied, let cause)):
            var lines = applied.changed.map { (undo ? "restored " : "routed through rv: ") + $0 }
            lines += applied.backups.map { "previous version kept at " + MCPDisplayedText.field($0) }
            lines.append(cause.message)
            return .failure(CommandFailure(lines.joined(separator: "\n")))
        case .failure(let error):
            return .failure(CommandFailure(error.message))
        case .success(let result):
            var lines = result.changed.map { (undo ? "restored " : "routed through rv: ") + $0 }
            lines += result.skipped.map { "skipped " + $0 }
            lines += result.backups.map { "previous version kept at " + MCPDisplayedText.field($0) }
            if result.manualSteps.isEmpty == false {
                lines.append("\(host.rawValue) keeps MCP servers in TOML; run:")
                lines += result.manualSteps.map { "  " + $0 }
            }
            if lines.isEmpty { lines.append(undo ? "nothing to undo for \(host.rawValue)" : "nothing to change for \(host.rawValue)") }
            if undo == false, result.changed.isEmpty == false {
                lines.append("restart \(host.rawValue) to pick this up; `rv mcp setup --host \(host.rawValue) --undo` reverts it")
            }
            return .success(lines.joined(separator: "\n") + "\n")
        }
    }

    /// The path hosts should launch: argv[0] made absolute (symlinks kept, so upgrades keep working).
    static func rvExecutablePath(arguments: [String] = CommandLine.arguments, environment: [String: String]) -> String {
        let invoked = arguments.first ?? "rv"
        if invoked.contains("/") {
            return URL(fileURLWithPath: invoked).standardizedFileURL.path
        }
        for directory in (environment["PATH"] ?? "").split(separator: ":") {
            let candidate = URL(fileURLWithPath: String(directory)).appendingPathComponent(invoked).path
            if FileManager.default.isExecutableFile(atPath: candidate) { return candidate }
        }
        return invoked
    }

    static func projectURL(_ raw: String?) -> URL {
        URL(fileURLWithPath: raw ?? FileManager.default.currentDirectoryPath, isDirectory: true).standardizedFileURL
    }
}
