import Foundation
import RVDomain

/// Text of files a command prints without naming them: `grep -r X .`,
/// `find . -type f | xargs cat`, `cat $(git ls-files -o)`.
package struct FolderPrint: Sendable, Equatable {
    package var files: ListedFiles
    /// What the files' lines go through on their way out. Empty: all of it.
    var steps: [LineStep] = []

    /// Every line comes out, some of it at least: no search among the steps.
    package var printsWholeFiles: Bool {
        steps.allSatisfy { if case .search = $0 { false } else { true } }
    }

    /// What comes out for a file at `path` that holds `text`: each printed
    /// line with the line of the file it is from. Past `budget`, or where rv
    /// can't run a pattern, a line comes out whole.
    package func printed(of text: String, at path: String, budget: inout PatternBudget) -> [(from: String, text: String)] {
        let source = text.split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
        let written = files.style.lines(for: ListedFiles.File(path: path))[0]
        return steps.reduce(source.indices.map { LineStep.Line(from: $0, text: source[$0]) }) { lines, step in
            step.apply(to: lines, in: written, budget: &budget)
        }.map { (source[$0.from], $0.text) }
    }

    /// Whether a file with this text is one the list holds (`grep -l X`).
    package func holds(_ text: String, at path: String, budget: inout PatternBudget) -> Bool {
        files.holding.allSatisfy { holding in
            var wanted = self
            wanted.steps = holding.steps
            return wanted.printed(of: text, at: path, budget: &budget).isEmpty != holding.finds
        }
    }

    func through(_ step: LineStep) -> FolderPrint {
        var print = self
        print.steps.append(step)
        return print
    }
}

/// One thing a command does to lines it prints.
enum LineStep: Sendable, Equatable {
    case search(LineSearch)
    /// `path:12:` before each line, as `grep -rn` writes it.
    case label(path: Bool, number: Bool)
    /// `cut -d: -f1`, `awk -F: '{print $1}'`.
    case fields(LineFields)

    struct Line {
        /// Which line of the file it is.
        var from: Int
        var text: String
    }

    func apply(to lines: [Line], in path: String, budget: inout PatternBudget) -> [Line] {
        switch self {
        case .search(let search):
            return search.apply(to: lines, &budget)
        case .label(let hasPath, let hasNumber):
            return lines.map { line in
                Line(from: line.from, text: (hasPath ? path + ":" : "") + (hasNumber ? "\(line.from + 1):" : "") + line.text)
            }
        case .fields(let fields):
            return lines.map { Line(from: $0.from, text: fields.picked(from: $0.text)) }
        }
    }
}

/// What a `grep` keeps of the lines it reads.
struct LineSearch: Sendable, Equatable {
    var pattern: LinePattern
    /// `-v`: the lines it does not find.
    var isInverted = false
    /// `-o`: the text it finds, not the line.
    var printsMatchOnly = false
    var before = 0
    var after = 0

    /// A line rv can't judge stays, with `-v` and without.
    func apply(to lines: [LineStep.Line], _ budget: inout PatternBudget) -> [LineStep.Line] {
        let compiled = pattern.compiled()
        if printsMatchOnly, isInverted == false {
            return lines.flatMap { line in
                LinePattern.all(of: compiled, in: line.text, &budget).map { LineStep.Line(from: line.from, text: $0) }
            }
        }
        let stays = lines.map { line in
            LinePattern.first(of: compiled, in: line.text[...], &budget).isHit.map { $0 != isInverted } ?? true
        }
        guard before + after > 0 else { return zip(lines, stays).filter(\.1).map(\.0) }
        return lines.indices.filter { index in
            stays[max(0, index - after)...min(lines.count - 1, index + before)].contains(true)
        }.map { lines[$0] }
    }
}

/// The columns a filter keeps of a line.
struct LineFields: Sendable, Equatable {
    /// Nil: any run of blanks.
    var separator: Character?
    var picked: [ClosedRange<Int>]

    /// A line without the separator comes out whole, as `cut` prints it.
    func picked(from line: String) -> String {
        let parts = separator.map { line.split(separator: $0, omittingEmptySubsequences: false) }
            ?? line.split { $0 == " " || $0 == "\t" }
        guard parts.count > 1 else { return line }
        return parts.indices.filter { index in picked.contains { $0.contains(index + 1) } }
            .map { String(parts[$0]) }.joined(separator: separator.map(String.init) ?? " ")
    }
}

/// What a search looks for in a line, in the program's own dialect.
struct LinePattern: Sendable, Equatable {
    enum Dialect: Sendable, Equatable {
        /// `grep`, `sed`: `\|` is an "or", a bare `|` is text.
        case basic
        /// `grep -E`, `-P`, `rg`, `fd`, `awk`.
        case extended
        /// `grep -F`.
        case fixed
    }

