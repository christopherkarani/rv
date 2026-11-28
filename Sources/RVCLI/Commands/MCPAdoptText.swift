import Foundation
import RVDomain
import RVIsolation
import RVMCP

/// The words of `rv mcp add` and `rv mcp remove`, from the MCP gateway page
/// (v6): `◆` rv speaking, `✓` through rv, `◐` needs you, `✕` stays out, `→`
/// the one next command. Plain text; the command paints the glyphs on a
/// terminal (`BoxInk`). Names, commands and paths only: an environment or
/// header value never reaches this text.
enum MCPAdoptText {
    typealias Glyph = CommandVocabulary.Glyph

    /// `rv mcp add cursor`, as the person typed the host.
    static func command(_ verb: String, typed: String?) -> String {
        "\(CommandVocabulary.Command.mcp.invocation) " + words(verb, typed: typed)
    }

    /// `add cursor`: the words after `rv mcp`.
    static func words(_ verb: String, typed: String?) -> String {
        [verb, typed].compactMap { $0 }.joined(separator: " ")
    }

    /// `Cursor`, `Cursor and Claude Code`, `3 hosts`.
    static func hostList(_ hosts: [MCPHost]) -> String {
        switch hosts.count {
        case 0: "your agents' configs"
        case 1, 2: hosts.map(\.displayName).joined(separator: " and ")
        default: "\(hosts.count) hosts"
        }
    }

    static func servers(_ count: Int) -> String { count == 1 ? "1 MCP server" : "\(count) MCP servers" }

    /// The heading, every server with what rv will do with it, the keys
    /// that move, and any host file rv could not read.
    static func survey(
        _ survey: MCPAdoptionSurvey, asked: [MCPHost], problems: [MCPInventoryProblem], rvPath: String, home: URL
    ) -> [String] {
        let hosts = survey.hosts.isEmpty ? asked : survey.hosts
        guard survey.found > 0 else {
            return ["\(Glyph.rv.rawValue) rv found no MCP servers in \(hostList(hosts))"]
                + problems.map { problemLine($0, home: home) }
        }
        var lines = [
            "\(Glyph.rv.rawValue) rv found \(servers(survey.found)) in \(hostList(hosts)), \(survey.notGoverned) not governed",
        ]
        let width = survey.rows.map { label($0).count }.max() ?? 0
        for host in survey.hosts {
            let indent = survey.hosts.count > 1 ? "    " : "  "
            if survey.hosts.count > 1 { lines.append("  \(host.displayName)") }
            for row in survey.rows where row.host == host {
                lines.append(indent + rowLine(row, width: width, rvPath: rvPath))
            }
        }
        let keys = survey.keys
        if keys.isEmpty == false {
            let noun = keys.count == 1 ? "1 key moves" : "\(keys.count) keys move"
            lines.append("  \(noun) to \(SecretKeychain.storeName): " + keys.map(MCPDisplayedText.field).joined(separator: ", "))
        }
        lines += survey.imports.notes.map { "  note: " + MCPDisplayedText.field($0) }
        lines += problems.map { problemLine($0, home: home) }
        return lines
    }

    /// The server's name, and `(project)` for a repository's own config.
    static func label(_ row: MCPAdoptionRow) -> String {
        let name = MCPDisplayedText.field(row.name)
        if case .project = row.scope { return name + " (project)" }
        return name
    }

    static func rowLine(_ row: MCPAdoptionRow, width: Int, rvPath: String) -> String {
        let name = label(row)
        let padded = name + String(repeating: " ", count: max(0, width - name.count))
        switch row.verdict {
        case .governed:
            return "\(Glyph.done.rawValue) \(padded)  through rv"
        case .leave(let reason):
            return "\(Glyph.stopped.rawValue) \(padded)  \(MCPDisplayedText.field(reason))"
        case .adopt(let taking) where row.host == .codex:
            // rv does not rewrite Codex's TOML: the person runs this.
            let step = MCPDisplayedText.field(MCPAdoption.codexStep(name: row.name, rvPath: rvPath))
            return "\(Glyph.watched.rawValue) \(padded)  needs you: \(step) · " + takingNote(taking)
        case .adopt(let taking):
            let detail = [MCPDisplayedText.field(row.shown), takingNote(taking)]
            return "\(Glyph.watched.rawValue) \(padded)  " + detail.joined(separator: " · ")
        }
    }

