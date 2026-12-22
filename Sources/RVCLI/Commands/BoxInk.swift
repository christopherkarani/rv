import RVDomain
import RVTheme

/// `rv box` colours only its glyphs, as the policy refusals and the
/// secrets hook do: red `✕`, a grey `>` before the next step, green `✓`, amber `◐`, and the
/// bold for rv's `◆`. Every word stays in the terminal's own colour.
/// A colour-off palette passes the text through unchanged.
enum BoxInk {
    private typealias Glyph = CommandVocabulary.Glyph

    /// `text` with the glyph that leads each line painted.
    static func paint(_ text: String, palette: Palette) -> String {
        guard palette.colorsEnabled else { return text }
        return text.split(separator: "\n", omittingEmptySubsequences: false)
            .map { paintLine(String($0), palette: palette) }
            .joined(separator: "\n")
    }

    /// The palette for one output stream: colour only on a terminal, and
    /// never under `NO_COLOR`, `TERM=dumb` or `CI`.
    static func palette(isTerminal: Bool, environment: [String: String]) -> Palette {
        let probe = ThemeProbeFactory.make(
            jsonFlag: false, robotFlag: false, plainFlag: false, noColorFlag: false,
            stdinIsTTY: isTerminal, stdoutIsTTY: isTerminal, environment: environment)
        return probe.palette(mode: .pretty)
    }

    private static func paintLine(_ line: String, palette: Palette) -> String {
        let indent = line.prefix { $0 == " " }
        let body = line.dropFirst(indent.count)
        // rv ink: a way out on its own line, indented four (`    rv keys add`), is blue.
        if indent.count == 4, body.hasPrefix("\(CommandVocabulary.program) ") {
            return indent + Ink(palette).command(String(body))
        }
        guard let first = body.first,
              let glyph = Glyph(rawValue: String(first)),
              body.dropFirst().first.map({ $0 == " " }) ?? true,
              let painted = paint(glyph, ink: Ink(palette))
        else { return line }
        return indent + painted + body.dropFirst()
    }

    private static func paint(_ glyph: Glyph, ink: Ink) -> String? {
        let text = glyph.rawValue
        return switch glyph {
        case .rv: ink.name(text)
        case .stopped: ink.bad(text)
        case .watched: ink.warn(text)
        case .done: ink.good(text)
        case .next: ink.detail(text)
        case .ask: nil
        }
    }
}
