import Foundation
import RVMCP
import RVTheme

/// `rv mcp linear`: one server, what it can touch, who has it, whether you
/// are signed in and what you can do next, as the approved page draws it
/// (https://claude.ai/artifact/V57GknEoLG5ZzuuUoxV7MM, 22 Dec 2026);
/// `rv mcp linear changes`: what its tools say now against the wording your
/// agents read.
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
        /// Apps that have it, and folders with a box open now.
        var apps: [MCPHost] = []
        var boxes: [String] = []
        /// Nil when it is not a server you sign in to.
        var signedIn: Bool?
        /// The keys it is given, as people name them.
        var keys: [String] = []
        var home = URL(fileURLWithPath: "/", isDirectory: true)

        /// Agents have it now.
        var works = true
    }

    private static let label = 12

    static func lines(_ input: Input, ink: Ink, width: Int, now: Date = Date(), calendar: Calendar = .current) -> [String] {
        body(input, ink: ink, width: width, now: now, calendar: calendar)
            + MCPGlance.hints(commands(input).map { ($0.command, $0.about) }, ink).map { "  " + $0 }
    }

    /// Everything over the commands.
    static func body(_ input: Input, ink: Ink, width: Int, now: Date = Date(), calendar: Calendar = .current) -> [String] {
        let name = MCPGlance.shownName(input.server.name)
        let needs = input.offForEveryone == false && input.need != nil
        var lines = [
            ink.header(
                "mcp · \(name)", state: input.offForEveryone ? .off : needs ? .watching : .on,
                right: input.offForEveryone ? "off" : needs ? "needs you" : "on", width: width),
            "",
        ]
        let blank = String(repeating: " ", count: label)
        func row(_ word: String, _ text: String) {
            lines.append("  " + MCPGlance.pad(ink.detail(word), label - 2) + text)
        }
        for (index, line) in Ink.wrapped(does(input), width: width - label, maxLines: 2).enumerated() {
            if index == 0 { row("Does", line) } else { lines.append(blank + line) }
        }
        let reach = MCPReach.of(input.server)
        row("Reaches", reach.isWide ? ink.warn(MCPDisplayedText.field(reach.sentence)) : MCPDisplayedText.field(reach.sentence))
        if let signedIn = input.signedIn { row("Sign-in", signedIn ? "in \(SecretsPlace.yours)" : ink.warn("not yet")) }
        if input.keys.isEmpty == false { row(input.keys.count == 1 ? "Key" : "Keys", input.keys.joined(separator: ", ") + ", in rv keys") }
        let boxes = MCPServerFacts.boxes(input.boxes, home: input.home)
        if input.offForEveryone || input.works == false || (input.apps.isEmpty && boxes == nil) {
            row("Has it", "nobody")
        } else {
            let places = [MCPServerFacts.names(input.apps), boxes].compactMap { $0 }
            row("Has it", places[0])
            if places.count > 1 { lines.append(blank + places[1]) }
            if input.offFor.isEmpty == false { lines.append(blank + ink.detail("off for " + MCPAdoptText.spelledList(input.offFor))) }
        }
        row("Today", today(input.activity, ink: ink, now: now, calendar: calendar))
        lines.append("")
        if needs, let need = input.need {
            lines += ["  \(ink.warn(MCPFixText.triangle)) \(need.why)", ""]
        }
        return lines
    }

    /// `41 calls · claude 33, codex 8`, `nothing yet · last used Saturday`.
    private static func today(_ activity: MCPActivity.Server, ink: Ink, now: Date, calendar: Calendar) -> String {
        guard activity.today > 0 else {
            guard let last = activity.last else { return "nothing yet" }
            return "nothing yet" + ink.detail(" · last used \(KeysGlance.day(last.time, now: now, calendar: calendar))")
        }
        let agents = activity.agentsToday.prefix(3).map { "\(MCPDisplayedText.field($0.name)) \($0.calls)" }
        return calls(activity.today) + (agents.isEmpty ? "" : ink.detail(" · " + agents.joined(separator: ", ")))
    }

    struct Command: Equatable, Sendable {
        enum Kind: Equatable, Sendable { case turn(off: Bool, app: String?), remove, other }

        var kind: Kind
        var command: String
        var about: String
    }

    /// What the person can do with it, the likeliest first.
    static func commands(_ input: Input) -> [Command] {
        let name = MCPGlance.shownName(input.server.name)
        var commands: [Command] = []
        if input.offForEveryone {
            commands.append(Command(kind: .turn(off: false, app: nil), command: "rv mcp \(name) on", about: "for everyone"))
        } else {
            if let need = input.need, let next = need.next { commands.append(Command(kind: .other, command: next, about: need.about)) }
            if input.works {
                if let app = input.offFor.first {
                    commands.append(Command(
                        kind: .turn(off: false, app: app), command: "rv mcp \(name) on \(app)", about: "give it back to \(app)"))
                }
                let app = input.activity.agentsThisWeek.last.flatMap { MCPAppWord.all.contains($0) ? $0 : nil } ?? "codex"
                commands.append(Command(
                    kind: .turn(off: true, app: nil), command: "rv mcp \(name) off", about: "or off \(app), for one agent"))
            }
        }
        return commands + [Command(kind: .remove, command: "rv mcp remove \(name)", about: "gone from every agent")]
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
