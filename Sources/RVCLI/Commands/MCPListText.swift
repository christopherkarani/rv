import Foundation
import RVDomain
import RVMCP
import RVTheme

extension MCPRun {
    /// `rv mcp list` (and bare `rv mcp` off a person's terminal): the
    /// `◆ rv mcp` header with mcp.json's counts on the right, each host
    /// file in bold with its entries under it, the summary, then the fix
    /// for every `off` row as the `>` lines last. A pipe gets the same
    /// words with no colour.
    ///
    /// `servers`: the ones rv runs itself, each with its state. The apps'
    /// files name rv alone, so without these the list would not say which.
    static func listText(
        _ report: Report, servers: [(name: String, state: String, runs: String)] = [], home: URL, ink: Ink = Ink(colorOffPalette),
        width: Int = 80
    ) -> String {
        let counts = "mcp.json: \(report.servers) gateway, \(report.direct) direct, \(report.blocked) blocked"
        var lines = [ink.header(CommandVocabulary.Command.mcp.rawValue, right: counts, width: width)]
        if servers.isEmpty == false {
            lines += ["", "  " + ink.name("rv runs these, for every agent and box")]
            let name = min(28, servers.map { reviewField($0.name).count }.max() ?? 0), state = servers.map(\.state.count).max() ?? 0
            lines += servers.map {
                "    \(MCPGlance.pad(reviewField($0.name), name))  \(MCPGlance.pad($0.state, state))  \(ink.detail(reviewField($0.runs)))"
            }
        }
        var currentFile: String?
        let shownNames = report.rows.map { reviewField($0.name) }
        let nameWidth = min(28, shownNames.map(\.count).max() ?? 0)
        for row in report.rows {
            let file = "\(reviewField(row.host)) (\(row.scope == "user" ? "user" : "project"), \(reviewField(abbreviate(row.configPath, home: home))))"
            if file != currentFile {
                lines.append("")
                lines.append("  " + ink.name(file))
                currentFile = file
            }
            let name = reviewField(row.name)
            let padded = name.padding(toLength: max(nameWidth, name.count), withPad: " ", startingAt: 0)
            let status = reviewField(row.status).padding(toLength: 10, withPad: " ", startingAt: 0)
            lines.append("    \(padded)  \(ink.paint(status, tone(row.status)))  \(ink.detail(reviewField(row.command)))")
            let gutter = "    " + String(repeating: " ", count: max(nameWidth, name.count)) + "  "
            if let reason = row.offReason {
                lines.append(gutter + ink.stopped + " " + reviewField(reason))
            }
            var details: [String] = []
            if row.environmentNames.isEmpty == false { details.append("env " + capped(row.environmentNames.map(reviewField))) }
            if row.headerNames.isEmpty == false { details.append("headers " + row.headerNames.map(reviewField).joined(separator: ", ")) }
            if row.plaintextCredentials.isEmpty == false {
                details.append("plaintext credential: " + row.plaintextCredentials.map(reviewField).joined(separator: ", "))
            }
            if details.isEmpty == false {
                lines.append(gutter + ink.detail(details.joined(separator: " · ")))
            }
        }
        var notes = problemLines(report, home: home)
        if let problem = report.integrityProblem { notes.append("warning: " + reviewField(problem)) }
        notes += sandboxAuditLines(report)
        if report.rows.isEmpty == false {
            lines += ["", "  " + ink.detail(summary(report))]
        } else if notes.isEmpty == false {
            lines.append("")
        }
        lines += notes
        let next = nextLines(report)
        if next.isEmpty == false {
            lines.append("")
            lines += next.map { line in
                line.hasPrefix(CommandVocabulary.Glyph.next.rawValue + " ")
                    ? ink.hintMark + " " + ink.command(String(line.dropFirst(2))) : line
            }
        } else if report.rows.isEmpty, servers.isEmpty {
            lines += ["", ink.hintMark + " Nothing here yet. Add one: " + ink.command("rv mcp add")]
        }
        return lines.joined(separator: "\n") + "\n"
    }

    /// The colour of a host entry's status word; the word carries the meaning.
    static func tone(_ status: String) -> Tone {
        switch MCPEntryStatus(rawValue: status) {
        case .governed?: .good
        case .off?, .bypass?, .unreviewed?: .warn
        case .blocked?, .dangling?: .bad
        case .direct?: .plain
        case .disabled?, nil: .detail
        }
    }
}
