import Foundation
import RVMCP
import RVTheme

/// `rv mcp playwright`: one server, what it can touch and who used it
/// today; `rv mcp playwright changes`: what its tools say now against the
/// wording your agents read (the approved page, 21 Dec 2026).
enum MCPServerPage {
    struct Input: Sendable {
        var server: MCPServerDefinition
        var activity: MCPActivity.Server
        var need: MCPGlance.Need?
        var offForEveryone = false
        /// Apps it is off for on their own.
        var offFor: [String] = []
        /// Tool names it listed, from the wording rv keeps.
        var tools: [String] = []
    }

    /// Tools the page draws a bar for.
    static let toolRows = 4
    private static let label = 12

    static func lines(_ input: Input, ink: Ink, width: Int, calendar: Calendar = .current) -> [String] {
        let name = MCPGlance.shownName(input.server.name)
        let state = input.offForEveryone ? "off" : input.need != nil ? "needs you" : "on"
        var lines = [
            ink.header(
                "mcp · \(name)", state: input.offForEveryone ? .off : input.need != nil ? .watching : .on, right: state, width: width),
            "",
        ]
        func row(_ word: String, _ text: String) {
            lines.append("  " + ink.detail(word) + String(repeating: " ", count: label - 2 - word.count) + text)
        }
        let blank = String(repeating: " ", count: label)
        for (index, line) in Ink.wrapped(does(input), width: width - label, maxLines: 2).enumerated() {
            if index == 0 { row("Does", line) } else { lines.append(blank + line) }
        }
        let reach = MCPReach.of(input.server)
        row("Reaches", reach.isWide ? ink.warn(MCPDisplayedText.field(reach.sentence)) : MCPDisplayedText.field(reach.sentence))
        let activity = input.activity
        if activity.today > 0 {
            let agents = activity.agentsToday.prefix(3).map { "\(MCPDisplayedText.field($0.name)) \($0.calls)" }
            row("Today", calls(activity.today) + ink.detail(agents.map { " · " + $0 }.joined()))
            let shown = activity.toolsToday.prefix(toolRows)
            let most = shown.first?.calls ?? 1
            let column = max(20, (shown.map(\.name.count).max() ?? 0) + 2)
            for tool in shown {
                let cells = max(1, Int((Double(tool.calls) / Double(most) * 12).rounded()))
                let bar = ink.colorsEnabled ? ink.detail(String(repeating: "▇", count: cells)) + " " : ""
                lines.append(blank + MCPGlance.pad(MCPDisplayedText.field(tool.name), column) + bar + String(tool.calls))
            }
        } else {
            row("Today", activity.week > 0 ? "nothing yet" + ink.detail(" · \(calls(activity.week)) this week") : "nothing yet")
        }
        if let last = activity.last {
            let clock = calendar.dateComponents([.hour, .minute], from: last.time)
            let time = String(format: "%02d:%02d", clock.hour ?? 0, clock.minute ?? 0)
            let day = activity.today > 0 ? time : KeysGlance.day(last.time, now: Date(), calendar: calendar)
            row("Last", "\(day) \(MCPDisplayedText.field(last.tool))" + ink.detail(last.agent.map { " · " + MCPDisplayedText.field($0) } ?? ""))
        }
        if input.offForEveryone == false, input.offFor.isEmpty == false { row("Off", "for " + MCPAdoptText.spelledList(input.offFor)) }
        lines.append("")
        if let need = input.need {
            lines.append(ink.bar(.warn, ink.warn(need.why)))
            if let next = need.next { lines.append(ink.bar(.warn, "\(ink.hintMark) \(ink.command(next))")) }
            lines.append("")
        }
        if input.offForEveryone {
            lines.append("  " + MCPGlance.hint("rv mcp \(name) on", "for everyone", ink))
        } else if let app = input.offFor.first {
            lines.append("  " + MCPGlance.hint("rv mcp \(name) on \(app)", "or off, for everyone", ink))
        } else {
            let app = activity.agentsThisWeek.last.flatMap { MCPAppWord.all.contains($0) ? $0 : nil } ?? "codex"
            lines.append("  " + MCPGlance.hint("rv mcp \(name) off \(app)", "or off, for everyone", ink))
        }
        return lines
    }

