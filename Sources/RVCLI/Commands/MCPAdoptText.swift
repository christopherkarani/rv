import Foundation
import RVDomain
import RVIsolation
import RVMCP
import RVSecrets
import RVTheme

/// The words of `rv mcp add` and `rv mcp remove`, from the MCP gateway page
/// (v6) and the "rv mcp add, reimagined" page: `◆` rv speaking, `✓` through
/// rv, `◐` needs you, `✕` stays out, `→` the one next command. Counts, not
/// rows, by default; one row per server with `--details`. Plain text; the
/// command paints the glyphs on a terminal (`BoxInk`). Names, commands and
/// paths only: an environment or header value never reaches this text.
enum MCPAdoptText {
    typealias Glyph = CommandVocabulary.Glyph

    /// `rv mcp add cursor`, as the person typed the host.
    static func command(_ verb: String, typed: String?) -> String {
        "\(CommandVocabulary.Command.mcp.invocation) " + words(verb, typed: typed)
    }

    /// `add cursor`: the words after `rv mcp`. Every app put back at once
    /// is said out loud: `remove --apps`.
    static func words(_ verb: String, typed: String?) -> String {
        [verb, typed ?? (verb == "remove" ? "--apps" : nil)].compactMap { $0 }.joined(separator: " ")
    }

    /// `Cursor`, `Cursor and Claude Code`, `3 apps`.
    static func hostList(_ hosts: [MCPHost]) -> String {
        switch hosts.count {
        case 0: "your agents' configs"
        case 1, 2: hosts.map(\.displayName).joined(separator: " and ")
        default: "\(hosts.count) apps"
        }
    }

    /// `Cursor, Windsurf and Claude Desktop`.
    static func spelledList(_ words: [String]) -> String {
        guard words.count > 1 else { return words.first ?? "" }
        return words.dropLast().joined(separator: ", ") + " and " + words[words.count - 1]
    }

    static func servers(_ count: Int) -> String { count == 1 ? "1 MCP server" : "\(count) MCP servers" }

    static func plural(_ count: Int, _ noun: String) -> String { count == 1 ? "1 \(noun)" : "\(count) \(noun)s" }

    /// `[0.4s]`, rv ink's bracketed time, or nil under 100 ms.
    static func seconds(_ interval: TimeInterval) -> String? {
        Ink.worthTiming(interval)
    }

    // MARK: - The summary

    /// The heading and one line per group: what comes in (by app), what
    /// needs one answer, plugin servers, what stays out, what is already in.
    static func summary(
        _ survey: MCPAdoptionSurvey, asked: [MCPHost], problems: [MCPInventoryProblem], home: URL, took: TimeInterval?,
        joining: [MCPHost] = []
    ) -> [String] {
        let hosts = survey.hosts.isEmpty ? asked : survey.hosts
        let timing = took.flatMap(seconds).map { "  " + $0 } ?? ""
        let joins: (Int, String, String)? = joining.isEmpty
            ? nil
            : (joining.count, joining.count == 1 ? "app gets rv" : "apps get rv", appList(joining))
        guard survey.found > 0 else {
            return ["\(Glyph.rv.rawValue) rv found no MCP servers in \(hostList(hosts))\(timing)"]
                + table([joins].compactMap { $0 })
                + problems.map { problemLine($0, home: home) }
        }
        var lines = ["\(Glyph.rv.rawValue) rv found \(servers(survey.found)) in \(hostList(hosts))\(timing)"]
        var groups: [(Int, String, String)] = []
        let coming = survey.rows.filter(\.isAdopted)
        if coming.isEmpty == false {
            groups.append((coming.count, "come in now", perHost(coming)))
        }
        if let joins { groups.append(joins) }
        let questions = survey.rows.filter { $0.conflict != nil }
        if questions.isEmpty == false {
            groups.append((questions.count, "need one answer", namesWithCounts(questions.map(\.name))))
        }
        let plugins = survey.rows.filter { if case .plugin = $0.scope { $0.isAdopted == false } else { false } }
        if plugins.isEmpty == false {
            groups.append((plugins.count, plugins.count == 1 ? "plugin server" : "plugin servers", "a plugin's servers can't be routed yet"))
        }
        let managed = survey.rows.filter { $0.scope == .managed && $0.isAdopted == false }
        if managed.isEmpty == false {
            groups.append((managed.count, "set by your org", "rv can't rewrite a managed config"))
        }
        let out = survey.rows.filter { row in
            guard case .leave = row.verdict, row.conflict == nil else { return false }
            switch row.scope {
            case .plugin, .managed: return false
            case .user, .project: return true
            }
        }
        if out.isEmpty == false {
            let detail: String
            if out.count == 1, case .leave(let reason) = out[0].verdict {
                detail = MCPDisplayedText.field(out[0].name) + " · " + MCPDisplayedText.field(reason)
            } else {
                detail = namesWithCounts(out.map(\.name)) + " · --details says why"
            }
            groups.append((out.count, "stay out", detail))
        }
        let governed = survey.rows.filter { $0.verdict == .governed }
        if governed.isEmpty == false {
            let apps = MCPHost.allCases.filter { host in governed.contains { $0.host == host } }.map(\.displayName)
            groups.append((governed.count, "already in", apps.joined(separator: " · ")))
        }
        lines += table(groups)
        lines += problems.map { problemLine($0, home: home) }
        return lines
    }

