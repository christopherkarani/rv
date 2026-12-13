import Foundation
import RVDomain
import RVMCP
import RVTheme

/// Bare `rv mcp` on a terminal: one line per MCP server with a health dot
/// and the fix on the row (v2 Reimagined scene 09, the W3 `mcp` frame).
/// A pure fold over what rv already has: the host entries `rv mcp list`
/// judges (`MCPInventoryReport.Row`, built from `MCPInventoryRow`, so a command is
/// only ever its masked `display`), mcp.json's servers, why serve would
/// refuse each one, the tool pins the owner trusted, and the calls waiting
/// for an approval. Nothing here starts a server or asks one for its tools,
/// so a line rv cannot back (a live tool count) is left out.
enum MCPGlance {
    typealias Glyph = CommandVocabulary.Glyph

    /// The three health dots. `◐` is rv's own "needs you" glyph; `●` and
    /// `○` are the frame's ready and not-routed dots.
    enum Health: String, Sendable, Equatable, Comparable {
        case ready = "●"
        case needsYou = "◐"
        case notRouted = "○"

        private var order: Int {
            switch self {
            case .ready: 0
            case .needsYou: 1
            case .notRouted: 2
            }
        }

        static func < (lhs: Health, rhs: Health) -> Bool { lhs.order < rhs.order }
    }

    /// What mcp.json says about one server, without its command or values.
    struct Server: Sendable, Equatable {
        enum Kind: Sendable, Equatable {
            /// A local server in a sandbox rv enforces.
            case sealed
            /// A local server whose `sandbox.hosts` runs in audit mode.
            case auditing
            /// A local server with no sandbox (serve only runs it where
            /// rv cannot cage anything).
            case unsealed
            case remote
        }

        var name: String
        var kind: Kind
        /// It gets a key from rv's store (a secret binding, a placeholder,
        /// or a `${secret:NAME}` header).
        var usesKey: Bool
    }

    struct Input: Sendable {
        /// Every host entry, as `rv mcp list` judged it.
        var rows: [MCPInventoryReport.Row]
        /// mcp.json's servers.
        var servers: [Server]
        /// Why `rv mcp serve` would start nothing, per routed server.
        var refusals: [String: MCPServeRefusal.Cause] = [:]
        /// Tools the owner trusted, per server; nil when the pins do not verify.
        var pinnedTools: [String: Int]?
        /// Tool calls waiting for the owner, per server.
        var waiting: [String: Int] = [:]
        /// Host config files rv could not read.
        var problems: [MCPInventoryReport.Problem] = []
        /// `Keychain`, or the Linux keyring's name.
        var keyStore: String
    }

    struct Row: Sendable, Equatable {
        var health: Health
        var name: String
        /// The short second column: `12 tools`, `paused`, `not routed`.
        var state: String
        /// What it is or why: `sandboxed`, `edited outside rv`.
        var detail: String?
        /// The one command that fixes it.
        var next: String?
    }

    struct Glance: Sendable, Equatable {
        var rows: [Row]
        /// Servers routed through rv (ready or needing you there).
        var routed: Int
        /// Host files rv could not read, already shown as `path (why)`.
        var unreadable: [String]
    }

    // MARK: Fold

    static func glance(_ input: Input, home: URL) -> Glance {
        var names: [String] = []
        var entries: [String: [MCPInventoryReport.Row]] = [:]
        // rv's one entry for an app serves every server: it counts as that
        // app's row under each of them, not as a server called "rv".
        let everyServer = input.rows.filter(\.servesAll)
        for row in input.rows where row.servesAll == false {
            let name = row.governedServer ?? row.name
            if entries[name] == nil { names.append(name) }
            entries[name, default: []].append(row)
        }
        for server in input.servers where entries[server.name] == nil {
            names.append(server.name)
            entries[server.name] = []
        }
        for server in input.servers {
            entries[server.name, default: []] += everyServer.map { row in
                var shared = row
                shared.governedServer = server.name
                return shared
            }
        }
        let servers = Dictionary(input.servers.map { ($0.name, $0) }, uniquingKeysWith: { first, _ in first })
        let rows = names.map { name in
            row(name, entries: entries[name] ?? [], server: servers[name], input: input)
        }
        let routed = names.filter { name in (entries[name] ?? []).contains(where: isRouted) }.count
        return Glance(
            rows: rows.enumerated().sorted { lhs, rhs in
                lhs.element.health == rhs.element.health
                    ? lhs.offset < rhs.offset : lhs.element.health < rhs.element.health
            }.map(\.element),
            routed: routed,
            unreadable: input.problems.map { problem in
                MCPDisplayedText.field(MCPReview.abbreviate(problem.path, home: home))
                    + " (" + MCPDisplayedText.field(problem.message) + ")"
            })
    }