    /// What rv makes of a server it takes, in the gateway page's words.
    static func takingNote(_ taking: MCPAdoptionTaking) -> String {
        switch taking {
        case .remote: "remote"
        case .reviewed: "rv already has it"
        case .local(let sandbox?) where sandbox.network == false && sandbox.hosts.isEmpty: "sealed · no network"
        case .local(let sandbox?) where sandbox.hosts.isEmpty == false:
            "sealed · " + sandbox.hosts.map(MCPDisplayedText.field).joined(separator: ", ") + " only"
        case .local(.some(_)): "sandboxed"
        case .local(nil): "local · no sandbox yet"
        }
    }

    static func problemLine(_ problem: MCPInventoryProblem, home: URL) -> String {
        "\(Glyph.stopped.rawValue) \(MCPDisplayedText.field(MCPRun.abbreviate(problem.path, home: home)))  "
            + MCPDisplayedText.field(problem.message) + "; rv left it alone"
    }

    /// Every host file rv rewrites, with each entry before (`-`) and after
    /// (`+`). Values are masked by `MCPAdoption.shownEntry`.
    static func diff(_ changes: [MCPRouteChange], relaid: [String] = [], home: URL) -> [String] {
        var lines: [String] = []
        var seen = Set<String>()
        for change in changes where seen.insert(change.path).inserted {
            let shown = MCPDisplayedText.field(MCPRun.abbreviate(change.path, home: home))
            lines.append("  " + shown + (relaid.contains(change.path) ? " (rv writes it back in its own layout)" : ""))
            for entry in changes where entry.path == change.path {
                lines.append("  - " + entry.before)
                lines.append("  + " + entry.after)
            }
        }
        return lines
    }

    /// The last line when there is nothing for rv to take.
    static func nothingToAdd(_ survey: MCPAdoptionSurvey) -> String {
        if survey.found > 0, survey.notGoverned == 0 {
            return "\(Glyph.done.rawValue) Every server already runs through rv."
        }
        return survey.found == 0 ? "  nothing to add" : "  nothing rv can add; each line says why"
    }

    /// `✓ Cursor is ready. Restart it once.` (the gateway page's line) when
    /// rv took every server of one host, else the count. Codex is not
    /// ready until the person runs its commands, so it is never counted
    /// here, and has no undo: rv did not rewrite its config.
    static func done(_ survey: MCPAdoptionSurvey, undo: String, rvPath: String) -> [String] {
        var lines: [String] = []
        let taken = survey.routing
        if taken > 0 {
            let hosts = MCPHost.allCases.filter { $0 != .codex && survey.routes[$0]?.isEmpty == false }
            let open = survey.rows.filter { $0.host != .codex && $0.verdict != .governed }.count
            lines.append(hosts.count == 1 && taken == open
                ? "\(Glyph.done.rawValue) \(hosts[0].displayName) is ready. Restart it once."
                : "\(Glyph.done.rawValue) \(taken == 1 ? "1 server" : "\(taken) servers") through rv. Restart \(hostList(hosts)) once.")
            lines.append("  undo: \(undo)")
        }
        let codex = survey.rows.filter { $0.host == .codex && $0.isAdopted }.map(\.name)
        if codex.isEmpty == false {
            lines.append("\(Glyph.watched.rawValue) Codex needs you: run \(codex.count == 1 ? "this" : "these"), then restart Codex once")
            lines += Array(Set(codex)).sorted().map { "    " + MCPDisplayedText.field(MCPAdoption.codexStep(name: $0, rvPath: rvPath)) }
        }
        return lines
    }

    /// `rv mcp remove`: what goes back, as a diff.
    static func removal(_ changes: [MCPRouteChange], relaid: Set<String>, hosts: [MCPHost], home: URL) -> [String] {
        guard changes.isEmpty == false else {
            return ["\(Glyph.rv.rawValue) rv has nothing to put back in \(hostList(hosts))"]
        }
        let changed = MCPHost.allCases.filter { host in changes.contains { $0.host == host } }
        let count = changes.count == 1 ? "1 server" : "\(changes.count) servers"
        return ["\(Glyph.rv.rawValue) rv puts back \(count) in \(hostList(changed))"]
            + diff(changes, relaid: Array(relaid), home: home)
    }