    /// `  4  come in now  Codex 3 · Cursor 1`, counts and labels aligned.
    static func table(_ groups: [(Int, String, String)]) -> [String] {
        let countWidth = groups.map { String($0.0).count }.max() ?? 1
        let labelWidth = groups.map(\.1.count).max() ?? 0
        return groups.map { count, label, detail in
            let number = String(repeating: " ", count: countWidth - String(count).count) + String(count)
            let padded = label + String(repeating: " ", count: labelWidth - label.count)
            return "  \(number)  \(padded)  \(detail)"
        }
    }

    /// `Claude Code · Cursor · Codex · one entry serves every server`, or
    /// with more than three apps `Claude Code · Cursor · +7 more`, so the
    /// row never wraps mid-word.
    static func appList(_ hosts: [MCPHost]) -> String {
        guard hosts.count > 3 else {
            return hosts.map(\.displayName).joined(separator: " · ") + " · one entry serves every server"
        }
        return hosts.prefix(2).map(\.displayName).joined(separator: " · ") + " · +\(hosts.count - 2) more"
    }

    /// `Codex 10 · Windsurf 4`.
    static func perHost(_ rows: [MCPAdoptionRow]) -> String {
        MCPHost.allCases.compactMap { host in
            let count = rows.filter { $0.host == host }.count
            return count == 0 ? nil : "\(host.displayName) \(count)"
        }.joined(separator: " · ")
    }

    /// `wax ×2 · context7`, at most four names.
    static func namesWithCounts(_ names: [String]) -> String {
        var order: [String] = []
        var counts: [String: Int] = [:]
        for name in names {
            if counts[name] == nil { order.append(name) }
            counts[name, default: 0] += 1
        }
        let shown = order.prefix(4).map { name in
            MCPDisplayedText.field(name) + ((counts[name] ?? 1) > 1 ? " ×\(counts[name] ?? 1)" : "")
        }
        let more = order.count > 4 ? " · +\(order.count - 4) more" : ""
        return shown.joined(separator: " · ") + more
    }

    /// The line before the owner confirmation.
    static func confirmLine(_ survey: MCPAdoptionSurvey, details: Bool, again: String, apps: Int = 0) -> String {
        let count = survey.adopting
        let noun = count == 1 ? "1 server" : "\(count) servers"
        let tail = details ? "" : "   details: \(again) --details"
        let what = count == 0 ? "point \(plural(apps, "app")) at rv" : "bring \(noun) under rv"
        return "  \(Glyph.rv.rawValue) \(OwnerAuthWording.short) to \(what)\(tail)"
    }

    // MARK: - Details

    /// One row per server, by app, with the file rv changes for that app.
    static func details(_ survey: MCPAdoptionSurvey, changedFiles: [MCPHost: String], home: URL) -> [String] {
        var lines: [String] = []
        let width = survey.rows.map { label($0).count }.max() ?? 0
        for host in survey.hosts {
            let file = changedFiles[host].map { "  " + MCPDisplayedText.field(MCPReview.abbreviate($0, home: home)) } ?? ""
            lines.append("  \(host.displayName)\(file)")
            for row in survey.rows where row.host == host {
                lines.append("    " + rowLine(row, width: width))
            }
        }
        let keys = survey.keys
        if keys.isEmpty == false {
            let noun = keys.count == 1 ? "1 key moves" : "\(keys.count) keys move"
            lines.append("  \(noun) to \(SecretKeychain.storeName): " + keys.map(MCPDisplayedText.field).joined(separator: ", "))
        }
        lines += survey.imports.notes.map { "  note: " + MCPDisplayedText.field($0) }
        lines.append("  every server rv brings in asks you before each tool until you say otherwise")
        return lines
    }

