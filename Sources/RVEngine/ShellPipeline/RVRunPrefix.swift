import Foundation
import RVDomain

/// `rv run [--secret NAME]… [--] CMD` starts CMD on this machine, in no
/// box, so the line is judged as if CMD were typed alone: the same stops,
/// and none for what rv only sees because CMD is not first (`rv run -- git
/// commit -m "undo git reset --hard"`).
///
/// Only the plain spelling is read this way. Any other (`./rv run`, an
/// option rv cannot read, a CMD the shell itself would run) keeps the
/// written line's verdict, which looks through `rv run` as through any
/// launcher (`rvRunCommand`) and only adds stops.
extension ShellPipeline {
    /// `text` with `rv run …` taken off every command that starts with it,
    /// or nil when none does or rv cannot be sure what the line runs.
    package static func droppingRVRun(_ text: String) -> String? {
        guard text.contains("run") else { return nil }
        let pieces = splitTopLevel(text)
        let started = pieces.map(rvRunStarts)
        guard let last = started.lastIndex(where: { $0 != nil }) else { return nil }
        let trusted = piecesTrustingRV(pieces[...last])
        var index = 0
        let dropped = mapTopLevelPieces(text) { piece in
            defer { index += 1 }
            return index < trusted ? started[index] ?? piece : piece
        }
        return dropped == text ? nil : dropped
    }

    /// How many of `pieces`, from the first, run before anything that may
    /// make `rv`, or CMD, another program (a PATH change, an alias,
    /// `git() { …; }`) or start a heredoc, whose body's lines are no commands.
    /// Text once found stays found as more follows it, so the count is
    /// searched for by halves, not by reading the text again at each piece.
    private static func piecesTrustingRV(_ pieces: ArraySlice<String>) -> Int {
        func trusts(at index: Int) -> Bool {
            let before = pieces[..<index].map { $0 + "\n" }.joined()
            return rvHeadIsTrusted(before) && matches(before, pattern: #"\(\s*\)|<<"#) == false
        }
        if trusts(at: pieces.count - 1) { return pieces.count }
        var low = 0
        var high = pieces.count - 1
        while low < high {
            let middle = (low + high) / 2
            if trusts(at: middle) { low = middle + 1 } else { high = middle }
        }
        return low
    }

    /// The command a piece that starts with a plain `rv run` starts.
    static func rvRunStarts(_ piece: String) -> String? {
        let words = piece.split(whereSeparator: { $0 == " " || $0 == "\t" })
        let plain = words.prefix { $0.allSatisfy(isPlain) }.map(String.init)
        guard let head = plain.first, isLiteralRVHead(head) else { return nil }
        let at: Int
        // The added option tells what the first word that is not plain is.
        switch rvRunCommand(plain + ["-x"]) {
        case .command(let start)? where start <= plain.count: at = start
        case .unknown(let option)? where option == plain.count: at = option
        // It is an option's value (`--secret "A" -- x`), or this is no `rv run`.
        default: return nil
        }
        guard at < words.count else { return nil }
        let started = String(piece[words[at].startIndex...])
        guard let program = tokenize(started).first?.lexeme.ansiCDecodedIfMarked,
              program.hasPrefix("-") == false, program.contains("=") == false,
              shellBuiltins.contains(program) == false
        else { return nil }
        return started
    }

    private static func isPlain(_ character: Character) -> Bool {
        character.isASCII && (character.isLetter || character.isNumber || "-_./~=:,+@%".contains(character))
    }
}
