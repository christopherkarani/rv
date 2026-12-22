import Foundation
import RVDomain
import RVMCP
import RVTheme

/// Bare `rv mcp` on a terminal, as the approved page draws it
/// (https://claude.ai/artifact/V57GknEoLG5ZzuuUoxV7MM, 22 Dec 2026): every
/// server rv keeps, one to a row, with what it did last; then the ones that
/// need you and the ones that are off. A pure fold over what rv already
/// has: host entries, mcp.json's servers, why serve would refuse each, the
/// calls it logged and what a running gateway last saw. Nothing here starts
/// a server.
enum MCPGlance {
    struct Input: Sendable {
        /// Every host entry, as `rv mcp list` judged it.
        var rows: [MCPInventoryReport.Row]
        /// mcp.json's servers, in its order.
        var servers: [MCPServerDefinition]
        var blocked: Set<String> = []
        /// Why `rv mcp serve` would start nothing, per server.
        var refusals: [String: MCPServeRefusal.Cause] = [:]
        var health: [String: MCPServerHealth] = [:]
        var activity = MCPActivity()
        var switches = MCPSwitches()
        /// Servers rv holds a sign-in for, of those that answered without one.
        var signedIn: Set<String> = []
        /// Tools a server words differently now, per server.
        var changedTools: [String: Int] = [:]
        /// Tool calls waiting for the person (an organization's rule).
        var waiting: [String: Int] = [:]
        /// Host config files rv could not read.
        var problems: [MCPInventoryReport.Problem] = []
    }

    /// Something for the person to do.
    struct Need: Equatable, Sendable {
        var what: String
        var why: String
        var next: String?
        /// What `next` does, on the server's own page.
        var about = ""
    }

    /// One server, with what it did last.
    struct Server: Equatable, Sendable {
        /// As mcp.json has it; `MCPGlance.shownName` is what is drawn.
        var name: String
        var isOff = false
        var need: Need?
        var last: MCPActivity.Last?
        /// A call is in it this second.
        var isRunning = false
    }

    struct Glance: Equatable, Sendable {
        /// Last used first, then never used, needing you, off.
        var servers: [Server] = []
        /// What no single row can say: apps whose entry can't start, rv's
        /// list changed by someone else, settings rv can't read.
        var needs: [Need] = []
        /// In one app's own list, not rv's: that app alone has them.
        var unshared: [String] = []
        /// Turned off in an app's own list, and not rv's.
        var resting: [String] = []
        /// How many servers agents have now.
        var on: Int = 0

        var isEmpty: Bool { servers.isEmpty && needs.isEmpty && unshared.isEmpty && resting.isEmpty }
        var needsYou: Bool { needs.isEmpty == false || servers.contains { $0.need != nil } }
    }

    // MARK: Fold

    /// What stands between the agents and one server, if anything does.
    static func need(_ server: MCPServerDefinition, _ input: Input) -> (need: Need, works: Bool)? {
        let name = server.name, shown = shownName(name)
        if let cause = input.refusals[name] {
            switch cause {
            case .untrusted, .changedWhileChecked:
                return (Need(what: shown, why: "waits until you've looked", next: "rv mcp fix", about: "see what changed"), false)
            default: return (need(name, cause), false)
            }
        }
        switch input.health[name] {
        case .signedOut?:
            let why = MCPFixText.signInNeed(before: input.signedIn.contains(name))
            return (Need(what: shown, why: why, next: "rv mcp fix \(shown)", about: "sign in"), false)
        case .down?:
            return (Need(what: shown, why: "it doesn't answer", next: "rv mcp fix \(shown)", about: "try it again"), false)
        case .up?, .missing?, nil: break
        }
        if let count = input.waiting[name], count > 0 {
            let why = count == 1 ? "1 call waits for you" : "\(count) calls wait for you"
            return (Need(what: shown, why: why, next: "rv mcp pending", about: "see what it wants"), true)
        }
        if let count = input.changedTools[name], count > 0 {
            let why = "reworded \(count == 1 ? "a tool" : "\(count) tools")"
            return (Need(what: shown, why: why, next: "rv mcp \(shown) changes", about: "agents keep the old wording"), true)
        }
        return nil
    }

