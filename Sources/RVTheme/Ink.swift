/// rv ink (Chris, 2026-12-11, the Vercel-style CLI): the six inks every
/// command prints with, so the whole CLI reads as one tool.
///
///     plain        what happened
///     detail      grey: details, timings, hints          `[0.6s]`
///     command     blue: anything the person can type    `rv keys add`
///     done        green ✓        watched  amber ◐        stopped  red ✕
///     name        bold: ◆ rv, a command's own name, a key's name
///
/// Results lead with a glyph (◆ ✓ ◐ ✕). Hints and next steps lead with a
/// grey `>` and put the command in blue. A done line ends with its time,
/// grey, in brackets. An error is `✕ what happened`, a blank line, then
/// the command indented four spaces. With colour off every ink is the
/// identity, so piped output is the same words with no escapes. Pure.
public struct Ink: Equatable, Sendable {
    public var palette: Palette

    public init(_ palette: Palette) {
        self.palette = palette
    }

    public var colorsEnabled: Bool { palette.colorsEnabled }

    private func paint(_ text: String, _ code: String) -> String {
        palette.colorsEnabled && code.isEmpty == false ? code + text + palette.reset : text
    }

    // MARK: The six inks

    /// Grey: details, timings and hints.
    public func detail(_ text: String) -> String { paint(text, palette.silver) }
    /// Blue: a command the person can type.
    public func command(_ text: String) -> String { paint(text, palette.command) }
    /// Bold: ◆ rv, a command's own name, a key's name.
    public func name(_ text: String) -> String { paint(text, palette.fact) }
    /// Green.
    public func good(_ text: String) -> String { paint(text, palette.allow) }
    /// Amber.
    public func warn(_ text: String) -> String { paint(text, palette.mark) }
    /// Red.
    public func bad(_ text: String) -> String { paint(text, palette.deny) }

    // MARK: Glyphs

    /// `◆ rv` in bold, or `◆ rv <words>` with the words bold too.
    public func rv(_ words: String = "") -> String {
        name(words.isEmpty ? "◆ rv" : "◆ rv \(words)")
    }

    public var done: String { good("✓") }
    public var watched: String { warn("◐") }
    public var stopped: String { bad("✕") }
    /// The grey `>` a hint or next step starts with.
    public var hintMark: String { detail(">") }

    // MARK: Lines

    /// `✓ text [0.6s]`, the time grey in brackets.
    /// Under 100 ms the time is left off: a read shows no `[0ms]`.
    public func doneLine(_ text: String, seconds: Double? = nil) -> String {
        "\(done) \(text)" + (timingIfWorthIt(seconds).map { " " + $0 } ?? "")
    }

    /// `> Replace it: rv keys add STRIPE_KEY`: a grey `>`, the words, then
    /// the command in blue. Without a command it is a plain hint.
    public func hint(_ words: String, command: String? = nil) -> String {
        guard let command else { return "\(hintMark) \(words)" }
        let lead = words.isEmpty ? "" : words + " "
        return "\(hintMark) \(lead)\(self.command(command))"
    }

    /// `✕ what happened`, a blank line, then each way out indented four
    /// spaces in blue (an optional grey label above them).
    public func error(_ what: String, label: String? = nil, commands: [String]) -> String {
        var lines = ["\(stopped) \(name(what))"]
        if commands.isEmpty == false {
            lines.append("")
            if let label { lines.append("  \(label)") }
            lines += commands.map { "    " + command($0) }
        }
        return lines.joined(separator: "\n") + "\n"
    }

    // MARK: Timing

    /// `[12ms]` under a tenth of a second, `[0.6s]` under ten, `[14s]`
    /// under a minute, `[2m 05s]` past it.
    public static func timing(_ seconds: Double) -> String {
        let value = max(0, seconds)
        if value < 0.1 { return "[\(Int((value * 1000).rounded()))ms]" }
        if value < 10 {
            let tenths = Int((value * 10).rounded())
            return "[\(tenths / 10).\(tenths % 10)s]"
        }
        let whole = Int(value.rounded())
        if whole < 60 { return "[\(whole)s]" }
        let seconds = whole % 60
        return "[\(whole / 60)m \(seconds < 10 ? "0" : "")\(seconds)s]"
    }

    /// The spinner's frames, 80 ms apart.
    public static let spinnerFrames = ["⠋", "⠙", "⠹", "⠸", "⠼", "⠴", "⠦", "⠧", "⠇", "⠏"]
}