    /// The server's name, and `(project)` for a repository's own config.
    static func label(_ row: MCPAdoptionRow) -> String {
        let name = MCPDisplayedText.field(row.name)
        if case .project = row.scope { return name + " (project)" }
        return name
    }

    static func rowLine(_ row: MCPAdoptionRow, width: Int) -> String {
        let name = label(row)
        let padded = name + String(repeating: " ", count: max(0, width - name.count))
        switch row.verdict {
        case .governed:
            return "\(Glyph.done.rawValue) \(padded)  through rv"
        case .leave(let reason):
            let glyph = row.conflict == nil ? Glyph.stopped : Glyph.watched
            return "\(glyph.rawValue) \(padded)  \(MCPDisplayedText.field(reason))"
        case .adopt(let taking):
            var detail = [MCPDisplayedText.field(row.shown), takingNote(taking)]
            if case .reviewed = taking { detail = [takingNote(taking)] }
            if row.isOff { detail.append("turned off, comes in off") }
            if row.keys.isEmpty == false { detail.append("key to \(SecretKeychain.storeName)") }
            return "\(Glyph.watched.rawValue) \(padded)  " + detail.joined(separator: " · ")
        }
    }

    /// What rv makes of a server it takes, in the gateway page's words.
    static func takingNote(_ taking: MCPAdoptionTaking) -> String {
        switch taking {
        case .remote: "remote"
        case .reviewed: "rv already runs it"
        case .local(let sandbox?) where sandbox.network == false && sandbox.hosts.isEmpty: "sealed · no network"
        case .local(let sandbox?) where sandbox.hosts.isEmpty == false:
            "sealed · " + sandbox.hosts.map(MCPDisplayedText.field).joined(separator: ", ") + " only"
        case .local(.some(_)): "sandboxed"
        case .local(nil): "local · no sandbox yet"
        }
    }

    static func problemLine(_ problem: MCPInventoryProblem, home: URL) -> String {
        "\(Glyph.stopped.rawValue) \(MCPDisplayedText.field(MCPReview.abbreviate(problem.path, home: home)))  "
            + MCPDisplayedText.field(problem.message) + "; rv left it alone"
    }

    /// Every host file rv rewrites, with each entry before (`-`) and after
    /// (`+`). Values are masked by `MCPAdoption.shownEntry`.
    static func diff(_ changes: [MCPRouteChange], relaid: [String] = [], home: URL) -> [String] {
        var lines: [String] = []
        var seen = Set<String>()
        for change in changes where seen.insert(change.path).inserted {
            let shown = MCPDisplayedText.field(MCPReview.abbreviate(change.path, home: home))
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
            return "\(Glyph.done.rawValue) All \(survey.found == 1 ? "1 server already goes" : "\(survey.found) servers already go") through rv."
        }
        if survey.found > 0, survey.rows.contains(where: { $0.verdict == .governed }) {
            let governed = survey.rows.filter { $0.verdict == .governed }.count
            return "\(Glyph.done.rawValue) \(governed) of \(survey.found) go through rv; nothing more rv can add. --details says why."
        }
        return survey.found == 0 ? "  nothing to add" : "  nothing rv can add; --details says why"
    }

    // MARK: - Done

    /// One `✓` line per app rv changed, with what is worth knowing. With
    /// one rv entry per app, `joined` are the apps that got it.
    static func hostLines(_ survey: MCPAdoptionSurvey, manual: Set<String>, joined: [MCPHost] = []) -> [String] {
        let hosts = MCPHost.allCases.filter { host in
            joined.contains(host) || survey.rows.contains { $0.host == host && $0.isAdopted }
        }
        let width = hosts.map(\.displayName.count).max() ?? 0
        let countWidth = hosts.map { host in String(survey.rows.filter { $0.host == host && $0.isAdopted }.count).count }.max() ?? 1
        return hosts.compactMap { host in
            let rows = survey.rows.filter { $0.host == host && $0.isAdopted && (host != .codex || manual.contains($0.name) == false) }
            guard rows.isEmpty == false || joined.contains(host) else { return nil }
            if rows.isEmpty {
                let name = host.displayName + String(repeating: " ", count: width - host.displayName.count)
                return "\(Glyph.done.rawValue) \(name)  \(String(repeating: " ", count: countWidth))  sees every server through rv"
            }
            var notes: [String] = []
            let off = rows.filter(\.isOff).map { MCPDisplayedText.field($0.name) }
            if off.isEmpty == false { notes.append(off.joined(separator: ", ") + (off.count == 1 ? " stays off" : " stay off")) }
            let keys = Array(Set(rows.flatMap(\.keys))).sorted().map(MCPDisplayedText.field)
            if keys.isEmpty == false {
                notes.append(keys.joined(separator: ", ") + " moved to \(SecretKeychain.storeName)")
            }
            let name = host.displayName + String(repeating: " ", count: width - host.displayName.count)
            let count = String(repeating: " ", count: countWidth - String(rows.count).count) + String(rows.count)
            return "\(Glyph.done.rawValue) \(name)  \(count)" + (notes.isEmpty ? "" : "  " + notes.joined(separator: " · "))
        }
    }