    static func glance(_ input: Input, home: URL) -> Glance {
        var glance = Glance()
        var paused = 0
        for server in input.servers {
            let name = server.name
            if input.blocked.contains(name) || input.switches.everyone.contains(name) {
                glance.servers.append(Server(name: name, isOff: true))
                continue
            }
            let trouble = need(server, input), activity = input.activity[name]
            if trouble?.works ?? true { glance.on += 1 }
            switch input.refusals[name] {
            case .untrusted?, .changedWhileChecked?: paused += 1
            default: break
            }
            glance.servers.append(Server(
                name: name, need: trouble?.need, last: activity.running ?? activity.last, isRunning: activity.running != nil))
        }
        glance.servers = ordered(glance.servers)
        let known = Set(input.servers.map(\.name))
        var off: [String] = [], unshared: [String] = [], broken: [String] = []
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
        glance.resting = unique(off).filter { unshared.contains($0) == false }.map(shownName)
        let names = unique(broken)
        if names.isEmpty == false {
            glance.needs.append(Need(
                what: names.count == 1 ? "\(shownName(names[0])) can't start" : "\(names.count) can't start",
                why: names.count == 1 ? "its setup is missing" : some(names.map(shownName), 3), next: "rv mcp fix"))
        }
        if paused > 0 {
            glance.needs.append(Need(
                what: "rv's list was changed outside rv", why: paused == 1 ? "1 server waits" : "\(paused) servers wait", next: "rv mcp fix"))
        }
        glance.needs += input.problems.map { problem in
            Need(
                what: MCPDisplayedText.field(MCPReview.abbreviate(problem.path, home: home)),
                why: "rv couldn't read it: " + MCPDisplayedText.field(problem.message))
        }
        return glance
    }

    /// The last used first. One that is running keeps the place its last
    /// call gives it, so nothing jumps under the person's cursor twice.
    static func ordered(_ servers: [Server]) -> [Server] {
        func rank(_ server: Server) -> Int { server.isOff ? 3 : server.need != nil ? 2 : server.last == nil ? 1 : 0 }
        return servers.enumerated().sorted { one, two in
            let (left, right) = (rank(one.element), rank(two.element))
            guard left == right else { return left < right }
            let (first, second) = (one.element.last?.time ?? .distantPast, two.element.last?.time ?? .distantPast)
            return left == 0 && first != second ? first > second : one.offset < two.offset
        }.map(\.element)
    }

    static func need(_ server: String, _ cause: MCPServeRefusal.Cause) -> Need {
        let refusal = MCPServeRefusal(servers: [server], cause: cause, log: "")
        let name = shownName(server)
        switch cause {
        case .secretUndefined(_, let secret):
            let key = MCPDisplayedText.field(secret)
            return Need(what: name, why: "it needs a key, \(key)", next: "rv keys add \(key)", about: "add it")
        case .secretUnavailable(_, let secret):
            let key = MCPDisplayedText.field(secret)
            return Need(what: name, why: "rv couldn't read its key, \(key)", next: "rv keys add \(key)", about: "add it again")
        case .trustUnavailable:
            return Need(what: name, why: "rv has nowhere to keep its approval here", next: refusal.next)
        default:
            return Need(what: name, why: refusal.reason, next: refusal.next)
        }
    }

    static func shownName(_ name: String) -> String { MCPDisplayedText.field(name) }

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

    /// Where a row's time ends, on a terminal wide enough.
    private static let rowWidth = 66

    static func header(_ glance: Glance, ink: Ink, width: Int) -> String {
        let word = CommandVocabulary.Command.mcp.rawValue
        guard glance.isEmpty == false else { return ink.header(word, right: "none yet", width: width) }
        return ink.header(word, state: glance.needsYou ? .watching : .on, right: heading(glance), width: width)
    }

    /// `● playwright     claude   take screenshot            2s ago`, one to
    /// a server. `beat` turns the mark of one that is running.
    static func rows(_ glance: Glance, ink: Ink, width: Int, now: Date, beat: Int = 0, calendar: Calendar = .current) -> [String] {
        let name = min(28, max(15, (glance.servers.map { shownName($0.name).count }.max() ?? 0) + 2))
        let agent = min(16, max(9, (glance.servers.compactMap { $0.last?.agent.map(shownName)?.count }.max() ?? 0) + 2))
        let edge = min(width, rowWidth + name - 15 + agent - 9)
        return glance.servers.map { server in
            let mark = server.need != nil ? ink.warn(MCPFixText.triangle)
                : server.isOff ? ink.mark(.off)
                : server.isRunning ? ink.good(Ink.spinnerFrames[beat % Ink.spinnerFrames.count]) : ink.mark(.live)
            let shown = cut(shownName(server.name), name - 1)
            let lead = "  \(mark) " + pad(server.isOff ? ink.detail(shown) : shown, name)
            if server.isOff { return lead + ink.detail("off") }
            if let need = server.need { return lead + ink.warn(cut(need.why, width - 4 - name)) }
            guard let last = server.last else { return lead + ink.detail("not used yet") }
            let when = server.isRunning ? ink.good("now") : ink.detail(ago(last.time, now: now, calendar: calendar))
            let room = max(0, edge - 4 - name - agent - Ink.visibleWidth(when) - 2)
            let did = ink.detail(cut(spoken(last.tool), room))
            return pad(lead + pad(cut(last.agent.map(shownName) ?? "", agent - 1), agent) + did, edge - Ink.visibleWidth(when)) + when
        }
    }

