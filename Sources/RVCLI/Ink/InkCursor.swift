/// The cursor moves and clears a screen that redraws itself needs, in one place
/// (docs/cli-style.md#escapes).
enum InkCursor {
    static let clearLine = "\r\u{1B}[2K"
    static let hideCursor = "\u{1B}[?25l"
    static let showCursor = "\u{1B}[?25h"
    /// What a terminal puts around pasted text.
    static let pasteMarkers = [Array("\u{1B}[200~".utf8), Array("\u{1B}[201~".utf8)]

    /// Up `rows` lines, column kept.
    static func up(_ rows: Int) -> String { "\u{1B}[\(rows)A" }

    /// Back to the start of the line `rows` up, with everything below it cleared.
    static func erase(rows: Int) -> String { "\r" + up(rows) + "\u{1B}[J" }
}
