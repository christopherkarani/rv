import Foundation
import RVDomain

/// Readers of rv's box folders beyond `cat` and `head` (Chris, 22 Dec 2026
/// 13:31Z, "Yes, keep only key files": agents list and read box VM
/// settings, step logs and disk headers), and `for` loops that only list.
/// Each reader counts only in the shape that prints and writes nothing.
/// Split from `SecretPathGuardRVLogs.swift`.
extension SecretPathGuard {
    /// The program a command word runs: the word itself, or the last name
    /// of a plain path in a system program folder
    /// (`/opt/homebrew/opt/e2fsprogs/sbin/dumpe2fs`, `isSystemProgramPath`),
    /// when nothing in `view` may put another program there first
    /// (`commandMayReplaceProgram`). Any other path (`/tmp/x/cat`, a repo's
    /// `bin/cat`) stays as written and reads as no reader, and so does a
    /// path to a shell word (`/usr/bin/cd` changes no folder of this shell).
    static func readerProgram(_ word: String, in view: String) -> String {
        guard word.hasPrefix("/"), isSystemProgramPath(word), commandMayReplaceProgram(view) == false else { return word }
        let name = PathText.lastComponent(word)
        return shellWords.contains(name) ? word : name
    }

    /// Words a shell runs itself, or that change how it runs what follows.
    private static let shellWords: Set<String> = [
        "cd", "pushd", "popd", "for", "do", "done", "while", "until", "if", "then", "else", "fi", "case", "esac",
        "eval", "exec", "source", ".", "command", "builtin", "export", "read", "declare", "typeset", "local",
        "set", "unset", "alias", "hash", "enable",
    ]

    /// The file operands of a reader that only prints (`sed -n 330,900p f`,
    /// `file f`, `dumpe2fs -h disk.ext4`, `debugfs -c -R 'ls -l /' disk`),
    /// or nil when an option or script of it can write, run a command or
    /// read a file rv does not see as an operand: `sed -i`, a `sed` script
    /// with `w`, `e`, `r` or `s`, `file -C`/`-m`/`-f`, `debugfs -w`/`-f`, a
    /// `debugfs` request other than `ls`, `stat` or `stats`. Nil too for a
    /// program this does not know.
    static func plainReaderFiles(_ program: String, _ operands: [String]) -> [String]? {
        switch program {
        case "sed": sedFiles(operands)
        case "file": fileFiles(operands)
        case "dumpe2fs": dumpe2fsFiles(operands)
        case "debugfs": debugfsFiles(operands)
        case "head", "tail": headTailFiles(operands)
        default: nil
        }
    }

    /// `sed` with only `-n`, `-E`, `-r`, `-u`, `-s` and `-e`, and scripts
    /// of line addresses and `p`, `d`, `q`, `=` (`1p;7,18p`, `$p`).
    private static func sedFiles(_ operands: [String]) -> [String]? {
        var rest = operands[...]
        var scripts: [String] = []
        var files: [String] = []
        while let word = rest.first {
            rest = rest.dropFirst()
            switch word {
            case "-n", "--quiet", "--silent", "-E", "-r", "--regexp-extended", "-u", "-s", "-nE", "-En":
                continue
            case "-e", "--expression":
                guard let script = rest.first else { return nil }
                scripts.append(script)
                rest = rest.dropFirst()
            case "--":
                files += rest
                rest = []
            default:
                guard word.hasPrefix("-") == false || word == "-" else { return nil }
                if scripts.isEmpty, files.isEmpty, operands.contains(where: { $0 == "-e" || $0 == "--expression" }) == false {
                    scripts.append(word)
                } else {
                    files.append(word)
                }
            }
        }
        let printing = Set("0123456789,$;pdq=! \t")
        guard scripts.isEmpty == false, scripts.allSatisfy({ script in
            script.isEmpty == false && script.allSatisfy(printing.contains)
        }) else { return nil }
        return files
    }

    /// `file` with options that only change how it names a type.
    private static func fileFiles(_ operands: [String]) -> [String]? {
        let letters = Set("bihILzZkNnsp0")
        let long: Set<String> = ["--brief", "--mime", "--mime-type", "--mime-encoding", "--no-dereference", "--dereference"]
        var files: [String] = []
        for word in operands {
            if word.hasPrefix("--") {
                guard long.contains(word) else { return nil }
            } else if word.hasPrefix("-"), word.count > 1 {
                guard word.dropFirst().allSatisfy(letters.contains) else { return nil }
            } else {
                files.append(word)
            }
        }
        return files
    }

