import Foundation

/// What `rv mcp setup` / `--undo` saw on disk for one path, captured before deciding anything.
struct MCPFileState: Sendable, Equatable {
    var contents: MCPInventory.HostFile
    var isSymbolicLink: Bool
}

struct MCPHostSnapshot: Sendable {
    var file: MCPHostFile
    var state: MCPFileState
}

/// The pure result of deciding every host-config rewrite before any file is
/// written. One write per distinct path, however many entries share it.
struct MCPSetupPlan: Sendable, Equatable {
    struct Write: Sendable, Equatable {
        var path: URL
        var data: Data
        var records: [MCPSetupRecord]
        var changed: [String]
    }

    var prior: [MCPSetupRecord]
    var writes: [Write]
    /// `changed` / `skipped` / `manualSteps` for the whole plan; `backups` stay empty until apply.
    var report: MCPSetupResult

    /// Prior records plus the records of the paths in `written`.
    func manifest(written: Set<String>) -> [MCPSetupRecord] {
        prior + writes.filter { written.contains($0.path.path) }.flatMap(\.records)
    }

    var allPaths: Set<String> { Set(writes.map(\.path.path)) }
}

struct MCPUndoPlan: Sendable {
    struct Write: Sendable {
        var path: URL
        var data: Data
        var changed: [String]
    }

    var records: [MCPSetupRecord]
    /// Indices into `records` whose work is finished once the path they sit on is settled.
    var retired: Set<Int>
    var writes: [Write]
    var report: MCPSetupResult

    /// Records still needed after the paths in `written` were restored: those not retired,
    /// plus retired ones whose file still has to be rewritten.
    func manifest(written: Set<String>) -> [MCPSetupRecord] {
        let pending = Set(writes.map(\.path.path)).subtracting(written)
        return records.indices.filter { index in
            retired.contains(index) == false || pending.contains(records[index].configPath)
        }.map { records[$0] }
    }
}

