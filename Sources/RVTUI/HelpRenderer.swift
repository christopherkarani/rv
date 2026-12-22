import RVDomain
import RVPresentation
import RVTheme

/// Vercel-quiet help: silver chrome + bold names. Green only on “start here” names.
public struct HelpRenderer: FrameRenderer {
    /// Widest name column a section pads to.
    static let nameColumnCap = 36

    public init() {}

    public func render(_ model: HelpViewModel, palette: Palette) -> [String] {
        if model.front { return renderFront(model, palette: palette) }
        if model.short { return renderShort(model, palette: palette) }
        var lines: [String] = []
        if model.title.isEmpty == false || model.blurb.isEmpty == false {
            lines.append(brandLine(model, palette: palette))
        }

        for section in model.sections where section.rows.isEmpty == false {
            appendBlank(&lines)
            lines.append(Ink(palette).detail(section.heading))
            // One long name (a full usage line) must not push every
            // description in the section far right: names past the cap get
            // their description on the next line instead.
            let fitting = section.rows.map(\.name.count).filter { $0 <= Self.nameColumnCap }
            let nameWidth = fitting.max() ?? Self.nameColumnCap
            let nameInk: Tone = section.accentNames ? .good : .name
            for row in section.rows {
                lines.append(contentsOf: renderRow(
                    row,
                    nameWidth: nameWidth,
                    nameInk: nameInk,
                    palette: palette
                ))
            }
        }

        if model.examples.isEmpty == false {
            appendBlank(&lines)
            lines.append(Ink(palette).detail("Examples"))
            for example in model.examples {
                lines.append("  " + Ink(palette).command(example))
            }
        }

        if model.next.isEmpty == false, model.nextHeading.isEmpty {
            // No heading: `> Wire your agents: rv setup`, the command
            // last on the page and ready to copy (the one look).
            appendBlank(&lines)
            let ink = Ink(palette)
            for item in model.next {
                lines.append(ink.hint(Self.nextWords(item.description), command: item.command))
            }
        } else if model.next.isEmpty == false {
            appendBlank(&lines)
            lines.append(Ink(palette).detail(model.nextHeading))
            let nameWidth = model.next.map(\.command.count).max() ?? 0
            for item in model.next {
                let name = padRight(item.command, to: nameWidth)
                let paintedName = Ink(palette).name(name)
                let desc = Ink(palette).detail(item.description)
                lines.append("  \(paintedName)  \(desc)")
            }
        }

        return lines
    }

    /// `wire your agents` as the words before a next step's command:
    /// `Wire your agents:`. No words, no colon.
    public static func nextWords(_ description: String) -> String {
        guard let first = description.first else { return "" }
        return first.uppercased() + description.dropFirst() + ":"
    }

    private func appendBlank(_ lines: inout [String]) {
        if lines.isEmpty == false {
            lines.append("")
        }
    }

    private func brandLine(_ model: HelpViewModel, palette: Palette) -> String {
        let title = Ink(palette).name(model.title)
        if model.blurb.isEmpty {
            return title
        }
        let blurb = Ink(palette).detail(model.blurb)
        return "\(title)  \(blurb)"
    }

    private func renderRow(
        _ row: HelpRow,
        nameWidth: Int,
        nameInk: Tone,
        palette: Palette
    ) -> [String] {
        if row.description.isEmpty {
            return ["  \(row.name)"]
        }
        let desc = Ink(palette).detail(row.description)
        if row.name.count > nameWidth {
            let paintedName = Ink(palette).paint(row.name, nameInk)
            return ["  \(paintedName)", "  \(String(repeating: " ", count: nameWidth))  \(desc)"]
        }
        let name = padRight(row.name, to: nameWidth)
        let paintedName = Ink(palette).paint(name, nameInk)
        return ["  \(paintedName)  \(desc)"]
    }

