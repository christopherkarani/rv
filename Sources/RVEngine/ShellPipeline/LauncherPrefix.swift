import Foundation
import RVDomain

/// A launcher that only starts the command after it (`rv run -- CMD`,
/// `setsid CMD`, `timeout 60 CMD`) changes nothing rv judges, so the line
/// is judged as if CMD were typed alone: the same stops, and none for what
/// rv only sees because CMD is not first (`timeout 60 git commit -m "undo
/// git reset --hard"`).
///
/// Only the plain spelling is read this way. Any other (`./setsid`, an
/// option rv cannot read, a CMD the shell itself would run) keeps the
/// written line's verdict, which looks through every launcher rv knows
/// (`execWrappers`, `verbLaunchers`) and only adds stops.
extension ShellPipeline {
    /// What the line of `request` starts, once its launchers are off, or
    /// nil when it has none or rv cannot be sure what the line runs. A pack
    /// the owner wrote may stop a launcher by name (`caffeinate`), so with
    /// one on, only `rv run` is taken off.
    package static func startedCommand(of request: EvaluationRequest) -> ShellCommand? {
        let named = request.enabledPacks.contains(where: \.isOwnerWritten) ? [:] : startersByName
        return dropping(named, from: request.command.rawValue).map(ShellCommand.init(rawValue:))
    }

    /// `text` with `rv run …` taken off every command that starts with it.
    package static func droppingRVRun(_ text: String) -> String? {
        dropping([:], from: text)
    }

    /// The launchers that only start their command. `time` does unless it
    /// writes a file, so `-o FILE` is left unread here.
    private static let startersByName: [String: ExecWrapperGrammar] = {
        var time = timeGrammar
        time.valued.remove("o")
        time.longValued.removeAll { $0 == "output" }
        time.onlyStarts = true
        return execWrappers.merging(plainLauncherGrammars) { wrapper, _ in wrapper }
            .merging(["time": time]) { _, time in time }
            .filter(\.value.onlyStarts)
    }()

    private static func dropping(_ starters: [String: ExecWrapperGrammar], from text: String) -> String? {
        let mayStart = text.split { isPlain($0) == false }.contains { word in
            let name = word.split(separator: "/").last.map(String.init) ?? ""
            return name == "run" || starters[name] != nil
        }
        guard mayStart else { return nil } // mutate:skip: a shortcut, every piece is tried below
        var before = ""
        var keep = false
        let dropped = mapTopLevelPieces(text) { piece in
            defer { before += piece + "\n" }
            // Earlier work may make the launcher, or CMD, another program (a
            // PATH change, an alias, `git() { …; }`), and the lines after a
            // heredoc's are its body, not commands.
            keep = keep || rvHeadIsTrusted(before) == false || matches(before, pattern: #"\(\s*\)|<<"#)
            guard keep == false else { return piece }
            var started = piece
            while let next = starts(started, starters) { started = next }
            return started
        }
        return dropped == text ? nil : dropped
    }

    /// The command a piece that starts with a plain launcher starts.
    private static func starts(_ piece: String, _ starters: [String: ExecWrapperGrammar]) -> String? {
        let words = piece.split(whereSeparator: { $0 == " " || $0 == "\t" })
        let plain = words.prefix { $0.allSatisfy(isPlain) }.map(String.init)
        // An option no grammar has: it tells what the first word that is
        // not plain is.
        let probed = plain + ["-\u{2}"]
        guard let head = plain.first else { return nil }
        let at: Int
        if isLiteralRVHead(head) {
            switch verbLauncherCommand(probed) {
            case .command(let start)? where start <= plain.count: at = start
            case .unknown(let option)? where option == plain.count: at = option
            // It is an option's value (`--secret "A" -- x`), or this is no `rv run`.
            default: return nil
            }
        } else if let grammar = starters[starterName(head)] {
            switch skipWrapper(grammar, probed, from: 1) {
            case .command(let start) where start <= plain.count: at = start
            // Before an operand it may be the operand (`timeout "5" git push`).
            case .unknown(let option)
                where option == plain.count && grammar.operands == 0 && grammar.numericOperand == false:
                at = option
            default: return nil
            }
        } else {
            return nil
        }
        guard at < words.count else { return nil }
        let started = String(piece[words[at].startIndex...])
        guard let program = tokenize(started).first?.lexeme.ansiCDecodedIfMarked, redirectWordCount(program) == 0,
              program.hasPrefix("-") == false, program.contains("=") == false,
              shellBuiltins.contains(program) == false
        else { return nil }
        return started
    }

    /// `setsid` for `setsid` and `/usr/bin/setsid`. A program of that name
    /// anywhere else (`./setsid`) may be any program: empty.
    private static func starterName(_ head: String) -> String {
        guard let slash = head.lastIndex(of: "/") else { return head }
        return starterFolders.contains(String(head[..<slash])) ? String(head[head.index(after: slash)...]) : ""
    }

    private static let starterFolders: Set<String> = ["/usr/bin", "/bin", "/usr/local/bin", "/opt/homebrew/bin"]

    private static func isPlain(_ character: Character) -> Bool {
        character.isASCII && (character.isLetter || character.isNumber || "-_./~=:,+@%".contains(character))
    }
}
