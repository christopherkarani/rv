import Foundation
import RVDomain
import RVMCP
import RVTheme

/// Bare `rv mcp` on a terminal, as the approved page draws it
/// (https://claude.ai/artifact/UeGJDUCmqLLnzjQyDwHkMu, 21 Dec 2026): the
/// servers your agents used today with a week of activity and who used
/// them, the ones that need you on an amber bar with the one command that
/// fixes them, then what is off. A pure fold over what rv already has:
/// host entries, mcp.json's servers, why serve would refuse each, the
/// calls it logged and what a running gateway last saw. Nothing here
/// starts a server.
enum MCPGlance {
    struct Input: Sendable {
        /// Every host entry, as `rv mcp list` judged it.
        var rows: [MCPRun.Row]
        /// mcp.json's servers, in its order.
        var servers: [MCPServerDefinition]
        var blocked: Set<String> = []
        /// Why `rv mcp serve` would start nothing, per server.
        var refusals: [String: MCPServeRefusal.Cause] = [:]
        var health: [String: MCPServerHealth] = [:]
        var activity = MCPActivity()
        var switches = MCPSwitches()
        /// Tools a server words differently now, per server.
        var changedTools: [String: Int] = [:]
        /// Tool calls waiting for the person (an organization's rule).
        var waiting: [String: Int] = [:]
        /// Host config files rv could not read.
        var problems: [MCPRun.Problem] = []
    }

    /// A server that works.
    struct Server: Equatable, Sendable {
        var name: String
        var days: [Int]
        var today: Int
        /// `claude, codex`.
        var who: String
        /// `drives browser`.
        var warning: String?
    }

    /// Something for the person to do, on a bar.
    struct Need: Equatable, Sendable {
        var what: String
        var why: String
        var next: String?
    }

    struct Glance: Equatable, Sendable {
        /// Used today, busiest first.
        var used: [Server] = []
        /// On, and quiet today.
        var quiet: [String] = []
        var needs: [Need] = []
        var off: [String] = []
        /// In one app's own list, not rv's: that app alone has them.
        var unshared: [String] = []
        /// How many servers are on.
        var on: Int = 0

        var isEmpty: Bool { on == 0 && needs.isEmpty && off.isEmpty && unshared.isEmpty }
    }

    /// The most rows a glance gives today's servers.
    static let shown = 6

    // MARK: Fold