    /// `dumpe2fs` never writes: its options pick what it prints.
    private static func dumpe2fsFiles(_ operands: [String]) -> [String]? {
        let letters = Set("bfghixV")
        var files: [String] = []
        var rest = operands[...]
        while let word = rest.first {
            rest = rest.dropFirst()
            if word == "-o" {
                rest = rest.dropFirst()
            } else if word.hasPrefix("-o") {
                continue
            } else if word.hasPrefix("-"), word.count > 1 {
                guard word.dropFirst().allSatisfy(letters.contains) else { return nil }
            } else {
                files.append(word)
            }
        }
        return files
    }

    /// `debugfs [-c] -R 'ls|stat|stats …' disk`: opened read-only (no
    /// `-w`), one request that only prints, no command file (`-f`). The
    /// matching view drops the request's quotes, so the disk is the last
    /// word and the words between are the request's.
    private static func debugfsFiles(_ operands: [String]) -> [String]? {
        guard let request = operands.firstIndex(of: "-R"), operands[..<request].allSatisfy({ $0 == "-c" }),
              request + 2 < operands.count, ["ls", "stat", "stats"].contains(operands[request + 1]),
              let disk = operands.last
        else { return nil }
        let requestWords = operands[(request + 2)..<(operands.count - 1)]
        guard requestWords.allSatisfy({ word in
            word.hasPrefix("-") == false || ["-l", "-p", "-d", "-r", "-c"].contains(word)
        }) else { return nil }
        return [disk]
    }

    /// `head` and `tail` with a count (`-n +4`, `-c 300`, `-12`): the count
    /// is no file.
    private static func headTailFiles(_ operands: [String]) -> [String]? {
        var files: [String] = []
        var rest = operands[...]
        while let word = rest.first {
            rest = rest.dropFirst()
            if word == "-n" || word == "-c" {
                rest = rest.dropFirst()
            } else if word.hasPrefix("-") || (word.hasPrefix("+") && word.dropFirst().allSatisfy(\.isNumber)) {
                continue
            } else {
                files.append(word)
            }
        }
        return files
    }

    /// A loop name rv follows: letters, digits and `_`, and never one the
    /// shell reads to place or run things (`HOME` moves `~`; `PATH`,
    /// `CDPATH`, `IFS` change what a name runs, where `cd` lands, how a
    /// word splits).
    static func isPlainLoopName(_ name: String) -> Bool {
        name.isEmpty == false && name.allSatisfy({ $0.isLetter || $0.isNumber || $0 == "_" })
            && ["HOME", "PATH", "CDPATH", "IFS", "ENV", "BASH_ENV", "ZDOTDIR"].contains(name) == false
    }

    /// Programs a `for` loop body may run on each name: they print it or
    /// list it, never open a file's content.
    private static let loopListers: Set<String> = ["echo", "printf", "ls", "stat", "du"]

    /// `view` with the rv-config words of a `for` loop's list blanked when
    /// the loop only prints or lists each name (`for d in
    /// ~/.config/rv/workspaces/app*; do echo "== $(basename $d)"; ls -la $d
    /// | head -20; done`). The loop stands outside every substitution; its
    /// words name rv's folder from home with no `..` or expansion; its body
    /// is plain commands each led by `echo`, `printf`, `ls`, `stat` or
    /// `du`, piped only to text filters, with no nested loop, redirect,
    /// group or substitution but `$(basename $NAME)`; and the loop's own
    /// output reaches only the terminal or a text filter. A body that
    /// reads (`cat $d/vm.json`) or pipes on (`| xargs cat`) keeps the words.
    static func blankingRVConfigForLoops(_ segments: [String], in view: String, atTop: TopLevelSegments = .none) -> String {
        guard view.contains("for ") else { return view }
        var blanked = view
        for segment in segments {
            let words = ShellPipeline.tokenize(segment)
            guard words.count >= 4, words[0].lexeme == "for", words[0].wasQuoted == false, words[2].lexeme == "in",
                  isPlainLoopName(words[1].lexeme),
                  let range = boundedRange(of: segment, in: blanked),
                  standsOutsideSubstitution(blanked[..<range.lowerBound]) || atTop.begins(segment),
                  loopOnlyLists(blanked[range.upperBound...], name: words[1].lexeme)
            else { continue }
            let listed = words.dropFirst(3).map(\.lexeme).filter { $0.contains(".config/rv") }
            guard listed.isEmpty == false, listed.allSatisfy(isRVConfigLoopWord) else { continue }
            var inSegment = String(blanked[range])
            for word in listed {
                guard let found = boundedRange(of: word, in: inSegment) else { continue }
                inSegment.replaceSubrange(found, with: String(repeating: " ", count: inSegment[found].count))
            }
            blanked.replaceSubrange(range, with: inSegment)
        }
        return blanked
    }

