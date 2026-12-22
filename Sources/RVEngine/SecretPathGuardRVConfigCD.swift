import Foundation

/// A `cd` into rv's config folder that only lists or reads what pack fix 1
/// lets an agent read (Chris, 21 Dec 2026): `cd ~/.config/rv; ls -lT | head;
/// wc -l judge-log.jsonl`. The `cd` names the folder and reads nothing; what
/// the parts after it read is named relative to it, so each is judged as
/// that folder's file. Split from `SecretPathGuardRVLogs.swift`.
extension SecretPathGuard {
    /// Programs that only print what they are given or the time.
    private static let cdPrinters: Set<String> = ["echo", "printf", "date", "pwd", "sleep", "true"]

    /// Programs that list names and sizes, never a file's content.
    private static let cdListers: Set<String> = ["ls", "stat", "du"]

    /// Programs that print a file's content to the terminal: each name they
    /// are given must be a readable one (`isReadableRVConfigName`).
    private static let cdContentReaders: Set<String> = [
        "cat", "head", "tail", "wc", "grep", "egrep", "fgrep", "cut", "sort", "uniq", "tr", "column",
        "shasum", "sha256sum", "md5", "md5sum", "od", "hexdump", "xxd",
    ]

    /// `view` with the folder of a plain `cd` into rv's config folder
    /// blanked, when every part after it (up to a plain `cd` elsewhere, or
    /// the end) lists, prints, or reads only readable names in that folder
    /// and writes nothing. The `cd` stands outside every substitution; a
    /// part rv cannot place (a variable, substitution, glob, `..`, a
    /// recursive grep, another program, a redirect, a relative `cd`) keeps
    /// the whole command as it was.
    static func blankingRVConfigCD(_ segments: [String], in view: String, atTop: TopLevelSegments = .none) -> String {
        guard view.contains("cd") else { return view }
        var blanked = view
        for (index, segment) in segments.enumerated() {
            let words = ShellPipeline.tokenize(segment)
            guard words.count == 2, words[0].lexeme == "cd", words[0].wasQuoted == false,
                  let folder = rvConfigFolderRest(words[1].lexeme),
                  let range = boundedRange(of: segment, in: blanked),
                  standsOutsideSubstitution(blanked[..<range.lowerBound]) || atTop.begins(segment),
                  regionOnlyReads(segments[(index + 1)...], folder: folder)
            else { continue }
            var inSegment = String(blanked[range])
            if let found = boundedRange(of: words[1].lexeme, in: inSegment) {
                inSegment.replaceSubrange(found, with: String(repeating: " ", count: inSegment[found].count))
                blanked.replaceSubrange(range, with: inSegment)
            }
        }
        return blanked
    }

    /// The folder `path` names inside rv's config folder (`""` for the
    /// folder itself, `"decisions"`), or nil when it is no plain spelling
    /// of one (`isRVConfigListing`).
    private static func rvConfigFolderRest(_ path: String) -> String? {
        guard isRVConfigListing(path), let range = path.range(of: "/.config/rv") else { return nil }
        let rest = path[range.upperBound...].drop(while: { $0 == "/" })
        let trimmed = rest.hasSuffix("/") ? String(rest.dropLast()) : String(rest)
        guard trimmed.split(separator: "/").allSatisfy({ $0 != "." }) else { return nil }
        return trimmed
    }

    /// Whether every part in `region` only reads, as `blankingRVConfigCD`
    /// requires, run in `folder` (relative to rv's config folder).
    private static func regionOnlyReads(_ region: ArraySlice<String>, folder: String) -> Bool {
        for segment in region {
            let trimmed = segment.trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmed.isEmpty { continue }
            // `find . \( -name a -o -name b \)`: find's own grouping words,
            // which the matching view may spell bare (`find . ( -name a )`).
            let core = blankingFindGroups(droppingPlainInput(
                trimmed.replacingOccurrences(of: "2>/dev/null", with: "").replacingOccurrences(of: "2>&1", with: "")
                    .replacingOccurrences(of: "\\(", with: "  ").replacingOccurrences(of: "\\)", with: "  ")))
            guard core.contains(where: { "`()<>{};&\n".contains($0) }) == false else { return false }
            for stage in core.split(separator: "|", omittingEmptySubsequences: false) {
                switch stageReads(String(stage), folder: folder) {
                case .reads: continue
                case .leaves: return true
                case .other: return false
                }
            }
        }
        return true
    }

