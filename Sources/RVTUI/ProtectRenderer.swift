import RVPresentation
import RVTheme

/// `rv protect`'s screens in rv ink (mockup
/// https://claude.ai/artifact/SWuCunYJVTBKNGmwj42E8V, approved 18 Dec 2026).
/// Pure: the command decides the motion, this decides the words.
public enum ProtectRenderer {
    /// Bare `rv protect`, in three parts so the command can show the
    /// "On this Mac" look-up as its own step: `head`, then `macHeading`
    /// (the step's line) and `mac`, then `tail`. `mac` is empty when rv
    /// found nothing to suggest.
    public struct Overview: Equatable, Sendable {
        public var head: [String]
        public var macHeading: String?
        public var mac: [String]
        public var tail: [String]

        public var lines: [String] { head + (macHeading.map { [$0] } ?? []) + mac + tail }
    }

    public static func overview(_ model: ProtectOverview, ink: Ink, width: Int = 80) -> Overview {
        var head: [String] = []
        let tools = model.toolCount == 1 ? "1 tool" : "\(model.toolCount) tools"
        let rules = model.rules.count == 1 ? "1 rule of yours" : "\(model.rules.count) rules of yours"
        // ` rv  protect  ON        12 tools and 1 rule of yours`.
        let pill: Verdict = model.observing ? .watching : (model.toolCount == 0 && model.rules.isEmpty ? .off : .on)
        head.append(ink.header(
            "protect", pill: pill, right: "protecting \(tools)" + (model.rules.isEmpty ? "" : " and \(rules)"),
            width: min(width, 80)))
        if model.observing {
            head.append("\(ink.watched) Observe mode: nothing stops; would-stops go to \(ink.command("rv log"))")
        }
        if model.configUnreadable {
            head.append("\(ink.stopped) rv can't read \(model.configFile), so every tool it knows is protected")
            head.append("  " + ink.detail("until you fix or remove that file"))
        } else if model.skippedLines.isEmpty == false {
            let count = max(1, model.skippedCount)
            head.append("\(ink.watched) \(count == 1 ? "1 line" : "\(count) lines") in \(model.configFile) \(count == 1 ? "is" : "are") skipped")
            head += model.skippedLines.map { "  " + ink.detail($0) }
        }

        let all = model.fromTheStart + model.added
        let nameWidth = max(9, (all.map(\.name.count).max() ?? 0) + 2)
        let stopsWidth = (all.compactMap(\.stops).map(\.count).max() ?? 0) + 3
        func row(_ tool: ProtectOverview.Tool) -> String {
            let name = pad(tool.name, nameWidth)
            let stops = ink.detail(pad(tool.stops ?? "", stopsWidth))
            var checks = tool.checks == 1 ? "1 check" : "\(tool.checks) checks"
            if tool.requiredByTeam { checks += " · your team" }
            return "  \(ink.done) \(name)\(stops)\(ink.detail(checks))"
        }
        if model.fromTheStart.isEmpty == false {
            head += ["", "  " + ink.detail("On from the start")] + model.fromTheStart.map(row)
        }
        if model.added.isEmpty == false || model.rules.isEmpty == false || model.broken.isEmpty == false {
            head += ["", "  " + ink.detail("You added")] + model.added.map(row)
            for rule in model.rules {
                let quoted = "\"\(rule.words)\""
                let gap = max(2, nameWidth + stopsWidth - quoted.count)
                let tag = rule.minutesLeft.map { "your rule · ends in \($0)m" } ?? "your rule"
                head.append("  \(ink.done) \(ink.name(quoted))\(String(repeating: " ", count: gap))\(ink.detail(tag))")
            }
            for broken in model.broken {
                head.append("  \(ink.stopped) \(pad(broken.name, nameWidth))\(ink.detail("didn't load: \(broken.why)"))")
            }
        }
        if all.isEmpty && model.rules.isEmpty {
            head += ["", "  " + ink.detail("Nothing is protected.")]
        }

        var macHeading: String?
        var mac: [String] = []
        if model.notYet.isEmpty == false {
            head.append("")
            macHeading = "  " + ink.detail("On this Mac, not protected yet")
            mac = wrap(model.notYet.map { "\(ink.detail("○")) \($0)" }, plain: model.notYet.map { "○ \($0)" }, indent: "  ")
        }

        var tail = [""]
        // One next step, last: what's wrong, else what to protect.
        if let broken = model.broken.first {
            tail.append(ink.hint("See what's wrong:", command: broken.command))
        } else if let next = model.notYetCommand {
            tail.append(ink.hint("Protect one:", command: "rv protect \(next)"))
        } else if all.isEmpty {
            tail.append(ink.hint("Protect a tool:", command: "rv protect redis"))
        } else {
            tail.append(ink.hint("Every tool rv knows:", command: "rv protect --all"))
        }
        return Overview(head: head, macHeading: macHeading, mac: mac, tail: tail)
    }

    /// `rv protect --all`: one screen, grouped by kind.
    public static func catalog(_ model: ProtectCatalog, ink: Ink, width: Int = 72) -> [String] {
        var lines = [ink.header("protect", note: "--all", right: "can protect \(model.total) tools · \(model.on) on", width: width + 8), ""]
        let label = (model.kinds.map(\.name.count).max() ?? 0) + 2
        for kind in model.kinds {
            let cells = kind.tools.map { ($0.on ? ink.done : ink.detail("○")) + " " + $0.name }
            let plain = kind.tools.map { "○ " + $0.name }
            let rows = wrap(cells, plain: plain, indent: "", width: width - label - 2)
            for (index, row) in rows.enumerated() {
                let lead = index == 0 ? ink.detail(pad(kind.name, label)) : String(repeating: " ", count: label)
                lines.append("  " + lead + row)
            }
        }
        lines += ["", ink.hint("Protect one:", command: "rv protect postgres"),
                  ink.hint("What one stops:", command: "rv protect stripe --details")]
        return lines
    }

    /// `rv protect redis` when Redis is already on (`limit` 4), and
    /// `rv protect redis --details` (every check).
    public static func details(_ model: ProtectDetails, ink: Ink, limit: Int?) -> [String] {
        var lines: [String] = []
        if model.on {
            lines.append(limit == nil
                ? "\(ink.done) \(model.name) is protected \(ink.detail("· \(model.checks.count) checks"))"
                : "\(ink.done) \(model.name) is already protected")
        } else {
            lines.append("\(ink.detail("○")) \(model.name) isn't protected \(ink.detail("· \(model.checks.count) checks when on"))")
        }
        let shown = limit.map { Array(model.checks.prefix($0)) } ?? model.checks
        if shown.isEmpty == false {
            lines += ["", "  " + ink.detail(model.on ? "Stops agents from" : "Would stop agents from")]
            let width = (shown.map(\.command.count).max() ?? 0) + 3
            for check in shown {
                lines.append("  \(ink.stopped) \(pad(check.command, width))\(ink.detail(check.harm))")
            }
            let more = model.checks.count - shown.count
            if more > 0 {
                lines.append("  " + ink.detail("+ \(more) more:") + " " + ink.command("rv protect \(model.tool) --details"))
            }
        }
        lines.append("")
        lines.append(model.on
            ? ink.hint("Turn it off:", command: "rv protect \(model.tool) off") + ink.detail(Screen.ownerTail)
            : ink.hint("Protect it:", command: "rv protect \(model.tool)"))
        return lines
    }

    /// `rv protect atlas`: no such tool.
    public static func unknown(typed: String, closest: (command: String, name: String)?, ink: Ink) -> String {
        var lines = ["\(ink.stopped) rv doesn't have a tool called \(typed)", ""]
        if let closest {
            lines.append("  " + ink.detail("Closest:"))
            lines.append("    " + ink.command(pad("rv protect \(closest.command)", 24)) + ink.detail(closest.name))
        }
        lines.append("  " + ink.detail("Or say what to stop:"))
        lines.append("    " + ink.command("rv protect \"never run \(typed) …\""))
        lines += ["", ink.hint("Every tool rv knows:", command: "rv protect --all")]
        return lines.joined(separator: "\n") + "\n"
    }

    // MARK: Layout

    static func pad(_ text: String, _ width: Int) -> String {
        text.count >= width ? text + " " : text + String(repeating: " ", count: width - text.count)
    }

    /// Cells two spaces apart, wrapped at `width` visible characters.
    /// `plain` is each cell without ink, for measuring.
    static func wrap(_ cells: [String], plain: [String], indent: String, width: Int = 70) -> [String] {
        var rows: [String] = []
        var row = ""
        var used = 0
        for (cell, bare) in zip(cells, plain) {
            let add = (used == 0 ? 0 : 2) + bare.count
            if used > 0, used + add > width {
                rows.append(indent + row)
                row = ""
                used = 0
            }
            row += (used == 0 ? "" : "  ") + cell
            used += used == 0 ? bare.count : add
        }
        if used > 0 { rows.append(indent + row) }
        return rows
    }
}
