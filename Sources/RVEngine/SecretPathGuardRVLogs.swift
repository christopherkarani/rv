import Foundation

/// What in rv's config folder an agent may read. Chris, 21 Dec 2026
/// ("Packs are the stop list", pack fix 1): reads of `~/.config/rv` run
/// (logs, decisions, `config.json`, listings, sizes), except the files that
/// hold a key, token or login, which stay stopped (Chris, 19 Dec 2026):
/// `seats.json`, `workspace-sessions.jsonl` (its `created` lines carry the
/// workspace host's owner token), `secrets.json`, rv's gateway `mcp.json`
/// (server environments carry keys), the secrets and sign-in folders, and
/// any name that says key, token, secret, auth, credential, login,
/// session, seat, password, private, cookie, account or cert. Chris, 22 Dec
/// 2026 ("Yes, keep only key files"): `runtime-sessions.jsonl` and the box
/// folders (`microvm/`, `workspaces/`, `SecretPathGuardRVBoxFolders.swift`)
/// read too, but for their sign-in, home and seat files. Every write there
/// still stops: a read counts only through a plain reader with nothing
/// written. Split from `SecretPathGuard.swift`.
extension SecretPathGuard {
    /// Folders whose every file is a log rv wrote or a published image
    /// part, so a glob or a recursive read inside them reads nothing else:
    /// the decision logs, the box step logs (`BoxStepsRecord`: agents'
    /// session logs mirrored by the holder, named after the log's own path,
    /// so a name may say "sessions"), the kernel and the guest tools rv
    /// installs (`BoxCodeReview.installScript`), and the root disks rv
    /// unpacks from the published image (`MicroVMPins.rootfs(forDigest:)`,
    /// `<digest>.ext4`; a staged copy's name starts with `.`, which no glob
    /// here reaches).
    static let readableFolders: [String] = [
        "decisions", "microvm/kernel", "microvm/steps", "microvm/guest", "microvm/rootfs",
    ]

    /// First names under rv's config folder that hold a key, token or
    /// login, or a folder that may (the undo and backup copies of the
    /// person's own files, macOS VM images with sign-ins). `microvm` and
    /// `workspaces` are judged name by name (`boxFolderHoldsToken`).
    private static let tokenHoldingNames: Set<String> = [
        "seats.json", "workspace-sessions.jsonl", "secrets.json", "mcp.json",
        "console.json", "link.json", "codex-account.json", "rv-chatgpt.json", "secrets", "secrets-oauth",
        "mcp-oauth", "logins", "boxes", "macvm", "undo", "backups", "rvd-state",
    ]

    /// Logs whose name says "session" but that hold no key, token or login:
    /// `RuntimeSessionLog` writes a launch's id, host, workspace path,
    /// backend, start time and workspace id, nothing more.
    private static let readableSessionLogs: Set<String> = ["runtime-sessions.jsonl"]

    /// Words that mark a name, at any depth, as holding a key or login.
    private static let tokenHoldingWords = [
        "key", "token", "secret", "auth", "cred", "login", "session", "seat", "passw", "private", "cookie",
        "account", "cert", ".pem", ".p12", "sign",
    ]

    /// Whether the folder-relative path `rest` (no glob, no `..`) may hold
    /// a key, token or login.
    private static func holdsToken(_ rest: String) -> Bool {
        let parts = rest.split(separator: "/").map { $0.lowercased() }
        guard let first = parts.first else { return true }
        let lowered = parts.joined(separator: "/")
        if readableFolders.contains(where: { lowered == $0 || lowered.hasPrefix($0 + "/") }) {
            // Every file there is one rv wrote; only a name that says
            // key, token or login past the folder keeps it, as before,
            // but a step log's own path may say "sessions".
            return lowered.hasPrefix("microvm/steps") == false && wordsHoldToken(parts)
        }
        if let inBox = boxFolderHoldsToken(parts) { return inBox || wordsHoldToken(parts) }
        if parts.count == 1, readableSessionLogs.contains(first) { return false }
        if tokenHoldingNames.contains(first) { return true }
        return wordsHoldToken(parts)
    }

    /// Whether any name in `parts` says key, token, login and the like.
    private static func wordsHoldToken(_ parts: [String]) -> Bool {
        parts.contains { part in tokenHoldingWords.contains(where: { part.contains($0) }) }
    }

