import Foundation
import RVMCP
import RVTheme

/// `rv mcp fix`'s lines, as the approved page draws them
/// (https://claude.ai/artifact/UeGJDUCmqLLnzjQyDwHkMu, 21 Dec 2026).
enum MCPFixText {
    static let triangle = "▲"

    /// `8 can't start`.
    static func count(_ broken: Int) -> String { "\(broken) can't start" }

    /// The entries whose own setup was found in a copy, and those rv runs
    /// from its checked list, each as a heading and grey name lines.
    static func foundCopies(_ plan: MCPRepair.Plan) -> (count: Int, names: [String]) {
        let copies = plan.found.filter { if case .copy = $0.origin { true } else { false } }
        return (copies.count, unique(copies.map(\.entry.name)))
    }

    static func standardLines(_ plan: MCPRepair.Plan, keptKeys: Set<String>, ink: Ink, width: Int) -> [String] {
        let standard = plan.found.filter { if case .standard = $0.origin { true } else { false } }
        guard standard.isEmpty == false else { return [] }
        let count = standard.count
        let hosts = MCPHost.allCases.filter { host in standard.contains { $0.entry.host == host } }
        let from = hosts.count == 1 ? " from \(hosts[0].displayName)" : ""
        let names = unique(standard.map(\.entry.name))
        let providers = unique(names.compactMap { name in
            MCPKnownServers.find(name)?.key.flatMap { keptKeys.contains($0.variable) ? $0.provider : nil }
        })
        let keys = providers.isEmpty ? "" : ", with your kept \(MCPAdoptText.spelledList(providers)) key\(providers.count == 1 ? "" : "s")"
        let text = "\(count)\(from) \(count == 1 ? "has" : "have") no copy, so rv uses \(count == 1 ? "its" : "their") standard package\(count == 1 ? "" : "s"): "
            + shown(names) + keys
        // The heading is plain, the names grey: the first grey character is
        // where the names start.
        let namesStart = text.count - (shown(names) + keys).count
        var offset = 0
        var lines: [String] = []
        for (index, line) in Ink.wrapped(text, width: max(20, width - 6), maxLines: 12).enumerated() {
            let lead = index == 0 ? "  \(ink.warn(triangle)) " : "    "
            let plain = max(0, min(line.count, namesStart - offset))
            let head = String(line.prefix(plain)), tail = String(line.dropFirst(plain))
            lines.append(lead + head + (tail.isEmpty ? "" : ink.detail(tail)))
            offset += line.count + 1
        }
        return lines
    }

    static func lostLines(_ lost: [MCPHostEntry], ink: Ink) -> [String] {
        lost.flatMap { entry in
            [
                "  \(ink.warn(triangle)) \(MCPDisplayedText.field(entry.name)) in \(entry.host.displayName) has no copy, and rv doesn't know it",
                "    \(ink.detail("copy its setup again, then")) \(ink.command("rv mcp add"))",
            ]
        }
    }

    /// `show each`: what every server will run, and where that came from.
    static func each(_ plan: MCPRepair.Plan, home: URL, ink: Ink, width: Int) -> [String] {
        plan.found.flatMap { found -> [String] in
            let source = switch found.origin {
            case .copy(let path): "from " + MCPReview.abbreviate(path, home: home)
            case .standard: "its standard package"
            }
            let same = found.server == found.entry.name ? "" : " · the same server as \(MCPDisplayedText.field(found.server))"
            let command = MCPInventoryRow.row(
                found.entry, configuration: MCPConfiguration(), rvExecutable: "").display
            return [
                "  \(ink.name(MCPDisplayedText.field(found.entry.name)))  \(ink.detail(found.entry.host.displayName))",
                "    " + Ink.wrapped(MCPDisplayedText.field(command), width: max(20, width - 6), maxLines: 2).joined(separator: "\n    "),
                "    " + ink.detail(MCPDisplayedText.field(source) + same),
            ]
        }
    }

    /// `6 of 7 servers answer`, and in grey the names that became one.
    static func answered(_ answers: [String: MCPAnswer], merged: [(server: String, name: String)], ink: Ink) -> String {
        let good = answers.values.filter(\.isAnswering).count
        let noun = answers.count == 1 ? "server" : "servers"
        let words = good == answers.count
            ? (answers.count == 1 ? "It answers" + toolCount(answers.values.first, ink: ink) : "All \(answers.count) \(noun) answer")
            : "\(good) of \(answers.count) \(noun) answer\(good == 1 ? "s" : "")"
        guard let first = merged.first else { return words }
        let names = [first.server] + merged.filter { $0.server == first.server }.map(\.name)
        return words + "  " + ink.detail("\(MCPAdoptText.spelledList(names.map(MCPDisplayedText.field))) are now one")
    }

    static func toolCount(_ answer: MCPAnswer?, ink: Ink) -> String {
        guard case .answers(let tools)? = answer, tools > 0 else { return "" }
        return "  " + ink.detail(MCPAddServerText.tools(tools))
    }

    /// What is still wrong with one server, and what happens next.
    /// `signedInBefore`: rv holds a sign-in for it, so that one ran out.
    static func problem(_ server: String, _ answer: MCPAnswer, signedInBefore: Bool = false, ink: Ink) -> [String] {
        let name = MCPDisplayedText.field(server)
        switch answer {
        case .answers: return []
        case .needsDocker:
            return ["  \(ink.warn(triangle)) \(name) needs Docker open", "    \(ink.detail("rv tries again when it is"))"]
        case .needsSignIn:
            return ["  \(ink.warn(triangle)) \(name)  \(ink.detail(signInNeed(before: signedInBefore)))", "    \(ink.hintMark) \(ink.command("rv mcp fix \(name)"))"]
        case .silent(let why):
            return ["  \(ink.warn(triangle)) \(name) doesn't answer", "    \(ink.detail(String(why.prefix(160))))"]
        }
    }

    static func signInNeed(before: Bool) -> String { before ? "its sign-in ran out" : "you haven't signed in" }

    /// Grey name lines, `width` wide, after a heading.
    static func nameLines(_ names: [String], ink: Ink, width: Int) -> [String] {
        Ink.wrapped(shown(names), width: max(20, width - 6), maxLines: 12).map { "    " + ink.detail($0) }
    }

    static func shown(_ names: [String]) -> String { names.map(MCPDisplayedText.field).joined(separator: " · ") }

    static func unique(_ names: [String]) -> [String] {
        var seen = Set<String>()
        return names.filter { seen.insert($0).inserted }
    }
}
