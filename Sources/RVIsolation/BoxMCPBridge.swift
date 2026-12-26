#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif
import Foundation
import RVIsolationCore
import Synchronization
import enum RVDomain.MCPMacControl
import enum RVDomain.PathText
import enum RVDomain.RVOwnGatewayLaunch

/// Mac-only MCP servers for an agent in the Linux box (decided 2026-12-09:
/// through rv's MCP gateway). A server whose program lives on the Mac
/// (wax at `~/.local/bin/wax-mcp`) cannot start in the box, so Claude in
/// the box gets a stand-in instead (`--mcp-config`): a small client that
/// connects to one relayed loopback port and names the server. On the Mac, each connection runs
/// `rv mcp serve --server <name>`, so rv's gateway (its approvals, pins and
/// sandbox) stands between the agent and the server, as it does for every
/// governed server.
///
/// Only servers rv's gateway lists (`~/.config/rv/mcp.json`) are bridged;
/// the rest stay left out (`MacOnlyCommand`). One listener per project for
/// the host process's life, so its port is stable and the warm VM keeps
/// its relays. A connection must open with the listener's token and a
/// bridged name, or it is closed unanswered.
package enum BoxMCPBridge {
    /// What the box needs to reach the bridge.
    package struct Endpoint: Equatable, Sendable {
        package var port: Int
        package var token: String
        package var servers: [String]
        /// This launch's own key desk (``BoxKeyDesk/id``): two agents in one
        /// project share the bridge, and each has its own.
        var desk: String?
        /// Servers that run in the box itself: its own browser, and the
        /// user's browser servers, which open that one.
        var inBox: [Entry] = []

        /// Every server for the agent's config: the stand-ins, then those
        /// in the box.
        var entries: [Entry] {
            servers.filter(isServerName).map {
                Entry(name: $0, command: "python3", arguments: standInArguments($0, self))
            } + inBox
        }
    }

    /// One server as an agent's config names it.
    package struct Entry: Equatable, Sendable {
        package var name: String
        package var command: String
        package var arguments: [String]

        /// `command` and `args`, any agent's JSON shape.
        var json: [String: Any] { ["command": command, "args": arguments] }
    }

    private static let listeners = Mutex<[String: Endpoint]>([:])
    private static let desks = Mutex<[String: BoxKeyDesk]>([:])
    /// The stand-in for every server added after the agent started; its
    /// tool list grows when one is.
    package static let laterServer = "rv"
    static let maximumLineBytes = 512

    /// The bridge for `project`, started once; nil when no Mac-only server
    /// of the agent's MCP config is one rv's gateway serves, or the
    /// listener or the rv command is unavailable.
    /// `agent` picks whose MCP config is read (``bridgeable(hostHome:agent:)``).
    /// The listener serves every name any agent of the project asked for;
    /// the endpoint returned names only this agent's. `preferredPort`: the
    /// port the project's warm VM relays (``BoxWarmPorts``), tried first.
    /// `keys`: rv's own server for asking for a key (``BoxKeyDesk``); with
    /// it comes ``laterServer``, for servers added while the agent runs.
    /// `browser`: the box has its own (``BoxBrowser``).
    package static func ensure(
        project: String, hostHome: String, agent: BoxAgentLogin = .claude, preferredPort: Int? = nil,
        keys: BoxKeyDesk? = nil, browser: Bool = false
    ) -> Endpoint? {
        var servers = bridgeable(hostHome: hostHome, agent: agent, project: project)
        var desk: String?
        if let keys {
            // A server of the user's own by one of these names is theirs.
            let taken = Set(servers + configured(agent: agent, hostHome: hostHome).all)
            let ours = [BoxKeyDesk.serverName, laterServer].filter { taken.contains($0) == false }
            servers += ours
            if ours.contains(BoxKeyDesk.serverName) {
                desk = keys.id
                desks.withLock { $0[keys.id] = keys }
            }
        }
        var made = endpoint(project: project, hostHome: hostHome, servers: servers, desk: desk, preferredPort: preferredPort)
        if browser { made?.inBox = inBox(project: project, hostHome: hostHome, agent: agent, beside: servers) }
        return made
    }

    /// What runs in a box that has a browser: rv's `browser` server, and
    /// each browser server the agent's own config or mcp.json names,
    /// opening the box's Chromium instead of one on the Mac.
    static func inBox(project: String, hostHome: String, agent: BoxAgentLogin, beside servers: [String]) -> [Entry] {
        let gone = off(hostHome: hostHome).union(switchedOff(hostHome: hostHome))
        var taken = Set(servers), entries: [Entry] = []
        for server in started(agent: agent, hostHome: hostHome) + governed(hostHome: hostHome)
        where taken.contains(server.name) == false && gone.contains(server.name) == false {
            guard let words = BoxMCPReach.inBoxBrowser(arguments: server.arguments) else { continue }
            taken.insert(server.name)
            entries.append(Entry(name: server.name, command: "npx", arguments: words))
        }
        // A server of the user's own by that name is theirs.
        taken.formUnion(configured(agent: agent, hostHome: hostHome).all)
        if taken.contains(BoxBrowser.serverName) == false {
            entries.append(Entry(
                name: BoxBrowser.serverName, command: "python3", arguments: BoxBrowser.clientArguments(agent: agent.rawValue)))
        }
        return entries
    }

    /// The bridge with rv's own `keys` server alone: the Mac cage starts
    /// the user's servers itself. Nil when the user has a server by that
    /// name, which stays theirs.
    static func ensure(desk keys: BoxKeyDesk, project: String, hostHome: String, agent: BoxAgentLogin) -> Endpoint? {
        guard configured(agent: agent, hostHome: hostHome).all.contains(BoxKeyDesk.serverName) == false else { return nil }
        desks.withLock { $0[keys.id] = keys }
        return endpoint(
            project: project, hostHome: hostHome, servers: [BoxKeyDesk.serverName], desk: keys.id, preferredPort: nil)
    }

    private static func endpoint(
        project: String, hostHome: String, servers: [String], desk: String?, preferredPort: Int?
    ) -> Endpoint? {
        guard servers.isEmpty == false, let rv = rvCommand() else { return nil }
        return listeners.withLock { listeners in
            if var known = listeners[project] {
                known.servers = Array(Set(known.servers).union(servers)).sorted()
                listeners[project] = known
                return Endpoint(port: known.port, token: known.token, servers: servers, desk: desk)
            }
            let token = newToken()
            guard let port = listen(token: token, rv: rv, hostHome: hostHome, project: project, preferredPort: preferredPort)
            else { return nil }
            listeners[project] = Endpoint(port: port, token: token, servers: servers)
            return Endpoint(port: port, token: token, servers: servers, desk: desk)
        }
    }

    /// The launch `desk` served is over.
    static func forget(_ desk: BoxKeyDesk) { desks.withLock { $0[desk.id] = nil } }

    /// The servers rv's gateway config lists that this agent's box does not
    /// run itself, sorted: the Mac-only ones of the agent's own config, and
    /// every one the agent's config does not name (added through another
    /// app, Claude Desktop say, or `rv mcp add`). Chris, 19 Dec 2026: every
    /// Mac-side server reaches every boxed agent. Except, since 23 Dec, the
    /// ones that drive the Mac (``heldBack(hostHome:project:)``).
    /// Servers off in boxes this time are left out (``offFileName``), and
    /// so are the ones the person turned off for everyone: turned on again,
    /// one arrives through ``laterServer``.
    package static func bridgeable(hostHome: String, agent: BoxAgentLogin = .claude, project: String? = nil) -> [String] {
        let own = configured(agent: agent, hostHome: hostHome)
        let macOnly = Set(own.macOnly)
        let named = Set(own.all)
        let held = heldBack(hostHome: hostHome, project: project)
        return governed(hostHome: hostHome).map(\.name).filter {
            isServerName($0) && held.contains($0) == false && (macOnly.contains($0) || named.contains($0) == false)
        }.sorted()
    }

    /// The servers that click and type on the Mac, its screen or a browser
    /// there. A box has a browser of its own, so these stay out until the
    /// person turns one on for this folder's box (`rv mcp <server> on box`).
    package static func heldBack(hostHome: String, project: String?) -> [String] {
        let boxes = readJSON("\(hostHome)/.config/rv/mcp-off.json")?["boxes"] as? [String: [String]]
        let on = Set(project.flatMap { boxes?[$0] } ?? [])
        return governed(hostHome: hostHome).filter { server in
            // One the box runs itself never needs the Mac's browser.
            if BoxMCPReach.inBoxBrowser(arguments: server.arguments) != nil { return true }
            return on.contains(server.name) == false
                && MCPMacControl.drivesMac([server.name, server.command] + server.arguments)
        }.map(\.name).sorted()
    }

    /// The held-back servers a person could turn on for this box: not the
    /// ones that open the box's own browser instead.
    package static func canTurnOn(hostHome: String, project: String?) -> [String] {
        let held = Set(heldBack(hostHome: hostHome, project: project))
        return governed(hostHome: hostHome).filter {
            held.contains($0.name) && BoxMCPReach.inBoxBrowser(arguments: $0.arguments) == nil
        }.map(\.name).sorted()
    }

    /// The servers mcp.json lists that are not off, less rv's own gateway.
    private static func governed(hostHome: String) -> [Entry] {
        let gateway = readJSON("\(hostHome)/.config/rv/mcp.json")
        // rv's own gateway listed as a server (an `rv` entry picked up
        // before 22 Dec 2026) would start itself in every box: never bridged.
        let gone = off(hostHome: hostHome).union(switchedOff(hostHome: hostHome))
        return ((gateway?["servers"] as? [[String: Any]]) ?? []).compactMap { server -> Entry? in
            guard let name = server["name"] as? String, gone.contains(name) == false else { return nil }
            let command = server["command"] as? String ?? ""
            let arguments = server["args"] as? [String] ?? []
            guard RVOwnGatewayLaunch.matches(command: command, arguments: arguments) == false else { return nil }
            return Entry(name: name, command: command, arguments: arguments)
        }
    }

    /// rv's own list (in its config folder) of the servers that are off in
    /// boxes: written by the box start when mcp.json is untrusted, removed
    /// once it is trusted. A bridged server rv's gateway would refuse only
    /// shows as failed in the agent and as on in rv's panel. Only what is
    /// shown changes: the gateway still refuses an untrusted mcp.json if
    /// this list is missing.
    package static let offFileName = "box-mcp-off.json"

    static func off(hostHome: String) -> Set<String> {
        guard let data = FileManager.default.contents(atPath: "\(hostHome)/.config/rv/\(offFileName)"),
            let names = try? JSONDecoder().decode([String].self, from: data)
        else { return [] }
        return Set(names)
    }

    /// The servers off for everyone (`rv mcp <server> off`). An unreadable
    /// list hides nothing here: the gateway reads it again and hides them.
    static func switchedOff(hostHome: String) -> Set<String> {
        Set((readJSON("\(hostHome)/.config/rv/mcp-off.json")?["everyone"] as? [String]) ?? [])
    }

    /// Every server `agent`'s own MCP config names, and the Mac-only ones:
    /// `~/.claude.json`, `~/.codex/config.toml` (`[mcp_servers.<name>]`),
    /// OpenCode's config, Pi's `mcp.json` or Antigravity CLI's
    /// `~/.gemini/config/mcp_config.json`.
    static func configured(agent: BoxAgentLogin, hostHome: String) -> (all: [String], macOnly: [String]) {
        func claudeShaped(_ path: String) -> (all: [String], macOnly: [String]) {
            let object = readJSON("\(hostHome)/\(path)")
            return servers(claude: object)
        }
        switch agent {
        case .claude: return claudeShaped(".claude.json")
        case .agy: return claudeShaped(BoxMCPStandIns.agyConfigPath)
        case .pi: return claudeShaped(BoxPiHome.mcpPath)
        case .opencode:
            var all: Set<String> = []
            var macOnly: Set<String> = []
            for path in [BoxOpenCodeHome.configPath, BoxOpenCodeHome.configJSONCPath] {
                let object = FileManager.default.contents(atPath: "\(hostHome)/\(path)").flatMap(BoxOpenCodeHome.parseObject)
                let found = BoxOpenCodeHome.servers(object)
                all.formUnion(found.all)
                macOnly.formUnion(found.macOnly)
            }
            return (all.filter(isServerName).sorted(), macOnly.filter(isServerName).sorted())
        case .codex:
            guard let data = FileManager.default.contents(atPath: "\(hostHome)/\(CodexConfigFile.path)") else { return ([], []) }
            let text = String(decoding: data, as: UTF8.self)
            return (CodexMCPTables.shapes(CodexMCPTables.joiningValues(text)).keys.filter(isServerName).sorted(),
                    CodexMCPTables.macOnly(text).filter(isServerName).sorted())
        }
    }

    /// The programs `agent`'s own MCP config starts, by server name.
    private static func started(agent: BoxAgentLogin, hostHome: String) -> [Entry] {
        func file(_ path: String) -> Data? { FileManager.default.contents(atPath: "\(hostHome)/\(path)") }
        func claudeShaped(_ path: String) -> [Entry] {
            let servers = readJSON("\(hostHome)/\(path)")?["mcpServers"] as? [String: Any] ?? [:]
            return servers.compactMap { name, raw in
                guard let server = raw as? [String: Any], let command = server["command"] as? String else { return nil }
                return Entry(name: name, command: command, arguments: server["args"] as? [String] ?? [])
            }
        }
        let entries: [Entry]
        switch agent {
        case .claude: entries = claudeShaped(".claude.json")
        case .agy: entries = claudeShaped(BoxMCPStandIns.agyConfigPath)
        case .pi: entries = claudeShaped(BoxPiHome.mcpPath)
        case .opencode:
            entries = [BoxOpenCodeHome.configPath, BoxOpenCodeHome.configJSONCPath].flatMap { path in
                BoxOpenCodeHome.started(file(path).flatMap(BoxOpenCodeHome.parseObject))
            }
        case .codex:
            let text = file(CodexConfigFile.path).map { String(decoding: $0, as: UTF8.self) } ?? ""
            entries = CodexMCPTables.shapes(CodexMCPTables.joiningValues(text)).compactMap { name, shape in
                shape.command.map { Entry(name: name, command: $0, arguments: shape.arguments) }
            }
        }
        return entries.filter { isServerName($0.name) }.sorted { $0.name < $1.name }
    }

    /// A Claude-shaped config's server names, and its Mac-only ones.
    static func servers(claude: [String: Any]?) -> (all: [String], macOnly: [String]) {
        let servers = (claude?["mcpServers"] as? [String: Any]) ?? [:]
        let macOnly = servers.compactMap { name, raw in
            guard let server = raw as? [String: Any], isServerName(name),
                MacOnlyCommand.server(command: server["command"], arguments: server["args"], url: server["url"])
            else { return nil as String? }
            return name
        }
        return (servers.keys.filter(isServerName).sorted(), macOnly.sorted())
    }

    static func standInArguments(_ name: String, _ endpoint: Endpoint) -> [String] {
        let asked = name == BoxKeyDesk.serverName ? endpoint.desk.map(deskName) ?? name : name
        return ["-c", clientScript, String(endpoint.port), endpoint.token, asked]
    }

    /// Claude's command with `--mcp-config <file>` in front of its own
    /// words: `configPath` is the staged ``BoxClaudeMCPConfig`` file (nil
    /// when nothing was staged). After a leading prompt it goes last.
    /// Unchanged for another agent, a housekeeping word (`claude mcp list`),
    /// or a prompt with `--` after it.
    package static func command(_ command: IsolatedCommand, configPath: String?) -> IsolatedCommand {
        guard let config = configPath,
            BoxAgentLaunchStaging.agent(executable: command.executable, arguments: command.arguments) == .claude
        else { return command }
        let start = PathText.lastComponent(command.executable) == "env" ? 1 : 0
        guard command.arguments.count >= start else { return command }
        let rest = command.arguments[start...]
        // The option takes several values, so in front of a prompt it would
        // read the prompt as a config: after the words instead, unless `--`
        // ends the options.
        if let first = rest.first, first.hasPrefix("-") == false {
            guard rest.contains("--") == false, BoxAgentMode.housekeeping(.claude).contains(first) == false
            else { return command }
            return IsolatedCommand(executable: command.executable, arguments: command.arguments + ["--mcp-config", config])
                ?? command
        }
        let arguments = Array(command.arguments[..<start]) + ["--mcp-config", config] + rest
        return IsolatedCommand(executable: command.executable, arguments: arguments) ?? command
    }

    /// The guest half: connect, name the server, then copy stdio both ways.
    static let clientScript = """
        import os, socket, sys, threading
        s = socket.create_connection(("127.0.0.1", int(sys.argv[1])))
        s.sendall(("rv-mcp %s %s\\n" % (sys.argv[2], sys.argv[3])).encode())
        def up():
            while True:
                data = os.read(0, 65536)
                if not data:
                    s.shutdown(socket.SHUT_WR)
                    return
                s.sendall(data)
        threading.Thread(target=up, daemon=True).start()
        while True:
            data = s.recv(65536)
            if not data:
                break
            os.write(1, data)
        """

    // MARK: The Mac half

    private static func newToken() -> String {
        var generator = SystemRandomNumberGenerator()
        return (0..<16).map { _ in String(format: "%02x", UInt8.random(in: 0...255, using: &generator)) }.joined()
    }

    /// Listens on 127.0.0.1 (an ephemeral port) and serves connections on
    /// a thread of their own. The port, or nil.
    private static func listen(token: String, rv: String, hostHome: String, project: String, preferredPort: Int?) -> Int? {
        // A port another program serves (on the wildcard address too) is
        // never taken over: SO_REUSEADDR below would let the bind succeed.
        if let preferredPort = LoopbackProbe.free(preferredPort),
            let port = listen(token: token, rv: rv, hostHome: hostHome, project: project, port: preferredPort)
        {
            return port
        }
        return listen(token: token, rv: rv, hostHome: hostHome, project: project, port: 0)
    }

    private static func listen(token: String, rv: String, hostHome: String, project: String, port: Int) -> Int? {
        #if canImport(Darwin)
        let fd = socket(AF_INET, SOCK_STREAM, 0)
        #else
        let fd = socket(AF_INET, Int32(SOCK_STREAM.rawValue), 0)
        #endif
        guard fd >= 0 else { return nil }
        _ = fcntl(fd, F_SETFD, FD_CLOEXEC)
        // The warm VM's port again after the last run's connections linger
        // in TIME_WAIT. A port another process listens on on 127.0.0.1
        // still fails; one served on the wildcard address is probed first.
        var reuse: Int32 = 1
        _ = setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &reuse, socklen_t(MemoryLayout<Int32>.size))
        var address = sockaddr_in()
        #if canImport(Darwin)
        address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        #endif
        address.sin_family = sa_family_t(AF_INET)
        address.sin_port = UInt16(port).bigEndian
        address.sin_addr.s_addr = inet_addr("127.0.0.1")
        let bound = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        var actual = sockaddr_in()
        var length = socklen_t(MemoryLayout<sockaddr_in>.size)
        guard bound == 0, startListening(fd) == 0, withUnsafeMutablePointer(to: &actual, {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { getsockname(fd, $0, &length) }
        }) == 0 else {
            close(fd)
            return nil
        }
        let thread = Thread {
            while true {
                let client = accept(fd, nil, nil)
                if client < 0 {
                    let code = errno
                    if let pause = acceptPause(after: code) {
                        if pause > 0 { usleep(pause) }
                        continue
                    }
                    // This listener is over: the next `ensure` starts another.
                    if code != EBADF { close(fd) }
                    listeners.withLock { if $0[project]?.token == token { $0[project] = nil } }
                    return
                }
                _ = fcntl(client, F_SETFD, FD_CLOEXEC)
                Thread { serve(client, token: token, rv: rv, hostHome: hostHome, project: project) }.start()
            }
        }
        thread.start()
        return Int(UInt16(bigEndian: actual.sin_port))
    }

    /// How long to wait before the next `accept` after one failed with
    /// `code`, or nil when the listening socket itself is no good. A Mac
    /// short of file handles for a moment is not the end of the bridge.
    static func acceptPause(after code: Int32) -> useconds_t? {
        switch code {
        case EINTR, ECONNABORTED: 0
        case EBADF, ENOTSOCK, EINVAL, EOPNOTSUPP, EFAULT: nil
        default: 100_000
        }
    }

    /// One connection: the opening line, then `rv mcp serve` on the socket.
    private static func serve(_ client: Int32, token: String, rv: String, hostHome: String, project: String) {
        defer { close(client) }
        var timeout = timeval(tv_sec: 5, tv_usec: 0)
        _ = setsockopt(client, SOL_SOCKET, SO_RCVTIMEO, &timeout, socklen_t(MemoryLayout<timeval>.size))
        guard let line = readLine(client),
            let server = acceptedServer(
                line, token: token,
                servers: listeners.withLock { $0[project]?.servers ?? [] } + desks.withLock { $0.keys.map(deskName) })
        else { return }
        timeout = timeval(tv_sec: 0, tv_usec: 0)
        _ = setsockopt(client, SOL_SOCKET, SO_RCVTIMEO, &timeout, socklen_t(MemoryLayout<timeval>.size))
        if let desk = desks.withLock({ desks in desks.values.first { deskName($0.id) == server } }) {
            desk.serve(client)
            return
        }
        let names = listeners.withLock { $0[project]?.servers ?? [] }
        _ = spawnServe(rv: rv, words: serveWords(server, beside: names), socket: client, hostHome: hostHome)
    }

    /// How a box names one launch's key desk to the bridge.
    private static func deskName(_ id: String) -> String { "\(BoxKeyDesk.serverName).\(id)" }

    /// `rv mcp serve`'s words for one stand-in: its server, or for
    /// ``laterServer`` every server but the ones with a stand-in already
    /// (and `rv mcp serve --except` never brings one that drives the Mac).
    static func serveWords(_ server: String, beside names: [String]) -> [String] {
        guard server == laterServer else { return ["--server", server] }
        return names.filter { $0 != laterServer && $0 != BoxKeyDesk.serverName }.flatMap { ["--except", $0] }
            + ["--except", laterServer]
    }

    /// The bridged server named by `rv-mcp <token> <name>`, or nil.
    static func acceptedServer(_ line: String, token: String, servers: [String]) -> String? {
        let parts = line.split(separator: " ", omittingEmptySubsequences: false).map(String.init)
        guard parts.count == 3, parts[0] == "rv-mcp", constantTimeEqual(parts[1], token),
            servers.contains(parts[2])
        else { return nil }
        return parts[2]
    }

    static func constantTimeEqual(_ lhs: String, _ rhs: String) -> Bool {
        let a = Array(lhs.utf8), b = Array(rhs.utf8)
        guard a.count == b.count, a.isEmpty == false else { return false }
        var difference: UInt8 = 0
        for index in a.indices { difference |= a[index] ^ b[index] }
        return difference == 0
    }

    private static func readLine(_ fd: Int32) -> String? {
        var bytes: [UInt8] = []
        var byte: UInt8 = 0
        while bytes.count < maximumLineBytes {
            let count = read(fd, &byte, 1)
            if count < 0, errno == EINTR { continue }
            guard count == 1 else { return nil }
            if byte == UInt8(ascii: "\n") { return String(decoding: bytes, as: UTF8.self) }
            bytes.append(byte)
        }
        return nil
    }

    /// `rv mcp serve <words>` with the socket as its stdin and
    /// stdout, stderr to /dev/null, in its own process group; waits for it.
    private static func spawnServe(rv: String, words: [String], socket: Int32, hostHome: String) -> Int32? {
        #if canImport(Darwin)
        var actions: posix_spawn_file_actions_t?
        var attributes: posix_spawnattr_t?
        #else
        var actions = posix_spawn_file_actions_t()
        var attributes = posix_spawnattr_t()
        #endif
        guard posix_spawn_file_actions_init(&actions) == 0 else { return nil }
        defer { posix_spawn_file_actions_destroy(&actions) }
        guard posix_spawnattr_init(&attributes) == 0 else { return nil }
        defer { posix_spawnattr_destroy(&attributes) }
        _ = posix_spawn_file_actions_adddup2(&actions, socket, 0)
        _ = posix_spawn_file_actions_adddup2(&actions, socket, 1)
        _ = posix_spawn_file_actions_addopen(&actions, 2, "/dev/null", O_WRONLY, 0)
        _ = posix_spawnattr_setflags(&attributes, Int16(POSIX_SPAWN_SETPGROUP))
        _ = posix_spawnattr_setpgroup(&attributes, 0)
        let arguments = [rv, "mcp", "serve"] + words
        var environment = ["PATH=/usr/bin:/bin:/usr/sbin:/sbin", "HOME=\(hostHome)"]
        if let user = ProcessInfo.processInfo.environment["USER"] { environment.append("USER=\(user)") }
        let argv = arguments.map { strdup($0) } + [nil]
        let envp = environment.map { strdup($0) } + [nil]
        defer {
            argv.forEach { free($0) }
            envp.forEach { free($0) }
        }
        var pid: pid_t = 0
        guard posix_spawn(&pid, rv, &actions, &attributes, argv, envp) == 0 else { return nil }
        var status: Int32 = 0
        while waitpid(pid, &status, 0) < 0, errno == EINTR {}
        return status
    }

    /// rv's own CLI next to this program (`rv-cli`, else `rv`), never one
    /// found on PATH or in a workspace.
    private static func rvCommand() -> String? {
        guard let program = Bundle.main.executableURL?.resolvingSymlinksInPath().path, program.hasPrefix("/")
        else { return nil }
        let directory = PathText.deletingLastComponent(program)
        return ["rv-cli", "rv"].map { "\(directory)/\($0)" }.first { access($0, X_OK) == 0 }
    }

    private static func readJSON(_ path: String) -> [String: Any]? {
        guard let data = FileManager.default.contents(atPath: path) else { return nil }
        return (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
    }

    /// Server names that travel in the opening line and the guest's argv.
    static func isServerName(_ name: String) -> Bool {
        (1...64).contains(name.utf8.count)
            && name.utf8.allSatisfy { ($0 >= 0x30 && $0 <= 0x39) || ($0 >= 0x41 && $0 <= 0x5A) || ($0 >= 0x61 && $0 <= 0x7A) || $0 == 0x2D || $0 == 0x5F || $0 == 0x2E }
    }
}

/// `listen(2)`, named apart from `BoxMCPBridge.listen`.
private func startListening(_ fd: Int32) -> Int32 { listen(fd, 16) }
