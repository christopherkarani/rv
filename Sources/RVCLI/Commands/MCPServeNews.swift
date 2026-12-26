#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif
import Foundation
import RVDomain
import RVIsolation
import RVMCP
import RVSecrets

/// What a running `rv mcp serve` picks up without a restart (Chris, 21 Dec
/// 2026: a new server reaches agents that are already running): a server
/// added or changed in mcp.json, one turned on or off, a key put in or
/// swapped, and one that could not start earlier and now may. mcp.json is
/// read again only when a file changed, and nothing from it is used until
/// rv's signature on those bytes verifies; until then the running servers
/// stay exactly as they are.
struct MCPServeNews: Sendable {
    /// What a relaunch of a server is planned from.
    struct Current: Sendable {
        var configuration: MCPConfiguration
        var secrets: SecretsConfiguration
    }

    typealias Plan = @Sendable (_ server: String, _ current: Current) -> Result<(MCPGatewayCore.Upstream, MCPUpstreamConnection), MCPLaunchError>

    /// First wait before a server that would not start is tried again; it
    /// doubles up to `longestRetry`.
    static let firstRetry: TimeInterval = 60
    static let longestRetry: TimeInterval = 600

    fileprivate struct State: Sendable {
        var current: Current
        var stamp: [String]
        var switches: MCPSwitches
        /// Servers this serve has, up or down.
        var known: Set<String>
        /// Those among them that never started: a key was missing, say.
        var waiting: Set<String> = []
        var retries: [String: (at: Date, wait: TimeInterval)] = [:]
        var swapped: [String: String]
        var health: [String: MCPServerHealth] = [:]
        /// When the person last took a server's new wording.
        var wordingTaken: [String: Date]
    }

    private let environment: MCPEnvironment
    private let plan: Plan
    private let state: Locked<State>
    private let dockerIsUp: @Sendable () -> Bool
    /// The servers an entry for named ones follows; nil for all of them. It
    /// loses, regains and relaunches those, and never picks up another.
    private let only: Set<String>?
    /// Servers this entry never picks up.
    private let leavingOut: @Sendable (MCPServerDefinition) -> Bool

    init(
        current: Current, serving: Set<String>, only: Set<String>? = nil,
        leavingOut: @escaping @Sendable (MCPServerDefinition) -> Bool = { _ in false }, environment: MCPEnvironment, plan: @escaping Plan,
        dockerIsUp: @escaping @Sendable () -> Bool = MCPDocker.isUp
    ) {
        self.environment = environment
        self.plan = plan
        self.dockerIsUp = dockerIsUp
        self.only = only
        self.leavingOut = leavingOut
        let directory = environment.configDirectory
        state = Locked(State(
            current: current, stamp: Self.stamp(directory),
            switches: MCPSwitches.load(configDirectory: directory) ?? MCPSwitches(), known: serving,
            swapped: KeySwaps.load(configDirectory: directory),
            wordingTaken: MCPAcceptedTools(configDirectory: directory).contents().since))
    }

    var current: Current { state.withLock { $0.current } }

    func isOff(_ server: String, client: String?) -> Bool {
        state.withLock { $0.switches.isOff(server, for: client) }
    }

    /// `health`: how the gateway finds each server now. Kept for `rv mcp`.
    func look(_ health: [String: MCPServerHealth], now: Date = Date()) -> MCPGatewayRuntime.News {
        let down = Set(health.filter { $0.value != .up }.keys)
        let isNews = state.withLock { state in
            defer { state.health = health }
            return state.health != health
        }
        // A server that was removed is not a broken one.
        let listed = current.configuration
        if isNews {
            MCPHealthFile(configDirectory: environment.configDirectory).note(health.filter { listed.server(named: $0.key) != nil })
        }
        var news = MCPGatewayRuntime.News()
        let directory = environment.configDirectory
        let stamp = Self.stamp(directory)
        let changed = state.withLock { state in
            defer { state.stamp = stamp }
            return state.stamp != stamp
        }
        var touched = Set<String>()
        if changed {
            if let switches = MCPSwitches.load(configDirectory: directory) {
                news.switched = state.withLock { state in
                    defer { state.switches = switches }
                    return state.switches != switches
                }
            }
            // The gateway writes this file too, as it first sees each tool:
            // only a later date on a server it knew is the person's doing.
            let wording = MCPAcceptedTools(configDirectory: directory).contents()
            let taken = state.withLock { state in
                defer { state.wordingTaken = wording.since }
                return state.wordingTaken.contains { server, taken in wording.since[server].map { $0 > taken } ?? false }
            }
            if taken {
                news.accepted = wording.accepted
                news.switched = true
            }
            touched = takeConfiguration(&news)
        }
        let (current, switches, known, waiting) = state.withLock { ($0.current, $0.switches, $0.known, $0.waiting) }
        for server in current.configuration.servers where only?.contains(server.name) != false && leavingOut(server) == false {
            let name = server.name
            guard current.configuration.isBlocked(name) == false, switches.everyone.contains(name) == false else { continue }
            let isNew = known.contains(name) == false
            guard isNew || ((down.contains(name) || waiting.contains(name)) && (touched.contains(name) || due(server, now: now))) else { continue }
            switch plan(name, current) {
            case .success(let planned):
                news.joining.append(planned)
                state.withLock { state in
                    state.known.insert(name)
                    state.waiting.remove(name)
                }
            case .failure: postpone(name, now: now)
            }
        }
        return news
    }

