import Foundation

/// `rv mcp fix`: entries that point at rv for a server mcp.json no longer
/// has. Such an app cannot start the server at all, and the entry alone
/// does not say what it used to run. The original is looked for in copies
/// of the same config file (rv's own backups, and any the person or
/// another tool left beside it), then in rv's checked list. Pure over what
/// it reads; nothing is started or written.
public enum MCPRepair {
    /// Where an entry's original came from.
    public enum Origin: Sendable, Equatable {
        /// A copy of the app's config, at this path.
        case copy(String)
        /// rv's checked list (``MCPKnownServers``): its standard package.
        case standard(String)
    }

    public struct Found: Sendable, Equatable {
        /// The original, under the broken entry's name, app and file.
        public var entry: MCPHostEntry
        public var origin: Origin
        /// The entry's JSON as the copy had it, for `rv mcp remove`.
        public var original: JSONValue?
        /// The server it runs under in mcp.json; another name when two
        /// apps called one server by two names.
        public var server: String
    }

    public struct Plan: Sendable, Equatable {
        public var found: [Found] = []
        /// Broken entries nothing says how to run.
        public var lost: [MCPHostEntry] = []

        public init() {}

        public var isEmpty: Bool { found.isEmpty && lost.isEmpty }
        public var broken: Int { found.count + lost.count }
        /// The servers `found` comes to, once two names for one count once.
        public var servers: [String] {
            var seen = Set<String>()
            return found.map(\.server).filter { seen.insert($0).inserted }
        }
        /// `(wax, waxmcp)`: names that turned out to be one server.
        public var merged: [(server: String, name: String)] {
            found.filter { $0.server != $0.entry.name }.map { ($0.server, $0.entry.name) }
        }
    }

    /// How rv reads the disk, so tests need none.
    public struct Reading: Sendable {
        public var list: @Sendable (URL) -> [String]
        public var read: @Sendable (URL) -> MCPInventory.HostFile
        /// Seconds since 1970; newer copies are tried first.
        public var modified: @Sendable (URL) -> TimeInterval

        public init(
            list: @escaping @Sendable (URL) -> [String], read: @escaping @Sendable (URL) -> MCPInventory.HostFile,
            modified: @escaping @Sendable (URL) -> TimeInterval
        ) {
            self.list = list
            self.read = read
            self.modified = modified
        }

        public static let live = Reading(
            list: MCPInventory.listDirectory, read: MCPInventory.readFile,
            modified: { url in
                let found = (try? FileManager.default.attributesOfItem(atPath: url.path))?[.modificationDate] as? Date
                return found?.timeIntervalSince1970 ?? 0
            })
    }

    /// Copies tried per config file.
    static let maximumCopies = 40

    /// The broken entries among `entries`: user or project ones that launch
    /// this rv for a server mcp.json does not have.
    public static func broken(
        _ entries: [MCPHostEntry], configuration: MCPConfiguration, rvExecutable: String
    ) -> [MCPHostEntry] {
        entries.filter {
            MCPAdoption.isWritable($0)
                && MCPInventoryRow.status($0, configuration: configuration, rvExecutable: rvExecutable) == .dangling
        }
    }

    public static func plan(
        entries: [MCPHostEntry], configuration: MCPConfiguration, rvExecutable: String, files: [MCPHostFile],
        backupDirectory: URL, reading: Reading = .live
    ) -> Plan {
        var plan = Plan()
        var copies: [String: [Copy]] = [:]
        for entry in broken(entries, configuration: configuration, rvExecutable: rvExecutable) {
            guard let file = files.first(where: { $0.path.path == entry.configPath && $0.scope == entry.scope }) else {
                plan.lost.append(entry)
                continue
            }
            // The name the entry asks rv for is the server's; the entry
            // itself may be under another one.
            let names = [entry.name, entry.governedServer].compactMap { $0 }
            if copies[entry.configPath] == nil {
                copies[entry.configPath] = Self.copies(of: file, backupDirectory: backupDirectory, reading: reading)
            }
            if var found = original(names, in: copies[entry.configPath] ?? [], file: file) {
                found.entry.name = entry.name
                found.entry.configPath = entry.configPath
                found.entry.isDisabled = entry.isDisabled
                plan.found.append(found)
            } else if let known = names.lazy.compactMap(MCPKnownServers.find).first {
                plan.found.append(standard(known, for: entry))
            } else {
                plan.lost.append(entry)
            }
        }
        merge(&plan, configuration: configuration)
        return plan
    }

