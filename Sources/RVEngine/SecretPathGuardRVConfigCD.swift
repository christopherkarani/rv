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
        "shasum", "sha256sum", "md5", "md5sum", "od", "hexdump", "xxd", "sed", "file", "dumpe2fs", "debugfs",
    ]

    /// Whole commands that open no file in the folder they run in.
    private static let cdNeutralCommands: Set<[String]> = [
        ["tmux", "ls"], ["tmux", "list-sessions"], ["rv", "box", "list"],
    ]

    /// Programs a `find` inside one of rv's log folders may run on what it
    /// finds: every file there is one an agent may read.
    private static let findReaders: Set<String> = ["ls", "stat", "cat", "head", "tail", "wc", "grep"]

    /// Whether a `find` run in `folder` reads only inside it, and `folder`
    /// is one of rv's log folders (`readableFolders`): its paths are
    /// relative with no `..`, it follows no link out, and each command it
    /// runs is a reader given only `{}` and options that name no file.
    private static func findOnlyReadsInside(_ operands: [String], folder: String, findEnds: Bool) -> Bool {
        guard readableFolders.contains(where: { folder == $0 || folder.hasPrefix($0 + "/") }),
              folder.split(separator: "/").allSatisfy({ $0 != "." && $0 != ".." }),
              findPaths(operands).allSatisfy({ path in
                  path.hasPrefix("/") == false && path.hasPrefix("~") == false && path.contains("..") == false
              }),
              findOnlyLists(operands, cutAtSemicolon: findEnds, running: findReaders)
        else { return false }
        var inClause = false
        for word in operands {
            if word == "-exec" || word == "-execdir" { inClause = true; continue }
            if [";", "\\;", "+", "\\"].contains(word) { inClause = false; continue }
            guard inClause else { continue }
            // An option naming a file (`grep -f../../mcp.json`) reads it.
            if findReaders.contains(word) || word == "{}" { continue }
            if word.hasPrefix("-"), word.contains("/") == false, word.contains("..") == false { continue }
            return false
        }
        return true
    }

    /// `view` with the folder of a plain `cd` into rv's config folder
    /// blanked, when every part after it (up to a plain `cd` elsewhere, or
    /// the end) lists, prints, or reads only readable names in that folder
    /// and writes nothing. The `cd` stands outside every substitution; a
    /// part rv cannot place (a variable, substitution, glob, `..`, a
    /// recursive grep, another program, a redirect, a relative `cd`) keeps
    /// the whole command as it was.
    ///
    /// `allShapes` false: the region reads as in build 35 (5f7cb066):
    /// plain heads, its readers and names, no loop, find reader or find
    /// grouping (`RVFolderReadRelaxation.older`).
    static func blankingRVConfigCD(
        _ segments: [String], in view: String, atTop: TopLevelSegments = .none, allShapes: Bool = true
    ) -> String {
        guard view.contains("cd") else { return view }
        var blanked = view
        for (index, segment) in segments.enumerated() {
            let words = ShellPipeline.tokenize(segment)
            guard words.count == 2, words[0].lexeme == "cd", words[0].wasQuoted == false,
                  let folder = rvConfigFolderRest(words[1].lexeme),
                  let range = boundedRange(of: segment, in: blanked),
                  standsOutsideSubstitution(blanked[..<range.lowerBound]) || atTop.begins(segment),
                  regionOnlyReads(
                      segments[(index + 1)...], folder: folder, view: blanked, after: range.upperBound,
                      allShapes: allShapes)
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
    ///
    /// A plain `cd` elsewhere ends the region only when it surely ran
    /// before all that follows (`leavesForGood`); after `;`, `||` or in a
    /// pipeline or group it may have failed or changed no folder of this
    /// shell, so what follows is still judged as read in `folder` (and the
    /// scan judges it from the `cd`'s folder as well).
    private static func regionOnlyReads(
        _ region: ArraySlice<String>, folder: String, view: String, after start: String.Index, allShapes: Bool
    ) -> Bool {
        var loops: [String: [String]] = [:]
        var cursor = start
        for (offset, segment) in zip(region.indices, region) {
            let trimmed = segment.trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmed.isEmpty { continue }
            let tail = String(view[cursor...])
            let placed = boundedRange(of: trimmed, in: tail).map { found -> Range<String.Index> in
                let lower = view.index(cursor, offsetBy: tail.distance(from: tail.startIndex, to: found.lowerBound))
                return lower..<view.index(lower, offsetBy: trimmed.count)
            }
            if let placed { cursor = placed.upperBound }
            // `\;` read as `;` (`resolvingSpellings`) ends a find's piece at
            // its `-exec` clause: it ends there only when what follows cannot
            // be more of find's words (`endsBeforeShellCommand`).
            let next = region[(offset + 1)...].lazy.map { $0.trimmingCharacters(in: .whitespaces) }.first { $0.isEmpty == false }
            let findEnds = next.map { "!-(),\\'\"{}+".contains($0.first ?? " ") == false } ?? true
            // `find . \( -name a -o -name b \)`: find's own grouping words,
            // which the matching view may spell bare (`find . ( -name a )`).
            let core = (allShapes ? blankingFindGroups : { $0 })(droppingPlainInput(
                trimmed.replacingOccurrences(of: "2>/dev/null", with: "").replacingOccurrences(of: "2>&1", with: "")
                    .replacingOccurrences(of: "\\(", with: "  ").replacingOccurrences(of: "\\)", with: "  ")))
            // A find's own `{}` and `\;` end its `-exec` clause.
            let shellText = allShapes && core.hasPrefix("find ")
                ? core.replacingOccurrences(of: " {} ", with: "  ").replacingOccurrences(of: "\\;", with: "  ")
                    .replacingOccurrences(of: " {}", with: " ")
                : core
            guard shellText.contains(where: { "`()<>{};&\n".contains($0) }) == false else { return false }
            if core.allSatisfy(\.isWhitespace) { continue }
            for stage in core.split(separator: "|", omittingEmptySubsequences: false) {
                let reading = allShapes
                    ? stageReads(String(stage), folder: folder, findEnds: findEnds, view: view, loops: &loops)
                    : olderStageReads(String(stage), folder: folder)
                switch reading {
                case .reads: continue
                case .leaves:
                    if let placed, leavesForGood(placed, in: view) { return true }
                    continue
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

    /// Whether the `cd` at `range` in `view` surely ran before everything
    /// after it: it stands alone (no pipe or group before it), and all that
    /// follows is joined to it by `&&`, with no `;`, `||`, newline,
    /// background `&` or group end after it. Anything else may run after a
    /// `cd` that failed (`cd /x; cat mcp.json`, `cd /x || true; …`) or ran
    /// in a subshell (`cd /x | true`, `(cd /x && a); …`).
    private static func leavesForGood(_ range: Range<String.Index>, in view: String) -> Bool {
        let before = view[..<range.lowerBound].reversed().first(where: { $0 != " " && $0 != "\t" })
        guard before.map({ "|(){}`!".contains($0) == false }) ?? true else { return false }
        let rest = view[range.upperBound...].drop(while: { $0 == " " || $0 == "\t" })
        guard rest.hasPrefix("&&") else { return false }
        let chars = Array(rest)
        var index = 0
        while index < chars.count {
            let char = chars[index]
            if ";\n(){}`".contains(char) { return false }
            if char == "|", index + 1 < chars.count, chars[index + 1] == "|" { return false }
            if char == "&" {
                guard index + 1 < chars.count, chars[index + 1] == "&" else { return false }
                index += 2
                continue
            }
            index += 1
        }
        return true
    }

    private enum StageReading { case reads, leaves, other }

    /// How one pipeline stage after the `cd` reads: only readable names
    /// (`reads`), a plain `cd` out of rv's folder that ends the region
    /// (`leaves`), or anything else.
    private static func stageReads(
        _ stage: String, folder: String, findEnds: Bool, view: String, loops: inout [String: [String]]
    ) -> StageReading {
        let words = ShellPipeline.tokenize(stage)
        guard let head = words.first, head.wasQuoted == false else { return .other }
        let operands = words.dropFirst().map(\.lexeme)
        if cdNeutralCommands.contains(words.map(\.lexeme)) { return .reads }
        if namesFileThroughOption(readerProgram(head.lexeme, in: view), operands) { return .other }
        switch readerProgram(head.lexeme, in: view) {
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
        case "for":
            // `for d in */`: the list reads nothing; a reader of `$d/x` in
            // the body is judged once per listed word (`*/x` is no
            // readable name).
            // A loop over `HOME`, `PATH`, `CDPATH` or `IFS` moves `~` or
            // what a name runs (`for HOME in .; do cat ~/mcp.json`).
            guard operands.count >= 2, operands[1] == "in", isPlainLoopName(operands[0]),
                  operands.allSatisfy({ $0.contains(where: { "$`".contains($0) }) == false })
            else { return .other }
            loops[operands[0]] = Array(operands.dropFirst(2))
            return .reads
        case "done":
            return operands.isEmpty ? .reads : .other
        case let name where cdListers.contains(name):
            // A listing prints names whatever `$d` holds.
            return operands.allSatisfy({ $0.contains("`") == false }) ? .reads : .other
        case "find":
            guard operands.allSatisfy({ $0.contains(where: { "$`".contains($0) }) == false }) else { return .other }
            if findOnlyLists(operands, cutAtSemicolon: findEnds) { return .reads }
            return findOnlyReadsInside(operands, folder: folder, findEnds: findEnds) ? .reads : .other
        case let name where cdContentReaders.contains(name):
            if ["grep", "egrep", "fgrep"].contains(name), operands.contains(where: isRecursiveGrepFlag) { return .other }
            // `sort -o x` and `uniq in out` write a file.
            if name == "sort", operands.contains(where: { $0.hasPrefix("-o") || $0.hasPrefix("--o") }) { return .other }
            if name == "uniq", operands.count(where: { $0.hasPrefix("-") == false }) > 1 { return .other }
            if name == "xxd", xxdOnlyPrints(operands) == false { return .other }
            let shaped = plainReaderFiles(name, operands) ?? grepFiles(name, operands)
            if shaped == nil, ["sed", "file", "dumpe2fs", "debugfs"].contains(name) { return .other }
            for written in shaped ?? operands.filter({ $0.hasPrefix("-") == false }) {
                guard let spellings = loopSpellings(written, loops: loops) else { return .other }
                for operand in spellings {
                    // A name spelled from home or `/` is the scan's own.
                    if operand.hasPrefix("/") || operand.hasPrefix("~") { continue }
                    let inside = folder.isEmpty ? operand : folder + "/" + operand
                    guard isReadableRVConfigName(inside) else { return .other }
                }
            }
            return .reads
        default:
            return .other
        }
    }

    /// Whether an option of `operands` names a file the reader opens:
    /// `wc --files0-from=mcp.json` prints that file's content in its
    /// errors, and the stage checks only plain operands as names. Long
    /// options naming a file (`--files0-from`, `--exclude-from`,
    /// `--file`, `--reference`, …) and `du -X` refuse the stage, spelled
    /// with `=` or not (review of 3aa523c8).
    static func namesFileThroughOption(_ program: String, _ operands: [String]) -> Bool {
        operands.contains { operand in
            guard operand.hasPrefix("-") else { return false }
            if operand.hasPrefix("--") {
                let name = operand.dropFirst(2).split(separator: "=", maxSplits: 1).first.map(String.init)?.lowercased() ?? ""
                return ["from", "file", "exclude", "include", "reference", "pattern"].contains { name.contains($0) }
            }
            return program == "du" && operand.hasPrefix("-X")
        }
    }

    /// The readers a build 35 region took (5f7cb066).
    private static let olderContentReaders: Set<String> = [
        "cat", "head", "tail", "wc", "grep", "egrep", "fgrep", "cut", "sort", "uniq", "tr", "column",
        "shasum", "sha256sum", "md5", "md5sum",
    ]

    /// `stageReads` as build 35 read a stage: a plain head, no loop, a
    /// `find` that only lists, and only names build 35 read
    /// (`isOlderRVConfigName`).
    private static func olderStageReads(_ stage: String, folder: String) -> StageReading {
        let words = ShellPipeline.tokenize(stage)
        guard let head = words.first, head.wasQuoted == false else { return .other }
        let operands = words.dropFirst().map(\.lexeme)
        if namesFileThroughOption(head.lexeme, operands) { return .other }
        let plain = operands.allSatisfy { $0.contains(where: { "$`".contains($0) }) == false }
        switch head.lexeme {
        case "cd":
            var loops: [String: [String]] = [:]
            return stageReads(stage, folder: folder, findEnds: true, view: stage, loops: &loops)
        case let name where cdPrinters.contains(name):
            return .reads
        case let name where cdListers.contains(name):
            return plain ? .reads : .other
        case "find":
            return plain && findOnlyLists(operands) ? .reads : .other
        case let name where olderContentReaders.contains(name):
            if ["grep", "egrep", "fgrep"].contains(name), operands.contains(where: isRecursiveGrepFlag) { return .other }
            if name == "sort", operands.contains(where: { $0.hasPrefix("-o") || $0.hasPrefix("--o") }) { return .other }
            if name == "uniq", operands.count(where: { $0.hasPrefix("-") == false }) > 1 { return .other }
            for operand in operands where operand.hasPrefix("-") == false {
                // A name spelled from home or `/` is the scan's own.
                if operand.hasPrefix("/") || operand.hasPrefix("~") { continue }
                let inside = folder.isEmpty ? operand : folder + "/" + operand
                guard isReadableRVConfigName(inside), isOlderRVConfigName(inside) else { return .other }
            }
            return .reads
        default:
            return .other
        }
    }

    /// `word` once per word of the loop that sets the one variable it
    /// names (`$p/project.ext4` for `for p in a1 b2`), or `[word]` with no
    /// variable. Nil for any other `$`, or a loop word that is not a plain
    /// relative name (`/x`, `~/x`, `..`): the scan never sees it.
    private static func loopSpellings(_ word: String, loops: [String: [String]]) -> [String]? {
        guard word.contains("$") else { return [word] }
        for (name, values) in loops {
            let spelled = "$" + name
            guard let found = word.range(of: spelled),
                  word[found.upperBound...].first.map({ $0.isLetter || $0.isNumber || $0 == "_" }) != true
            else { continue }
            let spellings = values.map { word.replacingCharacters(in: found, with: $0) }
            guard values.allSatisfy({ $0.hasPrefix("/") == false && $0.hasPrefix("~") == false && $0.contains("..") == false }),
                  spellings.allSatisfy({ $0.contains("$") == false })
            else { return nil }
            return spellings
        }
        return nil
    }

    /// A `grep`'s operands past its pattern, when the secret-scan view shows
    /// the pattern (`grep -E features:_state`): with no `-e` or `-f`, the
    /// first operand that names no file (no `/`, no `.`) is the pattern.
    /// Any other first operand is judged as a name, and fails closed when it
    /// is no readable one. Nil for another program.
    private static func grepFiles(_ name: String, _ operands: [String]) -> [String]? {
        guard ["grep", "egrep", "fgrep"].contains(name) else { return nil }
        var files = operands.filter { $0.hasPrefix("-") == false }
        let given = operands.contains { $0.hasPrefix("-e") || $0.hasPrefix("-f") || $0.hasPrefix("--regexp") || $0.hasPrefix("--file") }
        if given == false, let pattern = files.first, pattern.contains(where: { $0 == "/" || $0 == "." }) == false {
            files.removeFirst()
        }
        return files
    }

    private static func isRecursiveGrepFlag(_ word: String) -> Bool {
        if word.hasPrefix("--") { return word.hasPrefix("--recursive") || word.hasPrefix("--dereference-recursive")
            || word.hasPrefix("--directories=recurse") || word.hasPrefix("--include") || word.hasPrefix("--exclude-dir") }
        return word.hasPrefix("-") && (word.contains("r") || word.contains("R") || word.contains("d"))
    }
}
