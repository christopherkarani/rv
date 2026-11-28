import Foundation
import RVIsolation

/// Every rewrite `rv mcp add` makes, decided before anything is written:
/// what the person sees and confirms, and the exact bytes rv will write.
public struct MCPRoutePreview: Sendable, Equatable {
    public var changes: [MCPRouteChange] = []
    /// Codex keeps servers in TOML, which rv does not rewrite: the command
    /// the person runs instead, one per server.
    public var manualSteps: [String] = []
    /// Files rv writes back in its own two-space layout (their bytes were
    /// laid out another way), so a `diff` of the backup shows more lines.
    public var relaid: [String] = []
    /// Host files rv will not rewrite, by path, and why. Their entries are
    /// left as they are; the other files still are planned.
    public var unwritable: [String: String] = [:]
    /// The writes the person confirms, planned once.
    var plan = MCPSetupPlan(prior: [], writes: [], report: MCPSetupResult())
    /// What each file rv writes held when it was planned.
    var planned: [String: MCPFileState] = [:]

    public var paths: [String] {
        var seen = Set<String>()
        return changes.map(\.path).filter { seen.insert($0).inserted }
    }

    /// The first file rv would rewrite that no longer holds the bytes the
    /// plan was made from, or nil when every one still does.
    public func changedPath(read: (URL) -> MCPInventory.HostFile = MCPInventory.readFile) -> String? {
        planned.keys.sorted().first { path in
            let url = URL(fileURLWithPath: path)
            return MCPFileState(contents: read(url), isSymbolicLink: MCPHostSetup.isSymbolicLink(url)) != planned[path]
        }
    }
}

/// The survey and the rewrites it makes, planned together.
public struct MCPAdoptionPlan: Sendable {
    public var survey: MCPAdoptionSurvey
    public var preview: MCPRoutePreview
}

extension MCPAdoption {
    /// The survey of `entries` and the host rewrites it makes once its
    /// imports are in mcp.json. A host file rv will not rewrite (comments
    /// it would lose, bytes it cannot parse, a symbolic link) leaves its
    /// own entries, with the reason, and the rest are still planned.
    /// Reads `files` through `read`; writes nothing.
    public static func plan(
        entries: [MCPHostEntry],
        configuration: MCPConfiguration,
        secrets: SecretsConfiguration,
        rvExecutable: String,
        hosts: Set<MCPHost>? = nil,
        servers: Set<String>? = nil,
        files: [MCPHostFile],
        rvPath: String,
        read: (URL) -> MCPInventory.HostFile = MCPInventory.readFile
    ) -> Result<MCPAdoptionPlan, MCPSetupError> {
        var unwritable: [String: String] = [:]
        // Each pass leaves the entries of files the last one could not
        // rewrite; a pass that finds no new such file is the plan.
        for _ in 0...files.count {
            let surveyed = survey(
                entries: entries, configuration: configuration, secrets: secrets, rvExecutable: rvExecutable,
                hosts: hosts, servers: servers, unwritable: unwritable)
            switch routePreview(surveyed, files: files, configuration: configuration, rvPath: rvPath, excluding: unwritable, read: read) {
            case .failure(let error): return .failure(error)
            case .success(let preview):
                if preview.unwritable.keys.allSatisfy({ unwritable[$0] != nil }) {
                    return .success(MCPAdoptionPlan(survey: surveyed, preview: preview))
                }
                unwritable.merge(preview.unwritable) { first, _ in first }
            }
        }
        return .failure(.unreadable(files.first?.path.path ?? ""))
    }

