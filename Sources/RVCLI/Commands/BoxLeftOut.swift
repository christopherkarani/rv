import Foundation
import RVDomain
import RVFileStore
import RVTheme

/// Something of the user's that this box starts without: skills too large
/// for a box, MCP servers that are off. Gathered while the box starts and
/// shown under Ready, so the header is always the first line (Chris,
/// 22 Dec 2026):
///
///     ✓ Ready     micro-VM · 2 keys · gh                          1.8s
///       Ctrl-] d steps away · rv undo rewinds a turn
///
///       Not in this box:
///       gstack, ui-ux-pro-max   too large, they stay on your Mac
///       huggingface             off · turn it on: rv mcp trust
struct BoxLeftOut: Equatable, Sendable {
    /// What was said, kept so the same set is said once. Written only when
    /// the note is really shown: a start that fails first says it next time.
    struct Said: Equatable, Sendable {
        var url: URL
        var names: Set<String>
    }

    /// `gstack, ui-ux-pro-max`, safe to print.
    var name: String
    /// `too large, they stay on your Mac`.
    var why: String
    /// The command that brings it in, said after `why`.
    var command: String?
    var said: Said?

    func remember() {
        guard let said, let data = try? JSONEncoder().encode(said.names.sorted()) else { return }
        _ = OwnerOnlyFile.write(data, to: said.url)
    }

    /// `a, b, c and 2 more`.
    static func listed(_ names: [String]) -> String {
        names.prefix(3).joined(separator: ", ") + (names.count > 3 ? " and \(names.count - 3) more" : "")
    }

    /// The lines under Ready, a blank one first; none when nothing was left
    /// out. When a row would pass `columns`, each reason goes on a line of
    /// its own.
    static func lines(_ notes: [BoxLeftOut], columns: Int, ink: Ink) -> [String] {
        guard notes.isEmpty == false else { return [] }
        let wide = notes.map { Ink.visibleWidth($0.name) }.max() ?? 0
        let fits = notes.allSatisfy { note in
            2 + wide + 3 + Ink.visibleWidth(note.why) + (note.command.map { $0.count + 2 } ?? 0) <= columns
        }
        var lines = ["", "  " + ink.detail("Not in this box:")]
        for note in notes {
            let why = ink.detail(note.why + (note.command == nil ? "" : ": ")) + (note.command.map(ink.command) ?? "")
            if fits {
                let pad = String(repeating: " ", count: wide - Ink.visibleWidth(note.name) + 3)
                lines.append("  " + ink.detail(note.name + pad) + why)
            } else {
                lines.append("  " + ink.detail(note.name))
                lines.append("    " + why)
            }
        }
        return lines
    }
}
