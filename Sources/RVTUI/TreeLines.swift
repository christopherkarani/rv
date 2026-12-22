import RVTheme

enum OutlineEmphasis: Equatable, Sendable {
    case plain
    case fact
    case muted
    case deny
    case allow
    case heading
    case mark
    case trace
}

enum OutlineItem: Equatable, Sendable {
    case leaf(label: String, value: String, emphasis: OutlineEmphasis)
    case regex(label: String, pattern: String)
    case text(String, emphasis: OutlineEmphasis)
    /// One short line already painted (a glyph in its ink); never wrapped.
    case painted(String)
    case group(label: String, emphasis: OutlineEmphasis, children: [OutlineItem])
    case spacer
}

func renderTree(
    root: String,
    emphasis: OutlineEmphasis,
    children: [OutlineItem],
    palette: Palette,
    labelWidth: Int = 12
) -> [String] {
    let head = Ink(palette).paint(root, tone(for: emphasis))
    return [head] + renderOutline(children, palette: palette, labelWidth: labelWidth)
}

func renderOutline(_ items: [OutlineItem], palette: Palette, labelWidth: Int = 12) -> [String] {
    var lines: [String] = []
    walkOutline(items, ancestorsLast: [], palette: palette, labelWidth: labelWidth, into: &lines)
    return lines
}

private func walkOutline(
    _ items: [OutlineItem],
    ancestorsLast: [Bool],
    palette: Palette,
    labelWidth: Int,
    into lines: inout [String]
) {
    for (index, item) in items.enumerated() {
        let last = index == items.count - 1
        let prefix = outlinePrefix(ancestorsLast: ancestorsLast, last: last)
        let hang = outlineHang(ancestorsLast: ancestorsLast, last: last)
        switch item {
        case .leaf(let label, let value, let emphasis):
            let labelCol = padRight(label, to: labelWidth)
            let head = prefix + labelCol + " "
            let valueHang = hang + String(repeating: " ", count: labelCol.count + 1)
            lines += paintedWrap(
                prefix: head,
                hang: valueHang,
                body: value,
                tone: tone(for: emphasis),
                palette: palette,
                prefixTone: .detail,
                prefixPaintCount: prefix.count + labelCol.count
            )
        case .regex(let label, let pattern):
            let labelCol = padRight(label, to: labelWidth)
            let head = prefix + labelCol + " "
            let valueHang = hang + String(repeating: " ", count: labelCol.count + 1)
            lines += paintedRegexWrap(
                prefix: head,
                hang: valueHang,
                pattern: pattern,
                palette: palette,
                prefixPaintCount: prefix.count + labelCol.count
            )
        case .text(let value, let emphasis):
            lines += paintedWrap(
                prefix: prefix,
                hang: hang,
                body: value,
                tone: tone(for: emphasis),
                palette: palette
            )
        case .group(let label, let emphasis, let children):
            lines += paintedWrap(
                prefix: prefix,
                hang: hang,
                body: label,
                tone: tone(for: emphasis),
                palette: palette
            )
            walkOutline(
                children,
                ancestorsLast: ancestorsLast + [last],
                palette: palette,
                labelWidth: labelWidth,
                into: &lines
            )
        case .painted(let value):
            lines.append(Ink(palette).detail(prefix) + value)
        case .spacer:
            lines.append(Ink(palette).detail(hang))
        }
    }
}

private func outlinePrefix(ancestorsLast: [Bool], last: Bool) -> String {
    var prefix = ""
    for ancestorLast in ancestorsLast {
        prefix += ancestorLast ? "    " : "│   "
    }
    prefix += last ? "└── " : "├── "
    return prefix
}

private func outlineHang(ancestorsLast: [Bool], last: Bool) -> String {
    var prefix = ""
    for ancestorLast in ancestorsLast {
        prefix += ancestorLast ? "    " : "│   "
    }
    prefix += last ? "    " : "│   "
    return prefix
}

private func paintedRegexWrap(
    prefix: String,
    hang: String,
    pattern: String,
    palette: Palette,
    prefixPaintCount: Int
) -> [String] {
    let budget = max(16, 80 - prefix.count)
    let chunks = paintedRegexLines(pattern, width: budget, palette: palette)
    return chunks.enumerated().map { index, chunk in
        let lead = index == 0 ? prefix : hang
        let paintedLead: String
        if index == 0, lead.count >= prefixPaintCount {
            let end = lead.index(lead.startIndex, offsetBy: prefixPaintCount)
            paintedLead = Ink(palette).detail(String(lead[..<end]))
                + String(lead[end...])
        } else {
            paintedLead = Ink(palette).detail(lead)
        }
        return paintedLead + chunk
    }
}

private func paintedWrap(
    prefix: String,
    hang: String,
    body: String,
    tone: Tone,
    palette: Palette,
    prefixTone: Tone = .detail,
    prefixPaintCount: Int? = nil
) -> [String] {
    let budget = max(16, 80 - prefix.count)
    let ink = Ink(palette)
    return wrapLine(body, width: budget).enumerated().map { index, chunk in
        let lead = index == 0 ? prefix : hang
        let paintedLead: String
        if index == 0, let count = prefixPaintCount, lead.count >= count {
            let end = lead.index(lead.startIndex, offsetBy: count)
            paintedLead = ink.paint(String(lead[..<end]), prefixTone)
                + String(lead[end...])
        } else {
            paintedLead = ink.paint(lead, prefixTone)
        }
        return paintedLead + ink.paint(chunk, tone)
    }
}

/// The one look's ink for an outline emphasis: `heading` is bold and
/// `trace` the command blue (both retired slots), `muted` grey.
private func tone(for emphasis: OutlineEmphasis) -> Tone {
    switch emphasis {
    case .plain: .plain
    case .fact, .heading: .name
    case .muted: .detail
    case .deny: .bad
    case .allow: .good
    case .mark: .warn
    case .trace: .command
    }
}