    /// A name in rv's config folder spelled from home (`isRVConfigListing`'s
    /// homes), a glob allowed but no `..`, expansion, brace or backslash.
    private static func isRVConfigLoopWord(_ word: String) -> Bool {
        guard word.contains("..") == false, word.contains(where: { "{}`\\".contains($0) }) == false,
              let range = word.range(of: "/.config/rv")
        else { return false }
        let home = String(word[..<range.lowerBound])
        guard isRVConfigListing(home + "/.config/rv") else { return false }
        return word[range.upperBound...].contains("$") == false
    }

    /// Whether the text after a loop's `done` cannot reach what the loop
    /// listed: the name keeps its last value after `done` (`for d in
    /// ~/.config/rv; do ls $d; done; cat $d/seats.json`), so no `$name`,
    /// no `${…}` (`${d}`, `${!x}`), no `eval` and no `~` (which `for HOME`
    /// would have moved) may follow.
    private static func namesNoLoopValue(_ after: Substring, name: String) -> Bool {
        if after.contains("${") || after.contains("~") { return false }
        if matches(String(after), pattern: #"\beval\b"#) { return false }
        var rest = after[...]
        while let found = rest.range(of: "$" + name) {
            let next = rest[found.upperBound...].first
            if next.map({ $0.isLetter || $0.isNumber || $0 == "_" }) != true { return false }
            rest = rest[found.upperBound...]
        }
        return true
    }

    /// Whether the text after a `for` header (`; do … ; done | head`) is a
    /// body that only prints or lists, then output only to the terminal or
    /// a text filter.
    private static func loopOnlyLists(_ rest: Substring, name: String) -> Bool {
        var text = String(rest.drop(while: { " \t".contains($0) }))
        guard text.hasPrefix(";") || text.hasPrefix("\n") else { return false }
        text = String(text.dropFirst().drop(while: { " \t\n".contains($0) }))
        guard text.hasPrefix("do ") || text.hasPrefix("do\n") else { return false }
        text = String(text.dropFirst(2))
        let ends = [";done", "; done", "\ndone"]
        guard let end = ends.compactMap({ text.range(of: $0) }).min(by: { $0.lowerBound < $1.lowerBound }) else {
            return false
        }
        let after = text[end.upperBound...]
        guard after.first.map({ " \t\n;|&)".contains($0) }) ?? true,
              pipesOnlyToTextFilter(after), writesNoOutput(after),
              namesNoLoopValue(after, name: name)
        else { return false }
        var body = String(text[..<end.lowerBound])
        for spelled in ["$(basename $\(name))", "$(dirname $\(name))"] {
            body = body.replacingOccurrences(of: spelled, with: name)
        }
        body = body.replacingOccurrences(of: "2>/dev/null", with: "").replacingOccurrences(of: "2>&1", with: "")
        guard body.contains(where: { "`()<>{}&\\".contains($0) }) == false else { return false }
        let nested: Set<String> = ["for", "while", "until", "if", "case", "do", "done", "select", "function"]
        for command in body.split(whereSeparator: { $0 == ";" || $0 == "\n" }) {
            let trimmed = command.drop(while: { " \t".contains($0) })
            if trimmed.isEmpty { continue }
            let pipe = trimmed.firstIndex(of: "|") ?? trimmed.endIndex
            let words = ShellPipeline.tokenize(String(trimmed[..<pipe]))
            guard let head = words.first, head.wasQuoted == false, loopListers.contains(head.lexeme),
                  words.contains(where: { nested.contains($0.lexeme) }) == false,
                  pipesOnlyToTextFilter(trimmed[pipe...])
            else { return false }
        }
        return true
    }
}
