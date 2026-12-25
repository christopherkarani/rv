import Foundation
import RVDomain

/// Everything rv put on this Mac outside its own folder, grouped the way
/// `rv uninstall` takes it back (bold pass B4/B5): newest first, each
/// group one step, the count in the header falling to 0. The same count
/// ends a fresh install (`rv put 22 things on this Mac and can take every
/// one back`), so the promise and the uninstall read one list.
///
/// The list is read from what rv's own records already say (the bin
/// manifest, `mcp-setup.json`, the hook files, the LaunchAgents, the
/// tagged PATH line, the box records) plus ``InstallRecord``, where any
/// write that no other record covers is added as it happens.
struct TakeBackPlan: Equatable, Sendable {
    /// Uninstall's order: what the person would miss first comes home first.
    enum Group: Int, CaseIterable, Sendable {
        /// A box's folder rv set aside, or a box that never closed.
        case parked
        /// MCP servers `rv mcp add` pointed at rv's gateway.
        case mcp
        /// rv's hook in each agent.
        case agents
        /// LaunchAgents (or systemd units): rvd, judge, keeper, agent watch.
        case services
        /// rv's binaries, RVApprovals.app, rv's skill files.
        case files
        /// Anything ``InstallRecord`` holds that no other group names.
        case other
        /// The tagged PATH line in a shell file.
        case pathLine
    }

    struct Item: Equatable, Sendable {
        var group: Group
        /// What is taken back: a path, a server name, a box's folder.
        var target: String
        /// The word a person reads for it (`Claude`, `rvd`, `~/code/app`).
        var label: String
    }

    var items: [Item]

    var count: Int { items.count }

    func items(in group: Group) -> [Item] { items.filter { $0.group == group } }

    /// Groups that have something, in uninstall's order.
    var groups: [Group] { Group.allCases.filter { group in items.contains { $0.group == group } } }

    /// What is left once `done` groups are taken back.
    func left(after done: Set<Group>) -> Int { items.filter { done.contains($0.group) == false }.count }
}

/// What the live Mac says, read once; `TakeBackPlan.make` is pure over it.
struct TakeBackInputs: Equatable, Sendable {
    /// A target and the word a person reads for it.
    struct Named: Equatable, Sendable {
        var target: String
        var label: String
    }

    /// Boxes that did not end, and `.rv-saved-*` folders, by folder.
    var parked: [String] = []
    /// Adopted MCP entries: server name and the app (host) it belongs to.
    var mcp: [Named] = []
    /// Agents whose hook rv wrote, by display name.
    var agents: [String] = []
    /// rv's service files that exist, with the word for each.
    var services: [Named] = []
    /// rv's files outside its config dir that exist.
    var files: [String] = []
    /// Shell files that hold rv's tagged PATH line.
    var pathLines: [String] = []
    /// ``InstallRecord`` entries no group above names.
    var recorded: [InstallRecord.Entry] = []
}

extension TakeBackPlan {
    static func make(_ inputs: TakeBackInputs) -> TakeBackPlan {
        var items: [Item] = []
        items += inputs.parked.map { Item(group: .parked, target: $0, label: $0) }
        items += inputs.mcp.map { Item(group: .mcp, target: $0.target, label: $0.label) }
        items += inputs.agents.map { Item(group: .agents, target: $0, label: $0) }
        items += inputs.services.map { Item(group: .services, target: $0.target, label: $0.label) }
        items += inputs.files.map { Item(group: .files, target: $0, label: $0) }
        let named = Set(items.map(\.target) + inputs.pathLines)
        items += inputs.recorded.filter { named.contains($0.target) == false }
            .map { Item(group: .other, target: $0.target, label: $0.label) }
        items += inputs.pathLines.map { Item(group: .pathLine, target: $0, label: $0) }
        return TakeBackPlan(items: items)
    }
}

/// The record of writes rv makes outside its own folder that no other
/// record already names (a Keychain item, a pre-commit block, a file a
/// command adds later). Owner-only JSON in rv's config dir; a write adds
/// its entry before it happens, and uninstall takes each back. An entry
/// whose target is gone by uninstall time just counts down.
enum InstallRecord {
    static let fileName = "install-record.json"
    /// A git `pre-commit` file with rv's block in it.
    static let gitHookKind = "git-hook"

    struct Entry: Codable, Equatable, Sendable {
        /// `file`, `keychain`, `git-hook`: how uninstall takes it back.
        var kind: String
        var target: String
        var label: String
        var at: Date
    }

    struct Contents: Codable, Equatable, Sendable {
        /// When rv was first installed on this Mac (kept across upgrades,
        /// and across an uninstall that keeps rv's data).
        var since: Date?
        var entries: [Entry] = []
    }

    static func path(configDirectory: String) -> String { configDirectory + "/" + fileName }

    static func read(configDirectory: String) -> Contents {
        guard let data = FileManager.default.contents(atPath: path(configDirectory: configDirectory)),
              let contents = try? decoder.decode(Contents.self, from: data)
        else { return Contents() }
        return contents
    }

    /// Adds `entry` (once per target) and sets `since` on the first write.
    /// Best effort: a record that cannot be written never stops the write
    /// it describes; uninstall still finds what the other records name.
    @discardableResult
    static func add(_ entry: Entry?, configDirectory: String, now: Date = Date()) -> Bool {
        var contents = read(configDirectory: configDirectory)
        if contents.since == nil { contents.since = now }
        if let entry, contents.entries.contains(where: { $0.target == entry.target && $0.kind == entry.kind }) == false {
            contents.entries.append(entry)
        }
        return write(contents, configDirectory: configDirectory)
    }

    /// Takes `target`'s entry out (it was taken back).
    static func remove(target: String, configDirectory: String) {
        var contents = read(configDirectory: configDirectory)
        let before = contents.entries.count
        contents.entries.removeAll { $0.target == target }
        if contents.entries.count != before { write(contents, configDirectory: configDirectory) }
    }

    @discardableResult
    static func write(_ contents: Contents, configDirectory: String) -> Bool {
        guard let data = try? encoder.encode(contents) else { return false }
        let manager = FileManager.default
        try? manager.createDirectory(
            atPath: configDirectory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let url = URL(fileURLWithPath: path(configDirectory: configDirectory))
        guard (try? data.write(to: url, options: .atomic)) != nil else { return false }
        try? manager.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
        return true
    }

    private static var encoder: JSONEncoder {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        return encoder
    }

    private static var decoder: JSONDecoder {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return decoder
    }
}
