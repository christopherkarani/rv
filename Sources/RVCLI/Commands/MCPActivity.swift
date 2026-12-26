import Foundation
import RVHistory
import RVMCP

/// What each MCP server did this week, from the calls the gateway already
/// logs (`mcp.call`). A call counts once, when it went to the server: the
/// `forward` record, never its answer or a call rv refused.
struct MCPActivity: Equatable, Sendable {
    struct Server: Equatable, Sendable {
        /// Seven days, today last.
        var days = [Int](repeating: 0, count: 7)
        /// Today's calls by app (`claude`), most first. Apps that did not
        /// say who they are count in `today` alone.
        var agentsToday: [(name: String, calls: Int)] = []
        /// Today's calls by tool, most first.
        var toolsToday: [(name: String, calls: Int)] = []
        /// The apps that used it this week, most first.
        var agentsThisWeek: [String] = []
        var last: Last?
        /// The newest call it has not answered yet.
        var running: Last?

        var today: Int { days.last ?? 0 }
        var week: Int { days.reduce(0, +) }

        static func == (lhs: Server, rhs: Server) -> Bool {
            lhs.days == rhs.days && lhs.last == rhs.last && lhs.running == rhs.running && lhs.agentsThisWeek == rhs.agentsThisWeek
                && lhs.agentsToday.elementsEqual(rhs.agentsToday, by: ==)
                && lhs.toolsToday.elementsEqual(rhs.toolsToday, by: ==)
        }
    }

    struct Last: Equatable, Sendable {
        var time: Date
        var tool: String
        var agent: String?
    }

    var servers: [String: Server] = [:]

    /// A gateway that was killed never logs the answer, so a call older
    /// than this is not shown as running.
    static let longestCall: TimeInterval = 600

    subscript(_ server: String) -> Server { servers[server] ?? Server() }

    static func read(_ events: [AuditEvent], now: Date, calendar: Calendar = .current) -> MCPActivity {
        let today = calendar.startOfDay(for: now)
        var servers: [String: Server] = [:]
        var agents: [String: [String: (today: Int, week: Int)]] = [:]
        var tools: [String: [String: Int]] = [:]
        for event in events {
            guard event.kind == .mcpCall, event.detail["stage"] == "forward", let name = event.detail["server"],
                let day = calendar.dateComponents([.day], from: calendar.startOfDay(for: event.time), to: today).day,
                (0..<7).contains(day)
            else { continue }
            var server = servers[name] ?? Server()
            server.days[6 - day] += 1
            let tool = event.detail["tool"] ?? ""
            if server.last.map({ $0.time <= event.time }) ?? true {
                server.last = Last(time: event.time, tool: tool, agent: event.agent)
            }
            servers[name] = server
            if let agent = event.agent {
                let was = agents[name]?[agent] ?? (0, 0)
                agents[name, default: [:]][agent] = (was.today + (day == 0 ? 1 : 0), was.week + 1)
            }
            if day == 0 { tools[name, default: [:]][tool, default: 0] += 1 }
        }
        func most(_ counts: [(String, Int)]) -> [(name: String, calls: Int)] {
            counts.filter { $0.1 > 0 }.sorted { ($1.1, $0.0) < ($0.1, $1.0) }.map { (name: $0.0, calls: $0.1) }
        }
        for (name, last) in open(events, now: now) { servers[name]?.running = last }
        for name in servers.keys {
            servers[name]?.agentsToday = most((agents[name] ?? [:]).map { ($0.key, $0.value.today) })
            servers[name]?.agentsThisWeek = most((agents[name] ?? [:]).map { ($0.key, $0.value.week) }).map(\.name)
            servers[name]?.toolsToday = most((tools[name] ?? [:]).map { ($0.key, $0.value) })
        }
        return MCPActivity(servers: servers)
    }

    /// The newest unanswered call of each server. A call logs a `forward`
    /// record as it goes out and one more record when it ends.
    private static func open(_ events: [AuditEvent], now: Date) -> [String: Last] {
        var waiting: [[String]: [Last]] = [:]
        for event in events where event.kind == .mcpCall && now.timeIntervalSince(event.time) < longestCall {
            let tool = event.detail["tool"] ?? ""
            let call = [event.detail["server"] ?? "", tool, event.agent ?? ""]
            if event.detail["stage"] == "forward" {
                waiting[call, default: []].append(Last(time: event.time, tool: tool, agent: event.agent))
            } else if event.decision == .allowed, waiting[call]?.isEmpty == false {
                waiting[call]?.removeFirst()
            }
        }
        var newest: [String: Last] = [:]
        for (call, calls) in waiting {
            for last in calls where newest[call[0]].map({ $0.time < last.time }) ?? true { newest[call[0]] = last }
        }
        return newest
    }
}
