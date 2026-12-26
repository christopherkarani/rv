import Foundation
import RVDomain
import RVIsolation
import RVMCP
import RVPolicy
import RVSecrets
import RVTheme

/// What rv's screens say about one MCP server, so the list, its own page
/// and removing it say the same thing.
enum MCPServerFacts {
    /// `claude used it 9 times today, last at 14:02.`, `claude used it 33
    /// times today, codex 8.`, `claude last used it on Saturday.`
    static func used(_ activity: MCPActivity.Server, isOff: Bool, now: Date, calendar: Calendar = .current) -> String {
        guard let last = activity.last else { return isOff ? "Nobody can use it while it's off." : "Nobody used it this week." }
        if activity.today > 0 {
            let time = "last at \(clock(last.time, calendar: calendar))"
            guard let most = activity.agentsToday.first else {
                return "It was used \(times(activity.today)) today, \(time)."
            }
            let others = activity.agentsToday.dropFirst().prefix(3).map { "\(MCPDisplayedText.field($0.name)) \($0.calls)" }
            return "\(MCPDisplayedText.field(most.name)) used it \(times(most.calls)) today, "
                + (others.isEmpty ? time : others.joined(separator: ", ")) + "."
        }
        let day = KeysGlance.day(last.time, now: now, calendar: calendar)
        let when = day == "yesterday" ? day : "on \(day)"
        return last.agent.map { "\(MCPDisplayedText.field($0)) last used it \(when)." } ?? "It was last used \(when)."
    }

    static func times(_ count: Int) -> String { count == 1 ? "once" : count == 2 ? "twice" : "\(count) times" }

    static func clock(_ date: Date, calendar: Calendar = .current) -> String {
        let parts = calendar.dateComponents([.hour, .minute], from: date)
        return String(format: "%02d:%02d", parts.hour ?? 0, parts.minute ?? 0)
    }

    // MARK: Who has it

    /// The apps that hold rv's one entry, and so every server that is on.
    static func apps(_ rows: [MCPInventoryReport.Row]) -> [MCPHost] {
        MCPHost.allCases.filter { host in rows.contains { $0.servesAll && $0.host == host.rawValue } }
    }

    /// The apps that run this server alone through rv, beside those.
    static func apps(_ rows: [MCPInventoryReport.Row], serving server: String) -> [MCPHost] {
        let alone = Set(rows.filter { $0.governedServer == server }.map(\.host))
        let all = apps(rows)
        return MCPHost.allCases.filter { all.contains($0) || alone.contains($0.rawValue) }
    }

    /// `claude · codex · cursor · 4 more`.
    static func names(_ hosts: [MCPHost]) -> String? {
        guard hosts.isEmpty == false else { return nil }
        // The three people know first, then rv's own order.
        let first: [MCPHost] = [.claudeCode, .codex, .cursor]
        let hosts = first.filter(hosts.contains) + hosts.filter { first.contains($0) == false }
        let words = hosts.prefix(3).map(MCPAddServerText.word)
        return (words + (hosts.count > 3 ? ["\(hosts.count - 3) more"] : [])).joined(separator: " · ")
    }

    /// `the box in ~/shop`, or `2 boxes`.
    static func boxes(_ folders: [String], home: URL) -> String? {
        switch folders.count {
        case 0: nil
        case 1: "the box in \(MCPDisplayedText.field(MCPReview.abbreviate(folders[0], home: home)))"
        default: "\(folders.count) boxes"
        }
    }

    // MARK: Keys and sign-in

    /// The services whose keys the server is given, each once.
    static func keys(_ server: MCPServerDefinition) -> [KeyService] {
        var seen = Set<String>()
        return server.keyNames.sorted().map { KeyBook.service(named: $0) }.filter { seen.insert($0.id).inserted }
    }
}
