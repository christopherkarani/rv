import Foundation

/// rvd's look at the apps' MCP lists: an entry that asks rv for a server
/// mcp.json no longer has can't start, and the app only shows it as
/// failed. Told once per server, with the command that puts it back.
public struct MCPSetupWatch: Sendable {
    /// Two looks in a row must agree, so a server being added or removed
    /// is never news; both fit in a minute.
    public static let interval = 25

    var home: URL
    var configDirectory: URL
    var environment: [String: String]
    var rvExecutable: String
    var read: @Sendable (URL) -> MCPInventory.HostFile = MCPInventory.readFile
    private var suspects = Set<String>()

    public init(home: URL, configDirectory: URL, environment: [String: String], rvExecutable: String) {
        self.home = home
        self.configDirectory = configDirectory
        self.environment = environment
        self.rvExecutable = rvExecutable
    }

    /// The one notification to post, or nil when there is no news.
    public mutating func look() -> String? {
        guard case .success(let configuration) = MCPConfiguration.load(configDirectory: configDirectory) else { return nil }
        var apps: [String: String] = [:]
        for entry in entries() where MCPRepair.broken([entry], configuration: configuration, rvExecutable: rvExecutable).isEmpty == false {
            guard entry.isDisabled == false, let server = entry.governedServer else { continue }
            apps[server] = apps[server] ?? entry.host.displayName
        }
        let broken = Set(apps.keys)
        let sure = broken.intersection(suspects)
        suspects = broken
        // Not sure yet of a new one: keep what is known until the next look.
        guard sure == broken else { return nil }
        let new = MCPHealthFile(configDirectory: configDirectory).missing(broken)
        guard let first = new.first, let app = apps[first] else { return nil }
        return Self.text(first, app: app, count: new.count)
    }

    static func text(_ server: String, app: String, count: Int) -> String {
        count == 1
            ? "\(app) can't start \(MCPDisplayedText.field(server)): its setup is missing. Run rv mcp fix"
            : "\(count) MCP servers can't start: their setups are missing. Run rv mcp fix"
    }

    /// Only files that launch rv are parsed: this runs all day, and some
    /// apps keep megabytes beside their servers.
    private func entries() -> [MCPHostEntry] {
        MCPHostFile.all(home: home, project: nil, environment: environment).flatMap { file -> [MCPHostEntry] in
            guard case .data(let data) = read(file.path), data.range(of: Data("serve".utf8)) != nil,
                case .success(let found) = MCPInventory.entries(in: data, file: file)
            else { return [] }
            return found
        }
    }
}
