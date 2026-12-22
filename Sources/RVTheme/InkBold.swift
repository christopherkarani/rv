/// The bold look (Chris approved, 2026-12-20, "the one look, bolder"):
/// `◆ rv` opens every screen a person reads (Chris, 2026-12-21, in place of
/// the white badge), its ◆ in the state's colour; at most one
/// verdict pill, a colour bar on the one thing that matters, and charts
/// made of text. Colour off (a pipe, an agent, CI, `NO_COLOR`) each piece
/// turns into plain words or nothing, so the same screen reads the same.
public enum Verdict: String, CaseIterable, Equatable, Sendable {
    case stopped
    case on
    case watching
    /// Observe mode: rv logs would-stops and lets every command run.
    case observing
    case off

    /// The word on the pill: `STOPPED`.
    public var pillWord: String { rawValue.uppercased() }
}

/// The colour a bar, a mark or a value is drawn in.
public enum Tone: Equatable, Sendable {
    case plain
    case detail
    case command
    case name
    case good
    case warn
    case bad
}

/// rv's terminal marks, one meaning each. `CommandVocabulary.Glyph`
/// (RVDomain) carries the same characters for the hooks and rv for Mac.
public enum Mark: String, CaseIterable, Equatable, Sendable {
    /// rv speaking: every header opens with it.
    case rv = "◆"
    case done = "✓"
    case stopped = "✕"
    /// Needs a look, or watching (observe).
    case watching = "◐"
    /// Off, or not set up.
    case off = "○"
    /// On, live.
    case live = "●"
    /// Information and the next step.
    case next = ">"
    /// A moment kept so it can come back (rv undo).
    case kept = "↶"
}

extension Ink {
    /// The text `tone` paints.
    public func paint(_ text: String, _ tone: Tone) -> String {
        switch tone {
        case .plain: text
        case .detail: detail(text)
        case .command: command(text)
        case .name: name(text)
        case .good: good(text)
        case .warn: warn(text)
        case .bad: bad(text)
        }
    }

    /// A mark in its own colour: ✓ green, ✕ red, ◐ amber, ● green, ○ and > grey.
    public func mark(_ mark: Mark) -> String {
        switch mark {
        case .rv: name(mark.rawValue)
        case .done, .live: good(mark.rawValue)
        case .stopped: bad(mark.rawValue)
        case .watching: warn(mark.rawValue)
        case .off, .next, .kept: detail(mark.rawValue)
        }
    }

    private func block(_ text: String, _ code: String) -> String {
        colorsEnabled && code.isEmpty == false ? code + text + palette.reset : text
    }

    /// The ◆ in the state's colour: red stopped, green on, amber watching
    /// or observing, bold otherwise. The state's word always sits beside
    /// it, so the colour alone never carries the meaning.
    public func brand(_ state: Verdict? = nil) -> String {
        switch state {
        case .stopped: bad(Mark.rv.rawValue)
        case .on: good(Mark.rv.rawValue)
        case .watching, .observing: warn(Mark.rv.rawValue)
        case .off, nil: name(Mark.rv.rawValue)
        }
    }

    /// `◆ rv why`: the mark, then rv and the command's word in bold.
    public func title(_ word: String = "", state: Verdict? = nil) -> String {
        brand(state) + " " + name(CommandWord.program + (word.isEmpty ? "" : " " + word))
    }

    /// ` STOPPED ` on its colour. Colour off: `stopped`.
    public func pill(_ verdict: Verdict) -> String {
        guard colorsEnabled else { return verdict.rawValue }
        let code: String
        switch verdict {
        case .stopped: code = palette.pillBad
        case .on: code = palette.pillGood
        case .watching, .observing: code = palette.pillWarn
        case .off: code = palette.pillOff
        }
        return block(" \(verdict.pillWord) ", code)
    }

    /// The header every screen a person reads opens with:
    ///
    ///     ◆ rv why   STOPPED                   claude · 4m ago
    ///
    /// The ◆ in the state's colour, the command's word in bold, an
    /// optional pill, grey context after it (`note`) or pushed to the right
    /// edge of `width` (`right`). `state` colours the ◆ when no pill says
    /// it. Colour off the same facts read as one line:
    /// `◆ rv why · stopped · claude · 4m ago`.
    public func header(
        _ word: String, pill verdict: Verdict? = nil, state: Verdict? = nil, note: String? = nil,
        right: String? = nil, width: Int = 80
    ) -> String {
        guard colorsEnabled else {
            return ([title(word)] + [verdict?.rawValue, note, right].compactMap { $0 }.filter { $0.isEmpty == false })
                .joined(separator: " · ")
        }
        var left = title(word, state: verdict ?? state)
        if let verdict { left += "  " + pill(verdict) }
        if let note, note.isEmpty == false { left += "  " + detail(note) }
        guard let right, right.isEmpty == false else { return left }
        let gap = max(2, width - Ink.visibleWidth(left) - Ink.visibleWidth(right))
        return left + String(repeating: " ", count: gap) + detail(right)
    }

    /// The row under the cursor on a grey ground `width` wide. Colour off
    /// it leads with `❯` in the indent's place instead.
    public func selected(_ line: String, width: Int) -> String {
        guard colorsEnabled, palette.selection.isEmpty == false else {
            return line.hasPrefix(" ") ? "❯" + line.dropFirst() : line
        }
        let ground = palette.selection
        let fill = String(repeating: " ", count: max(0, width - Ink.visibleWidth(line)))
        return ground + line.replacing(palette.reset, with: palette.reset + ground) + fill + palette.reset
    }

