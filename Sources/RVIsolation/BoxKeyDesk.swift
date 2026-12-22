#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif
import Foundation
import RVDomain
import Synchronization

/// rv's own MCP server in a box (`keys`): the agent says which key it needs
/// and what for, its user gets one Mac notification with the command, and
/// the agent carries on. A key kept while the agent works reaches it with
/// no restart: rv gives this run a stand-in, new shells have it
/// (`BASH_ENV` names a file in the launch's stage folder),
/// and the tool list changes to say so. Only stand-ins ever come this way.
///
/// It answers in the process that started the box, on the connection
/// `BoxMCPBridge` already checked the token of.
package final class BoxKeyDesk: Sendable {
    package static let serverName = "keys"

    /// A stand-in the box itself passes on for a site whose own library
    /// goes around rv (``BoxLocalCertificate``).
    struct Site: Codable, Equatable, Sendable {
        var site: String
        var name: String
        /// The upstream's own path, already in front of what the gateway gets.
        var base: String
        var standIn: String

        init?(name: String, upstream: URL?, standIn: String) {
            guard let host = upstream?.host, BoxLocalCertificate.sites.contains(host) else { return nil }
            site = host
            self.name = name
            base = upstream.map { $0.path.hasSuffix("/") ? String($0.path.dropLast()) : $0.path } ?? ""
            self.standIn = standIn
        }

        static func of(_ lease: SecretLease) -> [Site] {
            lease.definitions.compactMap { definition in
                guard case .gateway(let binding) = definition.delivery,
                    let value = lease.environment.first(where: { $0.name == definition.name })?.value
                else { return nil }
                return Site(name: definition.name, upstream: binding.upstream, standIn: value)
            }
        }

        static func of(_ masked: BoxCopySecretMask.Manifest) -> [Site] {
            masked.swaps.compactMap { swap in
                Site(name: swap.name, upstream: swap.gateway.flatMap { URL(string: $0.upstream) }, standIn: swap.placeholder.text)
            }
        }
    }
    /// In the launch's stage folder: the variables that arrived.
    static let arrivalsFile = "keys.sh"

    /// The stage folder, held open from before the agent runs. In the Mac
    /// cage the agent may write beside it, so its path could be made to
    /// lead elsewhere by the time a key arrives; the open folder can't.
    private final class Folder: Sendable {
        let fd: Int32
        /// Whether the box answers for sites itself (the VM alone).
        let answersSites: Bool

        init?(_ path: String, answersSites: Bool) {
            fd = openNew(path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC, 0)
            self.answersSites = answersSites
            guard fd >= 0 else { return nil }
        }

        deinit { if fd >= 0 { _ = closeFile(fd) } }

        /// Whole or not at all, and readable by the box's user, whose number
        /// is not the Mac user's. The folder is rv's own.
        func write(_ text: String, to name: String) {
            let new = name + ".new"
            _ = unlinkat(fd, new, 0)
            let file = openat(fd, new, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, mode_t(0o644))
            guard file >= 0 else { return }
            let handle = FileHandle(fileDescriptor: file, closeOnDealloc: true)
            guard (try? handle.write(contentsOf: Data(text.utf8))) != nil, fchmod(file, 0o644) == 0,
                renameat(fd, new, fd, name) == 0
            else {
                _ = unlinkat(fd, new, 0)
                return
            }
        }
    }

    /// What makes every shell the agent starts read ``arrivalsFile``, which
    /// need not be there.
    static func shellEnvironment(token: String) -> (name: String, value: String) {
        ("BASH_ENV", "\(BoxHomeStage.guestDirectory)/\(token)/\(arrivalsFile)")
    }

    struct Setup: Sendable {
        /// The project's folder, as its user knows it.
        var project: String
        var agent: BoxAgentLogin
        var configDirectory: URL
        var choice: BoxProjectKeys.Choice
        /// rv's gateway, as this launch reaches it.
        var port: Int
        /// What the launch already holds, stand-ins only.
        var lease: SecretLease
        var masked = BoxCopySecretMask.Manifest()
        var notify: @Sendable (String) -> Void = SpendNotice.post
    }

    private struct State: Sendable {
        /// What a shell needs for each key given here, as `NAME='value'`.
        var given: [String: [String]]
        var sites: [Site]
        var arrived: [(name: String, value: String)] = []
        /// Asked for while rv did not keep them: once kept, they come.
        var asked: Set<String> = []
        var clients: Set<Int32> = []
        var stamp: String
        /// This launch's stage folder on the Mac, which the box sees live.
        var folder: Folder?
        /// Gives this run one more key.
        var lease: (@Sendable (String) -> SecretLease?)?
        var isOpen = true
    }

    /// Names this launch's desk to the bridge.
    let id = String(BoxHomeStage.newToken().prefix(16))
    private let setup: Setup
    private let atStart: Set<String>
    private let state: Mutex<State>
    private let writing = Mutex(())

    init(_ setup: Setup) {
        self.setup = setup
        var given = Self.lines(setup.lease)
        for swap in setup.masked.swaps where given[swap.name] == nil {
            given[swap.name] = ["\(swap.name)=\(Self.quoted(swap.placeholder.text))"]
        }
        atStart = Set(given.keys)
        state = Mutex(State(
            given: given, sites: Site.of(setup.lease) + Site.of(setup.masked), stamp: Self.stamp(setup.configDirectory)))
    }

    var agent: String { setup.agent.rawValue }

    /// The launch's stage folder is there: what the box reads in it live.
    func staged(in path: String, answersSites: Bool = true) {
        let folder = Folder(path, answersSites: answersSites)
        let sites = state.withLock { state in
            state.folder = folder
            return state.sites
        }
        if let folder { Self.write(sites: sites, port: setup.port, to: folder) }
    }

    /// The run is about to start: `lease` gives it one more key, spent only
    /// by its own processes. Closes by itself once the run has `ended`.
    func open(ended: @escaping @Sendable () -> Bool, lease: @escaping @Sendable (String) -> SecretLease?) {
        state.withLock { $0.lease = lease }
        watch(until: ended)
    }

    /// Each leased key's variables, as `NAME='value'`.
    private static func lines(_ lease: SecretLease) -> [String: [String]] {
        var lines: [String: [String]] = [:]
        for definition in lease.definitions {
            let variables = Set(definition.stagedVariables)
            lines[definition.name] = lease.environment.filter { variables.contains($0.name) }
                .map { "\($0.name)=\(quoted($0.value))" }
        }
        return lines
    }

    // MARK: What the agent asks

    enum Answer: Equatable {
        case ready([String])
        case told
        /// Kept, and the project's list does not name it.
        case unlisted
        /// Kept, and rv has no stand-in to offer for it.
        case ownersOnly
        case notAName
    }

    func need(_ name: String, why: String?) -> Answer {
        guard SecretsDecoding.variable(name) else { return .notAName }
        if let lines = state.withLock({ $0.given[name] }) { return .ready(lines) }
        let configuration = try? SecretsConfiguration.load(configDirectory: setup.configDirectory).get()
        if let definition = configuration?.secret(named: name) {
            guard BoxProjectKeys.canStandIn(definition, agent: setup.agent) else { return .ownersOnly }
            guard isWanted(name) else { return .unlisted }
            return give(name).map(Answer.ready) ?? .ownersOnly
        }
        ask(name, why: why)
        return .told
    }

    /// The list can only narrow. A key asked for before it was kept is one
    /// its user then added for this agent.
    private func isWanted(_ name: String) -> Bool {
        guard let listed = setup.choice.listed else { return true }
        return listed.contains(name) || state.withLock { $0.asked.contains(name) }
    }

    private func give(_ name: String) -> [String]? {
        guard let lease = state.withLock({ $0.lease })?(name), let lines = Self.lines(lease)[name], lines.isEmpty == false
        else { return nil }
        let (arrived, sites, folder) = state.withLock { state in
            state.given[name] = lines
            state.arrived += lease.environment
            state.sites += Site.of(lease)
            return (state.arrived, state.sites, state.folder)
        }
        if let folder {
            Self.write(sites: sites, port: setup.port, to: folder)
            folder.write(Self.shell(arrived), to: Self.arrivalsFile)
        }
        return lines
    }

    /// What every new shell in the box reads (`BASH_ENV`). A variable the
    /// command set itself stays.
    static func shell(_ variables: [(name: String, value: String)]) -> String {
        "# Keys that reached this box while it ran. Stand-ins: they only work through rv.\n"
            + variables.map { "[ -n \"${\($0.name)+set}\" ] || export \($0.name)=\(quoted($0.value))\n" }.joined()
    }

    private func ask(_ name: String, why: String?) {
        let isNew = state.withLock { $0.asked.insert(name).inserted }
        guard isNew else { return }
        BoxKeyNotice.ask(
            name, agent: agent, project: setup.project, why: why, configDirectory: setup.configDirectory, notify: setup.notify)
    }

    // MARK: Keys that arrive

    /// Looks every couple of seconds, until the run ends, whether a key this
    /// box still misses is kept now.
    private func watch(until ended: @escaping @Sendable () -> Bool) {
        Thread.detachNewThread { [self] in
            while state.withLock({ $0.isOpen }) {
                Thread.sleep(forTimeInterval: 2)
                if ended() { close() } else { look() }
            }
        }
    }

    func look() {
        let stamp = Self.stamp(setup.configDirectory)
        let (changed, missing) = state.withLock { state in
            defer { state.stamp = stamp }
            return (state.stamp != stamp, state.asked.union(missingAtStart).filter { state.given[$0] == nil })
        }
        guard changed, missing.isEmpty == false,
            let configuration = try? SecretsConfiguration.load(configDirectory: setup.configDirectory).get()
        else { return }
        let came = missing.sorted().filter { name in
            guard let definition = configuration.secret(named: name), BoxProjectKeys.canStandIn(definition, agent: setup.agent)
            else { return false }
            return give(name) != nil
        }
        guard came.isEmpty == false else { return }
        let note = Self.line(.object(["jsonrpc": .string("2.0"), "method": .string("notifications/tools/list_changed")]))
        for client in state.withLock({ $0.clients }) { write(note, to: client) }
    }

    func close() {
        state.withLock { state in
            state.isOpen = false
            state.lease = nil
            state.folder = nil
        }
        BoxMCPBridge.forget(self)
    }

    private static func stamp(_ configDirectory: URL) -> String {
        let path = configDirectory.appendingPathComponent(SecretsConfiguration.fileName, isDirectory: false).path
        let found = try? FileManager.default.attributesOfItem(atPath: path)
        return "\(found?[.systemFileNumber] ?? "none") \(found?[.size] ?? "") \((found?[.modificationDate] as? Date)?.timeIntervalSince1970 ?? 0)"
    }

    private struct Sites: Codable {
        var port: Int
        var keys: [Site]
    }

    private static func write(sites: [Site], port: Int, to folder: Folder) {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        guard folder.answersSites, let data = try? encoder.encode(Sites(port: port, keys: sites)) else { return }
        folder.write(String(decoding: data, as: UTF8.self), to: BoxLocalCertificate.fileName)
    }

    /// One shell word, whatever is in it.
    static func quoted(_ value: String) -> String {
        "'" + value.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }

    // MARK: MCP over the bridge's connection

    /// Answers `client` until it goes away. The caller closes it.
    func serve(_ client: Int32) {
        state.withLock { _ = $0.clients.insert(client) }
        defer { state.withLock { _ = $0.clients.remove(client) } }
        var pending: [UInt8] = []
        var chunk = [UInt8](repeating: 0, count: 16 * 1024)
        while true {
            let count = read(client, &chunk, chunk.count)
            if count < 0, errno == EINTR { continue }
            guard count > 0 else { return }
            pending += chunk[..<count]
            while let end = pending.firstIndex(of: UInt8(ascii: "\n")) {
                if let reply = answer(Data(pending[..<end])) { write(reply, to: client) }
                pending.removeSubrange(...end)
            }
            guard pending.count <= 256 * 1024 else { return }
        }
    }

    /// The reply to one message; nil for a notification.
    func answer(_ message: Data) -> Data? {
        guard let request = try? JSONDecoder().decode(JSONValue.self, from: message), let id = request["id"], id != .null else { return nil }
        func reply(_ result: JSONValue) -> Data {
            Self.line(.object(["jsonrpc": .string("2.0"), "id": id, "result": result]))
        }
        guard case .string(let method)? = request["method"] else { return nil }
        switch method {
        case "initialize":
            let version = request["params"]?["protocolVersion"] ?? .string("2025-06-18")
            return reply(.object([
                "protocolVersion": version,
                "capabilities": .object(["tools": .object(["listChanged": .bool(true)])]),
                "serverInfo": .object(["name": .string("rv-keys"), "version": .string(ProductVersion.semver)]),
                "instructions": .string(instructions),
            ]))
        case "ping":
            return reply(.object([:]))
        case "tools/list":
            return reply(.object(["tools": .array([tool])]))
        case "tools/call":
            guard case .string("need_key")? = request["params"]?["name"], case .string(let name)? = request["params"]?["arguments"]?["name"]
            else { return reply(Self.text("Call need_key with the variable's name, like STRIPE_SECRET_KEY.", isError: true)) }
            var why: String?
            if case .string(let said)? = request["params"]?["arguments"]?["why"] { why = said }
            return reply(Self.said(need(name, why: why), name: name, project: BoxKeyNotice.folder(setup.project)))
        default:
            return Self.line(.object([
                "jsonrpc": .string("2.0"), "id": id,
                "error": .object(["code": .number(-32601), "message": .string("Method not found")]),
            ]))
        }
    }

    /// Listed here, not kept, and not in the project's own files either.
    private var missingAtStart: [String] { setup.choice.missing.filter { atStart.contains($0) == false } }

    private var instructions: String {
        var text = "API keys in this box are stand-ins that rv swaps for the real ones on the way out, so use them as they are. "
            + "When a key you need is not set, call need_key and carry on with other work. Never ask your user to paste a key to you."
        if missingAtStart.isEmpty == false {
            text += " Listed by this project and not here yet: \(missingAtStart.joined(separator: ", "))."
        }
        return text
    }

    private var tool: JSONValue {
        let came = state.withLock { state in state.given.keys.filter { atStart.contains($0) == false }.sorted() }
        var description = "Get an API key this box does not have. rv tells your user which one and why; "
            + "when they add it, it reaches this box without a restart."
        if came.isEmpty == false {
            description += " Arrived since you started: \(came.joined(separator: ", ")). New shell commands have \(came.count == 1 ? "it" : "them")."
        }
        return .object([
            "name": .string("need_key"),
            "description": .string(description),
            "inputSchema": .object([
                "type": .string("object"),
                "properties": .object([
                    "name": .object(["type": .string("string"), "description": .string("The variable your code reads, like STRIPE_SECRET_KEY")]),
                    "why": .object(["type": .string("string"), "description": .string("What for, in a few words your user will read: to run the webhook test")]),
                ]),
                "required": .array([.string("name"), .string("why")]),
            ]),
        ])
    }

    private static func said(_ answer: Answer, name: String, project: String) -> JSONValue {
        switch answer {
        case .ready(let lines):
            text(
                "\(name) is here. New shell commands have it. For something already running, set:\n"
                    + lines.map { "export \($0)" }.joined(separator: "\n")
                    + "\nThese are stand-ins that only work through rv in this box.")
        case .told:
            text("rv has told your user that you need \(name). Carry on with other work: when they add it, "
                + "new shell commands have it, and calling need_key again says so.")
        case .unlisted:
            text("Your user keeps \(name), but \(project) does not list it. Add the line \(name)= to \(ProjectKeys.fileName) "
                + "and tell your user; the next box has it.")
        case .ownersOnly:
            text("\(name) is one rv keeps from agents. Carry on without it and tell your user what you could not do.")
        case .notAName:
            text("That is not a variable's name. Use the name your code reads, like STRIPE_SECRET_KEY.", isError: true)
        }
    }

    private static func text(_ text: String, isError: Bool = false) -> JSONValue {
        .object([
            "content": .array([.object(["type": .string("text"), "text": .string(text)])]),
            "isError": .bool(isError),
        ])
    }

    private static func line(_ value: JSONValue) -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        return ((try? encoder.encode(value)) ?? Data("{}".utf8)) + Data("\n".utf8)
    }

    /// One write per message, so an arrival never lands inside a reply.
    private func write(_ data: Data, to client: Int32) {
        writing.withLock { _ in _ = GatewaySocket.writeAll(client, Array(data)) }
    }
}