    /// Any one of them. Empty: rv can't tell what it looks for.
    var texts: [String]
    var dialect: Dialect = .basic
    var foldsCase = false
    /// `-w`, `-x`.
    var wholeWords = false
    var wholeLines = false

    static let untold = LinePattern(texts: [])

    enum Found {
        case at(Range<String.Index>)
        case nowhere
        /// rv can't run the pattern, or it ran out of time.
        case untold

        var isHit: Bool? {
            switch self {
            case .at: true
            case .nowhere: false
            case .untold: nil
            }
        }
    }

    /// Whether `line` holds it. Nil: rv can't tell.
    func isFound(in line: String, _ budget: inout PatternBudget) -> Bool? {
        Self.first(of: compiled(), in: line[...], &budget).isHit
    }

    /// Every piece of `line` it finds, or the line when rv can't tell.
    static func all(of compiled: ICUCompiledPattern?, in line: String, _ budget: inout PatternBudget) -> [String] {
        var pieces: [String] = []
        var rest = line[...]
        while true {
            switch first(of: compiled, in: rest, &budget) {
            case .nowhere:
                return pieces
            case .untold:
                return [line]
            case .at(let range):
                if range.isEmpty == false { pieces.append(String(line[range])) }
                guard range.upperBound < line.endIndex else { return pieces }
                rest = line[(range.isEmpty ? line.index(after: range.upperBound) : range.upperBound)...]
            }
        }
    }

    static func first(of compiled: ICUCompiledPattern?, in text: Substring, _ budget: inout PatternBudget) -> Found {
        guard let compiled else { return .untold }
        let whole = String(text)
        switch ICUPatternEngine().search(compiled, in: whole, budget: &budget) {
        case .noMatch:
            return .nowhere
        case .exhausted:
            return .untold
        case .match(let range):
            let lead = whole.utf8.distance(from: whole.startIndex, to: range.lowerBound)
            let start = text.utf8.index(text.startIndex, offsetBy: lead)
            let end = text.utf8.index(start, offsetBy: whole.utf8.distance(from: range.lowerBound, to: range.upperBound))
            return .at(start..<end)
        }
    }

    func compiled() -> ICUCompiledPattern? {
        guard texts.isEmpty == false else { return nil }
        var pattern = texts.map(translated).joined(separator: "|")
        if wholeLines { pattern = "^(?:\(pattern))$" } else if wholeWords { pattern = "(?<!\\w)(?:\(pattern))(?!\\w)" }
        if foldsCase { pattern = "(?i)" + pattern }
        do {
            return try ICUPatternEngine().compile(pattern)
        } catch {
            // swallow: a pattern rv can't run is `untold`, which keeps every line.
            return nil
        }
    }

    /// `text` as ICU reads it.
    private func translated(_ text: String) -> String {
        guard dialect != .fixed else { return text.map(Self.literal).joined() }
        var out = ""
        var rest = text[...]
        while let character = rest.popFirst() {
            switch character {
            case "\\":
                guard let next = rest.popFirst() else { return out + "\\\\" }
                if next == "<" || next == ">" {
                    out += "\\b"
                } else {
                    // `\(` groups in a basic pattern, and is a bracket elsewhere.
                    out += dialect == .basic && "(){}|+?".contains(next) ? String(next) : "\\" + String(next)
                }
            case "[":
                out += "[" + Self.set(&rest, escapes: dialect == .extended)
            case "(", ")", "{", "}", "|", "+", "?":
                out += dialect == .basic ? "\\" + String(character) : String(character)
            default:
                out.append(character)
            }
        }
        return out
    }

    /// The rest of `[…]`. A `[` inside is text to `grep` and opens a set to
    /// ICU; so does `[:alpha:]`, which both read alike.
    private static func set(_ rest: inout Substring, escapes: Bool) -> String {
        var out = ""
        if rest.first == "^" { out.append(rest.removeFirst()) }
        if rest.first == "]" { rest.removeFirst(); out += "\\]" }
        while let character = rest.popFirst() {
            if character == "]" { return out + "]" }
            if character == "[", rest.first == ":", let end = rest.range(of: ":]") {
                out += "[" + rest[..<end.upperBound]
                rest = rest[end.upperBound...]
            } else if character == "\\", escapes, let next = rest.popFirst() {
                out += "\\" + String(next)
            } else {
                out += "[\\&".contains(character) ? "\\" + String(character) : String(character)
            }
        }
        return out
    }

    private static func literal(_ character: Character) -> String {
        character.isLetter || character.isNumber || character.isWhitespace ? String(character) : "\\" + String(character)
    }
}
