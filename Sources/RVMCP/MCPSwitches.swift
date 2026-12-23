import Foundation
import RVDomain
import RVFileStore

extension MCPServerDefinition {
    /// Clicks and types on this Mac, its screen or a browser on it: off in
    /// boxes until the person turns it on for one (`MCPMacControl`).
    public var drivesMac: Bool { MCPMacControl.drivesMac([name, command] + args) }
}

/// Which servers the person turned off, for everyone or for one app
/// (`rv mcp playwright off codex`). `~/.config/rv/mcp-off.json` (0600),
/// unsigned: it only takes servers away. What a server may do at all stays
/// in the signed mcp.json, so an edit here can at most show an agent a
/// server its owner already approved for the others. A running gateway
/// reads it again when it changes.
///
/// It also holds the one thing that starts off: a server that drives this
/// Mac's screen or browser (`MCPMacControl`) reaches a box only once it is
/// turned on for that box's folder (`rv mcp open-computer-use on box`).
public struct MCPSwitches: Sendable, Equatable {
    public static let fileName = "mcp-off.json"
    static let maximumBytes = 256 * 1024

    /// Off for every app and box.
    public var everyone: Set<String> = []
    /// App (`MCPClientName` word) → servers off for it alone.
    public var apps: [String: Set<String>] = [:]
    /// Project folder → servers driving this Mac that its box may use.
    public var boxes: [String: Set<String>] = [:]

    public init(everyone: Set<String> = [], apps: [String: Set<String>] = [:], boxes: [String: Set<String>] = [:]) {
        self.everyone = everyone
        self.apps = apps
        self.boxes = boxes
    }

    /// Lets `project`'s box use `server`, or takes it away again.
    public mutating func set(_ server: String, on: Bool, inBoxOf project: String) {
        if on { boxes[project, default: []].insert(server) } else { boxes[project]?.remove(server) }
        boxes = boxes.filter { $0.value.isEmpty == false }
    }

    public func isOff(_ server: String, for client: String?) -> Bool {
        everyone.contains(server) || client.map { apps[$0]?.contains(server) == true } ?? false
    }

    /// The apps `server` is off for on their own, in order.
    public func appsOff(_ server: String) -> [String] {
        apps.filter { $0.value.contains(server) }.keys.sorted()
    }

    /// Turns `server` on or off for `app`, or for everyone when nil. On for
    /// everyone also clears each app's own switch.
    public mutating func set(_ server: String, off: Bool, for app: String?) {
        if let app {
            if off { apps[app, default: []].insert(server) } else { apps[app]?.remove(server) }
        } else if off {
            everyone.insert(server)
        } else {
            everyone.remove(server)
            for key in apps.keys { apps[key]?.remove(server) }
        }
        apps = apps.filter { $0.value.isEmpty == false }
    }

    public static func fileURL(_ configDirectory: URL) -> URL {
        configDirectory.appendingPathComponent(fileName, isDirectory: false)
    }

    /// What the file says; nil when it is there and cannot be read, so the
    /// caller keeps what it knew.
    public static func load(configDirectory: URL) -> MCPSwitches? {
        switch OwnerOnlyFile.read(fileURL(configDirectory), maximumBytes: maximumBytes) {
        case .failure: return nil
        case .success(nil): return MCPSwitches()
        case .success(let data?):
            guard let root = try? JSONValue.parse(data), let apps = root["apps"]?.objectValue else { return nil }
            return MCPSwitches(
                everyone: names(root["everyone"]),
                apps: Dictionary(uniqueKeysWithValues: apps.keys.map { ($0, names(apps[$0])) }),
                boxes: root["boxes"]?.objectValue.map { boxes in
                    Dictionary(uniqueKeysWithValues: boxes.keys.map { ($0, names(boxes[$0])) })
                } ?? [:])
        }
    }

    /// Reads, changes and writes the file under its lock. False when it
    /// could not be read or written.
    public static func update(configDirectory: URL, _ change: (inout MCPSwitches) -> Void) -> Bool {
        MCPFileLock.hold(configDirectory: configDirectory, name: ".mcp-off.lock", timeout: 5) {
            guard var switches = load(configDirectory: configDirectory) else { return false }
            let before = switches
            change(&switches)
            guard switches != before else { return true }
            var apps = JSONObject()
            for (app, servers) in switches.apps.sorted(by: { $0.key < $1.key }) { apps[app] = encoded(servers) }
            var boxes = JSONObject()
            for (project, servers) in switches.boxes.sorted(by: { $0.key < $1.key }) { boxes[project] = encoded(servers) }
            let body = JSONValue.object([
                "version": .int(1), "everyone": encoded(switches.everyone), "apps": .object(apps), "boxes": .object(boxes),
            ])
            return OwnerOnlyFile.write(Data((body.compactText + "\n").utf8), to: fileURL(configDirectory))
        } ?? false
    }

    private static func encoded(_ names: Set<String>) -> JSONValue { .array(names.sorted().map(JSONValue.string)) }

    private static func names(_ value: JSONValue?) -> Set<String> {
        Set((value?.arrayValue ?? []).compactMap(\.stringValue))
    }
}