    static func glance(_ input: Input, home: URL) -> Glance {
        var glance = Glance()
        var broken: [String] = []
        var paused: [String] = []
        for server in input.servers {
            let name = server.name
            if input.blocked.contains(name) || input.switches.everyone.contains(name) {
                glance.off.append(shownName(name))
                continue
            }
            if let cause = input.refusals[name] {
                switch cause {
                case .untrusted, .changedWhileChecked: paused.append(name)
                default: glance.needs.append(need(name, cause))
                }
                continue
            }
            if let count = input.waiting[name], count > 0 {
                glance.needs.append(Need(
                    what: shownName(name), why: count == 1 ? "1 call waits for you" : "\(count) calls wait for you",
                    next: "rv mcp pending"))
            }
            switch input.health[name] {
            case .signedOut?:
                glance.needs.append(Need(what: shownName(name), why: "its sign-in ran out", next: "rv mcp fix"))
                continue
            case .down?:
                glance.needs.append(Need(what: shownName(name), why: "it doesn't answer", next: "rv mcp fix"))
                continue
            case .up?, .missing?, nil: break
            }
            glance.on += 1
            if let count = input.changedTools[name], count > 0 {
                glance.needs.append(Need(
                    what: shownName(name), why: "reworded \(count == 1 ? "a tool" : "\(count) tools"), agents keep the old wording",
                    next: "rv mcp \(shownName(name)) changes"))
            }
            let activity = input.activity[name]
            if activity.today > 0 {
                glance.used.append(Server(
                    name: shownName(name), days: activity.days, today: activity.today,
                    who: who(activity.agentsToday.map(\.name)), warning: MCPReach.of(server).label))
            } else {
                glance.quiet.append(shownName(name))
            }
        }
        glance.used.sort { ($1.today, $0.name) < ($0.today, $1.name) }
        let known = Set(input.servers.map(\.name))
        var off: [String] = [], unshared: [String] = []
        for row in input.rows {
            let name = row.governedServer ?? row.name
            switch MCPEntryStatus(rawValue: row.status) {
            case .dangling: broken.append(name)
            case .unreviewed, .bypass: if known.contains(name) == false { unshared.append(name) }
            case .disabled, .blocked: if known.contains(name) == false { off.append(name) }
            case .governed, .off, .direct, nil: break
            }
        }
        unshared = unique(unshared)
        glance.unshared = unshared.map(shownName)
        glance.off += unique(off).filter { unshared.contains($0) == false }.map(shownName)
        // The two that stop most servers come first, each as one line.
        if paused.isEmpty == false {
            glance.needs.insert(Need(
                what: paused.count == 1 ? shownName(paused[0]) : "\(paused.count) servers wait",
                why: "rv's list was changed outside rv", next: "rv mcp fix"), at: 0)
        }
        let names = unique(broken)
        if names.isEmpty == false {
            glance.needs.insert(Need(
                what: names.count == 1 ? "\(shownName(names[0])) can't start" : "\(names.count) can't start",
                why: names.count == 1 ? "its setup is missing" : some(names.map(shownName), 3), next: "rv mcp fix"), at: 0)
        }
        glance.needs += input.problems.map { problem in
            Need(
                what: MCPDisplayedText.field(MCPRun.abbreviate(problem.path, home: home)),
                why: "rv couldn't read it: " + MCPDisplayedText.field(problem.message))
        }
        return glance
    }

    static func need(_ server: String, _ cause: MCPServeRefusal.Cause) -> Need {
        let refusal = MCPServeRefusal(servers: [server], cause: cause, log: "")
        let name = shownName(server)
        switch cause {
        case .secretUndefined(_, let secret):
            let key = MCPDisplayedText.field(secret)
            return Need(what: name, why: "it needs a key, \(key)", next: "rv keys add \(key)")
        case .secretUnavailable(_, let secret):
            let key = MCPDisplayedText.field(secret)
            return Need(what: name, why: "rv couldn't read its key, \(key)", next: "rv keys add \(key)")
        case .trustUnavailable:
            return Need(what: name, why: "rv has nowhere to keep its approval here", next: refusal.next)
        default:
            return Need(what: name, why: refusal.reason, next: refusal.next)
        }
    }

    static func shownName(_ name: String) -> String { MCPDisplayedText.field(name) }

    /// `claude, codex`, or `claude, codex +2`.
    static func who(_ agents: [String]) -> String {
        let shown = agents.prefix(2).map(MCPDisplayedText.field).joined(separator: ", ")
        return agents.count > 2 ? shown + " +\(agents.count - 2)" : shown
    }

    /// `wax · memory · puppeteer +5`.
    static func some(_ names: [String], _ limit: Int) -> String {
        names.prefix(limit).joined(separator: " · ") + (names.count > limit ? " +\(names.count - limit)" : "")
    }

    static func unique(_ names: [String]) -> [String] {
        var seen = Set<String>()
        return names.filter { seen.insert($0).inserted }
    }

    // MARK: Render

    /// `16 on · every agent and box`; without the second half while an app
    /// still has servers of its own that the others lack.
    static func heading(_ glance: Glance) -> String {
        "\(glance.on) on" + (glance.unshared.isEmpty && glance.on > 0 ? " · every agent and box" : "")
    }

