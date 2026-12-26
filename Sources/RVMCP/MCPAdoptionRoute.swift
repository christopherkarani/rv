import Foundation
import RVIsolation
import RVSecrets

/// Every rewrite `rv mcp add` makes, decided before anything is written:
/// what the person sees and confirms, and the exact bytes rv will write.
public struct MCPRoutePreview: Sendable, Equatable {
    public var changes: [MCPRouteChange] = []
    /// Codex servers rv could not rewrite in config.toml (not their own
    /// table): the command the person runs instead, one per server.
    public var manualSteps: [String] = []
    /// Files rv writes back in its own two-space layout (their bytes were
    /// laid out another way), so a `diff` of the backup shows more lines.
    public var relaid: [String] = []
    /// Host files rv will not rewrite, by path, and why. Their entries are
    /// left as they are; the other files still are planned.
    public var unwritable: [String: String] = [:]
    /// Apps that get rv's one entry, serving every server, in this run.
    public var joining: [MCPHost] = []
    /// Apps whose config already has rv's one entry.
    public var serving: [MCPHost] = []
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

extension MCPRoutePreview {
    /// The preview of `rv mcp fix`: `rv mcp remove` then gives an app back
    /// what the entry ran before it broke, never the broken entry.
    public func givingBack(_ found: [MCPRepair.Found]) -> MCPRoutePreview {
        var preview = self
        let originals = Dictionary(
            found.map { ($0.entry.configPath + "\0" + $0.entry.name, $0.original) }, uniquingKeysWith: { first, _ in first })
        for write in preview.plan.writes.indices {
            preview.plan.writes[write].records = preview.plan.writes[write].records.compactMap { record in
                guard let original = originals[record.configPath + "\0" + record.name] else { return record }
                // A Codex table's own text is not known: nothing to give back.
                guard let original, record.keyPath != MCPCodexRewrite.recordKeyPath else { return nil }
                var record = record
                record.original = original
                return record
            }
        }
        return preview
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
        choices: MCPAdoptionChoices = MCPAdoptionChoices(),
        oneEntry: Bool = false,
        read: (URL) -> MCPInventory.HostFile = MCPInventory.readFile
    ) -> Result<MCPAdoptionPlan, MCPSetupError> {
        var unwritable: [String: String] = [:]
        var links: [String: String] = [:]
        // Each pass leaves the entries of files the last one could not
        // rewrite; a pass that finds no new such file is the plan.
        for _ in 0...files.count {
            let surveyed = survey(
                entries: entries, configuration: configuration, secrets: secrets, rvExecutable: rvExecutable,
                hosts: hosts, servers: servers, unwritable: unwritable, links: links, choices: choices, oneEntry: oneEntry)
            switch routePreview(
                surveyed, files: files, configuration: configuration, rvPath: rvPath, excluding: unwritable,
                followLinks: choices.followLinks, retired: choices.retired, oneEntry: oneEntry ? (hosts ?? Set(MCPHost.allCases)) : nil, read: read)
            {
            case .failure(let error): return .failure(error)
            case .success(let preview):
                if preview.unwritable.keys.allSatisfy({ unwritable[$0] != nil }) {
                    return .success(MCPAdoptionPlan(survey: surveyed, preview: preview))
                }
                unwritable.merge(preview.unwritable) { first, _ in first }
                for path in preview.unwritable.keys where MCPHostSetup.isSymbolicLink(URL(fileURLWithPath: path)) {
                    links[path] = linkTarget(path)
                }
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
        followLinks: Set<String> = [],
        retired: Set<String> = [],
        oneEntry: Set<MCPHost>? = nil,
        read: (URL) -> MCPInventory.HostFile = MCPInventory.readFile
    ) -> Result<MCPRoutePreview, MCPSetupError> {
        var after = configuration
        after.servers += survey.imports.servers
        var preview = MCPRoutePreview(unwritable: excluding)
        for host in MCPHost.allCases {
            let names = survey.routes[host] ?? []
            // One entry: every app asked about gets rv's entry once rv has
            // a server, even an app with no server of its own to bring in.
            let joins = oneEntry?.contains(host) == true && after.servers.isEmpty == false
            guard names.isEmpty == false || joins else { continue }
            var snapshots = files.filter { $0.host == host && excluding[$0.path.path] == nil }.map { linked in
                // A link the person chose to write through is planned, and
                // written, at its target: the link itself stays.
                var file = linked
                if followLinks.contains(linked.path.path), let target = linkTarget(linked.path.path) {
                    file.path = URL(fileURLWithPath: target)
                }
                return MCPHostSnapshot(
                    file: file,
                    state: MCPFileState(contents: read(file.path), isSymbolicLink: MCPHostSetup.isSymbolicLink(file.path)))
            }
            var planned: MCPSetupPlan?
            var entry: (path: String, has: Bool)?
            while planned == nil {
                entry = joins ? oneEntryFile(snapshots, rvPath: rvPath) : nil
                switch MCPHostSetup.plan(
                    snapshots: snapshots, manifest: [], configuration: after, servers: names, rvPath: rvPath,
                    aliases: survey.aliases[host] ?? [:], oneEntry: oneEntry == nil ? nil : Set([entry?.path].compactMap { $0 }), retired: retired)
                {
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
            if let entry {
                if entry.has { preview.serving.append(host) } else { preview.joining.append(host) }
            }
            preview.manualSteps += plan.report.manualSteps
            preview.plan.writes += plan.writes
            preview.plan.report.changed += plan.report.changed
            preview.plan.report.skipped += plan.report.skipped
            preview.plan.report.manualSteps += plan.report.manualSteps
            for write in plan.writes {
                preview.planned[write.path.path] = snapshots.first { $0.file.path == write.path }?.state
                for record in write.records {
                    let codex = record.keyPath == MCPCodexRewrite.recordKeyPath
                    let original = codex ? record.original["entry"] ?? .object(JSONObject()) : record.original
                    let written = codex ? record.written["entry"] ?? .object(JSONObject()) : record.written
                    preview.changes.append(MCPRouteChange(
                        host: host, path: write.path.path, name: record.name,
                        before: shownEntry(record.name, original), after: rvEntry(record.name, written)))
                }
                if isRelaid(write.path, read: read) { preview.relaid.append(write.path.path) }
            }
        }
        return .success(preview)
    }

    /// The user config of an app that holds rv's one entry: the one that
    /// already has it, else the first that exists. Nil when none exists.
    static func oneEntryFile(_ snapshots: [MCPHostSnapshot], rvPath: String) -> (path: String, has: Bool)? {
        var first: String?
        for snapshot in snapshots where snapshot.file.scope == .user {
            switch snapshot.file.format {
            case .json, .codexTOML: break
            case .pluginServers, .pluginManifest: continue
            }
            guard case .data(let data) = snapshot.state.contents else { continue }
            let entries = (try? MCPInventory.entries(in: data, file: snapshot.file).get()) ?? []
            if entries.contains(where: { $0.servesAll && MCPHostSetup.isRVEntry($0, rvPath: rvPath) }) {
                return (snapshot.file.path.path, true)
            }
            first = first ?? snapshot.file.path.path
        }
        return first.map { ($0, false) }
    }

    /// The path a setup error is about, and the one line its entries get,
    /// when the error is about one file rv can leave alone.
    static func fileReason(_ error: MCPSetupError) -> (String, String)? {
        switch error {
        case .unreadable(let path): (path, "rv could not read its config file, so left it alone")
        case .hasComments(let path): (path, "its config has comments or trailing commas rv would lose; point it at rv by hand")
        case .symbolicLink(let path): (path, "its config is a symbolic link rv will not replace; edit the target by hand")
        case .taken(let path): (path, "its config already has another server named rv; rename that one, then rv mcp add")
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

    /// Where the link at `path` finally points, when that is a regular file.
    public static func linkTarget(_ path: String) -> String? {
        let target = URL(fileURLWithPath: path).resolvingSymlinksInPath()
        var isDirectory: ObjCBool = false
        // unsafe: fileExists writes the local `isDirectory` through the pointer it is given.
        guard target.path != path, unsafe FileManager.default.fileExists(atPath: target.path, isDirectory: &isDirectory),
            isDirectory.boolValue == false, MCPHostSetup.isSymbolicLink(target) == false
        else { return nil }
        return target.path
    }

    /// The command a Codex server needs the person to run.
    public static func codexStep(name: String, server: String, rvPath: String) -> String {
        MCPHostSetup.codexStep(name: name, server: server, rvPath: rvPath)
    }
}
