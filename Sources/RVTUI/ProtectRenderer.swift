import Foundation
import RVPresentation
import RVTheme

/// `rv protect`'s screens in rv ink (mockup
/// https://claude.ai/artifact/N6jDhJVBEWzJvKYcPjGEQx, approved 22 Dec 2026).
/// Pure: the command decides the motion, this decides the words.
public enum ProtectRenderer {
    /// Where the counts stand, and the width the page is laid out in.
    static let countColumn = 54, pageWidth = 62

    /// Bare `rv protect`.
    public static func overview(_ model: ProtectOverview, ink: Ink, width: Int = 80) -> [String] {
        let page = min(width, pageWidth)
        var lines = [ink.header(
            "protect", state: model.observing ? .watching : model.tools.isEmpty && model.rules.isEmpty ? .off : .on,
            right: model.observing ? "watching, nothing stops" : "every agent on this Mac", width: page)]
        if model.configUnreadable {
            lines.append("\(ink.stopped) rv can't read \(model.configFile), so every tool it knows is protected")
            lines.append("  " + ink.detail("until you fix or remove that file"))
        } else if model.skippedLines.isEmpty == false {
            let count = max(1, model.skippedCount)
            lines.append("\(ink.watched) \(count == 1 ? "1 line" : "\(count) lines") in \(model.configFile) \(count == 1 ? "is" : "are") skipped")
            lines += model.skippedLines.map { "  " + ink.detail($0) }
        }

        let names = max(11, (model.tools.map(\.name.count).max() ?? 0) + 2)
        // The counts stay in one column, and a narrow terminal cuts the
        // grey words before it cuts a count.
        let column = max(4 + names + 12, min(countColumn, page - 8))
        let counts = model.tools.contains { $0.stopped != nil } || model.rules.contains { $0.stopped != nil }
        lines.append("")
        if counts, model.tools.isEmpty == false || model.rules.isEmpty == false {
            let title = model.observing ? "would stop this week" : "this week"
            lines.append(String(repeating: " ", count: max(0, column - (model.observing ? 12 : 3))) + ink.detail(title))
        }
        let mark = model.observing ? ink.watched : ink.good("●")
        func count(_ stopped: Int?) -> String {
            guard let stopped else { return "" }
            return stopped == 0 ? ink.detail("quiet") : "\(stopped)"
        }
        for tool in model.tools {
            let words = fit([tool.part, tool.stops, tool.requiredByTeam ? "your team" : nil].compactMap { $0 }.joined(separator: " · "),
                            column - 6 - names)
            lines.append("  \(tool.part == nil ? mark : ink.watched) \(pad(tool.name, names))"
                + ink.detail(pad(words, column - 4 - names)) + count(tool.stopped))
        }
        if model.tools.isEmpty && model.rules.isEmpty {
            lines.append("  " + ink.detail("Nothing is protected."))
        }
        if model.rules.isEmpty == false {
            lines += ["", "  " + ink.detail("Yours")]
            for rule in model.rules {
                let ends = rule.minutesLeft.map { "  ends in \($0)m" } ?? ""
                let quoted = "\"" + fit(rule.words, column - 8 - ends.count) + "\""
                lines.append("  \(mark) \(quoted)\(ink.detail(pad(ends, max(1, column - 4 - quoted.count))))\(count(rule.stopped))")
            }
        }
        if model.broken.isEmpty == false {
            lines.append("")
            for broken in model.broken {
                lines.append("  \(ink.stopped) \(broken.name)  \(ink.detail("didn't load: \(broken.why)"))")
                lines.append("      " + ink.command(broken.command))
            }
        }
        if model.off.isEmpty == false {
            lines.append("")
            for off in model.off {
                lines.append("\(ink.warn("▌")) \(ink.warn("▲")) " + (off.until.map {
                    "\(off.name) is off until \($0)  \(ink.detail("then back on by itself"))"
                } ?? "\(off.name) is off  \(ink.command(off.command))"))
            }
        }
        if model.observing == false {
            lines += ["", "  " + ink.detail("Always on  your keys and logins, rv itself, curl | sh")]
        }
        lines.append("")
        if model.observing { lines.append(next("rv hooks all on", "start stopping these", ink)) }
        if model.found > 0 {
            lines.append(next("rv protect found", "\(model.found) more tool\(model.found == 1 ? "" : "s") on this Mac", ink))
        }
        lines.append(next("rv packs", "all \(model.known) tools rv knows", ink))
        return lines
    }

    /// `rv protect git`: what it stops, what runs with a way back, and what
    /// the owner lets run. `limit`: how many quiet stops to fill up to.
    public static func details(_ model: ProtectDetails, ink: Ink, limit: Int?, width: Int = 80) -> [String] {
        let on = model.state == .on
        let word = switch model.state {
        case .on: model.observing ? "watching, nothing stops" : "on"
        case .off: "off"
        case .offUntil(let time): "off until \(time)"
        }
        var lines = [ink.header(
            "protect · \(model.tool)", state: on ? (model.observing ? .watching : .on) : model.state == .off ? .off : .watching,
            right: word, width: min(width, pageWidth))]
        let hit = model.checks.count { $0.stopped > 0 }
        let shown = limit.map { Array(model.checks.prefix(max($0, min(hit, 8)))) } ?? model.checks
        if shown.isEmpty == false {
            lines += ["", "  " + ink.detail(on && model.observing == false ? "Stops" : "Would stop")]
            let widest = min(max(26, (shown.map(\.command.count).max() ?? 0) + 2), 46)
            let harms = shown.map { fit($0.harm, max(12, width - 6 - max(widest, $0.command.count + 1) - 5)) }
            // The counts of the ones that stopped something, in one column.
            let harmWidth = (zip(shown, harms).filter { $0.0.stopped > 0 }.map(\.1.count).max() ?? 0) + 2
            for (check, harm) in zip(shown, harms) {
                let words = check.stopped == 0 ? ink.detail(harm) : ink.detail(pad(harm, harmWidth)) + "\(check.stopped)"
                lines.append("    \(ink.stopped) \(pad(check.command, widest))\(words)")
            }
            let more = model.checks.count - shown.count
            if more > 0 {
                let quiet = model.checks.dropFirst(shown.count).allSatisfy { $0.stopped == 0 } && hit > 0
                lines.append("    " + ink.detail("+ \(more) more\(quiet ? ", quiet this week" : "")"))
            }
        }
        if model.undoable.isEmpty == false {
            lines += ["", "  " + ink.detail("Runs, and rv undo brings it back")]
            lines += (limit == nil ? model.undoable : Array(model.undoable.prefix(3))).map { "    \(ink.warn("↺")) \($0)" }
        }
        if model.allowed.isEmpty == false {
            lines += ["", "  " + ink.detail("Allowed by you")]
            let widest = (model.allowed.map(\.command.count).max() ?? 0) + 3
            lines += model.allowed.map { "    \(ink.detail("○")) \(pad($0.command, max(26, widest)))\(ink.detail($0.note))" }
        }
        lines.append("")
        if on {
            if let example = model.allowExample, model.allowed.isEmpty {
                lines.append(next("rv protect \(model.tool) allow \"\(example)\"", "one command, one project", ink, width: width))
            }
            if shown.count < model.checks.count {
                lines.append(next("rv protect \(model.tool) --details", "all \(model.checks.count)", ink, width: width))
            }
            lines.append(next("rv protect \(model.tool) off", "for an hour, today or longer", ink, width: width))
        } else {
            lines.append(next("rv protect \(model.tool) on", model.state == .off ? "turn it on" : "back on now", ink, width: width))
        }
        return lines
    }

    /// `  > rv packs   all 71 tools`: a command, and what it does in grey.
    /// Narrower than both, only the command.
    public static func next(_ command: String, _ what: String, _ ink: Ink, width: Int = 80) -> String {
        "  \(ink.hintMark) \(ink.command(command))"
            + (what.isEmpty || command.count + what.count + 7 > width ? "" : "   " + ink.detail(what))
    }

    /// `text` in `width` visible characters, cut with `…`.
    static func fit(_ text: String, _ width: Int) -> String {
        text.count <= width ? text : String(text.prefix(max(0, width - 1))).trimmingCharacters(in: .whitespaces) + "…"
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
        lines += ["", ink.hint("Every tool rv knows:", command: "rv packs")]
        return lines.joined(separator: "\n") + "\n"
    }

    // MARK: Layout

    public static func padded(_ text: String, _ width: Int) -> String { pad(text, width) }

    static func pad(_ text: String, _ width: Int) -> String {
        text.count >= width ? text + " " : text + String(repeating: " ", count: width - text.count)
    }
}
