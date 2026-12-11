import Foundation
import RVDomain

/// The agents rv guarded when setup last finished, so the next run can tell
/// a hook that was lost (recorded, the agent still installed, rv's hook now
/// gone) from one that was never set up. rv's own state, not the person's:
/// `~/.config/rv/guarded-agents.json`, written by setup, removed by
/// uninstall. Unreadable or missing reads as no record (nothing is called
/// lost), never as a reason to write anything.
struct GuardedAgents: Equatable, Sendable, Codable {
    static let fileName = "guarded-agents.json"

    var agents: [String]

    var hosts: Set<HookHost> {
        Set(agents.compactMap(HookHost.init(rawValue:)))
    }

    init(_ hosts: Set<HookHost>) {
        agents = hosts.map(\.rawValue).sorted()
    }

    static func path(layout: OwnedPaths) -> String {
        layout.configDirectory + "/" + fileName
    }

    static func read(layout: OwnedPaths, files: FileOps) -> GuardedAgents? {
        let path = path(layout: layout)
        guard files.isSymbolicLink(path) == false, let data = files.readData(path) else { return nil }
        return try? JSONDecoder().decode(GuardedAgents.self, from: data)
    }

    /// Best effort: a record that cannot be written only means the next run
    /// cannot name a lost hook; it never fails setup.
    static func write(_ hosts: Set<HookHost>, layout: OwnedPaths, files: FileOps) {
        let path = path(layout: layout)
        guard files.isSymbolicLink(path) == false else { return }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        guard let data = try? encoder.encode(GuardedAgents(hosts)) else { return }
        guard (try? files.createDirectory(atPath: layout.configDirectory)) != nil else { return }
        try? (data + Data("\n".utf8)).write(to: URL(fileURLWithPath: path), options: .atomic)
    }
}
