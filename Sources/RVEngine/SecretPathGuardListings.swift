import Foundation
import RVDomain

/// Listings the secret-path guard reads as metadata: a `du` of any folder,
/// a `find` that only lists rv's own config folder, and the command a
/// `time`/`timeout` wrapper runs. Split from `SecretPathGuard.swift`.
extension SecretPathGuard {
    /// `view` with the listings nobody reads on blanked: a `du` of any
    /// folder, and the rv-config folders of a `find` that only lists
    /// (`find ~/.config/rv ~/.rv -name x` keeps `~/.rv`). A listing counts
    /// only when its names reach nothing but the terminal or a text filter:
    /// it stands inside no `$(…)`, backquote or process substitution
    /// (`cat $(find ~/.config/rv -name x)`), no pipe into anything else
    /// (`| xargs cat`, `| while read f`), and no output redirect a later
    /// command could read back. `du` reading a file of names or patterns
    /// (`--files0-from`, `-X`, `--exclude-from`) stays.
    static func blankingUnconsumedListings(
        _ segments: [String], in view: String, atTop: TopLevelSegments = .none
    ) -> String {
        var blanked = view
        for segment in segments {
            let words = droppingListingWrapper(ShellPipeline.tokenize(segment))
            guard let head = words.first, head.wasQuoted == false else { continue }
            let kind = basename(head.lexeme)
            guard kind == "du" || kind == "find",
                  segment.contains("$(") == false, segment.contains("<(") == false,
                  segment.contains(">(") == false, segment.contains("`") == false,
                  let range = boundedRange(of: segment, in: blanked),
                  standsOutsideSubstitution(blanked[..<range.lowerBound]) || atTop.begins(segment),
                  pipesOnlyToTextFilter(blanked[range.upperBound...], before: blanked[..<range.lowerBound]),
                  writesNoOutput(blanked[range.lowerBound...])
            else { continue }
            let arguments = words.dropFirst().map(\.lexeme)
            if kind == "du" {
                guard arguments.allSatisfy({ $0.hasPrefix("--files0") == false && $0.hasPrefix("--exclude-from")
                    == false && ($0.hasPrefix("-") == false || $0.hasPrefix("--") || $0.contains("X") == false) })
                else { continue }
                blanked.replaceSubrange(range, with: String(repeating: " ", count: blanked[range].count))
                continue
            }
            guard findOnlyLists(arguments, cutAtSemicolon: endsBeforeShellCommand(blanked[range.upperBound...]))
            else { continue }
            var inSegment = String(blanked[range])
            for path in findPaths(arguments) where isRVConfigListing(path) {
                guard let found = boundedRange(of: path, in: inSegment) else { continue }
                inSegment.replaceSubrange(found, with: String(repeating: " ", count: inSegment[found].count))
            }
            blanked.replaceSubrange(range, with: inSegment)
        }
        return blanked
    }

    /// Whether the text before a segment leaves it outside every `$(…)`,
    /// `(…)`, process substitution and backquote: none of `(`, `)` or a
    /// backquote before it. The matching view drops quotes (`echo ')'`
    /// reads `echo )`), so parentheses cannot be counted: any of them
    /// fails closed (`cat $(echo ')'; find ~/.config/rv -name x)`).
    static func standsOutsideSubstitution(_ before: Substring) -> Bool {
        before.contains(where: { "()`".contains($0) }) == false
    }

    /// Segments known to stand outside every substitution because the raw
    /// command's top-level split (quote-aware, which the view is not)
    /// begins a piece with them. A segment counts only when the whole view
    /// holds it once (`boundedOccurrences`): a second copy may be the one
    /// inside `$(…)`, and blanking one copy must never blank the other.
    struct TopLevelSegments {
        let view: String
        let pieces: [String]

        static let none = TopLevelSegments(view: "", pieces: [])

        func begins(_ segment: String) -> Bool {
            let trimmed = segment.trimmed(.whitespacesAndNewlines)
            guard trimmed.isEmpty == false,
                  pieces.contains(where: { piece in
                      piece == trimmed || (piece.hasPrefix(trimmed)
                          && SecretPathGuard.segmentEdges.contains(piece[piece.index(piece.startIndex, offsetBy: trimmed.count)]))
                  })
            else { return false }
            return SecretPathGuard.boundedOccurrences(of: trimmed, in: view) == 1
        }
    }

