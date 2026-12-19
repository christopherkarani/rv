import Foundation
import RVDomain

/// Whether `command` is a `sed` that only reads and prints: run by its
/// plain name, with no option but `-n`, `-E`, `-r`, `-u`, `-s`, `-z`, `-e
/// SCRIPT` and their long spellings (`-i` edits files, `-f` reads a script
/// rv does not see, and every other option counts as unknown), and every
/// script written in single quotes on `line` and parsed whole by `sedScriptEffects`
/// with no `w`/`W` write and no GNU `e` command or `s///e` flag. Its
/// operands are then data to it, as `awk`'s are under `awkOnlyReads`: `sed
/// -E 's/\(in ([^)]*)\)//'` never runs `[^)]*`.
///
/// Quotes are read from `line` as `awkOnlyReads` reads them: each script's
/// text must appear there, and every place it does wrapped in single
/// quotes, so a text the shell rewrote never passes.
func sedOnlyReads(_ command: LaunchedCommand, line: String?) -> Bool {
    sedOnlyReadScripts(command, line: line, doubleQuoted: false) != nil
}

/// The scripts of `line`'s sed commands that only read (`sedOnlyReads`),
/// as written between their quotes. A word found only there is data the
/// sed matches or prints, never a path it opens or writes.
public func readOnlySedScripts(in line: String) -> [String] {
    launchedCommandHeads(line).compactMap { sedOnlyReadScripts($0, line: line, doubleQuoted: true) }.flatMap { $0 }
}

/// `sedOnlyReads`' scripts, or nil when `command` is no such sed.
/// `doubleQuoted`: a script may also stand in double quotes the shell
/// leaves as written (the MCP host guard reads single quotes only).
func sedOnlyReadScripts(_ command: LaunchedCommand, line: String?, doubleQuoted: Bool) -> [String]? {
    guard let line, command.headIsDynamic == false, command.speculative == false, command.truncated == false,
          command.launchers.isEmpty
    else { return nil }
    let head = foldedWord(command.head)
    guard head.contains("/") == false, commandName(command.head) == head, sedReaderNames.contains(head) else {
        return nil
    }
    let words = Array(command.guardArgv.dropFirst())
    var scripts: [String] = []
    var index = 0
    while index < words.count {
        let word = words[index]
        index += 1
        if word == "--" { break }
        guard word.hasPrefix("-"), word.count > 1 else { continue }
        if word == "-e" || word == "--expression" {
            guard index < words.count else { return nil }
            scripts.append(words[index])
            index += 1
        } else if word.hasPrefix("--expression=") {
            scripts.append(String(word.dropFirst("--expression=".count)))
        } else if sedReadOnlyLongOptions.contains(word) {
            continue
        } else if word.hasPrefix("--") {
            return nil
        } else if word.dropFirst().allSatisfy({ sedReadOnlyFlags.contains($0) }) == false {
            return nil
        }
    }
    if scripts.isEmpty {
        // The script is the first operand (options may follow it: GNU sed
        // permutes, and the loop above already read them all).
        let operands = words.filter { $0.hasPrefix("-") == false || $0 == "-" }
        guard let first = operands.first, first.hasPrefix("-") == false else { return nil }
        scripts.append(first)
    }
    let plain = scripts.allSatisfy { script in
        guard script.isEmpty == false else { return false }
        let single = script.contains("'") ? 0 : occurrences(of: "'" + script + "'", in: line)
        let double = doubleQuoted == false || script.contains(where: { "$`\\\"".contains($0) })
            ? 0 : occurrences(of: "\"" + script + "\"", in: line)
        guard single + double > 0, occurrences(of: script, in: line) == single + double else { return false }
        let effects = sedScriptEffects(script)
        return effects.unparseable == false && effects.executes == false && effects.writeTargets.isEmpty
    }
    return plain ? scripts : nil
}

private let sedReaderNames: Set<String> = ["sed", "gsed"]
private let sedReadOnlyFlags: Set<Character> = ["n", "E", "r", "u", "s", "z"]
private let sedReadOnlyLongOptions: Set<String> = [
    "--quiet", "--silent", "--regexp-extended", "--unbuffered", "--separate", "--null-data", "--posix",
]

private func occurrences(of needle: String, in text: String) -> Int {
    text.components(separatedBy: needle).count - 1
}