    /// The entry points a host at rv's gateway.
    static func isRouted(_ row: MCPInventoryReport.Row) -> Bool {
        switch MCPEntryStatus(rawValue: row.status) {
        case .governed, .off, .dangling: true
        default: false
        }
    }

    static func row(_ name: String, entries: [MCPInventoryReport.Row], server: Server?, input: Input) -> Row {
        let shown = MCPDisplayedText.field(name)
        let statuses = entries.map { MCPEntryStatus(rawValue: $0.status) }
        let routed = entries.filter(isRouted)
        let outside = entries.filter { [.unreviewed, .bypass].contains(MCPEntryStatus(rawValue: $0.status)) }

        if routed.isEmpty == false {
            if let cause = input.refusals[name] { return refused(name, cause) }
            if let dangling = routed.first(where: { $0.status == MCPEntryStatus.dangling.rawValue }) {
                return Row(
                    health: .needsYou, name: shown, state: "missing", detail: "not in mcp.json",
                    next: "rv mcp setup --host \(MCPDisplayedText.field(dangling.host)) --server "
                        + MCPReview.shellQuotedReviewFields([name]) + " --undo")
            }
            if outside.isEmpty == false {
                let hosts = hostNames(outside)
                return Row(
                    health: .needsYou, name: shown, state: "not routed",
                    detail: "in " + hosts.joined(separator: " and "), next: addCommand(outside))
            }
            if let count = input.waiting[name], count > 0 {
                return Row(
                    health: .needsYou, name: shown, state: "waiting",
                    detail: count == 1 ? "1 call waits for you" : "\(count) calls wait for you",
                    next: CommandVocabulary.Command.mcp.invocation + " pending")
            }
            return Row(
                health: .ready, name: shown, state: tools(input.pinnedTools?[name]) ?? "ready",
                detail: server.map { describe($0, keyStore: input.keyStore) }, next: nil)
        }
        if outside.isEmpty == false {
            return Row(health: .notRouted, name: shown, state: "not routed", detail: nil, next: addCommand(outside))
        }
        if statuses.contains(.direct) {
            return Row(health: .notRouted, name: shown, state: "direct", detail: "runs outside rv, as mcp.json allows")
        }
        if statuses.contains(.blocked) {
            return Row(health: .notRouted, name: shown, state: "blocked", detail: "in mcp.json")
        }
        if statuses.contains(.disabled) {
            return Row(
                health: .notRouted, name: shown, state: "turned off",
                detail: "in " + hostNames(entries).joined(separator: " and "))
        }
        return Row(health: .notRouted, name: shown, state: "not routed", detail: "no agent uses it yet")
    }

    /// A routed server `rv mcp serve` would not start.
    static func refused(_ server: String, _ cause: MCPServeRefusal.Cause) -> Row {
        let refusal = MCPServeRefusal(servers: [server], cause: cause, log: "")
        let name = MCPDisplayedText.field(server)
        switch cause {
        case .untrusted, .changedWhileChecked:
            return Row(health: .needsYou, name: name, state: "paused", detail: "edited outside rv", next: refusal.next)
        case .trustUnavailable:
            return Row(
                health: .needsYou, name: name, state: "paused", detail: "no key custodian here", next: refusal.next)
        default:
            return Row(health: .needsYou, name: name, state: "off", detail: refusal.reason, next: refusal.next)
        }
    }

    static func describe(_ server: Server, keyStore: String) -> String {
        let kind = switch server.kind {
        case .sealed: "sandboxed"
        case .auditing: "sandbox in audit mode"
        case .unsealed: "not sealed"
        case .remote: "remote"
        }
        return server.usesKey ? "\(kind) · key in \(keyStore)" : kind
    }

    static func tools(_ count: Int?) -> String? {
        guard let count, count > 0 else { return nil }
        return count == 1 ? "1 tool" : "\(count) tools"
    }

    /// `Cursor`, `Claude Code`, once each, in rv's host order.
    static func hostNames(_ rows: [MCPInventoryReport.Row]) -> [String] {
        let hosts = Set(rows.compactMap { MCPHost(rawValue: $0.host) })
        return MCPHost.allCases.filter(hosts.contains).map(\.displayName)
    }

    /// `rv mcp add cursor` for one host, `rv mcp add` for several.
    static func addCommand(_ rows: [MCPInventoryReport.Row]) -> String {
        let hosts = Set(rows.compactMap { MCPHost(rawValue: $0.host) })
        let word: String? = hosts.count == 1 ? hosts.first.map { $0 == .claudeCode ? "claude" : $0.rawValue } : nil
        return MCPAdoptText.command("add", typed: word)
    }