    /// Whether the pipeline that starts at `text` sends its output only to
    /// the terminal: no `>` but `2>/dev/null` and `2>&1`, to its end
    /// (`SecretPathGuard.pipeline`).
    static func writesNoOutput(_ text: Substring) -> Bool {
        pipeline(text).pipeline.replacingOccurrences(of: "2>/dev/null", with: "")
            .replacingOccurrences(of: "2>&1", with: "").contains(">") == false
    }

    /// `words` past a `time` or `timeout [-k T] [-s SIG] DURATION` in
    /// front (`timeout 30 find ~/.config/rv -name x`).
    static func droppingListingWrapper(_ words: [ShellPipeline.Token]) -> [ShellPipeline.Token] {
        guard let head = words.first, head.wasQuoted == false,
              let inner = listingWrapperInner(words.map(\.lexeme))
        else { return words }
        return Array(words.suffix(inner.count))
    }

    /// The command a `time` or `timeout [-k T] [-s SIG] DURATION` runs, or
    /// nil for any other head. Any other option keeps the whole: the head
    /// is then read as the wrapper word itself.
    static func listingWrapperInner(_ argv: [String]) -> [String]? {
        guard let head = argv.first, argv.count > 1 else { return nil }
        if head == "time" { return Array(argv.dropFirst()) }
        guard head == "timeout" else { return nil }
        var rest = argv.dropFirst()
        while let option = rest.first, option.hasPrefix("-") {
            guard option == "-k" || option == "-s", rest.count > 2 else { return nil }
            rest = rest.dropFirst(2)
        }
        guard let duration = rest.first, duration.isEmpty == false,
              duration.allSatisfy({ $0.isNumber || "smhd.".contains($0) }), rest.count > 1
        else { return nil }
        return Array(rest.dropFirst())
    }

    /// Whether a `find` only lists names: no action that runs a command,
    /// deletes, or writes a file (`-exec`, `-delete`, `-fprint`, `-fls`),
    /// and no option that follows links out of the folders it is given
    /// (`-L`, `-H`, `-follow`). The one command it may run is a listing of
    /// what it found (`-exec ls -l {} \;`, `-exec stat -f '%N %z' {} +`):
    /// `ls` or `stat`, plainly named, with nothing else in the clause that
    /// runs, writes or follows a link.
    static func findOnlyLists(
        _ arguments: [String], cutAtSemicolon: Bool = false, running programs: Set<String> = ["ls", "stat"]
    ) -> Bool {
        let actions: Set<String> = [
            "-exec", "-execdir", "-ok", "-okdir", "-delete", "-fprint", "-fprint0", "-fprintf", "-fls",
            "-L", "-H", "-follow",
        ]
        var rest = arguments[...]
        while let word = rest.first {
            rest = rest.dropFirst()
            guard actions.contains(word) || word.contains("exec") else { continue }
            guard word == "-exec" || word == "-execdir", let program = rest.first, programs.contains(program)
            else { return false }
            let clause = rest.prefix { [";", "\\;", "+"].contains($0) == false }
            // A piece split at the `;` of `\;` ends in its backslash; the
            // whole command, read first, still sees what follows it. A view
            // that drops the backslash splits at a bare `;`: the caller says
            // so only when nothing after it can be more of find's words.
            let cut = clause.count == rest.count && (clause.last == "\\" || cutAtSemicolon)
            guard clause.count < rest.count || cut, clause.dropFirst().allSatisfy({ argument in
                actions.contains(argument) == false && argument.contains("exec") == false
                    && argument.contains(where: { "$`<>|;&".contains($0) }) == false
            })
            else { return false }
            rest = rest.dropFirst(cut ? clause.count : clause.count + 1)
        }
        return true
    }

    /// Whether the text after a segment is a `;` and then nothing, or a
    /// command that cannot be more of a find's expression: no word after
    /// the `;` that starts with `-`, `(`, `)`, `!`, `,`, a quote or `\`
    /// (find refuses any other word there, so nothing runs). With the
    /// backslash of `\;` dropped, `find X -exec ls {} ; -exec cat {} +`
    /// splits there, and its second piece names no path.
    static func endsBeforeShellCommand(_ rest: Substring) -> Bool {
        let trimmed = rest.drop(while: { $0 == " " || $0 == "\t" })
        guard trimmed.first == ";" else { return false }
        let next = trimmed.dropFirst().drop(while: { $0 == " " || $0 == "\t" || $0 == ";" })
        guard let first = next.first else { return true }
        return "!-(),\\'\"{}+".contains(first) == false
    }

