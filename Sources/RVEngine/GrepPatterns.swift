import Foundation
import RVDomain

/// The patterns of `line`'s `grep` commands, as written between their
/// quotes: the text grep matches, never a path it opens or writes. A word
/// found only there (`grep -E "/.local/bin/rv-(microvm|host)"`) names no
/// file. A grep run by its plain name with no launcher, reading no pattern
/// file (`-f`), with options rv knows; every place the pattern stands in
/// `line` must be quoted, so a text the shell rewrote never passes.
public func readOnlyGrepPatterns(in line: String) -> [String] {
    let found = launchedCommandHeads(line).compactMap { grepPatterns($0, line: line) }.flatMap { $0 }
    // A pattern that also stands anywhere else in `line` (`cp x "<same>"`)
    // is that word too: only one that stands nowhere but as a grep's
    // pattern is set aside.
    var uses: [String: Int] = [:]
    for pattern in found { uses[pattern, default: 0] += 1 }
    return uses.filter { occurrences(of: $0.key, in: line) == $0.value }.map(\.key)
}

private func grepPatterns(_ command: LaunchedCommand, line: String) -> [String]? {
    guard command.headIsDynamic == false, command.speculative == false, command.truncated == false,
          command.launchers.isEmpty
    else { return nil }
    let head = foldedWord(command.head)
    guard head.contains("/") == false, commandName(command.head) == head, grepNames.contains(head) else {
        return nil
    }
    let words = Array(command.guardArgv.dropFirst())
    var patterns: [String] = []
    var operands: [String] = []
    var index = 0
    var optionsEnded = false
    while index < words.count {
        let word = words[index]
        index += 1
        if optionsEnded || word.hasPrefix("-") == false || word == "-" {
            operands.append(word)
            continue
        }
        if word == "--" {
            optionsEnded = true
        } else if word.hasPrefix("--") {
            let name = String(word.split(separator: "=", maxSplits: 1).first ?? "")
            if name == "--regexp" {
                if let value = word.split(separator: "=", maxSplits: 1).dropFirst().first {
                    patterns.append(String(value))
                } else {
                    guard index < words.count else { return nil }
                    patterns.append(words[index])
                    index += 1
                }
            } else if grepLongWithValue.contains(name) {
                if word.contains("=") == false { index += 1 }
            } else if grepLongFlags.contains(name) == false {
                return nil
            }
        } else {
            // A cluster of short flags; the last may take the next word
            // (`-A 12`, `-e PAT`), or the rest of the word (`-B3`, `-ePAT`).
            let letters = Array(word.dropFirst())
            for (offset, letter) in letters.enumerated() {
                if grepShortFlags.contains(letter) { continue }
                guard grepShortWithValue.contains(letter) else { return nil }
                let rest = String(letters[(offset + 1)...])
                let value: String
                if rest.isEmpty {
                    guard index < words.count else { return nil }
                    value = words[index]
                    index += 1
                } else {
                    value = rest
                }
                if letter == "e" { patterns.append(value) }
                break
            }
        }
    }
    if patterns.isEmpty {
        guard let first = operands.first else { return nil }
        patterns.append(first)
    }
    let quoted = patterns.allSatisfy { pattern in
        guard pattern.isEmpty == false else { return false }
        let single = pattern.contains("'") ? 0 : occurrences(of: "'" + pattern + "'", in: line)
        let double = pattern.contains(where: { "$`\\\"".contains($0) })
            ? 0 : occurrences(of: "\"" + pattern + "\"", in: line)
        return single + double > 0 && occurrences(of: pattern, in: line) == single + double
    }
    return quoted ? patterns : nil
}

private let grepNames: Set<String> = ["grep", "egrep", "fgrep", "ggrep"]
private let grepShortFlags: Set<Character> = Set("EFGPiyvwxcLlqsbHhnoaIrRUzZT0123456789")
/// `-f` reads a pattern file rv does not see: not listed, so it is no such grep.
private let grepShortWithValue: Set<Character> = ["e", "m", "A", "B", "C", "d", "D"]
private let grepLongFlags: Set<String> = [
    "--extended-regexp", "--fixed-strings", "--basic-regexp", "--perl-regexp", "--ignore-case", "--no-ignore-case",
    "--invert-match", "--word-regexp", "--line-regexp", "--count", "--files-with-matches",
    "--files-without-match", "--quiet", "--silent", "--no-messages", "--byte-offset", "--with-filename",
    "--no-filename", "--line-number", "--only-matching", "--text", "--recursive", "--dereference-recursive",
    "--null", "--null-data", "--initial-tab", "--color", "--colour",
]
private let grepLongWithValue: Set<String> = [
    "--max-count", "--after-context", "--before-context", "--context", "--include", "--exclude",
    "--exclude-dir", "--label", "--binary-files", "--devices", "--directories",
]

private func occurrences(of needle: String, in text: String) -> Int {
    text.components(separatedBy: needle).count - 1
}