    /// Commands that only read their file operands and print to stdout.
    /// Never one with an output-file operand or option (`sort -o`, `uniq
    /// in out`, `file -C`).
    private static let logReaders: Set<String> = [
        "cat", "head", "tail", "wc", "grep", "egrep", "fgrep", "jq", "cut",
        "shasum", "sha256sum", "md5", "md5sum", "stat", "ls", "du", "od", "hexdump", "xxd",
        "sed", "file", "dumpe2fs", "debugfs",
    ]

    /// The readers of build 35 (5f7cb066), before the box-folder ones.
    private static let olderLogReaders: Set<String> = [
        "cat", "head", "tail", "wc", "grep", "egrep", "fgrep", "jq", "cut",
        "shasum", "sha256sum", "md5", "md5sum", "stat", "ls", "du",
    ]

    /// Whether a readable log word (`isReadableRVLog`) names what build 35
    /// read too (`isOlderRVConfigName`).
    static func isOlderReadableRVLog(_ word: String) -> Bool {
        guard let range = word.range(of: "/.config/rv/") else { return false }
        return isOlderRVConfigName(String(word[range.upperBound...]))
    }

    /// Whether `rest`, a readable name inside rv's config folder
    /// (`isReadableRVConfigName`), was one in build 35 as well: nothing in
    /// the box folders but the kernel (`microvm/kernel`), no
    /// `runtime-sessions.jsonl`, and past a log folder a glob only in the
    /// last name. Chris's 22 Dec approval of the rest applies only where the
    /// rv-folder gate passes (`RVFolderReadRelaxation.all`).
    static func isOlderRVConfigName(_ rest: String) -> Bool {
        let parts = rest.split(separator: "/").map { $0.lowercased() }
        guard let first = parts.first else { return true }
        if ["workspaces", "runtime-sessions.jsonl"].contains(first) { return false }
        if first == "microvm" {
            guard parts.count >= 2 else { return false }
            guard parts[1] == "kernel" else { return false }
        }
        let past = first == "microvm" ? parts.dropFirst(2) : parts.dropFirst()
        return past.dropLast().allSatisfy { part in part.contains(where: { "*?[]".contains($0) }) == false }
    }

    /// Readers that print only in some shapes (`plainReaderFiles`).
    private static let shapedReaders: Set<String> = ["sed", "file", "dumpe2fs", "debugfs"]

    /// `view` with the rv-config words of each plain log read blanked:
    /// `tail -2 ~/.config/rv/box-landings.jsonl | cut -c1-220`. A segment
    /// counts when a reader runs it, it stands inside no substitution, its
    /// output reaches only the terminal or a text filter, it writes nothing,
    /// and every rv-config word in it names a readable log. One word that
    /// names anything else (`cat ~/.config/rv/box-landings.jsonl
    /// ~/.config/rv/mcp.json`) keeps the whole segment.
    ///
    /// `allShapes` false: only build 35's readers, heads and names count
    /// (`olderLogReaders`, `isOlderRVConfigName`), for a command the
    /// rv-folder gate refuses (`RVFolderReadRelaxation.older`).
    static func blankingReadableRVLogs(
        _ segments: [String], in view: String, atTop: TopLevelSegments = .none, allShapes: Bool = true
    ) -> String {
        var blanked = view
        let programOf: (String) -> String = { allShapes ? readerProgram($0, in: view) : $0 }
        let readers = allShapes ? logReaders : olderLogReaders
        for segment in segments {
            let words = ShellPipeline.tokenize(segment)
            guard let head = words.first, head.wasQuoted == false, readers.contains(programOf(head.lexeme)),
                  droppingPlainInput(
                      segment.replacingOccurrences(of: "2>/dev/null", with: "").replacingOccurrences(of: "2>&1", with: ""))
                      .contains(where: { "`()<>".contains($0) }) == false,
                  let range = boundedRange(of: segment, in: blanked),
                  standsOutsideSubstitution(blanked[..<range.lowerBound]) || atTop.begins(segment),
                  pipesOnlyToTextFilter(blanked[range.upperBound...], before: blanked[..<range.lowerBound]),
                  writesNoOutput(blanked[range.lowerBound...])
            else { continue }
            // jq loads modules from its library path (`-L ~/.config`,
            // `import "rv/mcp" as $m`): any library word keeps the segment.
            let program = programOf(head.lexeme)
            if program == "jq", words.contains(where: { word in
                word.lexeme.hasPrefix("-L") || word.lexeme.hasPrefix("--library-path")
                    || word.lexeme.contains("import") || word.lexeme.contains("include")
            }) { continue }
            if program == "xxd", xxdOnlyPrints(words.dropFirst().map(\.lexeme)) == false { continue }
            if shapedReaders.contains(program), plainReaderFiles(program, words.dropFirst().map(\.lexeme)) == nil {
                continue
            }
            let named = words.dropFirst().map(\.lexeme).filter { $0.contains(".config/rv") }
            guard named.isEmpty == false, named.allSatisfy(isReadableRVLog),
                  allShapes || named.allSatisfy(isOlderReadableRVLog)
            else { continue }
            var inSegment = String(blanked[range])
            for word in named {
                guard let found = boundedRange(of: word, in: inSegment) else { continue }
                inSegment.replaceSubrange(found, with: String(repeating: " ", count: inSegment[found].count))
            }
            blanked.replaceSubrange(range, with: inSegment)
        }
        return blanked
    }

