import Foundation
import RVDomain
import RVTheme

/// The words `rv claude`, `rv codex` and `rv agy` print, Vercel-CLI style:
/// one header, then each step resolves to one `✓` line with its details
/// dim and its time in brackets. Pure; `BoxRun` and `LoginFirstRun` write.
enum BoxFrontDoorLines {
    private typealias Glyph = CommandVocabulary.Glyph

    /// `◆ rv claude  ~/rv_test`
    static func header(agent: String, project: String, home: String?, palette: Palette) -> String {
        let place = DisplayedText.field(BoxPlan.displayPath(project, home: home))
        return "\(palette.heading)\(Glyph.rv.rawValue)\(palette.reset) rv \(agent)  \(dim(place, palette))\n"
    }

    /// What the wall is called on the ready line.
    static func wallName(_ wall: BoxWall) -> String {
        switch wall {
        case .linux: "Linux micro-VM"
        case .cage: "Mac cage"
        case .mac: "macOS VM"
        }
    }

    /// The one line said when the micro-VM was not taken, under the header:
    /// `  Mac cage · the micro-VM needs macOS 26 or later`.
    static func fallbackLine(wall: BoxWall, reason: String, palette: Palette) -> String {
        "  " + dim("\(wallName(wall)) · \(reason)", palette) + "\n"
    }

    /// `✓ Box ready  Linux micro-VM · …  [2.1s]`, then the next step when
    /// keys still need one, and the keys hint on a first start.
    static func readyLines(
        wall: BoxWall, seconds: Double, firstStart: Bool, next: String?, palette: Palette
    ) -> String {
        var detail = wallName(wall)
        if firstStart { detail += " · your folder stays untouched until you keep changes" }
        var text = "\(palette.allow)\(Glyph.done.rawValue)\(palette.reset) Box ready  "
            + dim("\(detail)  \(timing(seconds))", palette) + "\n"
        if firstStart, wall == .linux {
            text += "  " + dim("Ctrl-] d steps away and leaves it running", palette) + "\n"
        }
        // Said once, on the first start: what rv undo can't take back.
        if firstStart { text += "  " + dim(HelpCatalog.undoLimit, palette) + "\n" }
        if let next { text += "  \(palette.trace)\(Glyph.next.rawValue)\(palette.reset) \(next)\n" }
        return text
    }

    /// `✓ Signed in to Claude  [14s]`
    static func signedInLine(_ name: String, seconds: Double, palette: Palette) -> String {
        "\(palette.allow)\(Glyph.done.rawValue)\(palette.reset) Signed in to \(name)  \(dim(timing(seconds), palette))\n"
    }

    /// `◐ Not signed in to Claude: why` and the command for later.
    static func notSignedInLines(_ name: String, why: String, later: String, palette: Palette) -> String {
        "\(palette.mark)\(Glyph.watched.rawValue)\(palette.reset) Not signed in to \(name): \(why)\n"
            + "  \(palette.trace)\(Glyph.next.rawValue)\(palette.reset) the box starts without it; later: \(later)\n"
    }

    /// The spinner's text while the box starts.
    static let startingText = "Starting box…"
    static let spinnerFrames = ["⠋", "⠙", "⠹", "⠸", "⠼", "⠴", "⠦", "⠧", "⠇", "⠏"]

    /// `[0.4s]` under ten seconds, `[14s]` above, `[2m 05s]` past a minute.
    static func timing(_ seconds: Double) -> String {
        let value = max(0, seconds)
        if value < 10 { return "[\(String(format: "%.1f", value))s]" }
        let whole = Int(value.rounded())
        if whole < 60 { return "[\(whole)s]" }
        return "[\(whole / 60)m \(String(format: "%02d", whole % 60))s]"
    }

    private static func dim(_ text: String, _ palette: Palette) -> String {
        palette.colorsEnabled ? "\(palette.muted)\(text)\(palette.reset)" : text
    }
}

/// The box's spinner is rv ink's spinner.
typealias BoxSpinner = InkSpinner
