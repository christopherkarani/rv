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
        var lines: [String] = []
        if model.title.isEmpty == false || model.blurb.isEmpty == false {
            lines.append(brandLine(model, palette: palette))
        }

        for section in model.sections where section.rows.isEmpty == false {
            appendBlank(&lines)
            lines.append(paint(section.heading, slot: palette.silver, reset: palette.reset))
            // One long name (a full usage line) must not push every
            // description in the section far right: names past the cap get
            // their description on the next line instead.
            let fitting = section.rows.map(\.name.count).filter { $0 <= Self.nameColumnCap }
            let nameWidth = fitting.max() ?? Self.nameColumnCap
            let nameInk = section.accentNames ? palette.allow : palette.fact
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
            lines.append(paint("Examples", slot: palette.silver, reset: palette.reset))
            for example in model.examples {
                let prefix = paint("  → ", slot: palette.silver, reset: palette.reset)
                lines.append(prefix + example)
            }
        }

        if model.next.isEmpty == false, model.nextHeading.isEmpty {
            // No heading: `  → rv setup    wire your agents`, the command
            // last on the page and ready to copy (North Star v2).
            appendBlank(&lines)
            let nameWidth = model.next.map(\.command.count).max() ?? 0
            for item in model.next {
                let head = paint("\(CommandVocabulary.Glyph.next.rawValue) \(item.command)", slot: palette.heading, reset: palette.reset)
                let gap = String(repeating: " ", count: nameWidth - item.command.count + 4)
                lines.append("  \(head)\(gap)\(item.description)")
            }
        } else if model.next.isEmpty == false {
            appendBlank(&lines)
            lines.append(paint(model.nextHeading, slot: palette.silver, reset: palette.reset))
            let nameWidth = model.next.map(\.command.count).max() ?? 0
            for item in model.next {
                let name = padRight(item.command, to: nameWidth)
                let paintedName = paint(name, slot: palette.fact, reset: palette.reset)
                let desc = paint(item.description, slot: palette.silver, reset: palette.reset)
                lines.append("  \(paintedName)  \(desc)")
            }
        }

        return lines
    }

    private func appendBlank(_ lines: inout [String]) {
        if lines.isEmpty == false {
            lines.append("")
        }
    }

    private func brandLine(_ model: HelpViewModel, palette: Palette) -> String {
        let title = paint(model.title, slot: palette.fact, reset: palette.reset)
        if model.blurb.isEmpty {
            return title
        }
        let blurb = paint(model.blurb, slot: palette.silver, reset: palette.reset)
        return "\(title)  \(blurb)"
    }

    private func renderRow(
        _ row: HelpRow,
        nameWidth: Int,
        nameInk: String,
        palette: Palette
    ) -> [String] {
        if row.description.isEmpty {
            return ["  \(row.name)"]
        }
        let desc = paint(row.description, slot: palette.silver, reset: palette.reset)
        if row.name.count > nameWidth {
            let paintedName = paint(row.name, slot: nameInk, reset: palette.reset)
            return ["  \(paintedName)", "  \(String(repeating: " ", count: nameWidth))  \(desc)"]
        }
        let name = padRight(row.name, to: nameWidth)
        let paintedName = paint(name, slot: nameInk, reset: palette.reset)
        return ["  \(paintedName)  \(desc)"]
    }

    /// rv ink's front door, Vercel's `--help` shape:
    ///
    ///     rv 0.4.0
    ///
    ///     ◆ rv [command]
    ///       Your agent gets its own computer. You keep yours.
    ///
    ///     Every day:
    ///       claude        Start Claude in its own box, signed in
    ///
    ///     One door down:
    ///       log  why  protect  mcp  doctor
    ///
    ///     Examples:
    ///       Start Claude in its own box, in this folder
    ///         rv claude
    ///
    ///     Every command, old names too: rv help all
    func renderFront(_ model: HelpViewModel, palette: Palette) -> [String] {
        let ink = Ink(palette)
        var lines: [String] = []
        if model.version.isEmpty == false { lines += [ink.detail(model.version), ""] }
        lines.append(ink.name(model.title) + " [command]")
        if model.blurb.isEmpty == false { lines.append("  " + model.blurb) }
        for section in model.sections where section.rows.isEmpty == false {
            lines.append("")
            if section.compact {
                lines.append(ink.detail(section.heading + ":"))
                lines.append(ink.detail("  " + section.rows.map(\.name).joined(separator: "  ")))
                continue
            }
            lines.append(section.heading + ":")
            let width = min(section.rows.map(\.name.count).max() ?? 0, Self.nameColumnCap)
            for row in section.rows {
                lines.append("  " + padRight(row.name, to: width) + "  " + row.description)
            }
        }
        if model.next.isEmpty == false {
            lines += ["", "Examples:"]
            for item in model.next {
                lines.append("  " + ink.detail(item.description))
                lines.append("    " + ink.command(item.command))
            }
        }
        if let footer = model.footer {
            lines += ["", ink.detail(footer.description + ":") + " " + ink.command(footer.command)]
        }
        return lines
    }
}