/// A key an agent needs and rv does not keep: noted for `rv keys`, and one
/// Mac notification with the command that adds it.
package enum BoxKeyNotice {
    package static func ask(
        _ name: String, agent: String, project: String, why: String?, configDirectory: URL,
        notify: (String) -> Void = SpendNotice.post
    ) {
        let why = why.map { plain($0, limit: 80) }.flatMap { $0.isEmpty ? nil : $0 }
        KeyProjects.update(configDirectory) { projects in
            var known = projects.projects[project] ?? KeyProjects.Project(seen: Date())
            known.asks.removeAll { $0.name == name }
            known.asks.append(KeyProjects.Ask(name: name, agent: agent, why: why, time: Date()))
            projects.projects[project] = known
        }
        notify(text(key: name, agent: agent, project: project, why: why))
    }

    /// Keys a command an agent runs goes without. Each is noted, and one
    /// notification says so, once a day for the same key and project.
    package static func missing(
        _ names: [String], agent: String, project: String, configDirectory: URL, now: Date = Date(),
        notify: (String) -> Void = SpendNotice.post
    ) {
        let told = KeyProjects.load(configDirectory)?.projects[project]?.asks ?? []
        let news = names.filter { name in told.contains { $0.name == name && now.timeIntervalSince($0.time) < 86_400 } == false }
        for name in news.dropFirst() {
            ask(name, agent: agent, project: project, why: nil, configDirectory: configDirectory, notify: { _ in })
        }
        guard let first = news.first else { return }
        ask(first, agent: agent, project: project, why: nil, configDirectory: configDirectory, notify: notify)
    }

    /// How many different keys agents may ask for in one project in a day
    /// before rv stops sending notifications about more.
    static let askedADay = 5

    /// An agent ran `rv keys add <word>`, which only the person can. Noted
    /// and told once a day, like a key a command went without. The
    /// service's title, or nil when nobody could be told.
    package static func asked(
        _ word: String, agent: String, directory: URL, home: URL, configDirectory: URL, now: Date = Date(),
        notify: (String) -> Void = SpendNotice.post
    ) -> String? {
        guard let name = KeyBook.find(word)?.usualName ?? KeyBook.name(for: word) else { return nil }
        let root = switch ProjectKeys.find(from: directory, home: home) {
        case .found(let project): project.root
        case .none, .unreadable: ProjectKeys.unlistedRoot(from: directory, home: home) ?? directory
        }
        let today = (KeyProjects.load(configDirectory)?.projects[root.path]?.asks ?? [])
            .count { now.timeIntervalSince($0.time) < 86_400 && $0.name != name }
        guard today < askedADay else { return nil }
        missing([name], agent: agent, project: root.path, configDirectory: configDirectory, now: now, notify: notify)
        return plain(KeyBook.service(named: name).title, limit: 40)
    }

    /// `claude in shop needs your Stripe key: to run the webhook test. Add it: rv keys add stripe`
    static func text(key: String, agent: String, project: String, why: String?) -> String {
        let service = KeyBook.service(named: key)
        let reason = why.map { ": " + $0 } ?? ""
        return "\(agent) in \(folder(project)) needs your \(service.title) key\(reason). Add it: rv keys add \(service.typed)"
    }

    static func folder(_ project: String) -> String { plain(PathText.lastComponent(project), limit: 40) }

    /// An agent's words, as one short plain line.
    static func plain(_ text: String, limit: Int) -> String {
        let line = String(text.unicodeScalars.map { CharacterSet.controlCharacters.contains($0) || CharacterSet.newlines.contains($0) ? " " : Character($0) })
            .split(separator: " ").joined(separator: " ")
        let clean = line.hasSuffix(".") ? String(line.dropLast()) : line
        return clean.count > limit ? clean.prefix(limit - 1) + "…" : clean
    }
}

/// `open(2)` and `close(2)`: ``BoxKeyDesk`` has an `open` and `close` of its own.
private func openNew(_ path: String, _ flags: Int32, _ mode: mode_t) -> Int32 { open(path, flags, mode) }
private func closeFile(_ fd: Int32) -> Int32 { close(fd) }