    static func calls(_ count: Int) -> String { count == 1 ? "1 call" : "\(count) calls" }

    /// The checked list's sentence, or the tools it listed.
    static func does(_ input: Input) -> String {
        if let known = MCPKnownServers.find(input.server.name) { return known.does }
        guard input.tools.isEmpty == false else { return "rv hasn't seen its tools yet" }
        let names = input.tools.sorted().prefix(4).map(MCPDisplayedText.field).joined(separator: ", ")
        return input.tools.count == 1 ? "one tool, \(names)" : "\(input.tools.count) tools: \(names)" + (input.tools.count > 4 ? " and more" : "")
    }

    // MARK: Changes

    /// What one tool says now against the accepted wording: `-` and `+`
    /// lines, plain.
    static func changes(from old: JSONValue, to new: JSONValue) -> [(removed: Bool, text: String)] {
        var lines: [(Bool, String)] = []
        let (was, now) = (old["description"]?.stringValue ?? "", new["description"]?.stringValue ?? "")
        if was != now {
            if was.isEmpty == false { lines.append((true, was)) }
            if now.isEmpty == false { lines.append((false, now)) }
        }
        let before = old["inputSchema"]?["properties"]?.objectValue ?? JSONObject()
        let after = new["inputSchema"]?["properties"]?.objectValue ?? JSONObject()
        for key in after.keys.sorted() where before[key] == nil { lines.append((false, "new option: \(key)")) }
        for key in before.keys.sorted() where after[key] == nil { lines.append((true, "option gone: \(key)")) }
        for key in after.keys.sorted() {
            if let was = before[key], let now = after[key], was != now { lines.append((false, "option changed: \(key)")) }
        }
        if lines.isEmpty { lines.append((false, "its settings changed")) }
        return lines
    }

    static func changeLines(
        _ server: String, contents: MCPAcceptedTools.Contents, ink: Ink, width: Int, calendar: Calendar = .current
    ) -> [String] {
        let name = MCPGlance.shownName(server)
        let newer = contents.newer[server] ?? [:]
        let total = contents.accepted[server]?.count ?? newer.count
        guard newer.isEmpty == false else {
            return [
                ink.header("mcp · \(name) · changes", state: .on, right: "none", width: width), "",
                "  Its tools read as they did when you added it.",
            ]
        }
        var lines = [
            ink.header("mcp · \(name) · changes", state: .watching, right: "\(newer.count) of \(total) tools", width: width), "",
        ]
        for tool in newer.keys.sorted() {
            lines.append("  " + MCPDisplayedText.field(tool))
            for change in changes(from: contents.accepted[server]?[tool] ?? .null, to: newer[tool] ?? .null) {
                let sign = change.removed ? ink.bad("-") : ink.good("+")
                for (index, line) in Ink.wrapped(MCPDisplayedText.field(change.text), width: width - 6, maxLines: 6).enumerated() {
                    lines.append("  \(index == 0 ? sign : " ") \(ink.detail(line))")
                }
            }
            lines.append("")
        }
        let since = contents.since[server].map { " on " + dayAndMonth($0, calendar: calendar) } ?? ""
        lines += ["  " + ink.detail("Agents still use the wording you accepted\(since)."), ""]
        return lines
    }

    /// `3 Dec`.
    static func dayAndMonth(_ date: Date, calendar: Calendar = .current) -> String {
        let parts = calendar.dateComponents([.day, .month], from: date)
        let months = ["Jan", "Feb", "Mar", "Apr", "May", "Jun", "Jul", "Aug", "Sep", "Oct", "Nov", "Dec"]
        return "\(parts.day ?? 1) \(months[max(0, min(11, (parts.month ?? 1) - 1))])"
    }
}

/// The apps a server can be turned off for, by the word `rv mcp` shows.
enum MCPAppWord {
    static let all = ["claude", "claude desktop", "codex", "cursor", "windsurf", "gemini", "opencode", "antigravity", "vscode"]

    static func find(_ words: [String]) -> String? {
        let typed = words.joined(separator: " ").lowercased()
        if typed == "claude-code" || typed == "claude code" { return "claude" }
        return all.first { $0 == typed || $0.replacingOccurrences(of: " ", with: "-") == typed }
    }
}