    /// `segment` with each plain input redirect from a readable log or
    /// `/dev/null` dropped (`wc -l < ~/.config/rv/judge-log.jsonl`): the
    /// reader reads that file as it would its operand. A heredoc (`<<`), a
    /// here-string, a process substitution (`<(…)`), a descriptor copy
    /// (`<&3`) or a read from anything else stays, and keeps the segment.
    static func droppingPlainInput(_ segment: String) -> String {
        guard segment.contains("<") else { return segment }
        let chars = Array(segment)
        var out = ""
        var index = 0
        while index < chars.count {
            let char = chars[index]
            let before = index > 0 ? chars[index - 1] : " "
            let after = index + 1 < chars.count ? chars[index + 1] : " "
            guard char == "<", before != "<", before.isNumber == false, "<(&".contains(after) == false else {
                out.append(char)
                index += 1
                continue
            }
            var start = index + 1
            while start < chars.count, chars[start] == " " || chars[start] == "\t" { start += 1 }
            var end = start
            while end < chars.count, chars[end].isWhitespace == false, ";|&<>()`".contains(chars[end]) == false {
                end += 1
            }
            let word = String(chars[start..<end])
            if word == "/dev/null" {
                out.append(" ")
                index = end
                continue
            }
            if isReadableRVLog(word) {
                out.append(" ")
                out += word
                index = end
                continue
            }
            out.append(char)
            index += 1
        }
        return out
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
        return isReadableRVConfigName(String(word[range.upperBound...]))
    }

    /// Whether `rest`, a path inside rv's config folder as written (no
    /// leading `/`), names a file or log folder that holds no key, token or
    /// login (pack fix 1).
    package static func isReadableRVConfigName(_ rest: String) -> Bool {
        // No brace expansion either: `decisions/.{.,}/mcp.json` is `../mcp.json`.
        guard rest.isEmpty == false, rest.contains("..") == false, rest.contains("\\") == false,
              rest.contains(where: { "$`{},".contains($0) }) == false,
              rest.contains("//") == false
        else { return false }
        // Past a readable folder a name may hold a glob, but never one
        // that can reach a dot name: old bash matches `.?` and `.*`
        // against `..` (`decisions/.?/mcp.json`), and a class may hold a
        // dot (`.[.]`, and past the last name any class at all). A `*` or
        // `?` that starts no name (`steps/*/a.jsonl`) matches no dot name.
        let globs: (Substring) -> Bool = { part in part.contains(where: { "*?[]".contains($0) }) }
        let inReadableFolder = readableFolders.contains { folder in
            guard rest == folder || rest == folder + "/" || rest.hasPrefix(folder + "/") else { return false }
            let parts = rest.dropFirst(folder.count).split(separator: "/")
            for (index, part) in parts.enumerated() {
                if part == "." { return false }
                if globs(part), part.hasPrefix(".") || part.hasPrefix("[")
                    || (index != parts.count - 1 && part.contains("["))
                {
                    return false
                }
            }
            return true
        }
        if inReadableFolder { return true }
        // Anywhere else a glob may reach a file that holds a key, and a
        // `.` name may stand for the folder itself (`./secrets.json`).
        let names = rest.split(separator: "/")
        guard names.contains(where: globs) == false, names.contains(where: { $0 == "." }) == false else { return false }
        return holdsToken(rest) == false
    }
}