    static func lines(_ glance: Glance, ink: Ink, width: Int = 80) -> [String] {
        let word = CommandVocabulary.Command.mcp.rawValue
        guard glance.isEmpty == false else {
            return [
                ink.header(word, right: "none yet", width: width), "",
                "  " + hint("rv mcp add linear", "add one by name, or copy its setup first", ink),
            ]
        }
        var lines = [ink.header(word, state: glance.needs.isEmpty ? .on : .watching, right: heading(glance), width: width), ""]
        let used = Array(glance.used.prefix(shown))
        if used.isEmpty == false {
            let name = max(18, (used.map(\.name.count).max() ?? 0) + 2)
            let spark = ink.colorsEnabled ? 9 : 0
            let count = max(5, (used.map { String($0.today).count }.max() ?? 0) + 2)
            lines.append(String(repeating: " ", count: 2 + name + spark) + ink.detail("today"))
            for server in used {
                let warning = server.warning.map { ink.warn((server.who.isEmpty ? "" : " · ") + $0) } ?? ""
                lines.append(
                    "  " + pad(server.name, name) + pad(ink.spark(server.days), spark) + pad(String(server.today), count)
                        + server.who + warning)
            }
            let more = glance.quiet.count + glance.used.count - used.count
            if more > 0 {
                lines.append("  " + ink.detail(glance.quiet.count == more ? "\(more) more, quiet today" : "\(more) more"))
            }
            lines.append("")
        } else if glance.quiet.isEmpty == false {
            lines.append("  " + "Nothing used one today")
            lines += Ink.wrapped(glance.quiet.joined(separator: " · "), width: width - 4, maxLines: 3).map { "  " + ink.detail($0) }
            lines.append("")
        }
        for need in glance.needs {
            lines.append(ink.bar(.warn, "\(ink.warn(MCPFixText.triangle)) \(need.what)  \(ink.detail(need.why))"))
            if let next = need.next { lines.append(ink.bar(.warn, "  \(ink.hintMark) \(ink.command(next))")) }
        }
        if glance.needs.isEmpty == false { lines.append("") }
        if glance.off.isEmpty == false { lines += ["  " + ink.detail("Off  \(some(glance.off, 6))"), ""] }
        if glance.unshared.isEmpty == false {
            lines.append("  " + ink.detail("In one app only  \(some(glance.unshared, 4))"))
            lines += ["  " + hint("rv mcp add", "give them to every agent", ink), ""]
        }
        lines.append("  " + hint("rv mcp add linear", "add one by name, or copy it first", ink))
        return lines
    }

    static func text(_ glance: Glance, palette: Palette = colorOffPalette, width: Int = 80) -> String {
        lines(glance, ink: Ink(palette), width: width).joined(separator: "\n") + "\n"
    }

    /// `> rv mcp add linear   add one by name, or copy it first`.
    static func hint(_ command: String, _ about: String, _ ink: Ink) -> String {
        "\(ink.hintMark) \(ink.command(command))   \(ink.detail(about))"
    }

    /// Padded by what shows, so colour never moves a column.
    static func pad(_ text: String, _ width: Int) -> String {
        text + String(repeating: " ", count: max(0, width - Ink.visibleWidth(text)))
    }
}

extension MCPRun.Row {
    /// rv's one entry for an app (`rv mcp serve`, no server named): the
    /// only governed entry that names no server.
    var servesAll: Bool { status == MCPEntryStatus.governed.rawValue && governedServer == nil }
}

extension MCPGlance {
    /// The servers one app reaches through rv, and the entries it runs
    /// around it. rv's one entry stands for every server rv keeps, less
    /// the ones switched off for `app`.
    static func reached(
        _ rows: [MCPRun.Row], configuration: MCPConfiguration, switches: MCPSwitches, app: String?
    ) -> (throughRV: [String], direct: [String]) {
        var through: Set<String> = [], direct: Set<String> = []
        for row in rows {
            if row.servesAll {
                through.formUnion(configuration.servers.map(\.name))
                continue
            }
            switch MCPEntryStatus(rawValue: row.status) {
            case .governed, .off, .dangling: through.insert(row.governedServer ?? row.name)
            case .direct, .bypass, .unreviewed: direct.insert(row.name)
            case .disabled, .blocked, nil: break
            }
        }
        through = through.filter { configuration.isBlocked($0) == false && switches.isOff($0, for: app) == false }
        return (through.sorted(), direct.sorted())
    }
}