    /// `take_screenshot` as a person says it.
    static func spoken(_ tool: String) -> String { MCPDisplayedText.field(tool.replacing("_", with: " ")) }

    static func cut(_ text: String, _ width: Int) -> String {
        text.count <= width ? text : String(text.prefix(max(0, width - 1))) + "…"
    }

    /// `2s ago`, `26m ago`, `3h ago`, then the day.
    static func ago(_ date: Date, now: Date, calendar: Calendar = .current) -> String {
        let seconds = max(0, Int(now.timeIntervalSince(date)))
        return seconds < 60 ? "\(seconds)s ago" : KeysGlance.day(date, now: now, calendar: calendar)
    }

    /// What no single server's row can say, under the rows.
    static func notes(_ glance: Glance, ink: Ink, width: Int) -> [String] {
        var lines: [String] = []
        for need in glance.needs {
            lines += Ink.wrapped("\(need.what)  \(need.why)", width: max(20, width - 4), maxLines: 3).enumerated().map {
                "  \($0.offset == 0 ? ink.warn(MCPFixText.triangle) : " ") \($0.element)"
            }
            if let next = need.next { lines.append("    \(ink.hintMark) \(ink.command(next))") }
        }
        if glance.unshared.isEmpty == false {
            lines.append("  " + ink.detail("In one app only  \(some(glance.unshared, 4))"))
            lines.append("  " + hint("rv mcp add", "give them to every agent", ink))
        }
        if glance.resting.isEmpty == false { lines.append("  " + ink.detail("Off in one app  \(some(glance.resting, 4))")) }
        return lines.isEmpty ? [] : lines + [""]
    }

    /// The last line of the list once nobody is moving around in it.
    static func ending(_ glance: Glance, at: Int = 0, ink: Ink) -> String {
        guard glance.servers.isEmpty == false else {
            return "  " + hint("rv mcp add linear", "add one by name, or copy its setup first", ink)
        }
        let server = glance.servers.indices.contains(at) ? glance.servers[at] : glance.servers[0]
        return "  " + hint("rv mcp \(shownName(server.name))", "open one, to turn it off or remove it", ink)
    }

    /// The whole screen, printed: a terminal rv can't keep a list open on.
    static func lines(
        _ glance: Glance, ink: Ink, width: Int = 80, now: Date = Date(), calendar: Calendar = .current
    ) -> [String] {
        var lines = [header(glance, ink: ink, width: width), ""]
        if glance.servers.isEmpty == false { lines += rows(glance, ink: ink, width: width, now: now, calendar: calendar) + [""] }
        lines += notes(glance, ink: ink, width: width)
        let fixes = glance.servers.compactMap { $0.need?.next }
        for command in unique(fixes).prefix(3) where glance.needs.contains(where: { $0.next == command }) == false {
            lines.append("  \(ink.hintMark) \(ink.command(command))")
        }
        return lines + [ending(glance, ink: ink)]
    }

    static func text(
        _ glance: Glance, palette: Palette = colorOffPalette, width: Int = 80, now: Date = Date(), calendar: Calendar = .current
    ) -> String {
        lines(glance, ink: Ink(palette), width: width, now: now, calendar: calendar).joined(separator: "\n") + "\n"
    }

    /// `> rv mcp add linear   add one by name, or copy it first`.
    static func hint(_ command: String, _ about: String, _ ink: Ink) -> String {
        "\(ink.hintMark) \(ink.command(command))   \(ink.detail(about))"
    }

    /// Several of them, their explanations in one column.
    static func hints(_ commands: [(command: String, about: String)], _ ink: Ink) -> [String] {
        let column = commands.map(\.command.count).max() ?? 0
        return commands.map { command, about in
            let typed = ink.command(command)
            return "\(ink.hintMark) " + (about.isEmpty ? typed : "\(pad(typed, column))   \(ink.detail(about))")
        }
    }

    /// Padded by what shows, so colour never moves a column.
    static func pad(_ text: String, _ width: Int) -> String {
        text + String(repeating: " ", count: max(0, width - Ink.visibleWidth(text)))
    }
}

extension MCPInventoryReport.Row {
    /// rv's one entry for an app (`rv mcp serve`, no server named): the
    /// only governed entry that names no server.
    var servesAll: Bool { status == MCPEntryStatus.governed.rawValue && governedServer == nil }
}

extension MCPGlance {
    /// The servers one app reaches through rv, and the entries it runs
    /// around it. rv's one entry stands for every server rv keeps, less
    /// the ones switched off for `app`.
    static func reached(
        _ rows: [MCPInventoryReport.Row], configuration: MCPConfiguration, switches: MCPSwitches, app: String?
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
