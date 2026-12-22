import Foundation
import RVDomain
import RVPolicy
import RVService
import RVTheme

/// `rv packs` for a pipe, a script or an agent: one line per tool, named
/// the way `rv protect` takes it, with the words on and off, so color
/// never carries the meaning.
enum PacksText {
    static func list(_ sections: [PackToolList.Section], in list: PackToolList, observing: Bool, ink: Ink) -> [String] {
        var lines = [header(list, observing: observing, ink: ink)]
        for problem in list.broken {
            lines += ["", "\(ink.watched) \(name(problem)) didn't load: \(DisplayedText.field(problem.why))",
                      "  " + ink.command("rv packs test \(DisplayedText.field(problem.label))")]
        }
        let hits = sections.flatMap(\.hits)
        let names = (hits.map(\.tool.typed.count).max() ?? 0) + 2
        for section in sections {
            lines.append("")
            if section.title.isEmpty == false { lines.append("  " + ink.detail(section.title)) }
            for hit in section.hits {
                let tool = hit.tool
                let state = pad(word(tool.state), 9)
                lines.append("  " + pad(DisplayedText.field(tool.typed), names) + state
                    + ink.detail(DisplayedText.field(hit.command ?? tool.line)))
            }
        }
        if let first = hits.first?.tool {
            lines += ["", ink.hint("What one stops:", command: "rv packs \(first.typed)")]
            if let off = hits.first(where: { $0.tool.state != .on })?.tool {
                lines.append(ink.hint("Turn one on:", command: "rv protect \(off.typed)"))
            }
        }
        return lines
    }

    /// `rv packs aws`: what it stops, what keeps running, and how to turn
    /// it on. Every stop is listed: a reader here can't ask for more.
    static func one(_ tool: PackTool, ink: Ink) -> [String] {
        var lines = [ink.name(DisplayedText.field(tool.typed)) + "  " + word(tool.state) + "  "
            + ink.detail(DisplayedText.field(tool.line)), ""]
        lines += column("stops", tool.stops, ink: ink)
        lines += column("runs", tool.runs, ink: ink)
        if lines.last?.isEmpty == false { lines.append("") }
        if tool.state != .on { lines.append(ink.hint("Turn it on:", command: "rv protect \(tool.typed)")) }
        lines.append(ink.hint("As data:", command: "rv packs \(tool.typed) --json"))
        return lines
    }

    /// Nothing found: said plainly, with the way to stop it anyway.
    static func none(_ typed: String, rule: String?, ink: Ink) -> String {
        let shown = DisplayedText.field(typed)
        let tool = shown.split(separator: " ").first.map(String.init) ?? shown
        return ink.error(
            "rv has no pack for \(shown)",
            label: ink.detail(rule == nil ? "Start one of your own:" : "Stop it with a rule:"),
            commands: [rule.map { "rv protect \"\($0)\"" } ?? "rv packs new \(packName(tool))"])
    }

    static func header(_ list: PackToolList, observing: Bool, ink: Ink) -> String {
        ink.header("packs", state: observing ? .watching : .on,
                   right: "\(list.onCount) of \(list.tools.count) on" + (observing ? " · watching, nothing stops" : ""))
    }

    static func word(_ state: PackTool.State) -> String {
        switch state {
        case .on: "on"
        case .off: "off"
        case .part(let on, let total): "\(on) of \(total)"
        }
    }

    static func name(_ problem: CustomPackProblem) -> String {
        DisplayedText.field(problem.label.hasPrefix("custom.") ? String(problem.label.dropFirst(7)) : problem.label)
    }

    /// `word` as `rv packs new` takes it: lowercase letters, digits and _.
    static func packName(_ word: String) -> String {
        let name = String(word.lowercased().map { $0.isASCII && ($0.isLetter || $0.isNumber) ? $0 : "_" })
        return name.first?.isLetter == true ? name : "my_pack"
    }

    /// `never run vercel remove`, when rv can read it as a rule and save it.
    static func rule(for typed: String) -> String? {
        let sentence = "never run \(typed.trimmingCharacters(in: .whitespacesAndNewlines))"
        guard case .rule(let preview) = PlainEnglishRuleCompiler().draft(sentence), preview.allowedToSave else { return nil }
        return DisplayedText.field(sentence)
    }

    private static func column(_ word: String, _ commands: [String], ink: Ink) -> [String] {
        commands.enumerated().map { index, command in
            "  " + ink.detail(pad(index == 0 ? word : "", 8)) + DisplayedText.field(command)
        }
    }

    private static func pad(_ text: String, _ width: Int) -> String {
        text + String(repeating: " ", count: max(1, width - text.count))
    }
}
