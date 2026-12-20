import RVDomain
import RVTheme

extension CommandVocabulary.Glyph {
    /// The tone this glyph takes on a colour terminal: red ✕, amber ◐,
    /// green ✓, blue →. A colour-off palette (piped, `NO_COLOR`,
    /// `TERM=dumb`) gives the empty ink, so the glyph prints plain.
    package var tone: Tone {
        switch self {
        case .stopped: .bad
        case .watched, .ask: .warn
        case .done: .good
        case .next: .command
        case .rv: .name
        }
    }
}

/// Paints the vocabulary glyph that leads `words` (`✕ Stopped`,
/// `◐ Would stop`) in its own ink and the words after it in `rest`.
/// Words that do not start with a glyph are painted in `rest`.
package func paintLeadingGlyph(_ words: String, rest: Tone, palette: Palette) -> String {
    guard let first = words.first,
          let glyph = CommandVocabulary.Glyph(rawValue: String(first)) else {
        return Ink(palette).paint(words, rest)
    }
    let tail = words.dropFirst()
    let gap = tail.prefix { $0 == " " }
    let text = String(tail.dropFirst(gap.count))
    return Ink(palette).paint(String(first), glyph.tone)
        + gap
        + (text.isEmpty ? "" : Ink(palette).paint(text, rest))
}

/// True when `words` start with one of the vocabulary glyphs.
package func leadsWithGlyph(_ words: String) -> Bool {
    words.first.map { CommandVocabulary.Glyph(rawValue: String($0)) != nil } ?? false
}
