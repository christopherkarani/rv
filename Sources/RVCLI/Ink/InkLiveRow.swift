import Foundation
import RVDomain
import RVTheme

/// One running step on rv's live region (mockup "rv claude, first start
/// v2", 2mRemSYPnLNsKg8ezDsR95):
///
///     ⠹ Image     ━━━━━━━━━━━━━━──────────── 628 of 1,013 MB        1.2 MB/s
///                 layer 10 of 15 · about 5 min left
///
/// Plain text in; the row paints itself and fits the window: the right
/// column sits at the window's edge, or goes inline (` · 1.2 MB/s`) under
/// ``wideColumns``, and nothing ever wraps, since a wrapped line could not
/// be erased.
struct InkLiveRow: Equatable, Sendable {
    /// A download's bar: drawn before `text`, it only grows.
    struct Bar: Equatable, Sendable {
        var done: Int64
        var total: Int64
        /// The faint lighter sweep along what arrived (off once it's done).
        var shimmers = true
    }

    /// `Image`, padded so the words line up with the ✓ lines; nil for an
    /// unlabelled line (`⠋ Starting the box`).
    var label: String?
    var text: String
    var bar: Bar?
    /// The right column: a speed, a count, what it waits on.
    var right: String
    var rightWarns: Bool
    /// A grey line under the row (the image's layer and time left).
    var under: String?
    var underWarns: Bool
    /// The bar after the words instead of before them (the Swift add-on's
    /// row: `adding Swift 6.4 for this folder  ━━━──── 212 / 512 MB`).
    var barAfterText = false

    init(
        _ text: String, label: String? = nil, bar: Bar? = nil, right: String = "", rightWarns: Bool = false,
        under: String? = nil, underWarns: Bool = false, barAfterText: Bool = false
    ) {
        self.barAfterText = barAfterText
        self.text = text
        self.label = label
        self.bar = bar
        self.right = right
        self.rightWarns = rightWarns
        self.under = under
        self.underWarns = underWarns
    }

    /// Narrower than this, the right column goes inline and the bar shortens.
    static let wideColumns = 70
    /// `✓ ` and a 9-wide label and a space: where every row's words start.
    static let indent = 12

    static func padded(_ label: String) -> String {
        label.count < 10 ? label + String(repeating: " ", count: 10 - label.count) : label + " "
    }

    static func barWidth(columns: Int) -> Int { columns >= wideColumns ? 26 : 14 }

    /// The frame for `columns`: the row, then the line under it when there
    /// is room. `tick` moves the bar's sweep; `lines` is how many terminal
    /// lines it takes.
    func frame(spinner: String, columns: Int, ink: Ink, tick: Int = 0) -> (text: String, lines: Int) {
        let room = max(8, columns - 1)
        let lead = 2 + (label == nil ? 0 : 10)
        let barText = bar.map { Self.barText($0, width: Self.barWidth(columns: columns), ink: ink, tick: tick) }
        let barRoom = bar == nil ? 0 : Self.barWidth(columns: columns) + 1
        let wordsRoom = max(1, room - lead - barRoom)
        let words = Self.cut(text, to: wordsRoom)
        var right = self.right
        var gap = 0
        if right.isEmpty == false {
            if columns >= Self.wideColumns, words.count + 2 + right.count <= wordsRoom {
                gap = wordsRoom - words.count - right.count
            } else {
                // Inline: the words first, then the right column only when it
                // fits whole (`only t…` says nothing).
                right = wordsRoom - words.count - 3 >= right.count ? right : ""
                gap = -1
            }
        }
        var out = "\(ink.command(spinner)) " + (label.map(Self.padded) ?? "")
            + (barAfterText ? words + (barText.map { "  " + $0 } ?? "") : (barText.map { $0 + " " } ?? "") + words)
        if barAfterText, barText != nil { gap -= 1 }
        if right.isEmpty == false {
            let painted = rightWarns ? ink.warn(right) : ink.detail(right)
            out += gap < 0 ? ink.detail(" · ") + painted : String(repeating: " ", count: max(2, gap)) + painted
        }
        guard let under, under.isEmpty == false, columns >= 40 else { return (out, 1) }
        let indent = label == nil ? 2 : Self.indent
        let line = Self.cut(under, to: room - indent)
        out += "\r\n" + String(repeating: " ", count: indent) + (underWarns ? ink.warn(line) : ink.detail(line))
        return (out, 2)
    }