extension MCPHostSetup {
    static func plan(
        snapshots: [MCPHostSnapshot],
        manifest: [MCPSetupRecord],
        configuration: MCPConfiguration,
        servers filter: Set<String>?,
        rvPath: String,
        aliases: [String: String] = [:],
        oneEntry: Set<String>? = nil,
        retired: Set<String> = []
    ) -> Result<MCPSetupPlan, MCPSetupError> {
        var report = MCPSetupResult()
        /// Evolving root per path: entries sharing a path (`~/.claude.json` user and
        /// project scope) see each other's rewrite and produce one write.
        var roots: [String: JSONValue] = [:]
        var order: [String] = []
        var pending: [String: MCPSetupPlan.Write] = [:]
        for snapshot in snapshots {
            let file = snapshot.file
            guard case .data(let data) = snapshot.state.contents else { continue }
            switch file.format {
            case .pluginServers, .pluginManifest:
                // Read-only sources: setup never rewrites a plugin.
                continue
            case .codexTOML:
                let path = file.path.path
                let entries = (try? MCPInventory.entries(in: data, file: file).get()) ?? []
                let tables = (try? MiniTOML.parse(String(decoding: data, as: UTF8.self)))?["mcp_servers"]?.tableValue ?? [:]
                if let oneEntry, file.scope == .user {
                    switch oneEntryCodex(
                        text: String(decoding: data, as: UTF8.self), file: file, entries: entries, tables: tables,
                        names: filter ?? [], configuration: configuration, rvPath: rvPath, addEntry: oneEntry.contains(path),
                        retired: retired)
                    {
                    case .failure(let error): return .failure(error)
                    case .success(nil): continue
                    case .success(let planned?):
                        guard snapshot.state.isSymbolicLink == false else { return .failure(.symbolicLink(path)) }
                        report.changed += planned.changed
                        order.append(path)
                        pending[path] = MCPSetupPlan.Write(
                            path: file.path, data: Data(planned.text.utf8), records: planned.records, changed: planned.changed)
                    }
                    continue
                }
                var text = String(decoding: data, as: UTF8.self)
                var records: [MCPSetupRecord] = []
                var changed: [String] = []
                for entry in entries where wanted(entry.name, filter) {
                    let shown = MCPDisplayedText.field(entry.name)
                    guard entry.governedServer == nil else {
                        report.skipped.append("\(shown) (\(file.host.rawValue)): already routed through rv")
                        continue
                    }
                    let server = aliases[entry.name] ?? entry.name
                    guard configuration.server(named: server) != nil else {
                        report.skipped.append("\(shown) (\(file.host.rawValue)): not in mcp.json; `rv mcp import` it first")
                        continue
                    }
                    switch MCPCodexRewrite.rewrite(text, name: entry.name, server: server, rvPath: rvPath) {
                    case .failure:
                        // Not its own table (an inline table, a dotted key): the one command instead.
                        report.manualSteps.append(codexStep(name: entry.name, server: server, rvPath: rvPath))
                    case .success(let rewritten):
                        text = rewritten.text
                        let before = tables[entry.name].map(MCPCodexRewrite.json) ?? .object([:])
                        records.append(MCPSetupRecord(
                            host: file.host.rawValue, configPath: path, keyPath: MCPCodexRewrite.recordKeyPath, name: entry.name,
                            original: .object(["text": .string(rewritten.block.original), "entry": before]),
                            written: .object([
                                "text": .string(rewritten.block.written),
                                "entry": .object([
                                    "command": .string(rvPath),
                                    "args": .array(["mcp", "serve", "--server", server].map(JSONValue.string)),
                                ]),
                            ])))
                        changed.append("\(shown) (\(file.host.rawValue), \(MCPDisplayedText.field(path)))")
                    }
                }
                guard changed.isEmpty == false else { continue }
                // Replacing a link would drop it and copy its target's bytes here.
                guard snapshot.state.isSymbolicLink == false else { return .failure(.symbolicLink(path)) }
                report.changed += changed
                order.append(path)
                pending[path] = MCPSetupPlan.Write(path: file.path, data: Data(text.utf8), records: records, changed: changed)
            case .json(let fileKeyPath, _, let opencode):
                let path = file.path.path
                let root: JSONValue
                if let known = roots[path] {
                    root = known
                } else {
                    guard let parsed = try? JSONValue.parse(data, maximumDepth: 128, lenient: true) else {
                        return .failure(.unreadable(path))
                    }
                    root = parsed
                }
                roots[path] = root
                // OpenCode 2 groups servers under `mcp.servers` (the inventory
                // reads them there): rewrite them there, or they keep running
                // around the gateway beside rv's entry.
                let keyPath = opencode && value(at: fileKeyPath + ["servers"], in: root)?.objectValue != nil
                    ? fileKeyPath + ["servers"] : fileKeyPath
                if let oneEntry, file.scope == .user {
                    switch oneEntryJSON(
                        root: root, file: file, keyPath: keyPath, opencode: opencode, names: filter ?? [],
                        configuration: configuration, rvPath: rvPath, addEntry: oneEntry.contains(path), retired: retired)
                    {
                    case .failure(let error): return .failure(error)
                    case .success(nil): continue
                    case .success(let planned?):
                        if let failure = merge(
                            path: path, file: file, data: data, snapshot: snapshot, updated: planned.root,
                            records: planned.records, changed: planned.changed, pending: &pending, order: &order)
                        {
                            return .failure(failure)
                        }
                        roots[path] = planned.root
                        report.changed += planned.changed
                    }
                    continue
                }
                guard var servers = value(at: keyPath, in: root)?.objectValue else { continue }
                var records: [MCPSetupRecord] = []
                var changed: [String] = []
                for (name, entry) in servers.entries where wanted(name, filter) {
                    guard let object = entry.objectValue,
                        let hostEntry = opencode
                            ? MCPInventory.opencodeEntry(name: name, object: object, file: file)
                            : MCPInventory.standardEntry(name: name, object: object, file: file)
                    else { continue }
                    let shown = MCPDisplayedText.field(name)
                    guard hostEntry.governedServer == nil else {
                        report.skipped.append("\(shown) (\(file.host.rawValue)): already routed through rv")
                        continue
                    }
                    let server = aliases[name] ?? name
                    guard configuration.server(named: server) != nil else {
                        report.skipped.append("\(shown) (\(file.host.rawValue)): not in mcp.json; `rv mcp import` it first")
                        continue
                    }
                    let written = gatewayEntry(rvPath: rvPath, server: server, original: object, opencode: opencode)
                    servers[name] = written
                    records.append(MCPSetupRecord(
                        host: file.host.rawValue, configPath: path, keyPath: keyPath, name: name,
                        original: entry, written: written))
                    changed.append("\(shown) (\(file.host.rawValue), \(MCPDisplayedText.field(path)))")
                }
                guard changed.isEmpty == false else { continue }
                guard let updated = replacing(keyPath, in: root, with: .object(servers)) else {
                    return .failure(.writeFailed(path))
                }
                if let failure = merge(
                    path: path, file: file, data: data, snapshot: snapshot, updated: updated, records: records,
                    changed: changed, pending: &pending, order: &order)
                {
                    return .failure(failure)
                }
                roots[path] = updated
                report.changed += changed
            }
        }
        return .success(MCPSetupPlan(prior: manifest, writes: order.compactMap { pending[$0] }, report: report))
    }