    /// `✓ Cursor is back as it was.` and anything undo had to leave.
    static func removed(changed: [String], skipped: [String], hosts: [MCPHost]) -> [String] {
        let headline = skipped.isEmpty && hosts.count == 1
            ? "\(Glyph.done.rawValue) \(hosts[0].displayName) is back as it was."
            : "\(Glyph.done.rawValue) \(changed.count == 1 ? "1 server is back as it was." : "\(changed.count) servers are back as they were.")"
        return [headline]
            + skipped.map { "\(Glyph.stopped.rawValue) \($0)" }
            + ["  rv's mcp.json and keys stay; these hosts no longer use them"]
    }

    static func serverCount(_ count: Int) -> String { count == 1 ? "1 server" : "\(count) servers" }
    static func keyCount(_ count: Int) -> String { count == 1 ? "1 key" : "\(count) keys" }
    static func names(_ names: [String]) -> String { names.map(MCPDisplayedText.field).joined(separator: ", ") }

    /// `--forget`: the servers and key names that go, and what stays and why.
    static func forgetting(_ plan: MCPForgetPlan) -> [String] {
        var lines: [String] = []
        if plan.isEmpty == false {
            lines.append("\(Glyph.rv.rawValue) rv forgets \(serverCount(plan.servers.count)): \(names(plan.servers))")
            if plan.keys.isEmpty == false {
                lines.append("  and deletes \(keyCount(plan.keys.count)) from \(SecretKeychain.storeName): \(names(plan.keys))")
            }
        }
        lines += plan.kept.map { "  \(Glyph.watched.rawValue) \(MCPDisplayedText.field($0.name)) stays: \(MCPDisplayedText.field($0.reason))" }
        return lines
    }

    /// What `--forget` did. A stop part way names what landed and what did not.
    static func forgot(_ outcome: MCPAdoptRun.ForgetOutcome, plan: MCPForgetPlan) -> [String] {
        let kept = plan.kept.map { "  \(Glyph.watched.rawValue) \(MCPDisplayedText.field($0.name)) stays: \(MCPDisplayedText.field($0.reason))" }
        guard plan.isEmpty == false else { return ["  nothing to forget"] + kept + ["\(Glyph.next.rawValue) rv mcp list"] }
        var lines: [String] = []
        if outcome.serversForgotten {
            lines.append("\(Glyph.done.rawValue) rv forgot \(serverCount(plan.servers.count)): \(names(plan.servers))")
        }
        if outcome.deleted.isEmpty == false {
            lines.append("  \(keyCount(outcome.deleted.count)) deleted: \(names(outcome.deleted))")
        }
        if let error = outcome.error {
            lines.append("\(Glyph.stopped.rawValue) \(MCPDisplayedText.field(error))")
            if outcome.serversForgotten == false {
                lines.append("  nothing was forgotten; rv's mcp.json and keys are as they were")
                lines.append("\(Glyph.next.rawValue) rv mcp check")
            } else {
                if outcome.notDeleted.isEmpty == false {
                    lines.append("  could not delete \(names(outcome.notDeleted)) from \(SecretKeychain.storeName)")
                }
                let left = outcome.deleted.isEmpty ? plan.keys : outcome.deleted
                lines.append("  secrets.json still defines \(names(left))")
                lines.append("\(Glyph.next.rawValue) rv secrets remove \(MCPDisplayedText.field(left[0]))")
            }
            return lines
        }
        if let first = outcome.notDeleted.first {
            // Their definitions stay, so `rv secrets remove` finds them.
            lines.append("\(Glyph.stopped.rawValue) could not delete \(names(outcome.notDeleted)) from \(SecretKeychain.storeName); "
                + (outcome.notDeleted.count == 1 ? "it is" : "they are") + " still there")
            lines.append("\(Glyph.next.rawValue) rv secrets remove \(MCPDisplayedText.field(first))")
            return lines
        }
        lines += kept
        lines.append("\(Glyph.next.rawValue) rv mcp list")
        return lines
    }
}
