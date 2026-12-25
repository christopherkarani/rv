import RVTheme

/// Fitting doctor's lines to the terminal (22 Dec, build 29 on Chris's
/// Mac: at 80 columns eight lines ran past the edge, the rvd "last day"
/// line, the Boxes row and the set-aside folder paths). Lines break
/// between words, never inside one; a row prefers to break at its ` · `.
/// Each piece of a broken line carries its own colour, so a line read on
/// its own (motion reveals line by line) still looks right.
enum DoctorGlanceFit {
    /// The widest doctor draws, however wide the terminal: past this a
    /// line is hard to read.
    static let widest = 100

    /// `line` in lines of at most `width` columns. Continuation lines
    /// start `hang` columns in. A word wider than a line stays whole.
    static func fit(_ line: String, width: Int, hang: Int) -> [String] {
        guard Ink.visibleWidth(line) > width, width > hang + 8 else { return [line] }
        var indent = 0
        for character in line {
            guard character == " " else { break }
            indent += 1
        }
        let words = String(line.dropFirst(indent)).split(separator: " ", omittingEmptySubsequences: false).map(String.init)
        var lines: [[String]] = []
        var current: [String] = []
        var used = indent
        var start = indent
        for word in words {
            let size = Ink.visibleWidth(word)
            let gap = current.isEmpty ? 0 : 1
            if current.isEmpty == false, used + gap + size > width, size > 0 {
                // Break at the row's last ` · ` when it leaves the line at
                // least half full; else between these two words.
                // A clause ending in `;` breaks the same way (`… unanswered;`
                // then `1810 calls, 0 over 1 s`), keeping its `;`.
                var carry: [String] = []
                let dot = current.lastIndex(of: "·")
                let clause = current.lastIndex { $0.hasSuffix(";") }
                if let dot, dot > 0, dot >= (clause ?? 0),
                   start + Ink.visibleWidth(current[..<dot].joined(separator: " ")) >= width / 2 {
                    carry = Array(current[(dot + 1)...])
                    current = Array(current[..<dot])
                } else if let clause, clause + 1 < current.count,
                          start + Ink.visibleWidth(current[...clause].joined(separator: " ")) >= width / 2 {
                    carry = Array(current[(clause + 1)...])
                    current = Array(current[...clause])
                }
                lines.append(current)
                current = Array(carry.drop { $0.isEmpty })
                start = hang
                used = hang + Ink.visibleWidth(current.joined(separator: " "))
                // What moved down may itself leave no room for this word.
                if current.isEmpty == false, used + 1 + size > width {
                    lines.append(current)
                    current = []
                    used = hang
                }
            }
            if current.isEmpty, size == 0, word.isEmpty, lines.isEmpty == false { continue }
            used += (current.isEmpty ? 0 : 1) + size
            current.append(word)
        }
        if current.isEmpty == false { lines.append(current) }
        // No one-word last line (`box`, `over 1 s`): one more word goes
        // down with it when the line above can spare it.
        if lines.count > 1, let last = lines.last, last.count(where: { Ink.visibleWidth($0) > 0 }) == 1 {
            var above = lines[lines.count - 2]
            let spare = above.count { Ink.visibleWidth($0) > 0 }
            if spare >= 3, let word = above.last, word != "·" {
                above.removeLast()
                if above.last == "·" { above.removeLast() }
                let moved = [word] + last
                if hang + Ink.visibleWidth(moved.joined(separator: " ")) <= width {
                    lines[lines.count - 2] = above
                    lines[lines.count - 1] = moved
                }
            }
        }
        var out: [String] = []
        var carried = ""
        for (index, words) in lines.enumerated() {
            var text = words.joined(separator: " ")
            while text.hasSuffix(" ") { text.removeLast() }
            let lead = String(repeating: " ", count: index == 0 ? indent : hang)
            let body = carried + text
            carried = activeStyle(after: body)
            out.append(lead + body + (index < lines.count - 1 && carried.isEmpty == false ? reset : ""))
        }
        return out
    }

    static let reset = Palette(for: ColorCapability(colorsEnabled: true)).reset

    /// The SGR style still on at the end of `text` (its last `ESC[…m`
    /// that isn't a reset), or "" when none is.
    static func activeStyle(after text: String) -> String {
        var active = ""
        let scalars = Array(text.unicodeScalars)
        var index = 0
        while index < scalars.count {
            guard scalars[index] == "\u{1B}", index + 1 < scalars.count, scalars[index + 1] == "[" else {
                index += 1
                continue
            }
            var end = index + 2
            while end < scalars.count, (0x40...0x7E).contains(scalars[end].value) == false { end += 1 }
            guard end < scalars.count else { break }
            if scalars[end] == "m" {
                var sequence = ""
                sequence.unicodeScalars.append(contentsOf: scalars[index...end])
                let parameters = String(String.UnicodeScalarView(scalars[(index + 2)..<end]))
                active = parameters.isEmpty || parameters == "0" ? "" : sequence
            }
            index = end + 1
        }
        return active
    }
}

extension DoctorGlanceRenderer {
    /// `line` fitted to this report's width.
    func fit(_ line: String, hang: Int) -> [String] {
        DoctorGlanceFit.fit(line, width: columns, hang: hang)
    }
}