    /// Folds one JSON rewrite of `path` into the plan: entries sharing a
    /// file make one write. Nil when it fits; the failure otherwise.
    private static func merge(
        path: String, file: MCPHostFile, data: Data, snapshot: MCPHostSnapshot, updated: JSONValue,
        records: [MCPSetupRecord], changed: [String],
        pending: inout [String: MCPSetupPlan.Write], order: inout [String]
    ) -> MCPSetupError? {
        if var write = pending[path] {
            write.records += records
            write.changed += changed
            write.data = Data(updated.prettyText.utf8)
            pending[path] = write
            return nil
        }
        // Replacing a link would drop it and copy its target's bytes here.
        guard snapshot.state.isSymbolicLink == false else { return .symbolicLink(path) }
        guard (try? JSONValue.parse(data, maximumDepth: 128)) != nil else { return .hasComments(path) }
        order.append(path)
        pending[path] = MCPSetupPlan.Write(path: file.path, data: Data(updated.prettyText.utf8), records: records, changed: changed)
        return nil
    }

    static func planUndo(
        manifest records: [MCPSetupRecord],
        snapshots: [String: MCPFileState],
        host: MCPHost?,
        servers filter: Set<String>?
    ) -> Result<MCPUndoPlan, MCPSetupError> {
        var report = MCPSetupResult()
        let selected = records.indices.filter { index in
            (host == nil || records[index].host == host?.rawValue) && wanted(records[index].name, filter)
        }
        let paths = Set(selected.map { records[$0].configPath }).sorted()
        // Refuse up front so a later linked file cannot strand earlier restores outside the manifest.
        if let linked = paths.first(where: { snapshots[$0]?.isSymbolicLink == true }) {
            return .failure(.symbolicLink(linked))
        }
        var retired = Set<Int>()
        var writes: [MCPUndoPlan.Write] = []
        for path in paths {
            let mine = selected.filter { records[$0].configPath == path }
            if mine.contains(where: { records[$0].keyPath == MCPCodexRewrite.recordKeyPath }) {
                let undone = undoCodex(records, mine, path: path, contents: snapshots[path]?.contents)
                retired.formUnion(mine)
                report.changed += undone.changed
                report.skipped += undone.skipped
                if let write = undone.write { writes.append(write) }
                continue
            }
            guard case .data(let data)? = snapshots[path]?.contents, var root = try? JSONValue.parse(data, maximumDepth: 128) else {
                let shownPath = MCPDisplayedText.field(path)
                report.skipped += mine.map { "\(MCPDisplayedText.field(records[$0].name)): \(shownPath) is missing or unreadable" }
                retired.formUnion(mine)
                continue
            }
            var changedLines: [String] = []
            for index in mine.reversed() {
                let record = records[index]
                let shown = "\(MCPDisplayedText.field(record.name)) (\(record.host)"
                // `.null` stands for no entry: rv's own `rv` entry had no
                // original, and an entry the one-entry setup took out has
                // no written value.
                let present = value(at: record.keyPath, in: root)?.objectValue
                guard (present?[record.name] ?? .null) == record.written, present != nil || record.written == .null else {
                    retired.insert(index)
                    report.skipped.append("\(shown)): changed since setup; left as is")
                    continue
                }
                var servers = present ?? JSONObject()
                servers[record.name] = record.original == .null ? nil : record.original
                // The server list may be gone since; it is made again. When
                // something else sits in its place, the record stays, so a
                // later undo can still put the entry back.
                guard let updated = setting(record.keyPath, in: root, to: .object(servers)) else {
                    report.skipped.append(
                        "\(shown)): \(MCPDisplayedText.field(record.keyPath.joined(separator: "."))) is not a server list now; "
                            + "fix it, then undo again")
                    continue
                }
                retired.insert(index)
                root = updated
                changedLines.append("\(shown), \(MCPDisplayedText.field(path)))")
            }
            if changedLines.isEmpty == false {
                report.changed += changedLines
                writes.append(.init(path: URL(fileURLWithPath: path), data: Data(root.prettyText.utf8), changed: changedLines))
            }
        }
        return .success(MCPUndoPlan(records: records, retired: retired, writes: writes, report: report))
    }