    /// The host rewrites `survey` makes once its imports are in mcp.json.
    /// The same planner `rv mcp setup` writes with, run on the bytes `read`
    /// returns; nothing is written. Files in `excluding` are not planned.
    static func routePreview(
        _ survey: MCPAdoptionSurvey,
        files: [MCPHostFile],
        configuration: MCPConfiguration,
        rvPath: String,
        excluding: [String: String] = [:],
        read: (URL) -> MCPInventory.HostFile = MCPInventory.readFile
    ) -> Result<MCPRoutePreview, MCPSetupError> {
        var after = configuration
        after.servers += survey.imports.servers
        var preview = MCPRoutePreview(unwritable: excluding)
        for host in MCPHost.allCases {
            guard let names = survey.routes[host], names.isEmpty == false else { continue }
            var snapshots = files.filter { $0.host == host && excluding[$0.path.path] == nil }.map { file in
                MCPHostSnapshot(
                    file: file,
                    state: MCPFileState(contents: read(file.path), isSymbolicLink: MCPHostSetup.isSymbolicLink(file.path)))
            }
            var planned: MCPSetupPlan?
            while planned == nil {
                switch MCPHostSetup.plan(snapshots: snapshots, manifest: [], configuration: after, servers: names, rvPath: rvPath) {
                case .success(let plan): planned = plan
                case .failure(let error):
                    guard let (path, reason) = fileReason(error), snapshots.contains(where: { $0.file.path.path == path }) else {
                        return .failure(error)
                    }
                    preview.unwritable[path] = reason
                    snapshots.removeAll { $0.file.path.path == path }
                }
            }
            guard let plan = planned else { continue }
            preview.manualSteps += plan.report.manualSteps
            preview.plan.writes += plan.writes
            preview.plan.report.changed += plan.report.changed
            preview.plan.report.skipped += plan.report.skipped
            preview.plan.report.manualSteps += plan.report.manualSteps
            for write in plan.writes {
                preview.planned[write.path.path] = snapshots.first { $0.file.path == write.path }?.state
                for record in write.records {
                    preview.changes.append(MCPRouteChange(
                        host: host, path: write.path.path, name: record.name,
                        before: shownEntry(record.name, record.original), after: rvEntry(record.name, record.written)))
                }
                if isRelaid(write.path, read: read) { preview.relaid.append(write.path.path) }
            }
        }
        return .success(preview)
    }

    /// The path a setup error is about, and the one line its entries get,
    /// when the error is about one file rv can leave alone.
    static func fileReason(_ error: MCPSetupError) -> (String, String)? {
        switch error {
        case .unreadable(let path): (path, "rv could not read its config file, so left it alone")
        case .hasComments(let path): (path, "its config has comments or trailing commas rv would lose; point it at rv by hand")
        case .symbolicLink(let path): (path, "its config is a symbolic link rv will not replace; edit the target by hand")
        case .writeFailed, .manifest, .changed, .partial: nil
        }
    }

    /// Whether rv's rewrite of the file at `url` lays it out anew.
    public static func isRelaid(_ url: URL, read: (URL) -> MCPInventory.HostFile = MCPInventory.readFile) -> Bool {
        guard case .data(let bytes) = read(url), let parsed = try? JSONValue.parse(bytes, maximumDepth: 128) else {
            return false
        }
        return Data(parsed.prettyText.utf8) != bytes
    }

    /// Writes exactly what `preview` planned, after checking each file
    /// still holds the bytes it was planned from: a backup of each file
    /// first, then the manifest `rv mcp remove` undoes from.
    public static func route(
        _ preview: MCPRoutePreview, configDirectory: URL,
        read: (URL) -> MCPInventory.HostFile = MCPInventory.readFile
    ) -> Result<MCPSetupResult, MCPSetupError> {
        if let path = preview.changedPath(read: read) { return .failure(.changed(path)) }
        var plan = preview.plan
        plan.prior = MCPHostSetup.loadManifest(configDirectory)
        return MCPHostSetup.apply(
            plan, write: MCPHostSetup.diskWriter(configDirectory),
            saveManifest: { MCPHostSetup.saveManifest($0, configDirectory) })
    }

    /// The command a Codex server needs the person to run.
    public static func codexStep(name: String, rvPath: String) -> String {
        MCPHostSetup.codexStep(name: name, rvPath: rvPath)
    }
}