    /// The calm ending with one rv entry per app: every app asked about
    /// now reaches all of rv's servers.
    static func success(apps: Int, servers total: Int, took: TimeInterval?) -> String {
        let timing = took.flatMap(seconds).map { "  " + $0 } ?? ""
        let reach = total == 1 ? "the 1 MCP server" : "all \(total) MCP servers"
        let who = apps == 1 ? "1 app runs" : "\(apps) apps run"
        return "\(Glyph.done.rawValue) \(who) \(reach) through rv.\(timing)"
    }

    /// Nothing to change: every app already has rv's one entry.
    static func alreadyServing(apps: Int, servers total: Int) -> String {
        let who = apps == 1 ? "1 app already runs" : "\(apps) apps already run"
        return "\(Glyph.done.rawValue) \(who) \(total == 1 ? "the 1 MCP server" : "all \(total) MCP servers") through rv."
    }

    /// The calm ending: how many more go through rv, out of how many.
    static func success(_ survey: MCPAdoptionSurvey, manual: Set<String>, took: TimeInterval?) -> String {
        let taken = survey.rows.filter { $0.isAdopted && ($0.host != .codex || manual.contains($0.name) == false) }.count
        let governed = survey.rows.filter { $0.verdict == .governed }.count
        let timing = took.flatMap(seconds).map { "  " + $0 } ?? ""
        let now = taken + governed
        let headline = governed == 0 && now == survey.found
            ? (survey.hosts.count == 1 ? "\(survey.hosts[0].displayName) is ready." : "\(plural(taken, "server")) go through rv.")
            : "\(taken == 1 ? "1 more server goes" : "\(taken) more servers go") through rv. \(now) of \(survey.found) now."
        return "\(Glyph.done.rawValue) \(headline)\(timing)"
    }

    /// Codex entries rv could not rewrite as their own table.
    static func manualLines(_ steps: [String]) -> [String] {
        guard steps.isEmpty == false else { return [] }
        return ["\(Glyph.watched.rawValue) Codex keeps \(steps.count == 1 ? "1 server" : "\(steps.count) servers") where rv can't rewrite it; run \(steps.count == 1 ? "this" : "these")"]
            + steps.map { "    " + MCPDisplayedText.field($0) }
    }

    // MARK: - remove

    /// `rv mcp remove`: what goes back, as a diff.
    static func removal(_ changes: [MCPRouteChange], relaid: Set<String>, hosts: [MCPHost], home: URL) -> [String] {
        guard changes.isEmpty == false else {
            return ["\(Glyph.rv.rawValue) rv has nothing to put back in \(hostList(hosts))"]
        }
        let changed = MCPHost.allCases.filter { host in changes.contains { $0.host == host } }
        // rv's own one entry comes out; it is not a server put back.
        let back = changes.filter { $0.after.hasSuffix(": (none)") == false }.count
        let headline = back == 0
            ? "rv takes its entry out of \(hostList(changed))"
            : "rv puts back \(back == 1 ? "1 server" : "\(back) servers") in \(hostList(changed))"
        return ["\(Glyph.rv.rawValue) \(headline)"] + diff(changes, relaid: Array(relaid), home: home)
    }

    /// `✓ Cursor is back as it was.` and anything undo had to leave.
    static func removed(changed all: [String], skipped: [String], hosts: [MCPHost]) -> [String] {
        let changed = all.filter { $0.hasPrefix(MCPHostSetup.oneEntryName + " (") == false }
        let headline = skipped.isEmpty && hosts.count == 1
            ? "\(Glyph.done.rawValue) \(hosts[0].displayName) is back as it was."
            : "\(Glyph.done.rawValue) \(changed.count == 1 ? "1 server is back as it was." : "\(changed.count) servers are back as they were.")"
        return [headline]
            + skipped.map { "\(Glyph.stopped.rawValue) \($0)" }
            + ["  rv's mcp.json and keys stay; these hosts no longer use them"]
    }
}