    /// Undo of Codex rewrites in one config.toml: each server's tables go
    /// back to their original text while the file still holds exactly what
    /// rv wrote; one that changed since is left as it is.
    static func undoCodex(
        _ records: [MCPSetupRecord], _ mine: [Int], path: String, contents: MCPInventory.HostFile?
    ) -> (write: MCPUndoPlan.Write?, changed: [String], skipped: [String]) {
        let shownPath = MCPDisplayedText.field(path)
        guard case .data(let data)? = contents else {
            return (nil, [], mine.map { "\(MCPDisplayedText.field(records[$0].name)): \(shownPath) is missing or unreadable" })
        }
        var text = String(decoding: data, as: UTF8.self)
        var changed: [String] = []
        var skipped: [String] = []
        for index in mine.reversed() {
            let record = records[index]
            guard let original = record.original["text"]?.stringValue, let written = record.written["text"]?.stringValue,
                let restored = MCPCodexRewrite.undo(text, block: .init(original: original, written: written))
            else {
                skipped.append("\(MCPDisplayedText.field(record.name)) (\(record.host)): changed since setup; left as is")
                continue
            }
            text = restored
            changed.append("\(MCPDisplayedText.field(record.name)) (\(record.host), \(shownPath))")
        }
        guard changed.isEmpty == false else { return (nil, changed, skipped) }
        return (.init(path: URL(fileURLWithPath: path), data: Data(text.utf8), changed: changed), changed, skipped)
    }

    /// Writes one file; returns the backups it kept, or nil when it could not write.
    typealias HostWriter = (URL, Data) -> [String]?

    static func apply(
        _ plan: MCPSetupPlan, write: HostWriter, saveManifest: ([MCPSetupRecord]) -> Bool
    ) -> Result<MCPSetupResult, MCPSetupError> {
        guard plan.writes.isEmpty == false else { return .success(plan.report) }
        // Intent first: an extra record is harmless (undo compares the current
        // value to `written`), a missing one strands a rewrite.
        guard saveManifest(plan.manifest(written: plan.allPaths)) else { return .failure(.manifest("could not save")) }
        var applied = MCPSetupResult()
        var written = Set<String>()
        for item in plan.writes {
            guard let backups = write(item.path, item.data) else {
                _ = saveManifest(plan.manifest(written: written))
                let cause = MCPSetupError.writeFailed(item.path.path)
                return .failure(written.isEmpty ? cause : .partial(applied: applied, cause: cause))
            }
            written.insert(item.path.path)
            applied.changed += item.changed
            applied.backups += backups
        }
        var result = plan.report
        result.backups = applied.backups
        return .success(result)
    }

    static func apply(
        _ plan: MCPUndoPlan, write: HostWriter, saveManifest: ([MCPSetupRecord]) -> Bool
    ) -> Result<MCPSetupResult, MCPSetupError> {
        var applied = MCPSetupResult()
        var written = Set<String>()
        for item in plan.writes {
            guard let backups = write(item.path, item.data) else {
                _ = saveManifest(plan.manifest(written: written))
                let cause = MCPSetupError.writeFailed(item.path.path)
                return .failure(written.isEmpty ? cause : .partial(applied: applied, cause: cause))
            }
            written.insert(item.path.path)
            applied.changed += item.changed
            applied.backups += backups
        }
        guard saveManifest(plan.manifest(written: written)) else {
            let cause = MCPSetupError.manifest("could not save")
            return .failure(written.isEmpty ? cause : .partial(applied: applied, cause: cause))
        }
        var result = plan.report
        result.backups = applied.backups
        return .success(result)
    }
}
