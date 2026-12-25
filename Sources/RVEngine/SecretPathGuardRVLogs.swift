import Foundation

/// rv's own logs an agent may read (Chris, 19 Dec 2026): the files in rv's
/// config folder that hold no login, key or session token. Everything else
/// there (`config.json`, `mcp.json`, `secrets.json`, `seats.json`,
/// `workspace-sessions.jsonl`, any name not listed) still stops, and so does
/// any write: a read counts only through a plain reader with nothing
/// written. Split from `SecretPathGuard.swift`.
extension SecretPathGuard {
    /// Files directly in rv's config folder that are logs.
    private static let readableLogFiles: Set<String> = [
        "blocks.jsonl", "judge-log.jsonl", "egress-denials.jsonl", "exemption-drops.jsonl",
        "box-landings.jsonl", "runtime-admission.jsonl", "policy-revisions.log", "launchd.log",
        "rvd-starts.json",
    ]

    /// Folders whose every file is a log or a published image part, so a
    /// glob or a recursive read inside them reads nothing else.
    private static let readableFolders: [String] = ["decisions", "microvm/kernel"]

    /// Commands that only read their file operands and print to stdout.
    /// Never one with an output-file operand or option (`sort -o`, `uniq
    /// in out`, `file -C`).
    static let logReaders: Set<String> = [
        "cat", "head", "tail", "wc", "grep", "egrep", "fgrep", "jq", "cut",
        "shasum", "sha256sum", "md5", "md5sum", "stat", "ls",
    ]

    /// `view` with the rv-config words of each plain log read blanked:
    /// `tail -2 ~/.config/rv/box-landings.jsonl | cut -c1-220`. A segment
    /// counts when a reader runs it, it stands inside no substitution, its
    /// output reaches only the terminal or a text filter, it writes nothing,
    /// and every rv-config word in it names a readable log. One word that
    /// names anything else (`cat ~/.config/rv/box-landings.jsonl
    /// ~/.config/rv/mcp.json`) keeps the whole segment.
    static func blankingReadableRVLogs(
        _ segments: [String], in view: String, atTop: TopLevelSegments = .none
    ) -> String {
        var blanked = view
        for segment in segments {
            let words = ShellPipeline.tokenize(segment)
            guard let head = words.first, head.wasQuoted == false, logReaders.contains(head.lexeme) else { continue }
            // Most reads name no rv log: asked before the scans of the whole view.
            let named = words.dropFirst().map(\.lexeme).filter { $0.contains(".config/rv") }
            guard named.isEmpty == false, named.allSatisfy(isReadableRVLog),
                  segment.replacingOccurrences(of: "2>/dev/null", with: "").replacingOccurrences(of: "2>&1", with: "")
                      .contains(where: { "`()<>".contains($0) }) == false,
                  let range = boundedRange(of: segment, in: blanked),
                  standsOutsideSubstitution(blanked[..<range.lowerBound]) || atTop.begins(segment),
                  pipesOnlyToTextFilter(blanked[range.upperBound...]),
                  writesNoOutput(blanked[range.lowerBound...])
            else { continue }
            // jq loads modules from its library path (`-L ~/.config`,
            // `import "rv/mcp" as $m`): any library word keeps the segment.
            if head.lexeme == "jq", words.contains(where: { word in
                word.lexeme.hasPrefix("-L") || word.lexeme.hasPrefix("--library-path")
                    || word.lexeme.contains("import") || word.lexeme.contains("include")
            }) { continue }
            var inSegment = String(blanked[range])
            for word in named {
                guard let found = boundedRange(of: word, in: inSegment) else { continue }
                inSegment.replaceSubrange(found, with: String(repeating: " ", count: inSegment[found].count))
            }
            blanked.replaceSubrange(range, with: inSegment)
        }
        return blanked
    }

    /// Whether `word` names one of rv's readable logs: a home spelling of
    /// rv's config folder (`isRVConfigListing`'s), then a listed file, or a
    /// path inside a listed folder. No `..`, no `$` past the home, no
    /// backslash, and a glob only in the last name inside a listed folder.
    static func isReadableRVLog(_ word: String) -> Bool {
        guard word.contains("..") == false, word.contains("\\") == false,
              let range = word.range(of: "/.config/rv/")
        else { return false }
        let prefix = String(word[..<range.lowerBound])
        let parts = prefix.split(separator: "/", omittingEmptySubsequences: false)
        let homeLike = ["~", "$HOME", "${HOME}", "/root"].contains(prefix)
            || (parts.count == 3 && parts[0].isEmpty && ["Users", "home"].contains(parts[1])
                && parts[2].isEmpty == false && parts[2].contains(where: { "*?[{$`".contains($0) }) == false)
        guard homeLike else { return false }
        let rest = String(word[range.upperBound...])
        // No brace expansion either: `decisions/.{.,}/mcp.json` is `../mcp.json`.
        guard rest.isEmpty == false, rest.contains(where: { "$`{},".contains($0) }) == false,
              rest.contains("//") == false
        else { return false }
        if readableLogFiles.contains(rest) { return true }
        // Past the folder, only the last name may hold a glob, and never one
        // that can reach a dot name: old bash matches `.?` and `.*` against
        // `..` (`decisions/.?/mcp.json`).
        let globs: (Substring) -> Bool = { part in part.contains(where: { "*?[]".contains($0) }) }
        return readableFolders.contains { folder in
            guard rest == folder || rest == folder + "/" || rest.hasPrefix(folder + "/") else { return false }
            let parts = rest.dropFirst(folder.count).split(separator: "/")
            for (index, part) in parts.enumerated() {
                if part == "." { return false }
                if globs(part), index != parts.count - 1 || part.hasPrefix(".") || part.hasPrefix("[") {
                    return false
                }
            }
            return true
        }
    }
}