    /// rv ink's front door, round two (see `HelpCatalog.root`):
    ///
    ///     rv 0.4.0 · ● 10 agents covered
    ///
    ///     ◆ rv  Your agent gets its own computer. You keep yours.
    ///
    ///     Start an agent:
    ///       claude  codex  agy  pi  each in its own box, signed in
    ///
    ///     Also:  log  why  protect  mcp  doctor
    ///
    ///     Examples:
    ///       Start Claude in this folder   rv claude
    ///
    ///     > Ask by job: rv help "undo a delete"  · every command: rv help all
    func renderFront(_ model: HelpViewModel, palette: Palette) -> [String] {
        let ink = Ink(palette)
        var lines: [String] = []
        if model.version.isEmpty == false {
            lines += [ink.detail(model.version) + standing(model.standing, ink: ink), ""]
        }
        lines.append(ink.name(model.title) + (model.blurb.isEmpty ? "" : "  " + model.blurb))
        for section in model.sections where section.rows.isEmpty == false {
            lines.append("")
            if section.compact {
                lines.append(section.heading + ":  " + ink.detail(section.rows.map(\.name).joined(separator: "  ")))
                continue
            }
            lines.append(section.heading + ":")
            let width = min(section.rows.map(\.name.count).max() ?? 0, Self.nameColumnCap)
            for row in section.rows {
                lines.append("  " + ink.name(padRight(row.name, to: width)) + "  " + ink.detail(row.description))
            }
        }
        lines += examples(model.next, ink: ink)
        lines += footer(model, ink: ink)
        return lines
    }

    /// `· ● 10 agents covered` after the version.
    private func standing(_ standing: HelpStanding?, ink: Ink) -> String {
        switch standing {
        case nil: return ""
        case .covered(let agents):
            return ink.detail(" · ") + ink.good("●") + ink.detail(" \(agents == 1 ? "1 agent" : "\(agents) agents") covered")
        case .observing(let agents):
            return ink.detail(" · ") + ink.watched + ink.detail(" observing \(agents == 1 ? "1 agent" : "\(agents) agents") ·")
                + " stop with " + ink.command("\(CommandVocabulary.Command.observe.invocation) off")
        case .notSetUp(let start):
            return ink.detail(" · ") + ink.mark(.off) + ink.detail(" not set up ·") + " start here: " + ink.command(start)
        }
    }

    /// `Examples:` with each job grey and its command blue on one line.
    private func examples(_ items: [HelpNextItem], ink: Ink) -> [String] {
        guard items.isEmpty == false else { return [] }
        let width = items.map(\.description.count).max() ?? 0
        return ["", "Examples:"] + items.map { item in
            item.description.isEmpty
                ? "  " + ink.command(item.command)
                : "  " + ink.detail(padRight(item.description, to: width)) + "   " + ink.command(item.command)
        }
    }

    /// `> Ask by job: rv help "…"  · every command: rv help all`.
    private func footer(_ model: HelpViewModel, ink: Ink) -> [String] {
        guard let footer = model.footer else { return [] }
        var line = ink.hint(footer.description + ":", command: footer.command)
        if let tail = model.footerTail {
            line += "  " + ink.detail("· \(tail.description):") + " " + ink.command(tail.command)
        }
        return ["", line]
    }

    /// One word's page in rv ink: `◆ rv keys  blurb`, `Usage:` with each
    /// command blue and its reason grey, `Examples:` as jobs, then one
    /// grey line pointing at every option.
    func renderShort(_ model: HelpViewModel, palette: Palette) -> [String] {
        let ink = Ink(palette)
        var lines = [ink.name(model.title) + (model.blurb.isEmpty ? "" : "  " + model.blurb)]
        for section in model.sections where section.rows.isEmpty == false {
            lines += ["", section.heading + ":"]
            let fitting = section.rows.map(\.name.count).filter { $0 <= Self.nameColumnCap }
            let width = fitting.max() ?? Self.nameColumnCap
            for row in section.rows {
                if row.description.isEmpty {
                    lines.append("  " + ink.command(row.name))
                } else if row.name.count > width {
                    lines.append("  " + ink.command(row.name))
                    lines.append("  " + String(repeating: " ", count: width) + "  " + ink.detail(row.description))
                } else {
                    lines.append("  " + ink.command(padRight(row.name, to: width)) + "  " + ink.detail(row.description))
                }
            }
        }
        lines += examples(model.next, ink: ink)
        lines += footer(model, ink: ink)
        return lines
    }
}