    /// The leading path operands of a find (before its first option or
    /// predicate word).
    static func findPaths(_ arguments: [String]) -> ArraySlice<String> {
        arguments.prefix { $0.hasPrefix("-") == false && ["(", "\\(", "!"].contains($0) == false }
    }

    /// A name in rv's own config folder (`~/.config/rv`, `…/.config/rv/x`),
    /// spelled plainly: no `..`, glob or expansion that may leave it.
    static func isRVConfigListing(_ path: String) -> Bool {
        guard path.contains("..") == false, let range = path.range(of: "/.config/rv") else { return false }
        let prefix = path[..<range.lowerBound]
        let isHomeVariable = prefix == "$HOME" || prefix == "${HOME}"
        guard (isHomeVariable ? path[range.lowerBound...] : path[...])
            .contains(where: { "*?[{$`".contains($0) }) == false
        else { return false }
        // A home folder: `~`, `$HOME`, or `/Users/NAME`, `/home/NAME`, `/root`.
        let parts = prefix.split(separator: "/", omittingEmptySubsequences: false)
        let homeLike = isHomeVariable || prefix == "~" || prefix == "/root"
            || (parts.count == 3 && parts[0].isEmpty && ["Users", "home"].contains(parts[1]) && parts[2].isEmpty == false)
        guard homeLike else { return false }
        let after = path[range.upperBound...]
        return after.isEmpty || after.hasPrefix("/")
    }

    private static let searchHeads: Set<String> = ["grep", "egrep", "fgrep", "rg", "ripgrep", "ag", "ack"]

    /// `view` with each plain search segment (`grep -v "^x/.*///"`) blanked
    /// for the whole-view fallback. Its own scan already ran to completion,
    /// and in the joined view an earlier head would claim its pattern as a
    /// file (`grep a src | grep -v '^S/.*///'` read `.*` as `.env`). Plain
    /// means no expansion, substitution or redirect, so nothing in it can
    /// join a word across segments.
    static func blankingSearchSegments(_ segments: [String], in view: String) -> String {
        var blanked = view
        for segment in segments {
            guard isPlainText(segment) else { continue }
            let words = ShellPipeline.tokenize(segment)
            guard let head = words.first, head.wasQuoted == false, searchHeads.contains(basename(head.lexeme)),
                  let range = boundedRange(of: segment, in: blanked)
            else { continue }
            blanked.replaceSubrange(range, with: String(repeating: " ", count: blanked[range].count))
        }
        return blanked
    }

    /// No expansion, substitution or redirect. The `\.` and the last `$` of a
    /// pattern (`grep -v '^\.env$'`) are none.
    private static func isPlainText(_ segment: String) -> Bool {
        var last: Character = " "
        for character in segment + " " {
            switch last {
            case "`", "(", ")", "<", ">": return false
            case "$" where character.isWhitespace == false: return false
            case "\\" where character != "." && character.isLetter == false: return false
            default: last = character
            }
        }
        return true
    }
}

extension SecretPathGuard {
    /// Words that open a group, loop, `if` or `case` whose close may come
    /// after a segment (`{ du x; } | xargs cat`), or a function body.
    private static let groupOpeners: Set<Substring> = [
        "{", "do", "then", "else", "elif", "if", "while", "until", "for", "select", "case", "function",
        "coproc", "repeat", "foreach",
    ]

    /// Whether `before`, the text ahead of a segment, holds no word that
    /// opens a group: then no `}`, `done`, `fi` or `esac` later on the line
    /// closes one around the segment (`tail log && echo done >&2`, `tail
    /// log && for f in a; do echo $f; done`). Read on the text as written,
    /// quotes and all: a quoted `{` counts, which only keeps a stop.
    static func opensNoGroup(_ before: Substring) -> Bool {
        before.split(whereSeparator: { $0.isWhitespace || ";&|()`".contains($0) })
            .allSatisfy { groupOpeners.contains($0) == false }
    }
}

extension EngineRegex {
    /// A `}` that closes a group, or a `done`, `fi` or `esac` whose output
    /// is read on (`SecretPathGuard`'s pipelines).
    static let groupCloseReadOn = EngineRegex(
        #"(?:^|[\s;&])(?:\}(?=$|[\s;&|>])|(?:done|fi|esac)\s*(?:[0-9]*>|&>|\|(?!\|)))"#)
}