    /// `▌ text`: a colour bar beside the one thing that matters. Colour
    /// off the bar is two spaces, so the text keeps its place.
    public func bar(_ tone: Tone, _ text: String) -> String {
        colorsEnabled ? paint("▌", tone) + " " + text : "  " + text
    }

    /// The row a person is on: a faint ground across `width`, kept under
    /// the row's own colours. Colour off: `❯` in the margin.
    public func picked(_ text: String, width: Int) -> String {
        guard colorsEnabled, palette.picked.isEmpty == false else { return text.hasPrefix(" ") ? "❯" + text.dropFirst() : text }
        let gap = String(repeating: " ", count: max(0, width - Ink.visibleWidth(text)))
        return palette.picked + text.replacing(palette.reset, with: palette.reset + palette.picked) + gap + palette.reset
    }

    /// Plain text in lines of at most `width` characters, broken at spaces
    /// where it can be, `maxLines` at most; the last one ends in `…` when
    /// text is left over. A long command on a bar stays on the bar.
    public static func wrapped(_ text: String, width: Int, maxLines: Int = 3) -> [String] {
        let width = max(width, 10)
        var rest = Substring(text)
        var lines: [String] = []
        while rest.isEmpty == false, lines.count < maxLines {
            guard rest.count > width else {
                lines.append(String(rest))
                rest = ""
                break
            }
            let window = rest.prefix(width)
            let cut = window.lastIndex(of: " ").map { rest.index(after: $0) } ?? window.endIndex
            let take = cut == rest.startIndex ? window.endIndex : cut
            lines.append(String(rest[..<take]).trimmingTrailingSpaces)
            rest = rest[take...].drop(while: { $0 == " " })
        }
        if rest.isEmpty == false, let last = lines.popLast() {
            lines.append(String(last.prefix(width - 1)) + "…")
        }
        return lines
    }

    /// A week as `▁▂▁▃▅▂▇`: every day grey, the last one bright. Colour
    /// off it is empty; the number beside it carries the meaning.
    public func spark(_ values: [Int]) -> String {
        guard colorsEnabled, values.isEmpty == false else { return "" }
        let cells = Array("▁▂▃▄▅▆▇█")
        let top = max(1, values.max() ?? 1)
        let drawn = values.map { value -> String in
            let index = value <= 0 ? 0 : min(cells.count - 1, max(1, Int((Double(value) / Double(top) * Double(cells.count - 1)).rounded())))
            return String(cells[index])
        }
        return detail(drawn.dropLast().joined()) + name(drawn.last ?? "")
    }

    /// `▇▇▇▇▇░░░░░`: `fraction` of `width` cells in blue. Colour off: empty.
    public func meter(_ fraction: Double, width: Int = 12) -> String {
        guard colorsEnabled, width > 0 else { return "" }
        let filled = Int((min(1, max(0, fraction)) * Double(width)).rounded())
        return command(String(repeating: "▇", count: filled)) + detail(String(repeating: "░", count: width - filled))
    }

    /// `+12 −8`, green and red.
    public func change(added: Int, removed: Int) -> String {
        var parts: [String] = []
        if added > 0 || removed == 0 { parts.append(good("+\(added)")) }
        if removed > 0 { parts.append(bad("−\(removed)")) }
        return parts.joined(separator: " ")
    }

    /// `text` as a clickable link to `url` where the terminal draws OSC 8
    /// links; plain `text` everywhere else.
    public func link(_ text: String, url: String) -> String {
        guard palette.hyperlinks, colorsEnabled, url.isEmpty == false else { return text }
        let safe = String(url.unicodeScalars.filter { $0.value > 0x20 && $0.value != 0x7F }.map(Character.init))
        return "\u{1B}]8;;\(safe)\u{1B}\\\(text)\u{1B}]8;;\u{1B}\\"
    }

    /// `[0.4s]` only for work that took 100 ms or more; quicker steps show
    /// no time (the one look: never `[0ms]`).
    public func timingIfWorthIt(_ seconds: Double?) -> String? {
        guard let seconds, seconds >= 0.1 else { return nil }
        return detail(Ink.timing(seconds))
    }

    /// Columns `text` takes on screen: SGR and OSC escapes take none.
    public static func visibleWidth(_ text: String) -> Int {
        var count = 0
        var state = 0 // 0 text, 1 after ESC, 2 CSI, 3 OSC, 4 OSC after ESC
        for scalar in text.unicodeScalars {
            switch state {
            case 1:
                state = scalar == "[" ? 2 : (scalar == "]" ? 3 : 0)
            case 2:
                if (0x40...0x7E).contains(scalar.value) { state = 0 }
            case 3:
                if scalar == "\u{07}" { state = 0 } else if scalar == "\u{1B}" { state = 4 }
            case 4:
                state = scalar == "\\" ? 0 : 3
            default:
                if scalar == "\u{1B}" { state = 1 } else if scalar.value >= 0x20 { count += 1 }
            }
        }
        return count
    }
}

/// The program's name, for the colour-off header.
enum CommandWord {
    static let program = "rv"
}

private extension String {
    var trimmingTrailingSpaces: String {
        var copy = self
        while copy.last == " " { copy.removeLast() }
        return copy
    }
}
