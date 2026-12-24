import Foundation
import RVDomain
import RVIsolation
import RVMCP
import RVPolicy
import RVSecrets
import RVTheme

/// Who depends on a set of kept keys, by name: the agents calling with
/// them now, the projects whose list has them, the MCP servers that need
/// them, and the agents that would have to sign in again. What `rv keys
/// remove` says before it asks, and a key's page under "Needed by".
struct KeyUsers: Equatable, Sendable {
    /// Agents that made a call in the last few minutes.
    var now: [String] = []
    /// The one open project they are in, when there is only one.
    var place: String?
    var projects: [String] = []
    var servers: [String] = []
    /// `codex`: agents that sign in with it and have no other login.
    var signIns: [String] = []
    /// `git, gh and the API`: what every box uses it for.
    var boxes: String?

    var isEmpty: Bool { self == KeyUsers() }

    /// A call this recent is still going on, as far as a person cares.
    static let recent: TimeInterval = 10 * 60

    struct Around: Sendable {
        /// Folders with a box open now.
        var openBoxes: [String] = []
        /// Server name and the keys it needs.
        var servers: [(name: String, keys: Set<String>)] = []
        var codexAccount: CodexChatGPTLogin.Account?
    }

    static func read(
        _ mine: [SecretDefinition], service: KeyService, all: [SecretDefinition], use: KeyUse, projects: KeyProjects,
        around: Around, now: Date
    ) -> KeyUsers {
        let names = Set(mine.map { KeyPair.base($0.name) })
        var users = KeyUsers()
        let calling = mine.map { use[$0.name] }.filter { $0.last.map { now.timeIntervalSince($0) < recent } ?? false }
        users.now = MCPFixText.unique(calling.compactMap(\.lastBy).map(KeysBoard.field))
        let paths = projects.paths(using: names)
        let open = paths.filter(around.openBoxes.contains)
        if open.count == 1, let path = open.first { users.place = KeysBoard.field(URL(fileURLWithPath: path).lastPathComponent) }
        // The live key beside a test one is nobody's until a project is given it.
        let onlyLive = mine.allSatisfy { KeyPair.isLive($0.name) } && all.contains { names.contains($0.name) }
        if onlyLive {
            users.projects = projects.projects.filter { $0.value.live.contains(where: names.contains) }.keys.sorted()
                .map { KeysBoard.field(URL(fileURLWithPath: $0).lastPathComponent) }
        } else {
            users.projects = projects.using(names)
            users.servers = around.servers.filter { $0.keys.isDisjoint(with: names) == false }.map { KeysBoard.field($0.name) }
        }
        if service.id == "github", let note = KeyBook.note(service, kept: mine.map(\.name)) {
            users.boxes = note.replacingOccurrences(of: " only", with: "")
        }
        let before = SecretsConfiguration(secrets: all)
        let gone = Set(mine.map(\.name))
        let after = SecretsConfiguration(secrets: all.filter { gone.contains($0.name) == false })
        users.signIns = [BoxAgentLogin.codex, .agy, .opencode].filter { agent in
            BoxAgentHeldLogin.held(agent, configuration: before, codexAccount: around.codexAccount) != nil
                && BoxAgentHeldLogin.held(agent, configuration: after, codexAccount: around.codexAccount) == nil
        }.map(\.rawValue)
        return users
    }

    /// One line each, the most pressing first: `claude is using it now  in shop`.
    func lines(ink: Ink) -> [String] {
        var lines: [String] = []
        if now.isEmpty == false {
            lines.append(
                "\(MCPAdoptText.spelledList(now)) \(now.count == 1 ? "is" : "are") using it now"
                    + (place.map { "  " + ink.detail("in \($0)") } ?? ""))
        }
        if let boxes { lines.append("\(boxes) in every box \(boxes.contains(" and ") ? "use" : "uses") it") }
        if projects.isEmpty == false { lines.append("\(Self.some(projects)) \(projects.count == 1 ? "lists" : "list") it") }
        if servers.isEmpty == false {
            lines.append("the \(Self.some(servers)) MCP server\(servers.count == 1 ? " needs" : "s need") it")
        }
        for agent in signIns { lines.append("rv \(agent) will ask you to sign in again") }
        return lines
    }

    /// `shop, landing` and `the stripe MCP server`, for a key's page.
    func neededBy(ink: Ink) -> String? {
        var parts: [String] = []
        if boxes != nil { parts.append("every box") }
        if projects.isEmpty == false {
            parts.append(projects.prefix(4).joined(separator: ", ") + (projects.count > 4 ? " +\(projects.count - 4)" : ""))
        }
        parts += signIns.map { "rv \($0)" }
        if servers.isEmpty == false { parts.append("the \(Self.some(servers)) MCP server\(servers.count == 1 ? "" : "s")") }
        guard let first = parts.first else { return nil }
        return first + parts.dropFirst().map { ink.detail(" · \($0)") }.joined()
    }

    private static func some(_ names: [String]) -> String {
        names.count <= 3 ? MCPAdoptText.spelledList(names) : "\(names[0]), \(names[1]) and \(names.count - 2) more"
    }
}

extension KeyUsers.Around {
    static func live(home: HomeDirectory, configDirectory: URL) -> KeyUsers.Around {
        KeyUsers.Around(
            openBoxes: MCPAddServerRun.openBoxes(home), servers: servers(configDirectory),
            codexAccount: CodexChatGPTLogin.storedAccount(configDirectory: configDirectory))
    }

    static func servers(_ configDirectory: URL) -> [(name: String, keys: Set<String>)] {
        guard case .success(let configuration) = MCPConfiguration.load(configDirectory: configDirectory) else { return [] }
        return configuration.servers.map { ($0.name, Set($0.secrets.values).union($0.placeholders).union($0.remote?.secretNames ?? [])) }
    }
}