    static func standard(_ known: MCPKnownServer, for entry: MCPHostEntry) -> Found {
        var original = entry
        original.transport = known.transport
        original.environment = [:]
        original.headers = [:]
        var object = JSONObject()
        switch known.transport {
        case .stdio(let command, let args) where entry.host == .opencode:
            object["type"] = .string("local")
            object["command"] = .array(([command] + args).map(JSONValue.string))
        case .stdio(let command, let args):
            object["command"] = .string(command)
            object["args"] = .array(args.map(JSONValue.string))
        case .remote(let url):
            if entry.host == .opencode { object["type"] = .string("remote") }
            object["url"] = .string(url)
        }
        return Found(entry: original, origin: .standard(known.name), original: .object(object), server: entry.name)
    }

    struct Copy {
        var path: String
        var entries: [MCPHostEntry]
        var root: JSONValue?
    }

    /// Readable copies of `file`, newest first: `mcp.json.<anything>` beside
    /// it, and rv's backup folder, whose names are the flattened path.
    static func copies(of file: MCPHostFile, backupDirectory: URL, reading: Reading) -> [Copy] {
        let folder = file.path.deletingLastPathComponent()
        let beside = reading.list(folder).filter { $0.hasPrefix(file.path.lastPathComponent + ".") }
            .map(folder.appendingPathComponent)
        let flattened = String(file.path.path.replacingOccurrences(of: "/", with: "_").suffix(180))
        let kept = reading.list(backupDirectory).filter { $0.hasPrefix(flattened + ".rv-backup-") }
            .map(backupDirectory.appendingPathComponent)
        // Typed in steps: as one expression Swift 6.4 on arm64 gave up
        // type-checking it (22 Dec, build 30's Mac build).
        let dated: [(URL, TimeInterval)] = (beside + kept).map { ($0, reading.modified($0)) }
        let newest = dated.sorted { (a: (URL, TimeInterval), b: (URL, TimeInterval)) -> Bool in
            a.1 == b.1 ? a.0.path > b.0.path : a.1 > b.1
        }.prefix(maximumCopies)
        return newest.compactMap { url, _ in
            guard case .data(let data) = reading.read(url), case .success(let entries) = MCPInventory.entries(in: data, file: file)
            else { return nil }
            return Copy(path: url.path, entries: entries, root: try? JSONValue.parse(data, maximumDepth: 128, lenient: true))
        }
    }

    /// The newest copy that says how to run one of `names` without rv.
    static func original(_ names: [String], in copies: [Copy], file: MCPHostFile) -> Found? {
        for copy in copies {
            for name in names {
                guard let entry = copy.entries.first(where: { $0.name == name }), entry.governedServer == nil,
                    entry.servesAll == false, entry.unreadable == nil
                else { continue }
                return Found(entry: entry, origin: .copy(copy.path), original: json(name, in: copy.root, file: file), server: name)
            }
        }
        return nil
    }

    private static func json(_ name: String, in root: JSONValue?, file: MCPHostFile) -> JSONValue? {
        guard let root, case .json(let keyPath, _, let opencode) = file.format else { return nil }
        if opencode, let native = MCPHostSetup.value(at: keyPath + ["servers", name], in: root) { return native }
        return MCPHostSetup.value(at: keyPath + [name], in: root)
    }

    /// Two names for one server become one: the name mcp.json already uses,
    /// else the first app's.
    static func merge(_ plan: inout Plan, configuration: MCPConfiguration) {
        var kept: [(name: String, signature: MCPAdoption.Signature)] = []
        for index in plan.found.indices {
            let entry = plan.found[index].entry
            if let server = configuration.servers.first(where: { MCPAdoption.isSameServer(entry, $0) }) {
                plan.found[index].server = server.name
                continue
            }
            let signature = signature(entry)
            if let same = kept.first(where: { $0.signature == signature }) {
                plan.found[index].server = same.name
                continue
            }
            plan.found[index].server = entry.name
            kept.append((entry.name, signature))
        }
    }

    /// `MCPAdoption.signature`, with an address's trailing slash dropped
    /// and the app's own transport marker left out.
    private static func signature(_ entry: MCPHostEntry) -> MCPAdoption.Signature {
        var signature = MCPAdoption.signature(entry)
        if case .remote(let url) = entry.transport {
            signature.transport = .remote(url: url.hasSuffix("/") ? String(url.dropLast()) : url)
            signature.remoteTransport = nil
        }
        return signature
    }
}
