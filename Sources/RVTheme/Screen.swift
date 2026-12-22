/// One screen a command shows, as data (the one look's architecture,
/// 2026-12-20). A command builds a `Screen` and hands it to the writer; it
/// never picks a colour, a mark or a spacing itself. The same value renders
/// for a terminal (colour, pill, bars) and for a pipe or an agent (the
/// same words, nothing else), because `render` takes the `Ink` the run
/// chose once. JSON is the command's own payload, not a rendering of this.
///
/// Rules every block keeps (docs/cli-style.md):
/// - a screen opens with one header and ends with at most one next step;
/// - rows have a Title-case label column, details grey;
/// - a bar card holds the one thing that matters;
/// - times show only for work of 100 ms or more.
public struct Screen: Equatable, Sendable {
    public var blocks: [Block]

    public init(_ blocks: [Block] = []) {
        self.blocks = blocks
    }

    public enum Block: Equatable, Sendable {
        /// `◆ rv word  PILL  note            right`; `state` colours the ◆ when no pill does.
        case header(String, pill: Verdict? = nil, state: Verdict? = nil, note: String? = nil, right: String? = nil)
        /// `✓ words  detail [0.4s]`.
        case result(Mark, String, detail: String? = nil, seconds: Double? = nil)
        /// A label column and its values.
        case rows([Row])
        /// `▌ first line bold`, `▌ more lines` in `tone`.
        case card(Tone, [String])
        /// Grey words, indented two.
        case note(String)
        /// Plain words, indented two.
        case text(String)
        /// `> Words: command · you, with Touch ID`.
        case next(String, command: String? = nil, owner: Bool = false)
        /// `✕ What happened.`, then a grey label and each way out in blue.
        case error(String, label: String? = nil, commands: [String] = [])
        /// `> Nothing here yet. Add one: command`.
        case empty(String, command: String? = nil)
        /// A blank line.
        case gap
        /// A line the command painted itself (a migration seam: prefer a block).
        case raw(String)
    }

    /// One row: `  Label      value`. A value is spans, each with its tone.
    public struct Row: Equatable, Sendable {
        public var label: String
        public var spans: [Span]
        public var mark: Mark?
        /// A colour bar in the row's indent, for a row that needs a hand.
        public var bar: Tone?

        public init(_ label: String, _ spans: [Span], mark: Mark? = nil, bar: Tone? = nil) {
            self.label = label
            self.spans = spans
            self.mark = mark
            self.bar = bar
        }

        public init(_ label: String, _ value: String, tone: Tone = .plain, mark: Mark? = nil) {
            self.init(label, [Span(value, tone)], mark: mark)
        }
    }

    public struct Span: Equatable, Sendable {
        public var text: String
        public var tone: Tone

        public init(_ text: String, _ tone: Tone = .plain) {
            self.text = text
            self.tone = tone
        }
    }

    /// Owner-only tail on a next step.
    public static let ownerTail = " · you, with Touch ID"

    /// The screen as text, every line ending in a newline. `width` is the
    /// terminal's, for the header's right edge.
    public func render(_ ink: Ink, width: Int = 80) -> String {
        var lines: [String] = []
        for block in blocks {
            switch block {
            case .header(let word, let pill, let state, let note, let right):
                lines.append(ink.header(word, pill: pill, state: state, note: note, right: right, width: width))
            case .result(let mark, let words, let detail, let seconds):
                var line = ink.mark(mark) + " " + words
                if let detail, detail.isEmpty == false { line += "  " + ink.detail(detail) }
                if let time = ink.timingIfWorthIt(seconds) { line += " " + time }
                lines.append(line)
            case .rows(let rows):
                let column = (rows.map { $0.label.count }.max() ?? 0) + 3
                for row in rows {
                    let lead = row.mark.map { ink.mark($0) + " " } ?? ""
                    let label = row.label + String(repeating: " ", count: max(1, column - row.label.count))
                    let value = row.spans.map { ink.paint($0.text, $0.tone) }.joined()
                    let line = lead + label + value
                    lines.append(row.bar.map { ink.bar($0, line) } ?? "  " + line)
                }
            case .card(let tone, let texts):
                for (index, text) in texts.enumerated() {
                    lines.append("  " + ink.bar(tone, index == 0 ? ink.name(text) : text))
                }
            case .note(let words):
                lines.append("  " + ink.detail(words))
            case .text(let words):
                lines.append("  " + words)
            case .next(let words, let command, let owner):
                var line = ink.hintMark + " " + words
                if let command { line += ": " + ink.command(command) }
                if owner { line += ink.detail(Self.ownerTail) }
                lines.append(line)
            case .error(let what, let label, let commands):
                lines.append(ink.stopped + " " + ink.name(what))
                if commands.isEmpty == false {
                    lines.append("")
                    if let label { lines.append("  " + ink.detail(label)) }
                    lines += commands.map { "    " + ink.command($0) }
                }
            case .empty(let words, let command):
                var line = ink.hintMark + " " + words
                if let command { line += " " + ink.command(command) }
                lines.append(line)
            case .gap:
                lines.append("")
            case .raw(let text):
                lines.append(text)
            }
        }
        return lines.map { $0 + "\n" }.joined()
    }
}