    // MARK: Render

    /// The frame: `◆` heading, a blank line, then one row per server.
    /// A fix that would run past `width` goes on its own line under the
    /// row, so the command stays whole and ready to copy.
    static func text(_ glance: Glance, palette: Palette = colorOffPalette, width: Int = 80) -> String {
        var lines: [String] = [""]
        guard glance.rows.isEmpty == false else {
            lines.append("  \(ink(Glyph.rv.rawValue, palette.heading, palette)) no MCP servers yet")
            lines += unreadableLines(glance, palette: palette)
            lines.append("")
            lines.append("  \(ink(Glyph.next.rawValue, palette.trace, palette)) \(MCPAdoptText.command("add", typed: nil))")
            return lines.joined(separator: "\n") + "\n"
        }
        lines.append("  \(ink(Glyph.rv.rawValue, palette.heading, palette)) \(heading(glance))")
        lines.append("")
        let nameWidth = min(24, glance.rows.map(\.name.count).max() ?? 0)
        let digits = glance.rows.compactMap { toolDigits($0.state) }.max() ?? 0
        let stateWidth = glance.rows.map { alignTools($0.state, digits: digits).count }.max() ?? 0
        for row in glance.rows {
            let name = pad(row.name, nameWidth)
            let state = pad(alignTools(row.state, digits: digits), stateWidth)
            let lead = "  \(dot(row.health, palette)) \(name)  \(state)"
            let plainLead = "  \(row.health.rawValue) \(name)  \(state)"
            let detail = row.detail.map { " " + $0 } ?? ""
            let fix = row.next.map { " \(Glyph.next.rawValue) \($0)" } ?? ""
            let fixInk = row.next.map { " \(ink(Glyph.next.rawValue, palette.trace, palette)) \($0)" } ?? ""
            if (plainLead + detail + fix).count <= width {
                lines.append(trimmed(lead + detail + fixInk))
            } else {
                lines.append(trimmed(lead + detail))
                if let next = row.next {
                    let indent = String(repeating: " ", count: 4 + nameWidth + 2)
                    lines.append(indent + "\(ink(Glyph.next.rawValue, palette.trace, palette)) \(next)")
                }
            }
        }
        lines += unreadableLines(glance, palette: palette)
        return lines.joined(separator: "\n") + "\n"
    }

    /// `4 servers through rv`, or `3 of 4 servers through rv`.
    static func heading(_ glance: Glance) -> String {
        let total = glance.rows.count
        let noun = total == 1 ? "server" : "servers"
        return glance.routed == total
            ? "\(total) \(noun) through rv"
            : "\(glance.routed) of \(total) \(noun) through rv"
    }

    static func unreadableLines(_ glance: Glance, palette: Palette) -> [String] {
        glance.unreadable.map { "  \(ink(Health.needsYou.rawValue, palette.mark, palette)) rv could not read \($0)" }
    }

    static func dot(_ health: Health, _ palette: Palette) -> String {
        switch health {
        case .ready: ink(health.rawValue, palette.allow, palette)
        case .needsYou: ink(health.rawValue, palette.mark, palette)
        case .notRouted: ink(health.rawValue, palette.muted, palette)
        }
    }

    static func ink(_ text: String, _ color: String, _ palette: Palette) -> String {
        guard palette.colorsEnabled, color.isEmpty == false else { return text }
        return color + text + palette.reset
    }

    /// Digits in a `12 tools` state, so counts line up on the right.
    static func toolDigits(_ state: String) -> Int? {
        guard state.hasSuffix(" tools") || state.hasSuffix(" tool"),
              let number = state.split(separator: " ").first, Int(number) != nil
        else { return nil }
        return number.count
    }

    static func alignTools(_ state: String, digits: Int) -> String {
        guard let own = toolDigits(state) else { return state }
        return String(repeating: " ", count: max(0, digits - own)) + state
    }

    static func pad(_ text: String, _ width: Int) -> String {
        text.count >= width ? text : text + String(repeating: " ", count: width - text.count)
    }

    static func trimmed(_ line: String) -> String {
        var line = line
        while line.hasSuffix(" ") { line.removeLast() }
        return line
    }
}

extension MCPInventoryReport.Row {
    /// rv's one entry for an app (`rv mcp serve`, no server named): the
    /// only governed entry that names no server.
    var servesAll: Bool { status == MCPEntryStatus.governed.rawValue && governedServer == nil }
}
