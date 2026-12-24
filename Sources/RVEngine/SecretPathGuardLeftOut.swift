import RVDomain

/// The ways a command says which files it passes over: `grep --exclude=.env`,
/// `fd -E .env`, `find . ! -name .env -exec cat {} +`. A name given there is
/// no read of that file, so the by-name check passes over it too; what the
/// command does print is for whoever can look (`SecretFolderStop`). Where the
/// program may take the name another way, it stays a candidate.
extension SecretPathGuard {
    /// `--exclude=.env`, as `grep` and `ag` take it.
    static let searchOptionsLeavingOut: Set<String> = ["exclude", "exclude-dir", "ignore", "ignore-dir"]

    private struct LeavingOut {
        /// The options whose value names files to leave out.
        var options: Set<String>
        /// The one-letter options that take no value: after any other one the
        /// next word may be its value (`tar -f --exclude .env`). Nil: only a
        /// name in the option's own word (`--exclude=.env`) counts.
        var flags: String?
        var longFlags: Set<String> = []
        /// `zip -x a b -q`: names go on to the next option.
        var takesMany = false
        /// The words after these are another program's.
        var runs: Set<String> = []

        init?(_ program: String) {
            switch program {
            case "ggrep", "zgrep", "rgrep", "ug", "ugrep":
                options = ["--exclude", "--exclude-dir"]
            // bsdtar takes every word after the first folder for a file to pack.
            case "tar", "gtar", "bsdtar":
                options = ["--exclude"]
            case "rsync":
                (options, flags) = (["--exclude"], "avzrlptgoDPhnuHAXSWRcCqkKLmxiI")
                longFlags = ["--archive", "--delete", "--delete-excluded", "--dry-run", "--progress", "--stats", "--verbose"]
            case "diff", "gdiff", "colordiff":
                (options, flags) = (["-x", "--exclude"], "rqNuwbBayistTdE")
                longFlags = ["--recursive", "--brief", "--unified", "--new-file"]
            case "tree":
                (options, flags) = (["-I"], "adfiCnpshDFvrtuUcgNQ")
            case "fd", "fdfind":
                (options, flags) = (["-E", "--exclude"], "HIusigFalLp0q1")
                (longFlags, runs) = (["--hidden", "--no-ignore", "--follow"], ["-x", "-X", "--exec", "--exec-batch"])
            case "zip":
                (options, flags, takesMany) = (["-x", "--exclude"], "rqj9ymoTuv", true)
            default:
                return nil
            }
        }

        /// Whether `word` surely takes nothing from the word after it.
        func takesNothing(_ word: String) -> Bool {
            guard let flags, word != "--" else { return false }
            if word.hasPrefix("--") { return word.contains("=") || longFlags.contains(word) }
            return word.hasPrefix("-") == false || word.dropFirst().allSatisfy(flags.contains)
        }
    }

    /// `words` without the names of files `program` leaves out.
    static func droppingLeftOut(_ words: [String], of program: String) -> [String] {
        guard let leaving = LeavingOut(program) else { return words }
        let end = words.firstIndex { $0 == "--" || leaving.runs.contains($0) } ?? words.endIndex
        var kept: [String] = []
        var index = 0
        while index < end {
            let word = words[index]
            index += 1
            if leaving.options.contains(where: { $0.hasPrefix("--") && word.hasPrefix($0 + "=") }) { continue }
            guard leaving.options.contains(word), index == 1 || leaving.takesNothing(words[index - 2]) else {
                kept.append(word)
                continue
            }
            repeat { index += 1 } while leaving.takesMany && index < end && words[index].hasPrefix("-") == false && words[index] != "@"
        }
        return kept + words[min(index, words.endIndex)...]
    }

    /// The options of `find` that run a command on what it finds.
    static let findRuns: Set<String> = ["-exec", "-execdir", "-ok", "-okdir"]

    /// Whether a `find` may run a command on a file that one of its own name
    /// tests takes. `runs`: how many commands the caller saw it run; where
    /// this reads another number, it may.
    static func findMayRun(on name: (option: String, glob: String), _ words: [String], runs: Int) -> Bool {
        guard let test = NameTest(findOption: name.option, glob: name.glob), let words = readingOperators(words)
        else { return true }
        let commands = FindCommand(words.map { .word($0) }).actions.filter {
            if case .runs = $0.does { true } else { false }
        }
        return commands.count != runs || commands.contains { $0.reached.answer(assuming: test) != .no }
    }

    /// The words of a `find` with its operators bare. The view of a second
    /// spelling (`Normalize.secretScanView`) writes a quoted `(`, `)` or `;`
    /// as `_`: one pair of brackets can be told from that, and nil is
    /// anything more.
    private static func readingOperators(_ words: [String]) -> [String]? {
        let operators = ["\\(": "(", "\\)": ")", "\\!": "!", "\\;": ";"]
        var words = words.map { operators[$0] ?? $0 }
        let run = words.firstIndex(where: findRuns.contains) ?? words.endIndex
        let brackets = words[..<run].indices.filter { words[$0] == "_" }
        let later = words[run...].dropFirst()
        guard brackets.isEmpty || brackets.count == 2,
              later.contains("_") == false || later.contains(where: findRuns.contains) == false
        else { return nil }
        for (index, bracket) in zip(brackets, ["(", ")"]) { words[index] = bracket }
        return words
    }
}

extension NameTest {
    /// The answer for a file `name` takes, going by that alone.
    fileprivate func answer(assuming name: NameTest) -> Answer {
        if self == name { return .yes }
        return switch self {
        case .yes: .yes
        case .not(let test): test.answer(assuming: name).opposite
        case .all(let tests): .all(tests.map { $0.answer(assuming: name) })
        case .any(let tests): .any(tests.map { $0.answer(assuming: name) })
        // `-empty` and `-false` say nothing of the name.
        case .no, .unknown, .name, .path, .below, .isFolder, .isLink, .shell, .line, .named: .unknown
        }
    }
}