    /// Reads mcp.json and the keys again. Returns the servers whose setup
    /// or key is not what it was. When the bytes do not verify, the stamp
    /// is forgotten so the next look reads them again: rv writes the file
    /// first and its signature a moment later.
    private func takeConfiguration(_ news: inout MCPGatewayRuntime.News) -> Set<String> {
        guard case .success(let bound) = MCPRun.boundConfiguration(environment), bound.integrity.isTrusted,
            case .success(let secrets) = SecretsConfiguration.load(configDirectory: environment.configDirectory)
        else {
            state.withLock { $0.stamp = [] }
            return []
        }
        let swapped = KeySwaps.load(configDirectory: environment.configDirectory)
        return state.withLock { $0.take(bound.configuration, secrets: secrets, swapped: swapped, news: &news) }
    }

    /// Whether a server that is down is tried again now. One that runs
    /// through Docker waits for Docker and then starts at once.
    private func due(_ server: MCPServerDefinition, now: Date) -> Bool {
        if server.remote == nil, PathText.lastComponent(server.command) == "docker" {
            guard dockerIsUp() else { return false }
        }
        return state.withLock { $0.due(server.name, now: now) }
    }

    private func postpone(_ name: String, now: Date) {
        state.withLock { state in
            // Known from here on, so it is tried when due and not every look.
            state.known.insert(name)
            state.waiting.insert(name)
            if state.retries[name] == nil { state.retries[name] = (now.addingTimeInterval(Self.firstRetry), Self.firstRetry) }
        }
    }

    /// Size, time and inode of each file that matters; cheap enough to ask
    /// every couple of seconds.
    static func stamp(_ configDirectory: URL) -> [String] {
        [MCPConfiguration.fileName, SecretsConfiguration.fileName, MCPSwitches.fileName, KeySwaps.fileName, MCPAcceptedTools.fileName].map { name in
            var info = stat()
            guard lstat(configDirectory.appendingPathComponent(name).path, &info) == 0 else { return "none" }
            #if canImport(Darwin)
            let time = info.st_mtimespec
            #else
            let time = info.st_mtim
            #endif
            return "\(info.st_ino).\(info.st_size).\(time.tv_sec).\(time.tv_nsec)"
        }
    }
}

extension MCPServerDefinition {
    /// Every key of rv's this server is given, by name.
    var keyNames: [String] {
        Array(secrets.values) + placeholders + (remote?.secretNames ?? [])
    }
}

/// Whether Docker's own socket answers here. Nothing is sent.
enum MCPDocker {
    static let isUp: @Sendable () -> Bool = {
        let own = CLIProcess.home().map { ["\($0.rawValue)/.docker/run/docker.sock"] } ?? []
        return (own + ["/var/run/docker.sock"]).contains { if case .serving = RvdInstanceProbe.probeSocket($0) { true } else { false } }
    }
}

extension MCPServeNews.State {
    /// Takes the configuration just read: the servers whose setup or key
    /// changed, with the renewed and gone ones added to `news`.
    mutating func take(
        _ next: MCPConfiguration, secrets: SecretsConfiguration, swapped: [String: String],
        news: inout MCPGatewayRuntime.News
    ) -> Set<String> {
        let old = current
        var touched = Set<String>()
        for server in next.servers {
            let rekeyed = server.keyNames.contains { name in
                self.swapped[name] != swapped[name] || old.secrets.secret(named: name) != secrets.secret(named: name)
            }
            if old.configuration.server(named: server.name) != server || rekeyed { touched.insert(server.name) }
            if rekeyed { news.renewed.append(server.name) }
        }
        news.gone = known.filter { next.server(named: $0) == nil }.sorted()
        known.subtract(news.gone)
        waiting.subtract(news.gone)
        if MCPRun.sameStoredConfiguration(old.configuration, next) == false { news.configuration = next }
        current = MCPServeNews.Current(configuration: next, secrets: secrets)
        self.swapped = swapped
        return touched
    }

    /// Whether a down server is tried again now; the wait doubles each time.
    mutating func due(_ name: String, now: Date) -> Bool {
        guard let retry = retries[name] else {
            retries[name] = (now.addingTimeInterval(MCPServeNews.firstRetry), MCPServeNews.firstRetry)
            return false
        }
        guard now >= retry.at else { return false }
        let wait = min(retry.wait * 2, MCPServeNews.longestRetry)
        retries[name] = (now.addingTimeInterval(wait), wait)
        return true
    }
}
