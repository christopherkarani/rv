import Foundation

/// A host entry's command and args as the words a launcher may see. A host
/// can put a whole command line in `command` (`srv --api-key X`), a flag
/// in `command` and its value in `args`, or a flag and value in one arg
/// (`"--api-key X"`). Masking and the import's credential check read all
/// of them as one list, so a value is judged next to its flag.
public enum MCPCommandLine {
    public struct Masked: Sendable, Equatable {
        /// The command, its words rejoined by single spaces.
        public var command: String
        /// One entry per arg the host gave, its words rejoined.
        public var args: [String]
        /// What was masked: `command`, flag names, or word positions.
        public var credentials: [String]
    }

    static func words(_ text: String) -> [String] {
        text.split(whereSeparator: \.isWhitespace).map(String.init)
    }

    /// `command` and `args` with every credential masked. An empty
    /// `command` masks `args` alone, still word by word.
    public static func masked(command: String, args: [String]) -> Masked {
        let commandWords = words(command)
        let pieces = args.map(words)
        let flat = Array(commandWords.dropFirst()) + pieces.flatMap { $0 }
        let redacted = MCPRedaction.args(flat)
        var index = max(0, commandWords.count - 1)
        var shownArgs: [String] = []
        for (arg, piece) in zip(args, pieces) {
            // An arg that is only whitespace has no words: shown as it was.
            shownArgs.append(piece.isEmpty ? arg : redacted.shown[index..<(index + piece.count)].joined(separator: " "))
            index += piece.count
        }
        guard let program = commandWords.first else {
            return Masked(command: command, args: shownArgs, credentials: redacted.credentials)
        }
        // `API_KEY=x srv`: an assignment before the program names its secret.
        let hidden = MCPRedaction.looksLikeToken(program) || MCPRedaction.valueCarriesSecret(program)
            || MCPRedaction.namedValueCarriesSecret(program)
        let shownCommand = ([hidden ? MCPRedaction.mask : program] + redacted.shown[0..<(commandWords.count - 1)])
            .joined(separator: " ")
        return Masked(command: shownCommand, args: shownArgs, credentials: (hidden ? ["command"] : []) + redacted.credentials)
    }

    /// Whether the words carry a credential only once split: a command
    /// line in `command`, or an arg that holds a flag and its value.
    public static func splitWordsCarryCredential(command: String, args: [String]) -> Bool {
        let split = words(command).count > 1 || args.contains { $0.contains(where: \.isWhitespace) }
        guard split else { return false }
        // `--key $TOKEN` holds no literal: a reference is the expansion
        // check's to judge (`MCPLaunchPlanner.argumentSecret`), not this one.
        func literal(_ text: String) -> String {
            words(text).filter { MCPRedaction.isReference($0) == false && $0.hasPrefix("$") == false }
                .joined(separator: " ")
        }
        return masked(command: literal(command), args: args.map(literal)).credentials.isEmpty == false
    }
}