    /// `━━━━━━────`: filled in rv's blue with a three-cell lighter sweep
    /// moving along it, the rest grey.
    static func barText(_ bar: Bar, width: Int, ink: Ink, tick: Int) -> String {
        let fraction = bar.total > 0 ? min(1, max(0, Double(bar.done) / Double(bar.total))) : 0
        let filled = Int((fraction * Double(width)).rounded(.down))
        let empty = ink.detail(String(repeating: "─", count: width - filled))
        guard filled > 0 else { return empty }
        guard bar.shimmers, ink.colorsEnabled else { return ink.command(String(repeating: "━", count: filled)) + empty }
        let at = tick % (filled + 14)
        var out = ""
        for index in 0..<filled {
            let lit = abs(index - at) <= 1
            out += (lit ? InkMotion.barShimmerInk : ink.palette.command) + "━"
        }
        return out + ink.palette.reset + empty
    }

    static func cut(_ text: String, to width: Int) -> String {
        guard text.count > width else { return text }
        guard width > 1 else { return "" }
        return String(text.prefix(width - 1)) + "…"
    }
}

/// A finished step on the live region: `✓ Keys      OPENAI_API_KEY as a
/// stand-in        0.1s`. Its ✓ shows grey for ``InkMotion/popNs`` and
/// then green (the pop), and only then does it join the lines above.
struct InkLanded: Equatable, Sendable {
    var label: String
    var detail: String
    var seconds: Double?
    /// The words for a narrow window, when the full ones would be cut.
    var short: String?
    /// A step that failed: `✕` instead of `✓`.
    var failed = false
    /// A step that went without what it was for while the start goes on:
    /// an amber `!` instead of `✓`.
    var warned = false
    /// Grey words in the time's place (`next start tries again`).
    var note: String?
    /// The end of the detail that is amber (`Resend missing`).
    var amber: String?

    init(
        _ label: String, _ detail: String, seconds: Double?, short: String? = nil, failed: Bool = false,
        warned: Bool = false, note: String? = nil, amber: String? = nil
    ) {
        self.label = label
        self.detail = detail
        self.seconds = seconds
        self.short = short
        self.failed = failed
        self.warned = warned
        self.note = note
        self.amber = amber
    }

    /// The detail, its amber end in amber when it was not cut off.
    private func painted(_ detail: String, ink: Ink) -> String {
        guard let amber, amber.isEmpty == false, detail.hasSuffix(amber) else { return ink.detail(detail) }
        let start = String(detail.dropLast(amber.count))
        return (start.isEmpty ? "" : ink.detail(start)) + ink.warn(amber)
    }

    /// `0.3s`, `14m 06s`; a step under a tenth of a second reads `0.1s`
    /// (the steps' own precision), never `4ms`.
    static func time(_ seconds: Double) -> String {
        String(Ink.timing(max(0.1, seconds)).dropFirst().dropLast())
    }

    /// The line for `columns`: the time in the right column, or `[0.3s]`
    /// after the words when the window is narrow.
    func text(columns: Int, ink: Ink, popped: Bool = true) -> String {
        let room = max(8, columns - 1)
        let mark = failed ? ink.stopped : warned ? ink.warn("!") : popped ? ink.done : ink.detail("✓")
        let time = note ?? seconds.map(Self.time)
        let lead = 2 + 10
        let wide = columns >= InkLiveRow.wideColumns
        var detail = wide ? self.detail : short ?? self.detail
        guard let time else {
            return "\(mark) " + InkLiveRow.padded(label) + painted(InkLiveRow.cut(detail, to: room - lead), ink: ink)
        }
        if wide {
            detail = InkLiveRow.cut(detail, to: max(1, room - lead - time.count - 2))
            let gap = room - lead - detail.count - time.count
            return "\(mark) " + InkLiveRow.padded(label) + painted(detail, ink: ink)
                + String(repeating: " ", count: max(2, gap)) + ink.detail(time)
        }
        detail = InkLiveRow.cut(detail, to: max(1, room - lead - time.count - 3))
        return "\(mark) " + InkLiveRow.padded(label) + painted(detail, ink: ink) + ink.detail(" [\(time)]")
    }
}

/// What the live region draws: finished steps still popping, the running
/// rows, and one grey line under them (a fact while a long download runs).
struct InkLiveScene: Equatable, Sendable {
    var landing: [InkLanded] = []
    var rows: [InkLiveRow] = []
    var footer: String?

    /// The whole frame, `\r\n` between lines (raw mode may be on).
    func frame(tick: Int, columns: Int, ink: Ink) -> (text: String, lines: Int) {
        var parts = landing.map { $0.text(columns: columns, ink: ink, popped: false) }
        var lines = parts.count
        let frames = Ink.spinnerFrames
        for (index, row) in rows.enumerated() {
            let drawn = row.frame(
                spinner: frames[(tick + index * 3) % frames.count], columns: columns, ink: ink, tick: tick)
            parts.append(drawn.text)
            lines += drawn.lines
        }
        if let footer, rows.isEmpty == false, columns >= 40 {
            parts.append("")
            parts.append("  " + ink.detail(InkLiveRow.cut(footer, to: columns - 3)))
            lines += 2
        }
        return (parts.joined(separator: "\r\n"), lines)
    }
}
