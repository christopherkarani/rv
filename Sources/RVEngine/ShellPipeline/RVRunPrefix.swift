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
        var before = ""
        var keep = false
        let dropped = mapTopLevelPieces(text) { piece in
            defer { before += piece + "\n" }
            // Earlier work may make `rv`, or CMD, another program (a PATH
            // change, an alias, `git() { …; }`), and the lines after a
            // heredoc's are its body, not commands.
            keep = keep || rvHeadIsTrusted(before) == false || matches(before, pattern: #"\(\s*\)|<<"#)
            return keep ? piece : rvRunStarts(piece) ?? piece
        }
        return dropped == text ? nil : dropped
    }

    /// The command a piece that starts with a plain `rv run` starts.
    private static func rvRunStarts(_ piece: String) -> String? {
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