    /// `text` with each `(` or `)` that stands as a word of its own blanked,
    /// when `find` leads it: find's grouping, not a subshell. A paren glued
    /// to anything (`(cat x`, `$(…)`, `<(…)`) stays and keeps the region.
    private static func blankingFindGroups(_ text: String) -> String {
        let words = text.split(separator: " ", omittingEmptySubsequences: true)
        guard words.first == "find" else { return text }
        var chars = Array(text)
        let stageEnd = chars.firstIndex(of: "|") ?? chars.endIndex
        for index in chars[..<stageEnd].indices where chars[index] == "(" || chars[index] == ")" {
            let before = index == chars.startIndex || chars[index - 1] == " "
            let after = index + 1 == chars.endIndex || chars[index + 1] == " "
            if before, after { chars[index] = " " }
        }
        return String(chars)
    }

    private enum StageReading { case reads, leaves, other }

    /// How one pipeline stage after the `cd` reads: only readable names
    /// (`reads`), a plain `cd` out of rv's folder that ends the region
    /// (`leaves`), or anything else.
    private static func stageReads(_ stage: String, folder: String) -> StageReading {
        let words = ShellPipeline.tokenize(stage)
        guard let head = words.first, head.wasQuoted == false else { return .other }
        let operands = words.dropFirst().map(\.lexeme)
        switch head.lexeme {
        case "cd":
            // A plain folder outside rv's ends the region; anything else
            // (`cd ..`, `cd -`, `cd $D`) may land back inside.
            guard operands.count == 1, let target = operands.first,
                  target.hasPrefix("/") || target.hasPrefix("~/"),
                  target.contains(where: { "$`*?[{".contains($0) }) == false,
                  target.contains("..") == false, target.contains(".config/rv") == false
            else { return .other }
            return .leaves
        case let name where cdPrinters.contains(name):
            return .reads
        case let name where cdListers.contains(name):
            return operands.allSatisfy({ $0.contains(where: { "$`".contains($0) }) == false }) ? .reads : .other
        case "find":
            guard findOnlyLists(operands),
                  operands.allSatisfy({ $0.contains(where: { "$`".contains($0) }) == false })
            else { return .other }
            return .reads
        case let name where cdContentReaders.contains(name):
            if ["grep", "egrep", "fgrep"].contains(name), operands.contains(where: isRecursiveGrepFlag) { return .other }
            // `sort -o x` and `uniq in out` write a file.
            if name == "sort", operands.contains(where: { $0.hasPrefix("-o") || $0.hasPrefix("--o") }) { return .other }
            if name == "uniq", operands.filter({ $0.hasPrefix("-") == false }).count > 1 { return .other }
            if name == "xxd", xxdOnlyPrints(operands) == false { return .other }
            for operand in operands where operand.hasPrefix("-") == false {
                // A name spelled from home or `/` is the scan's own.
                if operand.hasPrefix("/") || operand.hasPrefix("~") { continue }
                let inside = folder.isEmpty ? operand : folder + "/" + operand
                guard isReadableRVConfigName(inside) else { return .other }
            }
            return .reads
        default:
            return .other
        }
    }

    private static func isRecursiveGrepFlag(_ word: String) -> Bool {
        if word.hasPrefix("--") { return word.hasPrefix("--recursive") || word.hasPrefix("--dereference-recursive")
            || word.hasPrefix("--directories=recurse") || word.hasPrefix("--include") || word.hasPrefix("--exclude-dir") }
        return word.hasPrefix("-") && (word.contains("r") || word.contains("R") || word.contains("d"))
    }
}
